import XCTest
@testable import JsBaoClient

/// #6918 — what a save's call waits on once a stale refusal recovered the
/// save, at the binding over a real store, with no server.
///
/// A save's call commits, then asks the binding to wait on its entry's
/// number; the session can recover the save in between (another thread), so
/// a wait asked on a number a refusal withdrew must follow the save:
///
/// - A wait asked after the save was re-sent waits for the re-send (6918-C10).
/// - A wait asked after the save went to the resolver waits for the answer,
///   and throws `StaleWriteDiscarded` on theirs; `whenSettled` likewise (6918-C10).
/// - A wait asked on a save queued behind one with the resolver, after the
///   answer re-sent it, waits for its re-send (6918-C10).
/// - After the writer is minted again, a new save that takes the number of a
///   save still queued behind one with the resolver waits on its own entry
///   only (6918-C11).
final class StaleWriteWaitsHermeticTests: XCTestCase {
    typealias Rig = StaleWriteEngineHermeticTests.Rig

    private var directories: [String] = []

    override func tearDown() {
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        super.tearDown()
    }

    private func rig() async throws -> Rig {
        let directory = NSTemporaryDirectory() + "/stale-waits-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let provider = SQLiteStorageProvider(path: directory + "/store.sqlite")
        try await provider.initialize(namespace: "test")
        return try Rig(provider: provider)
    }

    private static func patch(_ id: String, _ title: String) -> RecordLogMutation {
        RecordLogMutation(model: "Note", id: id, kind: .patch, fields: ["title": .string(title)])
    }

    /// One save through the binding, as a model's save commits it.
    private func commit(_ r: Rig, _ mutation: RecordLogMutation) throws -> Int {
        try r.binding.commit([RecordLogWrite(mutations: [mutation])])[0].seq
    }

    /// What a wait came to, once it did.
    final class Outcome: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Result<Void, Error>?
        var result: Result<Void, Error>? { lock.withLock { value } }
        func set(_ result: Result<Void, Error>) { lock.withLock { value = result } }
    }

    private func acknowledged(_ r: Rig, _ seq: Int) -> Outcome {
        let outcome = Outcome()
        let binding = r.binding
        Task {
            do {
                try await binding.whenAcknowledged(seq)
                outcome.set(.success(()))
            } catch {
                outcome.set(.failure(error))
            }
        }
        return outcome
    }

    private func settled(_ r: Rig, _ seq: Int) -> Outcome {
        let outcome = Outcome()
        let binding = r.binding
        Task {
            do {
                _ = try await binding.whenSettled(seq)
                outcome.set(.success(()))
            } catch {
                outcome.set(.failure(error))
            }
        }
        return outcome
    }

    private func until(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if done() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("timed out waiting for: \(what)", file: file, line: line)
    }

    /// Long enough for a wait that answers at once to have answered.
    private func settle() async { try? await Task.sleep(nanoseconds: 200_000_000) }

    /// A save on `a` refused for the window after another client changed `a`, with a resolver registered.
    private func withTheResolver(_ r: Rig) throws -> (seq: Int, save: String) {
        try r.theirs("a", ["title": "a0"])
        let seq = try commit(r, Self.patch("a", "mine"))
        try r.store.captureStaleBases()
        try r.theirs("a", ["title": "theirs"])
        let reply = try r.store.refused(
            writer: r.writer, refusal: RecordLogRefusal(seq: seq, code: "DOCUMENT_OFFLINE_WINDOW_EXPIRED", scope: .writer, from: seq),
            stale: (8, true)
        )
        let recovered = try XCTUnwrap(reply.recovered)
        XCTAssertEqual(recovered.resolving.map(\.save), [r.save(seq)])
        r.binding.staleRecovered(recovered)
        return (seq, r.save(seq))
    }

    // MARK: - 6918-C10

    func testAWaitAskedAfterTheSaveWasReSentWaitsForTheReSend() async throws {
        let r = try await rig()
        try r.theirs("a", ["title": "a0"])
        try r.theirs("b", ["title": "b0"])
        let seq = try commit(r, Self.patch("a", "mine"))
        try r.store.captureStaleBases()
        try r.theirs("b", ["title": "b1"])
        let recovered = try r.refused(seq)
        let resend = try XCTUnwrap(recovered.resent.first?.to)
        // The session recovers the save before the save's call asks to wait.
        r.binding.staleRecovered(recovered)

        let acked = acknowledged(r, seq)
        let done = settled(r, seq)
        await settle()
        XCTAssertNil(acked.result, "the re-send is not acknowledged yet")
        XCTAssertNil(done.result, "nor settled")

        r.binding.acknowledged([resend])
        await until("acknowledged") { acked.result != nil }
        if case .failure(let error)? = acked.result { XCTFail("threw \(error)") }
        XCTAssertNil(done.result, "acknowledged, not settled")

        var reply = RecordLogChangeReply()
        let ref = RecordLogEntryRef(writer: r.writer, seq: resend)
        reply.settled = [ref]
        reply.settlements = [ref: RecordLogSettlement(rows: [])]
        r.binding.noteSettled(reply)
        await until("settled") { done.result != nil }
        if case .failure(let error)? = done.result { XCTFail("threw \(error)") }
        // Asked once the re-send settled: answers at once.
        let late = acknowledged(r, seq)
        await until("a late wait") { late.result != nil }
    }

    func testAWaitAskedAfterTheSaveWentToTheResolverWaitsForTheAnswer() async throws {
        let r = try await rig()
        let (seq, save) = try withTheResolver(r)

        let acked = acknowledged(r, seq)
        let done = settled(r, seq)
        await settle()
        XCTAssertNil(acked.result, "the resolver has not answered")
        XCTAssertNil(done.result, "the resolver has not answered")

        let answered = try r.store.answerStaleSaves(
            writer: r.writer, wire: 8, resolverRegistered: true,
            resolver: StaleResolverPass(asked: [save], answers: [.theirs(save)])
        )
        r.binding.staleRecovered(try XCTUnwrap(answered.recovered))
        await until("answered") { acked.result != nil && done.result != nil }
        for outcome in [acked, done] {
            guard case .failure(let error)? = outcome.result else { return XCTFail("theirs must throw") }
            XCTAssertEqual((error as? StaleWriteDiscarded)?.saveId, save)
        }
    }

    func testAWaitAskedOnAQueuedSaveAfterItsReSentWaitsForTheReSend() async throws {
        let r = try await rig()
        let (_, save) = try withTheResolver(r)
        // A new save on the record with the resolver queues behind it.
        let queued = try commit(r, Self.patch("a", "later"))
        XCTAssertEqual(try r.saves().map { $0.split(separator: " ")[1] }, ["resolving", "waiting"])

        let answered = try r.store.answerStaleSaves(
            writer: r.writer, wire: 8, resolverRegistered: true,
            resolver: StaleResolverPass(asked: [save], answers: [.mine(save)])
        )
        let recovered = try XCTUnwrap(answered.recovered)
        let resend = try XCTUnwrap(recovered.resent.first { $0.save == r.save(queued) }?.to, "the queued save is re-sent")
        r.binding.staleRecovered(recovered)

        let acked = acknowledged(r, queued)
        await settle()
        XCTAssertNil(acked.result, "its re-send is not acknowledged yet")
        r.binding.acknowledged([resend])
        await until("acknowledged") { acked.result != nil }
        if case .failure(let error)? = acked.result { XCTFail("threw \(error)") }
    }

    // MARK: - 6918-C11

    func testAfterARemintANewSaveTakingAQueuedSavesNumberWaitsOnItsOwnEntry() async throws {
        let r = try await rig()
        _ = try withTheResolver(r)
        let queued = try commit(r, Self.patch("a", "later"))
        XCTAssertEqual(try r.saves().map { $0.split(separator: " ")[1] }, ["resolving", "waiting"])
        // A wait on the queued save, asked before the remint, waits on that save.
        let before = acknowledged(r, queued)
        await settle()
        XCTAssertNil(before.result)

        // The room no longer knows the writer: a new one numbers its saves from 1.
        let (fresh, renumbered) = try r.store.remintWriter(r.writer)
        r.binding.reminted(writer: fresh, renumbered: renumbered)
        var seq = 0
        for _ in 0..<8 where seq < queued { seq = try commit(r, Self.patch("b", "new \(seq)")) }
        XCTAssertEqual(seq, queued, "the new writer reaches the queued save's number")

        let acked = acknowledged(r, seq)
        await settle()
        XCTAssertNil(acked.result, "its own entry is not acknowledged yet")
        r.binding.acknowledged([seq])
        await until("its own acknowledgement") { acked.result != nil }
        if case .failure(let error)? = acked.result { XCTFail("threw \(error)") }
        XCTAssertNil(before.result, "what waited on the queued save still waits on it")
    }
}

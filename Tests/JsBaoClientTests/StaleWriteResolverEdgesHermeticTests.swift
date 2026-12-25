import XCTest
@testable import JsBaoClient

/// #6918 phase 3 — edges of the resolver's answers, at the session, driven by
/// scripted room frames over a real store.
///
/// - E13: a merged answer that changes nothing counts as applied: nothing is
///   sent and the save's call returns.
/// - E14: `mine` on an `ambiguous` save (an increment that may have reached
///   the room before going offline) sends it once more: the app's authorization.
/// - E16: two db3s in one store: a conflict in one never appears in the
///   other's list, and the resolver's event names the right `documentId`.
final class StaleWriteResolverEdgesHermeticTests: XCTestCase {
    typealias H = RecordLogReceiptHarness
    typealias Connection = StaleWriteResendSessionHermeticTests.Connection
    typealias HeldResolver = StaleWriteResolverSessionHermeticTests.HeldResolver

    /// A db3's binding over a shared store file, its session, and what its saves' calls came to.
    final class Rig: @unchecked Sendable {
        let documentId: String
        let binding: RecordLogDocumentBinding
        let connection = Connection()
        let state = RecordLogClientState()
        let synced = LockedBox(0)
        let refusals = LockedBox<[DocumentWriteRefusedEvent]>([])
        let outcomes = LockedBox<[Int: Result<Void, Error>]>([:])
        private(set) var session: RecordLogSession!
        var writer: String { binding.writer }

        init(provider: SQLiteStorageProvider, documentId: String, resolver: LockedBox<StaleWriteResolver?>) async throws {
            self.documentId = documentId
            binding = try RecordLogDocumentBinding(host: provider, documentId: documentId, clientId: "client-a", logger: Logger(level: .none))
            try binding.registerModel(H.schema)
            let refusals = self.refusals
            binding.setRefusalReporter { event in refusals.withValue { $0.append(event) } }
            let connection = self.connection
            let synced = self.synced
            session = RecordLogSession(
                documentId: documentId, binding: binding,
                host: RecordLogSessionHost(
                    connection: { connection }, declarations: { [:] },
                    synced: { _ in synced.withValue { $0 += 1 } }, syncFailed: { _, _ in },
                    staleWriteResolver: { resolver.value }
                ),
                timings: H.timings, logger: Logger(level: .none), history: state.history(documentId)
            )
            await session.attach()
        }

        func feed(_ frame: [String: JSONValue]) async {
            var frame = frame
            frame["documentId"] = .string(documentId)
            await session.receive(frame)
        }

        @discardableResult
        func save(_ mutations: RecordLogMutation...) throws -> Int {
            let seq = try binding.commit([RecordLogWrite(mutations: mutations)])[0].seq
            try binding.store.flush()
            let outcomes = self.outcomes
            let binding = self.binding
            Task {
                do {
                    try await binding.whenAcknowledged(seq)
                    outcomes.withValue { $0[seq] = .success(()) }
                } catch {
                    outcomes.withValue { $0[seq] = .failure(error) }
                }
            }
            return seq
        }

        func saveId(_ seq: Int) -> String { "\(writer):\(seq)" }

        func read(_ id: String) throws -> RecordLogRow? { try binding.store.read(model: "Note", id: id) }
    }

    private var directories: [String] = []

    override func tearDown() {
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        super.tearDown()
    }

    private func provider() async throws -> SQLiteStorageProvider {
        let directory = NSTemporaryDirectory() + "/stale-resolver-edges-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let provider = SQLiteStorageProvider(path: directory + "/store.sqlite")
        try await provider.initialize(namespace: "test")
        return provider
    }

    private func until(
        _ what: String, timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line,
        _ condition: () async throws -> Bool
    ) async rethrows {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("timed out waiting for: \(what)", file: file, line: line)
    }

    private static func opened(_ rows: [JSONValue], lsn: Int) -> [String: JSONValue] {
        var frame = H.opened(lsn: lsn, catchUp: .object([
            "mode": "inline", "rows": .array(rows), "gone": [], "lsn": .number(Double(lsn)), "upTo": .number(Double(lsn)),
        ]))
        frame["wireVersion"] = 8
        return frame
    }

    private static func refusal(_ seq: Int) -> [String: JSONValue] {
        [
            "type": "record.refused", "seq": .number(Double(seq)), "code": "DOCUMENT_OFFLINE_WINDOW_EXPIRED", "scope": "writer",
            "from": .number(Double(seq)), "records": [],
        ]
    }

    private static func patch(_ id: String, _ fields: [String: JSONValue]) -> RecordLogMutation {
        RecordLogMutation(model: "Note", id: id, kind: .patch, fields: fields)
    }

    private func open(_ r: Rig, _ rows: [JSONValue], lsn: Int) async {
        let synced = r.synced.value
        await r.session.start()
        await r.feed(Self.opened(rows, lsn: lsn))
        await until("open") { r.synced.value == synced + 1 }
    }

    private func lose(_ r: Rig) async {
        await r.session.disconnected()
        r.state.forgetOpenSendTimes()
    }

    private func reconnect(_ r: Rig, _ rows: [JSONValue], lsn: Int, sent: Int) async {
        await open(r, rows, lsn: lsn)
        await until("the offline saves sent") { r.connection.sentSeqs().filter { $0 <= sent }.count >= sent }
    }

    // MARK: - E13

    func testAMergedAnswerThatChangesNothingCountsAsAppliedAndTheCallReturns() async throws {
        let resolver = LockedBox<StaleWriteResolver?>(nil)
        let held = HeldResolver()
        resolver.withValue { $0 = held.resolver }
        let r = try await Rig(provider: try await provider(), documentId: H.documentId, resolver: resolver)
        await open(r, [H.row("r1", ["title": "a0"])], lsn: 1)
        await lose(r)
        let seq = try r.save(Self.patch("r1", ["title": "mine"]))
        await reconnect(r, [H.row("r1", ["title": "theirs"])], lsn: 2, sent: 1)
        await r.feed(Self.refusal(seq))
        await until("the resolver is asked") { held.events.count == 1 }

        // The merge writes what the record already holds.
        held.answer([.merged(r.saveId(seq), [.values(model: "Note", id: "r1", values: ["title": "theirs"])])])

        await until("the call returns") { r.outcomes.value[seq] != nil }
        if case .failure(let error)? = r.outcomes.value[seq] { XCTFail("the call threw \(error)") }
        XCTAssertNil(r.connection.sent(2), "nothing is sent")
        XCTAssertEqual(try r.read("r1")?["title"], "theirs")
        XCTAssertEqual(try r.binding.store.staleConflicts(), [])
        XCTAssertEqual(held.events.count, 1)
    }

    // MARK: - E14

    func testMineOnAnAmbiguousIncrementSendsItOnceMore() async throws {
        let resolver = LockedBox<StaleWriteResolver?>(nil)
        let held = HeldResolver()
        resolver.withValue { $0 = held.resolver }
        let r = try await Rig(provider: try await provider(), documentId: H.documentId, resolver: resolver)
        await open(r, [H.row("r1", ["t": 1])], lsn: 1)
        // Sent on this socket, then the socket is lost before the room answers it.
        let seq = try r.save(RecordLogMutation(model: "Note", id: "r1", kind: .increment, fields: ["t": 1]))
        await until("sent") { r.connection.sent(seq) != nil }
        await lose(r)
        await reconnect(r, [H.row("r1", ["t": 2])], lsn: 2, sent: 1)
        await r.feed(Self.refusal(seq))
        await until("the resolver is asked") { held.events.count == 1 }
        XCTAssertEqual(held.events.first?.conflicts.first?.records.first?.reason, .ambiguous)

        held.answer([.mine(r.saveId(seq))])

        await until("sent once more") { r.connection.sent(seq + 1) != nil }
        let resend = try XCTUnwrap(r.connection.sent(seq + 1))
        XCTAssertEqual(resend["m"]?["kind"], "increment")
        XCTAssertEqual(resend["m"]?["fields"], ["t": 1])
        XCTAssertNil(resend["m"]?["condition"])
        await r.feed(H.results([H.result(3, "r1", ["t": 3], w: r.writer, seq: seq + 1)]))
        await until("the call returns") { r.outcomes.value[seq] != nil }
        if case .failure(let error)? = r.outcomes.value[seq] { XCTFail("the call threw \(error)") }
    }

    // MARK: - E16

    func testAConflictInOneDb3NeverReachesTheOthersListAndTheEventNamesItsDb3() async throws {
        let resolver = LockedBox<StaleWriteResolver?>(nil)
        let events = LockedBox<[StaleWriteConflictEvent]>([])
        struct Declined: Error {}
        resolver.withValue {
            $0 = { event in
                events.withValue { $0.append(event) }
                throw Declined()
            }
        }
        let shared = try await provider()
        let a = try await Rig(provider: shared, documentId: "01JD6918E16AAAAAAAAAAAAAAA", resolver: resolver)
        let b = try await Rig(provider: shared, documentId: "01JD6918E16BBBBBBBBBBBBBBB", resolver: resolver)
        for r in [a, b] {
            await open(r, [H.row("r1", ["title": "a0"])], lsn: 1)
            await lose(r)
        }
        let inA = try a.save(Self.patch("r1", ["title": "mine-a"]))
        let inB = try b.save(Self.patch("r1", ["title": "mine-b"]))
        // Only the first db3's record changed meanwhile.
        await reconnect(a, [H.row("r1", ["title": "theirs"])], lsn: 2, sent: 1)
        await reconnect(b, [], lsn: 1, sent: 1)

        await a.feed(Self.refusal(inA))
        await b.feed(Self.refusal(inB))

        await until("the first db3's save is listed") { a.outcomes.value[inA] != nil }
        XCTAssertEqual(events.value.map(\.documentId), [a.documentId], "the event names the db3 the conflict is in")
        XCTAssertEqual(events.value.first?.conflicts.map(\.saveId), [a.saveId(inA)])
        XCTAssertEqual(try a.binding.store.staleConflicts().map(\.saveId), [a.saveId(inA)])
        XCTAssertEqual(try b.binding.store.staleConflicts(), [], "never in the other db3's list")
        XCTAssertEqual(try b.binding.store.resolvingStaleConflicts(), [])
        await until("the other db3's save is re-sent") { b.connection.sent(2) != nil }
        XCTAssertEqual(b.connection.sent(2)?["m"]?["condition"], ["title": "a0"])
    }
}

import XCTest
@testable import JsBaoClient

/// #6918 edge E15 — over an in-memory SQLite store (`SQLiteStorageProvider(path: ":memory:")`),
/// a save listed in conflict is readable and answerable in the session that
/// listed it, driven by scripted room frames. A client configured with
/// `.memory` storage opens no db3 at all (`FORMAT2_STORAGE_UNAVAILABLE`,
/// `not-persistent`), so an in-memory SQLite store is the only in-memory
/// store a listed conflict can live in.
final class StaleWriteInMemoryHermeticTests: XCTestCase {
    typealias H = RecordLogReceiptHarness
    typealias Rig = StaleWriteResendSessionHermeticTests.Rig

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

    private static func opened(_ rows: [JSONValue], lsn: Int, lastSeq: Int = 0) -> [String: JSONValue] {
        var frame = H.opened(lsn: lsn, catchUp: .object([
            "mode": "inline", "rows": .array(rows), "gone": [], "lsn": .number(Double(lsn)), "upTo": .number(Double(lsn)),
        ]))
        frame["lastSeq"] = .number(Double(lastSeq))
        frame["wireVersion"] = 8
        return frame
    }

    func testOverAnInMemoryStoreAListedConflictIsReadableAndAnswerableInTheSessionThatListedIt() async throws {
        let provider = SQLiteStorageProvider(path: ":memory:")
        try await provider.initialize(namespace: "test")
        let r = try Rig(provider: provider)
        await r.newSession()
        XCTAssertNil(provider.databaseDirectory, "no file backs the store")
        await r.session.start()
        await r.feed(Self.opened([H.row("r1", ["title": "a0"])], lsn: 1))
        await until("open") { r.synced.value == 1 }
        await r.session.disconnected()
        r.state.forgetOpenSendTimes()
        let seq = try r.save(RecordLogMutation(model: "Note", id: "r1", kind: .patch, fields: ["title": "mine"]))
        await r.session.start()
        await r.feed(Self.opened([H.row("r1", ["title": "theirs"])], lsn: 2))
        await until("open again") { r.synced.value == 2 }
        await until("the save sent") { r.connection.sentSeqs().contains(seq) }

        await r.feed([
            "type": "record.refused", "seq": .number(Double(seq)), "code": "DOCUMENT_OFFLINE_WINDOW_EXPIRED", "scope": "writer",
            "from": .number(Double(seq)), "records": [],
        ])

        try await until("listed") { try r.binding.store.staleConflicts().count == 1 }
        let listed = try r.binding.store.staleConflicts()
        XCTAssertEqual(listed.first?.saveId, r.saveId(seq))
        XCTAssertEqual(listed.first?.records.first?.reason, .changed)
        XCTAssertEqual(listed.first?.records.first?.current?["title"], "theirs")
        XCTAssertEqual(try r.read("r1")?["title"], "theirs")

        try await r.session.resolveStaleWriteConflicts([.mine(r.saveId(seq))])

        await until("the answer is sent") { r.connection.sent(seq + 1) != nil }
        XCTAssertEqual(r.connection.sent(seq + 1)?["m"]?["fields"], ["title": "mine"])
        await r.feed(H.results([H.result(3, "r1", ["title": "mine"], w: r.writer, seq: seq + 1)]))
        XCTAssertEqual(try r.binding.store.staleConflicts(), [])
        XCTAssertEqual(try r.read("r1")?["title"], "mine")
    }
}

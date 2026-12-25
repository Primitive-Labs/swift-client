import XCTest
@testable import JsBaoClient

/// #6918 behavior 55 — the cost of stale-write recovery stays off the hot
/// path: a one-row commit, and the view refresh it makes, run no statement
/// against `record_log_sent`, `record_log_stale_bases`,
/// `record_log_stale_saves` or `record_log_stale_save_keys` while no
/// recovery is in progress. That holds on a db3 that reconnected with saves
/// still unacknowledged (their bases were captured at the open) as on one
/// with nothing pending. Driven by scripted room frames over a real store.
final class StaleWriteViewCostHermeticTests: XCTestCase {
    typealias H = RecordLogReceiptHarness
    typealias Rig = StaleWriteResendSessionHermeticTests.Rig

    private static let tables = ["record_log_sent", "record_log_stale_bases", "record_log_stale_saves", "record_log_stale_save_keys"]

    private var directories: [String] = []

    override func tearDown() {
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        super.tearDown()
    }

    private func rig() async throws -> Rig {
        let directory = NSTemporaryDirectory() + "/stale-view-cost-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let provider = SQLiteStorageProvider(path: directory + "/store.sqlite")
        try await provider.initialize(namespace: "test")
        let rig = try Rig(provider: provider)
        await rig.newSession()
        return rig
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

    /// The statements a one-row commit runs, and those that name one of the four tables.
    private func commitTouching(_ r: Rig, _ id: String) throws -> (all: [String], stale: [String]) {
        let statements = try RecordLogStatementsRun.during(r.provider) {
            _ = try r.binding.commit([RecordLogWrite(mutations: [RecordLogMutation(model: "Note", id: id, kind: .patch, fields: ["title": "x"])])])
        }
        return (statements, statements.filter { statement in Self.tables.contains { statement.contains($0) } })
    }

    func testAOneRowCommitAfterOpensThatCapturedBasesRunsNoStatementAgainstTheStaleTables() async throws {
        let r = try await rig()
        await r.session.start()
        await r.feed(Self.opened([H.row("r1", ["title": "a0"]), H.row("r2", ["title": "b0"])], lsn: 2))
        await until("open") { r.synced.value == 1 }
        await r.session.disconnected()
        r.state.forgetOpenSendTimes()
        // A save made offline: at the next open its record's base is captured.
        try r.save(RecordLogMutation(model: "Note", id: "r1", kind: .patch, fields: ["title": "mine"]))
        // Nobody else wrote meanwhile: the catch-up brings nothing.
        await r.session.start()
        await r.feed(Self.opened([], lsn: 2))
        await until("open again") { r.synced.value == 2 }
        let bases = try r.binding.store.readView { sql in
            try sql.first("SELECT COUNT(*) AS n FROM record_log_stale_bases WHERE doc_id = ?", [.text(H.documentId)])?["n"]
        }
        XCTAssertEqual(bases, .integer(1), "the open captured the save's base")
        // The socket drops again before the room answers: the next open finds the base an earlier one left.
        await r.session.disconnected()
        r.state.forgetOpenSendTimes()
        await r.session.start()
        await r.feed(Self.opened([], lsn: 2))
        await until("open a third time") { r.synced.value == 3 }

        let (all, stale) = try commitTouching(r, "r2")

        XCTAssertFalse(all.isEmpty, "the trace saw the commit")
        XCTAssertEqual(stale, [], "no statement against the four tables")
        XCTAssertEqual(try r.read("r2")?["title"], "x", "the commit's view refresh ran")
    }

    func testAOneRowCommitWithNothingPendingRunsNoStatementAgainstTheStaleTables() async throws {
        let r = try await rig()
        await r.session.start()
        await r.feed(Self.opened([H.row("r1", ["title": "a0"])], lsn: 1))
        await until("open") { r.synced.value == 1 }

        let (all, stale) = try commitTouching(r, "r1")

        XCTAssertFalse(all.isEmpty)
        XCTAssertEqual(stale, [])
    }
}

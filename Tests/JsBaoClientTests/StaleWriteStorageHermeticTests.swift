import XCTest
@testable import JsBaoClient

/// #6918 behaviors 7 and 8 — Swift storage version 14 (js-bao's 15).
///
/// - Behavior 7: a store at version 13 opens at 14 with `record_log_sent`,
///   `record_log_stale_bases`, `record_log_stale_saves`,
///   `record_log_stale_save_keys` and the by-record index, each with js-bao's
///   columns; no existing row is rewritten; a store at 14 runs no DDL.
/// - Behavior 8: the evict purge and the store reset remove a db3's rows from
///   all four tables (they are among the client tables).
final class StaleWriteStorageHermeticTests: XCTestCase {

    private var world: Db3DeviceIndexWorld!

    override func setUp() async throws {
        try await super.setUp()
        world = try await Db3DeviceIndexWorld.make("stale-storage")
    }

    override func tearDown() async throws {
        world?.remove()
        try await super.tearDown()
    }

    /// The four tables, in js-bao's `RECORD_LOG_CLIENT_TABLES` order.
    private static let staleTables = ["record_log_sent", "record_log_stale_bases", "record_log_stale_saves", "record_log_stale_save_keys"]

    /// `PRAGMA table_info` as `name type notnull default pk`.
    private func columns(_ table: String) throws -> [String] {
        try world.rows("PRAGMA table_info(\"\(table)\")").map {
            [
                $0["name"].stringValue ?? "", $0["type"].stringValue ?? "", String($0["notnull"].intValue ?? -1),
                $0["dflt_value"].stringValue ?? "-", String($0["pk"].intValue ?? -1),
            ].joined(separator: " ")
        }
    }

    private func assertStaleTables(file: StaticString = #filePath, line: UInt = #line) throws {
        // js-bao's DDL (packages/js-bao/src/record-log-client/schema.ts, storage version 15), column for column.
        XCTAssertEqual(try columns("record_log_sent"), [
            "doc_id TEXT 1 - 1", "writer TEXT 1 - 2", "sent_through INTEGER 1 0 0", "prior_through INTEGER 1 0 0",
        ], file: file, line: line)
        XCTAssertEqual(try columns("record_log_stale_bases"), [
            "doc_id TEXT 1 - 1", "_type TEXT 1 - 2", "_id TEXT 1 - 3", "base TEXT 0 - 0", "expected TEXT 0 - 0",
        ], file: file, line: line)
        XCTAssertEqual(try columns("record_log_stale_saves"), [
            "doc_id TEXT 1 - 1", "save_id TEXT 1 - 2", "ord INTEGER 1 - 0", "writer TEXT 1 - 0", "entry TEXT 1 - 0",
            "uncertain INTEGER 1 0 0", "state TEXT 1 - 0", "seq INTEGER 0 - 0", "detail TEXT 0 - 0",
        ], file: file, line: line)
        XCTAssertEqual(try columns("record_log_stale_save_keys"), [
            "doc_id TEXT 1 - 1", "save_id TEXT 1 - 2", "_type TEXT 1 - 3", "_id TEXT 1 - 4",
        ], file: file, line: line)
        XCTAssertEqual(
            try world.rows("PRAGMA index_info('record_log_stale_save_keys_by_record')").compactMap { $0["name"].stringValue },
            ["doc_id", "_type", "_id"], file: file, line: line
        )
    }

    func testAFreshStoreIsAtVersion14WithJsBaosFourTables() throws {
        try world.store("db3-a")
        XCTAssertEqual(RecordLogSchema.storageVersion, 14)
        XCTAssertEqual(try world.version(), "14")
        try assertStaleTables()
        XCTAssertEqual(Array(RecordLogSchema.clientTables.suffix(4)), Self.staleTables)
    }

    func testAStoreAtVersion13OpensAt14WithNoRowRewrittenAndAStoreAt14RunsNoDDL() throws {
        let store = try world.store("db3-a")
        try world.seed("db3-a", "Note", [["id": "n1", "title": "a", "tags": ["x"]], ["id": "n2", "n": 2]])
        try world.commit("db3-a", [RecordLogMutation(model: "Note", id: "n3", kind: .create, fields: ["title": "mine"])])
        _ = store
        // The store as version 13 left it: no stale table, version 13.
        for table in Self.staleTables { try world.exec("DROP TABLE IF EXISTS \(table)") }
        try world.exec("UPDATE record_log_meta SET value = '13' WHERE key = 'storage_version'")
        let snapshot = """
            SELECT 'rows' AS t, _type || '/' || _id || ':' || hex(_data) AS v, rowid AS r FROM record_log_rows
            UNION ALL SELECT 'view', _type || '/' || _id || ':' || hex(_data), rowid FROM record_log_view
            UNION ALL SELECT 'pending', writer || '/' || seq || ':' || entry, rowid FROM record_log_pending
            UNION ALL SELECT 'writers', writer || '/' || next_seq, rowid FROM record_log_writers
            ORDER BY 1, 3
            """
        let before = try world.rows(snapshot).map { "\($0["t"].stringValue ?? "") \($0["r"].intValue ?? 0) \($0["v"].stringValue ?? "")" }
        XCTAssertEqual(before.filter { $0.hasPrefix("pending") }.count, 1)

        let trace = try RecordLogStatementTrace.install(on: world.provider, self)
        try world.reopen("db3-a").initialize()
        XCTAssertEqual(try world.version(), "14")
        try assertStaleTables()
        let after = try world.rows(snapshot).map { "\($0["t"].stringValue ?? "") \($0["r"].intValue ?? 0) \($0["v"].stringValue ?? "")" }
        XCTAssertEqual(after, before, "no existing row is rewritten")
        XCTAssertFalse(trace.statements.contains { $0.contains("UPDATE record_log_rows") || $0.contains("UPDATE record_log_view") })

        // At 14 an open runs no DDL: one version read and one probe.
        trace.clear()
        try world.reopen("db3-a").initialize()
        XCTAssertFalse(trace.statements.contains { $0.contains("CREATE") || $0.contains("ALTER") || $0.contains("DROP") },
                       "\(trace.statements)")
    }

    /// Rows for `documentId` in each of the four tables.
    private func fill(_ documentId: String) throws {
        let doc = Format2SqlValue.text(documentId)
        try world.exec("INSERT INTO record_log_sent (doc_id, writer, sent_through, prior_through) VALUES (?, 'w1', 3, 1)", [doc])
        try world.exec("INSERT INTO record_log_stale_bases (doc_id, _type, _id, base, expected) VALUES (?, 'Note', 'n1', '{}', '{}')", [doc])
        try world.exec(
            "INSERT INTO record_log_stale_saves (doc_id, save_id, ord, writer, entry, state) VALUES (?, 'w1:1', 1, 'w1', '{}', 'conflict')", [doc]
        )
        try world.exec("INSERT INTO record_log_stale_save_keys (doc_id, save_id, _type, _id) VALUES (?, 'w1:1', 'Note', 'n1')", [doc])
    }

    private func counts(_ documentId: String) throws -> [Int] {
        try Self.staleTables.map {
            try world.rows("SELECT COUNT(*) AS n FROM \($0) WHERE doc_id = ?", [.text(documentId)]).first?["n"].intValue ?? -1
        }
    }

    func testTheEvictPurgeRemovesADb3sRowsFromTheFourTables() throws {
        let store = try world.store("db3-a")
        try world.store("db3-b")
        try fill("db3-a")
        try fill("db3-b")
        XCTAssertEqual(try counts("db3-a"), [1, 1, 1, 1])

        XCTAssertTrue(try store.purge(force: true).purged)
        XCTAssertEqual(try counts("db3-a"), [0, 0, 0, 0])
        XCTAssertEqual(try counts("db3-b"), [1, 1, 1, 1], "another db3 is untouched")
    }
}

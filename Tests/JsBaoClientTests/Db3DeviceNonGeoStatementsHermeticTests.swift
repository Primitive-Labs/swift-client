import XCTest
import JsBaoSQLite
@testable import JsBaoClient

/// #6589 behavior 37 (pin) — a read with no geo operator, and a write to a
/// store holding no geo index, runs exactly the statements it ran before the
/// Swift store learned geo: the same text, the same bindings, the read
/// transaction opened where it was.
///
/// `tests/fixtures/db3-geo/non-geo-swift-statements-6589.json` was recorded
/// on the tree before any geo change (`NON_GEO_STATEMENTS_RECORD=1` writes
/// it again). Reads are recorded with their bindings expanded; the local
/// commit's statements bind a minted writer and the clock, so they are
/// recorded as written.
final class Db3DeviceNonGeoStatementsHermeticTests: XCTestCase {

    private typealias Support = Db3VectorTestSupport

    private static let fixturePath = "tests/fixtures/db3-geo/non-geo-swift-statements-6589.json"
    private static let db3 = "01JD6589N0NGE0STATEMENTS0A"
    private static let local = "01JD6589N0NGE0STATEMENTS0B"
    private static let dims = 4
    private static let encoding = VectorEncoding(dims: dims, element: .f32)

    private var worlds: [Db3DeviceIndexWorld] = []

    override func tearDown() {
        for world in worlds { world.remove() }
        worlds = []
        super.tearDown()
    }

    /// Every statement one provider's connection runs while recording, as
    /// SQLite expands it (`expanded`) or as written.
    private final class Trace: @unchecked Sendable {
        let expanded: Bool
        private let lock = NSLock()
        private var _statements: [String] = []
        init(expanded: Bool) { self.expanded = expanded }
        var statements: [String] { lock.withLock { _statements } }
        func ran(_ text: String) { lock.withLock { _statements.append(text) } }
    }

    private func recording(_ provider: SQLiteStorageProvider, expanded: Bool, _ body: () throws -> Void) throws -> [String] {
        let trace = Trace(expanded: expanded)
        let context = Unmanaged.passRetained(trace).toOpaque()
        defer { Unmanaged<Trace>.fromOpaque(context).release() }
        _ = try provider.withRecordLogConnection { connection in
            sqlite3_trace_v2(connection.rawHandle, UInt32(SQLITE_TRACE_STMT), { _, context, statement, text in
                guard let context else { return 0 }
                let trace = Unmanaged<Trace>.fromOpaque(context).takeUnretainedValue()
                if trace.expanded, let statement, let expanded = sqlite3_expanded_sql(OpaquePointer(statement)) {
                    trace.ran(String(cString: expanded))
                    sqlite3_free(expanded)
                } else if let text {
                    trace.ran(String(cString: text.assumingMemoryBound(to: CChar.self)))
                }
                return 0
            }, context)
        }
        defer { _ = try? provider.withRecordLogConnection { sqlite3_trace_v2($0.rawHandle, 0, nil, nil) } }
        try body()
        return trace.statements.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private final class Target: IncludeTarget {
        let modelName: String
        init(_ modelName: String) { self.modelName = modelName }
        func query(_ filter: DocumentFilter?, options: QueryOptions?) throws -> [[String: JSONValue]] { [] }
    }

    /// The statements of each read and write, by name, over a db3 with a
    /// scalar, a text and a vector index and no geo index.
    private func recorded() async throws -> [String: [String]] {
        let world = try await Db3DeviceIndexWorld.make("non-geo-statements")
        worlds.append(world)
        let store = try world.store(Self.db3)
        try world.seed(Self.db3, "Note", try (0..<12).map { n in
            let vector: [Float] = [Float(n % 4), Float(n % 3), 1, Float(n) / 12]
            return [
                "id": .string(String(format: "n%03d", n)), "title": .string("t\(n % 3)"), "n": .number(Double(n)),
                "body": .string(n % 2 == 0 ? "alpha beta" : "gamma"),
                "embedding": .string(try VectorCodec.encode(vector, encoding: Self.encoding)),
            ]
        })
        try world.seed(Self.db3, "Comment", (0..<6).map { n in
            ["id": .string("c\(n)"), "noteId": .string(String(format: "n%03d", n % 3)), "text": .string("c\(n)")]
        })
        try store.syncIndexes([
            RecordLogIndexEntry(name: "idx_records_note_title", model: "Note", fields: ["title"], unique: false),
            RecordLogIndexEntry(name: "idx_text_note", model: "Note", fields: ["body"], unique: false, kind: .text, on: .both),
            Support.vectorEntry("Note", "embedding", Self.encoding),
        ])
        let local = try world.store(Self.local, localOnly: true)
        _ = local
        let reader = RecordLogViewReader(store: store, documents: [Self.db3])
        var out: [String: [String]] = [:]
        let p = world.provider
        out["query"] = try recording(p, expanded: true) {
            _ = try store.queryView("Note", ["n": ["$gt": 3]], options: QueryOptions(limit: 4))
        }
        let first = try store.queryView("Note", ["n": ["$gt": 3]], options: QueryOptions(limit: 4))
        out["query-next-page"] = try recording(p, expanded: true) {
            var options = QueryOptions(limit: 4)
            options.cursor = first.nextCursor
            _ = try store.queryView("Note", ["n": ["$gt": 3]], options: options)
        }
        out["query-or"] = try recording(p, expanded: true) {
            _ = try store.queryView("Note", ["$or": [["title": "t1"], ["n": ["$lte": 2]]]], options: QueryOptions(limit: 20))
        }
        out["count"] = try recording(p, expanded: true) {
            _ = try store.countView("Note", ["title": "t1"])
        }
        out["aggregate"] = try recording(p, expanded: true) {
            _ = try reader.aggregate(
                "Note", AggregateOptions(groupBy: [.field("title")], operations: [AggregateOperation(type: .count)], filter: ["n": ["$gte": 2]]),
                setFields: []
            )
        }
        out["include"] = try recording(p, expanded: true) {
            _ = try reader.page(
                "Note", ["n": ["$lt": 3]], options: QueryOptions(limit: 3), shape: .stored,
                include: [Include(type: .hasMany, target: Target("Comment"), foreignKey: "noteId", resultKey: "comments")]
            )
        }
        out["search"] = try recording(p, expanded: true) {
            _ = try store.queryView("Note", ["$search": "alpha"], options: QueryOptions(limit: 5))
        }
        out["search-count"] = try recording(p, expanded: true) {
            _ = try store.countView("Note", ["$search": "alpha"])
        }
        let near: DocumentFilter = ["$near": ["field": "embedding", "vector": [1, 1, 1, 0.5], "k": 3]]
        out["near"] = try recording(p, expanded: true) {
            _ = try store.queryView("Note", near)
        }
        out["near-count"] = try recording(p, expanded: true) {
            _ = try store.countView("Note", near)
        }
        out["commit"] = try recording(p, expanded: false) {
            try world.commit(Self.local, [
                RecordLogMutation(model: "Note", id: "l1", kind: .create, fields: ["title": "local", "n": 1]),
            ])
            try world.commit(Self.local, [RecordLogMutation(model: "Note", id: "l1", kind: .patch, fields: ["n": 2])])
            try world.commit(Self.local, [RecordLogMutation(model: "Note", id: "l1", kind: .delete)])
        }
        return out
    }

    func testNonGeoReadsAndWritesRunTheStatementsRecordedBeforeGeo() async throws {
        try XCTSkipUnless(ClientSourceText.isMonorepoCheckout, "the pinned statements are a repo-root fixture")
        let recorded = try await recorded()
        let json = JSONValue.object(recorded.mapValues { .array($0.map { .string($0) }) })
        if ProcessInfo.processInfo.environment["NON_GEO_STATEMENTS_RECORD"] == "1" {
            let url = ClientSourceText.repoRoot.appendingPathComponent(Self.fixturePath)
            try (RecordLogJSON.text(json) + "\n").write(to: url, atomically: true, encoding: .utf8)
            return
        }
        let pinned = try XCTUnwrap(JSONValue(jsonText: try ClientSourceText.repoFile(Self.fixturePath))?.objectValue)
        XCTAssertEqual(Set(pinned.keys), Set(recorded.keys))
        for (name, statements) in recorded.sorted(by: { $0.key < $1.key }) {
            let held = pinned[name]?.arrayValue?.compactMap(\.stringValue) ?? []
            XCTAssertEqual(statements, held, "\(name) runs other statements than before geo")
        }
        // Nothing of the geo family is read or written by any of them.
        XCTAssertFalse(recorded.values.joined().contains { $0.contains("idx_record_log_geo_") || $0.lowercased().contains("rtree") })
    }
}

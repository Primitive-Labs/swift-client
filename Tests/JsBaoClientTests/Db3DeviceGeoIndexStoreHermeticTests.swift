import XCTest
import JsBaoSQLite
@testable import JsBaoClient

/// Helpers for the Swift store's geo index suites (#6589).
enum Db3GeoStoreFixture {
    /// A geo entry as `GET db3/:id/indexes` lists one; `on: nil` lists none.
    static func entry(_ field: String = "at", model: String = "Place", on: Db3IndexPlacement? = .both, name: String? = nil, fields: [String]? = nil) -> RecordLogIndexEntry {
        var json: [String: JSONValue] = [
            "name": .string(name ?? "idx_geo_\(model.lowercased())_\(field.lowercased())"), "model": .string(model),
            "fields": .array((fields ?? [field]).map { .string($0) }), "unique": false, "kind": "geo",
        ]
        if let on { json["on"] = .string(on.rawValue) }
        return RecordLogIndexEntry(json: .object(json))!
    }

    /// The R*Tree name the device keeps `documentId`'s geo index on `model.field` in.
    static func table(_ documentId: String, _ model: String = "Place", _ field: String = "at") -> String {
        "idx_record_log_geo_\(documentId.utf16.count)_\(documentId.lowercased())_\(model.utf16.count)_\(model.lowercased())_\(field.utf16.count)_\(field.lowercased())"
    }

    /// Every schema object of the geo family, `type name`, sorted.
    static func objects(_ world: Db3DeviceIndexWorld) throws -> [String] {
        try world.rows(#"SELECT type, name FROM sqlite_master WHERE name LIKE 'idx\_record\_log\_geo\_%' ESCAPE '\' ORDER BY type, name"#)
            .map { "\($0["type"].stringValue ?? "") \($0["name"].stringValue ?? "")" }
    }

    /// The objects one geo R*Tree brings: its triggers, itself and its shadow tables.
    static func objectsOf(_ table: String) -> [String] {
        ["table \(table)", "table \(table)_node", "table \(table)_parent", "table \(table)_rowid",
         "trigger \(table)__d", "trigger \(table)__i", "trigger \(table)__u"].sorted()
    }

    /// The ids `table` holds, as the view's `_id`s, sorted.
    static func indexed(_ world: Db3DeviceIndexWorld, _ table: String) throws -> [String] {
        try world.rows("SELECT v._id AS id FROM record_log_view v JOIN \"\(table)\" g ON g.id = v.rowid ORDER BY v._id")
            .compactMap { $0["id"].stringValue }
    }

    /// The cache's geo pointer of `documentId`'s entry on `model.field`.
    static func pointer(_ world: Db3DeviceIndexWorld, _ documentId: String, _ model: String = "Place", _ field: String = "at") throws -> String? {
        try world.rows(
            "SELECT geo FROM record_log_indexes WHERE doc_id = ? AND model = ? AND fields = ? AND kind = 'geo'",
            [.text(documentId), .text(model), .text("[\"\(field)\"]")]
        ).first?["geo"].stringValue
    }

    static func place(_ id: String, _ lat: Double, _ lng: Double, _ extra: [String: JSONValue] = [:]) -> JSONValue {
        var row = extra
        row["id"] = .string(id)
        row["at"] = ["lat": .number(lat), "lng": .number(lng)]
        return .object(row)
    }

    /// Deny `CREATE VIRTUAL TABLE … USING rtree` on `world`'s connection until `allow` runs, as a full disk refuses a build.
    static func denyRtree(_ world: Db3DeviceIndexWorld) throws -> () -> Void {
        _ = try world.provider.withRecordLogConnection { connection in
            sqlite3_set_authorizer(connection.rawHandle, { _, action, _, module, _, _ in
                guard action == SQLITE_CREATE_VTABLE, let module, String(cString: module) == "rtree" else { return SQLITE_OK }
                return SQLITE_DENY
            }, nil)
        }
        return { _ = try? world.provider.withRecordLogConnection { sqlite3_set_authorizer($0.rawHandle, nil, nil) } }
    }
}

/// #6589 behaviors 1 to 6 and 8 to 12, edge cases E1, E5, E8 and E10 — the
/// Swift store keeps one R*Tree per (db3, model, field) for each geo entry
/// placed on the device, named `idx_record_log_geo_<len>_<db3>_<len>_<model>_<len>_<field>`,
/// `rtree(id, minLat, maxLat, minLng, maxLng)` keyed by the view rowid, kept
/// by three triggers on `record_log_view` (js-bao's text for text), equal to
/// the rows across every store path, listed in the local index status with
/// `skipped`, under the device's policy.
final class Db3DeviceGeoIndexStoreHermeticTests: XCTestCase {

    private typealias G = Db3GeoStoreFixture

    private var worlds: [Db3DeviceIndexWorld] = []

    override func tearDown() {
        for world in worlds { world.remove() }
        worlds = []
        super.tearDown()
    }

    private func world(_ label: String, logger: Logger? = nil) async throws -> Db3DeviceIndexWorld {
        let world = try await Db3DeviceIndexWorld.make("geo-\(label)", logger: logger)
        worlds.append(world)
        return world
    }

    private func status(_ store: RecordLogStore, _ name: String = "idx_geo_place_at") throws -> Db3LocalIndex? {
        try store.localIndexes().first { $0.name == name }
    }

    /// The places every suite seeds: three points, `null`, an absent field, a non-point object and a string.
    private func seedPlaces(_ world: Db3DeviceIndexWorld, _ documentId: String = "db3-a") throws {
        try world.seed(documentId, "Place", [
            G.place("p1", 38.7223, -9.1393), G.place("p2", 41.1579, -8.6291), G.place("p3", -33.8688, 151.2093),
            ["id": "p4", "at": .null], ["id": "p5", "name": "nowhere"], ["id": "p6", "at": ["lat": 1]], ["id": "p7", "at": "38,-9"],
        ])
    }

    // MARK: - Behavior 1, E1: built from the view

    func testAGeoEntryPlacedOnTheDeviceIsCachedAndBuiltWithJsBaosTreeAndTriggers() async throws {
        let world = try await world("build", logger: Logger(level: .info))
        let store = try world.store("db3-a")
        try seedPlaces(world)
        try world.seed("db3-a", "Spot", [["id": "s1", "loc": ["lat": 1, "lng": 2]]])
        try world.seed("db3-a", "Cafe", [["id": "c1", "at": ["lat": 3, "lng": 4]]])
        let lines = try Db3TextIndexFixture.logged {
            try store.syncIndexes([G.entry(on: .both), G.entry("loc", model: "Spot", on: .device), G.entry(model: "Cafe", on: nil)])
        }
        let table = G.table("db3-a")
        XCTAssertEqual(try G.pointer(world, "db3-a"), table)
        XCTAssertEqual(try G.pointer(world, "db3-a", "Spot", "loc"), G.table("db3-a", "Spot", "loc"))
        XCTAssertEqual(try G.pointer(world, "db3-a", "Cafe"), G.table("db3-a", "Cafe"))
        XCTAssertEqual(
            try world.rows("SELECT sql FROM sqlite_master WHERE name = ?", [.text(table)]).first?["sql"].stringValue,
            "CREATE VIRTUAL TABLE \"\(table)\" USING rtree(id, minLat, maxLat, minLng, maxLng)"
        )
        XCTAssertEqual(
            try G.objects(world),
            (G.objectsOf(table) + G.objectsOf(G.table("db3-a", "Spot", "loc")) + G.objectsOf(G.table("db3-a", "Cafe"))).sorted {
                let a = $0.split(separator: " "), b = $1.split(separator: " ")
                return (a[0], a[1]) < (b[0], b[1])
            }
        )
        // One entry per row holding a point, its id the view's rowid.
        XCTAssertEqual(try G.indexed(world, table), ["p1", "p2", "p3"])
        XCTAssertEqual(
            try world.rows("SELECT COUNT(*) AS n FROM \"\(table)\" g JOIN record_log_view v ON v.rowid = g.id WHERE v.doc_id = 'db3-a' AND v._type = 'Place'")
                .first?["n"].intValue, 3
        )
        XCTAssertEqual(try world.drift(), [])
        // js-bao's trigger text, for the insert.
        let insert = try XCTUnwrap(world.rows("SELECT sql FROM sqlite_master WHERE name = ?", [.text("\(table)__i")]).first?["sql"].stringValue)
        XCTAssertTrue(insert.hasPrefix("CREATE TRIGGER \"\(table)__i\" AFTER INSERT ON record_log_view WHEN NEW.doc_id = 'db3-a' AND NEW._type = 'Place'\nBEGIN\n"), insert)
        XCTAssertTrue(insert.contains("INSERT INTO \"\(table)\" (id, minLat, maxLat, minLng, maxLng) SELECT NEW.rowid, "), insert)
        // One line per build, with the rows read, those left out and the time.
        let built = lines.filter { $0.message.contains("geo index idx_geo_place_at on Place.at built") }.map(\.message)
        XCTAssertEqual(built.count, 1, "\(lines.map(\.message))")
        XCTAssertNotNil(built.first?.range(of: #"^\[record-log\] db3-a: geo index idx_geo_place_at on Place\.at built from 7 rows \(4 skipped\) in [0-9.]+ ms\.$"#, options: .regularExpression), built.first ?? "")

        // E1: coordinates no 32-bit float holds, 180 and -180, and -0, each inside its own bounds.
        let edges: [(String, Double, Double)] = [("e1", 1e-40, -1e-39), ("e2", 10, 180), ("e3", 10, -180), ("e4", -0.0, -0.0), ("e5", 45.0000001, 7.0000001)]
        try world.seed("db3-a", "Place", edges.map { G.place($0.0, $0.1, $0.2) })
        for (id, lat, lng) in edges {
            let hit = try world.rows(
                "SELECT v._id AS id FROM \"\(table)\" g JOIN record_log_view v ON v.rowid = g.id WHERE g.minLat <= ? AND g.maxLat >= ? AND g.minLng <= ? AND g.maxLng >= ?",
                [.real(lat), .real(lat), .real(lng), .real(lng)]
            ).compactMap { $0["id"].stringValue }
            XCTAssertTrue(hit.contains(id), "\(id) (\(lat), \(lng)) lies inside its stored bounds: \(hit)")
        }
        XCTAssertEqual(try world.drift(), [])
    }

    // MARK: - Behaviors 2, 3: what is skipped

    func testAServerPlacedGeoEntryIsSkippedAndOneOnTheDeviceIsNot() async throws {
        let world = try await world("skips")
        let store = try world.store("db3-a")
        try store.syncIndexes([G.entry(on: .server, name: "idx_geo_place_home", fields: ["home"]), G.entry(on: .both)])
        XCTAssertEqual(try store.localIndexSkips(), [
            Db3SkippedIndex(name: "idx_geo_place_home", model: "Place", fields: ["home"], kind: .geo, on: .server, reason: RecordLogIndexes.skipServerOnly),
        ])
        XCTAssertEqual(try store.localIndexes().map(\.name), ["idx_geo_place_at"])
        XCTAssertEqual(try G.objects(world), G.objectsOf(G.table("db3-a")))
    }

    func testAGeoEntryOverSeveralFieldsOrNotAnIdentifierIsSkippedWithWhyAndAWarning() async throws {
        let world = try await world("bad", logger: Logger(level: .info))
        let store = try world.store("db3-a")
        try seedPlaces(world)
        let lines = try Db3TextIndexFixture.logged {
            try store.syncIndexes([
                G.entry(name: "idx_geo_two", fields: ["at", "home"]), G.entry("a-t", name: "idx_geo_dash"), G.entry(model: "Pla ce", name: "idx_geo_space"),
            ])
        }
        let skips = try store.localIndexSkips()
        XCTAssertEqual(skips.map(\.name), ["idx_geo_dash", "idx_geo_space", "idx_geo_two"])
        XCTAssertEqual(skips.map(\.reason), ["field 'a-t' is not an identifier", "model 'Pla ce' is not an identifier", "a geo index covers one field"])
        XCTAssertEqual(lines.filter { $0.level == .warn }.count, 3, "\(lines.map(\.message))")
        XCTAssertTrue(lines.contains { $0.message == "[record-log] db3-a: geo index 'idx_geo_two' skipped: a geo index covers one field; geo queries on it are refused." })
        XCTAssertEqual(try G.objects(world), [])
        XCTAssertEqual(try store.localIndexes(), [])
    }

    // MARK: - Behavior 4: local writes

    func testLocalWritesKeepTheIndexEqualToARebuild() async throws {
        let world = try await world("writes")
        let store = try world.store("db3-a")
        try store.syncIndexes([G.entry()])
        let table = G.table("db3-a")
        func step(_ name: String, _ mutations: [RecordLogMutation], file: StaticString = #filePath, line: UInt = #line) throws {
            try world.commit("db3-a", mutations)
            XCTAssertEqual(try world.drift(), [], name, file: file, line: line)
        }
        let at = { (lat: Double, lng: Double) -> JSONValue in ["lat": .number(lat), "lng": .number(lng)] }
        try step("a create", [RecordLogMutation(model: "Place", id: "a", kind: .create, fields: ["at": at(1, 2), "name": "a"])])
        try step("another create", [RecordLogMutation(model: "Place", id: "b", kind: .create, fields: ["at": at(3, 4)])])
        XCTAssertEqual(try G.indexed(world, table), ["a", "b"])
        try step("a patch of the geo field", [RecordLogMutation(model: "Place", id: "a", kind: .patch, fields: ["at": at(5, 6)])])
        try step("a patch of another field", [RecordLogMutation(model: "Place", id: "a", kind: .patch, fields: ["name": "moved"])])
        try step("a patch to null", [RecordLogMutation(model: "Place", id: "b", kind: .patch, fields: ["at": .null])])
        XCTAssertEqual(try G.indexed(world, table), ["a"])
        try step("a delete", [RecordLogMutation(model: "Place", id: "a", kind: .delete)])
        XCTAssertEqual(try G.indexed(world, table), [])
        // A non-point value planted in the view, then a point again.
        try step("a create", [RecordLogMutation(model: "Place", id: "c", kind: .create, fields: ["at": at(7, 8)])])
        try world.exec("UPDATE record_log_view SET _data = jsonb_set(_data, '$.at', json('{\"lat\":7}')) WHERE doc_id = 'db3-a' AND _id = 'c'")
        XCTAssertEqual(try world.drift(), [], "a planted non-point")
        XCTAssertEqual(try G.indexed(world, table), [])
        try step("a point again", [RecordLogMutation(model: "Place", id: "c", kind: .patch, fields: ["at": at(9, 10)])])
        XCTAssertEqual(try G.indexed(world, table), ["c"])
    }

    // MARK: - Behavior 5: every store path

    private func place(_ id: String, _ lat: Double, _ lng: Double) -> RecordLogCatchUpRow {
        RecordLogCatchUpRow(model: "Place", id: id, row: ["id": .string(id), "at": ["lat": .number(lat), "lng": .number(lng)]])
    }

    func testEveryStorePathKeepsTheGeoIndexEqualToARebuild() async throws {
        let world = try await world("paths")
        let store = try world.store("db3-a", constraints: [RecordLogConstraint(model: "Place", name: "slug_unique", fields: ["slug"])])
        let writer = world.writer("db3-a")
        try store.syncIndexes([G.entry()])
        let other = try world.store("db3-b")
        try other.syncIndexes([G.entry()])
        let table = G.table("db3-a")
        func rebuilt(_ step: String, file: StaticString = #filePath, line: UInt = #line) throws {
            XCTAssertEqual(try world.drift(), [], step, file: file, line: line)
        }

        // Catch-up pages and results.
        try store.beginCatchUp(writer: writer, full: false)
        _ = try store.applyCatchUpPage(writer: writer, rows: [place("c1", 1, 1), place("c2", 2, 2)], lsn: 30)
        _ = try store.completeCatchUp(writer: writer, lsn: 30, at: 1)
        try rebuilt("a catch-up page and its completion")
        try world.seed("db3-a", "Place", [G.place("c1", 3, 3), G.place("r1", 4, 4)])
        try rebuilt("results")

        // A load merged, then refreshed.
        for (mode, session) in [(RecordLogLoadMode.merge, "LMERGE"), (.refresh, "LREFRESH")] {
            let attempt = try store.beginReceipt(writer: writer, kind: .load, id: session).attempt
            _ = try store.applyLoadChunk(writer: writer, sessionId: session, attempt: attempt, model: "Place", lines: [
                RecordLogLoadLine(id: "l1", patch: ["at": ["lat": 5, "lng": mode == .merge ? 5 : 6]]),
                RecordLogLoadLine(id: "c2", patch: ["at": .null]),
            ])
            try rebuilt("a \(mode.rawValue) chunk")
            _ = try store.completeLoad(writer: writer, sessionId: session, attempt: attempt, mode: mode, models: ["Place"])
            try rebuilt("a \(mode.rawValue) completion")
        }

        // A segment chunk with corrections, and its completion.
        let generation = try XCTUnwrap(try store.beginFencedCatchUp(writer: writer, full: true))
        _ = try store.applySegmentChunk(writer: writer, generation: generation, rows: [place("s1", 6, 6), place("c2", 7, 7)])
        _ = try store.applySegmentCorrections(writer: writer, generation: generation, lines: [
            RecordLogCorrection(model: "Place", id: "s2", row: ["id": "s2", "at": ["lat": 8, "lng": 8]]),
        ])
        try rebuilt("a segment chunk and corrections")
        _ = try store.completeCatchUp(writer: writer, lsn: 40, full: true, generation: generation, at: 2)
        try rebuilt("the segment's completion")

        // A staged replacement begun over a pending guess, and completed.
        try world.commit("db3-a", [RecordLogMutation(model: "Place", id: "p", kind: .create, fields: ["at": ["lat": 9, "lng": 9], "slug": "s-p"])])
        let staged = try XCTUnwrap(try store.beginFencedCatchUp(writer: writer, full: true))
        _ = try store.applySegmentChunk(writer: writer, generation: staged, rows: [place("r9", 10, 10)])
        try rebuilt("a staged chunk")
        _ = try store.completeCatchUp(writer: writer, lsn: 50, full: true, generation: staged, at: 3)
        try rebuilt("the staged completion")
        XCTAssertEqual(try G.indexed(world, table), ["p", "r9"])

        // A withdrawn guess leaves the view, and the index with it.
        let pending = try XCTUnwrap(try store.pendingOf(writer).last { $0.keys.contains(RecordLogRecordKey(model: "Place", id: "p")) })
        _ = try store.refused(writer: writer, refusal: RecordLogRefusal(
            seq: pending.seq, code: "DOCUMENT_CONSTRAINT_VIOLATED", scope: .record, from: pending.seq,
            records: [RecordLogRefusedRecord(model: "Place", id: "p", from: pending.seq)]
        ))
        try rebuilt("a withdrawn guess")
        XCTAssertEqual(try G.indexed(world, table), ["r9"])

        // The bulk shape: view rows deleted, then inserted again from the confirmed rows.
        try world.exec("DELETE FROM record_log_view WHERE doc_id = 'db3-a' AND _type = 'Place' AND _id = 'r9'")
        try rebuilt("the bulk shape's delete")
        try world.exec(
            "INSERT INTO record_log_view (doc_id, _type, _id, _data) SELECT doc_id, _type, _id, _data FROM record_log_rows WHERE doc_id = 'db3-a' AND _type = 'Place' AND _id = 'r9'"
        )
        try rebuilt("the bulk shape's insert")
        XCTAssertEqual(try G.indexed(world, table), ["r9"])

        // Another model's and another db3's writes leave the index as it was.
        let held = try world.rows("SELECT * FROM \"\(table)\" ORDER BY id").map(\.columns)
        try world.commit("db3-a", [RecordLogMutation(model: "Spot", id: "t1", kind: .create, fields: ["at": ["lat": 1, "lng": 1]])])
        try world.seed("db3-b", "Place", [G.place("o1", 11, 11)])
        XCTAssertEqual(try world.rows("SELECT * FROM \"\(table)\" ORDER BY id").map(\.columns), held)
        XCTAssertEqual(try G.indexed(world, G.table("db3-b")), ["o1"])
        try rebuilt("another model's and another db3's writes")

        // A purge drops its db3's geo objects and leaves another's, whose triggers still fire.
        XCTAssertTrue(try store.purge(force: true).purged)
        XCTAssertEqual(try G.objects(world), G.objectsOf(G.table("db3-b")))
        try world.seed("db3-b", "Place", [G.place("o2", 12, 12)])
        XCTAssertEqual(try G.indexed(world, G.table("db3-b")), ["o1", "o2"])
        try rebuilt("after the purge")
    }

    // MARK: - Behavior 6: kept across a restart, rebuilt when it drifts

    func testAReopenedStoreHoldsTheIndexAndOneGoneOrChangedIsRebuiltAtTheNextReconcile() async throws {
        let world = try await world("reopen")
        let store = try world.store("db3-a")
        try seedPlaces(world)
        try store.syncIndexes([G.entry()])
        let table = G.table("db3-a")
        let objects = try world.objects()
        let trace = try RecordLogStatementTrace.install(on: world.provider, self)
        let reopened = try world.reopen("db3-a")
        try reopened.syncIndexes(nil)
        XCTAssertFalse(trace.statements.contains { $0.contains("USING rtree") || $0.contains("CREATE TRIGGER") }, "\(trace.statements)")
        XCTAssertEqual(try world.objects(), objects)
        XCTAssertEqual(try status(reopened)?.status, .built)

        // Removed by hand: rebuilt at the next reconcile, under the same name.
        try world.exec("DROP TABLE \"\(table)\"")
        try reopened.syncIndexes(nil)
        XCTAssertEqual(try G.objects(world), G.objectsOf(table))
        XCTAssertEqual(try G.indexed(world, table), ["p1", "p2", "p3"])
        XCTAssertEqual(try world.drift(), [])

        // A trigger whose text is not today's: rebuilt too.
        try world.exec("DROP TRIGGER \"\(table)__u\"")
        try world.exec("CREATE TRIGGER \"\(table)__u\" AFTER UPDATE OF _data ON record_log_view WHEN OLD.doc_id = 'db3-a' BEGIN SELECT 1; END")
        try reopened.syncIndexes(nil)
        let update = try world.rows("SELECT sql FROM sqlite_master WHERE name = ?", [.text("\(table)__u")]).first?["sql"].stringValue ?? ""
        XCTAssertTrue(update.contains("DELETE FROM \"\(table)\" WHERE id = OLD.rowid"), update)
        try world.commit("db3-a", [RecordLogMutation(model: "Place", id: "p1", kind: .patch, fields: ["at": ["lat": 1, "lng": 1]])])
        XCTAssertEqual(try world.drift(), [])
    }

    // MARK: - Behavior 8: a store the previous client left

    func testAGeoEntryThePreviousClientSkippedIsBuiltAtTheDb3sNextOpenWithNoConnection() async throws {
        let world = try await world("promote")
        let store = try world.store("db3-a")
        try seedPlaces(world)
        try store.syncIndexes([RecordLogIndexEntry(name: "idx_records_place_name", model: "Place", fields: ["name"], unique: false)])
        // What the previous Swift client wrote for the room's list: the geo entries skipped.
        for (name, field, on, reason) in [
            ("idx_geo_place_at", "at", "both", "this client builds no index of kind geo"),
            ("idx_geo_place_home", "home", "server", RecordLogIndexes.skipServerOnly),
        ] {
            try world.exec(
                #"INSERT INTO record_log_index_skips (doc_id, room_name, model, fields, kind, "on", reason) VALUES ('db3-a', ?, 'Place', ?, 'geo', ?, ?)"#,
                [.text(name), .text("[\"\(field)\"]"), .text(on), .text(reason)]
            )
        }
        XCTAssertEqual(try G.objects(world), [])

        let binding = try RecordLogDocumentBinding(host: world.provider, documentId: "db3-a", clientId: "client-1")
        XCTAssertEqual(try G.objects(world), G.objectsOf(G.table("db3-a")))
        XCTAssertEqual(try G.indexed(world, G.table("db3-a")), ["p1", "p2", "p3"])
        XCTAssertEqual(try binding.store.localIndexSkips().map(\.name), ["idx_geo_place_home"], "a skip row with another reason is left")
        XCTAssertEqual(try binding.store.localIndexes().map(\.name), ["idx_geo_place_at", "idx_records_place_name"])
        XCTAssertEqual(try status(binding.store)?.status, .built)
        // A second open finds nothing to promote.
        let trace = try RecordLogStatementTrace.install(on: world.provider, self)
        _ = try RecordLogDocumentBinding(host: world.provider, documentId: "db3-a", clientId: "client-1")
        XCTAssertFalse(trace.statements.contains { $0.contains("USING rtree") }, "\(trace.statements)")
        // Nothing in this test spoke to a room: the open built it from the store alone.
        XCTAssertFalse(try world.rows("SELECT reason FROM record_log_index_skips").contains { $0["reason"].stringValue == "this client builds no index of kind geo" })
    }

    // MARK: - Behavior 9: dropped, kept apart, named apart

    func testAnEntryLeavingTheListDropsItsTreeShadowsAndTriggersAndTwoDb3sKeepTheirOwn() async throws {
        let world = try await world("drop")
        let a = try world.store("db3-a")
        let b = try world.store("db3-b")
        try world.seed("db3-a", "Place", [G.place("a1", 1, 1)])
        try world.seed("db3-b", "Place", [G.place("b1", 2, 2), G.place("b2", 3, 3)])
        try a.syncIndexes([G.entry()])
        try b.syncIndexes([G.entry()])
        XCTAssertEqual(try G.indexed(world, G.table("db3-a")), ["a1"])
        XCTAssertEqual(try G.indexed(world, G.table("db3-b")), ["b1", "b2"])
        XCTAssertEqual(try world.rows("SELECT COUNT(*) AS n FROM \"\(G.table("db3-b"))\"").first?["n"].intValue, 2)

        let sync = try a.syncIndexes([])
        XCTAssertEqual(sync.dropped, 1)
        XCTAssertEqual(try G.objects(world), G.objectsOf(G.table("db3-b")), "its R*Tree, shadow tables and triggers are gone")
        try world.seed("db3-a", "Place", [G.place("a2", 4, 4)])
        XCTAssertEqual(try world.drift(), [])
    }

    func testATakenNameGivesTheNextAndAScalarAndAGeoIndexOnOneFieldStandApart() async throws {
        let world = try await world("names")
        let store = try world.store("db3-a")
        try world.seed("db3-a", "Place", [G.place("a1", 1, 1, ["name": "x"])])
        let canonical = G.table("db3-a")
        // A shadow name of the canonical one taken, by another case.
        try world.exec("CREATE TABLE \"\(canonical.uppercased())_PARENT\" (x)")
        try store.syncIndexes([G.entry(), RecordLogIndexEntry(name: "idx_records_place_at", model: "Place", fields: ["at"], unique: false)])
        XCTAssertEqual(try G.pointer(world, "db3-a"), "\(canonical)_2")
        XCTAssertEqual(try G.indexed(world, "\(canonical)_2"), ["a1"])
        XCTAssertEqual(
            try world.rows("SELECT kind FROM record_log_indexes WHERE doc_id = 'db3-a' AND fields = '[\"at\"]' ORDER BY kind").compactMap { $0["kind"].stringValue },
            ["geo", "scalar"]
        )
        XCTAssertEqual(try store.indexTuples().map(\.fields), [["at"]])
        // The cache keeps the name: a reconcile names it the same.
        try world.exec("DROP TABLE \"\(canonical.uppercased())_PARENT\"")
        try store.syncIndexes(nil)
        XCTAssertEqual(try G.pointer(world, "db3-a"), "\(canonical)_2")
        // Either dropped alone.
        try store.syncIndexes([G.entry()])
        XCTAssertEqual(try store.indexTuples(), [])
        XCTAssertEqual(try G.pointer(world, "db3-a"), "\(canonical)_2")
        try store.syncIndexes([RecordLogIndexEntry(name: "idx_records_place_at", model: "Place", fields: ["at"], unique: false)])
        XCTAssertEqual(try G.objects(world), [])
        XCTAssertEqual(try store.indexTuples().map(\.fields), [["at"]])
    }

    // MARK: - Behavior 10, E5: skipped in the local status

    func testTheLocalStatusListsABuiltGeoIndexWithItsSkippedRows() async throws {
        let world = try await world("status")
        let store = try world.store("db3-a")
        try seedPlaces(world)
        try world.seed("db3-a", "Spot", [["id": "s1", "at": ["lat": 1, "lng": 1]]])
        try store.syncIndexes([
            G.entry(), G.entry(model: "Spot"), G.entry("home", on: .device),
            RecordLogIndexEntry(name: "idx_records_place_name", model: "Place", fields: ["name"], unique: false),
            Db3TextIndexFixture.textEntry(["name"], model: "Place"),
        ])
        let statuses = try store.localIndexes()
        XCTAssertEqual(statuses.map(\.name), ["idx_geo_place_at", "idx_geo_place_home", "idx_geo_spot_at", "idx_records_place_name", "idx_text_place"])
        let at = try XCTUnwrap(statuses.first { $0.name == "idx_geo_place_at" })
        XCTAssertEqual(at.kind, .geo)
        XCTAssertEqual(at.on, .both)
        XCTAssertEqual(at.status, .built)
        // `null`, absent, `{lat: 1}` and a string: four of the seven.
        XCTAssertEqual(at.skipped, 4)
        XCTAssertEqual(statuses.first { $0.name == "idx_geo_spot_at" }?.skipped, 0)
        XCTAssertEqual(statuses.first { $0.name == "idx_geo_place_home" }?.skipped, 7)
        XCTAssertEqual(statuses.first { $0.name == "idx_geo_place_home" }?.on, .device)
        for name in ["idx_records_place_name", "idx_text_place"] { XCTAssertNil(statuses.first { $0.name == name }?.skipped, name) }
        // E5: an invalid value reaching the device by sync is left out and counted.
        try world.seed("db3-a", "Place", [["id": "p8", "at": ["lat": 1, "lng": 2, "alt": 3]], ["id": "p9", "at": ["lat": 95, "lng": 0]]])
        XCTAssertEqual(try status(store)?.skipped, 6)
        XCTAssertEqual(try world.drift(), [])
        // Not built: nil.
        _ = try store.declineIndex("idx_geo_place_at")
        XCTAssertEqual(try status(store)?.status, .declined)
        XCTAssertNil(try status(store)?.skipped)
        // The public value's existing initializer still answers it, with no `skipped`.
        let plain = Db3LocalIndex(name: "n", model: "M", fields: ["f"], kind: .geo, on: .device, status: .built)
        XCTAssertNil(plain.skipped)
        XCTAssertEqual(Db3LocalIndex(name: "n", model: "M", fields: ["f"], kind: .geo, on: .device, status: .built, skipped: 3).skipped, 3)
    }

    // MARK: - Behavior 11, E8: the device's policy

    func testTheDevicePolicyCoversGeo() async throws {
        let world = try await world("policy")
        try world.store("db3-a")
        try seedPlaces(world)
        let without = RecordLogStore(host: world.provider, documentId: "db3-a", clientId: "client-1", deviceIndexes: .kinds([.scalar, .text]))
        try without.initialize()
        try without.syncIndexes([G.entry()])
        XCTAssertEqual(try status(without)?.status, .declined)
        XCTAssertEqual(try status(without)?.reason, "the client's deviceIndexes option excludes geo")
        XCTAssertEqual(try G.objects(world), [])

        let with = RecordLogStore(host: world.provider, documentId: "db3-a", clientId: "client-1", deviceIndexes: .kinds([.geo]))
        try with.initialize()
        try with.syncIndexes(nil)
        XCTAssertEqual(try status(with)?.status, .built)
        XCTAssertEqual(try G.objects(world), G.objectsOf(G.table("db3-a")))

        XCTAssertEqual(try with.declineIndex("idx_geo_place_at").status, .declined)
        XCTAssertEqual(try G.objects(world), [], "declined: dropped")
        XCTAssertEqual(try with.acceptIndex("idx_geo_place_at").status, .built)
        XCTAssertEqual(try G.indexed(world, G.table("db3-a")), ["p1", "p2", "p3"])
        XCTAssertEqual(try world.drift(), [])
    }

    /// E8: `deviceIndexes: .none` builds no R*Tree and no trigger, and the writes go on.
    func testAClientThatBuildsNoDeviceIndexCreatesNoTreeAndItsWritesGoOn() async throws {
        let world = try await world("none")
        try world.store("db3-a")
        let store = RecordLogStore(host: world.provider, documentId: "db3-a", clientId: "client-1", deviceIndexes: .none)
        try store.initialize()
        try store.syncIndexes([G.entry()])
        try world.seed("db3-a", "Place", [G.place("p1", 1, 1)])
        XCTAssertEqual(try G.objects(world), [])
        XCTAssertEqual(try store.countView("Place", [:]), 1)
        XCTAssertEqual(try status(store)?.status, .declined)
    }

    // MARK: - Behavior 12: a build that fails

    func testABuildThatFailsLeavesTheEntryUnbuiltWarnsOnceBuildsTheRestAndIsTriedAgain() async throws {
        let world = try await world("unbuilt", logger: Logger(level: .info))
        let store = try world.store("db3-a")
        try seedPlaces(world)
        let allow = try G.denyRtree(world)
        let entries = [G.entry(), RecordLogIndexEntry(name: "idx_records_place_name", model: "Place", fields: ["name"], unique: false)]
        let first = try Db3TextIndexFixture.logged { try store.syncIndexes(entries) }
        let warned = first.filter { $0.level == .warn }.map(\.message)
        XCTAssertEqual(warned.count, 1, "\(warned)")
        XCTAssertTrue(warned.first?.hasPrefix("[record-log] db3-a: geo index idx_geo_place_at on Place is not built: the geo index could not be built: ") ?? false, warned.first ?? "")
        XCTAssertTrue(warned.first?.hasSuffix("; $geoWithin and $geoNear on it are refused, every other query answers.") ?? false, warned.first ?? "")
        let unbuilt = try XCTUnwrap(status(store))
        XCTAssertEqual(unbuilt.status, .unbuilt)
        XCTAssertTrue(unbuilt.reason?.hasPrefix("the geo index could not be built: ") ?? false, unbuilt.reason ?? "")
        XCTAssertNil(unbuilt.skipped)
        XCTAssertEqual(try G.objects(world), [])
        XCTAssertEqual(try status(store, "idx_records_place_name")?.status, .built, "every other index is built")
        // Said again at debug while it stays.
        let again = try Db3TextIndexFixture.logged { try store.syncIndexes(nil) }
        XCTAssertEqual(again.filter { $0.level == .warn }.count, 0)
        // The next sync, the disk freed, builds it.
        allow()
        try store.syncIndexes(entries)
        XCTAssertEqual(try status(store)?.status, .built)
        XCTAssertNil(try status(store)?.reason)
        XCTAssertEqual(try world.drift(), [])
    }

    // MARK: - E10: a sign-in as another user

    func testASignInAsAnotherUserLeavesNoObjectOfTheGeoFamily() async throws {
        let world = try await world("reset")
        let store = try world.store("db3-a")
        try seedPlaces(world)
        try store.syncIndexes([G.entry(), G.entry("home")])
        XCTAssertFalse(try G.objects(world).isEmpty)
        try RecordLogStore.purgeAll(host: world.provider, previousOwner: "user-a")
        XCTAssertEqual(try G.objects(world), [])
        XCTAssertEqual(try world.rows("SELECT COUNT(*) AS n FROM record_log_view").first?["n"].intValue, 0)
        // The next db3 opened on the file builds its own.
        let next = try world.store("db3-c")
        try world.seed("db3-c", "Place", [G.place("q", 1, 1)])
        try next.syncIndexes([G.entry()])
        XCTAssertEqual(try G.objects(world), G.objectsOf(G.table("db3-c")))
    }
}

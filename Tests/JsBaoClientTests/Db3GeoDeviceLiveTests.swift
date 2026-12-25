import XCTest
@testable import JsBaoClient

/// A db3 of the live app typed `Place { name: string, rank: number, at: geo, home: geo }` (#6589),
/// its records written and read over HTTP as another writer and the server answer them.
@available(*, deprecated)
struct Db3GeoLiveDb3 {
    let ctx: TestContext
    let live: RecordLogLiveApp
    let id: String
    let http: RecordLogLoadDriver

    static let schema = "[models.Place.fields.name]\ntype = \"string\"\n\n[models.Place.fields.rank]\ntype = \"number\"\n\n"
        + "[models.Place.fields.at]\ntype = \"geo\"\n\n[models.Place.fields.home]\ntype = \"geo\"\n"

    /// A new typed db3, with a geo index on `Place.at` placed `on` when given.
    static func make(_ ctx: TestContext, _ live: RecordLogLiveApp, index on: Db3IndexPlacement? = .both) async throws -> Db3GeoLiveDb3 {
        let app = live.app
        let type = "swift-geo-6589-\(UUID().uuidString.prefix(6).lowercased())"
        _ = try await ctx.appRequest(method: "PUT", appId: app.appId, path: "/db3-types/\(type)", body: ["schema": schema], jwt: app.consoleJWT)
        let created = try await ctx.appRequest(method: "POST", appId: app.appId, path: "/documents", body: ["title": "Places", "documentFormat": 3], jwt: app.ownerJWT)
        let id = try XCTUnwrap(created["documentId"] as? String)
        _ = try await ctx.appRequest(method: "PUT", appId: app.appId, path: "/db3/\(id)/type", body: ["type": type], jwt: app.consoleJWT)
        if let on {
            _ = try await ctx.appRequest(
                method: "POST", appId: app.appId, path: "/db3/\(id)/indexes", body: ["model": "Place", "field": "at", "kind": "geo", "on": on.rawValue],
                jwt: app.ownerJWT
            )
        }
        return Db3GeoLiveDb3(ctx: ctx, live: live, id: id, http: RecordLogLoadDriver(ctx: ctx, appId: app.appId, documentId: id, jwt: app.ownerJWT))
    }

    /// Write the shared fixture's points over HTTP, as another writer.
    func writeFixture(_ contract: GeoDeviceContract) async throws {
        for p in contract.points {
            let data: [String: Any] = [
                "at": ["lat": p["lat"]?.numberValue ?? 0, "lng": p["lng"]?.numberValue ?? 0], "rank": p["rank"]?.numberValue ?? 0,
                "name": "p\(Int(p["rank"]?.numberValue ?? 0))",
            ]
            let status = try await http.save("Place", p["id"]?.stringValue ?? "", data)
            XCTAssertEqual(status, 200)
        }
    }

    private static func encoded(_ value: Any) throws -> String {
        let text = String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
        return text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? text
    }

    /// The server's answer to a query of `filter` over `Place`: the status and the JSON.
    func serverQuery(_ filter: DocumentFilter, limit: Int = 1000, cursor: String? = nil) async throws -> (status: Int, json: [String: Any]) {
        var path = "/records/Place?filter=\(try Self.encoded(JSONValue.object(filter).foundation))&limit=\(limit)"
        if let cursor { path += "&cursor=\(cursor.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? cursor)" }
        return try await http.request("GET", path)
    }

    func serverCount(_ filter: DocumentFilter) async throws -> (status: Int, json: [String: Any]) {
        try await http.request("GET", "/records/Place/count?filter=\(try Self.encoded(JSONValue.object(filter).foundation))")
    }

    /// The server's listed `skipped` of the geo index on `Place.at`.
    func serverSkipped() async throws -> Int? {
        let listed = try await ctx.appRequest(method: "GET", appId: live.app.appId, path: "/db3/\(id)/indexes", body: nil, jwt: live.app.ownerJWT)
        let indexes = listed["indexes"] as? [[String: Any]] ?? []
        return (indexes.first { ($0["kind"] as? String) == "geo" && ($0["fields"] as? [String]) == ["at"] }?["skipped"] as? NSNumber)?.intValue
    }

    /// Wait until `client`'s geo index on `Place.at` is built, and answer its status.
    func built(_ client: JsBaoClient, timeout: TimeInterval = 60) async throws -> Db3LocalIndex {
        try await eventuallyValue(timeout: timeout, description: "the device's geo index to be built") {
            try await client.db3.indexes.local(id).first { $0.kind == .geo && $0.fields == ["at"] && $0.status == .built }
        }
    }
}

private extension JSONValue {
    /// The value as `JSONSerialization` writes it.
    var foundation: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .number(let n): return n
        case .string(let s): return s
        case .array(let a): return a.map(\.foundation)
        case .object(let o): return o.mapValues(\.foundation)
        }
    }
}

/// Ids in answer order, distances within 1e-9 relative read as one tie sorted by id (the reference's `tieOrder`).
private func geoTieOrder(_ rows: [(id: String, distance: Double)]) -> [String] {
    var out: [String] = []
    var group: [(id: String, distance: Double)] = []
    for row in rows {
        if let first = group.first, abs(row.distance - first.distance) > 1e-9 * max(1, first.distance) {
            out += group.map(\.id).sorted()
            group = []
        }
        group.append(row)
    }
    return out + group.map(\.id).sorted()
}

private func assertDistances(_ got: [(id: String, distance: Double)], _ want: [(id: String, distance: Double)], _ label: String,
                             file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(geoTieOrder(got), geoTieOrder(want), label, file: file, line: line)
    let reference = Dictionary(uniqueKeysWithValues: want.map { ($0.id, $0.distance) })
    for (id, distance) in got {
        guard let expected = reference[id] else { continue }
        XCTAssertLessThanOrEqual(abs(distance - expected), 1e-6 * max(1, expected), "\(label): \(id)", file: file, line: line)
    }
}

/// #6589 behavior 34 — with the fixture's points written to one db3 and a
/// geo index placed `both`, the server (HTTP) and a synced Swift device
/// answer every fixture `$geoWithin` and `$geoNear` case with the same ids,
/// distances within 1e-6 relative, the same counts and the same pages; an
/// unindexed field is refused on both sides naming the model and field.
@available(*, deprecated)
final class Db3GeoDeviceParityLiveTests: XCTestCase {

    private var ctx: TestContext!
    private var live: RecordLogLiveApp!

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        live = try RecordLogLiveApp(ctx: ctx, app: try await ctx.createTestApp(name: "swift-db3-geo-parity-6589"))
    }

    override func tearDown() async throws {
        await live?.destroy()
        await ctx?.cleanup()
    }

    func testTheServerAndASwiftDeviceAnswerEveryFixtureCaseAlike() async throws {
        try XCTSkipUnless(ClientSourceText.isMonorepoCheckout, "the contract is a repo-root fixture")
        let contract = try GeoDeviceContract.load()
        let db3 = try await Db3GeoLiveDb3.make(ctx, live)
        try await db3.writeFixture(contract)
        let x = try await live.client("x", models: [])
        try await x.db3.subscribe(db3.id).ready()
        let status = try await db3.built(x)
        XCTAssertEqual(status.on, .both)
        let records = x.db3.records(db3.id)
        try await eventually(timeout: 60, description: "every point on the device") { (try? records.count("Place")) == contract.points.count }

        for c in contract.within {
            let filter: DocumentFilter = ["at": ["$geoWithin": c.within]]
            let device = try records.query("Place", filter, options: QueryOptions(limit: 1000)).data.compactMap { $0["id"]?.stringValue }.sorted()
            let server = try await db3.serverQuery(filter)
            XCTAssertEqual(server.status, 200, "\(c.name): \(server.json)")
            let serverIds = (server.json["items"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }.sorted()
            XCTAssertEqual(device, c.ids, "device \(c.name)")
            XCTAssertEqual(serverIds, c.ids, "server \(c.name)")
            XCTAssertEqual(try records.count("Place", filter), c.ids.count, c.name)
            let awaited1 = try await db3.serverCount(filter).json["count"] as? NSNumber
            XCTAssertEqual((awaited1)?.intValue, c.ids.count, c.name)
        }
        for c in contract.near {
            let filter = c.filter(field: "at")
            let device = try records.query("Place", filter, options: QueryOptions(limit: 1000)).data
                .map { ($0["id"]?.stringValue ?? "", $0["_distance"]?.numberValue ?? .nan) }
            let server = try await db3.serverQuery(filter)
            XCTAssertEqual(server.status, 200, "\(c.name): \(server.json)")
            let serverRows = (server.json["items"] as? [[String: Any]] ?? []).map { ($0["id"] as? String ?? "", ($0["_distance"] as? NSNumber)?.doubleValue ?? .nan) }
            assertDistances(device, c.answer, "device \(c.name)")
            assertDistances(serverRows, c.answer, "server \(c.name)")
            XCTAssertEqual(try records.count("Place", filter), c.answer.count, c.name)
            let awaited2 = try await db3.serverCount(filter).json["count"] as? NSNumber
            XCTAssertEqual((awaited2)?.intValue, c.answer.count, c.name)
        }

        // The same pages: a $geoNear read four at a time on each side.
        let lisbon = try XCTUnwrap(contract.near.first { $0.name == "nearest Lisbon, default k" })
        var devicePages: [[String]] = []
        var cursor: String?
        repeat {
            let page = try records.query("Place", lisbon.filter(field: "at"), options: QueryOptions(limit: 4, cursor: cursor))
            devicePages.append(page.data.compactMap { $0["id"]?.stringValue })
            cursor = page.hasMore ? page.nextCursor : nil
        } while cursor != nil
        var serverPages: [[String]] = []
        var serverCursor: String?
        repeat {
            let page = try await db3.serverQuery(lisbon.filter(field: "at"), limit: 4, cursor: serverCursor)
            serverPages.append((page.json["items"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String })
            serverCursor = (page.json["hasMore"] as? Bool) == true ? page.json["nextCursor"] as? String : nil
        } while serverCursor != nil
        XCTAssertEqual(devicePages, serverPages)
        XCTAssertEqual(devicePages.flatMap { $0 }.count, lisbon.answer.count)

        // An unindexed geo field: refused on each side, naming the model and field.
        let box: DocumentFilter = ["home": ["$geoWithin": ["box": ["minLat": 0, "maxLat": 1, "minLng": 0, "maxLng": 1]]]]
        do {
            _ = try records.query("Place", box)
            XCTFail("the device answered an unindexed field")
        } catch let error as JsBaoError {
            XCTAssertEqual(error.code, .queryIndexNotOnDevice)
            XCTAssertEqual(error.details, ["operator": "$geoWithin", "model": "Place", "field": "home"])
        }
        let server = try await db3.serverQuery(box)
        XCTAssertEqual(server.status, 400)
        XCTAssertEqual((server.json["code"] as? String) ?? ((server.json["error"] as? [String: Any])?["code"] as? String), "QUERY_INDEX_NOT_ON_SERVER", "\(server.json)")
        XCTAssertTrue("\(server.json)".contains("Place") && "\(server.json)".contains("home"), "\(server.json)")
    }
}

/// #6589 behavior 35 — after catch-up, a snapshot load, a staged replacement
/// and a restart of a live client, the geo oracle on a copy of the store file
/// finds no drift, and the device's `skipped` equals the server's listed
/// `skipped` for the same index.
@available(*, deprecated)
final class Db3GeoDeviceSyncPathsLiveTests: XCTestCase {

    private var ctx: TestContext!
    private var live: RecordLogLiveApp!

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        live = try RecordLogLiveApp(ctx: ctx, app: try await ctx.createTestApp(name: "swift-db3-geo-sync-paths-6589"))
    }

    override func tearDown() async throws {
        await live?.destroy()
        await ctx?.cleanup()
    }

    private func lines(_ ids: ArraySlice<String>, _ salt: Double) -> [(String, [String: JSONValue])] {
        ids.enumerated().map { offset, id in
            // Every tenth row holds no point: null, or no field at all.
            let at: JSONValue? = offset % 10 == 0 ? .null : offset % 10 == 5 ? nil : ["lat": .number(Double(offset % 170) - 85 + salt), "lng": .number(Double(offset % 350) - 175)]
            var row: [String: JSONValue] = ["name": .string("\(id) \(salt)"), "rank": .number(Double(offset))]
            if let at { row["at"] = at }
            return (id, row)
        }
    }

    func testTheGeoIndexEqualsARebuildAfterEverySyncPathAndItsSkippedTheServers() async throws {
        let db3 = try await Db3GeoLiveDb3.make(ctx, live)
        let file = live.file("x")
        // The staged replacement's pending create is handed back past the floor, as `staleWrites: .refuse` keeps it (#6918).
        var x = try await live.client("x", models: [], file: file, staleWrites: .refuse)
        try await x.db3.subscribe(db3.id).ready()
        _ = try await db3.built(x)
        let load = db3.http

        func check(_ label: String, _ client: JsBaoClient) async throws {
            let expected = try await load.count("Place")
            try await eventually(timeout: 90, description: "\(label): the device to hold the room's rows") {
                (try? client.db3.records(db3.id).count("Place")) == expected
            }
            let drift = try await Db3DeviceIndexOracle.driftOnACopy(live.binding(client, db3.id).store)
            XCTAssertEqual(drift, [], label)
            let device = try await db3.built(client).skipped
            let server = try await db3.serverSkipped()
            XCTAssertNotNil(server, label)
            XCTAssertEqual(device, server, "\(label): skipped")
        }

        // Catch-up: the client offline while another writer writes, then online.
        await x.goOffline()
        for n in 0..<20 {
            let awaited3 = try await load.save("Place", "c\(n)", n % 4 == 0 ? ["name": "none"] : ["at": ["lat": Double(n), "lng": Double(-n)], "name": "c\(n)"])
            XCTAssertEqual(awaited3, 200)
        }
        let awaited4 = try await load.remove("Place", "c1")
        XCTAssertEqual(awaited4, 200)
        await x.goOnline()
        try await check("catch-up", x)

        // A snapshot load, merged.
        let ids = recordLogIds(2_000, prefix: "l")
        let merged = try await load.load([
            RecordLogLoadChunk(model: "Place", index: 0, lines: lines(ids[0..<1_000], 0.25)),
            RecordLogLoadChunk(model: "Place", index: 1, lines: lines(ids[1_000...], 0.5)),
        ])
        _ = try await load.until(try XCTUnwrap(merged["sessionId"] as? String), timeout: 180) { ($0["state"] as? String) == "complete" }
        try await check("merge load", x)

        // A staged replacement: offline with a pending create, the room segmented and its floor raised.
        _ = try await load.test("set-clock", ["nowMs": Int(Date().timeIntervalSince1970 * 1000)])
        do {
            _ = try await load.test("set-limits", ["segmentChunkRows": 200, "segmentChunksPerAlarm": 4])
            await x.goOffline()
            _ = try x.db3.records(db3.id).put("Place", ["id": "x-pending", "name": "pending", "at": .geoPoint(GeoPoint(lat: 1, lng: 1))])
            let awaited5 = try await load.save("Place", ids[3], ["at": ["lat": 3, "lng": 3], "name": "moved"])
            XCTAssertEqual(awaited5, 200)
            let awaited6 = try await load.remove("Place", ids[4])
            XCTAssertEqual(awaited6, 200)
            let started = try await load.request("POST", "/snapshots", body: [:])
            let segmentId = try XCTUnwrap(started.json["segmentId"] as? String, "\(started.json)")
            var view: [String: Any] = [:]
            try await eventually(timeout: 120, description: "the segment export") {
                _ = try await load.test("run-alarm")
                view = try await load.request("GET", "/snapshots/\(segmentId)").json
                return (view["state"] as? String) == "complete"
            }
            _ = try await live.route(db3.id, "checkpoint", ["epochFloor": 0, "cursorFloor": view["lsn"] ?? 0, "keepWriters": true])
            await x.goOnline()
            try await eventually(timeout: 90, description: "the client to hold the segment") { try self.live.marks(x, db3.id).segment?.segmentId == segmentId }
            try await check("staged replacement", x)
            _ = try await load.test("set-clock", ["nowMs": NSNull()])
        } catch {
            _ = try? await load.test("set-clock", ["nowMs": NSNull()])
            throw error
        }

        // A restart over the same file.
        await x.destroy()
        x = try await live.client("x-again", models: [], file: file, staleWrites: .refuse)
        try await x.db3.subscribe(db3.id).ready()
        try await check("restart", x)
    }
}

/// #6589 behavior 36 — over a db3 of 200,001 points the server and the
/// Swift device both refuse a whole-world `$geoWithin` naming budget 200000
/// with nothing answered, and after one point is deleted both answer 200,000.
@available(*, deprecated)
final class Db3GeoDeviceBudgetLiveTests: XCTestCase {

    private var ctx: TestContext!
    private var live: RecordLogLiveApp!

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        live = try RecordLogLiveApp(ctx: ctx, app: try await ctx.createTestApp(name: "swift-db3-geo-budget-6589"))
    }

    override func tearDown() async throws {
        await live?.destroy()
        await ctx?.cleanup()
    }

    func testTheServerAndTheDeviceRefusePastTheBudgetAndAnswerAtIt() async throws {
        let started = Date()
        let db3 = try await Db3GeoLiveDb3.make(ctx, live)
        let load = db3.http
        let ids = recordLogIds(200_001, prefix: "g", digits: 6)
        var chunks: [RecordLogLoadChunk] = []
        for (index, start) in stride(from: 0, to: ids.count, by: 25_000).enumerated() {
            let slice = ids[start..<min(start + 25_000, ids.count)]
            chunks.append(RecordLogLoadChunk(model: "Place", index: index, lines: slice.enumerated().map { offset, id in
                (id, ["at": ["lat": .number(Double((start + offset) % 179) - 89), "lng": .number(Double((start + offset) % 359) - 179)]])
            }))
        }
        _ = try await load.test("set-limits", ["loadTickRows": 25_000, "loadTxnRows": 12_500])
        let loaded = try await load.load(chunks)
        _ = try await load.until(try XCTUnwrap(loaded["sessionId"] as? String), timeout: 600) { ($0["state"] as? String) == "complete" }
        let loadedAt = Date()
        let awaited7 = try await load.count("Place")
        XCTAssertEqual(awaited7, 200_001)

        let x = try await live.client("x", models: [])
        try await x.db3.subscribe(db3.id).ready()
        _ = try await db3.built(x, timeout: 300)
        let records = x.db3.records(db3.id)
        try await eventually(timeout: 600, interval: 1, description: "200,001 points on the device") { (try? records.count("Place")) == 200_001 }
        let syncedAt = Date()
        let whole: DocumentFilter = ["at": ["$geoWithin": ["box": ["minLat": -90, "maxLat": 90, "minLng": -180, "maxLng": 180]]]]

        do {
            _ = try records.count("Place", whole)
            XCTFail("the device answered past the budget")
        } catch let error as JsBaoError {
            XCTAssertEqual(error.code, .queryGeoBudgetExceeded)
            XCTAssertEqual(error.details?["budget"], 200000)
        }
        do {
            _ = try records.query("Place", whole)
            XCTFail("the device answered a page past the budget")
        } catch let error as JsBaoError {
            XCTAssertEqual(error.code, .queryGeoBudgetExceeded)
        }
        let refused = try await db3.serverCount(whole)
        XCTAssertEqual(refused.status, 400, "\(refused.json)")
        XCTAssertTrue("\(refused.json)".contains("QUERY_GEO_BUDGET_EXCEEDED"), "\(refused.json)")
        XCTAssertTrue("\(refused.json)".contains("200000"), "\(refused.json)")
        let awaited8 = try await db3.serverQuery(whole, limit: 1).status
        XCTAssertEqual(awaited8, 400)

        let awaited9 = try await load.remove("Place", ids[0])
        XCTAssertEqual(awaited9, 200)
        try await eventually(timeout: 120, description: "the deletion on the device") { (try? records.count("Place")) == 200_000 }
        XCTAssertEqual(try records.count("Place", whole), 200_000)
        let awaited10 = try await db3.serverCount(whole).json["count"] as? NSNumber
        XCTAssertEqual((awaited10)?.intValue, 200_000)
        print("[#6589 behavior 36] load \(String(format: "%.1f", loadedAt.timeIntervalSince(started))) s, device synced \(String(format: "%.1f", syncedAt.timeIntervalSince(loadedAt))) s, total \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
    }
}

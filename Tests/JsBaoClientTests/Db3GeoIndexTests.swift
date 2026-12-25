import XCTest
@testable import JsBaoClient

/// #6585 behavior 26 (live): a geo index through the Swift client against
/// the dev server. `Db3IndexRegistration(model:field:kind: .geo, on:)`
/// registers on each placement and by default on `.both`; the list answers
/// `kind == .geo` and, where the room keeps the index, `skipped`; the drop
/// succeeds; and a non-geo field's refusal surfaces with code
/// `DB3_INDEX_INVALID`.
final class Db3GeoIndexTests: XCTestCase {

    private var ctx: TestContext!
    private var live: RecordLogLiveApp!

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        let app = try await ctx.createTestApp(name: "swift-db3-geo-index-6585")
        live = try RecordLogLiveApp(ctx: ctx, app: app)
    }

    override func tearDown() async throws {
        await live?.destroy()
        await ctx?.cleanup()
    }

    private static let placeType =
        "[models.Place.fields.title]\ntype = \"string\"\n\n[models.Place.fields.at]\ntype = \"geo\"\n\n" +
        "[models.Place.fields.home]\ntype = \"geo\"\n\n[models.Place.fields.work]\ntype = \"geo\"\n"

    func testAGeoIndexRegistersOnEachPlacementListsSkippedAndDrops() async throws {
        let type = "swift-geo-index-\(UUID().uuidString.prefix(6).lowercased())"
        _ = try await ctx.appRequest(
            method: "PUT", appId: live.app.appId, path: "/db3-types/\(type)", body: ["schema": Self.placeType], jwt: live.app.consoleJWT
        )
        let x = try await live.client("geo-index", models: [])
        let info = try await x.db3.create(title: "Places", type: type)
        let handle = try x.db3.subscribe(info.id)
        try await handle.ready()
        let rows: [(String, [String: Any])] = [("p1", ["title": "Lisbon", "at": ["lat": 38.7223, "lng": -9.1393]]), ("p2", ["title": "Nowhere"])]
        for (id, data) in rows {
            _ = try await ctx.appRequest(
                method: "POST", appId: live.app.appId, path: "/documents/\(info.id)/records/Place", body: ["id": id, "data": data], jwt: live.app.ownerJWT
            )
        }

        let both = try await x.db3.indexes.register(info.id, Db3IndexRegistration(model: "Place", field: "at", kind: .geo))
        XCTAssertEqual(both.name, "idx_geo_place_at")
        XCTAssertEqual(both.kind, .geo)
        XCTAssertEqual(both.on, .both)
        XCTAssertEqual(both.skipped, 1)
        let server = try await x.db3.indexes.register(info.id, Db3IndexRegistration(model: "Place", field: "home", kind: .geo, on: .server))
        XCTAssertEqual(server.on, .server)
        XCTAssertEqual(server.skipped, 2)
        let device = try await x.db3.indexes.register(info.id, Db3IndexRegistration(model: "Place", field: "work", kind: .geo, on: .device))
        XCTAssertEqual(device.on, .device)
        XCTAssertNil(device.skipped)

        let listed = try await x.db3.indexes.list(info.id).filter { $0.model == "Place" }
        XCTAssertEqual(listed.map(\.name), ["idx_geo_place_at", "idx_geo_place_home", "idx_geo_place_work"])
        XCTAssertEqual(listed.map(\.kind), [.geo, .geo, .geo])
        XCTAssertEqual(listed.map(\.skipped), [1, 2, nil])

        do {
            _ = try await x.db3.indexes.register(info.id, Db3IndexRegistration(model: "Place", field: "title", kind: .geo))
            XCTFail("a geo index registered on a string field")
        } catch let error as HttpError {
            XCTAssertEqual(error.status, 400)
            XCTAssertEqual(error.serverCode, "DB3_INDEX_INVALID")
        }

        for index in [both, server, device] { try await x.db3.indexes.drop(info.id, name: index.name) }
        let remaining = try await x.db3.indexes.list(info.id).filter { $0.model == "Place" }
        XCTAssertEqual(remaining.count, 0)
        handle.dispose()
    }
}

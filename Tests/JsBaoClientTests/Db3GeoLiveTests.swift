import XCTest
@testable import JsBaoClient

/// db3 geo fields through the Swift client, live against the dev server.
///
/// - 1: a point another writer stores over HTTP reaches a subscribed device
///   through the relay and a fresh store through a cold open; a model-free
///   read answers `{ lat, lng }`, read as a `GeoPoint` through `geoPoint`,
///   and a query on another field answers the row.
/// - 16: a model-free put of a point to a typed db3 is acknowledged by the
///   room, answers the point, and an HTTP read of the record answers it.
/// - 21: a confirmed patch of `nil` clears an optional geo field, locally and
///   in the room.
/// - 24: a generated model with geo fields (`Schema/CodegenGeo/PlaceRecord`)
///   saves a point to a db3 and reads it back typed, reads a record another
///   client wrote, and a save without its required geo field is refused as
///   any required field is.
@available(*, deprecated)
final class Db3GeoLiveTests: XCTestCase {

    private var ctx: TestContext!
    private var live: RecordLogLiveApp!

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        let app = try await ctx.createTestApp(name: "swift-db3-geo-6583")
        live = try RecordLogLiveApp(ctx: ctx, app: app)
    }

    override func tearDown() async throws {
        JsBaoClient.clearDefault()
        await live?.destroy()
        await ctx?.cleanup()
    }

    static let placeType = "[models.Place.fields.title]\ntype = \"string\"\n\n[models.Place.fields.at]\ntype = \"geo\"\n"

    /// A db3 type declaring `Place { title: string, at: geo }`, installed on the app.
    private func placeType() async throws -> String {
        let type = "swift-geo-\(UUID().uuidString.prefix(6).lowercased())"
        _ = try await ctx.appRequest(
            method: "PUT", appId: live.app.appId, path: "/db3-types/\(type)", body: ["schema": Self.placeType], jwt: live.app.consoleJWT
        )
        return type
    }

    /// Write `data` for record `id` of `model` through the records API, as another writer would.
    private func putOverHTTP(_ documentId: String, _ id: String, model: String = "Place", _ data: [String: Any]) async throws {
        _ = try await ctx.appRequest(
            method: "POST", appId: live.app.appId, path: "/documents/\(documentId)/records/\(model)",
            body: ["id": id, "data": data], jwt: live.app.ownerJWT
        )
    }

    private static let lisbon = GeoPoint(lat: 38.7223, lng: -9.1393)

    /// `value` is `{ lat, lng }` holding Lisbon, read as a `GeoPoint` through the typed accessor.
    private static func isLisbon(_ value: JSONValue?) -> Bool {
        value == .object(["lat": .number(38.7223), "lng": .number(-9.1393)]) && value?.geoPoint == lisbon
    }

    // MARK: - Behavior 1

    func testAPointWrittenOverHTTPReachesADeviceThroughTheRelayAndAColdOpen() async throws {
        let type = try await placeType()
        let x = try await live.client("relay", models: [])
        let info = try await x.db3.create(title: "Places", type: type)
        let handle = try x.db3.subscribe(info.id)
        try await handle.ready()

        try await putOverHTTP(info.id, "p1", ["title": "Lisbon", "at": ["lat": 38.7223, "lng": -9.1393]])
        let records = x.db3.records(info.id)
        try await eventually(timeout: 20, description: "the relay to bring p1") {
            (try? records.get("Place", id: "p1")) != nil
        }
        let relayed = try XCTUnwrap(try records.get("Place", id: "p1"))
        XCTAssertTrue(Self.isLisbon(relayed["at"]), "relayed: \(String(describing: relayed["at"]))")
        XCTAssertEqual(relayed["title"]?.stringValue, "Lisbon")
        let page = try records.query("Place", ["title": "Lisbon"])
        XCTAssertEqual(page.data.map { $0["id"]?.stringValue }, ["p1"])
        XCTAssertTrue(Self.isLisbon(page.data.first?["at"]))
        handle.dispose()

        let y = try await live.client("cold", models: [])
        let coldHandle = try y.db3.subscribe(info.id)
        try await coldHandle.ready()
        let cold = y.db3.records(info.id)
        try await eventually(timeout: 20, description: "the cold open to load p1") {
            (try? cold.get("Place", id: "p1")) != nil
        }
        let loaded = try XCTUnwrap(try cold.get("Place", id: "p1"))
        XCTAssertTrue(Self.isLisbon(loaded["at"]), "cold: \(String(describing: loaded["at"]))")
        let coldPage = try cold.query("Place", ["title": "Lisbon"])
        XCTAssertEqual(coldPage.data.map { $0["id"]?.stringValue }, ["p1"])
        coldHandle.dispose()
    }

    // MARK: - Behaviors 16 and 21

    func testAModelFreePutOfAPointIsAcknowledgedAndANilPatchClearsIt() async throws {
        let type = try await placeType()
        let x = try await live.client("writer", models: [])
        let info = try await x.db3.create(title: "Places", type: type)
        let handle = try x.db3.subscribe(info.id)
        try await handle.ready()
        try await eventually(timeout: 15, description: "the type's declarations") {
            (try? self.live.binding(x, info.id).declaredType?.models["Place"]?["at"]) == "geo"
        }
        let records = x.db3.records(info.id)
        let put = try await records.put("Place", ["title": "Lisbon", "at": .geoPoint(Self.lisbon)], confirm: true)
        XCTAssertEqual(put["at"]?.geoPoint, Self.lisbon)
        let id = try XCTUnwrap(put["id"]?.stringValue)
        let room = try await live.roomRows(info.id, "Place")
        let stored = room[id]?["at"] as? [String: Any]
        XCTAssertEqual(stored?["lat"] as? Double, 38.7223)
        XCTAssertEqual(stored?["lng"] as? Double, -9.1393)

        let cleared = try await records.patch("Place", id: id, ["at": nil], confirm: true)
        XCTAssertEqual(cleared?["at"], .null)
        XCTAssertEqual(try records.get("Place", id: id)?["at"] ?? .null, .null)
        let after = try await live.roomRows(info.id, "Place")
        XCTAssertTrue(after[id]?["at"] == nil || after[id]?["at"] is NSNull, "\(String(describing: after[id]))")
        handle.dispose()
    }

    // MARK: - Behavior 24

    func testAGeneratedModelSavesAndReadsAPointAndReadsAnotherClientsRecord() async throws {
        let type = "swift-geo-model-\(UUID().uuidString.prefix(6).lowercased())"
        let schema = "[models.place.fields.title]\ntype = \"string\"\n\n[models.place.fields.at]\ntype = \"geo\"\nrequired = true\n\n[models.place.fields.pin]\ntype = \"geo\"\n"
        _ = try await ctx.appRequest(
            method: "PUT", appId: live.app.appId, path: "/db3-types/\(type)", body: ["schema": schema], jwt: live.app.consoleJWT
        )
        let x = try await live.client("model", models: [PlaceRecord.primitiveSchema])
        let info = try await x.db3.create(title: "Places", type: type)
        let handle = try x.db3.subscribe(info.id)
        try await handle.ready()
        JsBaoClient.configureDefault(x)

        let sydney = GeoPoint(lat: -33.8688, lng: 151.2093)
        _ = try await x.codegen.save(
            PlaceRecord.primitiveSchema, id: "m1", values: PlaceRecord(id: "m1", title: "Sydney", at: sydney).primitiveValues(),
            in: info.id, confirm: true
        )
        let row = try XCTUnwrap(x.codegen.find(PlaceRecord.primitiveSchema, id: "m1"))
        let read = try XCTUnwrap(PlaceRecord(row: row))
        XCTAssertEqual(read.at, sydney)
        XCTAssertNil(read.pin)
        let room = try await live.roomRows(info.id, "place")
        XCTAssertEqual((room["m1"]?["at"] as? [String: Any])?["lat"] as? Double, -33.8688)

        try await putOverHTTP(info.id, "m2", model: "place", ["title": "Lisbon", "at": ["lat": 38.7223, "lng": -9.1393], "pin": ["lat": 1, "lng": 2]])
        try await eventually(timeout: 20, description: "the relay to bring m2") {
            x.codegen.find(PlaceRecord.primitiveSchema, id: "m2") != nil
        }
        let other = try XCTUnwrap(PlaceRecord(row: try XCTUnwrap(x.codegen.find(PlaceRecord.primitiveSchema, id: "m2"))))
        XCTAssertEqual(other.at, Self.lisbon)
        XCTAssertEqual(other.pin, GeoPoint(lat: 1, lng: 2))

        do {
            _ = try await x.codegen.save(PlaceRecord.primitiveSchema, id: "m3", values: ["title": .string("no point")], in: info.id, confirm: true)
            XCTFail("a save without the required geo field was taken")
        } catch let error as FieldValidationError {
            // As a save without any required field is refused.
            guard case .requiredFieldMissing(let field, let model) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(field, "at")
            XCTAssertEqual(model, "place")
        }
        XCTAssertNil(x.codegen.find(PlaceRecord.primitiveSchema, id: "m3"))
        handle.dispose()
    }
}

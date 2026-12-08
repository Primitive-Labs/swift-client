import XCTest
@testable import JsBaoClient

/// #6589 behaviors 13 and 13a — a local-only db3 registers a geo index by
/// js-bao's `registerGeoIndex` rules: over a field its model declares `geo`,
/// one per field (the same field again answers the index as it is), named
/// `idx_geo_<model>_<field>` lowercased (`_2` while another index holds that
/// name or one of its R*Tree shadow names, without case), never unique, on the
/// device, beside a scalar index on the same field; built at once, listed in
/// `indexes.local` with `skipped`, kept across writes and a restart with its
/// kind. A field declared another type, a field the model does not declare
/// and a model with no declaration are refused `DB3_INDEX_INVALID` with
/// js-bao's sentence, nothing registered or built. Nothing is sent.
final class Db3LocalOnlyGeoIndexHermeticTests: XCTestCase {

    private let world = Db3LocalOnlyWorld()

    override func tearDown() async throws {
        await world.tearDown()
        try await super.tearDown()
    }

    /// `Place` declares two geo fields, `at` and `at_node`, and a string `name`.
    private static let place = PrimitiveSchema(
        name: "Place",
        fields: [
            "id": FieldDescriptor(type: .id), "name": FieldDescriptor(type: .string), "at": FieldDescriptor(type: .geo),
            "at_node": FieldDescriptor(type: .geo),
        ]
    )

    private func client(_ directory: String) async throws -> JsBaoClient {
        let client = try await world.client(directory: directory)
        client.registerModels([Db3LocalOnlyWorld.note, Self.place])
        return client
    }

    private func api(_ client: JsBaoClient, _ transport: RecordingTransport) -> Db3API {
        Db3API(lifecycle: client._db3Lifecycle, transport: transport, client: client)
    }

    private func places(_ client: JsBaoClient, _ db3Id: String) throws -> DynamicModel {
        try XCTUnwrap(client.sharedModel("Place")?.member(docId: db3Id))
    }

    private func rows(_ client: JsBaoClient, _ db3Id: String, _ sql: String) throws -> [Format2SqlRow] {
        let binding = try XCTUnwrap(client.recordLogBinding(db3Id))
        return try binding.store.readView { try $0.rows(sql) }
    }

    /// The geo family's objects in the store, `type name`.
    private func geoObjects(_ client: JsBaoClient, _ db3Id: String) throws -> [String] {
        try rows(client, db3Id, #"SELECT type, name FROM sqlite_master WHERE name LIKE 'idx\_record\_log\_geo\_%' ESCAPE '\' ORDER BY type, name"#)
            .map { "\($0["type"].stringValue ?? "") \($0["name"].stringValue ?? "")" }
    }

    private func drift(_ client: JsBaoClient, _ db3Id: String) throws -> [String] {
        let binding = try XCTUnwrap(client.recordLogBinding(db3Id))
        return try binding.store.readView { try Db3DeviceIndexOracle.drift($0.connection) }
    }

    private func at(_ lat: Double, _ lng: Double) -> PrimitiveValue {
        .geoPoint(GeoPoint(lat: lat, lng: lng))
    }

    func testRegistersListsBuildsKeepsAndDropsAGeoIndexOverADeclaredGeoField() async throws {
        let directory = world.directory()
        let client = try await client(directory)
        let transport = RecordingTransport(status: 500, json: "{}")
        let info = try await world.createLocalOnly(client, transport: transport)
        let db3 = api(client, transport)
        let model = try places(client, info.id)
        _ = try model.save(id: "a", values: ["name": .string("Lisbon"), "at": at(38.7223, -9.1393)])
        _ = try model.save(id: "b", values: ["name": .string("nowhere")])

        let index = try await db3.indexes.register(info.id, Db3IndexRegistration(model: "Place", field: "at", kind: .geo))
        XCTAssertEqual(index.name, "idx_geo_place_at")
        XCTAssertEqual(index.kind, .geo)
        XCTAssertEqual(index.on, .device)
        XCTAssertFalse(index.unique)
        XCTAssertEqual(index.fields, ["at"])
        let awaited1 = try await db3.indexes.list(info.id).contains(index)
        XCTAssertTrue(awaited1)
        let local = try await db3.indexes.local(info.id).first { $0.name == "idx_geo_place_at" }
        XCTAssertEqual(local?.status, .built)
        XCTAssertEqual(local?.kind, .geo)
        XCTAssertEqual(local?.on, .device)
        XCTAssertEqual(local?.skipped, 1)
        let table = Db3GeoStoreFixture.table(info.id)
        XCTAssertEqual(try geoObjects(client, info.id), Db3GeoStoreFixture.objectsOf(table))

        // Kept across writes.
        _ = try model.save(id: "c", values: ["name": .string("Porto"), "at": at(41.1579, -8.6291)])
        try model.update(id: "b", values: ["at": at(40.4168, -3.7038)])
        XCTAssertEqual(try drift(client, info.id), [])
        XCTAssertEqual(try rows(client, info.id, "SELECT COUNT(*) AS n FROM \"\(table)\"").first?["n"].intValue, 3)

        // The same field again answers the same index and adds none.
        let again = try await db3.indexes.register(info.id, Db3IndexRegistration(model: "Place", field: "at", kind: .geo, on: .device))
        XCTAssertEqual(again, index)
        let awaited2 = try await db3.indexes.list(info.id).filter { $0.kind == .geo }.count
        XCTAssertEqual(awaited2, 1)

        // A scalar index on the same field stands beside it; each is dropped alone.
        let scalar = try await db3.indexes.register(info.id, Db3IndexRegistration(model: "Place", field: "at"))
        XCTAssertEqual(scalar.kind, .scalar)
        let awaited3 = try await db3.indexes.list(info.id).filter { $0.fields == ["at"] }.map(\.kind)
        XCTAssertEqual(Set(awaited3), [.scalar, .geo])
        try await db3.indexes.drop(info.id, name: scalar.name)
        let awaited4 = try await db3.indexes.list(info.id).filter { $0.fields == ["at"] }.map(\.kind)
        XCTAssertEqual(awaited4, [.geo])
        XCTAssertEqual(try geoObjects(client, info.id), Db3GeoStoreFixture.objectsOf(table))
        _ = try await db3.indexes.register(info.id, Db3IndexRegistration(model: "Place", field: "at"))

        // A restart keeps it, with its kind.
        await world.destroy(client)
        let restarted = try await self.client(directory)
        try await db3LocalOnlyEventually("the stored db3 bound at start-up") { try await restarted.db3.state(info.id).resident }
        let reopened = api(restarted, transport)
        let listed = try await reopened.indexes.list(info.id)
        XCTAssertEqual(listed.first { $0.name == "idx_geo_place_at" }?.kind, .geo)
        XCTAssertEqual(listed.first { $0.name == "idx_geo_place_at" }?.on, .device)
        let awaited5 = try await reopened.indexes.local(info.id).first { $0.name == "idx_geo_place_at" }?.skipped
        XCTAssertEqual(awaited5, 0)
        XCTAssertEqual(try drift(restarted, info.id), [])
        try await reopened.indexes.drop(info.id, name: "idx_geo_place_at")
        XCTAssertEqual(try geoObjects(restarted, info.id), [])
        let awaited6 = try await reopened.indexes.list(info.id).filter { $0.fields == ["at"] }.map(\.kind)
        XCTAssertEqual(awaited6, [.scalar])
        XCTAssertEqual(transport.calls.count, 0, "nothing is sent")
        XCTAssertEqual(world.remoteCreates, 0)
    }

    func testANameHeldWithoutCaseOrAsAShadowNameGivesTheNext() async throws {
        let client = try await client(world.directory())
        let transport = RecordingTransport(status: 500, json: "{}")
        let info = try await world.createLocalOnly(client, transport: transport)
        let db3 = api(client, transport)
        // `idx_geo_place_at_node` is the R*Tree shadow name `idx_geo_place_at` would bring.
        let node = try await db3.indexes.register(info.id, Db3IndexRegistration(model: "Place", field: "at_node", kind: .geo))
        XCTAssertEqual(node.name, "idx_geo_place_at_node")
        let at = try await db3.indexes.register(info.id, Db3IndexRegistration(model: "Place", field: "at", kind: .geo))
        XCTAssertEqual(at.name, "idx_geo_place_at_2")
        let awaited7 = try await db3.indexes.local(info.id).filter { $0.kind == .geo }.map(\.status)
        XCTAssertEqual(awaited7, [.built, .built])
    }

    func testTheShapeAndThePlacementOfAGeoRegistrationAreRefused() async throws {
        let client = try await client(world.directory())
        let transport = RecordingTransport(status: 500, json: "{}")
        let info = try await world.createLocalOnly(client, transport: transport)
        let db3 = api(client, transport)
        let shaped = "unique and name apply to a scalar index only: a geo index takes neither"
        for body in [
            Db3IndexRegistration(model: "Place", field: "at", fields: nil, unique: true, name: nil, members: nil, kind: .geo),
            Db3IndexRegistration(model: "Place", field: "at", fields: nil, unique: nil, name: "loc", members: nil, kind: .geo),
        ] {
            let refused = await db3LocalOnlyThrown { _ = try await db3.indexes.register(info.id, body) }
            XCTAssertEqual(refused?.code, .db3IndexInvalid)
            XCTAssertEqual(refused?.message, shaped)
        }
        let several = await db3LocalOnlyThrown {
            _ = try await db3.indexes.register(info.id, Db3IndexRegistration(model: "Place", fields: ["at", "at_node"], kind: .geo))
        }
        XCTAssertEqual(several?.code, .db3IndexInvalid)
        XCTAssertEqual(several?.message, #"A geo index is { model, field, kind: "geo" }: it covers one geo field"#)
        for on in [Db3IndexPlacement.server, .both] {
            let placed = await db3LocalOnlyThrown {
                _ = try await db3.indexes.register(info.id, Db3IndexRegistration(model: "Place", field: "at", kind: .geo, on: on))
            }
            XCTAssertEqual(placed?.code, .db3LocalOnly)
            XCTAssertEqual(placed?.details?["on"], .string(on.rawValue))
        }
        let awaited8 = try await db3.indexes.list(info.id).contains { $0.kind == .geo }
        XCTAssertFalse(awaited8)
        XCTAssertEqual(try geoObjects(client, info.id), [])
    }

    // MARK: - 13a

    func testAFieldNotDeclaredGeoIsRefusedAndNothingIsRegisteredOrBuilt() async throws {
        let client = try await client(world.directory())
        let transport = RecordingTransport(status: 500, json: "{}")
        let info = try await world.createLocalOnly(client, transport: transport)
        let db3 = api(client, transport)
        _ = try places(client, info.id).save(id: "a", values: ["name": .string("Lisbon"), "at": at(1, 2)])
        let before = try await db3.indexes.list(info.id)
        let objects = try rows(client, info.id, "SELECT type, name, sql FROM sqlite_master ORDER BY type, name").map(\.columns)
        let registrations = try XCTUnwrap(client.recordLogBinding(info.id)).store.localIndexes()
        for (model, field) in [("Place", "name"), ("Place", "home"), ("Ghost", "at")] {
            let refused = await db3LocalOnlyThrown {
                _ = try await db3.indexes.register(info.id, Db3IndexRegistration(model: model, field: field, kind: .geo))
            }
            XCTAssertEqual(refused?.code, .db3IndexInvalid, "\(model).\(field)")
            XCTAssertEqual(
                refused?.message, "\(model).\(field) is not a geo field: a geo index covers a field the model's declaration gives type \"geo\"",
                "\(model).\(field)"
            )
        }
        let awaited9 = try await db3.indexes.list(info.id)
        XCTAssertEqual(awaited9, before)
        XCTAssertEqual(try XCTUnwrap(client.recordLogBinding(info.id)).store.localIndexes(), registrations)
        XCTAssertEqual(try rows(client, info.id, "SELECT type, name, sql FROM sqlite_master ORDER BY type, name").map(\.columns), objects)
    }

    /// A registration's kind is kept in its JSON; one the previous client stored decodes as it did.
    func testAGeoRegistrationRoundTripsItsKindAndAnOlderOneDecodesAsBefore() throws {
        let geo = RecordLogLocalIndex(name: "idx_geo_place_at", model: "Place", fields: ["at"], unique: false, kind: .geo)
        XCTAssertEqual(geo.json["kind"], "geo")
        XCTAssertEqual(RecordLogLocalIndex(json: geo.json), geo)
        XCTAssertEqual(RecordLogLocalIndex(json: geo.json)?.kind, .geo)
        let older: JSONValue = ["name": "idx_records_place_name", "model": "Place", "fields": ["name"], "unique": false]
        XCTAssertEqual(RecordLogLocalIndex(json: older)?.kind, .scalar)
        let members: JSONValue = ["name": "idx_members_note_tags", "model": "Note", "fields": ["tags"], "unique": false, "members": true]
        XCTAssertEqual(RecordLogLocalIndex(json: members)?.kind, .members)
    }
}

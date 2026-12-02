import XCTest
import YSwift
@testable import JsBaoClient

/// #6583 behavior 12 — a field of a type this client does not know.
///
/// A typed local-only db3's installed declarations naming a type this client
/// does not know keep the type's name on the field's descriptor and build no
/// index or unique key over it. A record another client wrote, holding values
/// in such fields (an object, an array, a string), reads back with every
/// other field intact: a typed read answers `.other(type:json:)` holding the
/// stored JSON exactly, a model-free read the same `JSONValue`; `null` reads
/// as absent. A format-1 `_meta` naming such a type still reads as a string
/// field.
final class Db3UnknownFieldTypeHermeticTests: XCTestCase {

    private var directories: [String] = []
    private var clients: [JsBaoClient] = []

    override func tearDown() async throws {
        for client in clients { await client.destroy() }
        clients = []
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        try await super.tearDown()
    }

    private static let db3Id = "01JD6583H0L0GRAM0000000000"
    private static let hologram = PrimitiveFieldType(rawValue: "hologram")
    private static let declarations: [String: JSONValue] = [
        "Scene": ["fields": [
            "title": ["type": "string", "indexed": true],
            "beam": ["type": "hologram"],
            "glow": ["type": "hologram"],
        ]],
    ]

    // MARK: - The declarations

    func testInstalledDeclarationsKeepAnUnknownTypeAndBuildNothingOverIt() throws {
        let schema = try XCTUnwrap(recordLogLocalSchemas(Self.declarations).first)
        XCTAssertEqual(schema.fields["beam"]?.type.rawValue, "hologram")
        XCTAssertEqual(schema.fields["glow"]?.type, Self.hologram)
        XCTAssertEqual(schema.fields["title"]?.type, .string)
        let listed = RecordLogLocalOnly.indexList([schema], [])
        XCTAssertEqual(listed.flatMap { $0.fields }.sorted(), ["title"], "no index or unique key over an unknown type")
        XCTAssertEqual(RecordLogLocalOnly.declaredConstraints([schema]).flatMap { $0.fields }, [])
    }

    // MARK: - Populated reads

    private func client() async throws -> (JsBaoClient, RecordLogDocumentBinding) {
        let directory = NSTemporaryDirectory() + "/db3-hologram-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: "http://127.0.0.1:1", wsUrl: "ws://127.0.0.1:1", appId: "db3-hologram-6583",
            token: makeTestJwt(userId: "user-a"), logLevel: .none,
            storageConfig: .sqlite(directory: directory + "/store.sqlite"), autoNetwork: false
        ))
        clients.append(client)
        _ = await client.waitForStorageReady()
        client.registerModels(recordLogLocalSchemas(Self.declarations))
        try await client.bindStoredDb3(Self.db3Id)
        let binding = try XCTUnwrap(client.recordLogBinding(Self.db3Id))
        binding.createdLocally = true
        return (client, binding)
    }

    /// Apply `rows` of Scene as the room's results for another writer's entries.
    private func received(_ binding: RecordLogDocumentBinding, _ rows: [[String: JSONValue]]) throws {
        let writer = try XCTUnwrap(try binding.store.writer())
        var next = try binding.store.marks().cursor
        var items: [RecordLogResultItem] = []
        for row in rows {
            next += 1
            items.append(.result(RecordLogResult(l: next, e: 1, changes: [
                RecordLogChange(model: "Scene", id: row["id"]?.stringValue ?? "", row: row),
            ])))
        }
        _ = try binding.withOperation { try binding.store.receive(writer: writer, items: items) }
    }

    func testValuesAnotherClientWroteReadBackUnderTheirTypeWithTheOtherFieldsIntact() async throws {
        let (client, binding) = try await client()
        let schema = try XCTUnwrap(recordLogLocalSchemas(Self.declarations).first)
        _ = try client.codegen.save(schema, id: "s0", values: ["title": .string("mine")], in: Self.db3Id)
        XCTAssertEqual(client.codegen.find(schema, id: "s0")?["title"], "mine")

        let object: JSONValue = ["x": 1, "y": ["z": true]]
        let array: JSONValue = [1, "two", nil]
        try received(binding, [
            ["id": "s1", "title": "object", "beam": object, "glow": "a string"],
            ["id": "s2", "title": "array", "beam": array, "glow": nil],
        ])
        let members = try XCTUnwrap(client.sharedModel("Scene")?.member(docId: Self.db3Id))
        let first = try XCTUnwrap(members.find(id: "s1"))
        XCTAssertEqual(first["title"], .string("object"))
        XCTAssertEqual(first["beam"], .other(type: "hologram", json: object))
        XCTAssertEqual(first["glow"], .other(type: "hologram", json: "a string"))
        let second = try XCTUnwrap(members.find(id: "s2"))
        XCTAssertEqual(second["title"], .string("array"))
        XCTAssertEqual(second["beam"], .other(type: "hologram", json: array))
        XCTAssertNil(second["glow"], "null reads as absent")

        let records = client.db3.records(Self.db3Id)
        XCTAssertEqual(try records.get("Scene", id: "s1")?["beam"], object)
        XCTAssertEqual(try records.get("Scene", id: "s1")?["glow"], "a string")
        XCTAssertEqual(try records.get("Scene", id: "s2")?["beam"], array)
        XCTAssertEqual(try records.query("Scene", ["title": "array"]).data.first?["beam"], array)
    }

    // MARK: - Edge: format 1

    func testAFormatOneMetaNamingAnUnknownTypeStillReadsAsAString() {
        let doc = YDocument()
        SchemaSync.clearCache()
        SchemaSync.syncModelMeta(doc: doc, schema: PrimitiveSchema(name: "legacy_holo", fields: [
            "id": FieldDescriptor(type: .id), "beam": FieldDescriptor(type: Self.hologram),
        ]))
        let discovered = SchemaDiscovery.discoverSchema(doc: doc, modelNames: ["legacy_holo"])
        XCTAssertEqual(discovered.models["legacy_holo"]?.fields["beam"]?.type, .string)
    }
}

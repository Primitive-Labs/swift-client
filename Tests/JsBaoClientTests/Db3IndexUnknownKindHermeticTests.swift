import XCTest
@testable import JsBaoClient

/// #6583 — an index kind this client does not build, or does not know, is
/// kept as itself: an index listing holding one decodes.
final class Db3IndexUnknownKindHermeticTests: XCTestCase {

    private var worlds: [Db3DeviceIndexWorld] = []
    private let localOnly = Db3LocalOnlyWorld()

    override func tearDown() async throws {
        for world in worlds { world.remove() }
        worlds = []
        await localOnly.tearDown()
        try await super.tearDown()
    }

    private static let doc = "01JD6583GE0K1NDS000000000A"

    private func index(_ entry: String) throws -> Db3Index {
        let json = #"{"name":"i","model":"Place","fields":["at"],"unique":false,"origins":[]"# + entry + "}"
        return try JSONDecoder().decode(Db3Index.self, from: Data(json.utf8))
    }

    // MARK: - Behavior 9

    func testAListingEntryOfAGeoOrUnknownKindDecodesKeepingItsKind() throws {
        XCTAssertEqual(try index(#","kind":"geo","on":"both""#).kind, .geo)
        let unknown = try index(#","kind":"hologram","on":"server""#)
        XCTAssertEqual(unknown.kind.rawValue, "hologram")
        XCTAssertEqual(unknown.on, .server)
        let listing = try JSONDecoder().decode([Db3Index].self, from: Data(#"""
            [{"name":"a","model":"Place","fields":["title"],"unique":false,"origins":[],"kind":"scalar","on":"both"},
             {"name":"b","model":"Place","fields":["at"],"unique":false,"origins":[],"kind":"hologram","on":"device"}]
            """#.utf8))
        XCTAssertEqual(listing.map(\.kind.rawValue), ["scalar", "hologram"])
    }

    func testAnEntryWithNoKindStillReadsAsScalarOrMembers() throws {
        XCTAssertEqual(try index("").kind, .scalar)
        XCTAssertEqual(try index("").on, .both)
        let members = try index(#","members":true"#)
        XCTAssertEqual(members.kind, .members)
        XCTAssertEqual(members.on, .server)
    }

    // MARK: - Behavior 10 (#6589: the device builds geo since)

    /// The room's list as it reaches the device: a scalar entry, a geo entry and an entry of a kind no client knows.
    private static let roomList: [JSONValue] = [
        ["name": "idx_records_place_title", "model": "Place", "fields": ["title"], "unique": false, "kind": "scalar", "on": "both"],
        ["name": "idx_geo_place_at", "model": "Place", "fields": ["at"], "unique": false, "kind": "geo", "on": "both"],
        ["name": "idx_holo_place_at", "model": "Place", "fields": ["at"], "unique": false, "kind": "hologram", "on": "device"],
    ]

    func testAStoreBuildsOnlyTheKindsItKnowsAndListsTheOthersAsSkipped() async throws {
        let scalarOnly = try await Db3DeviceIndexWorld.make("geo-kind-scalar")
        worlds.append(scalarOnly)
        let baseline = try scalarOnly.store(Self.doc)
        try scalarOnly.seed(Self.doc, "Place", [["id": "p1", "title": "Lisbon", "at": ["lat": 38.7, "lng": -9.1]]])
        try baseline.syncIndexes(Self.roomList.prefix(1).compactMap(RecordLogIndexEntry.init(json:)))

        let world = try await Db3DeviceIndexWorld.make("geo-kind")
        worlds.append(world)
        let store = try world.store(Self.doc)
        try world.seed(Self.doc, "Place", [["id": "p1", "title": "Lisbon", "at": ["lat": 38.7, "lng": -9.1]]])
        let entries = Self.roomList.compactMap(RecordLogIndexEntry.init(json:))
        XCTAssertEqual(entries.map(\.kind.rawValue), ["scalar", "geo", "hologram"])
        try store.syncIndexes(entries)

        // The scalar index and the geo index (#6589); nothing for the kind no client knows.
        let geo = Db3GeoStoreFixture.objectsOf(Db3GeoStoreFixture.table(Self.doc))
        XCTAssertEqual(
            Set(try world.objects().map { $0.split(separator: " ").prefix(2).joined(separator: " ") }),
            Set(try scalarOnly.objects().map { $0.split(separator: " ").prefix(2).joined(separator: " ") } + geo)
        )
        XCTAssertEqual(try store.localIndexes().map(\.name), ["idx_geo_place_at", "idx_records_place_title"])
        XCTAssertEqual(try store.localIndexSkips(), [
            Db3SkippedIndex(name: "idx_holo_place_at", model: "Place", fields: ["at"], kind: Db3IndexKind(rawValue: "hologram"), on: .device,
                            reason: "this client builds no index of kind hologram"),
        ])
    }

    /// Edge: a cached row an earlier client wrote with a kind this one does not know reads back with that kind.
    func testACachedRowWithAnUnknownKindReadsBackWithIt() async throws {
        let world = try await Db3DeviceIndexWorld.make("geo-kind-cache")
        worlds.append(world)
        let store = try world.store(Self.doc)
        try store.syncIndexes(Self.roomList.prefix(1).compactMap(RecordLogIndexEntry.init(json:)))
        try world.exec(
            #"INSERT INTO record_log_index_skips (doc_id, room_name, model, fields, kind, "on", reason) VALUES (?, 'idx_x', 'Place', '["at"]', 'teleport', 'device', 'later')"#,
            [.text(Self.doc)]
        )
        XCTAssertEqual(try store.localIndexSkips().map(\.kind.rawValue), ["teleport"])
        XCTAssertEqual(
            try store.readView { try RecordLogIndexes.skips($0, documentId: Self.doc) }.first?.kind,
            Db3IndexKind(rawValue: "teleport")
        )
    }

    /// Edge: `.kinds([.scalar])` leaves out every other kind, an unknown one too.
    func testAKindsPolicyLeavesOutEveryOtherKind() {
        let policy = Db3DeviceIndexes.kinds([.scalar])
        XCTAssertFalse(policy.excludes(.scalar))
        for kind in [Db3IndexKind.members, .text, .vector, .geo, Db3IndexKind(rawValue: "hologram")] {
            XCTAssertTrue(policy.excludes(kind), kind.rawValue)
        }
    }

    // MARK: - Behavior 11 (#6589: a geo index registers over a declared geo field since)

    func testAnIndexOfAKindNoClientBuildsOnALocalOnlyDb3IsRefusedAndNothingIsRecorded() async throws {
        let client = try await localOnly.client(directory: localOnly.directory())
        let transport = RecordingTransport(status: 500, json: "{}")
        let info = try await localOnly.createLocalOnly(client, transport: transport)
        let db3 = Db3API(lifecycle: client._db3Lifecycle, transport: transport, client: client)
        _ = try localOnly.notes(client, info.id)
        let before = try await db3.indexes.list(info.id)
        for kind in [Db3IndexKind(rawValue: "hologram")] {
            let refused = await db3LocalOnlyThrown {
                _ = try await db3.indexes.register(info.id, Db3IndexRegistration(model: "Note", field: "title", kind: kind))
            }
            XCTAssertEqual(refused?.code, .db3IndexPlacementUnsupported, kind.rawValue)
            XCTAssertEqual(refused?.details?["kind"], .string(kind.rawValue))
            XCTAssertTrue(refused?.message.contains(kind.rawValue) == true, refused?.message ?? "")
        }
        // A geo index over a field the model declares a string is refused as js-bao refuses it.
        let geo = await db3LocalOnlyThrown {
            _ = try await db3.indexes.register(info.id, Db3IndexRegistration(model: "Note", field: "title", kind: .geo))
        }
        XCTAssertEqual(geo?.code, .db3IndexInvalid)
        XCTAssertEqual(geo?.message, #"Note.title is not a geo field: a geo index covers a field the model's declaration gives type "geo""#)
        let after = try await db3.indexes.list(info.id)
        XCTAssertEqual(after, before, "nothing is recorded")
    }
}

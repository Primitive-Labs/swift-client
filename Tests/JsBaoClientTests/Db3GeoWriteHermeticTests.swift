import XCTest
import YSwift
@testable import JsBaoClient

/// #6583 — geo values through the Swift client's write gates, the three
/// js-bao judges a geo field at: the model-free pre-check, the entry rule and
/// a typed db3's declarations.
///
/// - 17: every value the shared fixture refuses, written model-free to a
///   known geo field, is refused `.db3GeoInvalid` with the fixture's sentence,
///   `details.scope` `local`, reported once, and nothing is stored.
/// - 19: a string-set change and an increment of a geo field are refused
///   `.db3GeoInvalid` with their labels.
/// - 20: a point for a field this device does not know to be geo is refused
///   as an object; a catch-all of a type this client writes no value for is
///   refused naming the type.
/// - 22: a typed db3's declarations judge a geo field after a vector field
///   and before the kinds.
/// - 25: a model declaring a geo field is refused on a document that is not
///   a db3.
/// - Edges: a renamed geo field is judged under its stored name; a patch
///   with the point the record holds commits nothing; a point on a db3 with
///   no type and no registered model is refused as an object.
/// - 35 (a measurement, run by hand): `DB3_GEO_PERF_6583=1` times 5,000
///   model-free puts to a db3 with no geo field (``Db3GeoWritePerf``); the
///   same function runs on the base for the comparison.
final class Db3GeoWriteHermeticTests: XCTestCase {

    private var directories: [String] = []
    private var clients: [JsBaoClient] = []

    override func tearDown() async throws {
        for client in clients { await client.destroy() }
        clients = []
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        try await super.tearDown()
    }

    private static let db3Id = "01JD6583GE0WR1TE0000000000"
    private static let place = PrimitiveSchema(name: "Place", fields: [
        "id": FieldDescriptor(type: .id), "title": FieldDescriptor(type: .string), "at": FieldDescriptor(type: .geo),
    ])
    private static let spot = PrimitiveSchema(
        name: "Spot",
        fields: ["id": FieldDescriptor(type: .id), "where": FieldDescriptor(type: .geo)],
        fieldNames: ["where": "where_at"], fieldNameTypes: ["places"]
    )

    /// A client with a db3 bound; `typed` sets the type the room sent.
    private func client(
        typed: Bool = true, models: [PrimitiveSchema] = [place, spot]
    ) async throws -> (JsBaoClient, RecordLogDocumentBinding, LockedBox<[Db3WriteRefusedEvent]>, EventSubscription) {
        let directory = NSTemporaryDirectory() + "/db3-geo-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: "http://127.0.0.1:1", wsUrl: "ws://127.0.0.1:1", appId: "db3-geo-6583",
            token: makeTestJwt(userId: "user-a"), logLevel: .none,
            storageConfig: .sqlite(directory: directory + "/store.sqlite"), autoNetwork: false
        ))
        clients.append(client)
        _ = await client.waitForStorageReady()
        client.registerModels(models)
        try await client.bindStoredDb3(Self.db3Id)
        let binding = try XCTUnwrap(client.recordLogBinding(Self.db3Id))
        binding.createdLocally = true
        if typed {
            try binding.setState(type: .typed(
                name: "places", hash: "h1",
                models: ["Place": ["title": "string", "at": "geo"], "Spot": ["where_at": "geo"], "Loose": [:]]
            ))
        }
        let heard = LockedBox<[Db3WriteRefusedEvent]>([])
        let subscription = client.eventEmitter.subscribe(Db3WriteRefusedEvent.self) { event in heard.withValue { $0.append(event) } }
        return (client, binding, heard, subscription)
    }

    private func refusal(_ body: () throws -> Void, file: StaticString = #filePath, line: UInt = #line) -> JsBaoError? {
        do {
            try body()
            XCTFail("expected a refusal", file: file, line: line)
            return nil
        } catch let error as JsBaoError {
            return error
        } catch {
            XCTFail("expected a JsBaoError, got \(error)", file: file, line: line)
            return nil
        }
    }

    /// `json` as a model-free write carries it.
    private func written(_ json: JSONValue) -> DocumentRecordValue {
        switch json {
        case .string(let text): return .string(text)
        case .number(let number): return .number(number)
        case .bool(let flag): return .bool(flag)
        case .null: return .null
        case .array, .object: return .other(type: "geo", json: json)
        }
    }

    // MARK: - Behavior 17

    func testEveryRefusedFixtureValueIsRefusedWithItsSentenceReportedOnceAndNothingIsStored() async throws {
        let fixture = try GeoRuleFixture.load()
        let (client, binding, heard, subscription) = try await client()
        let records = client.db3.records(Self.db3Id)
        for (n, refused) in fixture.refused.enumerated() {
            let error = refusal {
                _ = try records.put(fixture.model, ["id": .string(fixture.id), "title": "x", fixture.field: written(refused.value)])
            }
            XCTAssertEqual(error?.code, .db3GeoInvalid, refused.name)
            XCTAssertEqual(error?.message, refused.sentence, refused.name)
            XCTAssertEqual(error?.details?["scope"], "local", refused.name)
            try await Task.sleep(nanoseconds: 5_000_000)
            XCTAssertEqual(heard.value.count, n + 1, "\(refused.name): reported once")
            XCTAssertEqual(heard.value.last?.error.code, .db3GeoInvalid, refused.name)
            XCTAssertNil(try binding.store.read(model: fixture.model, id: fixture.id), refused.name)
        }
        XCTAssertEqual(try binding.refreshMarks().pending, 0)
        // A point, and null, are taken.
        let row = try records.put("Place", ["id": "p1", "at": .geoPoint(GeoPoint(lat: -0.0, lng: 180))])
        XCTAssertEqual(row["at"]?.geoPoint, GeoPoint(lat: 0, lng: 180))
        XCTAssertEqual(try binding.store.read(model: "Place", id: "p1")?["at"], ["lat": 0, "lng": 180])
        XCTAssertEqual(try records.patch("Place", id: "p1", ["at": nil])?["at"], .null)
        withExtendedLifetime(subscription) {}
    }

    // MARK: - Behavior 19

    func testAStringSetChangeAndAnIncrementOfAGeoFieldAreRefused() async throws {
        let fixture = try GeoRuleFixture.load()
        let (client, binding, _, subscription) = try await client()
        let records = client.db3.records(Self.db3Id)
        _ = try records.put("Place", ["id": "p1", "title": "a", "at": .geoPoint(GeoPoint(lat: 1, lng: 2))])
        let change = refusal { _ = try records.patch("Place", id: "p1", ["at": .setChange(add: ["x"])]) }
        XCTAssertEqual(change?.code, .db3GeoInvalid)
        XCTAssertEqual(change?.message, GeoRule.writeProblem(model: "Place", id: "p1", field: "at", written: fixture.setChangeLabel))
        let increment = await db3LocalOnlyThrown {
            _ = try await client.codegen.increment(Self.place, id: "p1", fields: ["at": 1], in: Self.db3Id)
        }
        XCTAssertEqual(increment?.code, .db3GeoInvalid)
        XCTAssertEqual(increment?.message, "m: " + GeoRule.writeProblem(model: "Place", id: "p1", field: "at", written: fixture.incrementLabel))
        XCTAssertEqual(increment?.details?["scope"], "local")
        XCTAssertEqual(try binding.store.read(model: "Place", id: "p1")?["at"], ["lat": 1, "lng": 2])
        withExtendedLifetime(subscription) {}
    }

    // MARK: - Behavior 20

    func testAPointForAFieldNotKnownToBeGeoIsAnObjectAndAnUnknownTypeIsRefusedNamingIt() async throws {
        let (client, binding, heard, subscription) = try await client()
        let records = client.db3.records(Self.db3Id)
        let point = refusal { _ = try records.put("Loose", ["id": "l1", "spot": .geoPoint(GeoPoint(lat: 1, lng: 2))]) }
        XCTAssertEqual(point?.code, .documentEntryInvalid)
        XCTAssertEqual(
            point?.message,
            "Cannot save Loose l1: Loose id=l1: field \"spot\" holds an object; a field value is a string, a number, a boolean, null or an array of strings."
        )
        let hologram = refusal { _ = try records.put("Place", ["id": "p2", "beam": .other(type: "hologram", json: ["x": 1])]) }
        XCTAssertEqual(hologram?.code, .documentEntryInvalid)
        XCTAssertTrue(hologram?.message.contains("hologram") == true, hologram?.message ?? "")
        XCTAssertTrue(hologram?.message.contains("\"beam\"") == true, hologram?.message ?? "")
        XCTAssertEqual(hologram?.details?["scope"], "local")
        XCTAssertNil(try binding.store.read(model: "Loose", id: "l1"))
        XCTAssertNil(try binding.store.read(model: "Place", id: "p2"))
        try await Task.sleep(nanoseconds: 5_000_000)
        XCTAssertEqual(heard.value.count, 2)
        withExtendedLifetime(subscription) {}
    }

    /// A catch-all of a type this client writes no value for is refused naming
    /// its type on both write paths, before its JSON is taken for a point or a
    /// scalar: model-free and through a model, a scalar and an object payload,
    /// on a known geo field and on a field of that type.
    func testAnUnknownTypeCatchAllIsRefusedNamingItsTypeOnBothWritePaths() async throws {
        let beam = PrimitiveSchema(name: "Beam", fields: [
            "id": FieldDescriptor(type: .id), "beam": FieldDescriptor(type: PrimitiveFieldType(rawValue: "hologram")),
        ])
        let (client, binding, heard, subscription) = try await client(models: [Self.place, Self.spot, beam])
        try binding.setState(type: .typed(
            name: "places", hash: "h2",
            models: ["Place": ["title": "string", "at": "geo"], "Spot": ["where_at": "geo"], "Beam": ["beam": "hologram"]]
        ))
        let records = client.db3.records(Self.db3Id)
        let point: JSONValue = ["lat": 1, "lng": 2]
        func assertNamed(_ error: JsBaoError?, _ field: String, _ what: String, line: UInt = #line) {
            XCTAssertEqual(error?.code, .documentEntryInvalid, what, line: line)
            XCTAssertTrue(error?.message.contains("\"hologram\"") == true, "\(what): \(error?.message ?? "")", line: line)
            XCTAssertTrue(error?.message.contains("\"\(field)\"") == true, "\(what): \(error?.message ?? "")", line: line)
            XCTAssertEqual(error?.details?["scope"], "local", what, line: line)
        }
        assertNamed(
            refusal { _ = try records.put("Place", ["id": "p1", "at": .other(type: "hologram", json: point)]) },
            "at", "model-free, a point's JSON on a geo field"
        )
        assertNamed(
            refusal { _ = try records.put("Beam", ["id": "b1", "beam": .other(type: "hologram", json: "x")]) },
            "beam", "model-free, a scalar payload"
        )
        assertNamed(
            refusal { _ = try client.codegen.save(Self.place, id: "p2", values: ["at": .other(type: "hologram", json: point)], in: Self.db3Id) },
            "at", "model, a point's JSON on a geo field"
        )
        assertNamed(
            refusal { _ = try client.codegen.save(beam, id: "b2", values: ["beam": .other(type: "hologram", json: "x")], in: Self.db3Id) },
            "beam", "model, a scalar payload"
        )
        assertNamed(
            refusal { _ = try client.codegen.save(beam, id: "b3", values: ["beam": .other(type: "hologram", json: ["k": 1])], in: Self.db3Id) },
            "beam", "model, an object payload"
        )
        for (model, id) in [("Place", "p1"), ("Beam", "b1"), ("Place", "p2"), ("Beam", "b2"), ("Beam", "b3")] {
            XCTAssertNil(try binding.store.read(model: model, id: id), "\(model) \(id)")
        }
        XCTAssertEqual(try binding.refreshMarks().pending, 0)
        try await Task.sleep(nanoseconds: 5_000_000)
        XCTAssertEqual(heard.value.count, 5, "each refusal reported once")
        withExtendedLifetime(subscription) {}
    }

    // MARK: - Behavior 22

    func testATypedDb3JudgesAGeoFieldAfterAVectorFieldAndBeforeTheKinds() throws {
        let type = RecordLogDeclaredType(
            name: "places", models: ["Place": ["title": "string", "at": "geo", "embedding": "vector"]],
            vectors: ["Place": ["embedding": VectorEncoding(dims: 3, element: .f32)]]
        )
        let both = RecordLogMutation(model: "Place", id: "p1", kind: .create, fields: ["at": "here", "embedding": "short"])
        XCTAssertEqual(recordLogDeclaredTypeProblem([both], type)?.code, .db3VectorInvalid)
        let geoAndKind = RecordLogMutation(model: "Place", id: "p1", kind: .create, fields: ["at": ["lat": 91, "lng": 0], "title": 5])
        let problem = recordLogDeclaredTypeProblem([geoAndKind], type)
        XCTAssertEqual(problem?.code, .db3GeoInvalid)
        XCTAssertEqual(problem?.message, "m: " + GeoRule.writeProblem(model: "Place", id: "p1", field: "at", written: "a point whose lat 91 is outside -90..90"))
        let fine = RecordLogMutation(model: "Place", id: "p0", kind: .create, fields: ["at": ["lat": 1, "lng": 2]])
        let later = RecordLogMutation(model: "Place", id: "p2", kind: .patch, stringSetDeltas: ["at": ["a": true]])
        XCTAssertEqual(
            recordLogDeclaredTypeProblem([fine, later], type)?.message,
            "also[0]: " + GeoRule.writeProblem(model: "Place", id: "p2", field: "at", written: "a string-set change")
        )
        XCTAssertNil(recordLogDeclaredTypeProblem([fine, RecordLogMutation(model: "Place", id: "p3", kind: .patch, fields: ["at": .null])], type))
    }

    // MARK: - Behavior 25

    func testAGeoModelRefusesToSaveToADocumentThatIsNotADb3() throws {
        let doc = YDocument()
        SchemaSync.clearCache()
        let model = DynamicModel(doc: doc, schema: Self.place)
        let before = doc.transactSync { txn in txn.transactionEncodeStateAsUpdate() }
        XCTAssertThrowsError(try model.create(id: "f1", values: ["title": .string("f1")])) { error in
            let error = error as? JsBaoError
            XCTAssertEqual(error?.code, .invalidArgument)
            XCTAssertTrue(error?.message.contains("the model declares the geo field at, and a geo field belongs to a db3") == true, error?.message ?? "")
            XCTAssertEqual(error?.details?["fields"], ["at"])
        }
        XCTAssertEqual(doc.transactSync { txn in txn.transactionEncodeStateAsUpdate() }, before)
    }

    // MARK: - Edges

    func testARenamedGeoFieldIsJudgedAndReadUnderItsStoredName() async throws {
        let (client, binding, _, subscription) = try await client()
        let records = client.db3.records(Self.db3Id)
        let error = refusal { _ = try records.put("Spot", ["id": "s1", "where": .other(type: "geo", json: ["lat": 100, "lng": 0])]) }
        XCTAssertEqual(error?.code, .db3GeoInvalid)
        XCTAssertEqual(error?.message, GeoRule.writeProblem(model: "Spot", id: "s1", field: "where_at", written: "a point whose lat 100 is outside -90..90"))
        _ = try records.put("Spot", ["id": "s1", "where": .geoPoint(GeoPoint(lat: 3, lng: 4))])
        XCTAssertEqual(try binding.store.read(model: "Spot", id: "s1")?["where_at"], ["lat": 3, "lng": 4])
        XCTAssertEqual(try records.get("Spot", id: "s1")?["where"]?.geoPoint, GeoPoint(lat: 3, lng: 4))
        withExtendedLifetime(subscription) {}
    }

    func testAModelSaveWithThePointTheRecordHoldsCommitsNothing() async throws {
        let (client, binding, _, subscription) = try await client()
        let p = GeoPoint(lat: 38.7223, lng: -9.1393)
        _ = try client.codegen.save(Self.place, id: "p1", values: ["title": .string("a"), "at": .geoPoint(p)], in: Self.db3Id)
        XCTAssertEqual(try binding.store.read(model: "Place", id: "p1")?["at"], p.json)
        XCTAssertEqual(client.codegen.find(Self.place, id: "p1")?["at"]?.geoPoint, p)
        let pending = try binding.refreshMarks().pending
        _ = try client.codegen.save(Self.place, id: "p1", values: ["at": .geoPoint(p)], in: Self.db3Id, changedFields: ["at"])
        XCTAssertEqual(try binding.refreshMarks().pending, pending, "an unchanged point commits nothing")
        _ = try client.codegen.save(Self.place, id: "p1", values: ["at": .geoPoint(GeoPoint(lat: 1, lng: 1))], in: Self.db3Id, changedFields: ["at"])
        XCTAssertEqual(try binding.refreshMarks().pending, pending + 1)
        let bad = refusal {
            _ = try client.codegen.save(Self.place, id: "p1", values: ["at": .geoPoint(GeoPoint(lat: 0, lng: 181))], in: Self.db3Id, changedFields: ["at"])
        }
        XCTAssertEqual(bad?.code, .db3GeoInvalid)
        withExtendedLifetime(subscription) {}
    }

    func testAPointOnADb3WithNoTypeAndNoRegisteredModelIsRefusedAsAnObject() async throws {
        let (client, _, _, subscription) = try await client(typed: false, models: [])
        let error = refusal { _ = try client.db3.records(Self.db3Id).put("Place", ["id": "p1", "at": .geoPoint(GeoPoint(lat: 1, lng: 2))]) }
        XCTAssertEqual(error?.code, .documentEntryInvalid)
        XCTAssertTrue(error?.message.contains("field \"at\" holds an object") == true, error?.message ?? "")
        withExtendedLifetime(subscription) {}
    }

    // MARK: - Behavior 35 (measurement)

    func testPerfModelFreePutsToADb3WithNoGeoField() async throws {
        guard ProcessInfo.processInfo.environment["DB3_GEO_PERF_6583"] != nil else {
            throw XCTSkip("a measurement: set DB3_GEO_PERF_6583=1 to run it")
        }
        let micros = try await Db3GeoWritePerf.measure(puts: 5_000)
        print("DB3_GEO_PERF_6583 us_per_write=\(String(format: "%.2f", micros))")
    }
}

/// #6583 behavior 35 — what a model-free put costs on a db3 with no geo
/// field: a client over its own store, a registered model with no geo field,
/// `puts` puts timed together. Kept free of anything this issue added, so the
/// same function measures the base.
enum Db3GeoWritePerf {
    static func measure(puts: Int) async throws -> Double {
        let directory = NSTemporaryDirectory() + "/db3-geo-perf-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: "http://127.0.0.1:1", wsUrl: "ws://127.0.0.1:1", appId: "db3-geo-perf-6583",
            token: makeTestJwt(userId: "user-a"), logLevel: .none,
            storageConfig: .sqlite(directory: directory + "/store.sqlite"), autoNetwork: false
        ))
        _ = await client.waitForStorageReady()
        client.registerModels([PrimitiveSchema(name: "Note", fields: [
            "id": FieldDescriptor(type: .id), "title": FieldDescriptor(type: .string), "n": FieldDescriptor(type: .number),
        ])])
        let db3Id = "01JD6583PERF00000000000000"
        try await client.bindStoredDb3(db3Id)
        client.recordLogBinding(db3Id)?.createdLocally = true
        let records = client.db3.records(db3Id)
        for i in 0..<50 { _ = try records.put("Note", ["title": .string("warm \(i)"), "n": .number(Double(i))]) }
        let start = DispatchTime.now().uptimeNanoseconds
        for i in 0..<puts { _ = try records.put("Note", ["title": .string("note \(i)"), "n": .number(Double(i))]) }
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        await client.destroy()
        return Double(elapsed) / 1_000 / Double(puts)
    }
}

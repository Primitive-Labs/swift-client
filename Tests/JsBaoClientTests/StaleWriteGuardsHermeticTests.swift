import XCTest
@testable import JsBaoClient

/// #6918 behavior 12 and edge cases E1, E3, E8, E11 — the guards a stale
/// offline save is re-sent with, built by the Swift client exactly as the
/// JS builder builds them.
///
/// `tests/fixtures/stale-guards-vectors-6918.json` holds each vector's
/// mutations and expected rows with the JS builder's answer
/// (`record-log-stale-guards-vectors-6918.test.ts` pins it to the builder):
/// the mutations with their guards, each record's guard, the lowest room
/// wire version that judges them, and the condition problem. The vectors
/// cover a patch per value kind (string, vector text, number, boolean,
/// null, point, set members, a whole set), an increment, a create with and
/// without an expected row (E8), a delete, `id` and `type` (E11), a set clear
/// recorded as removals (E3), several mutations of one record with the app's
/// condition (E1), and odd but valid identifiers (E12's builder half).
///
/// Each generated guard also holds, on the device's condition judge, on the
/// expected row it was built from.
final class StaleWriteGuardsHermeticTests: XCTestCase {

    private static let fixture: URL = {
        var root = URL(fileURLWithPath: #filePath)
        // .../swift-client/Tests/JsBaoClientTests/<this file>
        for _ in 0..<4 { root.deleteLastPathComponent() }
        return root.appendingPathComponent("tests/fixtures/stale-guards-vectors-6918.json")
    }()

    private struct Vector {
        var name: String
        var mutations: [RecordLogMutation]
        var expected: [String: RecordLogRow]
        var out: JSONValue
    }

    private func vectors() throws -> [Vector] {
        let text = try String(contentsOf: Self.fixture, encoding: .utf8)
        let root = try XCTUnwrap(JSONValue(jsonText: text))
        return try XCTUnwrap(root["vectors"]?.arrayValue).map { vector in
            Vector(
                name: vector["name"]?.stringValue ?? "",
                mutations: try (vector["mutations"]?.arrayValue ?? []).map { try XCTUnwrap(RecordLogMutation(json: $0)) },
                expected: (vector["expected"]?.objectValue ?? [:]).compactMapValues(\.objectValue),
                out: vector["out"] ?? .null
            )
        }
    }

    private func build(_ vector: Vector) -> StaleSaveGuards {
        staleWriteGuards(vector.mutations) { key in vector.expected["\(key.model)/\(key.id)"] }
    }

    func testTheSharedVectorsAreBuiltAsTheJsBuilderBuildsThem() throws {
        let all = try vectors()
        XCTAssertGreaterThanOrEqual(all.count, 30)
        for vector in all {
            let built = build(vector)
            XCTAssertEqual(built.json, vector.out, vector.name)
            // Byte for byte too: Swift's string equality takes canonically equivalent members as one.
            XCTAssertEqual(Array(RecordLogJSON.text(built.json).utf8), Array(RecordLogJSON.text(vector.out).utf8), vector.name)
        }
    }

    func testTheWireIsTheHighestAnySentConditionNeeds() throws {
        for vector in try vectors() {
            let built = build(vector)
            let sent = built.mutations.compactMap(\.condition).map(staleConditionWire).max() ?? staleGuardBaseWire
            XCTAssertEqual(sent, built.wire, vector.name)
        }
        XCTAssertEqual(staleGuardOperatorsWire, 7)
        XCTAssertEqual(staleStrictEqualityWire, 8)
        XCTAssertEqual(staleGuardMaxDepth, 95)
        XCTAssertEqual(staleConditionWire(["a": ["$eqStrict": 1]]), 8)
        XCTAssertEqual(staleConditionWire(["$or": [["a": ["$notContains": "x"]]]]), 7)
        XCTAssertEqual(staleConditionWire(["a": ["$eq": ["lat": 1, "lng": 2]]]), 7)
        XCTAssertEqual(staleConditionWire(["a": ["$eq": 1], "b": ["lat": 1, "lng": 2]]), 6)
    }

    func testEveryGeneratedGuardHoldsOnTheExpectedRowItWasBuiltFrom() async throws {
        let world = try await Db3DeviceIndexWorld.make("stale-guards")
        defer { world.remove() }
        let store = try world.store("db3-g")
        for vector in try vectors() {
            let built = build(vector)
            for guardOf in built.records {
                let expected = vector.expected["\(guardOf.model)/\(guardOf.id)"]
                XCTAssertTrue(
                    try store.reading { try staleGuardHolds($0, documentId: "db3-g", guardOf, expected) },
                    "\(vector.name): \(guardOf.json)"
                )
            }
        }
    }

    func testAGuardIsBrokenWhenTheRowChanged() async throws {
        let world = try await Db3DeviceIndexWorld.make("stale-guards-broken")
        defer { world.remove() }
        let store = try world.store("db3-g")
        let base: RecordLogRow = [
            "id": "r1", "title": "a", "n": 1, "done": false, "at": ["lat": 1, "lng": 2], "tags": ["x"], "nil": nil,
        ]
        let built = staleWriteGuards([RecordLogMutation(model: "Note", id: "r1", kind: .delete)]) { _ in base }
        let guardOf = try XCTUnwrap(built.records.first)
        func holds(_ row: RecordLogRow?) throws -> Bool {
            try store.reading { try staleGuardHolds($0, documentId: "db3-g", guardOf, row) }
        }
        XCTAssertTrue(try holds(base))
        XCTAssertFalse(try holds(nil), "a record gone breaks a condition")
        for (field, value) in [
            ("title", JSONValue.string("b")), ("n", 0), ("n", "1"), ("done", 0), ("done", true), ("at", ["lat": 1, "lng": 3]),
            ("tags", ["x", "y"]), ("tags", []), ("nil", "x"),
        ] {
            var changed = base
            changed[field] = value
            XCTAssertFalse(try holds(changed), "\(field) = \(value)")
        }
        // ifNotExists holds only on no live row.
        let create = staleWriteGuards([RecordLogMutation(model: "Note", id: "r9", kind: .create, fields: ["title": "x"])]) { _ in nil }
        let creating = try XCTUnwrap(create.records.first)
        XCTAssertTrue(creating.ifNotExists)
        XCTAssertTrue(try store.reading { try staleGuardHolds($0, documentId: "db3-g", creating, nil) })
        XCTAssertFalse(try store.reading { try staleGuardHolds($0, documentId: "db3-g", creating, ["id": "r9"]) })
    }
}

import XCTest
@testable import JsBaoClient

/// #6918 behaviors 3 and 4, and edge case E20 — the operators a generated
/// stale-write guard needs, in a write condition on the device.
///
/// - Behavior 3: `{ f: { $eq: { lat, lng } } }` holds on a stored point with
///   those coordinates (integer and real alike, `-0` = `0`) and on nothing else.
/// - Behavior 4: `{ f: { $eqStrict: v } }` holds only on a stored value of the
///   same JSON type and value; an absent or `null` field matches nothing; a
///   string, `null`, array or point operand, and `id`/`type`, are refused by
///   `recordLogConditionProblem` in js-bao's words.
/// - E20 (pin, captured before the change): a field name with a dot or a
///   quote is refused by a write and by `recordLogConditionProblem` exactly
///   as before, so no pending entry and no guard ever names one.
///
/// The device judge is a local-only db3's write: its condition is judged on
/// the row before the write, as the room judges a synced one.
final class StaleWriteConditionOperatorsHermeticTests: XCTestCase {

    private var world: Db3DeviceIndexWorld!
    private static let db3 = "db3-condition-ops"

    override func setUp() async throws {
        try await super.setUp()
        world = try await Db3DeviceIndexWorld.make("condition-ops")
        try world.store(Self.db3, localOnly: true)
    }

    override func tearDown() async throws {
        world?.remove()
        try await super.tearDown()
    }

    /// Whether a patch guarded by `condition` is accepted on a record holding `fields`.
    private func holds(_ fields: [String: JSONValue], _ condition: JSONValue, file: StaticString = #filePath, line: UInt = #line) throws -> Bool {
        let id = "r-\(UUID().uuidString.prefix(8))"
        try world.commit(Self.db3, [RecordLogMutation(model: "Note", id: id, kind: .create, fields: fields)])
        do {
            try world.commit(Self.db3, [
                RecordLogMutation(model: "Note", id: id, kind: .patch, fields: ["touched": true], condition: condition),
            ])
            return true
        } catch let error as JsBaoError where error.code == .db3ConditionNotMet {
            return false
        }
    }

    // MARK: - Behavior 3

    func testAPointEqConditionHoldsOnAStoredPointWithThoseCoordinatesOnly() throws {
        let point: JSONValue = ["lat": 1, "lng": 2]
        XCTAssertNil(recordLogConditionProblem(["at": ["$eq": point]]))
        XCTAssertTrue(try holds(["at": point], ["at": ["$eq": point]]))
        XCTAssertTrue(try holds(["at": ["lat": 1.0, "lng": 2.0]], ["at": ["$eq": ["lat": 1, "lng": 2]]]))
        XCTAssertTrue(try holds(["at": ["lat": 1.25, "lng": -2.5]], ["at": ["$eq": ["lat": 1.25, "lng": -2.5]]]))
        XCTAssertTrue(try holds(["at": ["lat": -0.0, "lng": 0]], ["at": ["$eq": ["lat": 0, "lng": -0.0]]]), "-0 equals 0")
        XCTAssertTrue(try holds(["at": point, "n": 1], ["$and": [["at": ["$eq": point]], ["n": 1]]]))
        // Nothing else.
        XCTAssertFalse(try holds(["at": ["lat": 1, "lng": 3]], ["at": ["$eq": point]]))
        XCTAssertFalse(try holds(["at": ["lat": 2, "lng": 1]], ["at": ["$eq": point]]))
        XCTAssertFalse(try holds([:], ["at": ["$eq": point]]))
        XCTAssertFalse(try holds(["at": nil], ["at": ["$eq": point]]))
        XCTAssertFalse(try holds(["at": [1, 2]], ["at": ["$eq": point]]))
        XCTAssertFalse(try holds(["at": "1,2"], ["at": ["$eq": point]]))
        XCTAssertFalse(try holds(["lat": 1, "lng": 2], ["at": ["$eq": point]]))
    }

    func testAPointEqConditionOnASystemFieldIsRefused() {
        XCTAssertEqual(
            recordLogConditionProblem(["id": ["$eq": ["lat": 1, "lng": 2]]]),
            "condition: $eq with a point compares a geo field; field id is a system field"
        )
        XCTAssertEqual(
            recordLogConditionProblem(["type": ["$eq": ["lat": 1, "lng": 2]]]),
            "condition: $eq with a point compares a geo field; field type is a system field"
        )
    }

    // MARK: - Behavior 4

    func testEqStrictHoldsOnlyOnAStoredValueOfTheSameJsonTypeAndValue() throws {
        XCTAssertNil(recordLogConditionProblem(["done": ["$eqStrict": false]]))
        XCTAssertNil(recordLogConditionProblem(["n": ["$eqStrict": 1.5]]))
        XCTAssertTrue(try holds(["done": false], ["done": ["$eqStrict": false]]))
        XCTAssertTrue(try holds(["done": true], ["done": ["$eqStrict": true]]))
        XCTAssertFalse(try holds(["done": 0], ["done": ["$eqStrict": false]]), "false never matches 0")
        XCTAssertFalse(try holds(["done": 1], ["done": ["$eqStrict": true]]), "true never matches 1")
        XCTAssertFalse(try holds(["done": true], ["done": ["$eqStrict": false]]))
        XCTAssertFalse(try holds(["n": false], ["n": ["$eqStrict": 0]]), "0 never matches false")
        XCTAssertFalse(try holds(["n": true], ["n": ["$eqStrict": 1]]), "1 never matches true")
        XCTAssertFalse(try holds(["n": "1"], ["n": ["$eqStrict": 1]]))
        for number in [0.0, -0.0, 1, -7, 1.5, 0.1, 1e21, 1e-7, 123456789.125, Double("9007199254740993")!, -2.5e-300, 1.7976931348623157e308] {
            XCTAssertTrue(try holds(["n": .number(number)], ["n": ["$eqStrict": .number(number)]]), "\(number)")
            XCTAssertFalse(try holds(["n": .number(number == 0 ? 1 : number * 2)], ["n": ["$eqStrict": .number(number)]]), "\(number)")
        }
        XCTAssertTrue(try holds(["n": -0.0], ["n": ["$eqStrict": 0]]), "-0 is written as 0")
        // An absent or null field matches nothing.
        for operand: JSONValue in [false, true, 0, 1] {
            XCTAssertFalse(try holds([:], ["f": ["$eqStrict": operand]]), "\(operand)")
            XCTAssertFalse(try holds(["f": nil], ["f": ["$eqStrict": operand]]), "\(operand)")
        }
    }

    func testEqStrictRefusesAnyOtherOperandAndASystemField() {
        for operand: JSONValue in ["a", nil, [1], ["lat": 1, "lng": 2]] {
            XCTAssertEqual(
                recordLogConditionProblem(["n": ["$eqStrict": operand]]),
                "condition: $eqStrict operator requires a boolean or a finite number for field n; compare any other value with $eq",
                "\(operand)"
            )
        }
        for field in ["id", "type"] {
            XCTAssertEqual(
                recordLogConditionProblem([field: ["$eqStrict": 1]]),
                "condition: $eqStrict operator compares a boolean or a number field; field \(field) is a system field"
            )
        }
    }

    // MARK: - E20 (pin)

    func testADottedOrQuotedFieldNameIsRefusedByAConditionAndByAWriteAsBefore() throws {
        let binding = try RecordLogDocumentBinding(host: world.provider, documentId: Self.db3, clientId: "client-1", logger: Logger(level: .none))
        let records = DocumentRecords(documentId: Self.db3) { binding }
        for name in ["a.b", "a\"b", "a'b", "a b"] {
            let expected = "condition: query field: Identifier \"\(name)\" must match ^[A-Za-z_][A-Za-z0-9_]*$"
            XCTAssertEqual(recordLogConditionProblem([name: 1]), expected)
            XCTAssertEqual(recordLogConditionProblem([name: ["$eq": 1]]), expected)
            XCTAssertEqual(recordLogConditionProblem([name: ["$contains": "x"]]), expected)
            XCTAssertEqual(recordLogConditionProblem([name: nil]), expected)
            do {
                _ = try records.put("Note", ["id": .string("z"), name: .number(1)])
                XCTFail("\(name) is refused")
            } catch let error as JsBaoError {
                XCTAssertEqual(error.code, .documentEntryInvalid)
                XCTAssertEqual(
                    error.message,
                    "Cannot save Note z: field \(PrimitiveValue.jsonEncodeString(name)) is not an identifier (a letter, then letters, digits or _). Rename the field."
                )
            }
        }
        XCTAssertEqual(try world.rows("SELECT COUNT(*) AS n FROM record_log_pending").first?["n"].intValue, 0)
    }
}

import XCTest
@testable import JsBaoClient

/// #6918 behaviors 1, 2 and 6 — `$notContains` in a db3's device queries,
/// and what every query door answers for point `$eq` and `$eqStrict`.
///
/// - Behavior 1: `find` (`records.query`, a model's `query`), `count` and a
///   typed query answer `$notContains` with js-bao's meaning: true on an
///   array lacking the member and on an absent, `null` or cleared field;
///   false on any non-array value. A system field or a non-string operand is
///   refused with js-bao's sentence.
/// - Behavior 2: it reads the record's own array, never a member index: a
///   field with a device member index answers as one without.
/// - Behavior 6 (pin, captured on the tree before the change): outside a
///   write condition `$eqStrict` is refused as an unsupported operator and a
///   point `$eq` is accepted and matches no record, at every door.
final class StaleWriteQueryOperatorHermeticTests: XCTestCase {

    private var fixture: RecordLogViewFixture!
    private static let db3 = "db3-not-contains"

    private static let schema = PrimitiveSchema(name: "Note", fields: [
        "id": FieldDescriptor(type: .id), "tags": FieldDescriptor(type: .stringset), "n": FieldDescriptor(type: .number),
    ])

    override func setUp() async throws {
        try await super.setUp()
        fixture = try await RecordLogViewFixture.make("not-contains")
    }

    override func tearDown() async throws {
        fixture?.remove()
        try await super.tearDown()
    }

    private func seeded() throws -> DocumentRecords {
        try fixture.seed(Self.db3, "Note", [
            ["id": "a", "tags": ["x", "y"], "n": 1, "at": ["lat": 1, "lng": 2]],
            ["id": "b", "tags": ["y"], "n": 2],
            ["id": "c", "tags": [], "n": 3],
            ["id": "d", "n": 4],
            ["id": "e", "tags": nil, "n": 5],
            ["id": "f", "tags": "x", "n": 6],
            ["id": "g", "tags": 7, "n": 7],
            ["id": "h", "tags": ["x"], "n": 8, "at": ["lat": 1.0, "lng": 2.0]],
        ])
        return try fixture.records(Self.db3)
    }

    private func ids(_ page: PagedQueryResult<PrimitiveRow>) -> [String] {
        page.data.compactMap { $0["id"]?.stringValue }.sorted()
    }

    private func refusal(_ body: () throws -> Void) -> JsBaoError? {
        do {
            try body()
            return nil
        } catch {
            return error as? JsBaoError
        }
    }

    // MARK: - Behavior 1

    func testNotContainsMatchesAnArrayLackingTheMemberAndAnAbsentOrNullFieldAtEveryDoor() throws {
        let records = try seeded()
        let filter: DocumentFilter = ["tags": ["$notContains": "x"]]
        let expected = ["b", "c", "d", "e"]
        XCTAssertEqual(ids(try records.query("Note", filter, options: QueryOptions(limit: 50))), expected)
        XCTAssertEqual(try records.count("Note", filter), expected.count)
        XCTAssertEqual(try records.explain("Note", Db3ExplainRequest(op: .query, filter: filter)).answered, expected.count)

        let notes = try fixture.member(Self.schema, Self.db3)
        XCTAssertEqual(try notes.query(filter).compactMap { $0["id"]?.stringValue }.sorted(), expected)
        XCTAssertEqual(try notes.count(filter), expected.count)
        let typed = ModelStringSetField<Never>("tags").notContains("x")
        XCTAssertEqual(typed.documentFilter, filter)
        XCTAssertEqual(try notes.query(typed.documentFilter).compactMap { $0["id"]?.stringValue }.sorted(), expected)
        XCTAssertEqual(try notes.count(typed.documentFilter), expected.count)

        // A member nobody holds: every array, absent and null field, and no non-array value.
        XCTAssertEqual(ids(try records.query("Note", ["tags": ["$notContains": "zz"]])), ["a", "b", "c", "d", "e", "h"])
        // Beside other operators it AND-joins.
        XCTAssertEqual(ids(try records.query("Note", ["tags": ["$notContains": "x"], "n": ["$gte": 3]])), ["c", "d", "e"])
        XCTAssertEqual(ids(try records.query("Note", ["$or": [["tags": ["$notContains": "y"]], ["n": 2]]])), ["b", "c", "d", "e", "h"])
    }

    func testNotContainsMatchesAClearedField() throws {
        _ = try seeded()
        let binding = try fixture.open(Self.db3)
        try binding.setState(type: .typed(
            name: "workspace", hash: "h2", models: ["Note": ["n": "number"]], cleared: ["Note": ["tags"]]
        ))
        let records = try fixture.records(Self.db3)
        let filter: DocumentFilter = ["tags": ["$notContains": "x"]]
        XCTAssertEqual(ids(try records.query("Note", filter, options: QueryOptions(limit: 50))), ["a", "b", "c", "d", "e", "f", "g", "h"])
        XCTAssertEqual(try records.count("Note", filter), 8)
    }

    func testNotContainsOnASystemFieldOrWithANonStringOperandIsRefusedWithJsBaosSentence() throws {
        let records = try seeded()
        for field in ["id", "type"] {
            let error = refusal { _ = try records.query("Note", [field: ["$notContains": "x"]]) }
            XCTAssertEqual(error?.code, .invalidArgument)
            XCTAssertEqual(
                error?.message,
                "$notContains operator is only supported for stringset fields, field \(field) is a system field"
            )
        }
        for operand: JSONValue in [1, true, nil, ["x"], ["k": "x"]] {
            for read in [
                { _ = try records.query("Note", ["tags": ["$notContains": operand]]) },
                { _ = try records.count("Note", ["tags": ["$notContains": operand]]) },
            ] as [() throws -> Void] {
                let error = refusal(read)
                XCTAssertEqual(error?.code, .invalidArgument, "\(operand)")
                XCTAssertEqual(error?.message, "$notContains operator requires a string value for field tags", "\(operand)")
            }
        }
    }

    // MARK: - Behavior 2

    func testNotContainsReadsTheRecordsOwnArrayWhenTheFieldHasADeviceMemberIndex() throws {
        let records = try seeded()
        let filters: [DocumentFilter] = [
            ["tags": ["$notContains": "x"]], ["tags": ["$notContains": "y"]], ["tags": ["$notContains": "zz"]],
        ]
        let before = try filters.map { ids(try records.query("Note", $0, options: QueryOptions(limit: 50))) }
        let counts = try filters.map { try records.count("Note", $0) }
        let binding = try fixture.open(Self.db3)
        try binding.store.syncIndexes([
            RecordLogIndexEntry(name: "idx_members_note_tags", model: "Note", fields: ["tags"], unique: false, kind: .members, on: .device),
        ])
        let table = RecordLogIndexes.memberTableName(documentId: Self.db3, model: "Note", field: "tags")
        let trace = try fixture.trace(self)
        XCTAssertEqual(try filters.map { ids(try records.query("Note", $0, options: QueryOptions(limit: 50))) }, before)
        XCTAssertEqual(try filters.map { try records.count("Note", $0) }, counts)
        XCTAssertFalse(trace.statements.contains { $0.contains(table) }, "no read probes the member index")
        // `$contains` on the same field does read the index, so the index is in place.
        trace.clear()
        XCTAssertEqual(try records.count("Note", ["tags": ["$contains": "x"]]), 2)
        XCTAssertTrue(trace.statements.contains { $0.contains(table) })
    }

    // MARK: - Behavior 6 (pin)

    func testEqStrictIsRefusedAsAnUnsupportedOperatorAtEveryQueryDoor() throws {
        let records = try seeded()
        let notes = try fixture.member(Self.schema, Self.db3)
        for operand: JSONValue in [1, true, false] {
            let filter: DocumentFilter = ["n": ["$eqStrict": operand]]
            let typed = ModelFilter<Never>(unchecked: filter).documentFilter
            for read in [
                { _ = try records.query("Note", filter) },
                { _ = try records.count("Note", filter) },
                { _ = try records.explain("Note", Db3ExplainRequest(op: .query, filter: filter)) },
                { _ = try records.explain("Note", Db3ExplainRequest(op: .count, filter: filter)) },
                { _ = try notes.query(typed) },
                { _ = try notes.count(typed) },
            ] as [() throws -> Void] {
                let error = refusal(read)
                XCTAssertEqual(error?.code, .invalidArgument, "\(operand)")
                XCTAssertEqual(error?.message, "Unsupported operator: $eqStrict for field n", "\(operand)")
            }
        }
    }

    func testAPointEqIsAcceptedAndMatchesNoRecordAtEveryQueryDoor() throws {
        let records = try seeded()
        let notes = try fixture.member(Self.schema, Self.db3)
        for point: JSONValue in [["lat": 1, "lng": 2], ["lat": 1.0, "lng": 2.0], ["lat": 5, "lng": 5]] {
            let filter: DocumentFilter = ["at": ["$eq": point]]
            let typed = ModelFilter<Never>(unchecked: filter).documentFilter
            XCTAssertEqual(ids(try records.query("Note", filter)), [], "\(point)")
            XCTAssertEqual(try records.count("Note", filter), 0, "\(point)")
            XCTAssertEqual(try records.explain("Note", Db3ExplainRequest(op: .query, filter: filter)).answered, 0, "\(point)")
            XCTAssertEqual(try records.explain("Note", Db3ExplainRequest(op: .count, filter: filter)).answered, 0, "\(point)")
            XCTAssertEqual(try notes.query(typed).count, 0, "\(point)")
            XCTAssertEqual(try notes.count(typed), 0, "\(point)")
            // Beside a filter that matches, it still matches nothing.
            XCTAssertEqual(try records.count("Note", ["at": ["$eq": point], "id": "a"]), 0, "\(point)")
        }
    }
}

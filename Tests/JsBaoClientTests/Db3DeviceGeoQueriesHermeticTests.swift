import XCTest
import JsBaoSQLite
@testable import JsBaoClient

/// #6589 behaviors 16 to 24 and 26 to 32, edge cases E2 to E4, E6, E9, E11
/// and E12 — `$geoWithin` and `$geoNear` answered by the Swift store from its
/// geo indexes, held to the device geo contract (js-bao and the brute-force
/// reference over the shared fixture); refused before any statement reads a
/// row when no geo index serves them; judged against the candidate budget;
/// and read as one snapshot of the store with their rows.
final class Db3DeviceGeoQueriesHermeticTests: XCTestCase {

    private typealias G = Db3GeoStoreFixture
    private static let doc = "01JD6589GE0QUER1ES0000000A"
    private static let other = "01JD6589GE0QUER1ES0000000B"

    private var worlds: [Db3DeviceIndexWorld] = []
    private var providers: [SQLiteStorageProvider] = []

    override func tearDown() async throws {
        for provider in providers { await provider.close() }
        providers = []
        for world in worlds { world.remove() }
        worlds = []
        try await super.tearDown()
    }

    private func contract() throws -> GeoDeviceContract {
        try XCTSkipUnless(ClientSourceText.isMonorepoCheckout, "the contract is a repo-root fixture")
        return try GeoDeviceContract.load()
    }

    /// A store of the fixture's points as `Place`, with a geo index on `at` placed `both` and the entries in `extra`.
    private func fixtureStore(_ label: String, _ contract: GeoDeviceContract, extra: [RecordLogIndexEntry] = []) async throws -> (Db3DeviceIndexWorld, RecordLogStore) {
        let world = try await Db3DeviceIndexWorld.make("geo-q-\(label)")
        worlds.append(world)
        let store = try world.store(Self.doc)
        try world.seed(Self.doc, contract.model, contract.rows)
        try store.syncIndexes([G.entry(contract.field, model: contract.model)] + extra)
        return (world, store)
    }

    private func refusal(_ body: () throws -> Void) -> JsBaoError? {
        do {
            try body()
            return nil
        } catch {
            return error as? JsBaoError
        }
    }

    private func ids(_ page: PagedQueryResult<RecordLogRow>) -> [String] {
        page.data.compactMap { $0["id"]?.stringValue }
    }

    private func within(_ field: String, _ shape: JSONValue) -> DocumentFilter { [field: ["$geoWithin": shape]] }

    private static let all = QueryOptions(limit: 10_000)

    private func near(_ lat: Double, _ lng: Double, field: String = "at", k: Int? = nil, max: Double? = nil, filter: DocumentFilter? = nil) -> DocumentFilter {
        var near: [String: JSONValue] = ["field": .string(field), "point": ["lat": .number(lat), "lng": .number(lng)]]
        if let k { near["k"] = .number(Double(k)) }
        if let max { near["maxDistanceMeters"] = .number(max) }
        if let filter { near["filter"] = .object(filter) }
        return ["$geoNear": .object(near)]
    }

    /// Ids in answer order with distances agreeing to 1e-9 relative read as one tie sorted by id (the reference's `tieOrder`).
    private func tieOrder(_ rows: [(id: String, distance: Double)]) -> [String] {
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

    /// Every statement the provider's connection runs while recording, expanded with its bindings.
    private final class Expanded: @unchecked Sendable {
        private let lock = NSLock()
        private var _statements: [String] = []
        var statements: [String] { lock.withLock { _statements } }
        func ran(_ text: String) { lock.withLock { _statements.append(text) } }
        func clear() { lock.withLock { _statements = [] } }
    }

    private func expanded(_ provider: SQLiteStorageProvider) throws -> Expanded {
        let trace = Expanded()
        let context = Unmanaged.passRetained(trace).toOpaque()
        _ = try provider.withRecordLogConnection { connection in
            sqlite3_trace_v2(connection.rawHandle, UInt32(SQLITE_TRACE_STMT), { _, context, statement, _ in
                guard let context, let statement, let text = sqlite3_expanded_sql(OpaquePointer(statement)) else { return 0 }
                Unmanaged<Expanded>.fromOpaque(context).takeUnretainedValue().ran(String(cString: text))
                sqlite3_free(text)
                return 0
            }, context)
        }
        addTeardownBlock { [provider] in
            _ = try? provider.withRecordLogConnection { sqlite3_trace_v2($0.rawHandle, 0, nil, nil) }
            Unmanaged<Expanded>.fromOpaque(context).release()
        }
        return trace
    }

    /// A second connection to `world`'s file, as another process or task writing beside the reader.
    private func second(_ world: Db3DeviceIndexWorld) async throws -> SQLiteStorageProvider {
        let provider = SQLiteStorageProvider(path: world.directory + "/store.sqlite")
        try await provider.initialize(namespace: "test")
        providers.append(provider)
        return provider
    }

    // MARK: - 16, 17: $geoWithin

    func testWithinAnswersTheContractsIdsThroughAQueryACountAndAnAggregate() async throws {
        let contract = try contract()
        let (_, store) = try await fixtureStore("within", contract)
        let reader = RecordLogViewReader(store: store, documents: [Self.doc])
        for c in contract.within {
            let filter = within(contract.field, c.within)
            XCTAssertEqual(ids(try store.queryView(contract.model, filter, options: Self.all)).sorted(), c.ids, c.name)
            XCTAssertEqual(try store.countView(contract.model, filter), c.ids.count, c.name)
            let rows = try reader.aggregate(
                contract.model, AggregateOptions(groupBy: [], operations: [AggregateOperation(type: .count)], filter: filter), setFields: []
            )
            XCTAssertEqual(rows.first?["count"]?.numberValue, Double(c.ids.count), c.name)
        }
    }

    func testWithinComposesUnderAndAndOrAndBesideOtherConditions() async throws {
        let contract = try contract()
        let (_, store) = try await fixtureStore("compose", contract)
        let byName = Dictionary(uniqueKeysWithValues: contract.within.map { ($0.name, $0) })
        let iberia = try XCTUnwrap(byName["Iberia"])
        let crossing = try XCTUnwrap(byName["crossing 180 from 170 to -170.5"])
        let rank = Dictionary(uniqueKeysWithValues: contract.points.map { ($0["id"]?.stringValue ?? "", Int($0["rank"]?.numberValue ?? 0)) })
        let cases: [(DocumentFilter, [String])] = [
            (["$and": [.object(within("at", iberia.within)), ["rank": ["$gt": 8]]]], iberia.ids.filter { rank[$0]! > 8 }),
            (["$or": [.object(within("at", iberia.within)), .object(within("at", crossing.within))]], Array(Set(iberia.ids + crossing.ids)).sorted()),
            (["at": ["$geoWithin": iberia.within], "rank": ["$lte": 9]], iberia.ids.filter { rank[$0]! <= 9 }),
            (["$or": [.object(within("at", iberia.within)), ["rank": 1]]], Array(Set(iberia.ids + rank.filter { $0.value == 1 }.map(\.key))).sorted()),
        ]
        for (filter, expected) in cases {
            XCTAssertEqual(ids(try store.queryView("Place", filter, options: Self.all)).sorted(), expected.sorted(), "\(filter)")
            XCTAssertEqual(try store.countView("Place", filter), expected.count, "\(filter)")
        }
    }

    // MARK: - 18, 19: $geoNear

    func testNearAnswersTheContractsRecordsInOrderWithTheirDistances() async throws {
        let contract = try contract()
        let (_, store) = try await fixtureStore("near", contract)
        for c in contract.near {
            let page = try store.queryView(contract.model, c.filter(field: contract.field), options: Self.all)
            let got = page.data.map { ($0["id"]?.stringValue ?? "", $0["_distance"]?.numberValue ?? .nan) }
            XCTAssertEqual(tieOrder(got), tieOrder(c.answer), c.name)
            let wanted = Dictionary(uniqueKeysWithValues: c.answer.map { ($0.id, $0.distance) })
            for (id, distance) in got {
                let expected = try XCTUnwrap(wanted[id], "\(c.name): \(id)")
                XCTAssertLessThanOrEqual(abs(distance - expected), 1e-6 * max(1, expected), "\(c.name): \(id) \(distance) vs \(expected)")
            }
            XCTAssertEqual(try store.countView(contract.model, c.filter(field: contract.field)), c.answer.count, c.name)
        }
    }

    func testNearPagesByCursorBothWaysAndItsDistanceRidesEveryRowShapeAndProjection() async throws {
        let contract = try contract()
        let (_, store) = try await fixtureStore("near-pages", contract)
        let filter = near(38.7223, -9.1393, k: 13)
        let whole = try store.queryView("Place", filter, options: Self.all)
        XCTAssertEqual(whole.data.count, 13)
        var forward: [String] = []
        var cursor: String?
        var last: PagedQueryResult<RecordLogRow>?
        repeat {
            let page = try store.queryView("Place", filter, options: QueryOptions(limit: 4, cursor: cursor))
            forward += ids(page)
            cursor = page.nextCursor
            last = page
        } while last?.hasMore == true
        XCTAssertEqual(forward, ids(whole), "each row once, in order")
        var backward: [String] = []
        cursor = last?.prevCursor
        while let at = cursor {
            let page = try store.queryView("Place", filter, options: QueryOptions(limit: 4, cursor: at, direction: .backward))
            backward = ids(page) + backward
            // A backward page's next cursor continues backward, from its farthest row.
            cursor = page.hasMore ? page.nextCursor : nil
        }
        XCTAssertEqual(backward + (last.map(ids) ?? []), ids(whole))
        for projection in [["name": 1], ["name": 0]] {
            let page = try store.queryView("Place", filter, options: QueryOptions(limit: 3, projection: projection))
            XCTAssertTrue(page.data.allSatisfy { $0["_distance"]?.numberValue != nil }, "\(projection)")
            XCTAssertEqual(page.data.first?["name"] != nil, projection["name"] == 1, "\(projection)")
        }
        let reader = RecordLogViewReader(store: store, documents: [Self.doc])
        for shape in [RecordLogViewReader.RowShape.stored, .model(setFields: []), .decoded({ _, row, _ in row })] {
            let page = try reader.page("Place", filter, options: QueryOptions(limit: 3), shape: shape)
            XCTAssertEqual(page.rows.count, 3)
            XCTAssertTrue(page.rows.allSatisfy { $0["_distance"]?.numberValue != nil })
        }
    }

    /// E2: no rows answers an empty page; `k` above the rows answers every row.
    func testNearOverNoRowsIsEmptyAndAKAboveTheRowsAnswersEveryRow() async throws {
        let contract = try contract()
        let (world, store) = try await fixtureStore("near-edges", contract, extra: [G.entry(model: "Empty")])
        XCTAssertEqual(try store.queryView("Empty", near(0, 0)).data.count, 0)
        XCTAssertEqual(try store.countView("Empty", near(0, 0)), 0)
        XCTAssertEqual(try store.queryView("Place", near(0, 0, k: 500), options: Self.all).data.count, contract.points.count)
        _ = world
    }

    // MARK: - 20, 21, 22: refused before any statement reads a row

    func testAnUnindexedFieldIsRefusedBeforeAnyStatementReadsARowOrAnIndex() async throws {
        let contract = try contract()
        let (world, store) = try await fixtureStore("unindexed", contract)
        let trace = try RecordLogStatementTrace.install(on: world.provider, self)
        let box: JSONValue = ["box": ["minLat": 0, "maxLat": 1, "minLng": 0, "maxLng": 1]]
        for c in contract.indexRefusals where c.index == nil {
            trace.clear()
            let filter: DocumentFilter = c.operatorName == "$geoNear" ? near(0, 0, field: c.field) : within(c.field, box)
            let refused = try XCTUnwrap(refusal { _ = try store.queryView(contract.model, filter) }, c.name)
            XCTAssertEqual(refused.code, .queryIndexNotOnDevice, c.name)
            XCTAssertEqual(refused.message, c.message, c.name)
            XCTAssertEqual(refused.details.map(JSONValue.object), c.details, c.name)
            XCTAssertEqual(refusal { _ = try store.countView(contract.model, filter) }?.code, .queryIndexNotOnDevice)
            XCTAssertFalse(trace.statements.contains { $0.contains("record_log_view") || $0.contains("idx_record_log_geo_") }, "\(trace.statements)")
        }
        // Placed on the server only: the refusal names the index.
        try store.syncIndexes([G.entry(), G.entry("home", on: .server)])
        for c in contract.indexRefusals where c.index != nil {
            let filter: DocumentFilter = c.operatorName == "$geoNear" ? near(0, 0, field: c.field) : within(c.field, box)
            let refused = try XCTUnwrap(refusal { _ = try store.queryView(contract.model, filter) }, c.name)
            XCTAssertEqual(refused.message, c.message, c.name)
            XCTAssertEqual(refused.details.map(JSONValue.object), c.details, c.name)
        }
    }

    func testADeclinedAndAnUnbuiltGeoIndexAreRefusedWithTheirOwnCodesAndEveryOtherQueryAnswers() async throws {
        let contract = try contract()
        let (world, store) = try await fixtureStore("declined", contract)
        let box = within("at", ["box": ["minLat": 0, "maxLat": 50, "minLng": -10, "maxLng": 10]])
        _ = try store.declineIndex("idx_geo_place_at")
        let trace = try RecordLogStatementTrace.install(on: world.provider, self)
        let declined = try XCTUnwrap(refusal { _ = try store.queryView("Place", box) })
        XCTAssertEqual(declined.code, .db3IndexDeclinedOnDevice)
        XCTAssertEqual(declined.details, ["model": "Place", "index": "idx_geo_place_at", "kind": "geo"])
        XCTAssertEqual(refusal { _ = try store.countView("Place", near(0, 0)) }?.code, .db3IndexDeclinedOnDevice)
        XCTAssertFalse(trace.viewReads.contains { !$0.contains("record_log_indexes") }, "\(trace.viewReads)")
        XCTAssertEqual(try store.countView("Place", ["rank": ["$lte": 3]]), 3)

        _ = try store.acceptIndex("idx_geo_place_at")
        let allow = try G.denyRtree(world)
        try world.exec("DROP TABLE \"\(G.table(Self.doc))\"")
        try store.syncIndexes(nil)
        allow()
        let unbuilt = try XCTUnwrap(refusal { _ = try store.queryView("Place", box) })
        XCTAssertEqual(unbuilt.code, .db3IndexPlacementUnsupported)
        let reason = try XCTUnwrap(unbuilt.details?["reason"]?.stringValue)
        XCTAssertTrue(reason.hasPrefix("the geo index could not be built: "), reason)
        XCTAssertEqual(unbuilt.details, ["kind": "geo", "on": "both", "engine": "swift-sqlite", "reason": .string(reason)])
        XCTAssertEqual(unbuilt.message, "Place's geo index is not built on this device (swift-sqlite): \(reason)")
        XCTAssertEqual(try store.countView("Place", ["rank": ["$lte": 3]]), 3)
    }

    func testAGeoReadOverTwoDb3sIsRefusedAndTheSameReadWithoutGeoAnswers() async throws {
        let contract = try contract()
        let (world, store) = try await fixtureStore("two", contract)
        try world.store(Self.other).syncIndexes([G.entry()])
        let reader = RecordLogViewReader(store: store, documents: [Self.doc, Self.other])
        let box = within("at", ["box": ["minLat": 0, "maxLat": 50, "minLng": -10, "maxLng": 10]])
        for (filter, op) in [(box, "$geoWithin"), (near(0, 0), "$geoNear")] {
            let refused = try XCTUnwrap(refusal { _ = try reader.page("Place", filter, options: nil, shape: .stored) })
            XCTAssertEqual(refused.code, .invalidArgument)
            XCTAssertEqual(refused.message, "\(op) reads one db3's geo index: give exactly one db3, not 2")
            XCTAssertEqual(refusal { _ = try reader.count("Place", filter) }?.message, refused.message)
        }
        XCTAssertEqual(try reader.count("Place", ["rank": ["$lte": 3]]), 3)
    }

    // MARK: - 23: the contract's refusals, and their order

    func testEachContractRefusalIsRefusedWithItsCodeDetailsAndSentence() async throws {
        let contract = try contract()
        let (_, store) = try await fixtureStore("refusals", contract)
        XCTAssertFalse(contract.refusals.isEmpty)
        for c in contract.refusals {
            let options = c.sorted ? QueryOptions(sort: ["rank": 1]) : nil
            let refused = try XCTUnwrap(refusal { _ = try store.queryView(contract.model, c.filter, options: options) }, c.name)
            XCTAssertEqual(refused.code.rawValue, c.code ?? JsBaoErrorCode.invalidArgument.rawValue, c.name)
            XCTAssertEqual(refused.message, c.message, c.name)
            // A plain query refusal carries no details; `JSONValue` reads a `nil` literal as `.null`.
            XCTAssertEqual(refused.details.map(JSONValue.object) ?? .null, c.details ?? .null, c.name)
        }
    }

    func testTheChecksRunInTheOrderPlacementDb3sIndexArgumentsBudget() async throws {
        let contract = try contract()
        let (world, store) = try await fixtureStore("order", contract)
        try world.store(Self.other)
        let two = RecordLogViewReader(store: store, documents: [Self.doc, Self.other])
        // Placement before the number of db3s.
        let misplaced: DocumentFilter = ["$geoNear": ["field": "home", "point": ["lat": 0, "lng": 0]], "rank": 1]
        XCTAssertEqual(refusal { _ = try two.page("Place", misplaced, options: nil, shape: .stored) }?.message,
                       "$geoNear is the only key of its filter: put the other conditions under $geoNear.filter")
        // The number of db3s before the index.
        let unindexedBad = within("home", ["box": 5])
        XCTAssertEqual(refusal { _ = try two.page("Place", unindexedBad, options: nil, shape: .stored) }?.code, .invalidArgument)
        // The index before the arguments.
        XCTAssertEqual(refusal { _ = try store.queryView("Place", unindexedBad) }?.code, .queryIndexNotOnDevice)
        // The arguments before the budget.
        store.geoCandidateBudgetForTest = 1
        defer { store.geoCandidateBudgetForTest = nil }
        let world0 = within("at", ["box": ["minLat": -90, "maxLat": 90, "minLng": -180, "maxLng": 180]])
        let bad = within("at", ["box": ["minLat": 5, "maxLat": 1, "minLng": 0, "maxLng": 1]])
        XCTAssertEqual(refusal { _ = try store.queryView("Place", ["$and": [.object(world0), .object(bad)]]) }?.code, .db3GeoInvalid)
        XCTAssertEqual(refusal { _ = try store.queryView("Place", world0) }?.code, .queryGeoBudgetExceeded)
    }

    /// E3: a model with two geo fields and an index on one.
    func testTheOtherGeoFieldIsRefusedNamingItAndTheIndexedOneAnswersUnderOr() async throws {
        let contract = try contract()
        let (_, store) = try await fixtureStore("two-fields", contract)
        let refused = refusal { _ = try store.queryView("Place", self.near(0, 0, field: "home")) }
        XCTAssertEqual(refused?.details?["field"], "home")
        let iberia = try XCTUnwrap(contract.within.first { $0.name == "Iberia" })
        let filter: DocumentFilter = ["$or": [.object(within("at", iberia.within)), ["rank": 1]]]
        XCTAssertEqual(try store.countView("Place", filter), iberia.ids.count + 1)
    }

    /// E4: `minLat > maxLat` refused; a crossing box and a polar radius answered.
    func testABoxUpsideDownIsRefusedACrossingBoxAndAPolarRadiusAnswer() async throws {
        let contract = try contract()
        let (_, store) = try await fixtureStore("e4", contract)
        XCTAssertEqual(refusal { _ = try store.queryView("Place", self.within("at", ["box": ["minLat": 10, "maxLat": 0, "minLng": 0, "maxLng": 1]])) }?.code, .db3GeoInvalid)
        for name in ["crossing 180 from 170 to -170.5", "north pole 300 km", "reaching the north pole from 89.5"] {
            let c = try XCTUnwrap(contract.within.first { $0.name == name })
            XCTAssertEqual(ids(try store.queryView("Place", within("at", c.within), options: Self.all)).sorted(), c.ids, name)
        }
    }

    // MARK: - 24, E6, E11: the budget

    func testTheBudgetAnswersAtItRefusesPastItAndGivesTheContractsVerdicts() async throws {
        let contract = try contract()
        let (world, store) = try await fixtureStore("budget", contract)
        let iberia = try XCTUnwrap(contract.within.first { $0.name == "Iberia" })
        XCTAssertEqual(iberia.candidates, 3)
        store.geoCandidateBudgetForTest = 3
        defer { store.geoCandidateBudgetForTest = nil }
        XCTAssertEqual(ids(try store.queryView("Place", within("at", iberia.within), options: Self.all)).sorted(), iberia.ids)
        store.geoCandidateBudgetForTest = 2
        let trace = try RecordLogStatementTrace.install(on: world.provider, self)
        let past = try XCTUnwrap(refusal { _ = try store.queryView("Place", within("at", iberia.within)) })
        XCTAssertEqual(past.code, .queryGeoBudgetExceeded)
        XCTAssertEqual(past.details, ["model": "Place", "field": "at", "operator": "$geoWithin", "budget": 2])
        XCTAssertEqual(past.message, "$geoWithin on Place.at reads more than 2 entries of its geo index: narrow the shape or add conditions to narrow it")
        XCTAssertFalse(trace.statements.contains { $0.contains("json(_data)") }, "nothing answered: \(trace.statements)")
        // A $geoNear whose widening reaches a box past the budget.
        let nearPast = try XCTUnwrap(refusal { _ = try store.queryView("Place", self.near(38.7223, -9.1393, k: 5)) })
        XCTAssertEqual(nearPast.code, .queryGeoBudgetExceeded)
        XCTAssertEqual(nearPast.details?["operator"], "$geoNear")
        XCTAssertEqual(nearPast.message, "$geoNear on Place.at reads more than 2 entries of its geo index: give it a maxDistanceMeters, or a filter on the point, to narrow the search")
        // Every fixture shape's verdict at the contract's budgets.
        for budget in contract.budgets {
            store.geoCandidateBudgetForTest = budget
            for c in contract.within {
                let verdict = refusal { _ = try store.queryView("Place", self.within("at", c.within), options: Self.all) } == nil ? "answered" : "refused"
                XCTAssertEqual(verdict, c.verdicts[budget], "\(c.name) at \(budget)")
            }
            for c in contract.near {
                let verdict = refusal { _ = try store.queryView("Place", c.filter(field: "at"), options: Self.all) } == nil ? "answered" : "refused"
                XCTAssertEqual(verdict, c.verdicts[budget], "\(c.name) at \(budget)")
            }
        }
        // E6: two operators in one read are judged each on its own, not summed.
        store.geoCandidateBudgetForTest = 3
        let porto = within("at", ["center": ["lat": 41.1579, "lng": -8.6291], "radiusMeters": 10])
        XCTAssertEqual(try store.countView("Place", ["$or": [.object(within("at", iberia.within)), .object(porto)]]), 3)
        // E11: the same shape twice in one statement counts its candidates once.
        let counted = try expanded(world.provider)
        _ = try store.countView("Place", ["$and": [.object(within("at", iberia.within)), .object(within("at", iberia.within))]])
        XCTAssertEqual(counted.statements.filter { $0.hasPrefix("SELECT COUNT(*) AS n FROM (SELECT id FROM") }.count, 1, "\(counted.statements)")
    }

    // MARK: - 26: include legs

    private final class Target: IncludeTarget {
        let modelName: String
        init(_ modelName: String) { self.modelName = modelName }
        func query(_ filter: DocumentFilter?, options: QueryOptions?) throws -> [[String: JSONValue]] { [] }
    }

    func testAnIncludeLegReadsTheRelatedModelsGeoIndexAndARefusedLegRefusesBeforeTheParents() async throws {
        let contract = try contract()
        let (world, store) = try await fixtureStore("include", contract, extra: [G.entry("spot", model: "Visit")])
        let iberia = try XCTUnwrap(contract.within.first { $0.name == "Iberia" })
        let placeIds = contract.points.compactMap { $0["id"]?.stringValue }
        try world.seed(Self.doc, "Visit", placeIds.enumerated().map { i, id in
            ["id": .string("v\(i)"), "placeId": .string(id), "spot": ["lat": 1, "lng": .number(Double(i))]]
        })
        try world.seed(Self.doc, "Trip", [["id": "t1", "visits": .array(placeIds.indices.map { .string("v\($0)") })]])
        let reader = RecordLogViewReader(store: store, documents: [Self.doc])
        // First level: each visit's place, kept only inside Iberia.
        let leg = Include(type: .refersTo, target: Target("Place"), sourceField: "placeId", filter: within("at", iberia.within), resultKey: "place")
        let page = try reader.page("Visit", [:], options: Self.all, shape: .stored, include: [leg])
        let attached = page.rows.compactMap { $0["_related"]?["place"]?["id"]?.stringValue }.sorted()
        XCTAssertEqual(attached, iberia.ids)
        // Nested: a trip's visits, each with its place inside Iberia.
        let nested = Include(type: .refersToMany, target: Target("Visit"), sourceField: "visits", resultKey: "visits", include: [leg])
        let trip = try reader.page("Trip", [:], options: nil, shape: .stored, include: [nested])
        let places = trip.rows.first?["_related"]?["visits"]?.arrayValue?.compactMap { $0["_related"]?["place"]?["id"]?.stringValue }.sorted()
        XCTAssertEqual(places, iberia.ids)
        // Refused before the parents are read.
        let trace = try RecordLogStatementTrace.install(on: world.provider, self)
        let geoNearLeg = Include(type: .refersTo, target: Target("Place"), sourceField: "placeId", filter: near(0, 0))
        XCTAssertEqual(refusal { _ = try reader.page("Visit", [:], options: nil, shape: .stored, include: [geoNearLeg]) }?.message,
                       RecordLogGeoSearch.nestedNear().message)
        let unindexed = Include(type: .refersTo, target: Target("Place"), sourceField: "placeId", filter: within("home", iberia.within))
        XCTAssertEqual(refusal { _ = try reader.page("Visit", [:], options: nil, shape: .stored, include: [nested.with(leg: unindexed)]) }?.code,
                       .queryIndexNotOnDevice)
        XCTAssertFalse(trace.viewReads.contains { $0.contains("json(_data)") }, "\(trace.viewReads)")
        _ = try store.declineIndex("idx_geo_place_at")
        XCTAssertEqual(refusal { _ = try reader.page("Visit", [:], options: nil, shape: .stored, include: [leg]) }?.code, .db3IndexDeclinedOnDevice)
        XCTAssertFalse(trace.viewReads.contains { $0.contains("json(_data)") }, "\(trace.viewReads)")
    }

    // MARK: - 27: a write condition

    func testAWriteConditionHoldingAGeoOperatorIsRefused() async throws {
        for (condition, op) in [
            (JSONValue.object(within("at", ["box": ["minLat": 0, "maxLat": 1, "minLng": 0, "maxLng": 1]])), "$geoWithin"),
            (JSONValue.object(near(0, 0)), "$geoNear"),
            (["$or": [["rank": 1], .object(within("at", ["center": ["lat": 0, "lng": 0], "radiusMeters": 5]))]], "$geoWithin"),
        ] {
            XCTAssertEqual(
                recordLogConditionProblem(condition),
                "condition: \(op) is not allowed in a write condition; read the records with a query and write them by id"
            )
        }
        // A local write's entry check refuses it before anything is written.
        let refused = refusal {
            try assertRecordLogEntry(documentId: Self.doc, mutations: [
                RecordLogMutation(model: "Place", id: "a", kind: .patch, fields: ["name": "x"], condition: .object(self.near(0, 0))),
            ])
        }
        XCTAssertEqual(refused?.code, .documentEntryInvalid)
        XCTAssertEqual(
            refused?.message,
            "Cannot save Place a: m.condition: $geoNear is not allowed in a write condition; read the records with a query and write them by id."
        )
    }

    // MARK: - 28, 29: plans, and one read's statements

    func testAReadLedByAGeoConditionReachesItsRowsByRowid() async throws {
        let contract = try contract()
        let (world, store) = try await fixtureStore("plans", contract, extra: [
            RecordLogIndexEntry(name: "idx_records_place_rank", model: "Place", fields: ["rank"], unique: false),
        ])
        let iberia = try XCTUnwrap(contract.within.first { $0.name == "Iberia" })
        let trace = try expanded(world.provider)
        for (name, read) in [
            ("$geoNear page", { _ = try store.queryView("Place", self.near(38.7, -9.1, k: 3)) }),
            ("$geoWithin page", { _ = try store.queryView("Place", self.within("at", iberia.within)) }),
            ("$geoWithin under $and", { _ = try store.queryView("Place", ["$and": [.object(self.within("at", iberia.within)), ["rank": ["$gt": 2]]]]) }),
            ("$geoWithin count", { _ = try store.countView("Place", self.within("at", iberia.within)) }),
            ("$geoNear count", { _ = try store.countView("Place", self.near(38.7, -9.1, k: 3)) }),
        ] as [(String, () throws -> Void)] {
            trace.clear()
            try read()
            let statement = try XCTUnwrap(trace.statements.last { $0.hasPrefix("SELECT json(_data)") || $0.hasPrefix("SELECT COUNT(*) AS n FROM record_log_view") }, name)
            let plan = try world.rows("EXPLAIN QUERY PLAN \(statement)").compactMap { $0["detail"].stringValue }
            let view = plan.filter { $0.contains("record_log_view") }
            XCTAssertFalse(view.isEmpty, "\(name): \(plan)")
            XCTAssertTrue(view.allSatisfy { $0.contains("INTEGER PRIMARY KEY (rowid=?)") }, "\(name): \(plan)")
        }
    }

    /// An include leg led by a geo condition reaches its rows by rowid too, as
    /// js-bao's translator writes a leg (`translateFind`, the partitioned
    /// statement): a hasMany leg with and without a per-parent limit, and a
    /// refersTo leg.
    func testAnIncludeLegLedByAGeoConditionReachesItsRowsByRowid() async throws {
        let contract = try contract()
        let (world, store) = try await fixtureStore("leg-plans", contract, extra: [G.entry("spot", model: "Visit")])
        let placeIds = contract.points.compactMap { $0["id"]?.stringValue }
        try world.seed(Self.doc, "Visit", (0..<400).map { i in
            ["id": .string("v\(i)"), "placeId": .string(placeIds[i % placeIds.count]),
             "spot": ["lat": .number(Double(i % 80) - 40), "lng": .number(Double(i % 300) - 150)]]
        })
        let spot = within("spot", ["box": ["minLat": 0, "maxLat": 1, "minLng": 0, "maxLng": 1]])
        let at = within("at", ["box": ["minLat": 36, "maxLat": 44, "minLng": -10, "maxLng": 4]])
        let reader = RecordLogViewReader(store: store, documents: [Self.doc])
        let trace = try expanded(world.provider)
        for (name, parent, leg) in [
            ("hasMany", "Place", Include(type: .hasMany, target: Target("Visit"), foreignKey: "placeId", filter: spot, resultKey: "visits")),
            ("hasMany, per-parent limit", "Place",
             Include(type: .hasMany, target: Target("Visit"), foreignKey: "placeId", filter: spot, limit: 2, resultKey: "visits")),
            ("refersTo", "Visit", Include(type: .refersTo, target: Target("Place"), sourceField: "placeId", filter: at, resultKey: "place")),
        ] as [(String, String, Include)] {
            trace.clear()
            _ = try reader.page(parent, [:], options: Self.all, shape: .stored, include: [leg])
            let legs = trace.statements.filter { $0.hasPrefix("SELECT json(_data) AS _data, _id FROM") }
            XCTAssertFalse(legs.isEmpty, "\(name): \(trace.statements)")
            for statement in legs {
                let plan = try world.rows("EXPLAIN QUERY PLAN \(statement)").compactMap { $0["detail"].stringValue }
                let view = plan.filter { $0.contains("record_log_view") }
                XCTAssertFalse(view.isEmpty, "\(name): \(plan)")
                XCTAssertTrue(view.allSatisfy { $0.contains("INTEGER PRIMARY KEY (rowid=?)") }, "\(name): \(plan)")
            }
        }
    }

    func testOneReadRunsEachProbeOnceInsideTheTransactionOfItsRowsAndASecondReadRunsThemAgain() async throws {
        let contract = try contract()
        let (world, store) = try await fixtureStore("once", contract, extra: [
            RecordLogIndexEntry(name: "idx_members_place_tags", model: "Place", fields: ["tags"], unique: false, kind: .members, on: .device),
        ])
        let trace = try expanded(world.provider)
        let filter = near(38.7223, -9.1393, k: 4, filter: ["rank": ["$gt": 1]])
        _ = try store.queryView("Place", filter)
        let first = trace.statements
        let probes = first.filter { $0.hasPrefix("SELECT COUNT(*) AS n FROM (") }
        XCTAssertFalse(probes.isEmpty, "\(first)")
        XCTAssertEqual(probes.count, Set(probes).count, "each distinct probe once: \(probes)")
        let begin = try XCTUnwrap(first.firstIndex(of: "BEGIN"))
        let commit = try XCTUnwrap(first.lastIndex(of: "COMMIT"))
        let rows = try XCTUnwrap(first.firstIndex { $0.hasPrefix("SELECT json(_data)") })
        let sync = try XCTUnwrap(first.lastIndex { $0.contains("FROM record_log_state s") })
        for (index, statement) in first.enumerated() where probes.contains(statement) {
            XCTAssertTrue(begin < index && index < rows, "a probe inside the read's transaction, before its rows")
        }
        XCTAssertTrue(rows < sync && sync < commit)
        XCTAssertEqual(first.filter { $0 == "BEGIN" }.count, 1, "one transaction: \(first)")
        XCTAssertFalse(first[(begin + 1)..<commit].contains("COMMIT"), "no commit inside the read: \(first)")
        trace.clear()
        _ = try store.queryView("Place", filter)
        XCTAssertEqual(trace.statements.filter { $0.hasPrefix("SELECT COUNT(*) AS n FROM (") }, probes, "nothing remembered across reads")
    }

    // MARK: - 29a, E9: one snapshot

    func testAWriteBetweenJudgementAndRowsDoesNotSplitTheRead() async throws {
        let contract = try contract()
        let (world, store) = try await fixtureStore("snapshot", contract)
        let iberia = try XCTUnwrap(contract.within.first { $0.name == "Iberia" })
        let filter = within("at", iberia.within)
        let writer = try await second(world)
        var n = 0
        let insert = { (id: String) in
            try writer.withConnection {
                try $0.execute(
                    "INSERT INTO record_log_view (doc_id, _type, _id, _data) VALUES (?, 'Place', ?, jsonb(?))",
                    [.text(Self.doc), .text(id), .text(#"{"at":{"lat":40,"lng":-4},"rank":900}"#)]
                )
            }
        }
        let reader = RecordLogViewReader(store: store, documents: [Self.doc])
        let reads: [(String, () throws -> Int)] = [
            ("query", { try store.queryView("Place", filter, options: Self.all).data.count }),
            ("count", { try store.countView("Place", filter) }),
            ("aggregate", {
                Int(try reader.aggregate("Place", AggregateOptions(groupBy: [], operations: [AggregateOperation(type: .count)], filter: filter), setFields: [])
                    .first?["count"]?.numberValue ?? -1)
            }),
        ]
        for (name, read) in reads {
            let held = try store.countView("Place", filter)
            store.geoCandidateBudgetForTest = held
            n += 1
            let id = "late\(n)"
            store.geoJudgedForTest = { try insert(id) }
            XCTAssertEqual(try read(), held, "\(name): the rows of its judgement, not one more")
            store.geoJudgedForTest = nil
            XCTAssertEqual(try store.readView { try $0.first("SELECT COUNT(*) AS n FROM record_log_view WHERE _id = ?", [.text(id)])?["n"].intValue }, 1,
                           "\(name): the write landed")
            XCTAssertEqual(refusal { _ = try read() }?.code, .queryGeoBudgetExceeded, "\(name): the next read sees it")
            store.geoCandidateBudgetForTest = nil
            try writer.withConnection { try $0.execute("DELETE FROM record_log_view WHERE _id = ?", [.text(id)]) }
        }
        // A $geoNear whose nearest k matches leave at the hook answers them; the next read the next nearest.
        let lisbon = near(38.7223, -9.1393, k: 2)
        let before = try store.queryView("Place", lisbon).data
        let nearest = before.compactMap { $0["id"]?.stringValue }
        store.geoJudgedForTest = {
            try writer.withConnection { connection in
                for id in nearest { try connection.execute("DELETE FROM record_log_view WHERE _id = ?", [.text(id)]) }
            }
        }
        let during = try store.queryView("Place", lisbon).data
        store.geoJudgedForTest = nil
        XCTAssertEqual(during.compactMap { $0["id"]?.stringValue }, nearest)
        XCTAssertEqual(during.compactMap { $0["_distance"]?.numberValue }, before.compactMap { $0["_distance"]?.numberValue })
        let after = try store.queryView("Place", lisbon).data.compactMap { $0["id"]?.stringValue }
        XCTAssertEqual(after.count, 2)
        XCTAssertTrue(Set(after).isDisjoint(with: nearest), "\(after)")
    }

    /// E9: an index list dropping the geo index lands after the read.
    func testAListDroppingTheIndexBetweenJudgementAndRowsLandsAfterTheRead() async throws {
        let contract = try contract()
        let (world, store) = try await fixtureStore("drop-during", contract)
        let iberia = try XCTUnwrap(contract.within.first { $0.name == "Iberia" })
        let writer = try await second(world)
        let elsewhere = RecordLogStore(host: writer, documentId: Self.doc, clientId: "client-1")
        try elsewhere.initialize()
        store.geoJudgedForTest = { try elsewhere.syncIndexes([]) }
        let during = try store.queryView("Place", within("at", iberia.within), options: Self.all)
        store.geoJudgedForTest = nil
        XCTAssertEqual(ids(during).sorted(), iberia.ids)
        XCTAssertEqual(try G.objects(world), [], "the list landed")
        XCTAssertEqual(refusal { _ = try store.queryView("Place", self.within("at", iberia.within)) }?.code, .queryIndexNotOnDevice)
    }

    /// E9 for an explain: its rows, its registry lookup and its plans are one
    /// snapshot, so a list dropping the geo index mid-explain lands after it.
    func testAListDroppingTheIndexDuringAnExplainLandsAfterTheExplain() async throws {
        let contract = try contract()
        let iberia = try XCTUnwrap(contract.within.first { $0.name == "Iberia" })
        for op in [Db3ExplainRequest.Operation.query, .count] {
            let (world, store) = try await fixtureStore("drop-explain-\(op.rawValue)", contract)
            let writer = try await second(world)
            let elsewhere = RecordLogStore(host: writer, documentId: Self.doc, clientId: "client-1")
            try elsewhere.initialize()
            store.geoJudgedForTest = { try elsewhere.syncIndexes([]) }
            let explained = try store.explainView("Place", Db3ExplainRequest(op: op, filter: within("at", iberia.within), options: Self.all))
            store.geoJudgedForTest = nil
            XCTAssertEqual(try G.objects(world), [], "\(op): the list landed")
            XCTAssertEqual(explained.answered, iberia.ids.count, "\(op)")
            XCTAssertTrue(explained.indexes.contains("idx_geo_place_at"), "\(op): \(explained.indexes)")
            XCTAssertTrue(explained.statements.allSatisfy { $0.plan != nil }, "\(op): \(explained.statements.map(\.planError))")
            XCTAssertEqual(
                refusal { _ = try store.explainView("Place", Db3ExplainRequest(op: op, filter: self.within("at", iberia.within))) }?.code,
                .queryIndexNotOnDevice, "\(op): the next explain sees it"
            )
        }
    }

    // MARK: - 30, 31: a cleared field, a renamed field

    func testAGeoOperatorOnAFieldTheTypeClearedAnswersNoRowAndReadsNoIndex() async throws {
        let contract = try contract()
        let (world, store) = try await fixtureStore("cleared", contract)
        let trace = try RecordLogStatementTrace.install(on: world.provider, self)
        let whole = within("at", ["box": ["minLat": -90, "maxLat": 90, "minLng": -180, "maxLng": 180]])
        for field in ["at", "home"] {
            trace.clear()
            let filter = field == "at" ? whole : within(field, ["box": ["minLat": -90, "maxLat": 90, "minLng": -180, "maxLng": 180]])
            XCTAssertEqual(try store.queryView("Place", filter, cleared: ["Place": [field]]).data.count, 0, field)
            XCTAssertEqual(try store.countView("Place", near(0, 0, field: field), cleared: ["Place": [field]]), 0, field)
            XCTAssertFalse(trace.statements.contains { $0.contains("idx_record_log_geo_") }, "\(field): \(trace.statements)")
        }
        // In an include's filter too.
        var reader = RecordLogViewReader(store: store, documents: [Self.doc])
        reader.cleared = [Self.doc: ["Place": ["at"]]]
        try world.seed(Self.doc, "Visit", [["id": "v1", "placeId": .string(contract.points[0]["id"]?.stringValue ?? "")]])
        let leg = Include(type: .refersTo, target: Target("Place"), sourceField: "placeId", filter: whole, resultKey: "place")
        let page = try reader.page("Visit", [:], options: nil, shape: .stored, include: [leg])
        XCTAssertEqual(page.rows.first?["_related"]?["place"], .null)
    }

    func testAGeoFieldRenamedWithAStoredNameIsReachedByItsStoredName() async throws {
        let contract = try contract()
        let (_, store) = try await fixtureStore("renamed", contract)
        let names = ["where": "at", "score": "rank"]
        let iberia = try XCTUnwrap(contract.within.first { $0.name == "Iberia" })
        let box = GeoBox(minLat: 36, maxLat: 44, minLng: -10, maxLng: 4)
        let typed = ModelGeoField<Never>("where").geoWithin(box: box).documentFilter
        let filter = PrimitiveFieldNames.storedFilter(typed, in: names)
        XCTAssertEqual(ids(try store.queryView("Place", filter, options: Self.all)).sorted(), iberia.ids)
        let lisbon = try XCTUnwrap(contract.near.first { $0.name == "nearest Lisbon, default k" })
        let renamedNear = PrimitiveFieldNames.storedFilter(["$geoNear": ["field": "where", "point": lisbon.near["point"] ?? .null, "filter": ["score": ["$gt": 0]]]], in: names)
        XCTAssertEqual(renamedNear["$geoNear"]?["field"], "at")
        XCTAssertEqual(renamedNear["$geoNear"]?["filter"]?["rank"], ["$gt": 0])
        XCTAssertEqual(tieOrder(try store.queryView("Place", renamedNear).data.map { ($0["id"]?.stringValue ?? "", $0["_distance"]?.numberValue ?? 0) }),
                       tieOrder(lisbon.answer))
    }

    // MARK: - 32: the typed surface

    func testTheTypedBuildersWriteTheOperatorsFilters() {
        let at = ModelGeoField<Never>("at")
        XCTAssertEqual(at.geoWithin(box: GeoBox(minLat: 1, maxLat: 2, minLng: 3, maxLng: 4)).documentFilter,
                       ["at": ["$geoWithin": ["box": ["minLat": 1, "maxLat": 2, "minLng": 3, "maxLng": 4]]]])
        XCTAssertEqual(at.geoWithin(center: GeoPoint(lat: 5, lng: 6), radiusMeters: 700).documentFilter,
                       ["at": ["$geoWithin": ["center": ["lat": 5, "lng": 6], "radiusMeters": 700]]])
        XCTAssertEqual(ModelFilter<Never>.geoNear(at, point: GeoPoint(lat: 1, lng: 2)).documentFilter,
                       ["$geoNear": ["field": "at", "point": ["lat": 1, "lng": 2]]])
        XCTAssertEqual(
            ModelFilter<Never>.geoNear(at, point: GeoPoint(lat: 1, lng: 2), k: 3, maxDistanceMeters: 4000, filter: ModelFilter(unchecked: ["rank": ["$gt": 1]]))
                .documentFilter,
            ["$geoNear": ["field": "at", "point": ["lat": 1, "lng": 2], "k": 3, "maxDistanceMeters": 4000, "filter": ["rank": ["$gt": 1]]]]
        )
    }

    // MARK: - E12: a $geoWithin inside $geoNear's filter

    func testAGeoWithinInsideAGeoNearsFilterAnswersOrIsRefusedNamingItsField() async throws {
        let contract = try contract()
        let (_, store) = try await fixtureStore("e12", contract)
        let iberia = try XCTUnwrap(contract.within.first { $0.name == "Iberia" })
        let inside = try store.queryView("Place", near(0, 0, k: 50, filter: within("at", iberia.within)), options: Self.all)
        XCTAssertEqual(ids(inside).sorted(), iberia.ids)
        let refused = refusal { _ = try store.queryView("Place", self.near(0, 0, filter: self.within("home", iberia.within))) }
        XCTAssertEqual(refused?.code, .queryIndexNotOnDevice)
        XCTAssertEqual(refused?.details?["field"], "home")
        XCTAssertEqual(refused?.details?["operator"], "$geoWithin")
    }
}

private extension Include {
    /// This include with its nested includes replaced by `leg`.
    func with(leg: Include) -> Include {
        Include(
            type: type, target: target, sourceField: sourceField, foreignKey: foreignKey, localField: localField, filter: filter, sort: sort,
            limit: limit, projection: projection, resultKey: resultKey, include: [leg]
        )
    }
}

/// #6589 behavior 25 — with no override, the candidate budget is 200,000:
/// a whole-world `$geoWithin` over 200,001 indexed points is refused naming
/// 200000, and over 200,000 it is answered. Rows planted by SQL.
final class Db3DeviceGeoBudgetHermeticTests: XCTestCase {

    func testTheBudgetIs200000Entries() async throws {
        let world = try await Db3DeviceIndexWorld.make("geo-budget-200k")
        defer { world.remove() }
        let store = try world.store("db3-big")
        try store.syncIndexes([Db3GeoStoreFixture.entry()])
        try world.exec(
            """
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 200001)
            INSERT INTO record_log_view (doc_id, _type, _id, _data)
              SELECT 'db3-big', 'Place', printf('p%06d', i), jsonb(json_object('at', json_object('lat', (i % 179) - 89.0, 'lng', (i % 359) - 179.0))) FROM n
            """
        )
        XCTAssertEqual(try world.rows("SELECT COUNT(*) AS n FROM \"\(Db3GeoStoreFixture.table("db3-big"))\"").first?["n"].intValue, 200_001)
        let whole: DocumentFilter = ["at": ["$geoWithin": ["box": ["minLat": -90, "maxLat": 90, "minLng": -180, "maxLng": 180]]]]
        do {
            _ = try store.countView("Place", whole)
            XCTFail("200,001 entries were answered")
        } catch let error as JsBaoError {
            XCTAssertEqual(error.code, .queryGeoBudgetExceeded)
            XCTAssertEqual(error.details?["budget"], 200000)
            XCTAssertTrue(error.message.contains("more than 200000 entries"), error.message)
        }
        try world.exec("DELETE FROM record_log_view WHERE doc_id = 'db3-big' AND _id = 'p000001'")
        XCTAssertEqual(try store.countView("Place", whole), 200_000)
    }
}

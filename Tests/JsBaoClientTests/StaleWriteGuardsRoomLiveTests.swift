import XCTest
@testable import JsBaoClient

/// #6918 behaviors 5 and 13, and edge case E12's room half — a guard the
/// Swift client builds is judged by a real room as the device judged it.
///
/// - Behavior 13: for every value kind (string, vector base64, number,
///   boolean, null, point, member present, member absent, whole set, empty
///   set) the guard Swift builds from the confirmed row holds on the device
///   and at the room, and once another client changes the value it is broken
///   on the device and refused `DB3_CONDITION_NOT_MET` by the room.
/// - Behavior 5: `$eqStrict` on each number of #6942's 18-value round-trip
///   list, written by a Swift client, confirmed by the room and read back,
///   holds on the device and at the room.
/// - E12: a guard on valid identifiers that are odd in Swift, JS or SQL
///   (`toString`, `select`, `order`) is judged as one on a plain name.
///   `_data` and `constructor` never reach a guard: the room refuses a write
///   naming either (a field starting with `_` is internal; `constructor` is
///   reserved), so no confirmed row holds one.
///
/// A guard is sent as the condition of a patch of another field, so the room
/// judges exactly the guard the builder made. The db3 of behaviors 13 and 5
/// is typed, as js-bao's suite's is: a point is a value only in a field
/// declared `geo`, and a set only in one declared `stringset`.
final class StaleWriteGuardsRoomLiveTests: XCTestCase {

    private var ctx: TestContext!
    private var live: RecordLogLiveApp!

    private static let note = PrimitiveSchema(name: "Note", fields: ["id": FieldDescriptor(type: .id)])

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        let app = try await ctx.createTestApp(name: "swift-stale-guards-room")
        live = try RecordLogLiveApp(ctx: ctx, app: app)
    }

    override func tearDown() async throws {
        for handle in subscriptions { handle.dispose() }
        subscriptions = []
        await live?.destroy()
        await ctx?.cleanup()
    }

    private static let typeSchema = [
        ("s", "type = \"string\""), ("v", "type = \"vector\"\ndims = 3\nelement = \"f32\""), ("n", "type = \"number\""),
        ("b", "type = \"boolean\""), ("z", "type = \"string\""), ("at", "type = \"geo\""), ("tags", "type = \"stringset\""),
        ("f", "type = \"number\""), ("touched", "type = \"number\""),
    ].map { "[models.Note.fields.\($0.0)]\n\($0.1)\n" }.joined(separator: "\n")

    /// A db3 created by `x` (typed when `typed`), and two clients holding it live.
    private func pair(typed: Bool = true) async throws -> (String, JsBaoClient, JsBaoClient) {
        var type: String?
        if typed {
            let name = "stale-guards-\(UUID().uuidString.prefix(6).lowercased())"
            _ = try await ctx.appRequest(
                method: "PUT", appId: live.app.appId, path: "/db3-types/\(name)", body: ["schema": Self.typeSchema], jwt: live.app.consoleJWT
            )
            type = name
        }
        let x = try await live.client("x", models: [])
        let info = try await x.db3.create(title: "Stale guards", type: type)
        let y = try await live.client("y", models: [])
        for client in [x, y] {
            let handle = try client.db3.subscribe(info.id)
            try await handle.ready()
            subscriptions.append(handle)
        }
        return (info.id, x, y)
    }

    private var subscriptions: [Db3Subscription] = []

    /// Commit `mutations` as one write through `client`'s binding and wait
    /// for the room's answer: `nil` when it applied, else the refusal's code.
    private func send(_ client: JsBaoClient, _ documentId: String, _ mutations: [RecordLogMutation]) async throws -> JsBaoErrorCode? {
        let binding = try live.binding(client, documentId)
        let entries = try binding.commit([RecordLogWrite(mutations: mutations)])
        let seq = try XCTUnwrap(entries.first?.seq)
        do {
            _ = try await binding.whenSettled(seq)
            return nil
        } catch let error as JsBaoError {
            return error.code
        }
    }

    private func row(_ client: JsBaoClient, _ documentId: String, _ id: String) throws -> RecordLogRow? {
        try live.binding(client, documentId).store.read(model: "Note", id: id)
    }

    private func deviceHolds(_ client: JsBaoClient, _ documentId: String, _ guardOf: StaleRecordGuard) throws -> Bool {
        let binding = try live.binding(client, documentId)
        let current = try row(client, documentId, guardOf.id)
        return try binding.store.reading { try staleGuardHolds($0, documentId: documentId, guardOf, current) }
    }

    /// The guard a save of `mutation` is re-sent with, built from `client`'s confirmed row.
    private func guardOf(_ client: JsBaoClient, _ documentId: String, _ mutation: RecordLogMutation) throws -> StaleSaveGuards {
        let expected = try row(client, documentId, mutation.id)
        return staleWriteGuards([mutation]) { _ in expected }
    }

    /// The guard judged at the room: the patch of `touched` carrying it applies.
    private func roomHolds(_ client: JsBaoClient, _ documentId: String, _ guardOf: StaleRecordGuard, touch: Int) async throws -> Bool {
        let code = try await send(client, documentId, [
            RecordLogMutation(model: "Note", id: guardOf.id, kind: .patch, fields: ["touched": .number(Double(touch))], condition: guardOf.condition),
        ])
        if let code, code != .db3ConditionNotMet { XCTFail("refused \(code.rawValue), not for the condition") }
        return code == nil
    }

    // MARK: - Behavior 13

    func testAGuardSwiftBuildsIsJudgedByTheRoomAsTheDeviceJudgesItForEveryValueKind() async throws {
        let (documentId, x, y) = try await pair()
        struct Kind {
            var id: String
            var initial: RecordLogMutation
            var then: RecordLogMutation? = nil
            var save: RecordLogMutation
            var change: RecordLogMutation
            var wire: Int
        }
        func patch(_ id: String, _ fields: [String: JSONValue]? = nil, deltas: [String: [String: Bool]]? = nil) -> RecordLogMutation {
            RecordLogMutation(model: "Note", id: id, kind: .patch, fields: fields, stringSetDeltas: deltas)
        }
        // Created as a typed create writes them: sets as members, the empty set added then removed.
        let kinds: [Kind] = [
            Kind(id: "string", initial: patch("string", ["s": "hello"]), save: patch("string", ["s": "mine"]), change: patch("string", ["s": "theirs"]), wire: 6),
            Kind(id: "vector", initial: patch("vector", ["v": "AACAPwAAAEAAAEBA"]), save: patch("vector", ["v": "AAAAAAAAgD8AAABA"]),
                 change: patch("vector", ["v": "AABAQAAAAEAAAIA/"]), wire: 6),
            Kind(id: "number", initial: patch("number", ["n": 1.5]), save: patch("number", ["n": 9]), change: patch("number", ["n": 2.5]), wire: 8),
            Kind(id: "boolean", initial: patch("boolean", ["b": false]), save: patch("boolean", ["b": true]), change: patch("boolean", ["b": true]), wire: 8),
            Kind(id: "null", initial: patch("null", ["z": nil]), save: patch("null", ["z": "mine"]), change: patch("null", ["z": "theirs"]), wire: 6),
            Kind(id: "point", initial: patch("point", ["at": ["lat": 1.25, "lng": -2.5]]), save: patch("point", ["at": ["lat": 0, "lng": 0]]),
                 change: patch("point", ["at": ["lat": 1.25, "lng": -2.6]]), wire: 7),
            Kind(id: "present", initial: patch("present", deltas: ["tags": ["a": true, "b": true]]), save: patch("present", deltas: ["tags": ["a": false]]),
                 change: patch("present", deltas: ["tags": ["a": false]]), wire: 6),
            Kind(id: "absent", initial: patch("absent", deltas: ["tags": ["a": true, "b": true]]), save: patch("absent", deltas: ["tags": ["q": true]]),
                 change: patch("absent", deltas: ["tags": ["q": true]]), wire: 7),
            Kind(id: "whole", initial: patch("whole", deltas: ["tags": ["a": true, "b": true]]), save: patch("whole", ["tags": ["c"]]),
                 change: patch("whole", deltas: ["tags": ["c": true]]), wire: 6),
            Kind(id: "empty", initial: patch("empty", deltas: ["tags": ["tmp": true]]), then: patch("empty", deltas: ["tags": ["tmp": false]]),
                 save: patch("empty", ["tags": ["c"]]), change: patch("empty", deltas: ["tags": ["d": true]]), wire: 6),
            Kind(id: "missing", initial: patch("missing", ["s": "here"]), save: patch("missing", ["s": "mine"]), change: patch("missing", ["s": nil]), wire: 6),
        ]
        for kind in kinds {
            var create = kind.initial
            create.kind = .create
            let created = try await send(x, documentId, [create] + (kind.then.map { [$0] } ?? []))
            XCTAssertNil(created, kind.id)
        }
        var bases: [String: RecordLogRow] = [:]
        for (at, kind) in kinds.enumerated() {
            let built = try guardOf(x, documentId, kind.save)
            XCTAssertNil(built.problem, kind.id)
            XCTAssertEqual(built.wire, kind.wire, kind.id)
            let record = try XCTUnwrap(built.records.first)
            XCTAssertNotNil(record.condition, kind.id)
            bases[kind.id] = try row(x, documentId, kind.id)
            XCTAssertTrue(try deviceHolds(x, documentId, record), "\(kind.id): \(record.json)")
            let held = try await roomHolds(x, documentId, record, touch: at)
            XCTAssertTrue(held, "\(kind.id): the room judged \(record.json) broken")
        }

        // Another client changes each value; the same guards break on both sides.
        for kind in kinds {
            let changed = try await send(y, documentId, [kind.change])
            XCTAssertNil(changed, kind.id)
        }
        try await eventually(timeout: 30, description: "x to hold every change") {
            try kinds.allSatisfy { kind in try self.row(x, documentId, kind.id) != bases[kind.id] }
        }
        for (at, kind) in kinds.enumerated() {
            // Built from the base x held before the change, as a stale save's guard is.
            let base = bases[kind.id]
            let record = try XCTUnwrap(staleWriteGuards([kind.save]) { _ in base }.records.first)
            XCTAssertFalse(try deviceHolds(x, documentId, record), "\(kind.id): \(record.json)")
            let held = try await roomHolds(x, documentId, record, touch: 100 + at)
            XCTAssertFalse(held, "\(kind.id): the room judged \(record.json) held")
        }
    }

    // MARK: - Behavior 5

    func testEqStrictHoldsOnEveryRoundTripNumberAfterASwiftClientWroteItAndReadItBack() async throws {
        let (documentId, x, _) = try await pair()
        let numbers: [(String, Double)] = [
            ("0", 0), ("-0", -0.0), ("1", 1), ("-3", -3), ("1.5", 1.5), ("0.1", 0.1), ("0.1 + 0.2", 0.1 + 0.2), ("1 / 3", 1.0 / 3),
            ("123456789.12345679", 123456789.12345679), ("5e-324", 5e-324), ("1.7976931348623157e308", 1.7976931348623157e308),
            ("2^53", 9_007_199_254_740_992), ("2^53 + 2", 9_007_199_254_740_994), ("1000000000000000100", Double("1000000000000000100")!),
            ("-1000000000000000100", Double("-1000000000000000100")!), ("9223372036854775807", Double("9223372036854775807")!), ("1e19", 1e19), ("1e21", 1e21),
        ]
        XCTAssertEqual(numbers.count, 18)
        for (at, (name, n)) in numbers.enumerated() {
            let created = try await send(x, documentId, [
                RecordLogMutation(model: "Note", id: "n\(at)", kind: .create, fields: ["f": .number(n)]),
            ])
            XCTAssertNil(created, name)
        }
        try await live.settled(x, documentId)
        let rows = try await live.roomRows(documentId, "Note")
        for (at, (name, n)) in numbers.enumerated() {
            let id = "n\(at)"
            XCTAssertEqual(try row(x, documentId, id)?["f"], .number(n), "\(name) read back unchanged")
            XCTAssertEqual((rows[id]?["f"] as? NSNumber)?.doubleValue, n, "\(name) confirmed by the room")
            let record = StaleRecordGuard(model: "Note", id: id, condition: ["f": ["$eqStrict": .number(n)]])
            XCTAssertTrue(try deviceHolds(x, documentId, record), name)
            let held = try await roomHolds(x, documentId, record, touch: at)
            XCTAssertTrue(held, "\(name): the room judged $eqStrict broken")
            // A neighbouring value is not equal.
            let other = StaleRecordGuard(model: "Note", id: id, condition: ["f": ["$eqStrict": .number(n == 0 ? 1 : n == .greatestFiniteMagnitude ? n.nextDown : n.nextUp)]])
            XCTAssertFalse(try deviceHolds(x, documentId, other), name)
        }
    }

    // MARK: - E12

    func testAGuardOnOddButValidIdentifiersIsJudgedAsOneOnAPlainName() async throws {
        let (documentId, x, y) = try await pair(typed: false)
        // The room refuses a write naming `_data` (internal) or `constructor` (reserved): no row holds either.
        for field in ["_data", "constructor"] {
            let refusedName = try await send(x, documentId, [
                RecordLogMutation(model: "Note", id: "refused-\(field)", kind: .create, fields: [field: "d"]),
            ])
            XCTAssertEqual(refusedName, .documentEntryInvalid, field)
        }
        let odd: [String: JSONValue] = ["toString": "t", "select": "s", "order": true, "plain": "p"]
        let refused = try await send(x, documentId, [RecordLogMutation(model: "Note", id: "odd", kind: .create, fields: odd)])
        XCTAssertNil(refused, "a record holding the odd names is accepted")
        for field in odd.keys.sorted() {
            let save = RecordLogMutation(model: "Note", id: "odd", kind: .patch, fields: [field: "mine"])
            let record = try XCTUnwrap(try guardOf(x, documentId, save).records.first)
            XCTAssertNotNil(record.condition, field)
            XCTAssertTrue(try deviceHolds(x, documentId, record), field)
            let held = try await roomHolds(x, documentId, record, touch: 1)
            XCTAssertTrue(held, field)
        }
        let before = try XCTUnwrap(try row(x, documentId, "odd"))
        let changed = try await send(y, documentId, [
            RecordLogMutation(model: "Note", id: "odd", kind: .patch, fields: odd.mapValues { _ in "theirs" }),
        ])
        XCTAssertNil(changed)
        try await eventually(timeout: 30, description: "x to hold y's change") {
            try self.row(x, documentId, "odd")?["plain"] == "theirs"
        }
        for field in odd.keys.sorted() {
            let save = RecordLogMutation(model: "Note", id: "odd", kind: .patch, fields: [field: "mine"])
            let record = try XCTUnwrap(staleWriteGuards([save]) { _ in before }.records.first)
            XCTAssertFalse(try deviceHolds(x, documentId, record), field)
            let held = try await roomHolds(x, documentId, record, touch: 2)
            XCTAssertFalse(held, field)
        }
    }
}

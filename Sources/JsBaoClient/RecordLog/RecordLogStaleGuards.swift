import Foundation

// The guards a save the room refused as stale is re-sent with (js-bao's
// `stale-guards.ts`, clause for clause): per record of the save, a condition
// comparing what the save writes against the row this client expects the
// record to hold, so the room applies the save only when nobody changed
// what it wrote since.
//
// - A patch guards only the fields it sets: a whole value by equality
//   (`null` for a missing or `null` field, a point by its `lat` and `lng`, a
//   boolean or a number by `$eqStrict`, so a value retyped between `false`
//   and `0` or `true` and `1` fails the guard), a string-set member it adds
//   or removes by its presence (`$contains`) or absence (`$notContains`), and
//   a set it writes whole (`null` included) by its size and members, an
//   empty or missing set as either.
// - An increment generates no guard: the room needs only the record live.
// - A create of a record with no expected row carries `ifNotExists`; one over
//   a record the client held is guarded as a delete is.
// - A delete guards every field of the expected row, and no field absent
//   from it.
// - Several mutations of one record carry one guard, on the first, built from
//   the row before the save; the app's own condition is kept, joined with the
//   generated one.
//
// A row's fields are walked in their names' byte order, which is the order a
// JS client walks a row whose keys are sorted: both clients build the same
// `$and` for the same save.

/// The room wire version from which a write condition may use `$notContains` and point `$eq`.
let staleGuardOperatorsWire = 7

/// The room wire version from which a write condition may use `$eqStrict`.
let staleStrictEqualityWire = 8

/// The wire version every room this client speaks to judges today's condition operators at.
let staleGuardBaseWire = 6

/// The most levels a re-send's complete condition may nest: a room's SQLite
/// refuses a judging statement whose expression tree is deeper than it
/// allows, and does not answer the entry. Kept a few levels under the room's.
let staleGuardMaxDepth = 95

/// The fields a condition cannot name as a record's own: they read the record's id and model.
private let staleSystemFields: Set<String> = ["id", "type"]

/// One record's generated guard.
struct StaleRecordGuard: Equatable, Sendable {
    var model: String
    var id: String
    /// The generated condition, when the record has one.
    var condition: JSONValue?
    /// The record must have no live row.
    var ifNotExists: Bool = false

    var key: RecordLogRecordKey { RecordLogRecordKey(model: model, id: id) }

    /// The guard as js-bao stores it: `{ model, id, condition?, ifNotExists? }`.
    var json: JSONValue {
        var object: [String: JSONValue] = ["model": .string(model), "id": .string(id)]
        if let condition { object["condition"] = condition }
        if ifNotExists { object["ifNotExists"] = .bool(true) }
        return .object(object)
    }

    init(model: String, id: String, condition: JSONValue? = nil, ifNotExists: Bool = false) {
        self.model = model
        self.id = id
        self.condition = condition
        self.ifNotExists = ifNotExists
    }

    init?(json: JSONValue?) {
        guard let model = json?["model"]?.stringValue, let id = json?["id"]?.stringValue else { return nil }
        self.init(model: model, id: id, condition: json?["condition"], ifNotExists: json?["ifNotExists"]?.boolValue == true)
    }
}

/// A stale save's mutations with their guards, and what the guards need.
struct StaleSaveGuards: Equatable, Sendable {
    /// The save's mutations, each record's first carrying its guard joined with the app's own condition.
    var mutations: [RecordLogMutation]
    /// Per record of the save, in the order the save first names it, its generated guard.
    var records: [StaleRecordGuard]
    /// The lowest wire version a room must report in `record.opened` to judge
    /// every guard: 6 for today's operators, ``staleGuardOperatorsWire`` for
    /// `$notContains` or point `$eq`, ``staleStrictEqualityWire`` for `$eqStrict`.
    var wire: Int
    /// Why a mutation's complete condition cannot be judged (``recordLogConditionProblem(_:)``), or `nil`.
    var problem: String?

    /// The guards as js-bao answers them: `{ mutations, records, wire, problem }`.
    var json: JSONValue {
        .object([
            "mutations": .array(mutations.map(\.json)),
            "records": .array(records.map(\.json)),
            "wire": .number(Double(wire)),
            "problem": problem.map(JSONValue.string) ?? .null,
        ])
    }
}

/// A clause of a generated condition, and the lowest room wire version that judges it.
private struct StaleClause {
    var clause: JSONValue
    var wire: Int
}

/// Whether `value` is a geo point as a record holds it.
private func staleIsPoint(_ value: JSONValue?) -> Bool {
    guard case .object(let object)? = value else { return false }
    return object["lat"]?.numberValue != nil && object["lng"]?.numberValue != nil
}

/// `fields`' names in byte order.
private func staleSortedNames<T>(_ fields: [String: T]) -> [String] {
    fields.keys.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
}

/// The clause that a set field still holds exactly `members` (an empty or missing set as either).
private func staleWholeSet(_ field: String, _ members: [JSONValue]) -> StaleClause {
    if members.isEmpty {
        return StaleClause(clause: ["$or": [.object([field: .null]), .object([field: ["$size": 0]])]], wire: staleGuardBaseWire)
    }
    return StaleClause(
        clause: .object([field: ["$size": .number(Double(members.count)), "$all": .array(members)]]), wire: staleGuardBaseWire
    )
}

/// The clause that `field` still holds `value` whole (`nil`: the row lacks it).
/// `set`: the write treats the field as a string set.
private func staleWholeValue(_ field: String, _ value: JSONValue?, set: Bool) -> StaleClause {
    switch value {
    case .array(let members)?:
        return staleWholeSet(field, members)
    case nil, .null?:
        return set ? staleWholeSet(field, []) : StaleClause(clause: .object([field: .null]), wire: staleGuardBaseWire)
    case let value? where staleIsPoint(value):
        let point: JSONValue = ["lat": value["lat"] ?? .null, "lng": value["lng"] ?? .null]
        return StaleClause(clause: .object([field: ["$eq": point]]), wire: staleGuardOperatorsWire)
    case .bool?, .number?:
        return StaleClause(clause: .object([field: ["$eqStrict": value!]]), wire: staleStrictEqualityWire)
    case let value?:
        return StaleClause(clause: .object([field: value]), wire: staleGuardBaseWire)
    }
}

/// The clause that a set member is still present, or still absent, as the expected `value` holds it.
private func staleMember(_ field: String, _ value: JSONValue?, _ name: String) -> StaleClause {
    if let value, !value.isNull, value.arrayValue == nil { return staleWholeValue(field, value, set: false) }
    // By bytes, as js-bao compares strings: canonically equivalent spellings are different members.
    let held = value?.arrayValue?.contains { $0.stringValue.map { Array($0.utf8) == Array(name.utf8) } ?? false } ?? false
    return held
        ? StaleClause(clause: .object([field: ["$contains": .string(name)]]), wire: staleGuardBaseWire)
        : StaleClause(clause: .object([field: ["$notContains": .string(name)]]), wire: staleGuardOperatorsWire)
}

/// A string-set change in `fields` (`{ $add, $remove, $clear }`), or `nil` when `value` is none.
private func staleSetChange(_ value: JSONValue) -> (add: [String], remove: [String], clear: Bool)? {
    guard case .object(let op) = value, op["$add"] != nil || op["$remove"] != nil || op["$clear"] != nil else { return nil }
    func list(_ value: JSONValue?) -> [String] { value?.arrayValue?.compactMap(\.stringValue) ?? [] }
    return (list(op["$add"]), list(op["$remove"]), op["$clear"]?.boolValue == true)
}

/// The clauses guarding what `mutation` writes on a record whose expected row is `expected`.
private func staleClauses(_ mutation: RecordLogMutation, _ expected: RecordLogRow) -> [StaleClause] {
    var out: [StaleClause] = []
    switch mutation.kind {
    case .increment:
        return out
    case .delete, .create:
        for field in staleSortedNames(expected) where !staleSystemFields.contains(field) {
            out.append(staleWholeValue(field, expected[field], set: false))
        }
        return out
    default:
        break
    }
    let fields = mutation.fields ?? [:]
    for field in staleSortedNames(fields) where !staleSystemFields.contains(field) {
        let value = fields[field]!
        let change = staleSetChange(value)
        if let change, !change.clear {
            for name in change.add + change.remove { out.append(staleMember(field, expected[field], name)) }
            continue
        }
        let held = expected[field]
        let set = change != nil || value.arrayValue != nil || (value.isNull && held?.arrayValue != nil)
        out.append(staleWholeValue(field, held, set: set))
    }
    let deltas = mutation.stringSetDeltas ?? [:]
    for field in staleSortedNames(deltas) where !staleSystemFields.contains(field) {
        for name in staleSortedNames(deltas[field] ?? [:]) { out.append(staleMember(field, expected[field], name)) }
    }
    return out
}

/// The clauses as one condition: one clause alone, several joined with `$and`, each clause once.
private func staleJoined(_ clauses: [JSONValue]) -> JSONValue? {
    // Keyed by bytes: Swift's string equality would merge canonically equivalent members' clauses.
    var seen = Set<[UInt8]>()
    let unique = clauses.filter { seen.insert(Array(RecordLogJSON.text($0).utf8)).inserted }
    if unique.isEmpty { return nil }
    return unique.count == 1 ? unique[0] : ["$and": .array(unique)]
}

/// The guards a stale save is re-sent with.
///
/// - Parameters:
///   - mutations: The save's mutations, `m` first, as it was written.
///   - expectedOf: Each record's expected row (`nil`: the client expects no live record).
/// - Returns: The mutations with their guards, each record's guard, the
///   lowest room wire version that judges them all, and why a complete
///   condition cannot be judged (`nil`: every one can).
func staleWriteGuards(
    _ mutations: [RecordLogMutation], expectedOf: (RecordLogRecordKey) -> RecordLogRow?
) -> StaleSaveGuards {
    var order: [RecordLogRecordKey] = []
    var groups: [RecordLogRecordKey: (first: Int, mutations: [RecordLogMutation])] = [:]
    for (at, mutation) in mutations.enumerated() {
        if groups[mutation.key] == nil {
            order.append(mutation.key)
            groups[mutation.key] = (at, [])
        }
        groups[mutation.key]!.mutations.append(mutation)
    }
    var out = mutations
    var records: [StaleRecordGuard] = []
    var wire = staleGuardBaseWire
    for key in order {
        let (first, own) = groups[key]!
        var guardOf = StaleRecordGuard(model: key.model, id: key.id)
        if let expected = expectedOf(key) {
            let clauses = own.flatMap { staleClauses($0, expected) }
            for clause in clauses { wire = max(wire, clause.wire) }
            guardOf.condition = staleJoined(clauses.map(\.clause))
        } else if own[0].kind == .create {
            // No live record expected: a create needs none; a patch, increment or delete has nothing to compare.
            guardOf.ifNotExists = true
        }
        records.append(guardOf)
        if guardOf.ifNotExists { out[first].ifNotExists = true }
        if let condition = guardOf.condition {
            out[first].condition = out[first].condition.map { ["$and": [$0, condition]] } ?? condition
        }
    }
    // Judged as the room judges a condition: translated, and within its statement's bound parameters.
    let problem = out.lazy.compactMap { mutation in
        mutation.condition.flatMap { recordLogConditionProblem($0) ?? recordLogConditionBindsProblem($0) }
    }.first
    return StaleSaveGuards(mutations: out, records: records, wire: wire, problem: problem)
}

/// The lowest room wire version that judges every operator `condition` uses:
/// ``staleStrictEqualityWire`` for `$eqStrict`, ``staleGuardOperatorsWire``
/// for `$notContains` or `$eq` with a point, 6 otherwise. Read from the
/// condition as it is sent, the app's own part included (js-bao's `conditionWire`).
func staleConditionWire(_ condition: JSONValue) -> Int {
    var wire = staleGuardBaseWire
    func walk(_ node: JSONValue) {
        switch node {
        case .array(let items):
            items.forEach(walk)
        case .object(let object):
            for (key, value) in object {
                if key == "$eqStrict" {
                    wire = max(wire, staleStrictEqualityWire)
                } else if key == "$notContains" || (key == "$eq" && staleIsPoint(value)) {
                    wire = max(wire, staleGuardOperatorsWire)
                }
                walk(value)
            }
        default:
            break
        }
    }
    walk(condition)
    return wire
}

/// Whether `guardOf` holds on `row` (`nil`: no live record), as the room
/// judges it: `ifNotExists` on no live row, a condition on a live row that
/// matches it. A record with neither holds. Reads nothing stored.
func staleGuardHolds(
    _ sql: RecordLogSql, documentId: String, _ guardOf: StaleRecordGuard, _ row: RecordLogRow?
) throws -> Bool {
    if guardOf.ifNotExists && row != nil { return false }
    guard let condition = guardOf.condition else { return true }
    guard let row else { return false }
    return try recordLogConditionHolds(sql, documentId: documentId, guardOf.key, row, condition)
}

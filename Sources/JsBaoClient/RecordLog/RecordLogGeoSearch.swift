import Foundation

/// Geo queries over a db3 `geo` field on this device: the grammar of
/// `$geoWithin` and `$geoNear`, the distance every side measures, the R*Tree
/// reads a search shape takes, the candidate budget and the refusals. The
/// Swift port of js-bao's `query/geoSearch.ts` and `findGeoInRead`, constant
/// for constant and sentence for sentence, so this device answers and refuses
/// as the server and the JS client do.
///
/// `$geoWithin` is a field condition:
///
/// ```
/// ["at": ["$geoWithin": ["box": ["minLat": 36, "maxLat": 44, "minLng": -10, "maxLng": 4]]]]
/// ["at": ["$geoWithin": ["center": ["lat": 38.7, "lng": -9.1], "radiusMeters": 5000]]]
/// ```
///
/// A box keeps the records whose point has `minLat <= lat <= maxLat` and
/// `minLng <= lng <= maxLng`; with `minLng > maxLng` it crosses 180°. A
/// circle keeps the records whose haversine distance from `center`, on a
/// sphere of ``earthRadiusMeters``, is at most `radiusMeters`. Boundaries
/// are included. `$geoNear` is a filter's only key: the `k` nearest matching
/// records, each with `_distance` in meters, by distance then `_id`.
///
/// Every answer is read from the field's geo index (an R*Tree of 32-bit
/// bounds rounded outward), each candidate then checked exactly on the
/// stored doubles. Pure: it builds SQL and runs nothing.
enum RecordLogGeoSearch {

    /// The mean Earth radius every geo distance is measured on, in meters.
    static let earthRadiusMeters = 6371008.8

    /// The largest `radiusMeters` (and `$geoNear.maxDistanceMeters`): half the Earth's circumference.
    static let maxRadiusMeters = Double.pi * earthRadiusMeters

    /// The most entries of a geo index one geo operator may read: a shape
    /// holding more, or a `$geoNear` whose widening reaches a box holding
    /// more, is refused `.queryGeoBudgetExceeded` rather than answered
    /// partially. js-bao's `DB3_GEO_CANDIDATE_BUDGET`.
    static let candidateBudget = 200_000

    /// `$geoNear`'s `k` when the query gives none.
    static let nearDefaultK = 10

    /// The largest `$geoNear.k`.
    static let nearMaxK = 10_000

    /// The radius of the first circle `$geoNear` searches, in meters.
    static let nearFirstRadiusMeters = 1000.0

    /// How much each circle `$geoNear` searches widens the one before.
    static let nearWidenFactor = 4.0

    /// How many circles `$geoNear` searches (1,000 m × 4^i, i = 0..7) before it reads one whole box.
    static let nearWidenSteps = 8

    /// The read that holds every entry: the whole world.
    static let worldRead = GeoBox(minLat: -90, maxLat: 90, minLng: -180, maxLng: 180)

    /// A read that holds no entry: no point's latitude reaches 91.
    static let emptyRead = GeoBox(minLat: 91, maxLat: -91, minLng: 181, maxLng: -181)

    /// How far a circle's enclosing box is widened past its exact extent, in degrees.
    private static let circlePadDegrees = 1e-9

    /// The keys a filter answers a `$geoNear`'s distance under.
    static let distanceKey = "_distance"

    // MARK: - Refusals

    /// Malformed geo query arguments: `.db3GeoInvalid`, `details {model, field}` (`field` null when the operator names none).
    static func invalid(model: String, field: String?, _ message: String) -> JsBaoError {
        JsBaoError(code: .db3GeoInvalid, message: message, details: ["model": .string(model), "field": field.map { .string($0) } ?? .null])
    }

    /// A geo query whose search reads more index entries than `budget`.
    static func budgetExceeded(model: String, field: String, operator op: String, budget: Int) -> JsBaoError {
        let advice = op == "$geoNear"
            ? "give it a maxDistanceMeters, or a filter on the point, to narrow the search"
            : "narrow the shape or add conditions to narrow it"
        return JsBaoError(
            code: .queryGeoBudgetExceeded,
            message: "\(op) on \(model).\(field) reads more than \(budget) entries of its geo index: \(advice)",
            details: ["model": .string(model), "field": .string(field), "operator": .string(op), "budget": .number(Double(budget))]
        )
    }

    /// A geo operator on a field with no geo index on this device:
    /// `.queryIndexNotOnDevice` naming the operator, model and field, and the
    /// index when one is placed on the server only.
    static func notOnDevice(operator op: String, model: String, field: String?, index: String?) -> JsBaoError {
        var details: [String: JSONValue] = ["operator": .string(op), "model": .string(model), "field": field.map { .string($0) } ?? .null]
        if let index { details["index"] = .string(index) }
        let subject = "\(op) on \(model)\(field.map { ".\($0)" } ?? "")"
        return JsBaoError(
            code: .queryIndexNotOnDevice,
            message: index.map {
                "\(subject) needs a geo index on this device: \($0) is built on the server only, so query the server or register it with on: \"both\""
            } ?? "\(subject) needs a geo index on this device, and this device holds none over the field",
            details: details
        )
    }

    /// A geo operator on a geo index this device declined: `.db3IndexDeclinedOnDevice`, naming `accept`.
    static func declined(model: String, index: String, reason: String) -> JsBaoError {
        JsBaoError(
            code: .db3IndexDeclinedOnDevice,
            message: "\(model)'s geo index \(index) is not built on this device (\(reason)): accept it with "
                + "client.db3.indexes.accept(db3Id, name: \"\(index)\") to build it here, or query through the server",
            details: ["model": .string(model), "index": .string(index), "kind": "geo"]
        )
    }

    /// A geo operator on a geo index this device holds the entry of but no R*Tree for.
    static func notBuilt(model: String, on: Db3IndexPlacement, reason: String) -> JsBaoError {
        JsBaoError(
            code: .db3IndexPlacementUnsupported,
            message: "\(model)'s geo index is not built on this device (\(RecordLogTextSearch.engine)): \(reason)",
            details: ["kind": "geo", "on": .string(on.rawValue), "engine": .string(RecordLogTextSearch.engine), "reason": .string(reason)]
        )
    }

    /// A plain query refusal, as `$near`'s placement is refused.
    private static func query(_ message: String) -> JsBaoError {
        JsBaoError(code: .invalidArgument, message: message)
    }

    /// The refusal of a `$geoNear` nested under `$and` or `$or`, or in an include's filter.
    static func nestedNear() -> JsBaoError {
        query("$geoNear is allowed only at the top level of a query's filter: it is the filter's only key, its other conditions under $geoNear.filter")
    }

    /// The refusal of a geo read over other than one db3.
    static func oneDb3(operator op: String, documents: Int) -> JsBaoError {
        query("\(op) reads one db3's geo index: give exactly one db3, not \(documents)")
    }

    /// The refusal of a geo operator in a write's condition.
    static func inWriteCondition(operator op: String) -> String {
        "condition: \(op) is not allowed in a write condition; read the records with a query and write them by id"
    }

    // MARK: - $geoWithin

    /// A `$geoWithin` as a query states it, checked.
    enum Shape: Equatable {
        case box(GeoBox)
        case circle(center: GeoPoint, radiusMeters: Double)
    }

    /// `value` as a coordinate on an axis of `limit` degrees, or why it is not one.
    private static func coordinateProblem(_ value: JSONValue?, limit: Double, name: String) -> String? {
        guard case .number(let n)? = value, n.isFinite else { return "\(name) must be a finite number" }
        if n < -limit || n > limit { return "\(name) \(GeoRule.jsString(n)) is outside -\(Int(limit))..\(Int(limit))" }
        return nil
    }

    /// Whether `value` is a radius in meters from 0 to ``maxRadiusMeters``.
    static func isRadius(_ value: JSONValue?) -> Bool {
        guard case .number(let n)? = value else { return false }
        return n.isFinite && n >= 0 && n <= maxRadiusMeters
    }

    /// The keys of `object` in byte order: a dictionary keeps no text order, and a refusal names one key.
    private static func ordered(_ object: [String: JSONValue]) -> [String] {
        object.keys.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
    }

    /// A `$geoWithin`'s argument, checked; refused `.db3GeoInvalid` with js-bao's sentence.
    static func parseWithin(_ value: JSONValue, model: String, field: String) throws -> Shape {
        let refuse = { (message: String) in invalid(model: model, field: field, "$geoWithin on \(model).\(field): \(message)") }
        let usage = "it is { box: { minLat, maxLat, minLng, maxLng } } or { center: { lat, lng }, radiusMeters }"
        guard case .object(let object) = value else { throw refuse(usage) }
        if object.count == 1, let box = object["box"] {
            guard case .object(let edges) = box else { throw refuse(usage) }
            let keys = ["minLat", "maxLat", "minLng", "maxLng"]
            if let extra = ordered(edges).first(where: { !keys.contains($0) }) {
                throw refuse("a box takes minLat, maxLat, minLng and maxLng, not \(PrimitiveValue.jsonEncodeString(extra))")
            }
            for key in keys {
                guard edges[key] != nil else { throw refuse("a box needs \(key)") }
                if let problem = coordinateProblem(edges[key], limit: key.hasSuffix("Lat") ? 90 : 180, name: "box.\(key)") { throw refuse(problem) }
            }
            let checked = GeoBox(
                minLat: edges["minLat"]?.numberValue ?? 0, maxLat: edges["maxLat"]?.numberValue ?? 0,
                minLng: edges["minLng"]?.numberValue ?? 0, maxLng: edges["maxLng"]?.numberValue ?? 0
            )
            if checked.minLat > checked.maxLat {
                throw refuse("box.minLat \(GeoRule.jsString(checked.minLat)) is above box.maxLat \(GeoRule.jsString(checked.maxLat))")
            }
            return .box(checked)
        }
        if object.count == 2, let center = object["center"], object["radiusMeters"] != nil {
            guard let point = GeoRule.point(center) else {
                throw refuse("center must be a point: { lat, lng } in degrees, lat -90..90 and lng -180..180")
            }
            guard isRadius(object["radiusMeters"]), let radius = object["radiusMeters"]?.numberValue else {
                throw refuse("radiusMeters must be a number of meters from 0 to \(GeoRule.jsString(maxRadiusMeters))")
            }
            return .circle(center: point, radiusMeters: radius)
        }
        throw refuse(usage)
    }

    // MARK: - Distance

    /// The haversine distance in meters from a query point to the point whose
    /// stored coordinates `lat` and `lng` read, on a sphere of
    /// ``earthRadiusMeters``. Binds the query point's lat, lat again and lng.
    /// Clamped, so the antipode is π × the radius and never NaN.
    static func distanceSQL(lat: String, lng: String) -> String {
        "2 * \(GeoRule.jsString(earthRadiusMeters)) * asin(min(1.0, sqrt("
            + "pow(sin(radians(\(lat) - ?) / 2), 2) + "
            + "cos(radians(?)) * cos(radians(\(lat))) * pow(sin(radians(\(lng) - ?) / 2), 2))))"
    }

    /// The binds of ``distanceSQL(lat:lng:)`` for `point`.
    static func distanceParams(_ point: GeoPoint) -> [Any] {
        [point.lat, point.lat, point.lng]
    }

    // MARK: - R*Tree reads

    private static func degrees(_ radians: Double) -> Double { radians * 180 / Double.pi }

    /// A box's R*Tree reads: one, or two (`[minLng, 180]` and `[-180, maxLng]`) when it crosses 180°.
    static func boxReads(_ box: GeoBox) -> [GeoBox] {
        if box.minLng <= box.maxLng { return [box] }
        return [
            GeoBox(minLat: box.minLat, maxLat: box.maxLat, minLng: box.minLng, maxLng: 180),
            GeoBox(minLat: box.minLat, maxLat: box.maxLat, minLng: -180, maxLng: box.maxLng),
        ]
    }

    /// The R*Tree reads of the box enclosing a circle of `radiusMeters`
    /// around `center`, padded by 1e-9°: every longitude, latitude clamped,
    /// when the circle reaches a pole; else the latitude span and the widest
    /// longitude span of the circle, split at ±180 when it reaches past
    /// either, so points stored at 180 and at -180 are both read.
    static func circleReads(center: GeoPoint, radiusMeters: Double) -> [GeoBox] {
        let delta = radiusMeters / earthRadiusMeters
        let minLat = center.lat - degrees(delta) - circlePadDegrees
        let maxLat = center.lat + degrees(delta) + circlePadDegrees
        if minLat <= -90 || maxLat >= 90 || delta >= Double.pi / 2 {
            return [GeoBox(minLat: max(-90, minLat), maxLat: min(90, maxLat), minLng: -180, maxLng: 180)]
        }
        let spread = degrees(asin(min(1, sin(delta) / cos(center.lat * Double.pi / 180)))) + circlePadDegrees
        let minLng = center.lng - spread
        let maxLng = center.lng + spread
        if minLng <= -180 {
            return [
                GeoBox(minLat: minLat, maxLat: maxLat, minLng: minLng + 360, maxLng: 180),
                GeoBox(minLat: minLat, maxLat: maxLat, minLng: -180, maxLng: maxLng),
            ]
        }
        if maxLng >= 180 {
            return [
                GeoBox(minLat: minLat, maxLat: maxLat, minLng: minLng, maxLng: 180),
                GeoBox(minLat: minLat, maxLat: maxLat, minLng: -180, maxLng: maxLng - 360),
            ]
        }
        return [GeoBox(minLat: minLat, maxLat: maxLat, minLng: minLng, maxLng: maxLng)]
    }

    /// The R*Tree reads of a `$geoWithin` shape.
    static func shapeReads(_ shape: Shape) -> [GeoBox] {
        switch shape {
        case .box(let box): return boxReads(box)
        case .circle(let center, let radius): return circleReads(center: center, radiusMeters: radius)
        }
    }

    private static func quoted(_ name: String) -> String { "\"\(name.replacingOccurrences(of: "\"", with: "\"\""))\"" }

    /// One R*Tree read of `table` as a statement selecting `id`, with four binds (``readParams(_:)``).
    static func readSQL(_ table: String) -> String {
        "SELECT id FROM \(quoted(table)) WHERE maxLat >= ? AND minLat <= ? AND maxLng >= ? AND minLng <= ?"
    }

    /// The binds of ``readSQL(_:)`` for `read`.
    static func readParams(_ read: GeoBox) -> [Any] {
        [read.minLat, read.maxLat, read.minLng, read.maxLng]
    }

    /// The statement counting a shape's candidates in `table`: the distinct
    /// entries of its `reads` reads, at most `budget + 1`, reading the R*Tree
    /// only. Two reads are counted as `SELECT DISTINCT` over their `UNION
    /// ALL`, which stops once `budget + 1` distinct entries are found.
    static func candidateCountSQL(_ table: String, reads: Int, budget: Int) -> String {
        let limit = max(0, budget) + 1
        if reads <= 1 { return "SELECT COUNT(*) AS n FROM (\(readSQL(table)) LIMIT \(limit))" }
        let union = Array(repeating: readSQL(table), count: reads).joined(separator: " UNION ALL ")
        return "SELECT COUNT(*) AS n FROM (SELECT DISTINCT id FROM (\(union)) LIMIT \(limit))"
    }

    // MARK: - $geoNear

    /// A `$geoNear` as a query states it, checked.
    struct Near: Equatable {
        var field: String
        var point: GeoPoint
        var k: Int
        var maxDistanceMeters: Double?
        /// The conditions on the model's other fields, `[:]` when none.
        var filter: DocumentFilter
    }

    private static let nearKeys: Set<String> = ["field", "point", "k", "maxDistanceMeters", "filter"]

    /// Whether `filter` asks for `$geoNear` at its top level.
    static func hasNear(_ filter: DocumentFilter?) -> Bool { filter?["$geoNear"] != nil }

    /// Whether `value` uses any of `operators` as a key, at any depth.
    private static func uses(_ value: JSONValue?, _ operators: Set<String>) -> Bool {
        switch value {
        case .array(let members)?: return members.contains { uses($0, operators) }
        case .object(let object)?: return object.contains { operators.contains($0.key) || uses($0.value, operators) }
        default: return false
        }
    }

    /// Whether a geo condition leads `filter`: a top-level `$geoNear`, or a
    /// `$geoWithin` among its top-level conjuncts (a field of the filter, or
    /// of a filter under its top-level `$and`, at any depth of `$and`). Such a
    /// read's rows are found from the geo index's candidates, by rowid.
    static func conditionLeads(_ filter: DocumentFilter?) -> Bool {
        guard let filter else { return false }
        for (key, value) in filter {
            if key == "$geoNear" { return true }
            if key == "$and", let branches = value.arrayValue, branches.contains(where: { conditionLeads($0.objectValue) }) { return true }
            if !key.hasPrefix("$"), value.objectValue?["$geoWithin"] != nil { return true }
        }
        return false
    }

    /// Judge where a top-level `$geoNear` stands: the filter's only key, in
    /// a query with no sort, with neither `$near`, `$search` nor `$geoNear`
    /// in its filter. A plain refusal naming the rule, as `$near`'s is.
    static func judgeNearPlacement(_ filter: DocumentFilter, sorted: Bool) throws {
        if filter.count != 1 { throw query("$geoNear is the only key of its filter: put the other conditions under $geoNear.filter") }
        if sorted { throw query("$geoNear orders by distance, then _id: a query with $geoNear takes no sort") }
        if uses(filter["$geoNear"]?.objectValue?["filter"], ["$near", "$search", "$geoNear"]) {
            throw query("$geoNear's filter takes neither $near, $search nor $geoNear")
        }
    }

    /// The geo field a `$geoNear` names; refused `.db3GeoInvalid` when it names none, or a name that is not an identifier.
    static func nearField(_ value: JSONValue, model: String) throws -> String {
        let field = value.objectValue?["field"]
        if case .string(let name)? = field, RecordLogSchema.isValidIdentifier(name) { return name }
        throw invalid(
            model: model, field: field?.stringValue,
            "$geoNear is { field, point: { lat, lng }, k?, maxDistanceMeters?, filter? }: field must name a geo field"
        )
    }

    /// A `$geoNear`'s arguments, checked (its placement judged first); refused `.db3GeoInvalid` with js-bao's sentence.
    static func parseNear(_ value: JSONValue, model: String) throws -> Near {
        let field = try nearField(value, model: model)
        let near = value.objectValue ?? [:]
        let refuse = { (message: String) in invalid(model: model, field: field, "$geoNear on \(model).\(field): \(message)") }
        if let extra = ordered(near).first(where: { !nearKeys.contains($0) }) {
            throw refuse("it takes field, point, k, maxDistanceMeters and filter, not \(PrimitiveValue.jsonEncodeString(extra))")
        }
        guard let point = near["point"].flatMap(GeoRule.point) else {
            throw refuse("point must be a point: { lat, lng } in degrees, lat -90..90 and lng -180..180")
        }
        let k: Int
        if let given = near["k"] {
            guard case .number(let n) = given, n.isFinite, n.rounded() == n, n >= 1, n <= Double(nearMaxK) else {
                throw refuse("k must be an integer from 1 to \(nearMaxK)")
            }
            k = Int(n)
        } else {
            k = nearDefaultK
        }
        if near["maxDistanceMeters"] != nil && !isRadius(near["maxDistanceMeters"]) {
            throw refuse("maxDistanceMeters must be a number of meters from 0 to \(GeoRule.jsString(maxRadiusMeters))")
        }
        let filter: DocumentFilter
        switch near["filter"] {
        case nil: filter = [:]
        case .object(let object)?: filter = object
        default: throw refuse("filter must be a filter object")
        }
        return Near(field: field, point: point, k: k, maxDistanceMeters: near["maxDistanceMeters"]?.numberValue, filter: filter)
    }

    /// The radii `$geoNear` searches before its whole box: 1,000 m × 4^i for
    /// i = 0..7, never reaching `maxDistanceMeters`.
    static func nearRadii(_ maxDistanceMeters: Double?) -> [Double] {
        var radii: [Double] = []
        for i in 0..<nearWidenSteps {
            let radius = nearFirstRadiusMeters * pow(nearWidenFactor, Double(i))
            if let maxDistanceMeters, radius >= maxDistanceMeters { break }
            radii.append(radius)
        }
        return radii
    }

    /// The box `$geoNear` reads after its last circle: the circle of `maxDistanceMeters`, or every entry.
    static func nearWholeReads(_ near: Near) -> [GeoBox] {
        near.maxDistanceMeters.map { circleReads(center: near.point, radiusMeters: $0) } ?? [worldRead]
    }

    // MARK: - A read's geo operators

    /// One geo operator a read uses: the model whose filter holds it, the field
    /// it names (`nil` when it names none), the operator, and where: the
    /// read's filter top (`root`), nested under `$and`, `$or` or a
    /// `$geoNear`'s filter (`nested`), or an include's filter (`include`).
    struct Found: Equatable {
        enum Place: Equatable { case root, nested, include }
        var model: String
        var field: String?
        var operatorName: String
        var place: Place
    }

    /// Every geo operator in a read: its filter and each include spec's filter,
    /// at any depth (js-bao's `findGeoInRead`). Reads nothing.
    static func find(_ model: String, _ filter: DocumentFilter?, include: [Include]? = nil) -> [Found] {
        var found: [Found] = []
        func walk(_ of: String, _ value: JSONValue?, _ place: Found.Place) {
            guard case .object(let object)? = value else { return }
            let inner: Found.Place = place == .include ? .include : .nested
            for key in ordered(object) {
                let member = object[key]
                if key == "$and" || key == "$or" {
                    for branch in member?.arrayValue ?? [] { walk(of, branch, inner) }
                } else if key == "$geoNear" {
                    found.append(Found(model: of, field: member?.objectValue?["field"]?.stringValue, operatorName: "$geoNear", place: place))
                    walk(of, member?.objectValue?["filter"], inner)
                } else if !key.hasPrefix("$"), member?.objectValue?["$geoWithin"] != nil {
                    found.append(Found(model: of, field: key, operatorName: "$geoWithin", place: place))
                }
            }
        }
        walk(model, filter.map(JSONValue.object), .root)
        func specs(_ list: [Include]?) {
            for spec in list ?? [] {
                walk(spec.target.modelName, spec.filter.map(JSONValue.object), .include)
                specs(spec.include)
            }
        }
        specs(include)
        return found
    }

    /// The first geo operator `filter` uses at any depth, or `nil`.
    static func firstOperator(_ filter: DocumentFilter?) -> String? {
        find("", filter).first?.operatorName
    }
}

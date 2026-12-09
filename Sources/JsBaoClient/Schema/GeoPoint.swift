import Foundation

extension JsBaoClient {
    /// A point in a db3 `geo` field: latitude and longitude in WGS84 degrees.
    ///
    /// Write one through ``DocumentRecordValue/geoPoint(_:)`` (a model-free
    /// write) or ``PrimitiveValue/geoPoint(_:)`` (a model's), and read one back
    /// through the `geoPoint` accessor of the value or of a row's `JSONValue`:
    ///
    /// ```swift
    /// let lisbon = GeoPoint(lat: 38.7223, lng: -9.1393)
    /// let row = try client.db3.records(db3Id).put("Place", ["title": "Lisbon", "at": .geoPoint(lisbon)])
    /// let at = row["at"]?.geoPoint // GeoPoint(lat: 38.7223, lng: -9.1393)
    /// ```
    ///
    /// A geo field holds `null` or one point: `lat` within -90...90 and `lng`
    /// within -180...180, bounds included. Building a point does not check
    /// them; a write does, and refuses a point outside them with
    /// `.db3GeoInvalid` naming the field. A file that also imports a module
    /// declaring its own `GeoPoint` (Firebase's) names this one
    /// `JsBaoClient.GeoPoint`.
    public struct GeoPoint: Codable, Hashable, Sendable {
        /// Latitude in degrees, -90 to 90.
        public var lat: Double
        /// Longitude in degrees, -180 to 180.
        public var lng: Double

        /// A point at `lat`, `lng` in degrees. `-0` is held as `0`.
        public init(lat: Double, lng: Double) {
            self.lat = lat + 0
            self.lng = lng + 0
        }

        /// Whether a geo field takes this point: both numbers finite, `lat`
        /// within -90...90 and `lng` within -180...180, bounds included.
        public var isValid: Bool {
            lat.isFinite && lng.isFinite && (-90.0...90.0).contains(lat) && (-180.0...180.0).contains(lng)
        }

        /// The point as a geo field stores it: `{ "lat": …, "lng": … }`.
        public var json: JSONValue { .object(["lat": .number(lat), "lng": .number(lng)]) }
    }
}

/// A point in a db3 `geo` field; see ``JsBaoClient/GeoPoint``.
public typealias GeoPoint = JsBaoClient.GeoPoint

/// The geo value rule, a port of js-bao's `utils/geo.ts`: what a db3 `geo`
/// field holds, and the words a write that breaks it is refused with. The
/// room and every client refuse the same values with the same sentence.
enum GeoRule {
    /// What is wrong with `value` as a point, or `nil` when it is one.
    static func pointProblem(_ value: JSONValue) -> String? {
        switch value {
        case .null: return "null"
        case .array: return "an array"
        case .string: return "a string"
        case .number: return "a number"
        case .bool: return "a boolean"
        case .object(let object):
            // Key order is the text's in JavaScript; a dictionary has none, so
            // keys are judged in byte order. A point has at most one extra key
            // in practice, which names the same key either way.
            let keys = object.keys.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
            if !keys.isEmpty && keys.allSatisfy({ $0 == "$add" || $0 == "$remove" || $0 == "$clear" }) { return "a string-set change" }
            if let extra = keys.first(where: { $0 != "lat" && $0 != "lng" }) {
                return "an object with the key \(PrimitiveValue.jsonEncodeString(extra)) beside lat and lng"
            }
            for axis in ["lat", "lng"] where object[axis] == nil { return "an object without \(axis)" }
            for axis in ["lat", "lng"] {
                guard case .number(let n) = object[axis] else {
                    return "an object whose \(axis) is \(typeName(object[axis] ?? .null)), not a finite number"
                }
                if !n.isFinite { return "an object whose \(axis) is \(jsString(n)), not a finite number" }
            }
            for (axis, limit) in [("lat", 90.0), ("lng", 180.0)] {
                guard case .number(let n) = object[axis] else { continue }
                if n < -limit || n > limit {
                    return "a point whose \(axis) \(jsString(n)) is outside -\(Int(limit))..\(Int(limit))"
                }
            }
            return nil
        }
    }

    /// JavaScript's `typeof` of a non-number as the rule names it (`null`, `a string`).
    private static func typeName(_ value: JSONValue) -> String {
        switch value {
        case .null: return "null"
        case .string: return "a string"
        case .bool: return "a boolean"
        case .number: return "a number"
        case .array, .object: return "a object"
        }
    }

    /// JavaScript's `String(n)`: `NaN`, `Infinity`, `-Infinity`, and a finite number as `Number#toString` prints it.
    static func jsString(_ n: Double) -> String {
        if n.isNaN { return "NaN" }
        if n.isInfinite { return n < 0 ? "-Infinity" : "Infinity" }
        return PrimitiveValue.jsNumberString(n)
    }

    /// The point `value` holds, `-0` read as `0`, or `nil` when it is not one.
    static func point(_ value: JSONValue) -> GeoPoint? {
        guard case .object(let object) = value, pointProblem(value) == nil,
              case .number(let lat)? = object["lat"], case .number(let lng)? = object["lng"]
        else { return nil }
        return GeoPoint(lat: lat, lng: lng)
    }

    /// Whether a geo field takes `value`: `null` or a point.
    static func fits(_ value: JSONValue) -> Bool { value == .null || point(value) != nil }

    /// What a written value is, for a geo refusal's message.
    static func writtenLabel(_ value: JSONValue) -> String { pointProblem(value) ?? "a point" }

    /// The message of a geo refusal: the record, the field and what was written.
    static func writeProblem(model: String, id: String, field: String, written: String) -> String {
        "\(model) id=\(id): field \"\(field)\" is declared geo ({ lat, lng } in degrees); the write is \(written)"
    }

    /// Why an entry's mutations break a geo field, or `nil`: a value that is
    /// neither `null` nor a point, a string-set change of the field, or an
    /// increment of it. `m` is the first mutation, `also[i]` the others;
    /// fields in code-unit order. js-bao's `geoMutationsProblem`, the rule the
    /// room and every device judge an entry with.
    ///
    /// - Parameter isGeo: Whether a model's (stored) field is declared geo.
    static func mutationsProblem(_ mutations: [RecordLogMutation], _ isGeo: (String, String) -> Bool) -> String? {
        for (at, m) in mutations.enumerated() where m.kind != .delete {
            let place = at == 0 ? "m" : "also[\(at - 1)]"
            for (field, value) in (m.fields ?? [:]).sorted(by: { Array($0.key.utf16).lexicographicallyPrecedes(Array($1.key.utf16)) }) {
                guard isGeo(m.model, field) else { continue }
                if m.kind == .increment { return "\(place): " + writeProblem(model: m.model, id: m.id, field: field, written: "an increment") }
                if !fits(value) { return "\(place): " + writeProblem(model: m.model, id: m.id, field: field, written: writtenLabel(value)) }
            }
            for field in (m.stringSetDeltas ?? [:]).keys.sorted() where isGeo(m.model, field) {
                return "\(place): " + writeProblem(model: m.model, id: m.id, field: field, written: "a string-set change")
            }
        }
        return nil
    }
}

/// A box in WGS84 degrees, as `$geoWithin` reads one: the records whose point
/// has `minLat <= lat <= maxLat` and `minLng <= lng <= maxLng`, edges
/// included. With `minLng > maxLng` the box crosses the 180° meridian and holds
/// `lng >= minLng` or `lng <= maxLng`.
///
/// ```swift
/// let iberia = GeoBox(minLat: 36, maxLat: 44, minLng: -10, maxLng: 4)
/// let filter: DocumentFilter = ["at": ["$geoWithin": ["box": iberia.json]]]
/// ```
///
/// Building a box does not check it; a query does, and refuses one whose
/// coordinates are out of range, or whose `minLat` is above `maxLat`, with
/// `.db3GeoInvalid` naming the model and field.
public struct GeoBox: Codable, Hashable, Sendable {
    /// The southern edge, degrees from -90 to 90.
    public var minLat: Double
    /// The northern edge, degrees from -90 to 90.
    public var maxLat: Double
    /// The western edge, degrees from -180 to 180.
    public var minLng: Double
    /// The eastern edge, degrees from -180 to 180; below `minLng` the box crosses 180°.
    public var maxLng: Double

    /// A box with the given edges, in degrees.
    public init(minLat: Double, maxLat: Double, minLng: Double, maxLng: Double) {
        self.minLat = minLat
        self.maxLat = maxLat
        self.minLng = minLng
        self.maxLng = maxLng
    }

    /// The box as `$geoWithin.box` writes it: `{ minLat, maxLat, minLng, maxLng }`.
    public var json: JSONValue {
        .object(["minLat": .number(minLat), "maxLat": .number(maxLat), "minLng": .number(minLng), "maxLng": .number(maxLng)])
    }
}

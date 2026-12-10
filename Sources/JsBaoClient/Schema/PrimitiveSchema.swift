import Foundation

/// A field's default value. Either a literal scalar or a named function
/// that js-bao encodes on the wire as `"$<name>"`.
public enum DefaultValue: Equatable, Hashable, Sendable {
    case scalar(PrimitiveValue)
    case function(name: String)

    /// Encode for a `_meta_*` YMap write. Returns the primitive the Rust
    /// side will parse as JSON — a `String`, `Double`, or `Bool`.
    public func encodedForMeta() -> Any {
        switch self {
        case let .function(name):
            return "$\(name)"
        case let .scalar(.string(s)):
            return s
        case let .scalar(.number(n)):
            return n
        case let .scalar(.boolean(b)):
            return b
        case let .scalar(.id(s)):
            return s
        case let .scalar(.date(s)):
            return s
        case .scalar(.stringset), .scalar(.json), .scalar(.vector), .scalar(.other):
            // These field types don't serialize as primitive scalars on the
            // meta layer; js-bao has no precedent for them as defaults.
            return NSNull()
        }
    }

    /// Decode a value read back from a `_meta_*` YMap into a DefaultValue.
    /// `"$name"` → function; everything else → scalar. Mirrors js-bao's
    /// read semantics — see `yDocSchema.ts readFieldMeta`.
    public static func decode(fromMeta value: Any) -> DefaultValue? {
        if let s = value as? String {
            if s.hasPrefix("$") {
                return .function(name: String(s.dropFirst()))
            }
            return .scalar(.string(s))
        }
        if let b = value as? Bool {
            return .scalar(.boolean(b))
        }
        if let n = value as? Double {
            return .scalar(.number(n))
        }
        if let n = value as? Int {
            return .scalar(.number(Double(n)))
        }
        return nil
    }
}

/// When an `auto_stamp` field is auto-populated with a timestamp on write.
/// Mirrors js-bao's `FieldOptions.autoStamp` (`"create" | "update" | "both"`).
///
///   - `.create`: stamped only on insert, and only when the field has no
///     caller-supplied value (matches js-bao's `applyAutoStamps` create
///     branch + `BaseModel.save`'s explicit-wins rule).
///   - `.update`: stamped on every write (insert and update) unless the
///     caller supplied an explicit non-nil value on this save.
///   - `.both`: same firing as `.update` — stamps on every write. (js-bao
///     treats `both` like `update` for firing; the distinction is only
///     advisory metadata.)
public enum AutoStamp: String, Equatable, Hashable, Sendable {
    case create
    case update
    case both
}

/// Field metadata — one per field in a `_meta_{modelName}` YMap.
///
/// Mirrors js-bao's `DiscoveredField` / `FieldOptions` shape. Bool flags
/// default to `false`; nil optionals are omitted from the wire.
public struct FieldDescriptor: Equatable, Hashable, Sendable {
    public var type: PrimitiveFieldType
    public var indexed: Bool
    public var unique: Bool
    public var required: Bool
    public var autoAssign: Bool
    public var maxLength: Int?
    public var maxCount: Int?
    public var `default`: DefaultValue?
    /// Auto-timestamp policy (`auto_stamp = "create" | "update" | "both"`).
    /// `nil` when the field declares no `auto_stamp`. Read by the shared
    /// write path (`DynamicModel.save`) to stamp `Date.now()`-style epoch
    /// milliseconds on insert / update, mirroring js-bao's `BaseModel.save`.
    public var autoStamp: AutoStamp?
    /// A vector field's number of numbers; `nil` on any other field.
    public var dims: Int?
    /// How each number of a vector field is stored; `nil` on any other field.
    public var element: VectorElement?
    /// The generated model reads this field as a default where a db3 record
    /// does not hold it, though the descriptor declares no `default`: a string
    /// set's default, which a create does not write. A
    /// save counts such a field the record does not hold as present for the
    /// required check, as it counts a field with a `default`. Not written to
    /// `_meta`.
    public var defaultOnRead: Bool
    /// The field's `triggerBefore`: a db3 delete hands the value it
    /// held to change triggers. Kept as the type file declares it (`false`
    /// when absent); nothing on the client reads it, and it is not written
    /// to `_meta`.
    public var triggerBefore: Bool

    public init(
        type: PrimitiveFieldType,
        indexed: Bool = false,
        unique: Bool = false,
        required: Bool = false,
        autoAssign: Bool = false,
        maxLength: Int? = nil,
        maxCount: Int? = nil,
        default: DefaultValue? = nil,
        autoStamp: AutoStamp? = nil,
        dims: Int? = nil,
        element: VectorElement? = nil,
        defaultOnRead: Bool = false,
        triggerBefore: Bool = false
    ) {
        self.type = type
        self.indexed = indexed
        self.unique = unique
        self.required = required
        self.autoAssign = autoAssign
        self.maxLength = maxLength
        self.maxCount = maxCount
        self.default = `default`
        self.autoStamp = autoStamp
        self.dims = dims
        self.element = element
        self.defaultOnRead = defaultOnRead
        self.triggerBefore = triggerBefore
    }

    /// A vector field's encoding: its `dims` and `element`, or `nil` when the
    /// field is not a well-formed vector field.
    public var vectorEncoding: VectorEncoding? {
        guard type == .vector, let dims, dims >= 1, let element else { return nil }
        return VectorEncoding(dims: dims, element: element)
    }
}

/// Compound unique constraint (two or more fields). Single-field uniques
/// live on the field, not here — matches js-bao's `metaSync.ts` behavior.
public struct ConstraintDescriptor: Equatable, Hashable, Sendable {
    public var name: String
    public var type: String
    public var fields: [String]

    public init(name: String, type: String = "unique", fields: [String]) {
        self.name = name
        self.type = type
        self.fields = fields
    }

    /// JSON-encoded field list, matching js-bao's wire format — the
    /// `fields` value in a `_constraints.<name>` map is a JSON STRING, not
    /// a Y.Array.
    public var fieldsJson: String {
        let items = fields.map { PrimitiveValue.jsonEncodeString($0) }.joined(separator: ",")
        return "[\(items)]"
    }

    /// Parse the JSON-encoded fields string. Malformed input yields an
    /// empty list — matches js-bao's `yDocSchema.ts readConstraints`
    /// fallback.
    public static func decodeFields(_ json: String) -> [String] {
        guard let data = json.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [String]
        else { return [] }
        return arr
    }
}

/// Relationship metadata. Stored as a plain `[String: String]` so unknown
/// keys survive a round-trip — mirrors js-bao's read path, which does a
/// generic `for … of relMeta.entries()` and preserves every key.
public struct RelationshipDescriptor: Equatable, Hashable, Sendable {
    public var properties: [String: String]

    public init(properties: [String: String]) {
        self.properties = properties
    }

    public var type: String { properties["type"] ?? "" }
    public var model: String { properties["model"] ?? "" }

    public static func refersTo(
        model: String,
        relatedIdField: String
    ) -> RelationshipDescriptor {
        RelationshipDescriptor(properties: [
            "type": "refersTo",
            "model": model,
            "relatedIdField": relatedIdField,
        ])
    }

    public static func hasMany(
        model: String,
        relatedIdField: String,
        orderByField: String? = nil,
        orderDirection: String? = nil
    ) -> RelationshipDescriptor {
        var props: [String: String] = [
            "type": "hasMany",
            "model": model,
            "relatedIdField": relatedIdField,
        ]
        if let orderByField { props["orderByField"] = orderByField }
        if let orderDirection { props["orderDirection"] = orderDirection }
        return RelationshipDescriptor(properties: props)
    }

    public static func hasManyThrough(
        model: String,
        joinModel: String,
        joinModelLocalField: String,
        joinModelRelatedField: String,
        joinModelOrderByField: String? = nil,
        joinModelOrderDirection: String? = nil
    ) -> RelationshipDescriptor {
        var props: [String: String] = [
            "type": "hasManyThrough",
            "model": model,
            "joinModel": joinModel,
            "joinModelLocalField": joinModelLocalField,
            "joinModelRelatedField": joinModelRelatedField,
        ]
        if let joinModelOrderByField {
            props["joinModelOrderByField"] = joinModelOrderByField
        }
        if let joinModelOrderDirection {
            props["joinModelOrderDirection"] = joinModelOrderDirection
        }
        return RelationshipDescriptor(properties: props)
    }
}

/// Runtime schema for one model. Constructable programmatically (write
/// path) and loadable from a YDoc's `_meta_*` (read path, via
/// `SchemaDiscovery`).
public struct PrimitiveSchema: Equatable, Sendable {
    public var name: String
    public var fields: [String: FieldDescriptor]
    public var constraints: [String: ConstraintDescriptor]
    public var relationships: [String: RelationshipDescriptor]
    /// Each renamed field's current name (the Swift property, the type
    /// file's key) to its stored name (`storedAs`), the key `fields` and
    /// records hold. Empty for a model that renames nothing. Not written to
    /// `_meta_`.
    public var fieldNames: [String: String]
    /// The db3 types the generated declaration comes from: `client.db3.records`
    /// translates `fieldNames` only on a db3 of one of them. Empty when
    /// `fieldNames` is.
    public var fieldNameTypes: [String]

    /// A model that renames no field. Every generated model before renamed
    /// fields calls this initializer, so it stays beside the one below.
    public init(
        name: String,
        fields: [String: FieldDescriptor],
        constraints: [String: ConstraintDescriptor] = [:],
        relationships: [String: RelationshipDescriptor] = [:]
    ) {
        self.init(
            name: name, fields: fields, constraints: constraints, relationships: relationships,
            fieldNames: [:], fieldNameTypes: []
        )
    }

    /// A model that renames fields: `fields` is keyed by stored names,
    /// `fieldNames` maps each renamed field's current name to its stored
    /// name, and `fieldNameTypes` lists the db3 types the declaration comes
    /// from.
    public init(
        name: String,
        fields: [String: FieldDescriptor],
        constraints: [String: ConstraintDescriptor] = [:],
        relationships: [String: RelationshipDescriptor] = [:],
        fieldNames: [String: String],
        fieldNameTypes: [String] = []
    ) {
        self.name = name
        self.fields = fields
        self.constraints = constraints
        self.relationships = relationships
        self.fieldNames = fieldNames
        self.fieldNameTypes = fieldNameTypes
    }

    /// The constraint list that actually gets ENFORCED at runtime —
    /// includes both synthetic single-field constraints (one per
    /// `unique: true` field) and the explicit compound constraints.
    /// Mirrors js-bao's `resolveUniqueConstraints` in `schema.ts`.
    ///
    /// Note: only the compound constraints are written into
    /// `_meta_*._constraints` (single-field uniques live on the field
    /// itself as `unique = true`). But both are enforced at write time
    /// via `_uniqueIdx_{modelName}_{constraintName}` indexes.
    ///
    /// A constraint over a stringset field is never resolved: no
    /// writer can build that key consistently, so one recorded by an older
    /// client is ignored rather than enforced.
    public var resolvedUniqueConstraints: [ConstraintDescriptor] {
        var out: [ConstraintDescriptor] = []
        // Synthetic single-field constraints for each `unique: true` field.
        // Sorted to keep constraint-name generation deterministic.
        for (fieldName, desc) in fields.sorted(by: { $0.key < $1.key })
        where desc.unique && desc.type != .stringset {
            out.append(ConstraintDescriptor(
                name: "\(name)_\(fieldName)_unique",
                fields: [fieldName]
            ))
        }
        // Explicit compound constraints.
        for c in constraints.values.sorted(by: { $0.name < $1.name })
        where !c.fields.contains(where: { fields[$0]?.type == .stringset }) {
            out.append(c)
        }
        return out
    }

    /// The first unique constraint this schema declares over a stringset
    /// field, with the sentence js-bao's `uniqueStringsetMessage` answers —
    /// or `nil` when it declares none.
    ///
    /// The one rule the three Swift declaration boundaries share: the TOML
    /// loader throws it, and `DynamicModel` refuses a write for it before any
    /// `_meta_` is recorded (the public initializer cannot throw, because
    /// `SchemaDiscovery` builds schemas with it on the read path). The field
    /// form comes first (fields sorted by name, as `resolvedUniqueConstraints`
    /// orders them), then compound constraints sorted by name, each reported by
    /// its first stringset member in the constraint's own field order.
    public var uniqueStringsetViolation: (message: String, field: String, constraint: String)? {
        let reason = "A unique constraint applies to scalar fields only."
        for (fieldName, desc) in fields.sorted(by: { $0.key < $1.key })
        where desc.unique && desc.type == .stringset {
            return (
                message: "Model \"\(name)\": field \"\(fieldName)\" is a stringset and cannot be unique. \(reason)",
                field: fieldName,
                constraint: "\(name)_\(fieldName)_unique"
            )
        }
        for c in constraints.values.sorted(by: { $0.name < $1.name }) {
            guard let field = c.fields.first(where: { fields[$0]?.type == .stringset }) else {
                continue
            }
            return (
                message: "Model \"\(name)\": unique constraint \"\(c.name)\" names the stringset field \"\(field)\", which cannot be unique. \(reason)",
                field: field,
                constraint: c.name
            )
        }
        return nil
    }
}

/// A model's renamed fields (`PrimitiveSchema.fieldNames`) at the edge where
/// app code writes or reads a field name: a name the app writes (current or
/// stored) is translated to the stored name, and a stored key answered is
/// translated to the current name. Every function answers its input
/// unchanged for a schema with no renamed field.
public enum PrimitiveFieldNames {
    /// `name`'s stored name: itself when it names no renamed field.
    public static func stored(_ name: String, in fieldNames: [String: String]) -> String {
        fieldNames[name] ?? name
    }

    /// `stored`'s current name: itself when it names no renamed field.
    public static func current(_ stored: String, in fieldNames: [String: String]) -> String {
        guard !fieldNames.isEmpty else { return stored }
        for (current, wire) in fieldNames where wire == stored { return current }
        return stored
    }

    /// A dictionary's keys as stored names.
    public static func storedKeys<V>(_ values: [String: V], in fieldNames: [String: String]) -> [String: V] {
        guard !fieldNames.isEmpty else { return values }
        var out: [String: V] = [:]
        for (key, value) in values { out[stored(key, in: fieldNames)] = value }
        return out
    }

    /// A row's keys as current names. A renamed field's stored value always
    /// answers under its current name: a stray stored key spelled like that
    /// current name is left out.
    public static func currentKeys<V>(_ row: [String: V], in fieldNames: [String: String]) -> [String: V] {
        guard !fieldNames.isEmpty else { return row }
        var out: [String: V] = [:]
        let owned = Set(fieldNames.filter { row[$0.value] != nil }.keys)
        for (key, value) in row {
            let currentName = current(key, in: fieldNames)
            if currentName == key, owned.contains(key), fieldNames[key] != key { continue }
            out[currentName] = value
        }
        return out
    }

    /// A query filter's field names as stored names: every key that does
    /// not start with `$`, inside `$and`, `$or` and `$not` too, `$near`'s and
    /// `$geoNear`'s `field` and `filter`, and `$search`'s `fields`. Values are kept.
    /// Two keys that name one field (its current and its stored name) are
    /// both kept, joined under `$and`, as js-bao's `mapFilterFields` joins them.
    public static func storedFilter(_ filter: [String: JSONValue], in fieldNames: [String: String]) -> [String: JSONValue] {
        guard !fieldNames.isEmpty else { return filter }
        var out: [String: JSONValue] = [:]
        var both: [JSONValue] = []
        // Keys in a fixed order, so which spelling lands first never depends on hashing.
        for key in filter.keys.sorted() {
            let value = filter[key]!
            if !key.hasPrefix("$") {
                let wire = stored(key, in: fieldNames)
                if let earlier = out[wire] {
                    both.append(.object([wire: earlier]))
                    both.append(.object([wire: value]))
                    out[wire] = nil
                } else if both.contains(where: { $0.objectValue?[wire] != nil }) {
                    both.append(.object([wire: value]))
                } else {
                    out[wire] = value
                }
                continue
            }
            switch (key, value) {
            case ("$and", .array(let branches)), ("$or", .array(let branches)):
                out[key] = .array(branches.map { branch in
                    if case .object(let inner) = branch { return .object(storedFilter(inner, in: fieldNames)) }
                    return branch
                })
            case ("$not", .object(let inner)):
                out[key] = .object(storedFilter(inner, in: fieldNames))
            case ("$near", .object(var near)), ("$geoNear", .object(var near)):
                if case .string(let field)? = near["field"] { near["field"] = .string(stored(field, in: fieldNames)) }
                if case .object(let inner)? = near["filter"] { near["filter"] = .object(storedFilter(inner, in: fieldNames)) }
                out[key] = .object(near)
            case ("$search", .object(var search)):
                if case .array(let fields)? = search["fields"] {
                    search["fields"] = .array(fields.map { field in
                        if case .string(let name) = field { return .string(stored(name, in: fieldNames)) }
                        return field
                    })
                }
                out[key] = .object(search)
            default:
                out[key] = value
            }
        }
        guard !both.isEmpty else { return out }
        var and: [JSONValue] = []
        if case .array(let existing)? = out["$and"] { and = existing }
        out["$and"] = .array(and + both)
        return out
    }

    /// An upsert target as the room resolves it: a unique constraint's name
    /// first (so a constraint named like a renamed field keeps addressing
    /// the constraint), else the field's stored name.
    public static func upsertTarget(_ name: String, constraintNames: [String], in fieldNames: [String: String]) -> String {
        if fieldNames.isEmpty || constraintNames.contains(name) { return name }
        return stored(name, in: fieldNames)
    }
}

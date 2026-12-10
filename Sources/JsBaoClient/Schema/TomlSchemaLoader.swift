import Foundation
import TOMLKit

/// Loads a set of `PrimitiveSchema`s from a TOML file, matching
/// js-bao's `loadSchemaFromTomlString` (js-bao package, dist/index.js
/// lines 7150–7472).
///
/// The TOML shape:
/// ```toml
/// [models.<ModelName>]
///
/// [models.<ModelName>.fields.<fieldName>]
/// type = "string" | "number" | "boolean" | "date" | "id" | "stringset" | "vector"
/// indexed = true
/// unique  = true
/// required = true
/// auto_assign = true
/// max_length = 128
/// max_count = 10
/// default = "guest"   # any scalar
/// dims = 768           # a vector field: how many numbers
/// element = "f32"      # a vector field: "f32" | "f16" | "i8"
/// storedAs = "acct"    # a renamed db3 field: the name records store it under
///
/// [models.<ModelName>.relationships.<relName>]
/// type = "refersTo" | "hasMany" | "hasManyThrough"
/// model = "OtherModel"
/// related_id_field = "authorId"
/// # hasMany ordering (optional):
/// order_by_field = "createdAt"
/// order_direction = "ASC"  # or "DESC"
/// # hasManyThrough (required):
/// join_model = "UserTag"
/// join_model_local_field = "userId"
/// join_model_related_field = "tagId"
/// # hasManyThrough ordering (optional):
/// join_model_order_by_field = "position"
/// join_model_order_direction = "ASC"
///
/// [[models.<ModelName>.unique_constraints]]
/// name = "email_per_tenant"
/// fields = ["email", "tenantId"]
/// ```
///
/// Property names in TOML are snake_case; the loader converts them to
/// the camelCase keys `RelationshipDescriptor` stores internally, so
/// downstream code sees the same shape whether the schema was built
/// in Swift or loaded from TOML.
///
/// Validation (matches js-bao):
///  - Unknown field `type` literal → `.unknownFieldType`.
///  - Unknown relationship `type` → `.unknownRelationshipType`.
///  - Relationship `model` must be defined in the same file →
///    `.unknownRelatedModel`.
///  - `hasManyThrough.join_model` must be defined →
///    `.unknownJoinModel`.
///  - Every field in a unique constraint must exist on its model →
///    `.uniqueConstraintUnknownField`.
///  - A `vector` field belongs to a db3 type file (one with a
///    `[type]` table) → `.vectorFieldOutsideDb3Type`; it needs `dims` (an
///    integer of at least 1) and `element`, and takes no index, uniqueness,
///    default, stamp or length option, and any other field takes neither
///    `dims` nor `element` → `.invalidVectorField`; no unique constraint
///    names one → `.vectorInUniqueConstraint`.
///  - A field's `storedAs` is a non-empty identifier that is not reserved,
///    not `id` and not on the `id` field, and names neither another declared
///    field nor another field's stored name → `.invalidStoredAs`, strict or
///    not. A renamed field is keyed by its stored name in `fields` and in a
///    unique constraint, as a generated model keys it; `fieldNames` maps its
///    current name to the stored one and `fieldNameTypes` lists the file's
///    db3 type (its `[type] name`, else the file's stem).
/// > **Codegen is the recommended path.** Prefer `swift-bao-codegen` at
/// > build time — see the codegen guide in the monorepo's `docs/`. The
/// > runtime TOML loader is fully supported and kept as public API for
/// > the cases where build-time codegen doesn't fit (loading schemas
/// > you don't own, programmatic / dynamic schema construction, tests,
/// > tooling). For inspecting docs whose schema you don't own at build
/// > time, `SchemaDiscovery` (reads `_meta_<modelName>` Y.Maps written
/// > by other clients) is usually a better fit than runtime TOML.
public enum TomlSchemaLoader {

    /// Parse a TOML string and return one `PrimitiveSchema` per
    /// `[models.<name>]` table.
    ///
    /// - Parameter strict: when `true` (default, matches js-bao's
    ///   `loadSchemaFromTomlString({strict: true})`), reject any
    ///   unknown key under a model/field/relationship/unique-constraint
    ///   table. When `false`, accept everything silently — kept for
    ///   loading legacy/third-party TOML that hasn't been audited yet.
    /// - Parameter vectors: whether a field may be `type = "vector"`; `nil`
    ///   (the default) allows one when the text is a db3 type file (it has a
    ///   `[type]` table), as js-bao's loader does.
    public static func load(
        tomlString: String,
        strict: Bool = true,
        vectors: Bool? = nil
    ) throws -> [PrimitiveSchema] {
        try load(tomlString: tomlString, strict: strict, vectors: vectors, stem: nil)
    }

    /// `load(tomlString:strict:vectors:)`, with the stem of the file the text
    /// was read from, which names a db3 type that declares no `[type] name`.
    private static func load(
        tomlString: String,
        strict: Bool,
        vectors: Bool?,
        stem: String?
    ) throws -> [PrimitiveSchema] {
        let table: TOMLTable
        do {
            table = try TOMLTable(string: tomlString)
        } catch {
            throw TomlSchemaLoaderError.parse(message: String(describing: error))
        }

        guard let modelsTable = table["models"]?.table else {
            throw TomlSchemaLoaderError.noModelsTable
        }
        // The db3 type a renamed field's names apply to: the codegen's rule.
        let typeName = table["type"]?.table.flatMap { type in
            type["name"]?.string.flatMap { $0.isEmpty ? nil : $0 } ?? stem
        }

        // First pass: collect field/constraint info for every model so
        // relationship validation (which needs the full name set) can
        // run afterward.
        var schemasByName: [String: PrimitiveSchema] = [:]
        var modelOrder: [String] = []
        for key in modelsTable.keys {
            guard let model = modelsTable[key]?.table else { continue }
            schemasByName[key] = try buildSchemaSkeleton(
                name: key, table: model, strict: strict, vectors: vectors ?? (table["type"]?.table != nil),
                typeName: typeName
            )
            modelOrder.append(key)
        }

        // Second pass: resolve relationships now that every model name
        // is known.
        for key in modelOrder {
            guard let model = modelsTable[key]?.table,
                  var schema = schemasByName[key] else { continue }
            if let relsTable = model["relationships"]?.table {
                schema.relationships = try buildRelationships(
                    modelName: key,
                    relsTable: relsTable,
                    knownModels: Set(schemasByName.keys),
                    strict: strict
                )
                schemasByName[key] = schema
            }
        }

        return modelOrder.compactMap { schemasByName[$0] }
    }

    /// Read a TOML schema file from disk.
    public static func load(
        from url: URL,
        strict: Bool = true,
        vectors: Bool? = nil
    ) throws -> [PrimitiveSchema] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw TomlSchemaLoaderError.fileRead(url: url, underlying: error)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw TomlSchemaLoaderError.fileRead(
                url: url,
                underlying: NSError(
                    domain: "TomlSchemaLoader", code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Not valid UTF-8"]
                )
            )
        }
        return try load(
            tomlString: text, strict: strict, vectors: vectors,
            stem: url.deletingPathExtension().lastPathComponent
        )
    }

    // MARK: - Skeleton (fields + compound constraints only)

    private static func buildSchemaSkeleton(
        name: String,
        table: TOMLTable,
        strict: Bool,
        vectors: Bool,
        typeName: String?
    ) throws -> PrimitiveSchema {
        if strict {
            try checkUnknownKeys(
                in: table,
                allowed: knownModelKeys,
                context: "Model `\(name)`"
            )
        }
        let (fields, storedNames) = try buildFields(modelName: name, table: table, strict: strict, vectors: vectors)
        var constraints = try buildUniqueConstraints(
            modelName: name, table: table,
            fieldNames: Set(fields.keys),
            strict: strict,
            clearedNames: clearedFieldNames(in: table)
        )
        // A vector cannot be part of a unique key (#5225), nor a point (#6583).
        for constraint in constraints.values.sorted(by: { $0.name < $1.name }) {
            if let field = constraint.fields.first(where: { fields[$0]?.type == .vector }) {
                throw TomlSchemaLoaderError.vectorInUniqueConstraint(model: name, constraint: constraint.name, field: field)
            }
        }
        for constraint in constraints.values.sorted(by: { $0.name < $1.name }) {
            if let field = constraint.fields.first(where: { fields[$0]?.type == .geo }) {
                throw TomlSchemaLoaderError.geoInUniqueConstraint(model: name, constraint: constraint.name, field: field)
            }
        }
        // A renamed field is keyed by its stored name, as a generated model
        // keys it, and its constraints name it so.
        let stored = { (field: String) in storedNames[field] ?? field }
        for (key, constraint) in constraints {
            constraints[key] = ConstraintDescriptor(name: constraint.name, fields: constraint.fields.map(stored))
        }
        let renamed = storedNames.filter { fields[$0.key] != nil }
        let schema = PrimitiveSchema(
            name: name,
            fields: Dictionary(uniqueKeysWithValues: fields.map { (stored($0.key), $0.value) }),
            constraints: constraints,
            relationships: [:],
            fieldNames: renamed,
            fieldNameTypes: renamed.isEmpty ? [] : typeName.map { [$0] } ?? []
        )
        // #3719 — a unique constraint on a stringset field is refused here,
        // with js-bao's sentence: no writer can key it consistently.
        if let violation = schema.uniqueStringsetViolation {
            throw TomlSchemaLoaderError.uniqueOnStringset(message: violation.message)
        }
        return schema
    }

    // MARK: - Fields

    /// The fields of a model's table declared `cleared = true`.
    private static func clearedFieldNames(in table: TOMLTable) -> Set<String> {
        guard let fieldsTable = table["fields"]?.table else { return [] }
        return Set(fieldsTable.keys.filter { fieldsTable[$0]?.table?["cleared"]?.bool == true })
    }

    private static func buildFields(
        modelName: String,
        table: TOMLTable,
        strict: Bool,
        vectors: Bool
    ) throws -> (fields: [String: FieldDescriptor], storedNames: [String: String]) {
        guard let fieldsTable = table["fields"]?.table else { return ([:], [:]) }
        var out: [String: FieldDescriptor] = [:]
        var storedNames: [String: String] = [:]
        for fieldName in fieldsTable.keys {
            guard let field = fieldsTable[fieldName]?.table else { continue }
            let descriptor = try buildField(
                modelName: modelName, fieldName: fieldName,
                table: field, strict: strict, vectors: vectors
            )
            if let storedAs = try storedAsOf(field, modelName: modelName, fieldName: fieldName) {
                storedNames[fieldName] = storedAs
            }
            // A cleared field reads as unset everywhere: it is no field of
            // the model (a tombstoned name, in `removedFields`, never is).
            if field["cleared"]?.bool == true { continue }
            out[fieldName] = descriptor
        }
        // Every declared field counts, a cleared one too, as js-bao judges it.
        try checkStoredNames(modelName: modelName, order: Array(fieldsTable.keys), storedNames: storedNames)
        return (out, storedNames)
    }

    /// A field's `storedAs`, judged strict or not: js-bao's `storedAsOf`,
    /// sentence for sentence. A non-empty identifier that is not reserved and
    /// not `id`, never on the `id` field; equal to the field's own key, it
    /// means nothing (`nil`).
    private static func storedAsOf(_ table: TOMLTable, modelName: String, fieldName: String) throws -> String? {
        guard let raw = table["storedAs"] else { return nil }
        let context = "[models.\(modelName).fields.\(fieldName)]"
        guard let value = raw.string, !value.isEmpty else {
            throw TomlSchemaLoaderError.invalidStoredAs(context: context, reason: "storedAs must be a non-empty string naming the field's stored name")
        }
        if fieldName == "id" {
            throw TomlSchemaLoaderError.invalidStoredAs(context: context, reason: "storedAs cannot be set on the id field")
        }
        if value == "id" {
            throw TomlSchemaLoaderError.invalidStoredAs(context: context, reason: "storedAs \"id\" names the record's id; a field's stored name is never id")
        }
        if let reserved = recordLogReservedFieldProblem(value) {
            throw TomlSchemaLoaderError.invalidStoredAs(context: context, reason: "storedAs \(jsonQuoted(value)) is reserved: \(reserved)")
        }
        if value.range(of: "^[A-Za-z][A-Za-z0-9_]*$", options: .regularExpression) == nil {
            throw TomlSchemaLoaderError.invalidStoredAs(context: context, reason: "storedAs \(jsonQuoted(value)) is not an identifier (a letter, then letters, digits or _)")
        }
        return value == fieldName ? nil : value
    }

    /// A model's stored names, as js-bao's `storedNamesProblem` judges them:
    /// two fields never share one, and a field's `storedAs` never names
    /// another declared field's key.
    private static func checkStoredNames(modelName: String, order: [String], storedNames: [String: String]) throws {
        let declared = Set(order)
        var storedBy: [String: String] = [:]
        for field in order {
            guard let stored = storedNames[field] else { continue }
            let context = "[models.\(modelName).fields.\(field)]"
            if declared.contains(stored) {
                throw TomlSchemaLoaderError.invalidStoredAs(context: context, reason: "storedAs \(jsonQuoted(stored)) is the key of another declared field; a stored name belongs to one field")
            }
            if let other = storedBy[stored] {
                throw TomlSchemaLoaderError.invalidStoredAs(context: context, reason: "storedAs \(jsonQuoted(stored)) is also the stored name of \(other); a stored name belongs to one field")
            }
            storedBy[stored] = field
        }
    }

    /// `value` as `JSON.stringify` writes a string.
    private static func jsonQuoted(_ value: String) -> String {
        guard let data = try? JSONEncoder().encode(value), let text = String(data: data, encoding: .utf8) else { return "\"\(value)\"" }
        return text.replacingOccurrences(of: "\\/", with: "/")
    }

    private static func buildField(
        modelName: String,
        fieldName: String,
        table: TOMLTable,
        strict: Bool,
        vectors: Bool
    ) throws -> FieldDescriptor {
        guard let typeLiteral = table["type"]?.string else {
            throw TomlSchemaLoaderError.missingFieldType(
                model: modelName, field: fieldName
            )
        }
        let type = PrimitiveFieldType(rawValue: typeLiteral)
        guard allowedFieldTypes.contains(type) else {
            throw TomlSchemaLoaderError.unknownFieldType(
                model: modelName, field: fieldName, typeName: typeLiteral
            )
        }
        if strict {
            try checkUnknownKeys(
                in: table,
                allowed: knownFieldKeys,
                context: "Model `\(modelName)` field `\(fieldName)`"
            )
        }
        if type == .vector && !vectors {
            throw TomlSchemaLoaderError.vectorFieldOutsideDb3Type(model: modelName, field: fieldName)
        }
        if type == .geo && !vectors {
            throw TomlSchemaLoaderError.geoFieldOutsideDb3Type(model: modelName, field: fieldName)
        }
        // Judged before the other options, so one that does not apply to a
        // vector or a point is named even when its value would parse.
        if let reason = vectorFieldProblem(table, type: typeLiteral) {
            throw TomlSchemaLoaderError.invalidVectorField(model: modelName, field: fieldName, reason: reason)
        }
        if let reason = geoFieldProblem(table, type: type) {
            throw TomlSchemaLoaderError.invalidGeoField(model: modelName, field: fieldName, reason: reason)
        }
        // `enforce_enum` takes `true` or `false`, strict or not, as js-bao's loader judges it (#5897).
        if let flag = table["enforce_enum"], flag.bool == nil {
            throw TomlSchemaLoaderError.invalidEnforceEnum(model: modelName, field: fieldName)
        }
        // `triggerBefore` takes `true` or `false`, strict or not, as js-bao's loader judges it (#6674).
        if let flag = table["triggerBefore"], flag.bool == nil {
            throw TomlSchemaLoaderError.invalidTriggerBefore(model: modelName, field: fieldName)
        }

        // Parse `auto_stamp = "create" | "update" | "both"`. Fail-fast on
        // an unrecognized literal — mirrors js-bao `tomlLoader.ts`'s
        // `VALID_AUTO_STAMP_VALUES` guard.
        var autoStamp: AutoStamp? = nil
        if let rawStamp = table["auto_stamp"]?.string {
            guard let parsed = AutoStamp(rawValue: rawStamp) else {
                throw TomlSchemaLoaderError.invalidAutoStamp(
                    model: modelName, field: fieldName, value: rawStamp
                )
            }
            autoStamp = parsed
        }

        return FieldDescriptor(
            type: type,
            indexed: table["indexed"]?.bool ?? false,
            unique:  table["unique"]?.bool  ?? false,
            required: table["required"]?.bool ?? false,
            autoAssign: table["auto_assign"]?.bool ?? false,
            maxLength: table["max_length"]?.int,
            maxCount: table["max_count"]?.int,
            default: decodeDefault(table["default"]),
            autoStamp: autoStamp,
            dims: type == .vector ? table["dims"]?.int : nil,
            element: type == .vector ? table["element"]?.string.flatMap(VectorElement.init(rawValue:)) : nil,
            triggerBefore: table["triggerBefore"]?.bool ?? false
        )
    }

    /// The options a vector field may not carry, as TOML spells them.
    private static let notOnAVector = [
        "indexed", "unique", "default", "enum", "auto_assign", "auto_stamp", "max_length", "max_count",
    ]

    /// The flags of ``notOnAVector``, which `false` leaves off. Any other
    /// option is refused whatever its value: `default = false` would write
    /// `false` into the vector.
    private static let vectorFlagOptions: Set<String> = ["indexed", "unique", "auto_assign"]

    /// What is wrong with a field table's vector options, or `nil`: js-bao's
    /// `vectorFieldProblem` with TOML spelling. A vector field needs `dims`
    /// (an integer of at least 1) and `element` (`f32`, `f16` or `i8`) and
    /// carries none of ``notOnAVector`` (a flag set `false` is no option); any other
    /// field carries neither `dims` nor `element`.
    private static func vectorFieldProblem(_ table: TOMLTable, type: String) -> String? {
        guard type == "vector" else {
            for key in ["dims", "element"] where table[key] != nil {
                return "`\(key)` applies to a vector field only, not a \"\(type)\" field"
            }
            return nil
        }
        guard let dims = table["dims"]?.int, dims >= 1 else {
            return "a vector field needs `dims`, an integer of at least 1"
                + (table["dims"].map { ", not \(tomlText($0))" } ?? "")
        }
        guard let element = table["element"]?.string, VectorElement(rawValue: element) != nil else {
            return "a vector field needs `element`, one of "
                + VectorElement.allCases.map(\.rawValue).joined(separator: ", ")
                + (table["element"].map { ", not \(tomlText($0))" } ?? "")
        }
        for key in notOnAVector {
            guard let value = table[key] else { continue }
            if vectorFlagOptions.contains(key), value.bool == false { continue }
            return "`\(key)` does not apply to a vector field"
        }
        return nil
    }

    /// The options a geo field does not take, in js-bao's order, and whether
    /// each is a flag, which `false` leaves off (js-bao's `geoFieldProblem`).
    private static let notOnAPoint: [(key: String, flag: Bool)] = [
        ("indexed", true), ("unique", true), ("default", false), ("enum", false), ("enforce_enum", true),
        ("auto_assign", true), ("auto_stamp", false), ("max_length", false), ("max_count", false),
        ("dims", false), ("element", false),
    ]

    /// What is wrong with a geo field's options, or `nil`: a geo field takes
    /// `required`, `deprecated`, `cleared` and `storedAs`, and no index,
    /// uniqueness, default, enum, auto-assignment, stamp, length or vector
    /// option; a flag set `false` is no option.
    private static func geoFieldProblem(_ table: TOMLTable, type: PrimitiveFieldType) -> String? {
        guard type == .geo else { return nil }
        for (key, flag) in notOnAPoint {
            guard let value = table[key] else { continue }
            if flag, value.bool == false { continue }
            return "`\(key)` does not apply to a geo field"
        }
        return nil
    }

    /// A TOML value as a refusal quotes it: a string quoted, a number as written.
    private static func tomlText(_ value: any TOMLValueConvertible) -> String {
        if let text = value.string { return "\"\(text)\"" }
        if let number = value.int { return String(number) }
        if let number = value.double { return PrimitiveValue.jsNumberString(number) }
        if let flag = value.bool { return flag ? "true" : "false" }
        return "a \(value.type)"
    }

    /// `default` is heterogeneous — string, int, double, or bool. We
    /// keep only scalar defaults (matches js-bao; function defaults
    /// like `$generate_ulid` aren't expressible in TOML).
    private static func decodeDefault(_ value: TOMLValue?) -> DefaultValue? {
        guard let value else { return nil }
        if let s = value.string { return .scalar(.string(s)) }
        if let b = value.bool   { return .scalar(.boolean(b)) }
        if let i = value.int    { return .scalar(.number(Double(i))) }
        if let d = value.double { return .scalar(.number(d)) }
        return nil
    }

    // MARK: - Compound unique constraints

    private static func buildUniqueConstraints(
        modelName: String,
        table: TOMLTable,
        fieldNames: Set<String>,
        strict: Bool,
        clearedNames: Set<String> = []
    ) throws -> [String: ConstraintDescriptor] {
        // `[[models.X.unique_constraints]]` lands under `unique_constraints`
        // as a TOMLArray of TOMLTables.
        guard let arr = table["unique_constraints"]?.array else { return [:] }
        var out: [String: ConstraintDescriptor] = [:]
        for idx in 0..<arr.count {
            guard let entry = arr[idx].table else { continue }
            if strict {
                try checkUnknownKeys(
                    in: entry,
                    allowed: knownUniqueConstraintKeys,
                    context: "Model `\(modelName)` unique_constraints[\(idx)]"
                )
            }
            guard let name = entry["name"]?.string else {
                throw TomlSchemaLoaderError.malformedUniqueConstraint(
                    model: modelName, index: idx, reason: "missing `name`"
                )
            }
            guard let fieldsArr = entry["fields"]?.array else {
                throw TomlSchemaLoaderError.malformedUniqueConstraint(
                    model: modelName, index: idx, reason: "missing `fields`"
                )
            }
            var fields: [String] = []
            for i in 0..<fieldsArr.count {
                guard let s = fieldsArr[i].string else {
                    throw TomlSchemaLoaderError.malformedUniqueConstraint(
                        model: modelName, index: idx,
                        reason: "`fields[\(i)]` is not a string"
                    )
                }
                fields.append(s)
            }
            // A single-field constraint over a cleared field goes with the
            // field, as the room's install drops it.
            if fields.count == 1, clearedNames.contains(fields[0]) { continue }
            for f in fields where !fieldNames.contains(f) {
                throw TomlSchemaLoaderError.uniqueConstraintUnknownField(
                    model: modelName, constraint: name, field: f
                )
            }
            out[name] = ConstraintDescriptor(name: name, fields: fields)
        }
        return out
    }

    // MARK: - Relationships

    private static func buildRelationships(
        modelName: String,
        relsTable: TOMLTable,
        knownModels: Set<String>,
        strict: Bool
    ) throws -> [String: RelationshipDescriptor] {
        var out: [String: RelationshipDescriptor] = [:]
        for relName in relsTable.keys {
            guard let rel = relsTable[relName]?.table else { continue }
            out[relName] = try buildRelationship(
                modelName: modelName,
                relName: relName,
                table: rel,
                knownModels: knownModels,
                strict: strict
            )
        }
        return out
    }

    private static func buildRelationship(
        modelName: String,
        relName: String,
        table: TOMLTable,
        knownModels: Set<String>,
        strict: Bool
    ) throws -> RelationshipDescriptor {
        guard let typeLiteral = table["type"]?.string else {
            throw TomlSchemaLoaderError.missingRelationshipType(
                model: modelName, relationship: relName
            )
        }
        guard allowedRelationshipTypes.contains(typeLiteral) else {
            throw TomlSchemaLoaderError.unknownRelationshipType(
                model: modelName, relationship: relName, typeName: typeLiteral
            )
        }
        guard let targetModel = table["model"]?.string else {
            throw TomlSchemaLoaderError.missingRelationshipModel(
                model: modelName, relationship: relName
            )
        }
        guard knownModels.contains(targetModel) else {
            throw TomlSchemaLoaderError.unknownRelatedModel(
                model: modelName, relationship: relName, target: targetModel
            )
        }
        if strict {
            try checkUnknownKeys(
                in: table,
                allowed: knownRelationshipKeys,
                context: "Model `\(modelName)` relationship `\(relName)`"
            )
        }

        // Start with the base properties. Everything is stored as
        // plain `[String: String]` on `RelationshipDescriptor` so
        // unknown keys survive a round-trip (matches js-bao).
        var props: [String: String] = [
            "type": typeLiteral,
            "model": targetModel,
        ]

        switch typeLiteral {
        case "refersTo":
            // js-bao tomlLoader.ts:153 — `related_id_field` is required.
            guard let s = table["related_id_field"]?.string else {
                throw TomlSchemaLoaderError.missingRelationshipField(
                    model: modelName, relationship: relName,
                    relType: typeLiteral, field: "related_id_field"
                )
            }
            props["relatedIdField"] = s

        case "hasMany":
            // js-bao tomlLoader.ts:163 — required for hasMany too.
            guard let s = table["related_id_field"]?.string else {
                throw TomlSchemaLoaderError.missingRelationshipField(
                    model: modelName, relationship: relName,
                    relType: typeLiteral, field: "related_id_field"
                )
            }
            props["relatedIdField"] = s
            if let s = table["order_by_field"]?.string {
                props["orderByField"] = s
            }
            if let s = table["order_direction"]?.string {
                props["orderDirection"] = s
            }

        case "hasManyThrough":
            guard let joinModel = table["join_model"]?.string else {
                throw TomlSchemaLoaderError.missingJoinModel(
                    model: modelName, relationship: relName
                )
            }
            guard knownModels.contains(joinModel) else {
                throw TomlSchemaLoaderError.unknownJoinModel(
                    model: modelName, relationship: relName, joinModel: joinModel
                )
            }
            props["joinModel"] = joinModel
            // js-bao tomlLoader.ts — both join-model link fields required.
            guard let local = table["join_model_local_field"]?.string else {
                throw TomlSchemaLoaderError.missingRelationshipField(
                    model: modelName, relationship: relName,
                    relType: typeLiteral, field: "join_model_local_field"
                )
            }
            props["joinModelLocalField"] = local
            guard let related = table["join_model_related_field"]?.string else {
                throw TomlSchemaLoaderError.missingRelationshipField(
                    model: modelName, relationship: relName,
                    relType: typeLiteral, field: "join_model_related_field"
                )
            }
            props["joinModelRelatedField"] = related
            if let s = table["join_model_order_by_field"]?.string {
                props["joinModelOrderByField"] = s
            }
            if let s = table["join_model_order_direction"]?.string {
                props["joinModelOrderDirection"] = s
            }

        default:
            // Unreachable — `allowedRelationshipTypes` already gated.
            break
        }

        return RelationshipDescriptor(properties: props)
    }

    // MARK: - Strict-mode helpers

    /// Throw if any key in `table` is not in `allowed`. Mirrors js-bao
    /// `tomlLoader.ts` `checkUnknownKeys`.
    private static func checkUnknownKeys(
        in table: TOMLTable,
        allowed: Set<String>,
        context: String
    ) throws {
        for key in table.keys where !allowed.contains(key) {
            throw TomlSchemaLoaderError.unknownKey(
                context: context, key: key,
                allowed: allowed.sorted()
            )
        }
    }

    private static let knownModelKeys: Set<String> = [
        "fields", "relationships", "unique_constraints", "class_name",
        // A db3 type's tombstoned field names.
        "removedFields",
    ]

    private static let knownFieldKeys: Set<String> = [
        "type", "indexed", "unique", "required",
        "auto_assign", "auto_stamp",
        "max_length", "max_count", "default",
        "dims", "element",
        // A string field's value set, as js-bao's loader and the codegen parser
        // take it, and a db3 type's opt-in to enforcing it (#5897), which the
        // room enforces.
        "enum", "enforce_enum",
        // A field on its way out, and one cleared from a db3 type.
        "deprecated", "cleared",
        // A renamed db3 field's stored name.
        "storedAs",
        // A db3 field whose value before a delete is handed to change
        // triggers (#6674); the room reads it, so the loaded field is the
        // unflagged field's.
        "triggerBefore",
    ]

    private static let knownRelationshipKeys: Set<String> = [
        "type", "model",
        "related_id_field",
        "join_model", "join_model_local_field", "join_model_related_field",
        "order_by_field", "order_direction",
        "join_model_order_by_field", "join_model_order_direction",
    ]

    private static let knownUniqueConstraintKeys: Set<String> = [
        "name", "fields",
    ]

    // MARK: - Allowed values

    /// The wire-level field types js-bao's TOML loader accepts (`vector` and
    /// `geo` in a db3 type file only).
    /// `.json` is supported in-memory in Swift but isn't part of the
    /// TOML surface — js-bao never declares json columns in TOML.
    private static let allowedFieldTypes: Set<PrimitiveFieldType> = [
        .string, .number, .boolean, .date, .id, .stringset, .vector, .geo,
    ]

    private static let allowedRelationshipTypes: Set<String> = [
        "refersTo", "hasMany", "hasManyThrough",
    ]
}

// MARK: - Errors

/// Why `TomlSchemaLoader` refused a schema: a kind (``rawValue``, one of the
/// constants below), the sentence it prints (`description`), and the values
/// the sentence names (``details``, keyed `model`, `field` and the like).
///
/// A kind is a name, not a closed set, so a later kind is additive. Compare
/// with `==` (two errors are equal when their kinds are), match a constant with
/// `case`, and read what the error names from `details`:
///
/// ```swift
/// do {
///     _ = try TomlSchemaLoader.load(tomlString: text)
/// } catch let error as TomlSchemaLoaderError where error == .unknownFieldType {
///     print("unknown type", error.details["typeName"]?.stringValue ?? "")
/// }
/// ```
public struct TomlSchemaLoaderError: Error, RawRepresentable, Hashable, Sendable, CustomStringConvertible {
    /// The kind of refusal: the name of one of the constants below.
    public let rawValue: String
    /// The values the refusal names, keyed as its sentence's parts:
    /// `model`, `field`, `typeName`, `relationship`, `constraint`, `message`
    /// and the like. Empty for an error built from a raw value.
    public let details: [String: JSONValue]
    /// For a `.fileRead`, the error reading the file raised.
    public let underlying: (any Error)?
    private let sentence: String?

    /// An error of the kind `rawValue`, with no details; it prints its raw value.
    public init(rawValue: String) {
        self.init(rawValue, [:], nil)
    }

    private init(_ rawValue: String, _ details: [String: JSONValue], _ sentence: String?, underlying: (any Error)? = nil) {
        self.rawValue = rawValue
        self.details = details
        self.sentence = sentence
        self.underlying = underlying
    }

    /// The sentence the loader refused the schema with.
    public var description: String { sentence ?? rawValue }

    /// Equal when the kinds are.
    public static func == (a: TomlSchemaLoaderError, b: TomlSchemaLoaderError) -> Bool { a.rawValue == b.rawValue }

    /// Hashes the kind.
    public func hash(into hasher: inout Hasher) { hasher.combine(rawValue) }

    /// The text is not TOML. `details`: `message`.
    public static let parse = TomlSchemaLoaderError(rawValue: "parse")
    /// The file could not be read; ``underlying`` says why. `details`: `url`.
    public static let fileRead = TomlSchemaLoaderError(rawValue: "fileRead")
    /// The schema has no `[models]` table.
    public static let missingModelsTable = TomlSchemaLoaderError(rawValue: "missingModelsTable")
    /// A field has no `type`. `details`: `model`, `field`.
    public static let missingFieldType = TomlSchemaLoaderError(rawValue: "missingFieldType")
    /// A field's `type` is not one the loader accepts. `details`: `model`, `field`, `typeName`.
    public static let unknownFieldType = TomlSchemaLoaderError(rawValue: "unknownFieldType")
    /// A unique constraint is malformed. `details`: `model`, `index`, `reason`.
    public static let malformedUniqueConstraint = TomlSchemaLoaderError(rawValue: "malformedUniqueConstraint")
    /// A unique constraint names a field the model does not declare. `details`: `model`, `constraint`, `field`.
    public static let uniqueConstraintUnknownField = TomlSchemaLoaderError(rawValue: "uniqueConstraintUnknownField")
    /// A relationship has no `type`. `details`: `model`, `relationship`.
    public static let missingRelationshipType = TomlSchemaLoaderError(rawValue: "missingRelationshipType")
    /// A relationship's `type` is unknown. `details`: `model`, `relationship`, `typeName`.
    public static let unknownRelationshipType = TomlSchemaLoaderError(rawValue: "unknownRelationshipType")
    /// A relationship has no `model`. `details`: `model`, `relationship`.
    public static let missingRelationshipModel = TomlSchemaLoaderError(rawValue: "missingRelationshipModel")
    /// A relationship targets a model the schema does not declare. `details`: `model`, `relationship`, `target`.
    public static let unknownRelatedModel = TomlSchemaLoaderError(rawValue: "unknownRelatedModel")
    /// A `hasManyThrough` relationship has no `join_model`. `details`: `model`, `relationship`.
    public static let missingJoinModel = TomlSchemaLoaderError(rawValue: "missingJoinModel")
    /// A `join_model` the schema does not declare. `details`: `model`, `relationship`, `joinModel`.
    public static let unknownJoinModel = TomlSchemaLoaderError(rawValue: "unknownJoinModel")
    /// A relationship lacks a field its type requires. `details`: `model`, `relationship`, `relType`, `field`.
    public static let missingRelationshipField = TomlSchemaLoaderError(rawValue: "missingRelationshipField")
    /// A key the table does not take, in strict mode. `details`: `context`, `key`, `allowed`.
    public static let unknownKey = TomlSchemaLoaderError(rawValue: "unknownKey")
    /// An `auto_stamp` that is not `create`, `update` or `both`. `details`: `model`, `field`, `value`.
    public static let invalidAutoStamp = TomlSchemaLoaderError(rawValue: "invalidAutoStamp")
    /// A unique constraint on a string-set field; the sentence is js-bao's. `details`: `message`.
    public static let uniqueOnStringset = TomlSchemaLoaderError(rawValue: "uniqueOnStringset")
    /// A `vector` field outside a db3 type file: a schema with no `[type]`
    /// table describes documents, which carry no vectors. `details`: `model`, `field`.
    public static let vectorFieldOutsideDb3Type = TomlSchemaLoaderError(rawValue: "vectorFieldOutsideDb3Type")
    /// A vector field the loader cannot encode, or `dims`/`element` on
    /// another field; the reason is js-bao's sentence. `details`: `model`, `field`, `reason`.
    public static let invalidVectorField = TomlSchemaLoaderError(rawValue: "invalidVectorField")
    /// A unique constraint naming a vector field. `details`: `model`, `constraint`, `field`.
    public static let vectorInUniqueConstraint = TomlSchemaLoaderError(rawValue: "vectorInUniqueConstraint")
    /// An `enforce_enum` that is not `true` or `false`: it never reads as
    /// enforcement off. `details`: `model`, `field`.
    public static let invalidEnforceEnum = TomlSchemaLoaderError(rawValue: "invalidEnforceEnum")
    /// A `triggerBefore` that is not `true` or `false`: it never reads as
    /// off. `details`: `model`, `field`.
    public static let invalidTriggerBefore = TomlSchemaLoaderError(rawValue: "invalidTriggerBefore")
    /// A misused `storedAs` (a renamed db3 field's stored name); the sentence
    /// is js-bao's. `details`: `context`, `reason`.
    public static let invalidStoredAs = TomlSchemaLoaderError(rawValue: "invalidStoredAs")
    /// A `geo` field outside a db3 type file: documents carry no geo
    /// values. `details`: `model`, `field`.
    public static let geoFieldOutsideDb3Type = TomlSchemaLoaderError(rawValue: "geoFieldOutsideDb3Type")
    /// A geo field carrying an option a point does not take (`indexed`,
    /// `unique`, `default` and the like); the reason is js-bao's sentence.
    /// `details`: `model`, `field`, `reason`.
    public static let invalidGeoField = TomlSchemaLoaderError(rawValue: "invalidGeoField")
    /// A unique constraint naming a geo field. `details`: `model`, `constraint`, `field`.
    public static let geoInUniqueConstraint = TomlSchemaLoaderError(rawValue: "geoInUniqueConstraint")

    // MARK: - The loader's errors, with their details and sentences

    static func parse(message: String) -> TomlSchemaLoaderError {
        .init("parse", ["message": .string(message)], "TOML parse error: \(message)")
    }

    /// `.missingModelsTable`, with its sentence.
    static let noModelsTable = TomlSchemaLoaderError("missingModelsTable", [:], "TOML is missing required top-level [models] table")

    static func fileRead(url: URL, underlying: any Error) -> TomlSchemaLoaderError {
        .init("fileRead", ["url": .string(url.path)], "Failed to read \(url.path): \(underlying)", underlying: underlying)
    }

    static func missingFieldType(model: String, field: String) -> TomlSchemaLoaderError {
        .init("missingFieldType", ["model": .string(model), "field": .string(field)],
              "Model `\(model)` field `\(field)` is missing required `type`")
    }

    static func unknownFieldType(model: String, field: String, typeName: String) -> TomlSchemaLoaderError {
        .init("unknownFieldType", ["model": .string(model), "field": .string(field), "typeName": .string(typeName)],
              "Model `\(model)` field `\(field)` has unknown type `\(typeName)` — allowed: string, number, boolean, date, id, stringset, vector")
    }

    static func malformedUniqueConstraint(model: String, index: Int, reason: String) -> TomlSchemaLoaderError {
        .init("malformedUniqueConstraint", ["model": .string(model), "index": .number(Double(index)), "reason": .string(reason)],
              "Model `\(model)` unique_constraints[\(index)]: \(reason)")
    }

    static func uniqueConstraintUnknownField(model: String, constraint: String, field: String) -> TomlSchemaLoaderError {
        .init("uniqueConstraintUnknownField", ["model": .string(model), "constraint": .string(constraint), "field": .string(field)],
              "Model `\(model)` unique constraint `\(constraint)` references unknown field `\(field)`")
    }

    static func missingRelationshipType(model: String, relationship: String) -> TomlSchemaLoaderError {
        .init("missingRelationshipType", ["model": .string(model), "relationship": .string(relationship)],
              "Model `\(model)` relationship `\(relationship)` is missing required `type`")
    }

    static func unknownRelationshipType(model: String, relationship: String, typeName: String) -> TomlSchemaLoaderError {
        .init("unknownRelationshipType", ["model": .string(model), "relationship": .string(relationship), "typeName": .string(typeName)],
              "Model `\(model)` relationship `\(relationship)` has unknown type `\(typeName)` — allowed: refersTo, hasMany, hasManyThrough")
    }

    static func missingRelationshipModel(model: String, relationship: String) -> TomlSchemaLoaderError {
        .init("missingRelationshipModel", ["model": .string(model), "relationship": .string(relationship)],
              "Model `\(model)` relationship `\(relationship)` is missing required `model`")
    }

    static func unknownRelatedModel(model: String, relationship: String, target: String) -> TomlSchemaLoaderError {
        .init("unknownRelatedModel", ["model": .string(model), "relationship": .string(relationship), "target": .string(target)],
              "Model `\(model)` relationship `\(relationship)` targets undefined model `\(target)`")
    }

    static func missingJoinModel(model: String, relationship: String) -> TomlSchemaLoaderError {
        .init("missingJoinModel", ["model": .string(model), "relationship": .string(relationship)],
              "Model `\(model)` hasManyThrough relationship `\(relationship)` is missing required `join_model`")
    }

    static func unknownJoinModel(model: String, relationship: String, joinModel: String) -> TomlSchemaLoaderError {
        .init("unknownJoinModel", ["model": .string(model), "relationship": .string(relationship), "joinModel": .string(joinModel)],
              "Model `\(model)` hasManyThrough relationship `\(relationship)` references undefined join_model `\(joinModel)`")
    }

    static func missingRelationshipField(model: String, relationship: String, relType: String, field: String) -> TomlSchemaLoaderError {
        .init("missingRelationshipField",
              ["model": .string(model), "relationship": .string(relationship), "relType": .string(relType), "field": .string(field)],
              "Model `\(model)` \(relType) relationship `\(relationship)` is missing required `\(field)`")
    }

    static func unknownKey(context: String, key: String, allowed: [String]) -> TomlSchemaLoaderError {
        .init("unknownKey", ["context": .string(context), "key": .string(key), "allowed": .array(allowed.map { .string($0) })],
              "\(context): unknown key `\(key)`. Allowed: \(allowed.joined(separator: ", "))")
    }

    static func invalidAutoStamp(model: String, field: String, value: String) -> TomlSchemaLoaderError {
        .init("invalidAutoStamp", ["model": .string(model), "field": .string(field), "value": .string(value)],
              "Model `\(model)` field `\(field)` has invalid auto_stamp value `\(value)` — must be one of: create, update, both")
    }

    static func uniqueOnStringset(message: String) -> TomlSchemaLoaderError {
        .init("uniqueOnStringset", ["message": .string(message)], message)
    }

    static func vectorFieldOutsideDb3Type(model: String, field: String) -> TomlSchemaLoaderError {
        .init("vectorFieldOutsideDb3Type", ["model": .string(model), "field": .string(field)],
              "Model `\(model)` field `\(field)`: a vector field belongs to a db3 type (a schema with a [type] table); a document schema or a database type cannot declare one")
    }

    static func invalidVectorField(model: String, field: String, reason: String) -> TomlSchemaLoaderError {
        .init("invalidVectorField", ["model": .string(model), "field": .string(field), "reason": .string(reason)],
              "Model `\(model)` field `\(field)`: \(reason)")
    }

    static func vectorInUniqueConstraint(model: String, constraint: String, field: String) -> TomlSchemaLoaderError {
        .init("vectorInUniqueConstraint", ["model": .string(model), "constraint": .string(constraint), "field": .string(field)],
              "[[models.\(model).unique_constraints]]: unique constraint \"\(constraint)\" names the vector field \"\(field)\", which cannot be unique")
    }

    static func geoFieldOutsideDb3Type(model: String, field: String) -> TomlSchemaLoaderError {
        .init("geoFieldOutsideDb3Type", ["model": .string(model), "field": .string(field)],
              "Model `\(model)` field `\(field)`: a geo field belongs to a db3 type (a schema with a [type] table); a document schema or a database type cannot declare one")
    }

    static func invalidGeoField(model: String, field: String, reason: String) -> TomlSchemaLoaderError {
        .init("invalidGeoField", ["model": .string(model), "field": .string(field), "reason": .string(reason)],
              "Model `\(model)` field `\(field)`: \(reason)")
    }

    static func geoInUniqueConstraint(model: String, constraint: String, field: String) -> TomlSchemaLoaderError {
        .init("geoInUniqueConstraint", ["model": .string(model), "constraint": .string(constraint), "field": .string(field)],
              "[[models.\(model).unique_constraints]]: unique constraint \"\(constraint)\" names the geo field \"\(field)\", which cannot be unique")
    }

    static func invalidEnforceEnum(model: String, field: String) -> TomlSchemaLoaderError {
        .init("invalidEnforceEnum", ["model": .string(model), "field": .string(field)],
              "[models.\(model).fields.\(field)]: enforce_enum must be true or false")
    }

    static func invalidStoredAs(context: String, reason: String) -> TomlSchemaLoaderError {
        .init("invalidStoredAs", ["context": .string(context), "reason": .string(reason)], "\(context): \(reason)")
    }

    static func invalidTriggerBefore(model: String, field: String) -> TomlSchemaLoaderError {
        .init("invalidTriggerBefore", ["model": .string(model), "field": .string(field)],
              "[models.\(model).fields.\(field)]: triggerBefore must be true or false")
    }
}

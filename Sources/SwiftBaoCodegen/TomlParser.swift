import Foundation
import TOMLKit

enum CodegenError: Error, CustomStringConvertible {
    case parse(String)
    case missingFieldType(model: String, field: String)
    case unknownFieldType(model: String, field: String, typeName: String)
    case malformedUniqueConstraint(model: String, index: Int, reason: String)
    case uniqueConstraintUnknownField(model: String, constraint: String, field: String)
    case missingRelationshipType(model: String, relationship: String)
    case unknownRelationshipType(model: String, relationship: String, typeName: String)
    case missingRelationshipModel(model: String, relationship: String)
    case unknownRelatedModel(model: String, relationship: String, target: String)
    case missingJoinModel(model: String, relationship: String)
    case unknownJoinModel(model: String, relationship: String, joinModel: String)
    case invalidClassName(model: String, reason: String)
    case invalidAutoStamp(model: String, field: String, value: String)
    case enumOnNonStringField(model: String, field: String, typeName: String)
    case malformedEnum(model: String, field: String, reason: String)
    case unknownKey(context: String, key: String, allowed: [String])
    /// A unique constraint on a stringset field (#3719); `message` is the
    /// sentence js-bao and `TomlSchemaLoader` answer.
    case uniqueOnStringset(message: String)
    /// A declared field name the platform reserves (#3501, #4505); `message`
    /// is js-bao's `[models.<model>.fields.<field>]: <sentence>`.
    case reservedFieldName(message: String)
    /// One model declared differently in two input files (#5025).
    case conflictingDeclarations(model: String, first: String, second: String, differences: [String])
    /// Two models whose resolved Swift name writes one file.
    case swiftNameCollision(fileName: String, models: [String])
    /// A model whose resolved Swift name is the registration barrel's.
    case reservedBarrelName(fileName: String)
    /// A model whose resolved Swift name is a library protocol every
    /// generated model names in its conformance clause, which the model
    /// would shadow.
    case reservedProtocolName(model: String, name: String)
    /// An error raised reading one of several input files, naming the file.
    indirect case inFile(name: String, error: CodegenError)
    /// A `vector` field outside a db3 type file (#5225).
    case vectorFieldOutsideDb3Type(model: String, field: String)
    /// A vector field the client cannot encode, or `dims`/`element` on
    /// another field (#5225); `reason` is js-bao's sentence.
    case invalidVectorField(model: String, field: String, reason: String)
    /// A unique constraint naming a vector field (#5225).
    case vectorInUniqueConstraint(model: String, constraint: String, field: String)
    /// A `geo` field outside a db3 type file (#6583).
    case geoFieldOutsideDb3Type(model: String, field: String)
    /// A geo field carrying an option a point does not take (#6583);
    /// `reason` is js-bao's sentence.
    case invalidGeoField(model: String, field: String, reason: String)
    /// A unique constraint naming a geo field (#6583).
    case geoInUniqueConstraint(model: String, constraint: String, field: String)
    /// An `enforce_enum` that is not `true` or `false` (#5897): it never
    /// reads as enforcement off.
    case invalidEnforceEnum(model: String, field: String)
    /// A `triggerBefore` that is not `true` or `false` (#6674).
    case invalidTriggerBefore(model: String, field: String)
    /// A model's `[models.<model>.text_index]` that js-bao's loader refuses
    /// (#7151); `reason` names the fault.
    case invalidTextIndex(model: String, reason: String)
    /// A misused `storedAs` (a renamed db3 field's stored name); `message`
    /// is js-bao's `[models.<model>.fields.<field>]: storedAs …` sentence.
    case invalidStoredAs(message: String)
    /// A field `ref` that names no shared enum, or sits beside `type`/`enum`
    /// (#5545); `message` is js-bao's `[models.<model>.fields.<field>]: ref …`.
    case sharedEnumRef(message: String)
    /// A model whose own names would take or shadow what a ref'd field
    /// generates (#5896); `message` names the model, the field and the def.
    case sharedEnumNaming(message: String)
    /// An input type file that allows local-only db3s and cannot be embedded
    /// (a hook beside the setting, a model it names that no input declares,
    /// a value js-bao prints differently); `message` names the file.
    case localOnlyType(message: String)

    var description: String {
        switch self {
        case let .parse(m):
            return "TOML parse error: \(m)"
        case let .missingFieldType(model, field):
            return "Model `\(model)` field `\(field)` is missing required `type`"
        case let .unknownFieldType(model, field, typeName):
            return "Model `\(model)` field `\(field)` has unknown type `\(typeName)` — allowed: string, number, boolean, date, id, stringset, vector"
        case let .malformedUniqueConstraint(model, index, reason):
            return "Model `\(model)` unique_constraints[\(index)]: \(reason)"
        case let .uniqueConstraintUnknownField(model, constraint, field):
            return "Model `\(model)` unique constraint `\(constraint)` references unknown field `\(field)`"
        case let .missingRelationshipType(model, relationship):
            return "Model `\(model)` relationship `\(relationship)` is missing required `type`"
        case let .unknownRelationshipType(model, relationship, typeName):
            return "Model `\(model)` relationship `\(relationship)` has unknown type `\(typeName)` — allowed: refersTo, hasMany, hasManyThrough"
        case let .missingRelationshipModel(model, relationship):
            return "Model `\(model)` relationship `\(relationship)` is missing required `model`"
        case let .unknownRelatedModel(model, relationship, target):
            return "Model `\(model)` relationship `\(relationship)` targets undefined model `\(target)`"
        case let .missingJoinModel(model, relationship):
            return "Model `\(model)` hasManyThrough relationship `\(relationship)` is missing required `join_model`"
        case let .unknownJoinModel(model, relationship, joinModel):
            return "Model `\(model)` hasManyThrough relationship `\(relationship)` references undefined join_model `\(joinModel)`"
        case let .invalidClassName(model, reason):
            return "Model `\(model)` class_name: \(reason)"
        case let .invalidAutoStamp(model, field, value):
            return "Model `\(model)` field `\(field)` has invalid auto_stamp value `\(value)` — must be one of: create, update, both"
        case let .enumOnNonStringField(model, field, typeName):
            return "Model `\(model)` field `\(field)`: `enum` is only valid on a \"string\" field, not \"\(typeName)\""
        case let .malformedEnum(model, field, reason):
            return "Model `\(model)` field `\(field)`: `enum` \(reason)"
        case let .unknownKey(context, key, allowed):
            return "\(context): unknown key `\(key)`. Allowed: \(allowed.joined(separator: ", "))"
        case let .uniqueOnStringset(message):
            return message
        case let .reservedFieldName(message):
            return message
        case let .sharedEnumRef(message):
            return message
        case let .sharedEnumNaming(message):
            return message
        case let .localOnlyType(message):
            return message
        case let .conflictingDeclarations(model, first, second, differences):
            return "Model `\(model)` is declared differently in \(first) and \(second): "
                + "\(differences.joined(separator: "; ")). Declare it in one file, or make both "
                + "declarations the same."
        case let .swiftNameCollision(fileName, models):
            return "\(fileName) would be written by multiple models: \(models.joined(separator: ", ")). Disambiguate with [models.<name>] class_name = \"...\"."
        case let .reservedBarrelName(fileName):
            return "a model resolves to the reserved barrel filename \(fileName). Disambiguate with [models.<name>] class_name = \"...\"."
        case let .reservedProtocolName(model, name):
            return "Model `\(model)` resolves to the Swift name `\(name)`, the JsBaoClient protocol every generated model conforms to. Disambiguate with [models.<name>] class_name = \"...\"."
        case let .inFile(name, error):
            return "\(name): \(error.description)"
        case let .vectorFieldOutsideDb3Type(model, field):
            return "Model `\(model)` field `\(field)`: a vector field belongs to a db3 type (a schema with a [type] table); a document schema or a database type cannot declare one"
        case let .invalidVectorField(model, field, reason):
            return "Model `\(model)` field `\(field)`: \(reason)"
        case let .invalidEnforceEnum(model, field):
            return "[models.\(model).fields.\(field)]: enforce_enum must be true or false"
        case let .invalidTriggerBefore(model, field):
            return "[models.\(model).fields.\(field)]: triggerBefore must be true or false"
        case let .invalidTextIndex(model, reason):
            return "[models.\(model).text_index]: \(reason)"
        case let .invalidStoredAs(message):
            return message
        case let .vectorInUniqueConstraint(model, constraint, field):
            return "[[models.\(model).unique_constraints]]: unique constraint \"\(constraint)\" names the vector field \"\(field)\", which cannot be unique"
        case let .geoFieldOutsideDb3Type(model, field):
            return "Model `\(model)` field `\(field)`: a geo field belongs to a db3 type (a schema with a [type] table); a document schema or a database type cannot declare one"
        case let .invalidGeoField(model, field, reason):
            return "Model `\(model)` field `\(field)`: \(reason)"
        case let .geoInUniqueConstraint(model, constraint, field):
            return "[[models.\(model).unique_constraints]]: unique constraint \"\(constraint)\" names the geo field \"\(field)\", which cannot be unique"
        }
    }
}

/// Allowed-key sets for strict validation. Mirror js-bao's
/// `tomlLoader.ts` (`KNOWN_*` sets) verbatim so a TOML the JS loader
/// rejects in strict mode is rejected here too, and vice versa.
private enum KnownKeys {
    static let model: Set<String> = [
        "fields", "relationships", "unique_constraints", "class_name", "removedFields", "text_index",
    ]
    /// A db3 type model's `text_index` table (#7151).
    static let textIndex: [String] = ["fields", "on", "tokenizer", "prefix", "weights"]
    static let field: Set<String> = [
        "type", "indexed", "unique", "required", "auto_assign",
        "auto_stamp", "max_length", "max_count", "default", "enum",
        "enforce_enum", "dims", "element", "deprecated", "cleared", "storedAs",
        "triggerBefore",
    ]
    static let relationship: Set<String> = [
        "type", "model", "related_id_field", "join_model",
        "join_model_local_field", "join_model_related_field",
        "order_by_field", "order_direction",
        "join_model_order_by_field", "join_model_order_direction",
    ]
    static let uniqueConstraint: Set<String> = ["name", "fields"]
}

/// Parse a TOML schema into the codegen IR. Validation rules mirror
/// `JsBaoClient.TomlSchemaLoader` exactly — same input is accepted, same
/// errors are raised, so the build-time tool can't drift from runtime
/// semantics (a schema that codegens cleanly will also load cleanly at
/// runtime, and vice versa).
enum TomlParser {

    /// When `strict` is true (the default, mirroring js-bao's
    /// `loadSchemaFromTomlString` strict mode), unknown keys at the
    /// model / field / relationship / unique-constraint level raise a
    /// `CodegenError.unknownKey` instead of being silently dropped — so
    /// a typo'd key (`requierd = true`) fails loud at codegen time
    /// rather than producing a subtly-wrong model. Pass `strict: false`
    /// (the `--no-strict` CLI flag) for the legacy lenient behavior.
    ///
    /// When `rejectReservedFieldNames` is true, a declared field name the
    /// platform reserves (`reservedFieldProblem`) raises
    /// `CodegenError.reservedFieldName` before the field's type is checked —
    /// js-bao's loader option of the same name, in the same order. The plugin
    /// passes `true`; the default reads a schema as stored.
    static func parse(
        tomlString: String,
        swiftNameSuffix: String,
        strict: Bool = true,
        rejectReservedFieldNames: Bool = false
    ) throws -> [ParsedSchema] {
        try parseAll(
            documents: [(sourceName: "", source: tomlString)],
            swiftNameSuffix: swiftNameSuffix,
            strict: strict,
            rejectReservedFieldNames: rejectReservedFieldNames
        )
    }

    /// Parse several TOML documents into one model namespace (#5025): the
    /// models of every document in input order, each document's in its own
    /// order, with relationships resolved over the union. A model two
    /// documents declare the same way is kept once, from the first; declared
    /// differently, the parse throws naming both files and what differs.
    /// Each schema's `sourceName` is its document's.
    ///
    /// `sharedEnums`, one per document, expands each field's shared-enum
    /// `ref` before the document is read (#5545); without one, `ref` is an
    /// unknown key as always.
    static func parseAll(
        documents: [(sourceName: String, source: String)],
        sharedEnums: [SharedEnums?]? = nil,
        swiftNameSuffix: String,
        strict: Bool = true,
        rejectReservedFieldNames: Bool = false
    ) throws -> [ParsedSchema] {
        // One document reads, and refuses, exactly as it always has; among
        // several, a refusal names the file it came from.
        func naming<T>(_ sourceName: String, _ body: () throws -> T) throws -> T {
            guard documents.count > 1 else { return try body() }
            do {
                return try body()
            } catch let error as CodegenError {
                throw CodegenError.inFile(name: sourceName, error: error)
            }
        }

        var perDocument: [(sourceName: String, models: TOMLTable, schemas: [ParsedSchema])] = []
        for (position, document) in documents.enumerated() {
            let parsed = try naming(document.sourceName) {
                try parseModels(
                    tomlString: document.source,
                    sourceName: document.sourceName,
                    sharedEnums: position < (sharedEnums?.count ?? 0) ? sharedEnums![position] : nil,
                    swiftNameSuffix: swiftNameSuffix,
                    strict: strict,
                    rejectReservedFieldNames: rejectReservedFieldNames
                )
            }
            guard let parsed else { continue }
            perDocument.append((
                document.sourceName,
                parsed.models,
                parsed.schemas.map { schema in
                    var named = schema
                    named.sourceName = document.sourceName
                    return named
                }
            ))
        }

        // Relationships need the full known-model set: every document's.
        let knownModels = Set(perDocument.flatMap { $0.schemas.map(\.name) })
        var merged: [ParsedSchema] = []
        var mergedTables: [TOMLTable?] = []
        var indexByName: [String: Int] = [:]
        for document in perDocument {
            for var schema in document.schemas {
                if let relsTable = document.models[schema.name]?.table?["relationships"]?.table {
                    schema.relationships = try naming(document.sourceName) {
                        try buildRelationships(
                            modelName: schema.name,
                            relsTable: relsTable,
                            knownModels: knownModels,
                            strict: strict
                        )
                    }
                }
                let table = document.models[schema.name]?.table
                guard let index = indexByName[schema.name] else {
                    indexByName[schema.name] = merged.count
                    merged.append(schema)
                    mergedTables.append(table)
                    continue
                }
                let first = merged[index]
                merged[index].typeNames = Array(Set(first.typeNames + schema.typeNames)).sorted()
                let differences = declarationDifferences(first, schema)
                    + defaultDifferences(first, mergedTables[index], schema, table)
                if !differences.isEmpty {
                    throw CodegenError.conflictingDeclarations(
                        model: schema.name, first: first.sourceName,
                        second: schema.sourceName, differences: differences
                    )
                }
            }
        }
        // A type that names a model declared in another file (`[type]
        // models = [...]`) holds that model too.
        for document in documents {
            guard let type = (try? TOMLTable(string: document.source))?["type"]?.table,
                  let listed = type["models"]?.array else { continue }
            let declared = type["name"]?.string ?? ""
            let stem = ((document.sourceName as NSString).lastPathComponent as NSString).deletingPathExtension
            let typeName = declared.isEmpty ? stem : declared
            guard !typeName.isEmpty else { continue }
            for position in 0..<listed.count {
                guard let model = listed[position].string, let index = indexByName[model] else { continue }
                merged[index].typeNames = Array(Set(merged[index].typeNames + [typeName])).sorted()
            }
        }
        return merged
    }

    /// What differs between two declarations of one model, as phrases naming
    /// the field (or option) and the file each side came from. Empty when
    /// they are the same declaration.
    static func declarationDifferences(_ a: ParsedSchema, _ b: ParsedSchema) -> [String] {
        var out: [String] = []
        for name in a.fieldOrder + b.fieldOrder.filter({ a.fields[$0] == nil }) {
            switch (a.fields[name], b.fields[name]) {
            case (.some, .none): out.append("field `\(name)` is only in \(a.sourceName)")
            case (.none, .some): out.append("field `\(name)` is only in \(b.sourceName)")
            case let (.some(x), .some(y)) where x.declared != y.declared: out.append("field `\(name)` differs")
            default: break
            }
        }
        if a.swiftName != b.swiftName { out.append("class_name differs") }
        if a.uniqueConstraints != b.uniqueConstraints { out.append("unique_constraints differ") }
        let shape = { (s: ParsedSchema) in
            s.relationships.map { "\($0.name):\($0.descriptor.rawType):\($0.descriptor.properties.map { "\($0.0)=\($0.1)" })" }.sorted()
        }
        if shape(a) != shape(b) { out.append("relationships differ") }
        return out
    }

    /// The fields whose `default` differs as a TOML value, among fields that
    /// otherwise read the same. The IR keeps only the defaults the emitter
    /// writes (strings, booleans, numbers), so a date, time or array default
    /// is compared here, from each model's own table.
    static func defaultDifferences(
        _ a: ParsedSchema, _ aTable: TOMLTable?,
        _ b: ParsedSchema, _ bTable: TOMLTable?
    ) -> [String] {
        let declared = { (table: TOMLTable?, field: String) -> TOMLValue? in
            table?["fields"]?.table?[field]?.table?["default"]?.tomlValue
        }
        return a.fieldOrder.compactMap { name in
            guard let field = a.fields[name], b.fields[name]?.declared == field.declared else { return nil }
            return declared(aTable, name) == declared(bTable, name) ? nil : "field `\(name)` differs"
        }
    }

    /// One document's models, without relationships, or `nil` when it has no
    /// `[models]` table. In a db3 type file (a document with a `[type]`
    /// table) a model that declares no `id` gets the field a declared
    /// `type = "id", auto_assign = true` gives, first in field order, as
    /// js-bao's loader reads the same file.
    private static func parseModels(
        tomlString: String,
        sourceName: String = "",
        sharedEnums: SharedEnums? = nil,
        swiftNameSuffix: String,
        strict: Bool,
        rejectReservedFieldNames: Bool
    ) throws -> (models: TOMLTable, schemas: [ParsedSchema])? {
        let table: TOMLTable
        do {
            table = try TOMLTable(string: tomlString)
        } catch {
            throw CodegenError.parse(String(describing: error))
        }
        let (sharedEnumDefs, jsonDefs) = try sharedEnums?.expandAll(table) ?? ([:], [:])
        let isTypeFile = table["type"]?.table != nil
        // A type file's db3 type name: its `[type] name`, else its file's stem.
        let declaredTypeName = table["type"]?.table?["name"]?.string ?? ""
        let stem = ((sourceName as NSString).lastPathComponent as NSString).deletingPathExtension
        let typeName: String? = isTypeFile ? (declaredTypeName.isEmpty ? (stem.isEmpty ? nil : stem) : declaredTypeName) : nil

        // A fresh-template schema.toml ships with no models yet (the
        // user adds the first `[models.<name>]` block as their next
        // step). The SPM build plugin already tolerates this — it
        // scans for `[models.X]` headers and emits zero commands if
        // none exist. The standalone tool needs to match: returning
        // an empty schema list lets a wrapper script (run.sh,
        // run-ios.sh) call codegen unconditionally without failing
        // before the schema has any models.
        guard let modelsTable = table["models"]?.table else {
            return nil
        }

        // First pass: collect field/constraint/codegen info per model.
        var schemasByName: [String: ParsedSchema] = [:]
        var modelOrder: [String] = []
        for key in modelsTable.keys {
            guard let model = modelsTable[key]?.table else { continue }
            // Reject unknown top-level model keys before building (so a
            // misspelled `feilds`/`relationship` surfaces with the model
            // named, not as a silently-missing section).
            try checkUnknownKeys(
                model, allowed: KnownKeys.model,
                context: "Model `\(key)`", strict: strict
            )
            // As js-bao's loader asks: does the model declare `id` at all.
            let synthesizesId = isTypeFile && model["fields"]?.table?["id"] == nil
            var schema = try buildSchema(
                name: key, table: model,
                swiftNameSuffix: swiftNameSuffix, strict: strict,
                rejectReservedFieldNames: rejectReservedFieldNames,
                synthesizeId: synthesizesId, vectors: isTypeFile
            )
            // TOMLKit hands keys back alphabetically, which is fine for
            // every internal use (lookups go through a dictionary) but
            // misleading for the emitted Swift init — a user-declared
            // schema order of `id, text, completed, createdAt` should
            // map to that *same* init parameter order, not the alphabetical
            // `id, completed, createdAt, text`. A positional init written
            // against the declared order would otherwise silently swap
            // arguments of compatible types. Recover declaration order by
            // scanning the raw TOML source for the field-table headers.
            schema.fieldOrder = reorderBySource(
                fields: schema.fieldOrder,
                model: key,
                source: tomlString
            )
            // The synthesized `id` is not in the source, so it is placed
            // first again after the source order is recovered.
            if synthesizesId {
                schema.fieldOrder.removeAll { $0 == "id" }
                schema.fieldOrder.insert("id", at: 0)
            }
            for (field, def) in sharedEnumDefs[key] ?? [:] { schema.fields[field]?.sharedEnum = def }
            for (field, def) in jsonDefs[key] ?? [:] { schema.fields[field]?.json = def }
            if let typeName { schema.typeNames = [typeName] }
            schemasByName[key] = schema
            modelOrder.append(key)
        }

        return (modelsTable, modelOrder.compactMap { schemasByName[$0] })
    }

    // MARK: - Strict unknown-key validation

    /// Raise `CodegenError.unknownKey` for any key in `table` that isn't
    /// in `allowed`, when `strict`. No-op when `strict` is false. Mirrors
    /// js-bao `tomlLoader.checkUnknownKeys`. The `allowed` list is sorted
    /// in the error message for a deterministic, scan-friendly hint.
    private static func checkUnknownKeys(
        _ table: TOMLTable,
        allowed: Set<String>,
        context: String,
        strict: Bool
    ) throws {
        guard strict else { return }
        for key in table.keys where !allowed.contains(key) {
            throw CodegenError.unknownKey(
                context: context, key: key, allowed: allowed.sorted()
            )
        }
    }

    // MARK: - Per-model

    private static func buildSchema(
        name: String,
        table: TOMLTable,
        swiftNameSuffix: String,
        strict: Bool,
        rejectReservedFieldNames: Bool,
        synthesizeId: Bool = false,
        vectors: Bool = false
    ) throws -> ParsedSchema {
        var (fieldOrder, fields) = try buildFields(
            modelName: name, table: table, strict: strict,
            rejectReservedFieldNames: rejectReservedFieldNames, vectors: vectors
        )
        // A declared text index (#7151) is judged against every declared
        // field, cleared ones included, and generates nothing.
        try validateTextIndex(modelName: name, table: table, fields: fields, vectors: vectors)
        // A cleared field is no field of a generated model; a tombstoned
        // name (`removedFields`) is never in `fields`.
        let cleared = Set(fields.filter { $0.value.cleared }.map(\.key))
        if !cleared.isEmpty {
            fields = fields.filter { !cleared.contains($0.key) }
            fieldOrder.removeAll { cleared.contains($0) }
        }
        // A db3 type file's model with no `id` is read as declaring
        // `type = "id", auto_assign = true`, before anything that judges the
        // model's fields (a unique constraint may name `id`), as js-bao does.
        if synthesizeId && fields["id"] == nil {
            fields["id"] = ParsedField(
                type: .id, indexed: false, unique: false, required: false,
                autoAssign: true, maxLength: nil, maxCount: nil,
                defaultLiteral: nil, enumValues: nil, autoStamp: nil
            )
            fieldOrder.insert("id", at: 0)
        }
        let constraints = try buildUniqueConstraints(
            modelName: name, table: table, fieldNames: Set(fields.keys),
            strict: strict, clearedNames: cleared
        )
        if let message = uniqueStringsetViolation(
            modelName: name, fields: fields, constraints: constraints
        ) {
            throw CodegenError.uniqueOnStringset(message: message)
        }
        // A vector cannot be part of a unique key (#5225), nor a point (#6583).
        for c in constraints.sorted(by: { $0.name < $1.name }) {
            if let field = c.fields.first(where: { fields[$0]?.type == .vector }) {
                throw CodegenError.vectorInUniqueConstraint(model: name, constraint: c.name, field: field)
            }
        }
        for c in constraints.sorted(by: { $0.name < $1.name }) {
            if let field = c.fields.first(where: { fields[$0]?.type == .geo }) {
                throw CodegenError.geoInUniqueConstraint(model: name, constraint: c.name, field: field)
            }
        }
        let swiftName = try resolveSwiftName(
            modelName: name, table: table, suffix: swiftNameSuffix
        )
        return ParsedSchema(
            name: name,
            swiftName: swiftName,
            fieldOrder: fieldOrder,
            fields: fields,
            uniqueConstraints: constraints,
            relationships: []
        )
    }

    /// A model's `[models.<model>.text_index]` (#7151), by js-bao's rules:
    /// only in a db3 type file; a table of `fields` (a non-empty list of
    /// distinct declared string fields, not `id`, not cleared), `on`
    /// (`server`, `device` or `both`), `tokenizer` (`unicode61` or `porter`),
    /// `prefix` (at most 8 integers from 1 to 32) and `weights` (a positive
    /// number per covered field), and no other key. Strict or not, as
    /// js-bao judges it. Nothing is generated from it.
    private static func validateTextIndex(
        modelName: String,
        table: TOMLTable,
        fields: [String: ParsedField],
        vectors: Bool
    ) throws {
        guard let value = table["text_index"] else { return }
        let fail = { (reason: String) in CodegenError.invalidTextIndex(model: modelName, reason: reason) }
        guard vectors else {
            throw fail("a text index belongs to a db3 type (a schema with a [type] table); a document schema or a database type cannot declare one")
        }
        guard let index = value.table else {
            throw fail("must be a table of { fields, on?, tokenizer?, prefix?, weights? }")
        }
        if let unknown = index.keys.sorted().first(where: { !KnownKeys.textIndex.contains($0) }) {
            throw fail("unknown key \"\(unknown)\". Allowed: \(KnownKeys.textIndex.joined(separator: ", "))")
        }
        guard let list = index["fields"]?.array, !list.isEmpty else {
            throw fail("fields must be a non-empty list of field names")
        }
        var covered: [String] = []
        for item in list {
            guard let field = item.string, !field.isEmpty else { throw fail("fields must be a non-empty list of field names") }
            if covered.contains(field) { throw fail("fields names \"\(field)\" twice") }
            covered.append(field)
            if field == "id" { throw fail("fields names \"id\": the record's id is not text a text index covers") }
            guard let declared = fields[field] else { throw fail("fields names \"\(field)\", which the model does not declare") }
            if declared.cleared { throw fail("fields names \"\(field)\", which the model clears: no read answers it, so no index covers it") }
            if declared.type != .string {
                throw fail("fields names \"\(field)\", a \(declared.type.rawValue) field: a text index covers string fields")
            }
        }
        if let on = index["on"], !["server", "device", "both"].contains(on.string ?? "") {
            throw fail("on must be one of server, device, both")
        }
        if let tokenizer = index["tokenizer"], !["unicode61", "porter"].contains(tokenizer.string ?? "") {
            throw fail("tokenizer must be one of unicode61, porter")
        }
        if let prefix = index["prefix"] {
            let lengths = prefix.array?.map { $0.int }
            guard let lengths, lengths.count <= 8, lengths.allSatisfy({ ($0 ?? 0) >= 1 && ($0 ?? 0) <= 32 }) else {
                throw fail("prefix must be at most 8 integers from 1 to 32")
            }
        }
        if let weights = index["weights"] {
            guard let byField = weights.table else { throw fail("weights must be an object of field: weight") }
            for field in byField.keys.sorted() {
                guard covered.contains(field) else {
                    throw fail("weights.\(field) names a field the index does not cover: \(covered.joined(separator: ", "))")
                }
                let weight = byField[field]?.double ?? byField[field]?.int.map(Double.init)
                guard let weight, weight.isFinite, weight > 0 else { throw fail("weights.\(field) must be a positive number") }
            }
        }
    }

    /// The #3719 rule over the parsed shapes: the first unique constraint on
    /// a stringset field, as the sentence `PrimitiveSchema
    /// .uniqueStringsetViolation` (and js-bao) answers, or `nil`. Same order:
    /// the field form over fields sorted by name, then compound constraints
    /// sorted by name, each by its first stringset member.
    static func uniqueStringsetViolation(
        modelName: String,
        fields: [String: ParsedField],
        constraints: [ParsedUniqueConstraint]
    ) -> String? {
        let reason = "A unique constraint applies to scalar fields only."
        for (fieldName, field) in fields.sorted(by: { $0.key < $1.key })
        where field.unique && field.type == .stringset {
            return "Model \"\(modelName)\": field \"\(fieldName)\" is a stringset and cannot be unique. \(reason)"
        }
        for c in constraints.sorted(by: { $0.name < $1.name }) {
            guard let field = c.fields.first(where: { fields[$0]?.type == .stringset }) else {
                continue
            }
            return "Model \"\(modelName)\": unique constraint \"\(c.name)\" names the stringset field \"\(field)\", which cannot be unique. \(reason)"
        }
        return nil
    }

    private static func resolveSwiftName(
        modelName: String,
        table: TOMLTable,
        suffix: String
    ) throws -> String {
        // Language-agnostic per-model override:
        //   [models.<name>]
        //   class_name = "TaskRecord"
        // Mirrors js-bao's `class_name` (parsed by tomlLoader.ts), so
        // the same TOML serves both runtimes — no swift-specific keys.
        if let value = table["class_name"] {
            guard let s = value.string, !s.isEmpty else {
                throw CodegenError.invalidClassName(
                    model: modelName,
                    reason: "must be a non-empty string"
                )
            }
            // Reject anything that isn't a valid Swift identifier
            // up front — otherwise a value like "My Record" would
            // emit `struct My Record: PrimitiveModel`, and the
            // Swift compile error would point at the generated
            // file rather than the TOML.
            let validIdentifier = s.range(
                of: "^[A-Za-z_][A-Za-z0-9_]*$",
                options: .regularExpression
            ) != nil
            guard validIdentifier else {
                throw CodegenError.invalidClassName(
                    model: modelName,
                    reason: "'\(s)' is not a valid Swift identifier (must match [A-Za-z_][A-Za-z0-9_]*)"
                )
            }
            // Reserved Swift keywords would parse correctly as a
            // type name only if backtick-escaped, but the emitter
            // doesn't escape struct names — so `class_name = "let"`
            // would emit `struct let: PrimitiveModel { ... }` and
            // Swift would reject it at compile time, pointing at
            // the generated file. Catch it here so the error
            // surfaces from the codegen tool naming the offending
            // TOML model instead.
            guard !Naming.swiftKeywords.contains(s) else {
                throw CodegenError.invalidClassName(
                    model: modelName,
                    reason: "'\(s)' is a reserved Swift keyword and cannot be used as a type name"
                )
            }
            return s
        }
        return Naming.pascalCase(modelName) + suffix
    }

    // MARK: - Source-order recovery

    /// Reorder `fields` to match the order they appear in `source` for
    /// the given `model`. Field names not found in the source scan
    /// (inline-table form, dotted-key form, anything the regex misses)
    /// keep the parser's original ordering and are appended at the
    /// end — so the worst case degrades to today's alphabetical
    /// behavior, never to a missing field.
    private static func reorderBySource(
        fields: [String],
        model: String,
        source: String
    ) -> [String] {
        let known = Set(fields)
        let sourceOrder = scanFieldHeaders(model: model, source: source)
            .filter { known.contains($0) }
        if sourceOrder.isEmpty { return fields }
        var seen = Set(sourceOrder)
        var out = sourceOrder
        for f in fields where !seen.contains(f) {
            out.append(f)
            seen.insert(f)
        }
        return out
    }

    /// Match `[models.<model>.fields.<field>]` headers in the raw TOML
    /// in source order. Accepts bare or quoted keys for both segments
    /// (TOML requires quoting non-ASCII keys; bare keys are
    /// `[A-Za-z0-9_-]+`).
    private static func scanFieldHeaders(model: String, source: String) -> [String] {
        let bareModel = NSRegularExpression.escapedPattern(for: model)
        let modelAlt = "(?:\(bareModel)|\"\(bareModel)\")"
        // Field name in the captured group: bare token OR quoted (any
        // chars except `"`). Strip the quotes after the match.
        let pattern =
            #"\[\s*models\s*\.\s*"# + modelAlt +
            #"\s*\.\s*fields\s*\.\s*([A-Za-z0-9_\-]+|"[^"]*")\s*\]"#
        guard let re = try? NSRegularExpression(pattern: pattern, options: []) else { return [] }
        let ns = source as NSString
        let matches = re.matches(in: source, range: NSRange(location: 0, length: ns.length))
        var seen = Set<String>()
        var out: [String] = []
        for m in matches where m.numberOfRanges > 1 {
            let r = m.range(at: 1)
            if r.location == NSNotFound { continue }
            var name = ns.substring(with: r)
            if name.hasPrefix("\""), name.hasSuffix("\""), name.count >= 2 {
                name = String(name.dropFirst().dropLast())
            }
            if !seen.contains(name) {
                seen.insert(name)
                out.append(name)
            }
        }
        return out
    }

    // MARK: - Fields

    /// Why a field name is reserved, or `nil` when a model may declare it —
    /// js-bao's `checkReservedFieldName`, sentence for sentence: `id` is
    /// allowed, `type` maps to the internal `_type` column, a leading `_` is
    /// internal, and a name in `ReservedFieldNames` (generated from js-bao's
    /// list) breaks a generated model on the JavaScript or the Swift client.
    static func reservedFieldProblem(_ name: String) -> String? {
        if name == "id" { return nil }
        if name == "type" { return "Field 'type' is reserved (maps to internal _type column in queries)" }
        if name.hasPrefix("_") { return "Field '\(name)' is reserved (fields starting with '_' are internal)" }
        if let reason = ReservedFieldNames.reasons[name] { return "Field '\(name)' is reserved (\(reason))" }
        return nil
    }

    private static func buildFields(
        modelName: String,
        table: TOMLTable,
        strict: Bool,
        rejectReservedFieldNames: Bool,
        vectors: Bool
    ) throws -> ([String], [String: ParsedField]) {
        guard let fieldsTable = table["fields"]?.table else { return ([], [:]) }
        var order: [String] = []
        var out: [String: ParsedField] = [:]
        for fieldName in fieldsTable.keys {
            guard let field = fieldsTable[fieldName]?.table else { continue }
            out[fieldName] = try buildField(
                modelName: modelName, fieldName: fieldName,
                table: field, strict: strict,
                rejectReservedFieldNames: rejectReservedFieldNames, vectors: vectors
            )
            order.append(fieldName)
        }
        try checkStoredNames(modelName: modelName, order: order, fields: out)
        return (order, out)
    }

    private static func buildField(
        modelName: String,
        fieldName: String,
        table: TOMLTable,
        strict: Bool,
        rejectReservedFieldNames: Bool,
        vectors: Bool
    ) throws -> ParsedField {
        // js-bao refuses a reserved name before it parses the field's
        // options, so a reserved field with no `type` names the reserved
        // name, not the missing type.
        if rejectReservedFieldNames, let problem = reservedFieldProblem(fieldName) {
            throw CodegenError.reservedFieldName(
                message: "[models.\(modelName).fields.\(fieldName)]: \(problem)"
            )
        }
        // js-bao validates the field type FIRST (before the unknown-key
        // sweep) — match that order so the error a malformed field
        // surfaces is identical across runtimes.
        guard let typeLiteral = table["type"]?.string else {
            throw CodegenError.missingFieldType(model: modelName, field: fieldName)
        }
        guard let type = ParsedFieldType(rawValue: typeLiteral) else {
            throw CodegenError.unknownFieldType(
                model: modelName, field: fieldName, typeName: typeLiteral
            )
        }
        try checkUnknownKeys(
            table, allowed: KnownKeys.field,
            context: "Model `\(modelName)` field `\(fieldName)`",
            strict: strict
        )
        if type == .vector && !vectors {
            throw CodegenError.vectorFieldOutsideDb3Type(model: modelName, field: fieldName)
        }
        if type == .geo && !vectors {
            throw CodegenError.geoFieldOutsideDb3Type(model: modelName, field: fieldName)
        }
        if let reason = vectorFieldProblem(table, type: typeLiteral) {
            throw CodegenError.invalidVectorField(model: modelName, field: fieldName, reason: reason)
        }
        if let reason = geoFieldProblem(table, type: type) {
            throw CodegenError.invalidGeoField(model: modelName, field: fieldName, reason: reason)
        }
        // `storedAs`, strict or not, as js-bao's loader judges it.
        let storedAs = try storedAsOf(table, modelName: modelName, fieldName: fieldName)
        // `enforce_enum` takes `true` or `false`, strict or not, as js-bao's loader judges it (#5897).
        // It changes nothing the codegen emits: the room enforces it.
        if let flag = table["enforce_enum"], flag.bool == nil {
            throw CodegenError.invalidEnforceEnum(model: modelName, field: fieldName)
        }
        // `triggerBefore` takes `true` or `false`, strict or not, as js-bao's loader judges it (#6674).
        // It changes nothing the codegen emits: the room reads it.
        if let flag = table["triggerBefore"], flag.bool == nil {
            throw CodegenError.invalidTriggerBefore(model: modelName, field: fieldName)
        }
        let autoStamp = try decodeAutoStamp(
            table["auto_stamp"], modelName: modelName, fieldName: fieldName
        )
        let enumValues = try decodeEnum(
            table["enum"], fieldType: type,
            modelName: modelName, fieldName: fieldName
        )
        return ParsedField(
            type: type,
            indexed: table["indexed"]?.bool ?? false,
            unique: table["unique"]?.bool ?? false,
            required: table["required"]?.bool ?? false,
            autoAssign: table["auto_assign"]?.bool ?? false,
            maxLength: table["max_length"]?.int,
            maxCount: table["max_count"]?.int,
            defaultLiteral: decodeDefault(table["default"]),
            enumValues: enumValues,
            autoStamp: autoStamp,
            stringSetDefault: type == .stringset ? decodeStringSetDefault(table["default"]) : nil,
            dims: type == .vector ? table["dims"]?.int : nil,
            element: type == .vector ? table["element"]?.string : nil,
            deprecated: table["deprecated"]?.bool ?? false,
            cleared: table["cleared"]?.bool ?? false,
            storedAs: storedAs
        )
    }

    /// A field's `storedAs`: js-bao's `storedAsOf`, sentence for sentence. A
    /// non-empty identifier that is not reserved and not `id`, never on the
    /// `id` field; equal to the field's own key, it means nothing (`nil`).
    private static func storedAsOf(_ table: TOMLTable, modelName: String, fieldName: String) throws -> String? {
        guard let raw = table["storedAs"] else { return nil }
        let context = "[models.\(modelName).fields.\(fieldName)]"
        guard let value = raw.string, !value.isEmpty else {
            throw CodegenError.invalidStoredAs(message: "\(context): storedAs must be a non-empty string naming the field's stored name")
        }
        if fieldName == "id" {
            throw CodegenError.invalidStoredAs(message: "\(context): storedAs cannot be set on the id field")
        }
        if value == "id" {
            throw CodegenError.invalidStoredAs(message: "\(context): storedAs \"id\" names the record's id; a field's stored name is never id")
        }
        if let reserved = reservedFieldProblem(value) {
            throw CodegenError.invalidStoredAs(message: "\(context): storedAs \(jsonQuoted(value)) is reserved: \(reserved)")
        }
        if value.range(of: "^[A-Za-z][A-Za-z0-9_]*$", options: .regularExpression) == nil {
            throw CodegenError.invalidStoredAs(message: "\(context): storedAs \(jsonQuoted(value)) is not an identifier (a letter, then letters, digits or _)")
        }
        return value == fieldName ? nil : value
    }

    /// A model's stored names, as js-bao's `storedNamesProblem` judges them:
    /// two fields never share one, and a field's `storedAs` never names
    /// another declared field's key.
    private static func checkStoredNames(modelName: String, order: [String], fields: [String: ParsedField]) throws {
        var storedBy: [String: String] = [:]
        for field in order {
            guard let stored = fields[field]?.storedAs else { continue }
            let context = "[models.\(modelName).fields.\(field)]"
            if fields[stored] != nil {
                throw CodegenError.invalidStoredAs(message: "\(context): storedAs \(jsonQuoted(stored)) is the key of another declared field; a stored name belongs to one field")
            }
            if let other = storedBy[stored] {
                throw CodegenError.invalidStoredAs(message: "\(context): storedAs \(jsonQuoted(stored)) is also the stored name of \(other); a stored name belongs to one field")
            }
            storedBy[stored] = field
        }
    }

    /// `value` as `JSON.stringify` writes a string.
    private static func jsonQuoted(_ value: String) -> String {
        guard let data = try? JSONEncoder().encode(value), let text = String(data: data, encoding: .utf8) else { return "\"\(value)\"" }
        return text.replacingOccurrences(of: "\\/", with: "/")
    }

    /// The element types a vector field may declare (#5225).
    static let vectorElements = ["f32", "f16", "i8"]

    /// What is wrong with a field table's vector options, or `nil`: the rule
    /// `JsBaoClient.TomlSchemaLoader` and js-bao's `vectorFieldProblem` apply.
    private static func vectorFieldProblem(_ table: TOMLTable, type: String) -> String? {
        guard type == "vector" else {
            for key in ["dims", "element"] where table[key] != nil {
                return "`\(key)` applies to a vector field only, not a \"\(type)\" field"
            }
            return nil
        }
        guard let dims = table["dims"]?.int, dims >= 1 else {
            return "a vector field needs `dims`, an integer of at least 1"
        }
        guard let element = table["element"]?.string, vectorElements.contains(element) else {
            return "a vector field needs `element`, one of \(vectorElements.joined(separator: ", "))"
        }
        for key in ["indexed", "unique", "default", "enum", "auto_assign", "auto_stamp", "max_length", "max_count"] {
            guard let value = table[key] else { continue }
            // A flag set `false` is no option; `default = false` would write `false` into the vector.
            if ["indexed", "unique", "auto_assign"].contains(key), value.bool == false { continue }
            return "`\(key)` does not apply to a vector field"
        }
        return nil
    }

    /// What is wrong with a geo field's options, or `nil` (#6583): the rule
    /// `JsBaoClient.TomlSchemaLoader` and js-bao's `geoFieldProblem` apply. A
    /// geo field takes `required`, `deprecated`, `cleared` and `storedAs`; a
    /// flag set `false` is no option.
    private static func geoFieldProblem(_ table: TOMLTable, type: ParsedFieldType) -> String? {
        guard type == .geo else { return nil }
        let notOnAPoint: [(key: String, flag: Bool)] = [
            ("indexed", true), ("unique", true), ("default", false), ("enum", false), ("enforce_enum", true),
            ("auto_assign", true), ("auto_stamp", false), ("max_length", false), ("max_count", false),
            ("dims", false), ("element", false),
        ]
        for (key, flag) in notOnAPoint {
            guard let value = table[key] else { continue }
            if flag, value.bool == false { continue }
            return "`\(key)` does not apply to a geo field"
        }
        return nil
    }

    /// Parse `auto_stamp = "create" | "update" | "both"`. Fail-fast on any
    /// other value — mirrors js-bao `tomlLoader.ts` (`VALID_AUTO_STAMP_VALUES`),
    /// so a value the JS codegen rejects is rejected here too rather than
    /// silently dropped.
    private static func decodeAutoStamp(
        _ value: TOMLValue?,
        modelName: String,
        fieldName: String
    ) throws -> ParsedAutoStamp? {
        guard let value else { return nil }
        guard let s = value.string, let stamp = ParsedAutoStamp(rawValue: s) else {
            throw CodegenError.invalidAutoStamp(
                model: modelName,
                field: fieldName,
                value: value.string ?? String(describing: value)
            )
        }
        return stamp
    }

    /// Parse `enum = ["a","b","c"]`. Validated unconditionally and
    /// fail-fast — a malformed `enum` must NOT silently fall back to a bare
    /// `String`, because the author's intent was an exhaustive value set.
    /// Mirrors js-bao `tomlLoader.ts` `parseFieldOptions` (#843): only valid
    /// on a `string` field, non-empty, all values strings. Source order is
    /// preserved.
    private static func decodeEnum(
        _ value: TOMLValue?,
        fieldType: ParsedFieldType,
        modelName: String,
        fieldName: String
    ) throws -> [String]? {
        guard let value else { return nil }
        guard fieldType == .string else {
            throw CodegenError.enumOnNonStringField(
                model: modelName, field: fieldName, typeName: fieldType.rawValue
            )
        }
        guard let arr = value.array else {
            throw CodegenError.malformedEnum(
                model: modelName, field: fieldName,
                reason: "must be a non-empty array of strings"
            )
        }
        guard arr.count > 0 else {
            throw CodegenError.malformedEnum(
                model: modelName, field: fieldName,
                reason: "must be a non-empty array of strings"
            )
        }
        var out: [String] = []
        for i in 0..<arr.count {
            guard let s = arr[i].string else {
                throw CodegenError.malformedEnum(
                    model: modelName, field: fieldName,
                    reason: "values must all be strings"
                )
            }
            out.append(s)
        }
        return out
    }

    /// A string set's `default` members, when the default is an array of
    /// strings; `nil` otherwise, so the field reads as stored.
    private static func decodeStringSetDefault(_ value: TOMLValue?) -> [String]? {
        guard let arr = value?.array else { return nil }
        var out: [String] = []
        for i in 0..<arr.count {
            guard let s = arr[i].string else { return nil }
            out.append(s)
        }
        return out
    }

    private static func decodeDefault(_ value: TOMLValue?) -> ParsedDefault? {
        guard let value else { return nil }
        if let s = value.string { return .string(s) }
        if let b = value.bool   { return .boolean(b) }
        if let i = value.int    { return .integer(Int64(i)) }
        if let d = value.double { return .number(d) }
        return nil
    }

    // MARK: - Compound unique constraints

    private static func buildUniqueConstraints(
        modelName: String,
        table: TOMLTable,
        fieldNames: Set<String>,
        strict: Bool,
        clearedNames: Set<String> = []
    ) throws -> [ParsedUniqueConstraint] {
        guard let arr = table["unique_constraints"]?.array else { return [] }
        var out: [ParsedUniqueConstraint] = []
        for idx in 0..<arr.count {
            guard let entry = arr[idx].table else { continue }
            try checkUnknownKeys(
                entry, allowed: KnownKeys.uniqueConstraint,
                context: "Model `\(modelName)` unique_constraints[\(idx)]",
                strict: strict
            )
            guard let name = entry["name"]?.string else {
                throw CodegenError.malformedUniqueConstraint(
                    model: modelName, index: idx, reason: "missing `name`"
                )
            }
            guard let fieldsArr = entry["fields"]?.array else {
                throw CodegenError.malformedUniqueConstraint(
                    model: modelName, index: idx, reason: "missing `fields`"
                )
            }
            var fields: [String] = []
            for i in 0..<fieldsArr.count {
                guard let s = fieldsArr[i].string else {
                    throw CodegenError.malformedUniqueConstraint(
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
                throw CodegenError.uniqueConstraintUnknownField(
                    model: modelName, constraint: name, field: f
                )
            }
            out.append(ParsedUniqueConstraint(name: name, fields: fields))
        }
        return out
    }

    // MARK: - Relationships

    private static func buildRelationships(
        modelName: String,
        relsTable: TOMLTable,
        knownModels: Set<String>,
        strict: Bool
    ) throws -> [(name: String, descriptor: ParsedRelationship)] {
        var out: [(String, ParsedRelationship)] = []
        for relName in relsTable.keys {
            guard let rel = relsTable[relName]?.table else { continue }
            out.append((
                relName,
                try buildRelationship(
                    modelName: modelName,
                    relName: relName,
                    table: rel,
                    knownModels: knownModels,
                    strict: strict
                )
            ))
        }
        return out
    }

    private static func buildRelationship(
        modelName: String,
        relName: String,
        table: TOMLTable,
        knownModels: Set<String>,
        strict: Bool
    ) throws -> ParsedRelationship {
        try checkUnknownKeys(
            table, allowed: KnownKeys.relationship,
            context: "Model `\(modelName)` relationship `\(relName)`",
            strict: strict
        )
        guard let typeLiteral = table["type"]?.string else {
            throw CodegenError.missingRelationshipType(model: modelName, relationship: relName)
        }
        let allowed: Set<String> = ["refersTo", "hasMany", "hasManyThrough"]
        guard allowed.contains(typeLiteral) else {
            throw CodegenError.unknownRelationshipType(
                model: modelName, relationship: relName, typeName: typeLiteral
            )
        }
        guard let target = table["model"]?.string else {
            throw CodegenError.missingRelationshipModel(model: modelName, relationship: relName)
        }
        guard knownModels.contains(target) else {
            throw CodegenError.unknownRelatedModel(
                model: modelName, relationship: relName, target: target
            )
        }

        var props: [(String, String)] = [
            ("type", typeLiteral),
            ("model", target),
        ]

        switch typeLiteral {
        case "refersTo":
            if let s = table["related_id_field"]?.string {
                props.append(("relatedIdField", s))
            }
        case "hasMany":
            if let s = table["related_id_field"]?.string {
                props.append(("relatedIdField", s))
            }
            if let s = table["order_by_field"]?.string {
                props.append(("orderByField", s))
            }
            if let s = table["order_direction"]?.string {
                props.append(("orderDirection", s))
            }
        case "hasManyThrough":
            guard let joinModel = table["join_model"]?.string else {
                throw CodegenError.missingJoinModel(model: modelName, relationship: relName)
            }
            guard knownModels.contains(joinModel) else {
                throw CodegenError.unknownJoinModel(
                    model: modelName, relationship: relName, joinModel: joinModel
                )
            }
            props.append(("joinModel", joinModel))
            if let s = table["join_model_local_field"]?.string {
                props.append(("joinModelLocalField", s))
            }
            if let s = table["join_model_related_field"]?.string {
                props.append(("joinModelRelatedField", s))
            }
            if let s = table["join_model_order_by_field"]?.string {
                props.append(("joinModelOrderByField", s))
            }
            if let s = table["join_model_order_direction"]?.string {
                props.append(("joinModelOrderDirection", s))
            }
        default:
            break
        }

        return ParsedRelationship(rawType: typeLiteral, properties: props)
    }
}

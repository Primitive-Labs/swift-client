import Foundation

struct EmitOptions {
    /// Access level applied to the generated struct, its members, and
    /// init signatures. Default is `public` so that app code can write
    /// `public extension TodoItem { ... }` (the shape the agent guide
    /// shows) without hitting the "public modifier cannot be used in
    /// extensions that declare members on an internal type" diagnostic.
    /// Override to `"internal"` for embedded-in-module use.
    var accessLevel: String = "public"

    /// The module that exports `PrimitiveModel`, `PrimitiveSchema`,
    /// `PrimitiveValue`, etc. Almost always `JsBaoClient`.
    var moduleImport: String = "JsBaoClient"

    /// Source file path written into the generated header comment so
    /// readers can find the TOML quickly. Pass an empty string to omit.
    var sourcePath: String = "schema.toml"

    /// Map from TOML model name → resolved Swift type name, across every
    /// model in the schema. Relationship accessors use it to name their
    /// typed return types (`task` → `TaskRecord?`). Empty for a single
    /// model with no relationships; the emitter falls back to the
    /// default-suffix rule for any name it can't find (so an emit driven
    /// straight off one `ParsedSchema` still produces something sane).
    var swiftNamesByModel: [String: String] = [:]
}

/// Emit one Swift source file per `ParsedSchema`. The generator never
/// loads or executes Swift — it's a string-template pass — so the build
/// tool plugin doesn't need a Swift toolchain beyond what's already
/// running the compile step.
struct SwiftEmitter {
    let options: EmitOptions

    init(options: EmitOptions) {
        self.options = options
    }

    func emit(schema: ParsedSchema) -> String {
        var src = ""
        src += header(schema: schema)
        src += "import Foundation\n"
        src += "import \(options.moduleImport)\n\n"
        src += structDecl(schema: schema)
        src += "\n"
        src += crossDocumentFacade(schema: schema)
        return src
    }

    // MARK: - Model facade (the one app-facing API per model)

    /// Emit the `Model.*` facade — the single app-facing surface for a
    /// model, mirroring the JS client's one-class design. Reads are statics
    /// that span every open document by default (scope with
    /// `options.documents`); writes are instance `save(in:)` / `delete(in:)`
    /// targeting one document (matching JS's instance writes). All delegate
    /// to the configured default
    /// `JsBaoClient`'s shared store (`JsBaoClient.configureDefault`). The
    /// per-doc / cross-doc plumbing (`TypedModel`, `MultiDocModel`) stays
    /// internal — app code only ever uses this facade.
    private func crossDocumentFacade(schema: ParsedSchema) -> String {
        let typeName = schema.swiftName
        let access = options.accessLevel
        // A model with a JSON field saves its values encoded and validated (#5899).
        let valuesCall = hasJSONFields(schema) ? "try _validatedPrimitiveValues()" : "primitiveValues()"
        var out = ""
        out += "/// The app-facing API for `\(typeName)` — one model, like the JS client.\n"
        out += "/// Reads span every open document by default (scope to specific docs with\n"
        out += "/// `options: QueryOptions(documents: [docId])`); `save(in:)` / `delete(in:)`\n"
        out += "/// target one document and throw if it isn't open. Backed by the configured\n"
        out += "/// default `JsBaoClient` (see `JsBaoClient.configureDefault`).\n"
        out += "\(access) extension \(typeName) {\n"
        out += "    // MARK: Reads (cross-document by default)\n\n"
        out += "    /// Query across all open documents. Rows that fail to decode (schema\n"
        out += "    /// drift) are skipped — but never silently: each one is logged with\n"
        out += "    /// the row id and the unreadable field(s) and reported to\n"
        out += "    /// `PrimitiveRowDecoder.onDecodeFailure`. Scope to one/some docs via\n"
        out += "    /// `options.documents`.\n"
        out += "    static func query(_ filter: DocumentFilter? = nil, options: QueryOptions? = nil) throws -> [\(typeName)] {\n"
        out += "        let rows = try JsBaoClient.requireDefault()\n"
        out += "            .codegen.query(primitiveSchema, filter: filter, options: options)\n"
        out += "        return PrimitiveRowDecoder.decodeAll(rows, as: \(typeName).self)\n"
        out += "    }\n\n"
        out += "    /// Query across all open documents and batch-prefetch related\n"
        out += "    /// records into each row's `related` bag. Mirrors JS\n"
        out += "    /// `BaseModel.query(filter, { include })`.\n"
        out += "    static func query(_ filter: DocumentFilter? = nil, options: QueryOptions? = nil, include: [Include]) throws -> [\(typeName)] {\n"
        out += "        let rows = try JsBaoClient.requireDefault()\n"
        out += "            .codegen.query(primitiveSchema, filter: filter, options: options, include: include)\n"
        out += "        return PrimitiveRowDecoder.decodeAll(rows, as: \(typeName).self)\n"
        out += "    }\n\n"
        out += "    /// Paginated query across all open documents. Returns the page's\n"
        out += "    /// rows plus `nextCursor`/`prevCursor`/`hasMore` — round-trip\n"
        out += "    /// `nextCursor` via `options.cursor` to page. Mirrors JS\n"
        out += "    /// `BaseModel.query()`'s `{ data, nextCursor, hasMore }` shape.\n"
        out += "    static func queryPaged(_ filter: DocumentFilter? = nil, options: QueryOptions? = nil) throws -> PagedQueryResult<\(typeName)> {\n"
        out += "        let page = try JsBaoClient.requireDefault()\n"
        out += "            .codegen.queryPaged(primitiveSchema, filter: filter, options: options)\n"
        out += "        return PagedQueryResult(\n"
        out += "            data: PrimitiveRowDecoder.decodeAll(page.data, as: \(typeName).self),\n"
        out += "            nextCursor: page.nextCursor,\n"
        out += "            prevCursor: page.prevCursor,\n"
        out += "            hasMore: page.hasMore,\n"
        out += "            drift: page.drift\n"
        out += "        )\n"
        out += "    }\n\n"
        out += "    /// Paginated query with query-time relationship includes.\n"
        out += "    static func queryPaged(_ filter: DocumentFilter? = nil, options: QueryOptions? = nil, include: [Include]) throws -> PagedQueryResult<\(typeName)> {\n"
        out += "        let page = try JsBaoClient.requireDefault()\n"
        out += "            .codegen.queryPaged(primitiveSchema, filter: filter, options: options, include: include)\n"
        out += "        return PagedQueryResult(\n"
        out += "            data: PrimitiveRowDecoder.decodeAll(page.data, as: \(typeName).self),\n"
        out += "            nextCursor: page.nextCursor,\n"
        out += "            prevCursor: page.prevCursor,\n"
        out += "            hasMore: page.hasMore,\n"
        out += "            drift: page.drift\n"
        out += "        )\n"
        out += "    }\n\n"
        out += "    /// Count across all open documents. `options.maxDrift` refuses a\n"
        out += "    /// db3's count `DB3_DRIFT_EXCEEDED` as a page is.\n"
        out += "    static func count(_ filter: DocumentFilter? = nil, options: QueryOptions? = nil) throws -> Int {\n"
        out += "        try JsBaoClient.requireDefault().codegen.count(primitiveSchema, filter: filter, options: options)\n"
        out += "    }\n\n"
        out += "    /// Every record across all open documents. Synchronous like the\n"
        out += "    /// rest of the facade reads (#1156) — the shared store never\n"
        out += "    /// suspends. Throws `PrimitiveDecodeError` if any stored row no\n"
        out += "    /// longer decodes as `\(typeName)` — JS `findAll` never drops rows,\n"
        out += "    /// so schema drift surfaces loudly instead of silently shrinking\n"
        out += "    /// the result.\n"
        out += "    static func findAll() throws -> [\(typeName)] {\n"
        out += "        try JsBaoClient.requireDefault()\n"
        out += "            .codegen.query(primitiveSchema, filter: nil, options: nil)\n"
        out += "            .map { row in\n"
        out += "                guard let decoded = \(typeName)(row: row) else {\n"
        out += "                    throw PrimitiveDecodeError(modelName: modelName, row: row, schema: primitiveSchema)\n"
        out += "                }\n"
        out += "                return decoded\n"
        out += "            }\n"
        out += "    }\n\n"
        out += "    /// First record with `id` across all open documents; `nil` only when\n"
        out += "    /// no open document has it. Synchronous like the rest of the facade\n"
        out += "    /// reads (#1156) — the shared store never suspends. Throws\n"
        out += "    /// `PrimitiveDecodeError` when the row exists but no longer decodes\n"
        out += "    /// as `\(typeName)` — distinct from the `nil` not-found case.\n"
        out += "    static func find(_ id: String) throws -> \(typeName)? {\n"
        out += "        guard let row = JsBaoClient.requireDefault().codegen.find(primitiveSchema, id: id) else {\n"
        out += "            return nil\n"
        out += "        }\n"
        out += "        guard let decoded = \(typeName)(row: row) else {\n"
        out += "            throw PrimitiveDecodeError(modelName: modelName, row: row, schema: primitiveSchema)\n"
        out += "        }\n"
        out += "        return decoded\n"
        out += "    }\n\n"
        out += "    /// First record matching a unique `constraint` and `value`,\n"
        out += "    /// across all open documents, or `nil`. First-match-wins in\n"
        out += "    /// document connect order (uniqueness is per-document, so the\n"
        out += "    /// same value may exist in more than one open doc). Mirrors the\n"
        out += "    /// JS client's `Model.findByUnique(constraintName, value)`.\n"
        out += "    static func findByUnique(_ constraint: String, _ value: PrimitiveValue) throws -> \(typeName)? {\n"
        out += "        let row = try JsBaoClient.requireDefault()\n"
        out += "            .codegen.findByUnique(primitiveSchema, constraint: constraint, value: value)\n"
        out += "        return PrimitiveRowDecoder.decodeOne(row, as: \(typeName).self)\n"
        out += "    }\n\n"
        out += "    /// The first record matching `filter` across all open documents,\n"
        out += "    /// or `nil`. Equivalent to `query(filter, options).first` — mirrors\n"
        out += "    /// the JS client's `Model.queryOne(filter, options)`.\n"
        out += "    static func queryOne(_ filter: DocumentFilter? = nil, options: QueryOptions? = nil) throws -> \(typeName)? {\n"
        out += "        let row = try JsBaoClient.requireDefault()\n"
        out += "            .codegen.queryOne(primitiveSchema, filter: filter, options: options)\n"
        out += "        return PrimitiveRowDecoder.decodeOne(row, as: \(typeName).self)\n"
        out += "    }\n\n"
        out += "    /// The first record matching `filter` with query-time relationship\n"
        out += "    /// includes attached under `related`, or `nil`. Equivalent to\n"
        out += "    /// `query(filter, options, include:).first` — mirrors the JS client's\n"
        out += "    /// `Model.queryOne(filter, { include })`.\n"
        out += "    static func queryOne(_ filter: DocumentFilter? = nil, options: QueryOptions? = nil, include: [Include]) throws -> \(typeName)? {\n"
        out += "        let row = try JsBaoClient.requireDefault()\n"
        out += "            .codegen.queryOne(primitiveSchema, filter: filter, options: options, include: include)\n"
        out += "        return PrimitiveRowDecoder.decodeOne(row, as: \(typeName).self)\n"
        out += "    }\n\n"
        out += "    /// Fire `callback` after any add/update/delete in any open document's\n"
        out += "    /// copy of this model (local or remote). Returns an unsubscribe closure.\n"
        out += "    ///\n"
        out += "    /// The callback is `@Sendable` (#1992): it runs on whichever thread\n"
        out += "    /// committed the change — a local writer's thread, or the\n"
        out += "    /// observer-drain queue — so state it captures must be safe to touch\n"
        out += "    /// from either.\n"
        out += "    @discardableResult\n"
        out += "    static func subscribe(_ callback: @escaping @Sendable () -> Void) -> @Sendable () -> Void {\n"
        out += "        JsBaoClient.requireDefault().codegen.subscribe(primitiveSchema, callback)\n"
        out += "    }\n\n"
        out += "    /// Aggregate (group / count / sum / avg / …) across all open documents.\n"
        out += "    static func aggregate(_ options: AggregateOptions) throws -> [[String: JSONValue]] {\n"
        out += "        try JsBaoClient.requireDefault().codegen.aggregate(primitiveSchema, options: options)\n"
        out += "    }\n\n"
        out += "    // MARK: Writes (target one document; throw if it isn't open)\n\n"
        out += "    /// Persist this record to document `documentId` — inserts it if it\n"
        out += "    /// doesn't exist yet, updates it in place if it does. One call for\n"
        out += "    /// both, matching the JS client's `save()`. Throws if the doc isn't\n"
        out += "    /// open.\n"
        out += "    ///\n"
        out += "    /// Updating writes only the fields assigned since this value was\n"
        out += "    /// read (`_changedFields`), so two devices editing different fields\n"
        out += "    /// of the same record merge instead of clobbering. Inserting writes\n"
        out += "    /// every field.\n"
        out += "    ///\n"
        out += "    /// Returns the record AS SAVED, re-read from the document with no\n"
        out += "    /// pending changes left — so a field this save didn't write carries\n"
        out += "    /// whatever another device put there, and an insert's schema\n"
        out += "    /// defaults and `auto_stamp` values are filled in. Assign it back\n"
        out += "    /// (`task = try task.save(in: doc)`) when you keep using the value\n"
        out += "    /// after the save; `self` itself still holds the values you had.\n"
        out += "    @discardableResult\n"
        out += "    func save(in documentId: String) throws -> \(typeName) {\n"
        out += "        let record = try JsBaoClient.requireDefault().codegen.save(Self.primitiveSchema, id: id, values: \(valuesCall), in: documentId, changedFields: _changedFields)\n"
        out += "        guard var saved = \(typeName)(record: record) else {\n"
        out += "            var fallback = self\n"
        out += "            fallback.discardChanges()\n"
        out += "            return fallback\n"
        out += "        }\n"
        out += "        // Carried over, not persisted: query-time includes and the\n"
        out += "        // caller-pinned-id flag have no representation in the stored\n"
        out += "        // record, and this path never changes the record's id.\n"
        out += "        saved.related = related\n"
        out += "        saved._explicitId = _explicitId\n"
        out += "        return saved\n"
        out += "    }\n\n"
        out += "    /// Insert-or-update this record in `documentId`, matched by the\n"
        out += "    /// single-field unique constraint on `upsertOn` rather than `id` —\n"
        out += "    /// if a record already holds this row's `upsertOn` value, that\n"
        out += "    /// record is merged into (and keeps its id); otherwise a new\n"
        out += "    /// record is inserted. Mirrors the JS client's\n"
        out += "    /// `save({ upsertOn: field })`. Throws if the doc isn't open, if\n"
        out += "    /// `upsertOn` has no single-field unique constraint, or if the\n"
        out += "    /// `upsertOn` value is absent/empty.\n"
        out += "    ///\n"
        out += "    /// Returns the RESOLVED record: on the merge path its `id` is the\n"
        out += "    /// EXISTING record's id (JS reassigns `this.id = existingId`) and\n"
        out += "    /// its fields reflect the merged state, NOT necessarily `self`.\n"
        out += "    @discardableResult\n"
        out += "    func save(in documentId: String, upsertOn: String) throws -> \(typeName) {\n"
        out += "        let result = try JsBaoClient.requireDefault().codegen.upsert(Self.primitiveSchema, id: id, values: \(valuesCall), on: upsertOn, in: documentId, explicitId: _explicitId, changedFields: _changedFields)\n"
        out += "        if let resolved = \(typeName)(record: result.record) { return resolved }\n"
        out += "        var copy = self\n"
        out += "        copy.id = result.record.id\n"
        out += "        copy.discardChanges()\n"
        out += "        return copy\n"
        out += "    }\n\n"
        out += "    /// Insert-or-update this record, matched by the NAMED unique\n"
        out += "    /// constraint (single-field or compound). Mirrors the JS client's\n"
        out += "    /// `Model.upsertByUnique(constraintName, lookupValue, data,\n"
        out += "    /// options)` — the lookup values come straight from this record's\n"
        out += "    /// fields (every constraint field must be set), and `mode` maps\n"
        out += "    /// JS's flags: `.mustExist` ⇔ `objectMustExist`, `.mustNotExist`\n"
        out += "    /// ⇔ `objectMustNotExist`, `.either` ⇔ default.\n"
        out += "    ///\n"
        out += "    /// Search scope matches js-bao: the existing-record lookup spans\n"
        out += "    /// EVERY open document. A match in any open doc is then saved\n"
        out += "    /// through the explicit `documentId` target, matching JS\n"
        out += "    /// `existingRecord.save({ targetDocument })`; a fresh insert also\n"
        out += "    /// lands in `documentId`. Throws if the\n"
        out += "    /// constraint isn't declared, a constraint field is unset, an\n"
        out += "    /// explicit (pinned) id collides with a matched record\n"
        out += "    /// (`UpsertError.explicitIdConflict`), or (on insert) `documentId`\n"
        out += "    /// isn't open.\n"
        out += "    ///\n"
        out += "    /// Returns the RESOLVED record: on the merge path its `id` is the\n"
        out += "    /// EXISTING record's id and its fields reflect the merged state.\n"
        out += "    @discardableResult\n"
        out += "    func upsertByUnique(_ constraint: String, mode: UpsertMode = .either, in documentId: String) throws -> \(typeName) {\n"
        out += "        let result = try JsBaoClient.requireDefault().codegen.upsertByUnique(Self.primitiveSchema, id: id, values: \(valuesCall), constraint: constraint, mode: mode, in: documentId, explicitId: _explicitId, changedFields: _changedFields)\n"
        out += "        if let resolved = \(typeName)(record: result.record) { return resolved }\n"
        out += "        var copy = self\n"
        out += "        copy.id = result.record.id\n"
        out += "        copy.discardChanges()\n"
        out += "        return copy\n"
        out += "    }\n\n"
        out += "    /// `upsertByUnique` overload taking an EXPLICIT lookup value (one\n"
        out += "    /// per constraint field) — mirrors js-bao's separate\n"
        out += "    /// `uniqueLookupValue` argument. The values must agree with this\n"
        out += "    /// record's own constraint fields (js-bao throws on mismatch). Use\n"
        out += "    /// when you want to make the lookup key explicit at the call site.\n"
        out += "    @discardableResult\n"
        out += "    func upsertByUnique(_ constraint: String, lookupValue: [PrimitiveValue], mode: UpsertMode = .either, in documentId: String) throws -> \(typeName) {\n"
        out += "        let result = try JsBaoClient.requireDefault().codegen.upsertByUnique(Self.primitiveSchema, id: id, values: \(valuesCall), constraint: constraint, mode: mode, in: documentId, explicitId: _explicitId, uniqueLookupValue: lookupValue, changedFields: _changedFields)\n"
        out += "        if let resolved = \(typeName)(record: result.record) { return resolved }\n"
        out += "        var copy = self\n"
        out += "        copy.id = result.record.id\n"
        out += "        copy.discardChanges()\n"
        out += "        return copy\n"
        out += "    }\n\n"
        out += typedUpsertNames(schema: schema)
        out += "    /// Delete this record from document `documentId`. Throws if the doc isn't open.\n"
        out += "    func delete(in documentId: String) throws {\n"
        out += "        try JsBaoClient.requireDefault().codegen.delete(Self.primitiveSchema, id: id, in: documentId)\n"
        out += "    }\n\n"
        out += "    /// `save(in:)` with a db3 write's guards. On a db3 the room judges\n"
        out += "    /// them: `options.condition` (the record must match it, in the\n"
        out += "    /// query filter grammar) and `options.ifNotExists` (the save lands\n"
        out += "    /// only as a create, while no live record has this id). A guarded\n"
        out += "    /// save shows on this device only once the room accepts it. With\n"
        out += "    /// `options.confirm` the call returns once the room accepted the\n"
        out += "    /// save and throws its refusal: `.db3ConditionNotMet`, with the\n"
        out += "    /// record as it is now under `details[\"current\"]`. While the db3\n"
        out += "    /// is not subscribed, a confirmed save waits for the next subscribe.\n"
        out += "    ///\n"
        out += "    /// Returns the record as this device then shows it, with no pending\n"
        out += "    /// changes left: with `confirm`, as saved; without it, a guarded\n"
        out += "    /// save's values are not shown yet. On a document that is not a db3\n"
        out += "    /// the options are ignored and it saves as `save(in:)` does.\n"
        out += "    @discardableResult\n"
        out += "    func save(in documentId: String, options: JsBaoClient.Db3WriteOptions) async throws -> \(typeName) {\n"
        out += "        let record = try await JsBaoClient.requireDefault().codegen.save(Self.primitiveSchema, id: id, values: \(valuesCall), in: documentId, changedFields: _changedFields, options: options)\n"
        out += "        guard var saved = \(typeName)(record: record) else {\n"
        out += "            var fallback = self\n"
        out += "            fallback.discardChanges()\n"
        out += "            return fallback\n"
        out += "        }\n"
        out += "        // Carried over, not persisted: query-time includes and the\n"
        out += "        // caller-pinned-id flag have no representation in the stored\n"
        out += "        // record, and this path never changes the record's id.\n"
        out += "        saved.related = related\n"
        out += "        saved._explicitId = _explicitId\n"
        out += "        return saved\n"
        out += "    }\n\n"
        out += "    /// Delete this record from db3 `documentId` only if it matches\n"
        out += "    /// `options.condition`, which the room judges. With\n"
        out += "    /// `options.confirm` the call returns once the room accepted the\n"
        out += "    /// delete and throws its refusal (`.db3ConditionNotMet`); while the\n"
        out += "    /// db3 is not subscribed, it waits for the next subscribe. With\n"
        out += "    /// neither, and on a document that is not a db3, it deletes as\n"
        out += "    /// `delete(in:)` does.\n"
        out += "    func delete(in documentId: String, options: JsBaoClient.Db3WriteOptions) async throws {\n"
        out += "        try await JsBaoClient.requireDefault().codegen.delete(Self.primitiveSchema, id: id, in: documentId, options: options)\n"
        out += "    }\n\n"
        out += "    /// Add each of `fields` to record `id`'s number fields in db3\n"
        out += "    /// `documentId`: a negative delta subtracts, and a missing field\n"
        out += "    /// starts at 0. Increments made offline or on several devices at\n"
        out += "    /// once all count. Answers each field's new value as this device\n"
        out += "    /// shows it; with `options.confirm` or an `options.condition`, the\n"
        out += "    /// room's values once it applied the increment, throwing its\n"
        out += "    /// refusal (`.db3ConditionNotMet`, or `.db3RecordNotFound` for a\n"
        out += "    /// record deleted meanwhile). A record this device does not hold\n"
        out += "    /// throws `.db3RecordNotFound` and nothing is sent; a document that\n"
        out += "    /// is not a db3 throws `.invalidArgument`. Mirrors the JS client's\n"
        out += "    /// `Model.increment(id, fields, options)`.\n"
        out += "    @discardableResult\n"
        out += "    static func increment(id: String, fields: [String: Double], in documentId: String, options: JsBaoClient.Db3WriteOptions = JsBaoClient.Db3WriteOptions()) async throws -> [String: Double] {\n"
        out += "        try await JsBaoClient.requireDefault().codegen.increment(primitiveSchema, id: id, fields: fields, in: documentId, options: options)\n"
        out += "    }\n"
        out += "}\n"
        return out
    }

    // MARK: - Typed upsert names

    /// The names a model's upserts take, by the rule the runtime resolves
    /// them (`PrimitiveSchema.resolvedUniqueConstraints`): `fields` are what
    /// `save(in:upsertOn:)` accepts, each one a unique constraint covers on
    /// its own, and `constraints` what `upsertByUnique` looks up,
    /// `<model>_<field>_unique` per unique field and then each declared
    /// constraint. A stringset field resolves no constraint.
    static func upsertNames(schema: ParsedSchema) -> (fields: [String], constraints: [String]) {
        let isStringSet = { (field: String) in schema.fields[field]?.type == .stringset }
        var resolved: [ParsedUniqueConstraint] = []
        for name in schema.fieldOrder {
            guard let field = schema.fields[name], field.unique, field.type != .stringset else { continue }
            // Named from the stored name, as the server names the constraint it enforces.
            resolved.append(ParsedUniqueConstraint(name: "\(schema.name)_\(field.storedAs ?? name)_unique", fields: [name]))
        }
        for constraint in schema.uniqueConstraints where !constraint.fields.contains(where: isStringSet) {
            resolved.append(constraint)
        }
        var fields: [String] = []
        var constraints: [String] = []
        for constraint in resolved {
            if constraint.fields.count == 1, !fields.contains(constraint.fields[0]) {
                fields.append(constraint.fields[0])
            }
            if !constraints.contains(constraint.name) { constraints.append(constraint.name) }
        }
        return (fields, constraints)
    }

    /// Emit `UniqueField` and `UniqueConstraint` — the model's upsert names
    /// as `String`-raw enums, the JS model's `<Name>UniqueField` /
    /// `<Name>UniqueConstraint` — and the upsert overloads that take them,
    /// each forwarding the raw name to its `String` form. A model with no
    /// such name gets neither enum (an enum with no cases cannot have a raw
    /// type) and keeps only the `String` forms.
    private func typedUpsertNames(schema: ParsedSchema) -> String {
        let typeName = schema.swiftName
        let (fields, constraints) = Self.upsertNames(schema: schema)
        var out = ""
        if !fields.isEmpty {
            out += "    /// The fields `save(in:upsertOn:)` may name: each one a unique\n"
            out += "    /// constraint covers on its own.\n"
            out += "    enum UniqueField: String, Sendable {\n"
            for (name, raw) in Naming.enumCaseNames(for: fields) {
                out += "        case \(name) = \(quoted(raw))\n"
            }
            out += "    }\n\n"
            out += "    /// `save(in:upsertOn:)` by one of the model's unique fields.\n"
            out += "    @discardableResult\n"
            out += "    func save(in documentId: String, upsertOn: UniqueField) throws -> \(typeName) {\n"
            out += "        try save(in: documentId, upsertOn: upsertOn.rawValue)\n"
            out += "    }\n\n"
        }
        if !constraints.isEmpty {
            out += "    /// The unique constraints `upsertByUnique` may name.\n"
            out += "    enum UniqueConstraint: String, Sendable {\n"
            for (name, raw) in Naming.enumCaseNames(for: constraints) {
                out += "        case \(name) = \(quoted(raw))\n"
            }
            out += "    }\n\n"
            out += "    /// `upsertByUnique(_:mode:in:)` by one of the model's unique constraints.\n"
            out += "    @discardableResult\n"
            out += "    func upsertByUnique(_ constraint: UniqueConstraint, mode: UpsertMode = .either, in documentId: String) throws -> \(typeName) {\n"
            out += "        try upsertByUnique(constraint.rawValue, mode: mode, in: documentId)\n"
            out += "    }\n\n"
            out += "    /// `upsertByUnique(_:lookupValue:mode:in:)` by one of the model's unique constraints.\n"
            out += "    @discardableResult\n"
            out += "    func upsertByUnique(_ constraint: UniqueConstraint, lookupValue: [PrimitiveValue], mode: UpsertMode = .either, in documentId: String) throws -> \(typeName) {\n"
            out += "        try upsertByUnique(constraint.rawValue, lookupValue: lookupValue, mode: mode, in: documentId)\n"
            out += "    }\n\n"
        }
        return out
    }

    // MARK: - Registration barrel

    /// Stable filename for the registration barrel. Distinct enough from a
    /// model name to avoid colliding with a `[models.generatedModels]` —
    /// and the driver guards against that collision explicitly.
    static let barrelFileName = "GeneratedModels.swift"

    /// The JsBaoClient protocols a model's declaration names in its
    /// conformance clause, which no model may be named: it would shadow them.
    static let conformedProtocolNames: Set<String> = ["PrimitiveModel", "PrimitiveRowDecodable", "TypedQueryModel"]

    /// Emit a single barrel file that aggregates every generated model so
    /// an app can register them all in one call. Mirrors the JS codegen's
    /// `index.ts` (#995): there the barrel re-exports + self-registers on
    /// import; Swift has no import-time side effects, so the barrel instead
    /// exposes `GeneratedModels.all` (the `[any PrimitiveModel.Type]`
    /// aggregate) plus a `register(on:)` convenience over
    /// `JsBaoClient.registerModels`.
    ///
    /// `schemas` is the full model set in TOML declaration order; the
    /// emitted array preserves it so the file is byte-stable across runs.
    ///
    /// `db3Types`: with `knownTypesOnly` (`--known-types-only`) every input
    /// db3 type, sorted, with its archived mark; without it the types that
    /// allow local-only db3s. Each opted-in type carries its declarations.
    /// Set, the barrel also carries `db3Types` and `register(on:)` registers
    /// it before the models; `nil` leaves the barrel exactly as before.
    func emitBarrel(schemas: [ParsedSchema], db3Types: [BarrelDb3Type]? = nil, knownTypesOnly: Bool = true) -> String {
        let access = options.accessLevel
        var src = ""
        src += "// Generated by swift-bao-codegen — DO NOT EDIT.\n"
        if !options.sourcePath.isEmpty {
            src += "// Source: \(options.sourcePath) (registration barrel)\n"
        } else {
            src += "// Registration barrel\n"
        }
        src += "\n"
        src += "import Foundation\n"
        src += "import \(options.moduleImport)\n\n"
        src += "/// Aggregates every model generated from the schema so an app can\n"
        src += "/// register them in one call. Mirrors the JS codegen's `index.ts`\n"
        src += "/// barrel (\\`allModels\\` + auto-registration).\n"
        src += "\(access) enum GeneratedModels {\n"
        src += "    /// Every generated model type, in TOML declaration order.\n"
        src += "    \(access) static let all: [any PrimitiveModel.Type] = [\n"
        for schema in schemas {
            src += "        \(schema.swiftName).self,\n"
        }
        src += "    ]\n\n"
        src += "    /// The set of model names the TOML declared at codegen time,\n"
        src += "    /// in TOML declaration order. The source of truth for the\n"
        src += "    /// `register(on:)` self-check below — mirrors the JS barrel,\n"
        src += "    /// which re-loads the bundled TOML at import time and asserts\n"
        src += "    /// the generated set matches.\n"
        src += "    \(access) static let modelNames: [String] = [\n"
        for schema in schemas {
            src += "        \(quoted(schema.name)),\n"
        }
        src += "    ]\n\n"
        if let db3Types {
            if knownTypesOnly {
                src += "    /// The db3 types this build was generated with (`--known-types-only`):\n"
                src += "    /// `register(on:)` registers them, so the client refuses to create or\n"
                src += "    /// open a db3 of any other type, or to create one archived here.\n"
            } else {
                src += "    /// The db3 types of this build that allow local-only db3s, with their\n"
                src += "    /// declarations: `register(on:)` registers them, so the client creates\n"
                src += "    /// and judges a typed local-only db3 of each.\n"
            }
            src += "    \(access) static let db3Types = PrimitiveDb3Types(knownTypesOnly: \(knownTypesOnly), types: [\n"
            for type in db3Types {
                var arguments = "name: \(quoted(type.name))\(type.archived ? ", archived: true" : "")"
                if let local = type.localOnly {
                    arguments += ", localOnly: PrimitiveDb3Types.LocalOnlyDeclarations(\n"
                    arguments += "            hash: \(quoted(local.hash)),\n"
                    arguments += "            modelsJSON: \(stringLiteral(local.modelsJSON))\n"
                    arguments += "        )"
                }
                src += "        PrimitiveDb3Types.DeclaredType(\(arguments)),\n"
            }
            src += "    ])\n\n"
        }
        src += "    /// Register every generated model with a client in one call —\n"
        src += "    /// equivalent to `client.registerModels(GeneratedModels.all)`.\n"
        src += "    ///\n"
        src += "    /// Fails loud (a `precondition`) if the generated/registered\n"
        src += "    /// model set has drifted from the TOML model set baked in at\n"
        src += "    /// codegen time — i.e. someone hand-edited this barrel, or a\n"
        src += "    /// model's `class_name` / `modelName` no longer round-trips.\n"
        src += "    /// Mirrors the JS barrel's import-time assertion (#995): both a\n"
        src += "    /// generated model with no matching TOML entry, and a TOML entry\n"
        src += "    /// with no generated model, are surfaced — there, by throwing on\n"
        src += "    /// import; here, by a precondition in `register(on:)`.\n"
        src += "    \(access) static func register(on client: JsBaoClient) {\n"
        src += "        let registered = all.map { $0.primitiveSchema.name }\n"
        src += "        let expected = Set(modelNames)\n"
        src += "        let got = Set(registered)\n"
        src += "        precondition(\n"
        src += "            expected == got,\n"
        src += "            \"GeneratedModels is out of sync with the schema TOML. \"\n"
        src += "            + \"Expected models \\(modelNames.sorted()), but the \"\n"
        src += "            + \"generated set registers \\(registered.sorted()). \"\n"
        src += "            + \"Re-run swift-bao-codegen — do not hand-edit this file.\"\n"
        src += "        )\n"
        if db3Types != nil { src += "        client.registerDb3Types(db3Types)\n" }
        src += "        client.registerModels(all)\n"
        src += "    }\n"
        src += "}\n"
        return src
    }

    // MARK: - Header

    private func header(schema: ParsedSchema) -> String {
        var s = "// Generated by swift-bao-codegen — DO NOT EDIT.\n"
        if !options.sourcePath.isEmpty {
            s += "// Source: \(options.sourcePath) (model: \(schema.name))\n"
        } else {
            s += "// Model: \(schema.name)\n"
        }
        s += "\n"
        return s
    }

    // MARK: - Struct

    /// Emit-time field order. `TomlParser` already recovers TOML
    /// declaration order from the source, so the emitter just preserves
    /// it — a schema declared as `id, text, completed, createdAt` yields
    /// an init in that exact parameter order. (Previously this pinned
    /// `id` to the front because TOMLKit's iteration is alphabetical;
    /// the source-order recovery makes that hack unnecessary.)
    private func displayFieldOrder(_ schema: ParsedSchema) -> [String] {
        return schema.fieldOrder
    }

    private func structDecl(schema: ParsedSchema) -> String {
        let access = options.accessLevel
        let typeName = schema.swiftName
        // `Equatable`, `Hashable`, and `Codable` synthesis only fires
        // when the conformance lives in the SAME file as the type
        // declaration. Declaring the conformances here lets callers get
        // them for free — saves ~80 lines of hand-rolled boilerplate
        // per model. All generated stored-property types conform
        // (`String`, `Double`, `Bool`, `Set<String>`, plus their
        // optional forms), so the members below compile for every
        // schema.
        //
        // Three of the four members are emitted rather than synthesized,
        // because the struct carries non-schema bookkeeping the
        // synthesized versions would pick up: `CodingKeys`, `==`, and
        // `hash(into:)` list the real fields only (see
        // `equatableHashableCodableConformance`), and `init(from:)` is
        // emitted so a decoded record marks its fields changed (see
        // `codableDecodeInit`). Only `encode(to:)` is synthesized — it
        // follows the emitted `CodingKeys`, so `_explicitId` /
        // `_changedFields` / `related` can't leak into the JSON.
        // Backtick-escaped property names (`default`, `where`) round-trip
        // fine: the emitted `CodingKeys` cases carry the same escapes.
        var out = "\(access) struct \(typeName): PrimitiveModel, PrimitiveRowDecodable, Equatable, Hashable, Codable, TypedQueryModel {\n"
        out += staticMembers(schema: schema)
        out += "\n"
        out += fieldTokens(schema: schema)
        out += "\n"
        out += nestedEnums(schema: schema)
        out += autoStampMetadata(schema: schema)
        out += storedProperties(schema: schema)
        out += "\n"
        out += relatedRecordsProperty(schema: schema)
        out += "\n"
        out += idProvenanceProperty(schema: schema)
        out += "\n"
        out += changeTrackingMembers(schema: schema)
        out += "\n"
        out += designatedInit(schema: schema)
        out += "\n"
        out += autoIdInit(schema: schema)
        out += "\n"
        out += recordInit(schema: schema)
        out += "\n"
        out += rowInit(schema: schema)
        out += "\n"
        out += primitiveValuesFn(schema: schema)
        out += "\n"
        if hasJSONFields(schema) {
            out += validatedPrimitiveValuesFn(schema: schema)
            out += "\n"
        }
        out += codableDecodeInit(schema: schema)
        out += "\n"
        out += equatableHashableCodableConformance(schema: schema)
        out += relationshipAccessors(schema: schema)
        out += "}\n"
        return out
    }

    // MARK: - Field tokens

    /// Emit `Fields`, one typed token per field (`id` first, then the rest
    /// in declaration order), and `static let
    /// fields`, which conform the model to `TypedQueryModel`. The token's
    /// type fixes the operators its field takes and their operand: a
    /// shared-enum field takes the enum as well as a `String`, and a JSON
    /// or vector field `exists` only. Each token names the field by its key, which a
    /// renamed field's reads translate to the stored name.
    ///
    /// A token is declared with its type and built with `.init`: inside the
    /// struct a field named like a token type (`ModelIdField`) is a member,
    /// which shadows the type in an expression but not in a type position.
    /// The type is named through the model (`<Model>._IdFieldToken`, a
    /// `TypedQueryModel` alias), so a model of the run named like a token
    /// type, which would shadow the library's, is not one either.
    private func fieldTokens(schema: ParsedSchema) -> String {
        let access = options.accessLevel
        let typeName = schema.swiftName
        let structName = Self.fieldTokensTypeName(schema: schema, typeNames: referencedTypeNames(schema: schema))
        var out = "    /// One typed token per field, for the checked reads\n"
        out += "    /// (`query(where:)`, `count(where:)`, `aggregate(groupBy:operations:)`).\n"
        out += "    \(access) struct \(structName): Sendable {\n"
        out += "        \(access) let id: \(typeName)._IdFieldToken = .init(\"id\")\n"
        for fname in displayFieldOrder(schema) where fname != "id" {
            guard let f = schema.fields[fname], let token = tokenType(fname, f, model: typeName) else { continue }
            out += "        \(access) let \(propName(fname)): \(token) = .init(\(quoted(fname)))\n"
        }
        out += "    }\n\n"
        out += "    /// The model's field tokens.\n"
        out += "    \(access) static let fields = \(structName)()\n"
        return out
    }

    /// The type names the model's token struct names or the model's body
    /// refers to, which the struct must not take: the model's own type (a
    /// token's `Model`), every model type of the run and each relationship
    /// target (relationship accessors), and each shared enum a field refs.
    private func referencedTypeNames(schema: ParsedSchema) -> Set<String> {
        var names: Set<String> = [schema.swiftName]
        names.formUnion(options.swiftNamesByModel.values)
        for (_, rel) in schema.relationships {
            let props = Dictionary(rel.properties, uniquingKeysWith: { first, _ in first })
            for key in ["model", "joinModel"] { if let model = props[key] { names.insert(swiftTypeName(forModel: model)) } }
        }
        for (fname, f) in schema.fields { if let shared = sharedEnumName(fname, f) { names.insert(shared) } }
        return names
    }

    /// The name of a model's token struct: `Fields`, or, when a field or a
    /// type the model names (`typeNames`: the model itself, another model,
    /// a shared enum) takes it, which the struct would collide with or
    /// shadow, the first of `FieldTokens`, `FieldTokens2`, … none takes. A
    /// field named `fields` coexists with the static.
    static func fieldTokensTypeName(schema: ParsedSchema, typeNames: Set<String>) -> String {
        let taken = { (name: String) in schema.fields[name] != nil || typeNames.contains(name) }
        if !taken("Fields") { return "Fields" }
        var name = "FieldTokens", suffix = 1
        while taken(name) {
            suffix += 1
            name = "FieldTokens\(suffix)"
        }
        return name
    }

    /// The token type for a field.
    private func tokenType(_ fname: String, _ f: ParsedField, model: String) -> String? {
        if jsonDef(fname, f) != nil { return "\(model)._JSONFieldToken" }
        if let shared = sharedEnumName(fname, f) { return "\(model)._EnumFieldToken<\(shared)>" }
        switch f.type {
        case .string:    return "\(model)._StringFieldToken"
        case .number:    return "\(model)._NumberFieldToken"
        case .boolean:   return "\(model)._BooleanFieldToken"
        case .date:      return "\(model)._DateFieldToken"
        case .id:        return "\(model)._IdFieldToken"
        case .stringset: return "\(model)._StringSetFieldToken"
        case .vector:    return "\(model)._VectorFieldToken"
        case .geo:       return "\(model)._GeoFieldToken"
        }
    }

    // MARK: - Explicit-id provenance (#1122)

    /// Query-time include payloads attached under `_related`. This is not
    /// persisted model data and is excluded from Codable/Equatable/Hashable.
    private func relatedRecordsProperty(schema: ParsedSchema) -> String {
        let access = options.accessLevel
        return "    \(access) var related: RelatedRecords = .empty\n"
    }

    /// Emit the non-persisted `_explicitId` provenance flag plus the
    /// public `id`-was-pinned accessor the facade reads. Tracks whether
    /// the caller pinned the id (designated `init(id:…)`) or let it be
    /// auto-generated (the auto-id convenience init). Mirrors js-bao's
    /// `_constructorProvidedId` — used by `save(in:upsertOn:)` /
    /// `upsertByUnique` to decide whether an id colliding with a matched
    /// record is a hard conflict (explicit) or a silent discard (auto).
    ///
    /// Excluded from `Codable` (via the emitted `CodingKeys`) and from
    /// `Equatable`/`Hashable` (via the emitted `==` / `hash(into:)`), so
    /// it never serializes and never affects value equality — it is pure
    /// call-site provenance, not record data.
    private func idProvenanceProperty(schema: ParsedSchema) -> String {
        let access = options.accessLevel
        var out = ""
        out += "    /// `true` when the caller pinned `id` via the designated\n"
        out += "    /// initializer; `false` when it was auto-generated. Drives the\n"
        out += "    /// explicit-id-conflict check on `save(in:upsertOn:)` /\n"
        out += "    /// `upsertByUnique` (js-bao `_constructorProvidedId` parity).\n"
        out += "    /// Not part of the record's persisted/equatable identity.\n"
        out += "    \(access) private(set) var _explicitId: Bool = true\n"
        return out
    }

    /// Emit the convenience initializer that AUTO-generates the id. A
    /// caller using this path is treated as not pinning an id, so a
    /// later upsert that collides on the unique value silently merges
    /// into the existing record (js-bao auto-id parity) rather than
    /// throwing `UpsertError.explicitIdConflict`. Mirrors js-bao's
    /// `new Model({ …no id… })` constructor path.
    private func autoIdInit(schema: ParsedSchema) -> String {
        let access = options.accessLevel
        // Params: every field EXCEPT id, in display order.
        var lines: [String] = []
        for fname in displayFieldOrder(schema) {
            guard let f = schema.fields[fname], fname != "id" else { continue }
            let type = parameterType(f, fieldName: fname)
            let suffix = type.hasSuffix("?") ? " = nil" : ""
            lines.append("        \(propName(fname)): \(type)\(suffix)")
        }
        var out = ""
        out += "    /// Create a record with an auto-generated id. The id is NOT\n"
        out += "    /// treated as caller-pinned, so an `upsert` that collides on a\n"
        out += "    /// unique value merges into the existing record rather than\n"
        out += "    /// throwing `UpsertError.explicitIdConflict`. Mirrors js-bao's\n"
        out += "    /// id-less `new Model({...})` constructor.\n"
        if lines.isEmpty {
            // Id-only model: no parameters.
            out += "    \(access) init() {\n"
        } else {
            out += "    \(access) init(\n"
            out += lines.joined(separator: ",\n")
            out += "\n    ) {\n"
        }
        out += "        self.id = PrimitiveSchemaRegistry.newId()\n"
        for fname in displayFieldOrder(schema) where fname != "id" {
            guard let f = schema.fields[fname] else { continue }
            out += "        self.\(storageName(fname, f)) = \(parameterValue(f, fieldName: fname))\n"
        }
        out += "        self.related = .empty\n"
        out += "        self._explicitId = false\n"
        out += suppliedDefaults(schema: schema, required: false) { name, _ in propName(name) }
        out += changedFieldsSeed(schema: schema)
        out += "    }\n"
        return out
    }

    /// Emit explicit `CodingKeys` + `==` + `hash(into:)` that cover only
    /// the real schema fields — excluding the `_explicitId` provenance
    /// flag. This replaces the compiler's same-file synthesis (which
    /// would otherwise pull `_explicitId` into Codable/Equatable/Hashable)
    /// while preserving the exact same observable conformance behavior.
    private func equatableHashableCodableConformance(schema: ParsedSchema) -> String {
        let access = options.accessLevel
        let fields = displayFieldOrder(schema).filter { schema.fields[$0] != nil }
        var out = ""
        // CodingKeys: only the real fields. `_explicitId` is omitted, so
        // it never encodes and decode leaves it at its `true` default.
        out += "    \(access) enum CodingKeys: String, CodingKey {\n"
        // A ref'd field's stored string encodes under the field's own key
        // (#5896), so the JSON is the hand-expanded type's.
        let storage = fields.map { storageName($0, schema.fields[$0]!) }
        // A renamed field encodes under its stored name, as records hold it.
        out += "        case " + zip(fields, storage).map { field, stored in
            let f = schema.fields[field]!
            if let wire = f.storedAs { return "\(stored) = \(quoted(wire))" }
            return sharedEnumName(field, f) == nil ? stored : "\(stored) = \(quoted(field))"
        }.joined(separator: ", ") + "\n"
        out += "    }\n\n"
        // Equatable: compare only real fields.
        out += "    \(access) static func == (lhs: \(schema.swiftName), rhs: \(schema.swiftName)) -> Bool {\n"
        let eqLines = storage.map { "        lhs.\($0) == rhs.\($0)" }
        // A JSON field's def type need not be `Hashable` (#5899): only whether it holds a value is hashed.
        let hashed = zip(fields, storage).map { field, stored in jsonDef(field, schema.fields[field]!) == nil ? stored : "\(stored) != nil" }
        out += eqLines.joined(separator: " &&\n") + "\n"
        out += "    }\n\n"
        // Hashable: hash only real fields.
        out += "    \(access) func hash(into hasher: inout Hasher) {\n"
        for stored in hashed {
            out += "        hasher.combine(\(stored))\n"
        }
        out += "    }\n"
        return out
    }

    // MARK: - Relationship accessors

    /// Emit one idiomatic INSTANCE accessor per declared relationship,
    /// mirroring the JS client's generated instance methods (#1151):
    /// `author.posts()` (→ `[Post]`) and `post.author()` (→ `Author?`).
    /// Each accessor auto-resolves the related model itself — the call
    /// site is just `try author.posts()`, no manually-constructed
    /// `DynamicModel` target to pass in.
    ///
    /// How the value-type struct reaches the related data: the emitter
    /// already knows the target's resolved Swift type (via
    /// `options.swiftNamesByModel`), and every generated type exposes
    /// `static let primitiveSchema`. So the accessor resolves the target
    /// model from `TargetRecord.primitiveSchema` and delegates to the
    /// configured default `JsBaoClient`'s cross-document relationship
    /// helpers (`codegen.refersTo` / `codegen.hasMany` / `codegen.hasManyThrough`)
    /// — the same shared store the rest of the facade reads. This matches
    /// JS, where the target model class is baked in at codegen and the
    /// accessor queries it (`relationshipManager.ts`). No global model
    /// registry is needed because the target type is known statically.
    ///
    /// Synchronous `throws`, matching the generated `find()` / `findAll()`
    /// facade and the rest of this facade (#1156) — the helper path never
    /// suspends. Like the rest of this facade, a missing default client is a
    /// `JsBaoClient.requireDefault()` precondition.
    ///
    /// The return type names the target's resolved Swift type via
    /// `options.swiftNamesByModel`; when a target isn't in the map (an
    /// emit driven off a single bare `ParsedSchema`) we fall back to the
    /// default-suffix rule so the file still compiles in isolation.
    private func relationshipAccessors(schema: ParsedSchema) -> String {
        guard !schema.relationships.isEmpty else { return "" }
        let access = options.accessLevel
        var out = "\n"
        for (rname, rel) in schema.relationships {
            let props = Dictionary(uniqueKeysWithValues: rel.properties)
            guard let targetModel = props["model"] else { continue }
            let targetType = swiftTypeName(forModel: targetModel)
            let method = propName(rname)
            let relatedAccessor = propName("related" + Naming.pascalCase(rname))
            switch rel.rawType {
            case "refersTo":
                // The foreign key is a field on THIS model — read it off the
                // struct's own property, exactly like JS reads `this[relatedIdField]`.
                guard let fk = props["relatedIdField"] else { continue }
                let fkProp = schema.fields[fk].map { storageName(fk, $0) } ?? propName(fk)
                out += "    /// Follow the `\(rname)` relationship (refersTo → `\(targetModel)`):\n"
                out += "    /// resolve the `\(targetType)` this record's `\(fk)` points at, across\n"
                out += "    /// all open documents. Returns `nil` when the foreign key is unset\n"
                out += "    /// or points at a missing record. Mirrors the JS `\(method)()`\n"
                out += "    /// instance accessor.\n"
                out += "    \(access) func \(method)() throws -> \(targetType)? {\n"
                out += "        let row = JsBaoClient.requireDefault()\n"
                out += "            .codegen.refersTo(target: \(targetType).primitiveSchema, foreignKey: \(fkProp))\n"
                out += "        return PrimitiveRowDecoder.decodeOne(row, as: \(targetType).self)\n"
                out += "    }\n\n"
                out += "    /// Typed query-time include payload for `\(rname)`, when present in `related`.\n"
                out += "    \(access) var \(relatedAccessor): \(targetType)? {\n"
                out += "        related.one(\(quoted(rname)), as: \(targetType).self)\n"
                out += "            ?? related.one(\(targetType).modelName, as: \(targetType).self)\n"
                out += "    }\n\n"
                out += "    /// Build a query-time include for `\(rname)`.\n"
                out += "    \(access) static func include\(Naming.pascalCase(rname))(\n"
                out += "        filter: DocumentFilter? = nil,\n"
                out += "        projection: [String: Int]? = nil,\n"
                out += "        resultKey: String? = \(quoted(rname)),\n"
                out += "        include: [Include]? = nil\n"
                out += "    ) -> Include {\n"
                out += "        Include(\n"
                out += "            type: .refersTo,\n"
                out += "            target: JsBaoClient.requireDefault().codegen.includeTarget(for: \(targetType).primitiveSchema),\n"
                out += "            sourceField: \(quoted(fk)),\n"
                out += "            filter: filter,\n"
                out += "            projection: projection,\n"
                out += "            resultKey: resultKey,\n"
                out += "            include: include\n"
                out += "        )\n"
                out += "    }\n\n"
            case "hasMany":
                guard let fk = props["relatedIdField"] else { continue }
                let orderArgs = relationshipOrderArgs(
                    field: props["orderByField"], direction: props["orderDirection"]
                )
                let sortDefault = includeSortDefault(
                    field: props["orderByField"], direction: props["orderDirection"]
                )
                out += "    /// Follow the `\(rname)` relationship (hasMany → `\(targetModel)`):\n"
                out += "    /// every `\(targetType)` whose `\(fk)` points back at this record,\n"
                out += "    /// across all open documents, applying any emitted\n"
                out += "    /// `order_by_field` / `order_direction`. Mirrors the JS\n"
                out += "    /// `\(method)()` instance accessor.\n"
                out += "    \(access) func \(method)() throws -> [\(targetType)] {\n"
                out += "        let rows = try JsBaoClient.requireDefault()\n"
                out += "            .codegen.hasMany(\n"
                out += "                target: \(targetType).primitiveSchema,\n"
                out += "                relatedIdField: \(quoted(fk)),\n"
                out += "                sourceId: id\(orderArgs)\n"
                out += "            )\n"
                out += "        return PrimitiveRowDecoder.decodeAll(rows, as: \(targetType).self)\n"
                out += "    }\n\n"
                out += "    /// Typed query-time include payload for `\(rname)`, when present in `related`.\n"
                out += "    \(access) var \(relatedAccessor): [\(targetType)] {\n"
                out += "        if related.contains(\(quoted(rname))) {\n"
                out += "            return related.many(\(quoted(rname)), as: \(targetType).self)\n"
                out += "        }\n"
                out += "        return related.many(\(targetType).modelName, as: \(targetType).self)\n"
                out += "    }\n\n"
                out += "    /// Build a query-time include for `\(rname)`.\n"
                out += "    \(access) static func include\(Naming.pascalCase(rname))(\n"
                out += "        filter: DocumentFilter? = nil,\n"
                out += "        sort: [String: Int]? = \(sortDefault),\n"
                out += "        limit: Int? = nil,\n"
                out += "        projection: [String: Int]? = nil,\n"
                out += "        resultKey: String? = \(quoted(rname)),\n"
                out += "        include: [Include]? = nil\n"
                out += "    ) -> Include {\n"
                out += "        Include(\n"
                out += "            type: .hasMany,\n"
                out += "            target: JsBaoClient.requireDefault().codegen.includeTarget(for: \(targetType).primitiveSchema),\n"
                out += "            foreignKey: \(quoted(fk)),\n"
                out += "            localField: \"id\",\n"
                out += "            filter: filter,\n"
                out += "            sort: sort,\n"
                out += "            limit: limit,\n"
                out += "            projection: projection,\n"
                out += "            resultKey: resultKey,\n"
                out += "            include: include\n"
                out += "        )\n"
                out += "    }\n\n"
            case "hasManyThrough":
                guard let joinModel = props["joinModel"],
                      let localField = props["joinModelLocalField"],
                      let relatedField = props["joinModelRelatedField"] else { continue }
                let joinType = swiftTypeName(forModel: joinModel)
                let joinOrderArgs = relationshipOrderArgs(
                    field: props["joinModelOrderByField"],
                    direction: props["joinModelOrderDirection"],
                    fieldLabel: "joinModelOrderByField",
                    directionLabel: "joinModelOrderDirection"
                )
                out += "    /// Follow the `\(rname)` relationship (hasManyThrough → `\(targetModel)`)\n"
                out += "    /// via the `\(joinModel)` join model, across all open documents,\n"
                out += "    /// applying any emitted `join_model_order_by_field` /\n"
                out += "    /// `join_model_order_direction` to the join leg. Mirrors the JS\n"
                out += "    /// `\(method)()` instance accessor.\n"
                out += "    \(access) func \(method)() throws -> [\(targetType)] {\n"
                out += "        let rows = try JsBaoClient.requireDefault()\n"
                out += "            .codegen.hasManyThrough(\n"
                out += "                target: \(targetType).primitiveSchema,\n"
                out += "                joinModel: \(joinType).primitiveSchema,\n"
                out += "                sourceId: id,\n"
                out += "                joinModelLocalField: \(quoted(localField)),\n"
                out += "                joinModelRelatedField: \(quoted(relatedField))\(joinOrderArgs)\n"
                out += "            )\n"
                out += "        return PrimitiveRowDecoder.decodeAll(rows, as: \(targetType).self)\n"
                out += "    }\n\n"
                out += "    /// Paginated `\(method)` — pages the `\(joinModel)` join leg by its\n"
                out += "    /// declared order (default `id ASC`) through the shared\n"
                out += "    /// composite-cursor engine, then `$in`-resolves the page against\n"
                out += "    /// `\(targetModel)`. The cursor is the engine's opaque `String`\n"
                out += "    /// token (a composite `(field, id)` cursor), so it round-trips\n"
                out += "    /// through the same decoder as the JS client; `limit:` is required\n"
                out += "    /// so the bare `\(method)()` overload above still binds. Mirrors the\n"
                out += "    /// JS `\(method)({ limit, afterCursor, beforeCursor, direction })`\n"
                out += "    /// paginated accessor. `hasMore` is the over-fetch signal for more\n"
                out += "    /// rows in the current paging direction.\n"
                out += "    \(access) func \(method)(\n"
                out += "        limit: Int,\n"
                out += "        afterCursor: String? = nil,\n"
                out += "        beforeCursor: String? = nil,\n"
                out += "        direction: CursorDirection = .forward\n"
                out += "    ) throws -> PagedQueryResult<\(targetType)> {\n"
                out += "        let page = try JsBaoClient.requireDefault()\n"
                out += "            .codegen.hasManyThrough(\n"
                out += "                target: \(targetType).primitiveSchema,\n"
                out += "                joinModel: \(joinType).primitiveSchema,\n"
                out += "                sourceId: id,\n"
                out += "                joinModelLocalField: \(quoted(localField)),\n"
                out += "                joinModelRelatedField: \(quoted(relatedField))\(joinOrderArgs),\n"
                out += "                limit: limit,\n"
                out += "                afterCursor: afterCursor,\n"
                out += "                beforeCursor: beforeCursor,\n"
                out += "                direction: direction\n"
                out += "            )\n"
                out += "        return PagedQueryResult(\n"
                out += "            data: PrimitiveRowDecoder.decodeAll(page.data, as: \(targetType).self),\n"
                out += "            nextCursor: page.nextCursor,\n"
                out += "            prevCursor: page.prevCursor,\n"
                out += "            hasMore: page.hasMore,\n"
                out += "            drift: page.drift\n"
                out += "        )\n"
                out += "    }\n\n"
                out += "    /// Typed query-time include payload for `\(rname)`, when present in `related`.\n"
                out += "    /// Query-time includes do not yet build `hasManyThrough` payloads, so\n"
                out += "    /// this is populated only if `_related[\(quoted(rname))]` was attached manually.\n"
                out += "    \(access) var \(relatedAccessor): [\(targetType)] {\n"
                out += "        if related.contains(\(quoted(rname))) {\n"
                out += "            return related.many(\(quoted(rname)), as: \(targetType).self)\n"
                out += "        }\n"
                out += "        return related.many(\(targetType).modelName, as: \(targetType).self)\n"
                out += "    }\n\n"
            default:
                break
            }
        }
        // Trim the trailing blank line the last accessor leaves so the
        // closing brace sits flush, matching the rest of the emitter.
        if out.hasSuffix("\n\n") { out.removeLast() }
        return out
    }

    /// Render the trailing order-argument fragment for a relationship
    /// accessor — empty when no order is declared. Leading comma + newline
    /// so it folds into the multi-line call. The labels default to
    /// `hasMany`'s `orderByField:` / `orderDirection:`; the `hasManyThrough`
    /// join leg overrides them with `joinModelOrderByField:` /
    /// `joinModelOrderDirection:`.
    private func relationshipOrderArgs(
        field: String?,
        direction: String?,
        fieldLabel: String = "orderByField",
        directionLabel: String = "orderDirection"
    ) -> String {
        guard let field else { return "" }
        var s = ",\n                \(fieldLabel): \(quoted(field))"
        if let direction {
            s += ",\n                \(directionLabel): \(quoted(direction))"
        }
        return s
    }

    private func includeSortDefault(field: String?, direction: String?) -> String {
        guard let field else { return "nil" }
        let descending = direction?.uppercased() == "DESC"
        return "[\(quoted(field)): \(descending ? "-1" : "1")]"
    }

    /// Resolve a target model name to its Swift type for relationship
    /// return types. Prefers the cross-model map populated by the driver;
    /// falls back to the default `pascalCase + suffix` rule (the suffix
    /// is recovered from the emit options when present, else `Record`).
    private func swiftTypeName(forModel model: String) -> String {
        if let mapped = options.swiftNamesByModel[model] { return mapped }
        return Naming.pascalCase(model) + "Record"
    }

    private func staticMembers(schema: ParsedSchema) -> String {
        let access = options.accessLevel
        var out = "    \(access) static let modelName = \(quoted(schema.name))\n"
        out += "    \(access) static let primitiveSchema = PrimitiveSchema(\n"
        out += "        name: \(quoted(schema.name)),\n"
        out += "        fields: [\n"
        // Preserve TOML insertion order for determinism, but collect the
        // longest key length for column-aligned readability.
        let keyWidth = displayFieldOrder(schema).map { (schema.fields[$0]?.storedAs ?? $0).count + 2 }.max() ?? 0
        for fname in displayFieldOrder(schema) {
            guard let field = schema.fields[fname] else { continue }
            let key = wireKey(fname, field)
            let pad = String(repeating: " ", count: max(0, keyWidth - key.count))
            out += "            \(key):\(pad) \(fieldDescriptorLiteral(field)),\n"
        }
        out += "        ]"
        if !schema.uniqueConstraints.isEmpty {
            out += ",\n        constraints: [\n"
            for c in schema.uniqueConstraints {
                let fieldsLit = c.fields.map { name in schema.fields[name].map { wireKey(name, $0) } ?? quoted(name) }.joined(separator: ", ")
                out += "            \(quoted(c.name)): ConstraintDescriptor(name: \(quoted(c.name)), fields: [\(fieldsLit)]),\n"
            }
            out += "        ]"
        }
        if !schema.relationships.isEmpty {
            out += ",\n        relationships: [\n"
            for (rname, rel) in schema.relationships {
                let propsLit = rel.properties.map { "\(quoted($0.0)): \(quoted($0.1))" }.joined(separator: ", ")
                out += "            \(quoted(rname)): RelationshipDescriptor(properties: [\(propsLit)]),\n"
            }
            out += "        ]"
        }
        // A model that renames a field carries its current-to-stored names
        // and the db3 types they come from, for `client.db3.records`.
        let renamed = displayFieldOrder(schema).compactMap { name in schema.fields[name]?.storedAs.map { (name, $0) } }
        if !renamed.isEmpty {
            out += ",\n        fieldNames: [" + renamed.map { "\(quoted($0.0)): \(quoted($0.1))" }.joined(separator: ", ") + "]"
            out += ",\n        fieldNameTypes: [" + schema.typeNames.map { quoted($0) }.joined(separator: ", ") + "]"
        }
        out += "\n    )\n"
        return out
    }

    /// The key generated code names `fname` by to the runtime: its stored
    /// name when renamed, else the field's key.
    private func wireKey(_ fname: String, _ f: ParsedField) -> String {
        quoted(f.storedAs ?? fname)
    }

    // MARK: - Nested enums (`enum = [...]` on a string field)

    /// Emit one nested `enum <Field>Value: String` per string field that
    /// declares `enum = [...]`, plus an `allowed<Field>Values` static set.
    ///
    /// The JS codegen renders an `enum` as a TS string-literal union and
    /// the value is purely advisory (the wire stays a plain string — #843,
    /// membership is NOT enforced on write). Swift's closest faithful
    /// analogue is a `String`-raw-valued nested enum: it gives callers a
    /// typed, exhaustive, autocompletable vocabulary while the stored
    /// property remains a plain `String` so every existing bridge
    /// (`init?(record:)`, `init?(row:)`, `primitiveValues()`, Codable
    /// synthesis, and the `FieldDescriptor` literal) keeps working
    /// unchanged. `<field>Enum` / `allowed<Field>Values` give callers an
    /// opt-in typed view and a validation set without forcing the property
    /// type to change.
    private func nestedEnums(schema: ParsedSchema) -> String {
        let access = options.accessLevel
        var out = ""
        let sharedNames = Set(schema.fields.compactMap { sharedEnumName($0.key, $0.value) })
        for fname in displayFieldOrder(schema) {
            guard let f = schema.fields[fname], let values = f.enumValues, !values.isEmpty
            else { continue }
            if let shared = sharedEnumName(fname, f) {
                out += sharedEnumMembers(fname, shared: shared, values: values, omitAlias: sharedNames.contains(Naming.enumTypeName(forField: fname)))
                continue
            }
            // Sanitize the field name into a legal, non-keyword *type*
            // identifier — a keyword-named field (`default`) or a name with
            // a leading digit / punctuation can't ride through `pascalCase`
            // alone (a type name can't be backtick-escaped). See
            // `Naming.enumTypeName`.
            let enumName = Naming.enumTypeName(forField: fname)
            let cases = Naming.enumCaseNames(for: values)
            out += "    /// Allowed values for the `\(fname)` field (TOML `enum`).\n"
            out += "    \(access) enum \(enumName): String, Codable, CaseIterable, Sendable {\n"
            for (name, raw) in cases {
                out += "        case \(name) = \(quoted(raw))\n"
            }
            out += "    }\n\n"
            // Validation set + a typed view over the stored String.
            let setLit = values.map { quoted($0) }.joined(separator: ", ")
            out += "    /// The raw `enum` value set for `\(fname)`, in declaration order.\n"
            out += "    \(access) static let allowed\(Naming.pascalCase(fname))Values: Set<String> = [\(setLit)]\n\n"
            out += "    /// Typed view over the `\(fname)` string. `nil` when the stored\n"
            out += "    /// value is absent or outside the declared `enum` set.\n"
            // Compose the accessor name first, *then* escape — otherwise a
            // keyword field like `default` would emit `` `default`Enum `` (the
            // backtick must wrap the whole identifier). `defaultEnum` isn't a
            // keyword, so escaping the composed name leaves it clean.
            let enumAccessor = Naming.escapeIfReserved(fname + "Enum")
            out += "    \(access) var \(enumAccessor): \(enumName)? {\n"
            if swiftStoredType(f, fieldName: fname).hasSuffix("?") {
                out += "        \(propName(fname)).flatMap(\(enumName).init(rawValue:))\n"
            } else {
                out += "        \(enumName)(rawValue: \(propName(fname)))\n"
            }
            out += "    }\n\n"
        }
        return out
    }

    // MARK: - auto_stamp metadata

    /// Emit `auto_stamp` as an advisory `static let autoStampFields:
    /// [String: String]` (field name → `"create"` / `"update"` / `"both"`)
    /// so app code can read the declared policy by field name.
    ///
    /// This is purely advisory now: the FUNCTIONAL stamp policy rides
    /// inside the `primitiveSchema` literal's per-field `FieldDescriptor`
    /// (`autoStamp:` slot — #1056), which the shared runtime write path
    /// reads to actually stamp timestamps on save. The static map is kept
    /// for backward compatibility and for callers that want the policy keyed
    /// by name without walking the schema. Omitted entirely when no field
    /// declares `auto_stamp` (keeps output stable for the common case).
    private func autoStampMetadata(schema: ParsedSchema) -> String {
        let access = options.accessLevel
        let stamped: [(String, ParsedAutoStamp)] = displayFieldOrder(schema).compactMap {
            guard let f = schema.fields[$0], let s = f.autoStamp else { return nil }
            return ($0, s)
        }
        if stamped.isEmpty { return "" }
        var out = "    /// Fields that auto-populate a timestamp, mapped to when\n"
        out += "    /// (`create` / `update` / `both`). Declared via TOML `auto_stamp`.\n"
        out += "    \(access) static let autoStampFields: [String: String] = [\n"
        for (fname, stamp) in stamped {
            out += "        \(wireKey(fname, schema.fields[fname]!)): \(quoted(stamp.rawValue)),\n"
        }
        out += "    ]\n\n"
        return out
    }

    private func fieldDescriptorLiteral(_ f: ParsedField) -> String {
        var args: [String] = ["type: \(swiftFieldType(f.type))"]
        if f.indexed    { args.append("indexed: true") }
        if f.unique     { args.append("unique: true") }
        if f.required   { args.append("required: true") }
        if f.autoAssign { args.append("autoAssign: true") }
        if let v = f.maxLength { args.append("maxLength: \(v)") }
        if let v = f.maxCount  { args.append("maxCount: \(v)") }
        if let d = f.defaultLiteral {
            args.append("default: \(defaultLiteral(d))")
        }
        // Auto-stamp policy rides INSIDE the FieldDescriptor literal so the
        // shared runtime write path (`DynamicModel.save`) reads it straight
        // off `primitiveSchema` and stamps `Date.now()`-style epoch millis
        // on insert/update. (The `autoStampFields` static below is kept as
        // advisory metadata for app code — backward-compatible — but the
        // functional source of truth is this slot.)
        if let s = f.autoStamp {
            args.append("autoStamp: .\(s.rawValue)")
        }
        // A vector field's encoding (#5225), last as the initializer takes it.
        if let dims = f.dims { args.append("dims: \(dims)") }
        if let element = f.element { args.append("element: .\(element)") }
        // A string set's default is filled on read only (a create writes
        // none); the save's required check reads this flag (CSO-5896-019).
        if f.type == .stringset, f.stringSetDefault != nil { args.append("defaultOnRead: true") }
        return "FieldDescriptor(\(args.joined(separator: ", ")))"
    }

    private func swiftFieldType(_ t: ParsedFieldType) -> String {
        switch t {
        case .string:    return ".string"
        case .number:    return ".number"
        case .boolean:   return ".boolean"
        case .date:      return ".date"
        case .id:        return ".id"
        case .stringset: return ".stringset"
        case .vector:    return ".vector"
        case .geo:       return ".geo"
        }
    }

    private func defaultLiteral(_ d: ParsedDefault) -> String {
        switch d {
        case let .string(s):
            return ".scalar(.string(\(quoted(s))))"
        case let .number(n):
            return ".scalar(.number(\(formatDouble(n))))"
        case let .integer(i):
            return ".scalar(.number(\(i)))"
        case let .boolean(b):
            return ".scalar(.boolean(\(b)))"
        }
    }

    // MARK: - Stored properties

    /// Emit one stored property per schema field, each carrying a `didSet`
    /// that records the assignment in `_changedFields` (#2459).
    ///
    /// This is the Swift analogue of js-bao's `setValue` → `_localChanges`:
    /// `save(in:)` writes only the fields the caller actually assigned, so
    /// two devices editing different fields of the same record merge instead
    /// of clobbering. Property observers do not fire for the initializers'
    /// own assignments, which is exactly right — each init below sets
    /// `_changedFields` explicitly to what that construction path means.
    private func storedProperties(schema: ParsedSchema) -> String {
        let access = options.accessLevel
        var out = ""
        for fname in displayFieldOrder(schema) {
            guard let f = schema.fields[fname] else { continue }
            if let shared = sharedEnumName(fname, f) {
                out += sharedEnumProperties(fname, f, shared: shared)
                continue
            }
            if let def = jsonDef(fname, f) {
                out += jsonFieldProperties(fname, f, def: def)
                continue
            }
            // A deprecated field is still read and written; its property says so.
            if f.deprecated { out += "    @available(*, deprecated)\n" }
            out += "    \(access) var \(propName(fname)): \(swiftStoredType(f, fieldName: fname)) {\n"
            out += "        didSet { \(assignmentRecord(fname, f)) }\n"
            out += "    }\n"
        }
        return out
    }

    /// What a property's `didSet` records: the field is changed, and a
    /// read-defaulted field's value is the caller's, not a supplied default.
    private func assignmentRecord(_ fname: String, _ f: ParsedField) -> String {
        guard readDefaultedLiteral(fname, f) != nil else { return "_changedFields.insert(\(wireKey(fname, f)))" }
        return "_changedFields.insert(\(wireKey(fname, f))); _suppliedDefaults.remove(\(wireKey(fname, f)))"
    }

    // MARK: - Change tracking (#2459)

    /// Emit the non-persisted `_changedFields` set plus `discardChanges()`.
    /// Mirrors js-bao's `_localChanges` / `discardChanges()`: the write
    /// facade passes the set to the runtime, which writes only those fields
    /// when the record already exists.
    private func changeTrackingMembers(schema: ParsedSchema) -> String {
        let access = options.accessLevel
        var out = ""
        out += "    /// Fields assigned since this value was constructed or read\n"
        out += "    /// from the store — js-bao's `_localChanges`. `save(in:)` writes\n"
        out += "    /// only these when the record already exists, so a save built\n"
        out += "    /// from a stale read can't clobber another device's concurrent\n"
        out += "    /// edit to a field you never touched. A record built through an\n"
        out += "    /// initializer starts with every field it carries marked changed\n"
        out += "    /// (it's new data); one read back out of the store starts clean.\n"
        out += "    /// Inserting a record that doesn't exist yet always writes every\n"
        out += "    /// field, whatever this holds.\n"
        out += "    /// Not part of the record's persisted/equatable identity.\n"
        out += "    \(access) private(set) var _changedFields: Set<String> = []\n\n"
        if hasReadDefaultedFields(schema) {
            out += "    /// The fields whose value this model supplied from their `default`\n"
            out += "    /// rather than read or were given (#6304): a field the record held\n"
            out += "    /// no value of its kind for, an initializer parameter left out, a\n"
            out += "    /// decoded key that held none. `primitiveValues()` leaves them out,\n"
            out += "    /// so no write sends a default the model filled in; assigning the\n"
            out += "    /// field, or `markAllChanged()`, makes its value the caller's.\n"
            out += "    /// Not part of the record's persisted/equatable identity.\n"
            out += "    \(access) private(set) var _suppliedDefaults: Set<String> = []\n\n"
        }
        out += "    /// Forget the pending field changes without writing them, so a\n"
        out += "    /// later `save(in:)` treats this value as unmodified. Mirrors\n"
        out += "    /// js-bao's `discardChanges()`. The field values themselves are\n"
        out += "    /// left alone — re-read the record to get the stored ones back.\n"
        out += "    \(access) mutating func discardChanges() {\n"
        out += "        _changedFields = []\n"
        out += "    }\n\n"
        out += "    /// Mark every field this record carries as changed, so the next\n"
        out += "    /// `save(in:)` writes all of them even if nothing was assigned.\n"
        out += "    /// The counterpart to `discardChanges()`.\n"
        out += "    ///\n"
        out += "    /// Use it to force a whole-record write: saving a record you READ\n"
        out += "    /// out of the store into another document that already holds it is\n"
        out += "    /// an update with an empty change set, so it writes nothing. Call\n"
        out += "    /// this first when you mean \"copy the whole record over\":\n"
        out += "    ///\n"
        out += "    ///     var copy = try Model.find(id)!\n"
        out += "    ///     copy.markAllChanged()\n"
        out += "    ///     try copy.save(in: otherDocId)\n"
        out += "    ///\n"
        out += "    /// Every field it writes wins last-writer-wins against a concurrent\n"
        out += "    /// remote edit to that field, which is the cost of a full copy.\n"
        out += "    \(access) mutating func markAllChanged() {\n"
        if hasReadDefaultedFields(schema) { out += "        _suppliedDefaults = []\n" }
        out += "        _changedFields = Set(primitiveValues().keys)\n"
        out += "    }\n"
        return out
    }

    /// The local an initializer reads a read-defaulted field's stored value
    /// of the field's kind into: `_<storage>`, which no field can be named.
    private func fitLocal(_ fname: String, _ f: ParsedField) -> String {
        "_" + (sharedEnumName(fname, f) == nil ? fname : Self.rawPropertyName(fname))
    }

    /// Whether the model has a read-defaulted field, and so tracks the
    /// defaults it supplied (`_suppliedDefaults`).
    private func hasReadDefaultedFields(_ schema: ParsedSchema) -> Bool {
        schema.fieldOrder.contains { name in schema.fields[name].map { readDefaultedLiteral(name, $0) != nil } ?? false }
    }

    /// The lines that record in `_suppliedDefaults` each read-defaulted field
    /// whose value the model supplied from its default (#6304): where
    /// `value(name, field)`, the value the caller or the store gave, is
    /// `nil`. `required` takes required fields too, whose initializer
    /// parameter is never omitted.
    private func suppliedDefaults(
        schema: ParsedSchema, required: Bool, _ value: (String, ParsedField) -> String
    ) -> String {
        var out = ""
        for fname in displayFieldOrder(schema) where fname != "id" {
            guard let f = schema.fields[fname], readDefaultedLiteral(fname, f) != nil, required || !f.required else { continue }
            out += "        if \(value(fname, f)) == nil { _suppliedDefaults.insert(\(wireKey(fname, f))) }\n"
        }
        return out
    }

    /// The line that marks a constructed or decoded record's fields changed:
    /// every field it carries, but a default the model supplied (#6304).
    private func changedFieldsSeed(schema: ParsedSchema) -> String {
        hasReadDefaultedFields(schema)
            ? "        self._changedFields = Set(primitiveValues().keys).subtracting(_suppliedDefaults)\n"
            : "        self._changedFields = Set(primitiveValues().keys)\n"
    }

    /// Emit an explicit `init(from:)` so a decoded value is treated like a
    /// constructed one: every decoded field counts as a change. The
    /// compiler's synthesized decode would leave `_changedFields` at its
    /// empty default, and a decoded record would then silently save nothing
    /// over an existing record (#2459). `encode(to:)` stays synthesized.
    private func codableDecodeInit(schema: ParsedSchema) -> String {
        let access = options.accessLevel
        var out = ""
        out += "    /// Decode a record. A decoded value is treated like a\n"
        out += "    /// constructed one — every decoded field is marked changed, so\n"
        out += "    /// `save(in:)` writes all of them.\n"
        out += "    \(access) init(from decoder: Decoder) throws {\n"
        out += "        let container = try decoder.container(keyedBy: CodingKeys.self)\n"
        for fname in displayFieldOrder(schema) {
            guard let f = schema.fields[fname] else { continue }
            let storage = storageName(fname, f)
            // A field with a literal default reads it, and never throws, for a
            // key that is missing, null or of another kind (#6304).
            if let literal = readDefaultedLiteral(fname, f) {
                out += "        let \(fitLocal(fname, f)) = container.fittingValue(forKey: .\(storage), as: \(swiftFieldType(f.type)))?.\(fittingAccessor(f.type))\n"
                out += "        self.\(storage) = \(fitLocal(fname, f)) ?? \(literal)\n"
                continue
            }
            let stored = swiftStoredType(f, fieldName: fname)
            let base = stored.hasSuffix("?") ? String(stored.dropLast()) : stored
            let call = stored.hasSuffix("?") ? "decodeIfPresent" : "decode"
            out += "        self.\(storage) = try container.\(call)(\(base).self, forKey: .\(storage))\n"
        }
        out += "        self.related = .empty\n"
        out += suppliedDefaults(schema: schema, required: true) { name, f in fitLocal(name, f) }
        out += changedFieldsSeed(schema: schema)
        out += "    }\n"
        return out
    }

    /// Map a TOML field type to the user-facing Swift type. `id` and
    /// any `required: true` field is non-optional; everything else is
    /// optional. `id` always becomes `String` (PrimitiveRecord exposes
    /// it as `record.id`).
    private func swiftStoredType(_ f: ParsedField, fieldName: String) -> String {
        // A JSON field is always Optional; `required` is checked at save (#5899).
        if let def = jsonDef(fieldName, f) { return "\(def.aliasName)?" }
        let base: String
        switch f.type {
        case .string, .id, .date: base = "String"
        case .number:              base = "Double"
        case .boolean:             base = "Bool"
        case .stringset:           base = "Set<String>"
        case .vector:              base = "[Float]"
        case .geo:                 base = "GeoPoint"
        }
        // A field with a literal default reads it whenever the record lacks
        // a value of the field's kind, so every read has one (#6304).
        let nonOptional = (f.type == .id) || f.required || (fieldName == "id") || readDefaultedLiteral(fieldName, f) != nil
        return nonOptional ? base : "\(base)?"
    }

    // MARK: - Designated init

    private func designatedInit(schema: ParsedSchema) -> String {
        let access = options.accessLevel
        var lines: [String] = []
        for fname in displayFieldOrder(schema) {
            guard let f = schema.fields[fname] else { continue }
            let type = parameterType(f, fieldName: fname)
            let isOptional = type.hasSuffix("?")
            // No defaults for non-optional `id` (caller must provide one).
            // Required non-id fields also have no default — matches the
            // demo's hand-written init shape.
            let suffix: String
            if isOptional {
                suffix = " = nil"
            } else {
                suffix = ""
            }
            lines.append("        \(propName(fname)): \(type)\(suffix)")
        }
        var out = "    \(access) init(\n"
        out += lines.joined(separator: ",\n")
        out += "\n    ) {\n"
        for fname in displayFieldOrder(schema) {
            guard let f = schema.fields[fname] else { continue }
            out += "        self.\(storageName(fname, f)) = \(parameterValue(f, fieldName: fname))\n"
        }
        out += "        self.related = .empty\n"
        // A constructed record is new data: every field it carries counts as
        // a change, matching js-bao's `new Model({...})` (#2459).
        out += suppliedDefaults(schema: schema, required: false) { name, _ in propName(name) }
        out += changedFieldsSeed(schema: schema)
        out += "    }\n"
        return out
    }

    // MARK: - init?(record:)

    private func recordInit(schema: ParsedSchema) -> String {
        let access = options.accessLevel
        var out = "    \(access) init?(record: PrimitiveRecord) {\n"

        // Required guards for non-`id` required fields (id comes from
        // record.id and is always present).
        var guards: [String] = []
        for fname in displayFieldOrder(schema) {
            guard let f = schema.fields[fname] else { continue }
            if fname == "id" { continue }
            if readDefaultedLiteral(fname, f) != nil {
                // A field the db3's held revision clears cannot read as unset
                // from a non-optional property, so the record is not built.
                guards.append("!record.isCleared(\(wireKey(fname, f)))")
            } else if f.required, jsonDef(fname, f) == nil {
                guards.append("let \(storageName(fname, f)) = \(recordReadExpression(fname, f))")
            }
        }
        if !guards.isEmpty {
            out += "        guard "
            out += guards.joined(separator: ",\n              ")
            out += "\n        else { return nil }\n"
        }
        for fname in displayFieldOrder(schema) where fname != "id" {
            guard let f = schema.fields[fname], readDefaultedLiteral(fname, f) != nil else { continue }
            out += "        let \(fitLocal(fname, f)) = record.fittingValue(\(wireKey(fname, f)), as: \(swiftFieldType(f.type)))?.\(fittingAccessor(f.type))\n"
        }
        // Assignments
        for fname in displayFieldOrder(schema) {
            guard let f = schema.fields[fname] else { continue }
            if fname == "id" {
                out += "        self.id = record.id\n"
                continue
            }
            let storage = storageName(fname, f)
            if let def = jsonDef(fname, f) {
                out += jsonFieldRead(fname, def: def, text: "record[\(wireKey(fname, f))]?.asString")
            } else if let literal = readDefaultedLiteral(fname, f) {
                out += "        self.\(storage) = \(fitLocal(fname, f)) ?? \(literal)\n"
            } else if f.required {
                // Hoisted from the guard
                out += "        self.\(storage) = \(storage)\n"
            } else {
                out += "        self.\(storage) = \(recordReadExpression(fname, f))\n"
            }
        }
        out += "        self.related = .empty\n"
        // Read back from the store: nothing is pending. A later `save(in:)`
        // writes only what the caller assigns from here on (#2459).
        out += "        self._changedFields = []\n"
        out += suppliedDefaults(schema: schema, required: true) { name, f in fitLocal(name, f) }
        out += "    }\n"
        return out
    }

    /// The expression that reads one field out of a `PrimitiveRecord`: the
    /// stored value, or, for a field with a literal `default`, the default
    /// where the record does not hold the field (js-bao's getter fills only
    /// a field the record lacks; a stored `null` reads `nil`).
    private func recordReadExpression(_ fname: String, _ f: ParsedField) -> String {
        let read = "record[\(wireKey(fname, f))]?.\(asAccessor(f.type))"
        guard let literal = readDefaultLiteral(f) else { return read }
        return "record.holds(\(wireKey(fname, f))) == false ? \(literal) : \(read)"
    }

    /// The Swift literal a read fills a string set with when the stored
    /// record does not hold it: its default members. `nil` for any other
    /// field; a scalar field's default is ``readDefaultedLiteral(_:_:)``.
    private func readDefaultLiteral(_ f: ParsedField) -> String? {
        guard f.type == .stringset, let members = f.stringSetDefault else { return nil }
        return "Set([\(members.map { stringLiteral($0) }.joined(separator: ", "))])"
    }

    /// Whether a field is read-defaulted, as the shared field grammar's
    /// `isReadDefaultedField` decides it for the web model and the db3 (#6304),
    /// and the Swift literal of its default when it is: a `string`, `number`,
    /// `boolean`, `date` or `id` field other than the record's `id`, not a
    /// JSON field, whose `default` is a literal of its own type. A string
    /// default that starts with `$` is no literal: `$name` names a generator,
    /// and creates resolve an escaped `$$` differently (#6304, edge case E2).
    /// A `date` default is its ISO string. A read-defaulted
    /// field is stored non-optional: every read answers its default where the
    /// record lacks a value of the field's kind.
    private func readDefaultedLiteral(_ fname: String, _ f: ParsedField) -> String? {
        guard fname != "id", jsonDef(fname, f) == nil else { return nil }
        let literalString = { (s: String) in !s.hasPrefix("$") }
        switch (f.type, f.defaultLiteral) {
        case let (.string, .string(s)?) where literalString(s), let (.id, .string(s)?) where literalString(s):
            return stringLiteral(s)
        case let (.date, .string(s)?) where literalString(s):
            return Self.isoDate(s).map(stringLiteral)
        case let (.number, .number(n)?) where n.isFinite:
            return formatDouble(n)
        case let (.number, .integer(i)?):
            return "\(i)"
        case let (.boolean, .boolean(b)?):
            return "\(b)"
        default:
            return nil
        }
    }

    /// The ISO-8601 forms a date default is read in: a calendar date,
    /// optionally followed by a `T`- or space-separated `HH:MM[:SS[.fff]]`
    /// time and a `Z` or `±HH[:]MM` offset. The whole string must match.
    private static let isoDatePattern = try! NSRegularExpression(
        pattern: #"^(\d{4})-(\d{2})-(\d{2})(?:[Tt ](\d{2}):(\d{2})(?::(\d{2})(?:\.(\d+))?)?(?:([Zz])|([+-])(\d{2}):?(\d{2}))?)?$"#
    )

    /// A date default as the ISO string JavaScript's `toISOString` writes
    /// for it (`2026-01-01T00:00:00.000Z`), read as the shared field
    /// grammar reads it with `Date.parse`. The whole string is read, so a
    /// time and its offset are never dropped:
    ///
    /// - a calendar date alone is UTC midnight;
    /// - a date-time with a `Z` or `±HH[:]MM` offset is that instant; a
    ///   date-time without one is local time in `timeZone`, as `Date.parse`
    ///   reads it on the machine that runs it;
    /// - fractional seconds are cut to milliseconds; `24:00` (with zero
    ///   seconds) is the next day's midnight; a day past the end of its
    ///   month rolls into the next, as `Date.parse` rolls it.
    ///
    /// `nil` for anything else, which leaves the field not read-defaulted.
    static func isoDate(_ s: String, timeZone: TimeZone = .current) -> String? {
        guard let match = isoDatePattern.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        func text(_ index: Int) -> String? {
            Range(match.range(at: index), in: s).map { String(s[$0]) }
        }
        func number(_ index: Int) -> Int? { text(index).flatMap { Int($0) } }
        guard let year = number(1), let month = number(2), let day = number(3),
              (1...12).contains(month), (1...31).contains(day)
        else { return nil }
        let hasTime = text(4) != nil
        let hour = number(4) ?? 0, minute = number(5) ?? 0, second = number(6) ?? 0
        // Milliseconds: the first three fraction digits, padded.
        let milliseconds = text(7).map { Int(String(($0 + "00").prefix(3))) ?? 0 } ?? 0
        guard hour <= 24, minute <= 59, second <= 59 else { return nil }
        if hour == 24, minute != 0 || second != 0 || text(7)?.contains(where: { $0 != "0" }) == true { return nil }

        let zone: TimeZone
        if text(8) != nil || !hasTime {
            zone = TimeZone(identifier: "UTC")!
        } else if let sign = text(9), let offsetHour = number(10), let offsetMinute = number(11) {
            guard offsetHour <= 23, offsetMinute <= 59 else { return nil }
            let seconds = (offsetHour * 3600 + offsetMinute * 60) * (sign == "-" ? -1 : 1)
            guard let fixed = TimeZone(secondsFromGMT: seconds) else { return nil }
            zone = fixed
        } else {
            zone = timeZone
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        // `Calendar` rolls an out-of-range day or a 24:00 hour into the
        // next, as `Date.parse` does.
        let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        guard let date = calendar.date(from: components) else { return nil }
        // Whole seconds from the calendar, milliseconds added as integers,
        // so no binary fraction can round the written value.
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let parts = utc.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        guard let y = parts.year, let mo = parts.month, let d = parts.day,
              let h = parts.hour, let mi = parts.minute, let se = parts.second
        else { return nil }
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ", y, mo, d, h, mi, se, milliseconds)
    }

    /// The `PrimitiveValue` accessor a read-defaulted field's fitting value
    /// is read through: `asString` for every string-valued kind.
    private func fittingAccessor(_ t: ParsedFieldType) -> String {
        switch t {
        case .number:  return "asNumber"
        case .boolean: return "asBoolean"
        default:       return "asString"
        }
    }

    /// The right `asXxx` PrimitiveValue accessor for a field type.
    /// `.date` reads as a `String` — the demo and the runtime use ISO-8601
    /// strings so dates don't need a separate Swift type. `.stringset`
    /// reads as `Set<String>?`.
    private func asAccessor(_ t: ParsedFieldType) -> String {
        switch t {
        case .string:    return "asString"
        case .number:    return "asNumber"
        case .boolean:   return "asBoolean"
        case .id:        return "asId"
        case .date:      return "asDateString"
        case .stringset: return "asStringSet"
        case .vector:    return "asVector"
        case .geo:       return "geoPoint"
        }
    }

    // MARK: - init?(row:)

    private func rowInit(schema: ParsedSchema) -> String {
        let access = options.accessLevel
        var out = "    /// Build from a SQLite-backed query row (`dynamic.query(...)`).\n"
        out += "    \(access) init?(row: [String: JSONValue]) {\n"
        // Always require id from the row.
        var guardClauses: [String] = ["let id = row[\"id\"]?.stringValue"]
        for fname in displayFieldOrder(schema) {
            guard let f = schema.fields[fname] else { continue }
            if fname == "id" { continue }
            if readDefaultedLiteral(fname, f) != nil {
                guardClauses.append("!PrimitiveRecord.isCleared(\(wireKey(fname, f)), in: row)")
            } else if f.required, jsonDef(fname, f) == nil {
                guardClauses.append("let \(storageName(fname, f)) = \(rowFieldExpression(fname, f))")
            }
        }
        out += "        guard "
        out += guardClauses.joined(separator: ",\n              ")
        out += "\n        else { return nil }\n"
        for fname in displayFieldOrder(schema) where fname != "id" {
            guard let f = schema.fields[fname], readDefaultedLiteral(fname, f) != nil else { continue }
            out += "        let \(fitLocal(fname, f)) = PrimitiveRecord.fittingValue(\(wireKey(fname, f)), as: \(swiftFieldType(f.type)), in: row)?.\(fittingAccessor(f.type))\n"
        }
        out += "        self.id = id\n"
        for fname in displayFieldOrder(schema) {
            guard let f = schema.fields[fname] else { continue }
            if fname == "id" { continue }
            let storage = storageName(fname, f)
            if let def = jsonDef(fname, f) {
                out += jsonFieldRead(fname, def: def, text: "row[\(wireKey(fname, f))]?.stringValue")
            } else if let literal = readDefaultedLiteral(fname, f) {
                out += "        self.\(storage) = \(fitLocal(fname, f)) ?? \(literal)\n"
            } else if f.required {
                out += "        self.\(storage) = \(storage)\n"
            } else {
                out += "        self.\(storage) = \(rowFieldExpression(fname, f))\n"
            }
        }
        out += "        self.related = RelatedRecords(raw: row[\"_related\"]?.objectValue ?? [:])\n"
        // Read back from the store: nothing is pending (#2459).
        out += "        self._changedFields = []\n"
        out += suppliedDefaults(schema: schema, required: true) { name, f in fitLocal(name, f) }
        out += "    }\n"
        return out
    }

    /// ``rowReadExpression(_:key:)``, or, for a field with a literal
    /// `default`, the default where the row's record does not hold the field,
    /// as ``recordReadExpression(_:_:)`` reads a record.
    private func rowFieldExpression(_ fname: String, _ f: ParsedField) -> String {
        let read = rowReadExpression(f, key: wireKey(fname, f))
        guard let literal = readDefaultLiteral(f) else { return read }
        return "PrimitiveRecord.holds(\(wireKey(fname, f)), in: row) == false ? \(literal) : \(read)"
    }

    /// The expression that reads one field out of a query row
    /// (`[String: JSONValue]`).
    ///
    /// Scalars (`string` / `number` / `id` / `date`) read through the matching
    /// `JSONValue` accessor. Two field types need a row-specific one:
    ///
    /// - **stringset**: `BaoModelQueryEngine.populateStringsetsFiltered`
    ///   writes the column back as an array of strings, so read it as
    ///   `[String]` (`stringArrayValue`) and convert to the `Set<String>` the
    ///   generated property stores.
    /// - **boolean**: SQLite has no boolean type — a boolean field is stored
    ///   as INTEGER, so the row carries `.number(0)` / `.number(1)`.
    ///   `rowBoolValue` reads either that or a real `.bool`, so the field
    ///   doesn't drop silently (optional) or abort the whole row (required).
    ///
    /// The expression returns an `Optional` of the field's storage
    /// type — caller wraps in `let prop = ...` to unwrap it.
    private func rowReadExpression(_ f: ParsedField, key: String) -> String {
        if f.type == .stringset {
            return "(row[\(key)]?.stringArrayValue).map(Set.init)"
        }
        return "row[\(key)]?.\(rowAccessor(f))"
    }

    /// The `JSONValue` accessor a row read goes through for each field type.
    /// `.stringset` does not appear here — `rowReadExpression` handles it via
    /// the `[String] → Set<String>` conversion path.
    private func rowAccessor(_ f: ParsedField) -> String {
        switch f.type {
        case .string, .id, .date: return "stringValue"
        case .number:              return "numberValue"
        case .boolean:             return "rowBoolValue"
        case .stringset:           return "stringArrayValue"  // unused; see rowReadExpression
        case .vector:              return "floatArrayValue"
        case .geo:                 return "geoPoint"
        }
    }

    // MARK: - primitiveValues()

    private func primitiveValuesFn(schema: ParsedSchema) -> String {
        let access = options.accessLevel
        var out = "    \(access) func primitiveValues() -> [String: PrimitiveValue] {\n"

        // Required fields go in the literal; optional fields are
        // appended conditionally. `id` is excluded — DynamicModel writes
        // it separately. A required read-defaulted field is appended
        // conditionally too: its value is left out while the model supplied
        // it from the default, so it never keys an upsert (#6304).
        var requiredEntries: [(String, ParsedField)] = []
        var optionalEntries: [(String, ParsedField)] = []
        for fname in displayFieldOrder(schema) {
            guard let f = schema.fields[fname] else { continue }
            if fname == "id" { continue }
            if f.required, jsonDef(fname, f) == nil, readDefaultedLiteral(fname, f) == nil {
                requiredEntries.append((fname, f))
            } else {
                optionalEntries.append((fname, f))
            }
        }

        // `values` is mutated only when there are optional fields to
        // conditionally append — emit `let` otherwise to avoid the
        // "variable 'values' was never mutated" warning in app builds.
        let storageKeyword = optionalEntries.isEmpty ? "let" : "var"
        if requiredEntries.isEmpty {
            out += "        \(storageKeyword) values: [String: PrimitiveValue] = [:]\n"
        } else {
            out += "        \(storageKeyword) values: [String: PrimitiveValue] = [\n"
            for (fname, f) in requiredEntries {
                out += "            \(wireKey(fname, f)): \(primitiveValueLiteral(f, propRef: storageName(fname, f))),\n"
            }
            out += "        ]\n"
        }
        for (fname, f) in optionalEntries {
            // String?, Double?, Bool?, Set<String>? — `if let` shorthand
            let storage = storageName(fname, f)
            // A read-defaulted field's value, unless the model supplied it
            // from its default (#6304): a write never sends a filled default,
            // so it cannot overwrite a stored value or pick an upsert's record.
            if readDefaultedLiteral(fname, f) != nil {
                out += "        if !_suppliedDefaults.contains(\(wireKey(fname, f))) { values[\(wireKey(fname, f))] = \(primitiveValueLiteral(f, propRef: storage)) }\n"
                continue
            }
            if let def = jsonDef(fname, f) {
                // The stored text while the field is unassigned, else the value's canonical text (#5899).
                let raw = propName(Self.rawPropertyName(fname))
                out += "        if let \(raw) { values[\(wireKey(fname, f))] = .string(\(raw)) } "
                    + "else if let \(storage), let text = \(def.bindingName).canonicalText(\(storage)) { values[\(wireKey(fname, f))] = .string(text) }\n"
                continue
            }
            out += "        if let \(storage) { values[\(wireKey(fname, f))] = \(primitiveValueLiteral(f, propRef: storage)) }\n"
        }
        out += "        return values\n"
        out += "    }\n"
        return out
    }

    private func primitiveValueLiteral(_ f: ParsedField, propRef: String) -> String {
        switch f.type {
        case .string:    return ".string(\(propRef))"
        case .number:    return ".number(\(propRef))"
        case .boolean:   return ".boolean(\(propRef))"
        case .id:        return ".id(\(propRef))"
        case .date:      return ".date(\(propRef))"
        case .stringset: return ".stringset(\(propRef))"
        case .vector:    return ".vector(\(propRef))"
        case .geo:       return ".geoPoint(\(propRef))"
        }
    }

    // MARK: - JSON fields (#5899)

    /// The object def a JSON field's `ref` named, `nil` for any other field.
    private func jsonDef(_ fname: String, _ f: ParsedField) -> Db3JSONRef? {
        guard fname != "id", f.type == .string else { return nil }
        return f.json
    }

    /// Whether the model has a JSON field.
    private func hasJSONFields(_ schema: ParsedSchema) -> Bool {
        schema.fieldOrder.contains { name in schema.fields[name].map { jsonDef(name, $0) != nil } ?? false }
    }

    /// A JSON field's value, typed by its def's alias, and its stored text.
    private func jsonFieldProperties(_ fname: String, _ f: ParsedField, def: Db3JSONRef) -> String {
        let access = options.accessLevel
        let prop = propName(fname)
        let raw = propName(Self.rawPropertyName(fname))
        var out = ""
        out += "    /// The `\(fname)` field as its def's type (`schemas/\(def.file).toml#\(def.name)`):\n"
        out += "    /// `nil` when the field holds no value, or text that does not decode\n"
        out += "    /// (`\(raw)` keeps it). Saving encodes an assigned value as\n"
        out += "    /// canonical JSON and validates it against the def, throwing\n"
        out += "    /// `Db3JSONValueError` and writing nothing when it does not match.\n"
        if f.required {
            out += "    /// The field is required: saving a record without a value is refused.\n"
        }
        out += "    /// `\(def.aliasName)` is declared in `Primitive.generated.swift`,\n"
        out += "    /// which `primitive functions codegen --lang swift` writes.\n"
        out += "    \(access) var \(prop): \(def.aliasName)? {\n"
        out += "        didSet {\n"
        out += "            _changedFields.insert(\(wireKey(fname, f)))\n"
        out += "            \(raw) = nil\n"
        out += "        }\n"
        out += "    }\n"
        out += "    /// The `\(fname)` field's text as read from the store, whether or\n"
        out += "    /// not it decodes; `nil` once `\(fname)` is assigned. A save that\n"
        out += "    /// did not assign `\(fname)` leaves the stored text as it is.\n"
        out += "    \(access) private(set) var \(raw): String?\n"
        return out
    }

    /// A JSON field read from `text`: the stored text, and the value it decodes to through the def's binding.
    private func jsonFieldRead(_ fname: String, def: Db3JSONRef, text: String) -> String {
        let prop = propName(fname)
        let raw = propName(Self.rawPropertyName(fname))
        var out = "        self.\(raw) = \(text)\n"
        out += "        self.\(prop) = \(def.bindingName).value(fromStored: \(text), model: Self.modelName, field: \(quoted(fname)))\n"
        return out
    }

    /// `primitiveValues()` with each assigned JSON field encoded and validated against its def: what every write door saves.
    private func validatedPrimitiveValuesFn(schema: ParsedSchema) -> String {
        let access = options.accessLevel
        var out = ""
        out += "    /// `primitiveValues()` with each JSON field assigned since the record\n"
        out += "    /// was read encoded as canonical JSON and validated against its def:\n"
        out += "    /// what every write door saves. Throws `Db3JSONValueError` when a value\n"
        out += "    /// does not match its def or JSON cannot hold it exactly.\n"
        out += "    \(access) func _validatedPrimitiveValues() throws -> [String: PrimitiveValue] {\n"
        out += "        var values = primitiveValues()\n"
        for fname in displayFieldOrder(schema) {
            guard let f = schema.fields[fname], let def = jsonDef(fname, f) else { continue }
            let prop = propName(fname)
            let raw = propName(Self.rawPropertyName(fname))
            out += "        if \(raw) == nil, let \(prop) {\n"
            out += "            values[\(wireKey(fname, f))] = .string(try \(def.bindingName).storedText(for: \(prop), model: Self.modelName, field: \(quoted(fname))))\n"
            out += "        }\n"
        }
        out += "        return values\n"
        out += "    }\n"
        return out
    }

    /// Refuse a model field named like a JSON field's `<field>Raw`, which the
    /// field generates.
    static func checkJSONFields(schemas: [ParsedSchema]) throws {
        for schema in schemas {
            for name in schema.fieldOrder {
                guard name != "id", let f = schema.fields[name], f.type == .string, let def = f.json else { continue }
                let raw = rawPropertyName(name)
                if schema.fields[raw] != nil {
                    throw CodegenError.sharedEnumNaming(message: "Model `\(schema.name)` field `\(name)` refs the object def `\(def.name)`, "
                        + "so its stored text is the generated property `\(raw)`, and field `\(raw)` takes that name. Rename one of the two fields.")
                }
            }
        }
    }

    // MARK: - Shared enums (#5896)

    /// The Swift name `primitive functions codegen --lang swift` declares a
    /// `schemas/` def under in `Primitive.generated.swift`: the def's name,
    /// with `_` appended to a Swift keyword (the CLI's `swiftDefName`). Where
    /// a collision renames the def there, that file also declares this name
    /// as an alias of the renamed one.
    static func sharedEnumTypeName(_ def: SharedEnumRef) -> String {
        Naming.swiftKeywords.contains(def.name) ? def.name + "_" : def.name
    }

    /// The name of the property that stores a ref'd field's string.
    static func rawPropertyName(_ field: String) -> String { field + "Raw" }

    /// The shared enum's Swift name for a field whose `ref` named one, `nil`
    /// for any other field. `id` is always the record's id.
    private func sharedEnumName(_ fname: String, _ f: ParsedField) -> String? {
        guard fname != "id", f.type == .string else { return nil }
        return f.sharedEnum.map(Self.sharedEnumTypeName)
    }

    /// The stored property a field's value lives in: `<field>Raw` for a
    /// ref'd field, the field's own name otherwise.
    private func storageName(_ fname: String, _ f: ParsedField) -> String {
        sharedEnumName(fname, f) == nil ? propName(fname) : propName(Self.rawPropertyName(fname))
    }

    /// An initializer parameter's type: the shared enum for a ref'd field.
    ///
    /// A field with a literal default that is not required takes an
    /// optional parameter, which stores the default when omitted or `nil`
    /// (#6304): a create may leave the field out.
    private func parameterType(_ f: ParsedField, fieldName fname: String) -> String {
        var stored = swiftStoredType(f, fieldName: fname)
        if !f.required, readDefaultedLiteral(fname, f) != nil { stored += "?" }
        guard let shared = sharedEnumName(fname, f) else { return stored }
        return stored.hasSuffix("?") ? "\(shared)?" : shared
    }

    /// What an initializer stores from its parameter.
    private func parameterValue(_ f: ParsedField, fieldName fname: String) -> String {
        let fill = f.required ? nil : readDefaultedLiteral(fname, f)
        guard sharedEnumName(fname, f) != nil else { return fill.map { "\(propName(fname)) ?? \($0)" } ?? propName(fname) }
        if f.required { return "\(propName(fname)).rawValue" }
        return "\(propName(fname))?.rawValue" + (fill.map { " ?? \($0)" } ?? "")
    }

    /// A ref'd field's stored string and its typed accessor. Membership is
    /// advisory on write (#843), so the store may hold any string: it is
    /// kept as read and written back as is, and the accessor reads `nil`
    /// for a value outside the enum.
    private func sharedEnumProperties(_ fname: String, _ f: ParsedField, shared: String) -> String {
        let access = options.accessLevel
        let raw = propName(Self.rawPropertyName(fname))
        let stored = swiftStoredType(f, fieldName: fname)
        var out = ""
        out += "    /// The `\(fname)` field as stored: any string, one of `\(shared)`'s\n"
        out += "    /// values or not. Assign `\(fname)` to change it.\n"
        out += "    \(access) private(set) var \(raw): \(stored) {\n"
        out += "        didSet { \(assignmentRecord(fname, f)) }\n"
        out += "    }\n"
        out += "    /// The `\(fname)` field as the shared enum `\(shared)`: `nil` when the\n"
        out += "    /// field is absent or holds a value outside the enum (`\(raw)`\n"
        out += "    /// keeps the string). Assigning stores the case's raw value.\n"
        let nonOptional = !stored.hasSuffix("?")
        if f.required {
            out += "    /// Assigning `nil` leaves the stored value unchanged, since the\n"
            out += "    /// field is required.\n"
        } else if nonOptional {
            out += "    /// Assigning `nil` leaves the stored value unchanged, since the\n"
            out += "    /// field reads its default when it holds no value.\n"
        }
        out += "    /// `\(shared)` is declared in `Primitive.generated.swift`, which\n"
        out += "    /// `primitive functions codegen --lang swift` writes.\n"
        // A deprecated field is still read and written; its typed accessor says so (#6021).
        if f.deprecated { out += "    @available(*, deprecated)\n" }
        out += "    \(access) var \(propName(fname)): \(shared)? {\n"
        // The getter builds the case from context (`.init`), never by the
        // type's name: a def may be named like a member of the model
        // (`status`), which binds first in an expression.
        if nonOptional {
            out += "        get { .init(rawValue: \(raw)) }\n"
            out += "        set { if let newValue { \(raw) = newValue.rawValue } }\n"
        } else {
            out += "        get { \(raw).flatMap { .init(rawValue: $0) } }\n"
            out += "        set { \(raw) = newValue?.rawValue }\n"
        }
        out += "    }\n"
        return out
    }

    /// A ref'd field's deprecated names beside its value set: the nested
    /// `<Field>Value`, now an alias of the shared enum (left out when a
    /// shared enum the model refs has that name, which it would shadow), and
    /// `<field>Enum`, now the typed accessor itself.
    private func sharedEnumMembers(_ fname: String, shared: String, values: [String], omitAlias: Bool) -> String {
        let access = options.accessLevel
        var out = ""
        if !omitAlias {
            out += "    /// The `\(fname)` field's values are the shared enum `\(shared)`.\n"
            out += "    @available(*, deprecated, renamed: \(quoted(shared)))\n"
            out += "    \(access) typealias \(Naming.enumTypeName(forField: fname)) = \(shared)\n\n"
        }
        let setLit = values.map { quoted($0) }.joined(separator: ", ")
        out += "    /// The raw `enum` value set for `\(fname)`, in declaration order.\n"
        out += "    \(access) static let allowed\(Naming.pascalCase(fname))Values: Set<String> = [\(setLit)]\n\n"
        out += "    /// `\(fname)`, which is now typed by `\(shared)`.\n"
        out += "    @available(*, deprecated, renamed: \(quoted(fname)))\n"
        out += "    \(access) var \(Naming.escapeIfReserved(fname + "Enum")): \(shared)? {\n"
        out += "        \(propName(fname))\n"
        out += "    }\n\n"
        return out
    }

    /// Refuse a model whose own names would take or shadow what a ref'd
    /// field generates: a field named like its `<field>Raw`, a nested type
    /// the model declares (`CodingKeys`, the upsert-name enums, an inline
    /// enum's `<Field>Value`) or a model type of the run named like the
    /// shared enum. Inside the model a nested type binds before the
    /// module's, so the field would name the wrong type.
    static func checkSharedEnums(schemas: [ParsedSchema]) throws {
        let modelTypes = Dictionary(schemas.map { ($0.swiftName, $0.name) }, uniquingKeysWith: { first, _ in first })
        for schema in schemas {
            let refs = schema.fieldOrder.compactMap { name -> (field: String, def: SharedEnumRef, swift: String)? in
                guard name != "id", let f = schema.fields[name], f.type == .string, let def = f.sharedEnum else { return nil }
                return (name, def, sharedEnumTypeName(def))
            }
            guard !refs.isEmpty else { continue }
            let (upsertFields, constraints) = upsertNames(schema: schema)
            // What `relationshipAccessors` declares for each relationship: its
            // accessor, `related<Name>` and `include<Name>`.
            let relationshipMembers = schema.relationships.filter { rel in rel.descriptor.properties.contains { $0.0 == "model" } }.flatMap { rname, _ in
                [rname, "related" + Naming.pascalCase(rname), "include" + Naming.pascalCase(rname)].map { (name: rname, member: $0) }
            }
            let always = ["CodingKeys"] + (upsertFields.isEmpty ? [] : ["UniqueField"]) + (constraints.isEmpty ? [] : ["UniqueConstraint"])
            for ref in refs {
                let source = "schemas/\(ref.def.file).toml#\(ref.def.name)"
                let raw = rawPropertyName(ref.field)
                if schema.fields[raw] != nil {
                    throw CodegenError.sharedEnumNaming(message: "Model `\(schema.name)` field `\(ref.field)` refs the shared enum `\(ref.def.name)`, "
                        + "so its stored string is the generated property `\(raw)`, and field `\(raw)` takes that name. Rename one of the two fields.")
                }
                if let relationship = relationshipMembers.first(where: { $0.member == raw }) {
                    throw CodegenError.sharedEnumNaming(message: "Model `\(schema.name)` field `\(ref.field)` refs the shared enum `\(ref.def.name)`, "
                        + "so its stored string is the generated property `\(raw)`, and relationship `\(relationship.name)` generates `\(raw)` too. "
                        + "Rename the field or the relationship.")
                }
                if let model = modelTypes[ref.swift] {
                    throw CodegenError.sharedEnumNaming(message: "Model `\(schema.name)` field `\(ref.field)` refs the shared enum `\(ref.def.name)` (\(source)), "
                        + "whose Swift name is the generated model type of `\(model)`. Rename the def, or set the model's class_name.")
                }
                if ref.swift == SwiftEmitter.barrelTypeName {
                    throw CodegenError.sharedEnumNaming(message: "Model `\(schema.name)` field `\(ref.field)` refs the shared enum `\(ref.def.name)` (\(source)), "
                        + "whose Swift name is the registration barrel's `\(SwiftEmitter.barrelTypeName)`. Rename the def.")
                }
                if always.contains(ref.swift) {
                    throw CodegenError.sharedEnumNaming(message: "Model `\(schema.name)` declares the nested type `\(ref.swift)`, which shadows the shared enum "
                        + "`\(ref.def.name)` (\(source)) that field `\(ref.field)` refs. Rename the def.")
                }
                for name in schema.fieldOrder {
                    guard let f = schema.fields[name], f.sharedEnum == nil, f.enumValues?.isEmpty == false,
                          Naming.enumTypeName(forField: name) == ref.swift else { continue }
                    throw CodegenError.sharedEnumNaming(message: "Model `\(schema.name)` field `\(name)` declares the nested type `\(ref.swift)`, which shadows "
                        + "the shared enum `\(ref.def.name)` (\(source)) that field `\(ref.field)` refs. Rename the field or the def.")
                }
            }
        }
    }

    /// The registration barrel's type, which a shared enum cannot be named.
    static let barrelTypeName = "GeneratedModels"

    // MARK: - Helpers

    private func propName(_ s: String) -> String {
        Naming.escapeIfReserved(s)
    }

    private func quoted(_ s: String) -> String {
        // Conservative: the field/model names that survive TOML parsing
        // can't contain `"` or `\`, so a verbatim wrap is safe.
        return "\"\(s)\""
    }

    /// `s` as a Swift string literal, for a value a schema declares (a
    /// default), which may hold any character.
    private func stringLiteral(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20 || scalar.value == 0x7F:
                out += "\\u{\(String(scalar.value, radix: 16))}"
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    private func formatDouble(_ d: Double) -> String {
        if d.isFinite, d == d.rounded(), abs(d) < 1e16 {
            return "\(Int64(d))"
        }
        return "\(d)"
    }
}

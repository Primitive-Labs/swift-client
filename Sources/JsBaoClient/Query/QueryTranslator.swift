import Foundation

/// Translates MongoDB-style DocumentFilter into SQL WHERE clauses.
///
/// Supports: $eq, $ne, $gt, $gte, $lt, $lte, $in, $nin,
///           $containsText, $startsWith, $endsWith, $exists, $and, $or,
///           $contains (stringset-only)
///
/// Stringset fields need special handling because the SQLite mirror
/// stores them as a comma-joined CSV string in a TEXT column. The
/// translator detects stringset columns via the `stringsetFields`
/// set passed by the engine and routes `$contains` through a
/// delimiter-padded LIKE so we get boundary-safe membership checks.
public struct QueryTranslator {

    /// Translate a DocumentFilter into a SQL WHERE clause and parameter bindings.
    /// Returns (whereClause, parameters). The whereClause does NOT include "WHERE".
    ///
    /// - Parameter stringsetFields: names of fields whose column stores a
    ///   comma-joined stringset. The `$contains` operator dispatches
    ///   differently for these.
    /// - Parameter stringFields: when non-nil, scalar substring operators
    ///   (`$startsWith`, `$endsWith`, `$containsText`) require their
    ///   target field to be in this set (or in `stringsetFields`).
    ///   Filters that violate the rule emit `0` (match nothing) instead
    ///   of silently running LIKE against a non-string column (which
    ///   SQLite would coerce, producing surprising matches like
    ///   `priority $startsWith "1"` matching `priority = 10`). Matches
    ///   js-bao's `DocumentQueryTranslator.ts:309` field-type gate
    ///   (which throws — and now so do we: a substring op on a
    ///   non-string/-stringset field throws `JsBaoError(.invalidArgument)`).
    ///   Nil keeps the legacy value-driven path for callers that don't
    ///   supply schema info.
    /// - Parameter fieldTypes: per-field type name (`"number"`, `"string"`,
    ///   `"stringset"`, …) used only to fill the `fieldType` detail on a
    ///   thrown substring error, mirroring js-bao's `InvalidOperatorError`.
    ///
    /// Throws `JsBaoError(.invalidArgument)` when a `$startsWith` /
    /// `$endsWith` / `$containsText` operator targets a non-string/-stringset
    /// field, is given a non-string value, exceeds 1024 characters, or when
    /// more than one substring operator is used on the same field — matching
    /// js-bao's `DocumentQueryTranslator` throw points.
    public static func translate(
        _ filter: DocumentFilter,
        stringsetFields: Set<String> = [],
        stringFields: Set<String>? = nil,
        fieldTypes: [String: String]? = nil,
        tableName: String? = nil
    ) throws -> (String, [Any]) {
        try translate(
            filter, stringsetFields: stringsetFields, stringFields: stringFields,
            fieldTypes: fieldTypes, tableName: tableName, viewTable: nil
        )
    }

    /// Translate a filter over a format-3 document's `record_log_view` (the
    /// view mode): the statement the room runs for the same filter, so a field
    /// nobody declared answers too. A field is read from the record's JSON
    /// (`json_extract(_data, '$.<field>')`, `id` as `_id` and `type` as
    /// `_type`) and the stored JSON type decides a comparison: `["n": 5]`
    /// matches a stored 5 and not a stored `"5"`. String-set membership
    /// (`$contains`, `$all`, `$size`) reads the array the record holds with
    /// `json_each`, so it matches nothing on a field that holds no array, and a
    /// substring operator on an array matches its members. An array value is
    /// `$in`. A field name that is not an identifier, or an operator the
    /// grammar lacks, throws `JsBaoError(.invalidArgument)` before any SQL is
    /// built. js-bao's `JsonQueryTranslator` with `stringSets: "json_each"`.
    ///
    /// `memberIndexTable` names the device table a field's members are kept in
    /// (a member index placed on the device), or `nil` for a
    /// field with none: `$contains` on such a field is a rowid probe of the
    /// table, binding the member alone as the `_data` statement does.
    ///
    /// `textIndex` is the text index a top-level `$search` reads: it
    /// keeps the rows whose rowid the index matches, binding the MATCH text
    /// (``RecordLogTextSearch``). A `$search` inside `$and` or `$or` throws
    /// `JsBaoError(.invalidArgument)`; one with no `textIndex` throws
    /// `JsBaoError(.queryIndexNotOnDevice)` naming `model`.
    ///
    /// `vectorIndex` is the vector index a top-level `$near` reads: it
    /// keeps the `$near`'s rows (`rowid IN` its nearest rows), binding the
    /// query vector. A `$near` with no `vectorIndex`, or inside `$and` or
    /// `$or`, throws as ``RecordLogViewReader/nearIndex(_:_:)`` refuses it.
    ///
    /// `geo` is the read's geo index access (#6589): a `$geoWithin` keeps the
    /// rows its R*Tree's candidates hold inside the shape, each checked
    /// exactly on the stored doubles; a top-level `$geoNear` keeps its `k`
    /// nearest rows. Their candidate counts and `$geoNear`'s widening run
    /// once the statement is built, through `geo`'s runner, so a read
    /// translating its filter more than once runs each once. With no `geo`,
    /// either operator is refused `.queryIndexNotOnDevice`; a filter without
    /// one is translated as it was.
    static func translateView(
        _ filter: DocumentFilter, table: String = "record_log_view", memberIndexTable: ((String) -> String?)? = nil,
        textIndex: ViewTextIndex? = nil, vectorIndex: RecordLogNearSearch.Read? = nil, model: String? = nil,
        geo: RecordLogGeoRead? = nil, condition: Bool = false
    ) throws -> (String, [Any]) {
        let translation = geo.map { GeoTranslation(read: $0, model: model ?? "the model") }
        let (clause, params) = try translate(
            filter, stringsetFields: [], stringFields: nil, fieldTypes: nil, tableName: nil, viewTable: table,
            memberIndexTable: memberIndexTable,
            search: ViewSearch(index: textIndex, vector: vectorIndex, model: model ?? "the model", nested: false, geo: translation),
            condition: condition
        )
        guard let translation else { return (clause, params) }
        return (clause, try translation.settle(params, table: table))
    }

    /// The text index a view read's `$search` reads: its FTS5 table,
    /// its fields in index order (column `f<i>` keeps field `i`) and a
    /// positive weight per field, in the same order.
    struct ViewTextIndex: Equatable, Sendable {
        var table: String
        var fields: [String]
        var weights: [Double]
    }

    /// How a view translation answers a `$search` key: the index it reads,
    /// the model a refusal names, and whether the filter is a branch of
    /// `$and` or `$or`.
    private struct ViewSearch {
        var index: ViewTextIndex?
        /// The vector index a `$near` reads.
        var vector: RecordLogNearSearch.Read? = nil
        var model: String
        var nested: Bool
        /// The read's geo index access, with this statement's pending probes (#6589).
        var geo: GeoTranslation? = nil
    }

    /// `translate`, reading fields from `viewTable`'s `_data` when it is set.
    private static func translate(
        _ filter: DocumentFilter,
        stringsetFields: Set<String>,
        stringFields: Set<String>?,
        fieldTypes: [String: String]?,
        tableName: String?,
        viewTable: String?,
        memberIndexTable: ((String) -> String?)? = nil,
        search: ViewSearch? = nil,
        condition: Bool = false
    ) throws -> (String, [Any]) {
        var conditions: [String] = []
        var params: [Any] = []
        var branch = search
        branch?.nested = true

        for (key, value) in filter {
            if key == RecordLogTextSearch.key, let viewTable, let search {
                // A text search keeps the rows its index matches (#5223).
                if search.nested {
                    throw JsBaoError(
                        code: .invalidArgument,
                        message: "$search is allowed only at the top level of a filter: it combines with the rest of the filter by AND"
                    )
                }
                guard let index = search.index else { throw RecordLogTextSearch.notOnDevice(model: search.model) }
                let match = try RecordLogTextSearch.match(try RecordLogTextSearch.parse(value), indexFields: index.fields)
                let fts = quoted(index.table)
                conditions.append("\(viewTable).rowid IN (SELECT rowid FROM \(fts) WHERE \(fts) MATCH ?)")
                params.append(match)
            } else if key == RecordLogNearSearch.key, viewTable != nil, let search {
                // A count, a filter and an aggregate keep the `$near`'s rows (#5230).
                if search.nested { throw RecordLogNearSearch.nested() }
                guard let read = search.vector else {
                    throw RecordLogNearSearch.notOnDevice(model: search.model, field: value["field"]?.stringValue ?? "")
                }
                let rows = try RecordLogViewReader.nearRows(read, memberIndexTable: memberIndexTable, model: search.model)
                conditions.append("record_log_view.rowid IN (SELECT rowid FROM (\(rows.sql)))")
                params.append(contentsOf: rows.params.map { $0 as Any })
            } else if key == "$geoNear", let viewTable, let search {
                // A count, a filter and an aggregate keep the `$geoNear`'s k rows (#6589).
                if search.nested { throw RecordLogGeoSearch.nestedNear() }
                try RecordLogGeoSearch.judgeNearPlacement(filter, sorted: false)
                let rows = try geoNearRows(value, table: viewTable, memberIndexTable: memberIndexTable, model: search.model, geo: search.geo)
                conditions.append("\(viewTable).rowid IN (SELECT rowid FROM (\(rows.sql)))")
                params.append(contentsOf: rows.params)
            } else if key == "$and", let arr = subFilters(value) {
                let sub = try arr.map { try translate($0, stringsetFields: stringsetFields, stringFields: stringFields, fieldTypes: fieldTypes, tableName: tableName, viewTable: viewTable, memberIndexTable: memberIndexTable, search: branch, condition: condition) }
                let joined = sub.map { "(\($0.0))" }.joined(separator: " AND ")
                if !joined.isEmpty {
                    conditions.append("(\(joined))")
                    for s in sub { params.append(contentsOf: s.1) }
                }
            } else if key == "$or", let arr = subFilters(value) {
                let sub = try arr.map { try translate($0, stringsetFields: stringsetFields, stringFields: stringFields, fieldTypes: fieldTypes, tableName: tableName, viewTable: viewTable, memberIndexTable: memberIndexTable, search: branch, condition: condition) }
                let joined = sub.map { "(\($0.0))" }.joined(separator: " OR ")
                if !joined.isEmpty {
                    conditions.append("(\(joined))")
                    for s in sub { params.append(contentsOf: s.1) }
                }
            } else if let ops = value.objectValue {
                // Operator expression: { "field": { "$gt": 5 } }.
                //
                // Validate "at most one substring op per field" BEFORE the
                // per-op loop. Swift processes each field operator
                // independently, so the loop alone can't enforce js-bao's
                // `DocumentQueryTranslator.ts:296-303` rule — hoist it here.
                let present = substringOpNames.filter { ops.keys.contains($0) }
                if present.count > 1 {
                    let type = fieldTypeName(
                        key, fieldTypes: fieldTypes, stringsetFields: stringsetFields
                    )
                    throw substringError(
                        "Only one of $startsWith, $endsWith, $containsText may be used per field",
                        field: key, op: present[1], fieldType: type
                    )
                }
                for (op, opVal) in ops {
                    if op == "$geoWithin", let viewTable {
                        // A geo condition reads the field's geo index (#6589).
                        let within = try geoWithinCondition(
                            field: key, value: opVal, table: viewTable, model: search?.model ?? "the model", geo: search?.geo
                        )
                        conditions.append(within.sql)
                        params.append(contentsOf: within.params)
                        continue
                    }
                    // A substring op on a whitespace-only value contributes
                    // NO condition (js-bao `buildLikePattern` returns null) —
                    // `translateOperator` returns nil for that case, so we
                    // skip it rather than appending a false `0` clause.
                    if let (cond, p) = try translateOperator(
                        field: key, op: op, value: opVal,
                        stringsetFields: stringsetFields,
                        stringFields: stringFields,
                        fieldTypes: fieldTypes,
                        tableName: tableName,
                        viewTable: viewTable,
                        memberIndexTable: memberIndexTable,
                        condition: condition
                    ) {
                        conditions.append(cond)
                        params.append(contentsOf: p)
                    }
                }
            } else if let viewTable {
                // Simple equality over the record's JSON; an array is `$in`.
                let field = try viewField(key)
                if case let .array(items) = value {
                    if let (cond, p) = try translateOperator(
                        field: key, op: "$in", value: .array(items), viewTable: viewTable
                    ) {
                        conditions.append(cond)
                        params.append(contentsOf: p)
                    }
                } else if value.isNull {
                    conditions.append("\(field) IS NULL")
                } else {
                    conditions.append("\(field) = ?")
                    params.append(sqlValue(value))
                }
            } else {
                // Simple equality: { "field": value }
                if value.isNull {
                    conditions.append("\(quoted(key)) IS NULL")
                } else {
                    conditions.append("\(quoted(key)) = ?")
                    params.append(sqlValue(value))
                }
            }
        }

        if conditions.isEmpty {
            return ("1=1", [])
        }
        return (conditions.joined(separator: " AND "), params)
    }

    /// Translate one `{ field: { op: value } }` operator into a SQL
    /// condition. Returns `nil` when the operator contributes no condition
    /// (a substring op on a whitespace-only value — js-bao's
    /// `buildLikePattern` null no-op). Throws `JsBaoError(.invalidArgument)`
    /// on the substring-op error cases js-bao throws on.
    private static func translateOperator(
        field: String,
        op: String,
        value: JSONValue,
        stringsetFields: Set<String> = [],
        stringFields: Set<String>? = nil,
        fieldTypes: [String: String]? = nil,
        tableName: String? = nil,
        viewTable: String? = nil,
        memberIndexTable: ((String) -> String?)? = nil,
        condition inCondition: Bool = false
    ) throws -> (String, [Any])? {
        let col = try viewTable == nil ? quoted(field) : viewField(field)
        if let viewTable, let condition = try viewOperator(
            field: field, op: op, value: value, column: col, table: viewTable, memberIndexTable: memberIndexTable,
            condition: inCondition
        ) {
            return condition
        }

        // Substring operators ($startsWith / $endsWith / $containsText)
        // share one validate-then-build path so the scalar and stringset
        // sides apply the same field-type gate, value-type check, trimming,
        // empty no-op, escaping, and oversize throw — matching js-bao's
        // `DocumentQueryTranslator.ts:308-341`.
        if let mode = SubstringPattern(operatorName: op) {
            let type = fieldTypeName(
                field, fieldTypes: fieldTypes, stringsetFields: stringsetFields
            )
            // Field-type gate (js-bao DocumentQueryTranslator.ts:308-315).
            // When the caller supplied `stringFields`, a substring op's
            // target must be a string or stringset field; otherwise throw
            // rather than let SQLite coerce a numeric/boolean column to text.
            if let stringFields,
               !stringFields.contains(field),
               !stringsetFields.contains(field) {
                throw substringError(
                    "\(op) operator is only supported for string and stringset fields, field \(field) is type \(type)",
                    field: field, op: op, fieldType: type
                )
            }
            // Value-type check (js-bao DocumentQueryTranslator.ts:316-323).
            guard let raw = value.stringValue else {
                throw substringError(
                    "\(op) operator requires a string value for field \(field)",
                    field: field, op: op, fieldType: type
                )
            }
            // Build the LIKE pattern (trims, throws on oversize). A nil
            // pattern means whitespace-only input → no condition at all.
            guard let pattern = try buildSubstringPattern(
                raw, mode: mode, field: field, op: op, fieldType: type
            ) else {
                return nil
            }
            if let viewTable {
                let like = "LIKE ? ESCAPE '\\' COLLATE NOCASE"
                // `id` and `type` are the record's key and model columns, never in its JSON.
                if viewSystemFields.contains(field) { return ("\(col) \(like)", [pattern]) }
                // The record's own JSON: a stored array matches on a member,
                // any other stored value on itself.
                let path = try viewDataPath(field, table: viewTable)
                return (
                    "((json_type(\(path)) <> 'array' AND \(col) \(like)) OR \(viewSetMember(path, "_set.value \(like)")))",
                    [pattern, pattern]
                )
            }
            if stringsetFields.contains(field) {
                return stringsetSubstringSQL(
                    field: field, pattern: pattern, tableName: tableName
                )
            }
            return ("\(col) LIKE ? ESCAPE '\\' COLLATE NOCASE", [pattern])
        }

        switch op {
        case "$eq":
            if value.isNull { return ("\(col) IS NULL", []) }
            return ("\(col) = ?", [sqlValue(value)])

        case "$ne":
            if value.isNull { return ("\(col) IS NOT NULL", []) }
            // Include NULL rows (#3166): a record that never wrote the field
            // is not equal to any value, which is what MongoDB does and what
            // js-bao does since the same release. `col != ?` alone is UNKNOWN
            // for a NULL column, so the row needs its own wing — parenthesized
            // because sibling operators on the same field AND-join.
            return ("(\(col) IS NULL OR \(col) != ?)", [sqlValue(value)])

        case "$gt":
            return ("\(col) > ?", [sqlValue(value)])
        case "$gte":
            return ("\(col) >= ?", [sqlValue(value)])
        case "$lt":
            return ("\(col) < ?", [sqlValue(value)])
        case "$lte":
            return ("\(col) <= ?", [sqlValue(value)])

        case "$in":
            if let arr = value.arrayValue, !arr.isEmpty {
                let placeholders = arr.map { _ in "?" }.joined(separator: ",")
                return ("\(col) IN (\(placeholders))", arr.map { sqlValue($0) })
            }
            return ("0", []) // empty $in matches nothing

        case "$nin":
            if let arr = value.arrayValue, !arr.isEmpty {
                // Same absent-field semantics as `$ne` above (#3166). A null
                // entry in the list means "exclude missing/null" in MongoDB;
                // binding it into `NOT IN` would make the whole comparison
                // UNKNOWN, so it is split out into an IS NOT NULL wing.
                let values = arr.filter { !$0.isNull }
                let placeholders = values.map { _ in "?" }.joined(separator: ",")
                if values.count < arr.count {
                    if values.isEmpty { return ("\(col) IS NOT NULL", []) }
                    return (
                        "(\(col) IS NOT NULL AND \(col) NOT IN (\(placeholders)))",
                        values.map { sqlValue($0) }
                    )
                }
                return (
                    "(\(col) IS NULL OR \(col) NOT IN (\(placeholders)))",
                    values.map { sqlValue($0) }
                )
            }
            return ("1", []) // empty $nin matches everything

        case "$exists":
            let exists = value.boolValue ?? true
            return (exists ? "\(col) IS NOT NULL" : "\(col) IS NULL", [])

        case "$contains":
            // Stringset membership via EXISTS against the per-field
            // junction table `{main}__{field}`. Exact equality on
            // `value`, so any member alphabet works (commas, unicode,
            // etc.). Matches js-bao's browser.js design.
            guard stringsetFields.contains(field) else {
                assertionFailure("QueryTranslator: $contains is only valid on stringset fields (got '\(field)')")
                NSLog("[QueryTranslator] WARNING: $contains on non-stringset field '\(field)' — filter dropped")
                return ("0", [])
            }
            guard let member = value.stringValue, !member.isEmpty else {
                assertionFailure("QueryTranslator: $contains requires a non-empty string value (field '\(field)')")
                return ("0", [])
            }
            guard let tableName else {
                // Engine didn't supply the main-table name — can't
                // reference the outer row's id in the EXISTS subquery.
                assertionFailure("QueryTranslator: $contains needs tableName context from the caller")
                return ("0", [])
            }
            let junction = "\(tableName)__\(field)"
            // Correlated EXISTS against the junction. Outer query is
            // `SELECT ... FROM "{tableName}"` unaliased, so we
            // reference `"{tableName}".id` directly. Also correlate on
            // `_meta_doc_id` so a shared-engine (multi-doc) query
            // can't match a different doc's junction rows whose
            // `parent_id` happens to collide. DynamicModel and
            // MultiDocModel always ensure the junction with
            // `_meta_doc_id` (via withDocIdColumn: true), so this is
            // always safe.
            return (
                """
                EXISTS (
                    SELECT 1 FROM \(quoted(junction))
                    WHERE \(quoted(junction))."parent_id" = \(quoted(tableName))."id"
                      AND \(quoted(junction))."_meta_doc_id" = \(quoted(tableName))."_meta_doc_id"
                      AND \(quoted(junction))."value" = ?
                )
                """,
                [member]
            )

        default:
            // Unknown operator: trap in debug builds so typos surface during
            // development, and in release builds fall back to "0" (matches
            // nothing). Returning "1=1" (the previous behavior) silently
            // matched all rows, which produced very confusing query results
            // when the caller had a typo.
            assertionFailure("QueryTranslator: unknown operator '\(op)' on field '\(field)'")
            NSLog("[QueryTranslator] WARNING: unknown operator '\(op)' on field '\(field)' — filter dropped")
            return ("0", [])
        }
    }

    /// Build ORDER BY clause from sort options.
    public static func buildOrderBy(_ sort: [String: Int]) -> String {
        if sort.isEmpty { return "" }
        let clauses = sort.map { (field, dir) in
            "\(quoted(field)) \(dir >= 0 ? "ASC" : "DESC")"
        }
        return "ORDER BY \(clauses.joined(separator: ", "))"
    }

    /// Build LIMIT/OFFSET clause.
    public static func buildLimitOffset(limit: Int?, offset: Int?) -> String {
        var sql = ""
        if let limit { sql += "LIMIT \(limit)" }
        if let offset { sql += " OFFSET \(offset)" }
        return sql
    }

    /// Build a full aggregation query.
    ///
    /// Group-by clauses are partitioned three ways (mirroring js-bao):
    ///   - **regular** field → plain `GROUP BY "table"."field"`;
    ///   - **stringset facet** (a `.field` whose name is a stringset) →
    ///     INNER JOIN the member junction and group by member `value`;
    ///   - **stringset membership** (`.stringSetMembership`) → LEFT JOIN
    ///     the junction on a specific value and group by a `true`/`false`
    ///     CASE on whether the member is present;
    ///   - **date period** (`.datePeriod`) → group by the bucket expression
    ///     `periodBucketSQL` emits over the field's stored text.
    ///
    /// Every group level is selected under its positional alias (`_g<i>`, `i`
    /// its index in `groupBy`) and every operation under its own (`_o<i>`, `i`
    /// its index in `operations`), so no group column shares a name with an
    /// operation, whatever its `resultKey`; `aggregationRows` turns the SQL
    /// rows into js-bao's `["group": …, <op keys>]` rows. Two levels that
    /// would share a key in `group`, or an operation whose `resultKey` is
    /// `group`, are refused here, before any SQL is built
    /// (`ambiguousGroupKeysMessage`, `reservedOperationKeyMessage`).
    ///
    /// `scopedToDocIds`, when set, scopes the query to those documents — woven into the WHERE here (not spliced by
    /// the caller) so its bind params land after any JOIN params. An empty
    /// list is a scope that admits nothing, not one that admits everything:
    /// it is what a model with no connected document of the kind being read
    /// asks for.
    public static func buildAggregation(
        tableName: String,
        options: AggregateOptions,
        stringsetFields: Set<String> = [],
        stringFields: Set<String>? = nil,
        fieldTypes: [String: String]? = nil,
        scopedToDocIds: [String]? = nil
    ) throws -> (String, [Any]) {
        if let key = ambiguousGroupKey(options.groupBy) {
            throw JsBaoError(code: .invalidArgument, message: ambiguousGroupKeysMessage(key))
        }
        if options.operations.contains(where: { $0.resultKey == groupRowKey }) {
            throw JsBaoError(code: .invalidArgument, message: reservedOperationKeyMessage)
        }

        var regularFields: [(index: Int, name: String)] = []
        var facetFields: [(index: Int, name: String)] = []
        var memberships: [(index: Int, field: String, contains: String)] = []
        var periods: [(index: Int, field: String, period: DatePeriod)] = []
        for (index, clause) in options.groupBy.enumerated() {
            switch clause {
            case let .field(name):
                if stringsetFields.contains(name) { facetFields.append((index, name)) }
                else { regularFields.append((index, name)) }
            case let .stringSetMembership(field, contains):
                memberships.append((index, field, contains))
            case let .datePeriod(field, period):
                periods.append((index, field, period))
            }
        }

        // StringSet *facet* grouping (group by a stringset field's member
        // values) only applies as a pure, single-facet group-by — mirroring
        // js-bao's `BaseModel.buildAggregationQuery`:
        //   - exactly one facet, no other clauses → facet query;
        //   - a facet combined with regular/membership clauses → js-bao falls
        //     through to its "regular" branch, which DROPS the facet field;
        //   - two or more facet fields → js-bao rejects it (a *recoverable*
        //     400, "Multiple StringSet facet fields not supported").
        // The whole aggregate surface is non-throwing (`-> [[String: JSONValue]]` at
        // every layer), so we DEGRADE here rather than crash the host app: a
        // pure single facet runs; a pure multi-facet returns no rows; anything
        // mixed drops the facet and proceeds as regular aggregation.
        if regularFields.isEmpty && memberships.isEmpty && periods.isEmpty && !facetFields.isEmpty {
            if facetFields.count == 1 {
                return try buildFacetAggregation(
                    tableName: tableName, facet: facetFields[0],
                    options: options, stringsetFields: stringsetFields,
                    stringFields: stringFields, fieldTypes: fieldTypes,
                    scopedToDocIds: scopedToDocIds
                )
            }
            // 2+ pure facet fields: unsupported shape (js-bao 400s here). Return
            // a guaranteed-empty result instead of aborting the caller.
            log.warn(
                "aggregate: grouping by multiple stringset facet fields is "
                + "unsupported (\(facetFields.map(\.name))); returning no rows. Group by a "
                + "single facet field, or combine facets with regular / "
                + "membership group-bys."
            )
            return ("SELECT NULL WHERE 0", [])
        }

        // No facet, or a facet mixed with regular/membership clauses. In the
        // mixed case the facet fields are intentionally dropped (matches
        // js-bao's regular branch); regular + membership grouping (or a global
        // rollup when both are empty) proceeds normally.
        return try buildRegularAggregation(
            tableName: tableName, regularFields: regularFields,
            memberships: memberships, periods: periods, options: options,
            stringsetFields: stringsetFields, stringFields: stringFields,
            fieldTypes: fieldTypes, scopedToDocIds: scopedToDocIds
        )
    }

    /// The `_meta_doc_id` predicate for a scope of `ids`. An EMPTY scope
    /// admits nothing (`IN ()` is not valid SQL, so it is spelled as a false
    /// predicate): a read scoped to no document answers with no rows, which is
    /// what a model whose documents of that kind have all been closed means.
    static func docScopeClause(_ table: String, _ ids: [String]) -> String {
        guard !ids.isEmpty else { return "0" }
        let placeholders = ids.map { _ in "?" }.joined(separator: ", ")
        return "\(table).\"_meta_doc_id\" IN (\(placeholders))"
    }

    /// Warn-level logger for recoverable-but-degraded aggregate shapes
    /// (e.g. an unsupported multi-facet group-by). Always emits warnings;
    /// the aggregate surface is non-throwing, so this is how those cases
    /// surface instead of an exception.
    private static let log = Logger(level: .warn, scope: "QueryTranslator")

    /// Regular field grouping (qualified) plus zero-or-more StringSet
    /// membership group keys via correlated LEFT JOINs.
    private static func buildRegularAggregation(
        tableName: String,
        regularFields: [(index: Int, name: String)],
        memberships: [(index: Int, field: String, contains: String)],
        periods: [(index: Int, field: String, period: DatePeriod)],
        options: AggregateOptions,
        stringsetFields: Set<String>,
        stringFields: Set<String>?,
        fieldTypes: [String: String]?,
        scopedToDocIds: [String]?
    ) throws -> (String, [Any]) {
        let t = quoted(tableName)
        var params: [Any] = []
        var selectClauses: [String] = []
        var groupByClauses: [String] = []
        var joinClauses: [String] = []

        // The expression `sort` orders by when it names a group key.
        var sortExpressions: [String: String] = [:]

        for (index, field) in regularFields {
            let column = "\(t).\(quoted(field))"
            selectClauses.append("\(column) AS \(quoted(positionalGroupAlias(index)))")
            groupByClauses.append(column)
            sortExpressions[field] = column
        }

        for (index, field, contains) in memberships {
            let a = quoted(membershipJoinAlias(tableName: tableName, index: index))
            let groupAlias = quoted(positionalGroupAlias(index))
            let junction = quoted("\(tableName)__\(field)")
            // Correlate on parent_id AND _meta_doc_id (shared multi-doc
            // engine) and the specific member value — at most one match
            // per record, so COUNT(*) doesn't multiply.
            joinClauses.append(
                "LEFT JOIN \(junction) AS \(a) ON \(a).\"parent_id\" = \(t).\"id\""
                + " AND \(a).\"_meta_doc_id\" = \(t).\"_meta_doc_id\""
                + " AND \(a).\"value\" = ?"
            )
            params.append(contains)
            let caseExpr = "CASE WHEN \(a).\"parent_id\" IS NOT NULL THEN 'true' ELSE 'false' END"
            selectClauses.append("\(caseExpr) AS \(groupAlias)")
            groupByClauses.append(caseExpr)
            sortExpressions[aggregationGroupKey(.stringSetMembership(field: field, contains: contains))] = groupAlias
        }

        for (index, field, period) in periods {
            let bucket = periodBucketSQL(column: "\(t).\(quoted(field))", period: period)
            let groupAlias = quoted(positionalGroupAlias(index))
            selectClauses.append("\(bucket) AS \(groupAlias)")
            groupByClauses.append(bucket)
            sortExpressions[aggregationGroupKey(.datePeriod(field: field, period: period))] = groupAlias
        }

        appendOperations(options.operations, table: t, into: &selectClauses)
        if selectClauses.isEmpty { selectClauses.append("COUNT(*) AS \"count\"") }

        var sql = "SELECT \(selectClauses.joined(separator: ", ")) FROM \(t)"
        if !joinClauses.isEmpty { sql += " " + joinClauses.joined(separator: " ") }

        // WHERE: doc-scope predicate (param after the JOIN params) then filter.
        var whereParts: [String] = []
        if let ids = scopedToDocIds { whereParts.append(docScopeClause(t, ids)) }
        var filterParts: (String, [Any])? = nil
        if let filter = options.filter, !filter.isEmpty {
            filterParts = try translate(
                filter, stringsetFields: stringsetFields,
                stringFields: stringFields, fieldTypes: fieldTypes,
                tableName: tableName
            )
        }
        if let ids = scopedToDocIds { params.append(contentsOf: ids) }
        if let (clause, fParams) = filterParts {
            whereParts.append(clause)
            params.append(contentsOf: fParams)
        }
        if !whereParts.isEmpty { sql += " WHERE " + whereParts.joined(separator: " AND ") }

        if !groupByClauses.isEmpty {
            sql += " GROUP BY \(groupByClauses.joined(separator: ", "))"
        }
        sql += aggregateOrderLimit(options, sortExpressions: sortExpressions)
        return (sql, params)
    }

    /// StringSet facet grouping: one row per distinct member value of the
    /// faceted field, with the count (and any ops) of records carrying it.
    private static func buildFacetAggregation(
        tableName: String,
        facet: (index: Int, name: String),
        options: AggregateOptions,
        stringsetFields: Set<String>,
        stringFields: Set<String>?,
        fieldTypes: [String: String]?,
        scopedToDocIds: [String]?
    ) throws -> (String, [Any]) {
        let t = quoted(tableName)
        let junction = quoted("\(tableName)__\(facet.name)")
        let member = "\(junction).\"value\""
        var params: [Any] = []
        var selectClauses: [String] = ["\(member) AS \(quoted(positionalGroupAlias(facet.index)))"]
        appendOperations(options.operations, table: t, into: &selectClauses)
        if options.operations.isEmpty { selectClauses.append("COUNT(*) AS \"count\"") }

        var sql = "SELECT \(selectClauses.joined(separator: ", ")) FROM \(junction)"
            + " INNER JOIN \(t) ON \(junction).\"parent_id\" = \(t).\"id\""
            + " AND \(junction).\"_meta_doc_id\" = \(t).\"_meta_doc_id\""

        var whereParts: [String] = []
        if let ids = scopedToDocIds { whereParts.append(docScopeClause(t, ids)) }
        var filterParts: (String, [Any])? = nil
        if let filter = options.filter, !filter.isEmpty {
            filterParts = try translate(
                filter, stringsetFields: stringsetFields,
                stringFields: stringFields, fieldTypes: fieldTypes,
                tableName: tableName
            )
        }
        if let ids = scopedToDocIds { params.append(contentsOf: ids) }
        if let (clause, fParams) = filterParts {
            whereParts.append(clause)
            params.append(contentsOf: fParams)
        }
        if !whereParts.isEmpty { sql += " WHERE " + whereParts.joined(separator: " AND ") }

        sql += " GROUP BY \(member)"
        sql += aggregateOrderLimit(options, sortExpressions: [facet.name: member])
        return (sql, params)
    }

    /// Append `count`/`sum`/`avg`/`min`/`max` SELECT clauses, qualifying
    /// each operand field with the main table `t`. Each is selected under its
    /// positional alias; `aggregationRows` puts it back under its `resultKey`.
    private static func appendOperations(
        _ operations: [AggregateOperation],
        table t: String,
        into clauses: inout [String]
    ) {
        for (index, op) in operations.enumerated() {
            let alias = quoted(positionalOperationAlias(index))
            switch op.type {
            case .count:
                clauses.append("COUNT(*) AS \(alias)")
            case .sum:
                if let field = op.field {
                    clauses.append("SUM(CAST(\(t).\(quoted(field)) AS REAL)) AS \(alias)")
                }
            case .avg:
                if let field = op.field {
                    clauses.append("AVG(CAST(\(t).\(quoted(field)) AS REAL)) AS \(alias)")
                }
            case .min:
                if let field = op.field {
                    clauses.append("MIN(\(t).\(quoted(field))) AS \(alias)")
                }
            case .max:
                if let field = op.field {
                    clauses.append("MAX(\(t).\(quoted(field))) AS \(alias)")
                }
            }
        }
    }

    /// ORDER BY + LIMIT. `sort.field` names an operation's result key first
    /// (as in js-bao, where a group field named `count` does not shadow the
    /// count), then a group key, by the expression in `sortExpressions`.
    private static func aggregateOrderLimit(
        _ options: AggregateOptions,
        sortExpressions: [String: String]
    ) -> String {
        var sql = ""
        if let sort = options.sort {
            let dir = sort.direction == -1 ? "DESC" : "ASC"
            let expression = options.operations.firstIndex { $0.resultKey == sort.field }
                .map { quoted(positionalOperationAlias($0)) }
                ?? sortExpressions[sort.field] ?? quoted(sort.field)
            sql += " ORDER BY \(expression) \(dir)"
        }
        if let limit = options.limit, limit >= 0 {
            sql += " LIMIT \(limit)"
        }
        return sql
    }

    // MARK: - Aggregate rows

    /// The key a `groupBy` level takes in a row's `group`: the field name for
    /// a plain field or a StringSet facet, `has_<field>_<contains>` for a
    /// membership check, with `field` and `contains` written as given.
    static func aggregationGroupKey(_ level: AggregateGroupBy) -> String {
        switch level {
        case let .field(name): return name
        case let .stringSetMembership(field, contains): return "has_\(field)_\(contains)"
        case let .datePeriod(field, period): return "\(field)_\(period.rawValue)"
        }
    }

    /// The expression bucketing `column` by `period`, read from the stored
    /// text with no time-zone conversion: `YYYY-MM`, `YYYY-Qn` or `YYYY`, and
    /// `NULL` for a missing value or text that does not begin `YYYY-MM`.
    /// Digits are not range-checked. The same text js-bao's `periodBucketSql`
    /// emits, so the two clients bucket the same stored strings alike.
    static func periodBucketSQL(column: String, period: DatePeriod) -> String {
        let bucket: String
        switch period {
        case .month:
            bucket = "substr(\(column), 1, 7)"
        case .quarter:
            bucket = "substr(\(column), 1, 4) || '-Q' || ((CAST(substr(\(column), 6, 2) AS INTEGER) + 2) / 3)"
        case .year:
            bucket = "substr(\(column), 1, 4)"
        }
        return "CASE WHEN \(column) GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]*' THEN \(bucket) ELSE NULL END"
    }

    /// Refuses a `.datePeriod` level whose field is not in `fields` or is not
    /// a `.date` or `.string` field, with js-bao's messages, before any SQL.
    static func validatePeriodLevels(
        _ groupBy: [AggregateGroupBy], fields: [String: FieldDescriptor]
    ) throws {
        for case let .datePeriod(field, _) in groupBy {
            guard let descriptor = fields[field] else {
                throw JsBaoError(
                    code: .invalidArgument,
                    message: "Unknown field '\(field)' in period groupBy"
                )
            }
            guard descriptor.type == .date || descriptor.type == .string else {
                throw JsBaoError(
                    code: .invalidArgument,
                    message: "Field '\(field)' is not a date or string field but used in period groupBy"
                )
            }
        }
    }

    /// The SQL alias the level at `index` of `groupBy` is selected under. It
    /// never appears in a returned row.
    static func positionalGroupAlias(_ index: Int) -> String { "_g\(index)" }

    /// The SQL alias the operation at `index` of `operations` is selected
    /// under. Disjoint from every group alias, so a custom `outputField` (even
    /// `_g0`) cannot take a group column's name. It never appears in a
    /// returned row.
    static func positionalOperationAlias(_ index: Int) -> String { "_o\(index)" }

    /// The alias the membership level at `index` joins its junction table
    /// under. Built on the model's table name and longer than it, so it can
    /// never name the main table (SQLite compares identifiers ignoring case),
    /// and never a junction (`<table>__<field>`).
    static func membershipJoinAlias(tableName: String, index: Int) -> String {
        "\(tableName)_m\(index)"
    }

    /// The row key holding the group values, so no operation may take it.
    static let groupRowKey = "group"

    /// The refusal for an operation whose `resultKey` is the row's `group`.
    static let reservedOperationKeyMessage =
        "Aggregation operation result key 'group' is reserved for the row's group values"

    /// The first group key more than one `groupBy` level would take, or nil.
    static func ambiguousGroupKey(_ groupBy: [AggregateGroupBy]) -> String? {
        var seen = Set<String>()
        for level in groupBy {
            let key = aggregationGroupKey(level)
            if !seen.insert(key).inserted { return key }
        }
        return nil
    }

    /// The refusal for two `groupBy` levels that would share one row key —
    /// js-bao's message, word for word.
    static func ambiguousGroupKeysMessage(_ key: String) -> String {
        "Ambiguous aggregation group keys: '\(key)' names more than one groupBy level"
    }

    /// The rows of a statement `buildAggregation` built, as js-bao answers
    /// them: each level's value as stored under its key in `group` (`null`
    /// for a missing value or a level the statement did not select), and every
    /// operation's value beside it under its result key, `null` when SQL had
    /// none to give.
    static func aggregationRows(
        _ sqlRows: [[String: JSONValue]],
        options: AggregateOptions
    ) -> [[String: JSONValue]] {
        sqlRows.map { sqlRow in
            var row = sqlRow
            var group: [String: JSONValue] = [:]
            for (index, level) in options.groupBy.enumerated() {
                group[aggregationGroupKey(level)] =
                    row.removeValue(forKey: positionalGroupAlias(index)) ?? .null
            }
            for (index, operation) in options.operations.enumerated() {
                let value = row.removeValue(forKey: positionalOperationAlias(index))
                if value != nil || row[operation.resultKey] == nil {
                    row[operation.resultKey] = value ?? .null
                }
            }
            row[groupRowKey] = .object(group)
            return row
        }
    }

    // MARK: - View mode

    /// The operators whose view-mode SQL differs from the column mode's, or
    /// that exist in the view mode only; `nil` for the shared ones. An
    /// operator the grammar lacks throws rather than matching nothing.
    ///
    /// With `condition` (a write condition, never a query), `$eq` with a point
    /// compares the stored point's `lat` and `lng`, and `$eqStrict` compares a
    /// boolean or a number with its JSON type (js-bao's `geoPointEquality`
    /// and `strictEquality`). Without it both answer as they always did.
    private static func viewOperator(
        field: String, op: String, value: JSONValue, column: String, table: String, memberIndexTable: ((String) -> String?)? = nil,
        condition: Bool = false
    ) throws -> (String, [Any])? {
        switch op {
        case "$eq" where condition && GeoRule.pointProblem(value) == nil:
            return try pointEquality(field: field, point: value, table: table)
        case "$eqStrict" where condition:
            return try strictEquality(field: field, value: value, table: table)
        case "$eq" where value.isNull:
            // The room binds the null, and `= NULL` matches nothing: `{ f: null }`
            // is the spelling for absent or null (the null contract, rule 1).
            return ("\(column) = ?", [NSNull()])
        case "$eq", "$ne", "$gt", "$gte", "$lt", "$lte", "$nin":
            return nil
        case "$in":
            guard value.arrayValue != nil else {
                throw viewOperatorError("$in operator requires an array value for field \(field)", field: field, op: op)
            }
            return nil
        case "$exists":
            guard let exists = value.boolValue else {
                throw viewOperatorError("$exists operator requires a boolean value for field \(field)", field: field, op: op)
            }
            // A stored null exists; only a field the record lacks does not.
            let probe = viewSystemFields.contains(field) ? column : "json_type(_data, \(viewPath(field)))"
            return (exists ? "\(probe) IS NOT NULL" : "\(probe) IS NULL", [])
        case "$contains":
            guard let member = value.stringValue else {
                throw viewOperatorError("$contains operator requires a string value for field \(field)", field: field, op: op)
            }
            // An opted-in field's members are read from its member index (#5156).
            if !viewSystemFields.contains(field), !viewReadsUnset(field), let index = memberIndexTable?(field) {
                return (viewMemberProbe(index, table: table), [member])
            }
            return (viewSetMember(try viewDataPath(field, table: table), "_set.value = ?"), [member])
        case "$notContains":
            // The stored set lacks the member: true on an array without it, and
            // on an absent, `null` or cleared field (an empty set); false on any
            // other stored value, so a guard on a field that is not a set fails.
            // Read from the record's own array, never from a member index: an
            // index holds the members present, not the records lacking one.
            if viewSystemFields.contains(field) {
                throw viewOperatorError(
                    "$notContains operator is only supported for stringset fields, field \(field) is a system field",
                    field: field, op: op
                )
            }
            guard let member = value.stringValue else {
                throw viewOperatorError("$notContains operator requires a string value for field \(field)", field: field, op: op)
            }
            let path = try viewDataPath(field, table: table)
            return (
                "(json_type(\(path)) IS NULL OR json_type(\(path)) = 'null' OR "
                    + "(json_type(\(path)) = 'array' AND NOT EXISTS (SELECT 1 FROM json_each(\(path)) AS _set WHERE _set.value = ?)))",
                [member]
            )
        case "$all":
            guard let members = value.arrayValue, members.allSatisfy({ $0.stringValue != nil }) else {
                throw viewOperatorError("$all operator requires an array of strings for field \(field)", field: field, op: op)
            }
            if members.isEmpty { return ("0", []) }
            let path = try viewDataPath(field, table: table)
            return (
                "(json_type(\(path)) = 'array' AND NOT EXISTS (SELECT 1 FROM json_each(?) AS _wanted "
                    + "WHERE _wanted.value NOT IN (SELECT value FROM json_each(\(path)))))",
                [RecordLogJSON.text(.array(members))]
            )
        case "$size":
            let comparisons = ["$eq": "=", "$ne": "!=", "$gt": ">", "$gte": ">=", "$lt": "<", "$lte": "<="]
            let entries: [(String, JSONValue)] = value.numberValue != nil
                ? [("$eq", value)]
                : (value.objectValue ?? [:]).sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
            guard !entries.isEmpty,
                  entries.allSatisfy({ comparisons[$0.0] != nil && ($0.1.numberValue?.isFinite ?? false) })
            else {
                throw viewOperatorError(
                    "$size operator requires a number, or $eq/$ne/$gt/$gte/$lt/$lte with numbers, for field \(field)",
                    field: field, op: op
                )
            }
            let path = try viewDataPath(field, table: table)
            let length = "json_array_length(\(path))"
            let compared = entries.map { "\(length) \(comparisons[$0.0]!) ?" }.joined(separator: " AND ")
            return ("(json_type(\(path)) = 'array' AND \(compared))", entries.map { sqlValue($0.1) })
        case "$startsWith", "$endsWith", "$containsText":
            return nil
        default:
            throw viewOperatorError("Unsupported operator: \(op) for field \(field)", field: field, op: op)
        }
    }

    /// `$eq` with a point in a write condition: the stored value is an object
    /// whose `lat` and `lng` equal the point's, compared as numbers (an
    /// integer-stored coordinate equals its real spelling, `-0` equals `0`).
    /// A cleared field is read at the unset path, so it matches nothing. A
    /// system field holds no point and is refused.
    private static func pointEquality(field: String, point: JSONValue, table: String) throws -> (String, [Any]) {
        if viewSystemFields.contains(field) {
            throw viewOperatorError(
                "$eq with a point compares a geo field; field \(field) is a system field", field: field, op: "$eq"
            )
        }
        try requireViewIdentifier(field)
        let data = "\(table)._data"
        let path = viewPath(field, table: table)
        return (
            "(json_type(\(data), \(path)) = 'object' AND "
                + "json_extract(\(data), \(path) || '.lat') = ? AND json_extract(\(data), \(path) || '.lng') = ?)",
            [sqlValue(point["lat"] ?? .null), sqlValue(point["lng"] ?? .null)]
        )
    }

    /// `$eqStrict` in a write condition: the stored value has the operand's
    /// JSON type and value. A boolean reads the field's `json_type` alone and
    /// binds nothing. A number matches a stored `integer` or `real` whose JSON
    /// text (`->`) is the operand's text as the store writes a number
    /// (``RecordLogJSON/text(_:)``, the writer every stored row goes through),
    /// so an unchanged number matches the number read from it, and a number
    /// spelled another way fails closed. A cleared field is read at the unset
    /// path, so it matches nothing. A system field and any other operand are
    /// refused, in js-bao's words.
    private static func strictEquality(field: String, value: JSONValue, table: String) throws -> (String, [Any]) {
        if viewSystemFields.contains(field) {
            throw viewOperatorError(
                "$eqStrict operator compares a boolean or a number field; field \(field) is a system field",
                field: field, op: "$eqStrict"
            )
        }
        try requireViewIdentifier(field)
        let data = "\(table)._data"
        let path = viewPath(field, table: table)
        switch value {
        case .bool(let flag):
            return ("json_type(\(data), \(path)) = '\(flag ? "true" : "false")'", [])
        case .number(let number) where number.isFinite:
            // `-0` equals `0`, as in js-bao, though this writer spells them apart.
            if number == 0 {
                return ("(json_type(\(data), \(path)) IN ('integer', 'real') AND (\(data) -> \(path)) IN (?, ?))", [
                    RecordLogJSON.text(.number(0)), RecordLogJSON.text(.number(-0.0)),
                ])
            }
            return (
                "(json_type(\(data), \(path)) IN ('integer', 'real') AND (\(data) -> \(path)) = ?)",
                [RecordLogJSON.text(.number(number))]
            )
        default:
            throw viewOperatorError(
                "$eqStrict operator requires a boolean or a finite number for field \(field); compare any other value with $eq",
                field: field, op: "$eqStrict"
            )
        }
    }

    /// The fields a view row keeps in its own columns.
    private static let viewSystemFields: Set<String> = ["id", "type"]

    /// The fields a view statement reads as absent from records, whatever
    /// `_data` holds (#6021): a db3's cleared and tombstoned fields. For a
    /// field `documents` names, only rows of those db3s read it as unset;
    /// any other field of `fields` is unset on every row.
    struct ViewUnset: Sendable, Equatable {
        var fields: Set<String>
        var documents: [String: [String]] = [:]
    }

    /// The fields the view statements built in this scope read as unset;
    /// `nil` (the default) leaves every statement as it was. Set by
    /// ``RecordLogViewReader`` around one model's statements.
    @TaskLocal static var viewUnset: ViewUnset?

    /// The JSON path an unset field is read at: a leading `_` is a name no
    /// record field may hold, so it never addresses a stored value.
    private static let unsetPath = "$._unset"

    /// Whether the scope's statements read `field` as unset on any row.
    static func viewReadsUnset(_ field: String) -> Bool {
        viewUnset?.fields.contains(field) ?? false
    }

    /// The JSON path of `field` in `_data` as SQL: the quoted path, or for an
    /// unset field the unset path, picked per row by its document when only
    /// some db3s clear it. `table` qualifies the document column.
    static func viewPath(_ field: String, table: String? = nil) -> String {
        guard let unset = viewUnset, unset.fields.contains(field) else { return "'$.\(field)'" }
        guard let documents = unset.documents[field] else { return "'\(unsetPath)'" }
        if documents.isEmpty { return "'$.\(field)'" }
        let column = table.map { "\($0).doc_id" } ?? "doc_id"
        let ids = documents.map { "'\($0.replacingOccurrences(of: "'", with: "''"))'" }.joined(separator: ", ")
        return "(CASE WHEN \(column) IN (\(ids)) THEN '\(unsetPath)' ELSE '$.\(field)' END)"
    }

    /// A field as the view mode reads it: `id` and `type` from their columns,
    /// any other identifier from the record's JSON. Also what a view query
    /// sorts and pages on.
    static func viewField(_ field: String) throws -> String {
        if viewSystemFields.contains(field) { return quoted("_\(field)") }
        try requireViewIdentifier(field)
        return "json_extract(_data, \(viewPath(field)))"
    }

    /// `<table>._data, '$.<field>'`: the arguments that address a field's stored JSON.
    private static func viewDataPath(_ field: String, table: String) throws -> String {
        try requireViewIdentifier(field)
        return "\(table)._data, \(viewPath(field, table: table))"
    }

    /// A record holds `?` in the set `index` keeps: a rowid probe of the member
    /// index, driven by the member, never a correlated `EXISTS`.
    static func viewMemberProbe(_ index: String, table: String = "record_log_view") -> String {
        "\(table).rowid IN (SELECT rid FROM \(quoted(index)) WHERE value = ?)"
    }

    /// True only where the stored value is an array, and then when `members`
    /// (a condition over its `json_each` rows, aliased `_set`) holds for one.
    private static func viewSetMember(_ path: String, _ members: String) -> String {
        "(json_type(\(path)) = 'array' AND EXISTS (SELECT 1 FROM json_each(\(path)) AS _set WHERE \(members)))"
    }

    /// A name goes into the statement as text, so it must be an identifier:
    /// js-bao's `assertValidIdentifier` refusal, word for word (`context` is
    /// `query field` or `query model`).
    static func requireViewIdentifier(_ name: String, context: String = "query field") throws {
        guard RecordLogSchema.isValidIdentifier(name) else {
            throw JsBaoError(
                code: .invalidArgument,
                message: "\(context): Identifier \"\(name)\" must match ^[A-Za-z_][A-Za-z0-9_]*$",
                details: [context == "query model" ? "model" : "field": .string(name)]
            )
        }
    }

    private static func viewOperatorError(_ message: String, field: String, op: String) -> JsBaoError {
        JsBaoError(code: .invalidArgument, message: message, details: ["field": .string(field), "operator": .string(op)])
    }

    // MARK: - Helpers

    /// The three substring-operator names, in the fixed order js-bao
    /// reports them (`DocumentQueryTranslator.ts:291`). Used both to
    /// detect a substring op and to pick the deterministic
    /// "second op" for the more-than-one-per-field error.
    private static let substringOpNames = ["$startsWith", "$endsWith", "$containsText"]

    /// How a substring op wraps the (already-escaped) search text as a
    /// `LIKE` pattern.
    private enum SubstringPattern {
        case startsWith, endsWith, contains

        /// Map an operator name to its pattern shape, or `nil` if the
        /// operator isn't a substring op.
        init?(operatorName op: String) {
            switch op {
            case "$startsWith":   self = .startsWith
            case "$endsWith":     self = .endsWith
            case "$containsText": self = .contains
            default:              return nil
            }
        }

        func likeValue(_ text: String) -> String {
            let e = escapeLikeStatic(text)
            switch self {
            case .startsWith: return "\(e)%"
            case .endsWith:   return "%\(e)"
            case .contains:   return "%\(e)%"
            }
        }
    }

    /// Single shared LIKE-pattern builder for both scalar and stringset
    /// substring ops. Mirrors js-bao's `buildLikePattern`
    /// (`utils/patterns.ts:8-23`): trims, returns `nil` (no-op, no
    /// condition) for whitespace-only input, **throws**
    /// `JsBaoError(.invalidArgument)` when the trimmed value exceeds 1024
    /// characters, and otherwise returns the escaped, wrapped pattern.
    /// Strictly over 1024 throws; exactly 1024 does not.
    private static func buildSubstringPattern(
        _ raw: String,
        mode: SubstringPattern,
        field: String,
        op: String,
        fieldType: String
    ) throws -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil } // js-bao buildLikePattern → null
        if trimmed.count > 1024 {
            throw substringError(
                "substring value exceeds 1024 characters",
                field: field, op: op, fieldType: fieldType
            )
        }
        return mode.likeValue(trimmed)
    }

    /// EXISTS subquery against the stringset junction table: matches
    /// when ANY member's `value` column satisfies the prepared LIKE
    /// pattern. Correlates on both `parent_id` and `_meta_doc_id` so a
    /// shared-engine multi-doc query can't match a different doc's rows.
    /// The `pattern` is already trimmed/escaped/wrapped by
    /// `buildSubstringPattern`.
    private static func stringsetSubstringSQL(
        field: String,
        pattern: String,
        tableName: String?
    ) -> (String, [Any]) {
        guard let tableName else {
            // Engine always supplies the table name; a missing one is an
            // internal wiring bug, not bad query input.
            assertionFailure("QueryTranslator: substring op on stringset needs tableName context")
            return ("0", [])
        }
        let junction = "\(tableName)__\(field)"
        let sql = """
        EXISTS (
            SELECT 1 FROM \(quoted(junction))
            WHERE \(quoted(junction))."parent_id" = \(quoted(tableName))."id"
              AND \(quoted(junction))."_meta_doc_id" = \(quoted(tableName))."_meta_doc_id"
              AND \(quoted(junction))."value" LIKE ? ESCAPE '\\' COLLATE NOCASE
        )
        """
        return (sql, [pattern])
    }

    /// Build the structured `JsBaoError(.invalidArgument)` a substring-op
    /// validation failure throws. Carries `field` / `operator` /
    /// `fieldType` in `details`, mirroring js-bao's `InvalidOperatorError`
    /// structured fields and reusing the `.invalidArgument` code the
    /// projection precedent chose for query-input errors.
    private static func substringError(
        _ message: String, field: String, op: String, fieldType: String
    ) -> JsBaoError {
        JsBaoError(
            code: .invalidArgument,
            message: message,
            details: [
                "field": .string(field),
                "operator": .string(op),
                "fieldType": .string(fieldType),
            ]
        )
    }

    /// Best-effort type name for a field, for the `fieldType` error
    /// detail. Stringset fields are tracked separately; everything else
    /// comes from the caller-supplied `fieldTypes` map (derived from the
    /// engine's column types). Falls back to `"unknown"` when no schema
    /// info was threaded through.
    private static func fieldTypeName(
        _ field: String,
        fieldTypes: [String: String]?,
        stringsetFields: Set<String>
    ) -> String {
        if stringsetFields.contains(field) { return "stringset" }
        return fieldTypes?[field] ?? "unknown"
    }

    /// `escapeLike` is a static helper on the type; the nested
    /// `SubstringPattern` enum needs a callable form without `self`.
    private static func escapeLikeStatic(_ text: String) -> String {
        escapeLike(text)
    }

    private static func quoted(_ name: String) -> String {
        "\"\(name.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    private static func escapeLike(_ text: String) -> String {
        // Escape backslash first so subsequent replacements don't double-escape.
        // The corresponding LIKE clause uses ESCAPE '\' to recognise this.
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    /// The `$and` / `$or` operand: an array of sub-filters. Anything that
    /// isn't an array of objects reads as "not a logical operator", which is
    /// what the `as? [DocumentFilter]` cast expressed before the row currency
    /// became `JSONValue` — a `$or` whose operand is a scalar falls through to
    /// the equality branch exactly as it did.
    private static func subFilters(_ value: JSONValue) -> [DocumentFilter]? {
        guard let items = value.arrayValue else { return nil }
        let objects = items.compactMap { $0.objectValue }
        return objects.count == items.count ? objects : nil
    }

    /// One filter value as a SQLite bind parameter. Booleans bind as 0/1
    /// (SQLite has no boolean type). An integral number binds as `Int64` and
    /// anything else as `Double`: only `number` fields get a REAL column, so a
    /// numeric operand compared against a `string`/`date`/`id`/`json` column
    /// (all TEXT) is converted with that column's TEXT affinity, where
    /// `CAST(5 AS TEXT)` is `'5'` but `CAST(5.0 AS TEXT)` is `'5.0'`. Binding
    /// `5` as REAL would therefore stop matching a stored `"5"` — the JS
    /// client binds an integral number as INTEGER for the same reason.
    /// Containers can't be bound — they only reach here through a malformed
    /// filter — so they bind as SQL NULL, which matches nothing rather than
    /// matching by accident.
    private static func sqlValue(_ value: JSONValue) -> Any {
        switch value {
        case let .string(s):        return s
        case let .number(n):
            if let integral = Int64(exactly: n) { return integral }
            return n
        case let .bool(b):          return b ? 1 : 0
        case .null:                 return NSNull()
        case .array, .object:       return NSNull()
        }
    }
}

// MARK: - Geo (#6589)

/// A geo read's access to its db3's geo indexes (#6589): the R*Tree of each
/// `(model, field)` as the read's judgement found it, the name of one placed
/// on the server only, and a runner for the candidate counts and `$geoNear`'s
/// widening that answers a statement it already ran with the same binds from
/// memory. Created inside the read's transaction and dropped when it ends,
/// so every statement it runs reads the snapshot the rows are read in, and
/// nothing is remembered across reads.
final class RecordLogGeoRead {
    let documentId: String
    /// The most entries one geo operator may read.
    let budget: Int
    private let sql: RecordLogSql
    private let deviceIndexes: Db3DeviceIndexes
    private var tables: [String: String?] = [:]
    private var ran: [String: [Format2SqlRow]] = [:]
    /// Each `$geoNear`'s chosen box, by its search.
    var plans: [String: [GeoBox]] = [:]

    init(documentId: String, budget: Int, sql: RecordLogSql, deviceIndexes: Db3DeviceIndexes) {
        self.documentId = documentId
        self.budget = budget
        self.sql = sql
        self.deviceIndexes = deviceIndexes
    }

    /// The R*Tree of `documentId`'s geo index on `model.field`, or `nil` when this device holds none to read.
    func table(_ model: String, _ field: String) throws -> String? {
        let key = "\(model)\u{0}\(field)"
        if let held = tables[key] { return held }
        let found = try RecordLogIndexes.geoIndex(sql, documentId: documentId, model: model, field: field, deviceIndexes: deviceIndexes)?.table
        tables[key] = found
        return found
    }

    /// The geo index on `model.field` placed on the server only, which a refusal names.
    func serverIndex(_ model: String, _ field: String) throws -> String? {
        try RecordLogIndexes.serverGeoIndex(sql, documentId: documentId, model: model, field: field)
    }

    /// `statement`'s rows with `params` bound, from memory when this read ran it already.
    func run(_ statement: String, _ params: [Any]) throws -> [Format2SqlRow] {
        let bindings = params.map(Format2SqlValue.init(bindable:))
        let key = "\(statement)\u{0}\(bindings)"
        if let rows = ran[key] { return rows }
        let rows = try sql.rows(statement, bindings)
        ran[key] = rows
        return rows
    }
}

extension QueryTranslator {

    /// One geo operator's search, run once its statement is built.
    final class GeoNearProbe {
        let near: RecordLogGeoSearch.Near
        let table: String
        let model: String
        let filterSQL: String
        let filterParams: [Any]
        /// The box chosen, as two reads (the second empty for a box of one), once planned.
        var reads: [GeoBox]?

        init(near: RecordLogGeoSearch.Near, table: String, model: String, filterSQL: String, filterParams: [Any]) {
            self.near = near
            self.table = table
            self.model = model
            self.filterSQL = filterSQL
            self.filterParams = filterParams
        }
    }

    /// A bind standing for one coordinate of a `$geoNear`'s chosen box until its widening has run.
    final class GeoBoxBind {
        let probe: GeoNearProbe
        let position: Int
        init(probe: GeoNearProbe, position: Int) {
            self.probe = probe
            self.position = position
        }

        var value: Double {
            let read = probe.reads![position / 4]
            return [read.minLat, read.maxLat, read.minLng, read.maxLng][position % 4]
        }
    }

    /// One statement's geo state: the read's access and the probes its conditions need.
    final class GeoTranslation {
        enum Probe {
            case within(field: String, table: String, reads: [GeoBox])
            case near(GeoNearProbe)
        }

        let read: RecordLogGeoRead
        let model: String
        var pending: [Probe] = []

        init(read: RecordLogGeoRead, model: String) {
            self.read = read
            self.model = model
        }

        /// The statement's binds with its geo probes run, or `params` itself
        /// when it has none: each distinct `$geoWithin` shape's candidates
        /// counted once against the budget, then each `$geoNear` widened and
        /// its binds given the box it chose.
        func settle(_ params: [Any], table: String) throws -> [Any] {
            let probes = pending
            pending = []
            if probes.isEmpty { return params }
            var counted = Set<String>()
            for case .within(let field, let index, let reads) in probes where counted.insert("\(index)\u{0}\(reads)").inserted {
                _ = try judgeCandidates(index, reads, field: field, operator: "$geoWithin")
            }
            for case .near(let probe) in probes where probe.reads == nil {
                probe.reads = try plan(probe, table: table)
            }
            return params.map { ($0 as? GeoBoxBind)?.value ?? $0 }
        }

        /// The distinct entries `reads` hold in `index`, at most the budget plus one, or the refusal past the budget.
        func judgeCandidates(_ index: String, _ reads: [GeoBox], field: String, operator op: String) throws -> Int {
            let budget = read.budget
            let rows = try read.run(RecordLogGeoSearch.candidateCountSQL(index, reads: reads.count, budget: budget), reads.flatMap(RecordLogGeoSearch.readParams))
            let count = rows.first?["n"].intValue ?? 0
            if count > budget { throw RecordLogGeoSearch.budgetExceeded(model: model, field: field, operator: op, budget: budget) }
            return count
        }

        /// The box a `$geoNear` reads, as two R*Tree reads: the enclosing box
        /// of the first circle of 1,000 m × 4^i holding `k` matching records
        /// within its radius; else, after the last, the circle of
        /// `maxDistanceMeters` or every entry. A step whose box holds fewer
        /// than `k` entries runs no match statement. js-bao's `planGeoNear`.
        private func plan(_ probe: GeoNearProbe, table t: String) throws -> [GeoBox] {
            let near = probe.near
            let key = "\(probe.table)\u{0}\(near.field)\u{0}\(near.point)\u{0}\(near.k)\u{0}\(String(describing: near.maxDistanceMeters))"
                + "\u{0}\(probe.filterSQL)\u{0}\(probe.filterParams.map(Format2SqlValue.init(bindable:)))"
            if let planned = read.plans[key] { return planned }
            let point = RecordLogIndexes.geoPointSQL(t, near.field)
            let filter = probe.filterSQL.isEmpty ? "" : " AND \(probe.filterSQL)"
            func pick() throws -> [GeoBox] {
                for radius in RecordLogGeoSearch.nearRadii(near.maxDistanceMeters) {
                    let reads = RecordLogGeoSearch.circleReads(center: near.point, radiusMeters: radius)
                    if try judgeCandidates(probe.table, reads, field: near.field, operator: "$geoNear") < near.k { continue }
                    let readSQL = reads.map { _ in RecordLogGeoSearch.readSQL(probe.table) }.joined(separator: " UNION ")
                    let matched = try read.run(
                        "SELECT COUNT(*) AS n FROM (SELECT 1 FROM \(t) WHERE \(t).rowid IN (\(readSQL)) AND +\(t)._type = ? AND +\(t).doc_id = ?\(filter)"
                            + " AND \(RecordLogGeoSearch.distanceSQL(lat: point.lat, lng: point.lng)) <= ? LIMIT \(near.k))",
                        reads.flatMap(RecordLogGeoSearch.readParams) + [probe.model, read.documentId] + probe.filterParams
                            + RecordLogGeoSearch.distanceParams(near.point) + [radius]
                    ).first?["n"].intValue ?? 0
                    if matched >= near.k { return reads }
                }
                let whole = RecordLogGeoSearch.nearWholeReads(near)
                _ = try judgeCandidates(probe.table, whole, field: near.field, operator: "$geoNear")
                return whole
            }
            let reads = try pick()
            let two = reads.count == 2 ? reads : [reads[0], RecordLogGeoSearch.emptyRead]
            read.plans[key] = two
            return two
        }
    }

    /// The R*Tree `field` of `model` is read from, or the refusal of `op` on it.
    private static func geoIndexTable(_ field: String, operator op: String, model: String, geo: GeoTranslation?) throws -> String {
        if !viewSystemFields.contains(field), let geo, let table = try geo.read.table(model, field) { return table }
        throw RecordLogGeoSearch.notOnDevice(operator: op, model: model, field: field, index: try geo?.read.serverIndex(model, field))
    }

    /// `$geoWithin` on `field`: the rowids the field's R*Tree holds inside the
    /// shape's reads (32-bit bounds rounded outward, so a candidate set never
    /// misses a point inside), each checked exactly on the stored doubles. The
    /// index is judged before the arguments. On a field every row reads as
    /// unset it matches nothing and reads no index.
    private static func geoWithinCondition(
        field: String, value: JSONValue, table: String, model: String, geo: GeoTranslation?
    ) throws -> (sql: String, params: [Any]) {
        try requireViewIdentifier(field)
        if viewReadsUnset(field) {
            _ = try RecordLogGeoSearch.parseWithin(value, model: model, field: field)
            return ("0", [])
        }
        let index = try geoIndexTable(field, operator: "$geoWithin", model: model, geo: geo)
        let shape = try RecordLogGeoSearch.parseWithin(value, model: model, field: field)
        let reads = RecordLogGeoSearch.shapeReads(shape)
        geo?.pending.append(.within(field: field, table: index, reads: reads))
        let point = RecordLogIndexes.geoPointSQL(table, field)
        let candidates = reads.map { _ in RecordLogGeoSearch.readSQL(index) }.joined(separator: " UNION ALL ")
        var params: [Any] = reads.flatMap(RecordLogGeoSearch.readParams)
        let exact: String
        switch shape {
        case .box(let box):
            let lng = box.minLng <= box.maxLng ? "\(point.lng) >= ? AND \(point.lng) <= ?" : "(\(point.lng) >= ? OR \(point.lng) <= ?)"
            exact = "\(point.lat) >= ? AND \(point.lat) <= ? AND \(lng)"
            params += [box.minLat, box.maxLat, box.minLng, box.maxLng]
        case .circle(let center, let radius):
            exact = "\(RecordLogGeoSearch.distanceSQL(lat: point.lat, lng: point.lng)) <= ?"
            params += RecordLogGeoSearch.distanceParams(center) + [radius]
        }
        return ("(\(table).rowid IN (\(candidates)) AND \(exact))", params)
    }

    /// A `$geoNear`'s k nearest rows as a statement (`rowid`, `_distance`, by
    /// distance then `_id`) and its binds, the box bound as two R*Tree reads
    /// whichever box the widening picks; the index judged first, then the
    /// arguments. On a field every row reads as unset it answers no row and
    /// reads no index. With `geo` the binds are pending until the statement
    /// is settled; ``geoNearRows(_:model:geo:memberIndexTable:)`` settles them.
    private static func geoNearRows(
        _ value: JSONValue, table t: String, memberIndexTable: ((String) -> String?)?, model: String, geo: GeoTranslation?
    ) throws -> (sql: String, params: [Any]) {
        let field = try RecordLogGeoSearch.nearField(value, model: model)
        let cleared = viewReadsUnset(field)
        let index = cleared ? nil : try geoIndexTable(field, operator: "$geoNear", model: model, geo: geo)
        let near = try RecordLogGeoSearch.parseNear(value, model: model)
        guard let index, let geo else {
            return ("SELECT \(t).rowid AS rowid, 0.0 AS \(RecordLogGeoSearch.distanceKey) FROM \(t) WHERE 0", [])
        }
        let inner = near.filter.isEmpty
            ? ("", [Any]())
            : try translate(
                near.filter, stringsetFields: [], stringFields: nil, fieldTypes: nil, tableName: nil, viewTable: t, memberIndexTable: memberIndexTable,
                search: ViewSearch(index: nil, vector: nil, model: model, nested: false, geo: geo)
            )
        let filterSQL = inner.0.isEmpty ? "" : "(\(inner.0))"
        let probe = GeoNearProbe(near: near, table: index, model: model, filterSQL: filterSQL, filterParams: inner.1)
        geo.pending.append(.near(probe))
        let point = RecordLogIndexes.geoPointSQL(t, field)
        let reads = "\(RecordLogGeoSearch.readSQL(index)) UNION ALL \(RecordLogGeoSearch.readSQL(index))"
        let conditions = ["\(t).rowid IN (\(reads))", "+\(t)._type = ?", "+\(t).doc_id = ?"] + (filterSQL.isEmpty ? [] : [filterSQL])
        let distance = RecordLogGeoSearch.distanceKey
        let within = near.maxDistanceMeters != nil ? " WHERE \(distance) <= ?" : ""
        let sql = "SELECT rowid, \(distance) FROM (SELECT \(t).rowid AS rowid, \(RecordLogGeoSearch.distanceSQL(lat: point.lat, lng: point.lng)) AS \(distance), "
            + "\(t)._id AS _geo_id FROM \(t) WHERE \(conditions.joined(separator: " AND ")))\(within) ORDER BY \(distance), _geo_id LIMIT \(near.k)"
        var params: [Any] = RecordLogGeoSearch.distanceParams(near.point)
        params += (0..<8).map { GeoBoxBind(probe: probe, position: $0) as Any }
        params += [model, geo.read.documentId] + inner.1
        if let max = near.maxDistanceMeters { params.append(max) }
        return (sql, params)
    }

    /// A top-level `$geoNear`'s k nearest rows of `model` over `record_log_view`
    /// as a page joins them, its probes run and its binds settled.
    static func geoNearRows(
        _ value: JSONValue, model: String, geo: RecordLogGeoRead, memberIndexTable: ((String) -> String?)? = nil
    ) throws -> (sql: String, params: [Format2SqlValue]) {
        let translation = GeoTranslation(read: geo, model: model)
        let rows = try geoNearRows(value, table: "record_log_view", memberIndexTable: memberIndexTable, model: model, geo: translation)
        return (rows.sql, try translation.settle(rows.params, table: "record_log_view").map(Format2SqlValue.init(bindable:)))
    }
}


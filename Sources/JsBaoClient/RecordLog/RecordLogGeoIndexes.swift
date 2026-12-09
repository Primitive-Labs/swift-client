import Foundation

/// A db3's geo index on `model.field` as a geo read uses it: its R*Tree when
/// built, and what its refusal names when not. js-bao's `RecordLogGeoIndexOf`.
struct RecordLogGeoIndexOf: Equatable, Sendable {
    /// The R*Tree, or `nil` when the store holds none for it (unbuilt, declined).
    var table: String?
    /// The room's name for the index, which a refusal names.
    var roomName: String
    /// Where the room places it, or `.device` for a db3 that lives only here.
    var on: Db3IndexPlacement
    /// Why this device does not build it: declined here, or left out by the `deviceIndexes` default with nothing built.
    var declined: String?
    /// Why it is not built, when its build failed.
    var unbuilt: String?
}

// MARK: - Geo indexes (#6589)

/// A db3's geo index on this device (#6589), js-bao's geo family of
/// `record-log-client/indexes.ts` and the shared SQL of `record-log/geoIndex.ts`,
/// text for text: one R*Tree per `(db3, model, field)`,
/// `rtree(id, minLat, maxLat, minLng, maxLng)` keyed by the view's rowid, a
/// point stored with the same value as each axis's minimum and maximum, kept
/// equal to the view's rows by three triggers on `record_log_view` scoped to
/// its db3 and model. R*Tree keeps 32-bit floats rounded outward, so the
/// stored interval contains the double; a coordinate too near zero for a
/// normal 32-bit float is given the bounds 0 and ±1.2e-38 instead. A value is a
/// point exactly when js-bao's `isGeoPoint` says so: every other value, `null`
/// and an absent field included, leaves the row out of the index.
extension RecordLogIndexes {

    /// The suffixes of a geo index's three triggers on the view: insert, update of `_data`, delete.
    static let geoTriggerSuffixes = ["__i", "__u", "__d"]

    /// The suffixes of the tables kept beside a geo index's name: R*Tree's
    /// shadow tables, and the room's `skipped` counter. js-bao's `GEO_INDEX_SHADOW_SUFFIXES`.
    static let geoShadowSuffixes = ["_node", "_rowid", "_parent", "_stats"]

    /// Why a client from before device geo indexes skipped a geo entry
    /// placed on the device. This client writes it no more: a db3's open, and
    /// a reconcile with no list, promote each such skip row into the cache, so
    /// an upgraded store builds the index with no connection.
    static let skipGeoBefore = "this client builds no index of kind geo"

    private static func quotedGeo(_ name: String) -> String {
        "\"\(name.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    /// The canonical name of the R*Tree a db3's geo index on `model.field` is
    /// kept in: `idx_record_log_geo_<len>_<doc id>_<len>_<model>_<len>_<field>`,
    /// names lowercased. js-bao's `recordLogGeoTableName`.
    static func geoTableName(documentId: String, model: String, field: String) -> String {
        let part = { (name: String) in "\(name.utf16.count)_\(name.lowercased())" }
        return ["idx_record_log_geo", part(documentId), part(model), part(field)].joined(separator: "_")
    }

    /// The key a geo entry's previous table is found under.
    static func geoKey(_ model: String, _ field: String) -> String { "geo\u{0}\(model)\u{0}\(field)" }

    /// The statement that creates a geo index's R*Tree; the exact text `sqlite_master` keeps.
    static func geoTableDDL(_ table: String) -> String {
        "CREATE VIRTUAL TABLE \(quotedGeo(table)) USING rtree(id, minLat, maxLat, minLng, maxLng)"
    }

    /// The expressions reading `field` of the row `row` names: `valid` (1
    /// when it holds a point, 0 for every other value, never NULL), `lat` and
    /// `lng`. js-bao's `geoPointSql`.
    static func geoPointSQL(_ row: String, _ field: String) -> (valid: String, lat: String, lng: String) {
        let at = { (path: String) in RecordLogSchema.quoteLiteral("$.\(field)\(path)") }
        let data = "\(row)._data"
        let lat = "json_extract(\(data), \(at(".lat")))"
        let lng = "json_extract(\(data), \(at(".lng")))"
        let number = { (path: String) in "json_type(\(data), \(at(path))) IN ('integer', 'real')" }
        let valid = "(CASE WHEN json_type(\(data), \(at(""))) IS NOT 'object' THEN 0 "
            + "WHEN \(number(".lat")) AND \(number(".lng")) AND \(lat) BETWEEN -90 AND 90 AND \(lng) BETWEEN -180 AND 180 "
            + "AND json_remove(json_extract(\(data), \(at(""))), '$.lat', '$.lng') = '{}' THEN 1 ELSE 0 END)"
        return (valid, lat, lng)
    }

    /// Below this magnitude a coordinate is not a normal 32-bit float, which R*Tree cannot widen.
    private static let geoFloatNormalBound = "1.2e-38"

    /// The bound to store for `value`: itself, or near zero 0 and ∓1.2e-38 below (`min`) or above it.
    private static func geoBoundSQL(_ value: String, min: Bool) -> String {
        let away = min
            ? "CASE WHEN \(value) < 0 THEN -\(geoFloatNormalBound) ELSE 0 END"
            : "CASE WHEN \(value) > 0 THEN \(geoFloatNormalBound) ELSE 0 END"
        return "(CASE WHEN abs(\(value)) < \(geoFloatNormalBound) THEN \(away) ELSE \(value) END)"
    }

    /// The entry a geo index holds for `field` of `row`: whether it has one,
    /// and its bounds `minLat, maxLat, minLng, maxLng` as a select list. js-bao's `geoEntrySql`.
    static func geoEntrySQL(_ row: String, _ field: String) -> (valid: String, bounds: String) {
        let point = geoPointSQL(row, field)
        let bounds = [geoBoundSQL(point.lat, min: true), geoBoundSQL(point.lat, min: false), geoBoundSQL(point.lng, min: true), geoBoundSQL(point.lng, min: false)]
        return (point.valid, bounds.joined(separator: ", "))
    }

    /// The statements that create a geo index's triggers on the view, each
    /// scoped to its db3 and model: an insertion adds the row's entry when its
    /// field holds a point; an update of `_data` takes the old entry out by its
    /// rowid and adds the new one's; a deletion takes it out. js-bao's `geoTriggersDDL`.
    static func geoTriggersDDL(_ table: String, documentId: String, model: String, field: String) -> [String] {
        let t = quotedGeo(table)
        let scope = { (row: String) in
            "\(row).doc_id = \(RecordLogSchema.quoteLiteral(documentId)) AND \(row)._type = \(RecordLogSchema.quoteLiteral(model))"
        }
        let entry = geoEntrySQL("NEW", field)
        let insertNew = "INSERT INTO \(t) (id, minLat, maxLat, minLng, maxLng) SELECT NEW.rowid, \(entry.bounds) WHERE \(entry.valid) = 1"
        let deleteOld = "DELETE FROM \(t) WHERE id = OLD.rowid"
        return [
            "CREATE TRIGGER \(quotedGeo("\(table)__i")) AFTER INSERT ON record_log_view WHEN \(scope("NEW"))\nBEGIN\n  \(insertNew);\nEND",
            "CREATE TRIGGER \(quotedGeo("\(table)__u")) AFTER UPDATE OF _data ON record_log_view WHEN \(scope("OLD"))\nBEGIN\n"
                + "  \(deleteOld);\n  \(insertNew);\nEND",
            "CREATE TRIGGER \(quotedGeo("\(table)__d")) AFTER DELETE ON record_log_view WHEN \(scope("OLD"))\nBEGIN\n  \(deleteOld);\nEND",
        ]
    }

    /// Drop a geo index's triggers, then its R*Tree with its shadow tables.
    static func dropGeoTable(_ sql: RecordLogSql, _ table: String) throws {
        for suffix in geoTriggerSuffixes { try sql.connection.executeScript("DROP TRIGGER IF EXISTS \(quotedGeo("\(table)\(suffix)"))") }
        try sql.connection.executeScript("DROP TABLE IF EXISTS \(quotedGeo(table))")
    }

    /// The R*Trees of the geo family (R*Tree's shadow tables are not listed), with their DDL.
    static func geoTables(_ sql: RecordLogSql) throws -> [String: String] {
        var out: [String: String] = [:]
        for row in try sql.rows(
            #"SELECT name, sql FROM sqlite_master WHERE type = 'table' AND name LIKE 'idx\_record\_log\_geo\_%' ESCAPE '\' AND sql LIKE 'CREATE VIRTUAL TABLE%'"#
        ) {
            if let name = row["name"].stringValue { out[name] = row["sql"].stringValue ?? "" }
        }
        return out
    }

    /// The triggers of the geo family, with their text.
    static func geoTriggers(_ sql: RecordLogSql) throws -> [String: String] {
        var out: [String: String] = [:]
        for row in try sql.rows(#"SELECT name, sql FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'idx\_record\_log\_geo\_%' ESCAPE '\'"#) {
            if let name = row["name"].stringValue { out[name] = row["sql"].stringValue ?? "" }
        }
        return out
    }

    /// The R*Trees held with their three triggers.
    static func heldGeos(_ sql: RecordLogSql) throws -> Set<String> {
        let triggers = try geoTriggers(sql)
        return Set(try geoTables(sql).keys.filter { table in geoTriggerSuffixes.allSatisfy { triggers["\(table)\($0)"] != nil } })
    }

    /// A geo entry's cached row as its triggers keep it: its db3, model and field.
    private static func geoTarget(_ row: Format2SqlRow) -> (documentId: String, model: String, field: String) {
        (row["doc_id"].stringValue ?? "", row["model"].stringValue ?? "", fieldsOf(row).first ?? "")
    }

    /// Whether the cache has its `geo` column: a store not yet at version 12 has none.
    private static func hasGeoColumn(_ sql: RecordLogSql) throws -> Bool {
        try sql.first("SELECT 1 AS present FROM pragma_table_info('record_log_indexes') WHERE name = 'geo'") != nil
    }

    /// Cache a geo entry's row in the caller's transaction: its table kept
    /// from the row before, as is why it is not built; its placement in its
    /// options when it is not `both`. js-bao's `cacheGeoRow`.
    static func cacheGeoRow(
        _ sql: RecordLogSql, documentId: String, name: String, model: String, fields: [String], on: Db3IndexPlacement, geo: String?, unbuilt: String?
    ) throws {
        var options: [String: JSONValue] = [:]
        if on != .both { options["on"] = .string(on.rawValue) }
        if let unbuilt { options["unbuilt"] = .string(unbuilt) }
        try sql.exec(
            """
            INSERT INTO record_log_indexes (doc_id, model, fields, kind, is_unique, room_name, geo, options) VALUES (?, ?, ?, 'geo', 0, ?, ?, ?)
              ON CONFLICT (doc_id, model, fields, kind) DO UPDATE SET \
            room_name = excluded.room_name, geo = excluded.geo, is_unique = 0, options = excluded.options
            """,
            [.text(documentId), .text(model), .text(RecordLogJSON.text(.array(fields.map { .string($0) }))), .text(name),
             geo.map { .text($0) } ?? .null, options.isEmpty ? .null : .text(RecordLogJSON.text(.object(options)))]
        )
    }

    /// Whether `documentId` holds a skip row a client from before device geo
    /// indexes wrote: what its open promotes. One read of the skips.
    static func holdsSkippedGeo(_ sql: RecordLogSql, documentId: String) throws -> Bool {
        try sql.first(
            "SELECT 1 AS present FROM record_log_index_skips WHERE doc_id = ? AND kind = 'geo' AND reason = ? LIMIT 1",
            [.text(documentId), .text(skipGeoBefore)]
        ) != nil
    }

    /// Promote the geo entries a client from before device geo indexes
    /// skipped for `documentId` (``skipGeoBefore``), in the caller's
    /// transaction: a skip row keeps the entry's name, model, fields and
    /// placement, which is all a geo row needs, so each is judged again as this
    /// client judges it. One it caches leaves the skips (the reconcile then
    /// builds it under the device's policy); one it skips keeps its row with
    /// today's reason. Only that client wrote the reason, so a second call
    /// finds nothing. js-bao's `promoteSkippedGeo`.
    static func promoteSkippedGeo(_ sql: RecordLogSql, documentId: String, logger: Logger?) throws {
        guard try hasGeoColumn(sql) else { return }
        let skipped = try sql.rows(
            #"SELECT rowid AS rid, room_name, model, fields, "on" AS placement FROM record_log_index_skips WHERE doc_id = ? AND kind = 'geo' AND reason = ?"#,
            [.text(documentId), .text(skipGeoBefore)]
        )
        guard !skipped.isEmpty else { return }
        let localOnly = try sql.first("SELECT local_only FROM record_log_state WHERE doc_id = ?", [.text(documentId)])?["local_only"].intValue == 1
        for row in skipped {
            let entry = RecordLogIndexEntry(
                name: row["room_name"].stringValue ?? "", model: row["model"].stringValue ?? "", fields: fieldsOf(row), unique: false, kind: .geo,
                on: row["placement"].stringValue.flatMap(Db3IndexPlacement.init(rawValue:)) ?? .both
            )
            if let reason = skipReason(entry, localOnly: localOnly, documentId: documentId, logger: logger) {
                try sql.exec("UPDATE record_log_index_skips SET reason = ? WHERE rowid = ?", [.text(reason), row["rid"]])
                continue
            }
            try cacheGeoRow(sql, documentId: documentId, name: entry.name, model: entry.model, fields: entry.fields, on: entry.on, geo: nil, unbuilt: nil)
            try sql.exec("DELETE FROM record_log_index_skips WHERE rowid = ?", [row["rid"]])
            logger?.log("[record-log] \(documentId): geo index \(entry.name) on \(entry.model), skipped by an earlier client, is now kept on this device.")
        }
    }

    /// The geo family's drop half, in the cache's transaction: a pointer
    /// stands only for an R*Tree held as today's DDL writes it with its three
    /// triggers as today's text writes them, of an entry not declined; every
    /// table and trigger of the family no pointer keeps is dropped. Answers how
    /// many were dropped (a table dropped to be rebuilt is not counted), and
    /// each dropped to be rebuilt by its row's key, so the rebuild keeps its name.
    static func dropUnwantedGeos(_ sql: RecordLogSql, _ deviceIndexes: Db3DeviceIndexes) throws -> (dropped: Int, rebuilding: [String: String]) {
        guard try hasGeoColumn(sql) else { return (0, [:]) }
        let tables = try geoTables(sql)
        let triggers = try geoTriggers(sql)
        let pointed = try cachedRows(sql, "WHERE i.kind = 'geo' AND i.geo IS NOT NULL", geo: true)
        if tables.isEmpty && triggers.isEmpty && pointed.isEmpty { return (0, [:]) }
        var kept = Set<String>()
        var rebuilt = Set<String>()
        var rebuilding: [String: String] = [:]
        for row in pointed {
            guard let table = row["geo"].stringValue else { continue }
            let target = geoTarget(row)
            let bodies = geoTriggersDDL(table, documentId: target.documentId, model: target.model, field: target.field)
            let held = tables[table] == geoTableDDL(table) && zip(geoTriggerSuffixes, bodies).allSatisfy { triggers["\(table)\($0)"] == $1 }
            let declined = disposition(row, deviceIndexes) == .decline
            if !declined && held && kept.insert(table).inserted {
                if optionsOf(row)["unbuilt"] != nil { try setGeoUnbuilt(sql, row, nil) }
                continue
            }
            if !declined {
                rebuilt.insert(table)
                rebuilding["\(target.documentId)\u{0}\(geoKey(target.model, target.field))"] = table
            }
            try sql.exec(
                "UPDATE record_log_indexes SET geo = NULL WHERE doc_id = ? AND model = ? AND fields = ? AND kind = 'geo'",
                [row["doc_id"], row["model"], row["fields"]]
            )
        }
        var dropped = 0
        for trigger in triggers.keys.sorted() {
            let table = trigger.replacingOccurrences(of: #"__[iud]$"#, with: "", options: .regularExpression)
            if !kept.contains(table) { try sql.connection.executeScript("DROP TRIGGER IF EXISTS \(quotedGeo(trigger))") }
        }
        for table in tables.keys.sorted() where !kept.contains(table) {
            try sql.connection.executeScript("DROP TABLE IF EXISTS \(quotedGeo(table))")
            if !rebuilt.contains(table) { dropped += 1 }
        }
        return (dropped, rebuilding)
    }

    /// Set (or, with `nil`, clear) the unbuilt mark on a geo row's options, keeping its placement.
    private static func setGeoUnbuilt(_ sql: RecordLogSql, _ row: Format2SqlRow, _ reason: String?) throws {
        var options = optionsOf(row)
        if let reason { options["unbuilt"] = .string(reason) } else { options.removeValue(forKey: "unbuilt") }
        try sql.exec(
            "UPDATE record_log_indexes SET options = ? WHERE doc_id = ? AND model = ? AND fields = ? AND kind = 'geo'",
            [options.isEmpty ? .null : .text(RecordLogJSON.text(.object(options))), row["doc_id"], row["model"], row["fields"]]
        )
    }

    /// The geo rows a reconcile builds: each to build with no table.
    static func geoBuilds(_ sql: RecordLogSql, _ deviceIndexes: Db3DeviceIndexes) throws -> [Format2SqlRow] {
        guard try hasGeoColumn(sql) else { return [] }
        return try cachedRows(sql, "WHERE i.kind = 'geo' AND i.geo IS NULL", geo: true).filter { disposition($0, deviceIndexes) == .build }
    }

    /// Build `row`'s geo index in a transaction of its own: its R*Tree, filled
    /// from the view's rows of its db3 and model whose field holds a point,
    /// its three triggers and its pointer, then a log line with the rows read,
    /// those left out and the time. A build that fails leaves the entry
    /// `unbuilt` with why; the next sync tries again. Answers whether it built.
    static func buildGeo(
        _ row: Format2SqlRow, rebuilding: [String: String], logger: Logger?, transaction: ((RecordLogSql) throws -> Void) throws -> Void
    ) -> Bool {
        let target = geoTarget(row)
        let roomName = row["room_name"].stringValue ?? ""
        let started = Date()
        var table = ""
        var counts = (rows: 0, entries: 0)
        do {
            try transaction { sql in
                let key = geoKey(target.model, target.field)
                table = try geoDeviceTable(
                    sql, canonical: geoTableName(documentId: target.documentId, model: target.model, field: target.field),
                    previous: rebuilding["\(target.documentId)\u{0}\(key)"]
                )
                try sql.connection.executeScript(geoTableDDL(table))
                let entry = geoEntrySQL("v", target.field)
                try sql.exec(
                    "INSERT INTO \(quotedGeo(table)) (id, minLat, maxLat, minLng, maxLng) SELECT v.rowid, \(entry.bounds) FROM record_log_view v "
                        + "WHERE v.doc_id = ? AND v._type = ? AND \(entry.valid) = 1",
                    [.text(target.documentId), .text(target.model)]
                )
                for statement in geoTriggersDDL(table, documentId: target.documentId, model: target.model, field: target.field) {
                    try sql.connection.executeScript(statement)
                }
                var options = optionsOf(row)
                options.removeValue(forKey: "unbuilt")
                try sql.exec(
                    "UPDATE record_log_indexes SET geo = ?, options = ? WHERE doc_id = ? AND model = ? AND fields = ? AND kind = 'geo'",
                    [.text(table), options.isEmpty ? .null : .text(RecordLogJSON.text(.object(options))), row["doc_id"], row["model"], row["fields"]]
                )
                counts.rows = try sql.first(
                    "SELECT COUNT(*) AS n FROM record_log_view WHERE doc_id = ? AND _type = ?", [.text(target.documentId), .text(target.model)]
                )?["n"].intValue ?? 0
                counts.entries = try sql.first("SELECT COUNT(*) AS n FROM \(quotedGeo(table))")?["n"].intValue ?? 0
            }
        } catch {
            let reason = "the geo index could not be built: \(message(error))"
            record(reason: reason, kind: "geo", logger: logger, transaction: transaction, rows: { _ in [row] })
            return false
        }
        let ms = Date().timeIntervalSince(started) * 1000
        logger?.log(
            "[record-log] \(target.documentId): geo index \(roomName) on \(target.model).\(target.field) built from \(counts.rows) rows "
                + "(\(counts.rows - counts.entries) skipped) in \(String(format: "%.1f", ms)) ms."
        )
        return true
    }

    /// The R*Tree a geo entry of a db3 is kept in: the one its row named
    /// before (`previous`), else `canonical`, or the first `<canonical>_<n>`
    /// whose own name and every shadow name (``geoShadowSuffixes``) no schema
    /// object or cached row holds, compared without case. js-bao's
    /// `reserveGeoIndexName` over `deviceNameTaken`.
    private static func geoDeviceTable(_ sql: RecordLogSql, canonical: String, previous: String?) throws -> String {
        if let previous { return previous }
        func taken(_ name: String) throws -> Bool {
            try sql.first("SELECT 1 AS hit FROM sqlite_master WHERE name = ? COLLATE NOCASE", [.text(name)]) != nil
                || sql.first(
                    "SELECT 1 AS hit FROM record_log_indexes WHERE members = ? COLLATE NOCASE OR text = ? COLLATE NOCASE OR vector = ? COLLATE NOCASE OR geo = ? COLLATE NOCASE",
                    [.text(name), .text(name), .text(name), .text(name)]
                ) != nil
        }
        func free(_ candidate: String) throws -> Bool {
            if try taken(candidate) { return false }
            for suffix in geoShadowSuffixes where try taken("\(candidate)\(suffix)") { return false }
            return true
        }
        if try free(canonical) { return canonical }
        var n = 2
        while try !free("\(canonical)_\(n)") { n += 1 }
        return "\(canonical)_\(n)"
    }

    /// Drop every geo table of `documentId` (and its triggers), before a purge or reset deletes its rows.
    static func dropGeoTables(_ sql: RecordLogSql, documentId: String) throws {
        guard try hasGeoColumn(sql) else { return }
        for row in try sql.rows("SELECT geo FROM record_log_indexes WHERE doc_id = ? AND geo IS NOT NULL", [.text(documentId)]) {
            if let table = row["geo"].stringValue { try dropGeoTable(sql, table) }
        }
    }

    /// `documentId`'s geo index on `model.field` (the field's stored name), as
    /// its cached row names it, with this device's verdict on it, or `nil`
    /// when the cache holds none. Reads only the store's bookkeeping, never a
    /// row. js-bao's `recordLogGeoIndexOf`.
    static func geoIndex(
        _ sql: RecordLogSql, documentId: String, model: String, field: String, deviceIndexes: Db3DeviceIndexes
    ) throws -> RecordLogGeoIndexOf? {
        guard try hasGeoColumn(sql),
              let row = try cachedRows(
                sql, "WHERE i.doc_id = ? AND i.model = ? AND i.fields = ? AND i.kind = 'geo'",
                [.text(documentId), .text(model), .text(RecordLogJSON.text(.array([.string(field)])))], geo: true
              ).first
        else { return nil }
        let options = optionsOf(row)
        let unbuilt = options["unbuilt"]?.stringValue
        let pointer = row["geo"].stringValue
        let held = try pointer.map { table in
            try unbuilt == nil && sql.first("SELECT 1 AS present FROM sqlite_master WHERE type = 'table' AND name = ?", [.text(table)]) != nil
        } ?? false
        let declined: String?
        switch disposition(row, deviceIndexes) {
        case .decline: declined = declinedHere
        case .keep where !held: declined = excludedByOption(.geo)
        default: declined = nil
        }
        let on: Db3IndexPlacement = row["local_only"].intValue == 1
            ? .device : options["on"]?.stringValue.flatMap(Db3IndexPlacement.init(rawValue:)) ?? .both
        return RecordLogGeoIndexOf(table: held ? pointer : nil, roomName: row["room_name"].stringValue ?? "", on: on, declined: declined, unbuilt: unbuilt)
    }

    /// The name of a geo index on `model.field` that `documentId`'s room places
    /// on the server only (skipped by this device), or `nil`: what a geo refusal names.
    static func serverGeoIndex(_ sql: RecordLogSql, documentId: String, model: String, field: String) throws -> String? {
        try sql.first(
            #"SELECT room_name FROM record_log_index_skips WHERE doc_id = ? AND model = ? AND fields = ? AND kind = 'geo' AND "on" = 'server' ORDER BY room_name LIMIT 1"#,
            [.text(documentId), .text(model), .text(RecordLogJSON.text(.array([.string(field)])))]
        )?["room_name"].stringValue
    }

    /// A built geo index's rows of its model this device holds that it leaves
    /// out: the model's rows of the db3 less the index's entries, counted now.
    static func geoSkipped(_ sql: RecordLogSql, table: String, documentId: String, model: String) throws -> Int {
        let rows = try sql.first("SELECT COUNT(*) AS n FROM record_log_view WHERE doc_id = ? AND _type = ?", [.text(documentId), .text(model)])?["n"].intValue ?? 0
        let entries = try sql.first("SELECT COUNT(*) AS n FROM \(quotedGeo(table))")?["n"].intValue ?? 0
        return rows - entries
    }
}

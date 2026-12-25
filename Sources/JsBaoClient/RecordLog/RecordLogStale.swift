import Foundation

// Saves the room refused as stale — outside the offline window
// (`DOCUMENT_OFFLINE_WINDOW_EXPIRED`, `DOCUMENT_EPOCH_FROZEN`) — are re-sent
// instead of handed back (js-bao's `record-log-client/stale.ts`, function for
// function). Each save is judged, in its original order, against the rows
// the device expected it to land on (the bases stored as the catch-up began,
// advanced by the saves before it):
//
// - its generated guards (``staleWriteGuards(_:expectedOf:)``) hold on the
//   confirmed rows: it is committed again as one new entry of the same writer
//   carrying them, and a recovery save in state `resent` records it until the
//   room answers;
// - a delete of a record already gone is a no-op; a save left with nothing to
//   send is applied as it is;
// - a save that may have reached the room before (sent on an earlier
//   connection, unacknowledged) whose values the rows already hold counts as
//   applied; one with an increment cannot be told apart and is `ambiguous`;
// - a save its guards cannot be sent for (a room below the wire version they
//   need, a condition past the limits a room judges, an entry its guards take
//   past the size limit) is `unsupported`, and listed as a conflict is;
// - a save whose re-send this client's copy of the epoch budget refuses
//   (both open epochs full) waits (state `waiting`, its detail marked
//   `budget`) and is judged again once the room rotates;
// - otherwise it is a conflict and enters the list (state `conflict`), its
//   rows revert to the confirmed ones, and later saves on its records wait
//   behind it (state `waiting`), out of the view.
//
// The refusal, the recovery rows and the re-sent entries are written in the
// store's one transaction, before the withdrawn entries' rows change, so a
// crash keeps either the refused entries or their recovery. The stored JSON
// (`entry`, `detail`), the `state` values and the `saveId` form are js-bao's,
// so one store reads the same on either client.

/// The refusal codes that say an entry came back after the offline window.
let staleRefusalCodes: Set<String> = ["DOCUMENT_OFFLINE_WINDOW_EXPIRED", "DOCUMENT_EPOCH_FROZEN"]

/// Whether `refusal` withdraws a writer's entries for coming back after the offline window.
func isStaleRefusal(_ refusal: RecordLogRefusal) -> Bool {
    refusal.scope == .writer && staleRefusalCodes.contains(refusal.code)
}

/// Whether `refusal` may be the room's answer to a stale save's re-send whose
/// record changed after the device judged it: a record-scope
/// `DB3_CONDITION_NOT_MET` or `DB3_RECORD_NOT_FOUND`. Whether it is one is
/// ``recoverRefusedResend(_:refusal:withdrawn:bases:)``'s to say.
func isResendRefusal(_ refusal: RecordLogRefusal) -> Bool {
    refusal.scope == .record && (refusal.code == "DB3_CONDITION_NOT_MET" || refusal.code == "DB3_RECORD_NOT_FOUND")
}

/// What recovering a refusal's withdrawn saves did.
struct StaleRecovery: Sendable {
    /// A save re-sent: the refused entry's number, the re-send's, and the save's id.
    struct Resent: Equatable, Sendable {
        var from: Int
        var to: Int
        var save: String
    }
    /// A refused entry applied with nothing to send.
    struct Applied: Equatable, Sendable {
        var seq: Int
        var save: String
        var rows: [RecordLogCurrentRecord]
    }
    /// A refused entry whose save went to resolution.
    struct Listed: Equatable, Sendable {
        var seq: Int
        var save: String
        var reasons: [StaleWriteReason]
    }
    /// A refused entry whose save waits behind a listed one.
    struct Waiting: Equatable, Sendable {
        var seq: Int
        var save: String
    }

    var resent: [Resent] = []
    /// Refused entries applied with nothing to send (a delete of a record already gone, a save already applied).
    var applied: [Applied] = []
    /// Refused entries whose save entered the conflict list.
    var unresolved: [Listed] = []
    /// Refused entries whose save went to the resolver: their rows stay shown and their calls wait.
    var resolving: [Listed] = []
    /// Saves the app answered "theirs": dropped.
    var discarded: [String] = []
    /// Refused entries whose save waits behind a listed conflict on one of its records.
    var waiting: [Waiting] = []
    /// The re-sent entries, in `seq` order.
    var entries: [RecordLogPendingEntry] = []
    /// Whether a save is kept for want of room in this client's copy of the epoch budget.
    var budget = false
}

/// A record's stored base and expected row (`nil`: no live record).
struct StaleBase: Sendable {
    var base: RecordLogRow?
    var expected: RecordLogRow?
}

/// A re-sent save as stored: the save as the app wrote it, and its place in the order.
struct StaleStoredSave: Sendable {
    var entry: RecordLogPendingEntry
    var ord: Int
}

/// What the recovery needs of the store.
struct StaleRecoveryContext {
    let sql: RecordLogSql
    let docId: String
    let tables: RecordLogTables
    /// The writer whose entries were withdrawn.
    let writer: String
    /// The room wire version `record.opened` reported.
    let wire: Int
    /// The code of the refusal that withdrew the saves, kept with each re-send.
    var code: String?
    /// Whether a resolver is registered: a conflict goes to it (state `resolving`) rather than into the list.
    var resolver = false

    var doc: Format2SqlValue { .text(docId) }
}

// MARK: - Values

/// A row as stored JSON text, `NULL` for none.
private func staleRowText(_ row: RecordLogRow?) -> Format2SqlValue {
    row.map { .text(RecordLogJSON.text(.object($0))) } ?? .null
}

/// A row read from stored JSON text, `nil` for none.
private func staleRowOf(_ value: Format2SqlValue?) -> RecordLogRow? {
    guard let text = value?.stringValue else { return nil }
    return RecordLogJSON.parse(text)?.objectValue
}

/// A stored entry or detail, parsed.
private func staleJSON(_ value: Format2SqlValue?) -> JSONValue? {
    value?.stringValue.flatMap(RecordLogJSON.parse)
}

/// Byte order, as js-bao compares strings.
private func staleBytesBefore(_ a: String, _ b: String) -> Bool {
    Array(a.utf8).lexicographicallyPrecedes(Array(b.utf8))
}

/// A value compared whole, as bytes: a string set by its members in any order.
private func staleCanonical(_ value: JSONValue?) -> [UInt8] {
    if case .array(let items)? = value {
        let members = items.map { $0.stringValue ?? RecordLogJSON.text($0) }.sorted(by: staleBytesBefore)
        return Array(RecordLogJSON.text(.array(members.map(JSONValue.string))).utf8)
    }
    return Array(RecordLogJSON.text(value ?? .null).utf8)
}

/// The fields a mutation writes.
private func staleWrittenFields(_ m: RecordLogMutation) -> [String] {
    (m.fields ?? [:]).keys.sorted(by: staleBytesBefore) + (m.stringSetDeltas ?? [:]).keys.sorted(by: staleBytesBefore)
}

/// The fields of `before` and `after` whose values differ among `fields`
/// (every field of either, in byte order, when `fields` is `nil`).
private func staleChangedFields(_ before: RecordLogRow?, _ after: RecordLogRow?, _ fields: [String]?) -> [String] {
    let names = fields ?? Set((before ?? [:]).keys).union((after ?? [:]).keys).sorted(by: staleBytesBefore)
    var seen = Set<String>()
    return names.filter { field in
        guard seen.insert(field).inserted, field != "id" else { return false }
        return staleCanonical(before?[field]) != staleCanonical(after?[field])
    }
}

/// The distinct records `mutations` name, in the order they first name them.
private func staleRecordsOf(_ mutations: [RecordLogMutation]) -> [RecordLogRecordKey] {
    var seen = Set<RecordLogRecordKey>()
    return mutations.map(\.key).filter { seen.insert($0).inserted }
}

/// Rows by record, `nil` held as a value (no live record).
typealias StaleRows = [RecordLogRecordKey: RecordLogRow?]

extension Dictionary where Key == RecordLogRecordKey, Value == RecordLogRow? {
    /// The row held for `key`, `nil` for none or no entry.
    func rowOf(_ key: RecordLogRecordKey) -> RecordLogRow? { self[key] ?? nil }
}

/// Each record's row after `mutations`, from `before`.
private func staleRowsAfter(_ mutations: [RecordLogMutation], _ before: StaleRows) -> StaleRows {
    var after = before
    for m in mutations {
        let prior = after.rowOf(m.key)
        let row = recordLogPlainRowAfter(prior, m)
        after.updateValue(row ?? (m.kind == .delete ? nil : prior), forKey: m.key)
    }
    return after
}

/// A re-send's mutations as the room measures an entry: with its numbers, which a placeholder of the largest width stands for.
private func staleEntryBytes(_ mutations: [RecordLogMutation]) -> Int {
    let widest = JSONValue.number(9_007_199_254_740_991)
    var entry: [String: JSONValue] = ["seq": widest, "e": widest, "k": widest, "m": mutations[0].json]
    if mutations.count > 1 { entry["also"] = .array(mutations.dropFirst().map(\.json)) }
    return recordLogJSONBytes(.object(entry))
}

/// A table of rows read through to the confirmed rows, with this pass's re-sends laid over them.
private final class StaleOverlay: RecordLogRowTable {
    private var rows: StaleRows = [:]
    private var order: [RecordLogRecordKey] = []
    let confirmed: RecordLogRowTable

    init(_ confirmed: RecordLogRowTable) { self.confirmed = confirmed }

    func row(_ key: RecordLogRecordKey) throws -> RecordLogRow? {
        if let laid = rows[key] { return laid }
        return try confirmed.row(key)
    }

    func set(_ key: RecordLogRecordKey, _ row: RecordLogRow) { lay(key, row) }

    func delete(_ key: RecordLogRecordKey) { lay(key, nil) }

    /// A live record of `model` whose `fields` hold `values`: one this pass
    /// wrote, else a confirmed one this pass left alone.
    func holder(model: String, fields: [String], values: [JSONValue], excluding: [String]) throws -> String? {
        var laid: [String] = []
        for key in order where key.model == model {
            laid.append(key.id)
            guard let row = rows.rowOf(key), !excluding.contains(key.id) else { continue }
            if !values.contains(.null), recordLogHolds(row, fields: fields, values: values) { return key.id }
        }
        return try confirmed.holder(model: model, fields: fields, values: values, excluding: excluding + laid)
    }

    func apply(_ m: RecordLogMutation) throws {
        let prior = try row(m.key)
        lay(m.key, recordLogPlainRowAfter(prior, m) ?? (m.kind == .delete ? nil : prior))
    }

    private func lay(_ key: RecordLogRecordKey, _ row: RecordLogRow?) {
        if rows.updateValue(row, forKey: key) == nil { order.append(key) }
    }
}

// MARK: - Stored rows

/// The stored bases of a document's records, by key.
func readStaleBases(_ sql: RecordLogSql, docId: String) throws -> [RecordLogRecordKey: StaleBase] {
    var out: [RecordLogRecordKey: StaleBase] = [:]
    for row in try sql.rows("SELECT _type, _id, base, expected FROM record_log_stale_bases WHERE doc_id = ?", [.text(docId)]) {
        guard let model = row["_type"].stringValue, let id = row["_id"].stringValue else { continue }
        out[RecordLogRecordKey(model: model, id: id)] = StaleBase(base: staleRowOf(row["base"]), expected: staleRowOf(row["expected"]))
    }
    return out
}

/// The re-sent saves of `writer`, by `saveId`. Read before a refusal
/// withdraws their re-sends: the withdrawal removes a re-sent save's row with its entry.
func readResentSaves(_ sql: RecordLogSql, docId: String, writer: String) throws -> [String: StaleStoredSave] {
    var out: [String: StaleStoredSave] = [:]
    for row in try sql.rows(
        "SELECT save_id, ord, entry FROM record_log_stale_saves WHERE doc_id = ? AND writer = ? AND state = 'resent'",
        [.text(docId), .text(writer)]
    ) {
        guard let save = row["save_id"].stringValue, let entry = RecordLogPendingEntry(stored: staleJSON(row["entry"])) else { continue }
        out[save] = StaleStoredSave(entry: entry, ord: row["ord"].intValue ?? 0)
    }
    return out
}

/// The records a listed conflict (answered or not), a save with the resolver,
/// or a save waiting behind one, holds back, with the earliest such save's place.
private func staleHeldRecords(_ sql: RecordLogSql, docId: String) throws -> [RecordLogRecordKey: Int] {
    var out: [RecordLogRecordKey: Int] = [:]
    for row in try sql.rows(
        """
        SELECT k._type, k._id, MIN(s.ord) AS ord FROM record_log_stale_save_keys k
          JOIN record_log_stale_saves s ON s.doc_id = k.doc_id AND s.save_id = k.save_id
         WHERE k.doc_id = ? AND s.state IN ('conflict', 'waiting', 'resolving', 'answered')
         GROUP BY k._type, k._id
        """,
        [.text(docId)]
    ) {
        guard let model = row["_type"].stringValue, let id = row["_id"].stringValue else { continue }
        out[RecordLogRecordKey(model: model, id: id)] = row["ord"].intValue ?? 0
    }
    return out
}

/// The writer's earlier-connection boundary: an entry at or below it may have reached the room before.
private func stalePriorThrough(_ ctx: StaleRecoveryContext) throws -> Int {
    try ctx.sql.first(
        "SELECT prior_through FROM record_log_sent WHERE doc_id = ? AND writer = ?", [ctx.doc, .text(ctx.writer)]
    )?["prior_through"].intValue ?? 0
}

/// Store a recovery save and the records it touches.
private func stalePutSave(
    _ ctx: StaleRecoveryContext, id: String, entry: RecordLogPendingEntry, uncertain: Bool, state: String,
    seq: Int?, detail: [String: JSONValue]?, ord: Int? = nil
) throws {
    let sql = ctx.sql
    let place: Int
    if let ord {
        place = ord
    } else {
        place = (try sql.first("SELECT MAX(ord) AS ord FROM record_log_stale_saves WHERE doc_id = ?", [ctx.doc])?["ord"].intValue ?? 0) + 1
    }
    // The code of the stale refusal that withdrew the save stays with it, so
    // `staleWrites: .refuse` can hand it back with that code.
    var detail = detail
    if detail != nil, detail?["code"] == nil {
        var code = ctx.code.flatMap { staleRefusalCodes.contains($0) ? $0 : nil }
        if code == nil {
            code = try sql.first(
                "SELECT json_extract(detail, '$.code') AS code FROM record_log_stale_saves WHERE doc_id = ? AND save_id = ?",
                [ctx.doc, .text(id)]
            )?["code"].stringValue
        }
        if let code { detail?["code"] = .string(code) }
    }
    var keys = entry.keys
    if let landed = detail?["landed"], let model = landed["model"]?.stringValue, let landedId = landed["id"]?.stringValue {
        keys.append(RecordLogRecordKey(model: model, id: landedId))
    }
    var stored = entry
    stored.stale = nil
    try sql.exec(
        """
        INSERT OR REPLACE INTO record_log_stale_saves (doc_id, save_id, ord, writer, entry, uncertain, state, seq, detail)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        [
            ctx.doc, .text(id), .integer(Int64(place)), .text(ctx.writer), .text(RecordLogJSON.text(stored.storedJSON)),
            .integer(uncertain ? 1 : 0), .text(state), seq.map { .integer(Int64($0)) } ?? .null,
            detail.map { .text(RecordLogJSON.text(.object($0))) } ?? .null,
        ]
    )
    try sql.exec("DELETE FROM record_log_stale_save_keys WHERE doc_id = ? AND save_id = ?", [ctx.doc, .text(id)])
    for key in keys {
        try sql.exec(
            "INSERT OR IGNORE INTO record_log_stale_save_keys (doc_id, save_id, _type, _id) VALUES (?, ?, ?, ?)",
            [ctx.doc, .text(id), .text(key.model), .text(key.id)]
        )
    }
}

/// A recovery save and its records leave the store.
private func staleForgetSave(_ sql: RecordLogSql, docId: String, _ save: String) throws {
    try sql.exec("DELETE FROM record_log_stale_save_keys WHERE doc_id = ? AND save_id = ?", [.text(docId), .text(save)])
    try sql.exec("DELETE FROM record_log_stale_saves WHERE doc_id = ? AND save_id = ?", [.text(docId), .text(save)])
}

/// Remove a record's stored base when no pending entry and no recovery save names it.
func pruneStaleBase(_ sql: RecordLogSql, docId: String, _ key: RecordLogRecordKey) throws {
    try sql.exec(
        """
        DELETE FROM record_log_stale_bases
         WHERE doc_id = ? AND _type = ? AND _id = ?
           AND NOT EXISTS (SELECT 1 FROM record_log_pending_keys o
                            WHERE o.doc_id = record_log_stale_bases.doc_id
                              AND o._type = record_log_stale_bases._type AND o._id = record_log_stale_bases._id)
           AND NOT EXISTS (SELECT 1 FROM record_log_stale_save_keys s
                            WHERE s.doc_id = record_log_stale_bases.doc_id
                              AND s._type = record_log_stale_bases._type AND s._id = record_log_stale_bases._id)
        """,
        [.text(docId), .text(key.model), .text(key.id)]
    )
}

/// Store a record's base (`base`, kept when one is stored) and expected row.
private func staleKeepBase(_ ctx: StaleRecoveryContext, _ key: RecordLogRecordKey, base: RecordLogRow?, expected: RecordLogRow?) throws {
    try ctx.sql.exec(
        """
        INSERT INTO record_log_stale_bases (doc_id, _type, _id, base, expected) VALUES (?, ?, ?, ?, ?)
          ON CONFLICT (doc_id, _type, _id) DO UPDATE SET expected = excluded.expected
        """,
        [ctx.doc, .text(key.model), .text(key.id), staleRowText(base), staleRowText(expected)]
    )
}

// MARK: - The judge

/// One save to judge: as the app wrote it, its place in the order, and whether it may have reached the room before.
struct StaleJudgeItem {
    var save: String
    var original: RecordLogPendingEntry
    /// Its place in the order, when stored before.
    var ord: Int?
    var uncertain: Bool
    /// The withdrawn entry's number, reported back; `-1` for a save judged again from the store.
    var seq: Int
    /// Whether the save is stored (judged again): one that applies leaves the store.
    var stored = false
}

/// The judging of saves refused as stale, in their order, against the rows
/// the device expected each to land on: the state one pass keeps.
final class StaleJudge {
    var out = StaleRecovery()
    let ctx: StaleRecoveryContext
    let bases: [RecordLogRecordKey: StaleBase]
    fileprivate let working: StaleOverlay
    private let confirmed: RecordLogRowTable
    /// Each record's expected row before the next save on it.
    var expected: StaleRows = [:]
    /// Each record a listed, resolving or waiting save holds, with the earliest such save's place.
    var held: [RecordLogRecordKey: Int]
    /// The records whose stored base a kept save of this pass holds.
    private var kept = Set<RecordLogRecordKey>()
    /// Every record a judged save names, in the order first named.
    private(set) var named: [RecordLogRecordKey] = []
    private var namedSet = Set<RecordLogRecordKey>()

    init(_ ctx: StaleRecoveryContext, bases: [RecordLogRecordKey: StaleBase]) throws {
        self.ctx = ctx
        self.bases = bases
        confirmed = try ctx.tables.confirmed()
        working = StaleOverlay(confirmed)
        held = try staleHeldRecords(ctx.sql, docId: ctx.docId)
    }

    func current(_ key: RecordLogRecordKey) throws -> RecordLogRow? { try confirmed.row(key) }

    func name(_ key: RecordLogRecordKey) {
        if namedSet.insert(key).inserted { named.append(key) }
    }

    /// An upsert as what it resolves to now: in the confirmed rows with this
    /// pass's re-sends over them, a patch of the record holding its key, else
    /// the create of its own id; `upsertOn` dropped, so the room judges the
    /// guards on the record they were built for. `nil` when that record has no
    /// stored base (another client's record took the key since the save was made).
    func resolveUpsert(_ entry: RecordLogPendingEntry) -> RecordLogPendingEntry? {
        guard let resolved = try? recordLogResolveEntry(working, entry) else { return nil }
        let target = RecordLogRecordKey(model: entry.m.model, id: resolved.alias?.to ?? entry.m.id)
        guard bases[target] != nil else { return nil }
        var out = entry
        out.m = resolved.mutations[0]
        out.also = resolved.mutations.count > 1 ? Array(resolved.mutations.dropFirst()) : nil
        out.upsertOn = nil
        out.alias = nil
        return out
    }

    /// A record's expected row before the next save on it.
    func expectedOf(_ key: RecordLogRecordKey) throws -> RecordLogRow? {
        if let known = expected[key] { return known }
        // A record with no stored base was written against the rows as they
        // stood after the catch-up (committed while it ran): those are expected.
        let row = try bases[key].map(\.expected) ?? current(key)
        expected.updateValue(row, forKey: key)
        return row
    }

    /// The records hold back the saves after `ord`; a save stored with no place of its own goes last.
    func hold(_ keys: [RecordLogRecordKey], _ ord: Int?) {
        for key in keys { held[key] = min(held[key] ?? Int.max, ord ?? Int.max) }
    }

    /// Whether a save on `keys` at `ord` waits behind a listed, resolving or waiting save before it.
    func blocked(_ keys: [RecordLogRecordKey], _ ord: Int?) -> Bool {
        keys.contains { key in
            guard let at = held[key] else { return false }
            return ord == nil || at < ord!
        }
    }

    /// The stored base of each record a kept save names, with the expected row before the first kept save on it.
    func keepBases(_ keys: [RecordLogRecordKey], _ before: StaleRows) throws {
        for key in keys where kept.insert(key).inserted {
            let row = before.rowOf(key)
            try staleKeepBase(ctx, key, base: bases[key].map(\.base) ?? row, expected: row)
        }
    }

    /// The base a record's listing carries: its stored base, else the row the save was written over.
    func baseOf(_ key: RecordLogRecordKey, _ before: RecordLogRow?) -> RecordLogRow? {
        bases[key].map(\.base) ?? before
    }

    /// A save's records as a listing carries them.
    func listing(
        _ keys: [RecordLogRecordKey], _ before: StaleRows, _ mine: StaleRows,
        _ reasons: [RecordLogRecordKey: StaleWriteReason], _ fields: [RecordLogRecordKey: [String]]
    ) throws -> [StaleWriteConflictRecord] {
        try keys.map { key in
            let reason = reasons[key]
            return StaleWriteConflictRecord(
                model: key.model, id: key.id, base: baseOf(key, before.rowOf(key)), mine: mine.rowOf(key),
                current: try current(key), fields: reason == nil ? [] : (fields[key] ?? []), reason: reason
            )
        }
    }

    /// The reasons in the order their records come in the save, each once.
    private func distinct(_ keys: [RecordLogRecordKey], _ reasons: [RecordLogRecordKey: StaleWriteReason]) -> [StaleWriteReason] {
        var out: [StaleWriteReason] = []
        for key in keys { if let reason = reasons[key], !out.contains(reason) { out.append(reason) } }
        return out
    }

    /// The save goes to resolution: to the resolver when one is registered
    /// (`resolving`), else into the list (`conflict`). A save `listed` goes
    /// into the list whatever the resolver (a merged answer the room cannot judge).
    func conflict(
        _ item: StaleJudgeItem, _ keys: [RecordLogRecordKey], _ before: StaleRows, _ mine: StaleRows,
        _ reasons: [RecordLogRecordKey: StaleWriteReason], _ fields: [RecordLogRecordKey: [String]], listed: Bool = false
    ) throws {
        let state = ctx.resolver && !listed ? "resolving" : "conflict"
        try keepBases(keys, before)
        try stalePutSave(
            ctx, id: item.save, entry: item.original, uncertain: item.uncertain, state: state, seq: nil,
            detail: ["records": .array(try listing(keys, before, mine, reasons, fields).map(\.json))], ord: item.ord
        )
        hold(keys, item.ord)
        // The saves waiting on it are judged, once it is answered, against the rows it would leave.
        for key in keys { expected.updateValue(mine.rowOf(key), forKey: key) }
        let listedSave = StaleRecovery.Listed(seq: item.seq, save: item.save, reasons: distinct(keys, reasons))
        if state == "resolving" { out.resolving.append(listedSave) } else { out.unresolved.append(listedSave) }
        ctx.tables.logStale(
            "[record-log] stale-conflict \(ctx.docId): save \(item.save) "
                + (state == "resolving" ? "goes to the resolver" : "is listed") + ": \(listedSave.reasons.map(\.rawValue).joined(separator: ", "))"
        )
    }

    /// Re-send a save: one new entry of the writer, in the open epoch, at the
    /// cursor, carrying `send`, recorded as `resent` with the guards it carries
    /// and the rows they were judged against.
    func resend(
        _ item: StaleJudgeItem, _ keys: [RecordLogRecordKey], _ send: [RecordLogMutation], _ guards: [StaleRecordGuard],
        _ judgedAgainst: StaleRows, shown: Bool, ts: Int64?
    ) throws {
        let tables = ctx.tables
        let state = try tables.writerState(ctx.writer)
        let resend = RecordLogPendingEntry(
            seq: state.nextSeq, e: try tables.epochs().open, k: try tables.cursor(), m: send[0],
            also: send.count > 1 ? Array(send.dropFirst()) : nil, ts: ts,
            stale: RecordLogStaleMark(save: item.save, shown: shown)
        )
        try tables.setWriterState(ctx.writer, RecordLogWriterState(nextSeq: state.nextSeq + 1, resumedAt: state.resumedAt))
        try tables.putPending(ctx.writer, resend)
        // What the re-send was guarded with and judged against: a refusal of
        // it is told apart from one of the app's own guards by these.
        var resent: [String: JSONValue] = [
            "guards": .array(guards.map(\.json)),
            "expected": .array(keys.map { key in
                ["model": .string(key.model), "id": .string(key.id), "row": judgedAgainst.rowOf(key).map(JSONValue.object) ?? .null]
            }),
        ]
        if let code = ctx.code { resent["code"] = .string(code) }
        try stalePutSave(
            ctx, id: item.save, entry: item.original, uncertain: item.uncertain, state: "resent", seq: resend.seq,
            detail: ["resent": .object(resent)], ord: item.ord
        )
        try keepBases(keys, judgedAgainst)
        for mutation in send { try working.apply(mutation) }
        out.resent.append(StaleRecovery.Resent(from: item.seq, to: resend.seq, save: item.save))
        out.entries.append(resend)
    }

    /// The save is applied with nothing to send: a stored one leaves the store.
    func applied(_ item: StaleJudgeItem, _ keys: [RecordLogRecordKey]) throws {
        if item.stored { try staleForgetSave(ctx.sql, docId: ctx.docId, item.save) }
        out.applied.append(StaleRecovery.Applied(
            seq: item.seq, save: item.save,
            rows: try keys.map { RecordLogCurrentRecord(model: $0.model, id: $0.id, row: try current($0)) }
        ))
    }

    /// Judge one save, in order: re-send, apply, list or hold it back, as the file says.
    func judge(_ input: StaleJudgeItem) throws {
        // An upsert is judged, and re-sent, as what its key resolves to now.
        var item = input
        if input.original.upsertOn != nil, let resolved = resolveUpsert(input.original) { item.original = resolved }
        let original = item.original
        let mutations = original.mutations
        let keys = staleRecordsOf(mutations)
        for key in keys { name(key) }

        // Each record's expected row before the save, and its row just after it ("mine").
        var before: StaleRows = [:]
        for key in keys { before.updateValue(try expectedOf(key), forKey: key) }
        let mine = staleRowsAfter(mutations, before)
        var reasons: [RecordLogRecordKey: StaleWriteReason] = [:]
        var fieldsOf: [RecordLogRecordKey: [String]] = [:]

        // Waiting behind a listed conflict (or one with the resolver) on one of
        // its records: kept, in order. Only a save ahead of it holds it back: a
        // re-send refused again keeps its place, and a save listed after that
        // place does not hold it.
        if blocked(keys, item.ord) {
            try keepBases(keys, before)
            try stalePutSave(
                ctx, id: item.save, entry: original, uncertain: item.uncertain, state: "waiting", seq: nil,
                detail: ["records": .array(try listing(keys, before, mine, reasons, fieldsOf).map(\.json))], ord: item.ord
            )
            hold(keys, item.ord)
            // Judged after the save it waits on, against the rows that save leaves.
            for key in keys { expected.updateValue(mine.rowOf(key), forKey: key) }
            out.waiting.append(StaleRecovery.Waiting(seq: item.seq, save: item.save))
            return
        }

        var send: [RecordLogMutation] = []
        var guards: [StaleRecordGuard] = []
        var applied = false

        if original.upsertOn != nil {
            // The record the upsert's key resolves to has no base to guard against.
            for key in keys { reasons[key] = .unsupported }
        } else if item.uncertain && mutations.contains(where: { $0.kind == .increment }) {
            for m in mutations where m.kind == .increment { reasons[m.key] = .ambiguous }
        } else if try item.uncertain && keys.allSatisfy({ key in
            let now = try working.row(key)
            guard let after = mine.rowOf(key) else { return now == nil }
            let fields = mutations.filter { $0.key == key }.flatMap(staleWrittenFields)
            return now != nil && staleChangedFields(now, after, fields).isEmpty
        }) {
            // It reached the room before: the rows already hold what it wrote.
            applied = true
        } else {
            // A delete of a record that is gone (and stays gone) is a no-op.
            var gone = Set<RecordLogRecordKey>()
            for key in keys {
                let own = mutations.filter { $0.key == key }
                if own.allSatisfy({ $0.kind == .delete }), try working.row(key) == nil { gone.insert(key) }
            }
            let live = mutations.filter { !gone.contains($0.key) }
            if live.isEmpty {
                applied = true
            } else {
                let built = staleWriteGuards(live) { before.rowOf($0) }
                for guardOf in built.records {
                    let key = guardOf.key
                    let own = live.filter { $0.key == key }
                    let first = own[0]
                    let was = before.rowOf(key)
                    let now = try working.row(key)
                    let alone = staleWriteGuards(own) { _ in was }
                    if alone.problem != nil || alone.wire > ctx.wire
                        || staleGuardDepthProblem(ctx.sql, documentId: ctx.docId, alone.mutations) != nil {
                        reasons[key] = .unsupported
                    } else if (first.kind == .patch || first.kind == .increment) && now == nil && was != nil {
                        reasons[key] = .deleted
                    } else if first.kind == .create && first.ifNotExists && now != nil {
                        // The app's own `ifNotExists` is its guard, whatever the base:
                        // the re-send carries it, and the room's refusal is handed back
                        // as it would have been.
                    } else if first.kind == .create && guardOf.ifNotExists && now != nil {
                        reasons[key] = .exists
                    } else if try !staleGuardHolds(ctx.sql, documentId: ctx.docId, guardOf, now) {
                        reasons[key] = .changed
                        let fields = first.kind == .delete || first.kind == .create ? nil : own.flatMap(staleWrittenFields)
                        fieldsOf[key] = staleChangedFields(was, now, fields)
                    }
                }
                // The guards carry the expected values: measured as the room
                // measures an entry, they may take the re-send past the size limit.
                if reasons.isEmpty && staleEntryBytes(built.mutations) > RecordLogTransport.entryMaxBytes {
                    for key in keys { reasons[key] = .unsupported }
                }
                if reasons.isEmpty {
                    send = built.mutations
                    guards = built.records
                }
            }
        }

        if applied {
            try self.applied(item, keys)
            // Its own outcome is the expected row before it with its own mutations
            // applied, never the confirmed row, which may hold others' later writes.
            for key in keys { expected.updateValue(mine.rowOf(key), forKey: key) }
            return
        }

        if !reasons.isEmpty { return try conflict(item, keys, before, mine, reasons, fieldsOf) }

        if try !roomInBudget() { return try awaitBudget(item, keys, before, mine) }
        try resend(item, keys, send, guards, before, shown: !recordLogGuessHeld(original), ts: original.ts)
        for key in keys { expected.updateValue(mine.rowOf(key), forKey: key) }
    }

    /// Whether this client's copy of the epoch budget takes one more entry, as
    /// a write's own check says (moving to the next open epoch when the current one is full).
    func roomInBudget() throws -> Bool {
        do {
            try RecordLogRules(tables: ctx.tables, writer: ctx.writer).budgetCheck(documentId: ctx.docId)
            return true
        } catch let error as JsBaoError where error.code == .documentEpochBudget {
            return false
        }
    }

    /// The save would be re-sent, but both open epochs of this client's copy
    /// are full: it waits, in its place, and is judged again once the room
    /// rotates. Later saves on its records wait behind it.
    func awaitBudget(_ item: StaleJudgeItem, _ keys: [RecordLogRecordKey], _ before: StaleRows, _ mine: StaleRows) throws {
        try keepBases(keys, before)
        try stalePutSave(
            ctx, id: item.save, entry: item.original, uncertain: item.uncertain, state: "waiting", seq: nil,
            detail: ["records": .array(try listing(keys, before, mine, [:], [:]).map(\.json)), "budget": true], ord: item.ord
        )
        hold(keys, item.ord)
        for key in keys { expected.updateValue(mine.rowOf(key), forKey: key) }
        out.waiting.append(StaleRecovery.Waiting(seq: item.seq, save: item.save))
        out.budget = true
        ctx.tables.logStale(
            "[record-log] stale-budget \(ctx.docId): save \(item.save) waits for the room to rotate; both open epochs of this copy are full"
        )
    }

    /// An answered save that cannot be re-sent for want of budget keeps its answer, in its place, for the next pass.
    func keepAnswered(_ item: StaleJudgeItem, _ keys: [RecordLogRecordKey]) throws {
        try ctx.sql.exec("UPDATE record_log_stale_saves SET state = 'answered' WHERE doc_id = ? AND save_id = ?", [ctx.doc, .text(item.save)])
        hold(keys, item.ord)
        out.budget = true
        ctx.tables.logStale("[record-log] stale-budget \(ctx.docId): the answer to save \(item.save) waits for the room to rotate")
    }

    /// The row the confirmed rows show, with this pass's re-sends over them.
    func workingRow(_ key: RecordLogRecordKey) throws -> RecordLogRow? { try working.row(key) }

    /// A save this pass re-sent writes its rows: the saves after it read them.
    func lay(_ mutation: RecordLogMutation) throws { try working.apply(mutation) }

    /// A record only applied saves of this pass named keeps its base while
    /// another entry names it: it now expects what they left.
    func finish() throws {
        for key in named where !kept.contains(key) {
            try ctx.sql.exec(
                "UPDATE record_log_stale_bases SET expected = ? WHERE doc_id = ? AND _type = ? AND _id = ?",
                [staleRowText(expected.rowOf(key)), ctx.doc, .text(key.model), .text(key.id)]
            )
        }
    }
}

// MARK: - Recovery

/// Recover the saves a stale refusal withdrew, in `seq` order: re-send,
/// apply, list or hold back each, as the file says. Call it in the
/// transaction that withdrew them, with the bases read before the withdrawal
/// (a base goes with the last entry naming its record, so the withdrawal
/// pruned them). Each record a kept save (re-sent, listed or waiting) names
/// gets its stored base back, with the expected row before the first such
/// save on it; a record only applied saves named keeps, when another entry
/// still holds its base, the expected row they leave.
///
/// - Parameters:
///   - withdrawn: The withdrawn entries, void markers excluded, in `seq` order.
///   - bases: The document's stored bases, read before the withdrawal.
///   - resentSaves: The writer's re-sent saves (``readResentSaves(_:docId:writer:)``),
///     read before the withdrawal: a re-send refused again (a second long
///     absence) is judged from the save as the app wrote it, under its
///     `saveId` and in its place.
func recoverStaleSaves(
    _ ctx: StaleRecoveryContext, withdrawn: [RecordLogPendingEntry], bases: [RecordLogRecordKey: StaleBase],
    resentSaves: [String: StaleStoredSave] = [:]
) throws -> StaleRecovery {
    let judge = try StaleJudge(ctx, bases: bases)
    let priorThrough = try stalePriorThrough(ctx)
    for entry in withdrawn {
        let save = entry.stale?.save ?? "\(ctx.writer):\(entry.seq)"
        // A re-send refused again (a second long absence) is judged from the
        // save as the app wrote it: its first re-send's guards are not the app's.
        let stored = entry.stale != nil ? resentSaves[save] : nil
        var original = stored?.entry ?? entry
        original.stale = nil
        // Uncertain when this entry (the re-send, for one refused again) left on an earlier connection.
        try judge.judge(StaleJudgeItem(save: save, original: original, ord: stored?.ord, uncertain: entry.seq <= priorThrough, seq: entry.seq))
    }
    try judge.finish()
    for resent in judge.out.resent {
        ctx.tables.logStale("[record-log] stale-resend \(ctx.docId): save \(resent.save) re-sent as \(resent.to), guarded")
    }
    return judge.out
}

// MARK: - Answers

/// A row's values split as a write carries them: scalars in `fields`, string sets as members.
private func staleValuesOf(_ values: [String: JSONValue]) -> (fields: [String: JSONValue], sets: [(String, [String])]) {
    var fields: [String: JSONValue] = [:]
    var sets: [(String, [String])] = []
    for field in values.keys.sorted(by: staleBytesBefore) where field != "id" {
        let value = values[field]!
        if case .array(let members) = value {
            sets.append((field, members.map { $0.stringValue ?? RecordLogJSON.text($0) }))
        } else {
            fields[field] = value
        }
    }
    return (fields, sets)
}

/// The mutations of `key` writing `fields` and the member changes `changes`:
/// one, unless a field's changes name two members Swift's `String` equality
/// merges (the two spellings of "é"), which go in further patches of the
/// record, one spelling each (``RecordLogMemberChanges/rounds()``), so the
/// save carries them together and the record ends as one write would leave it.
/// The first is a `kind`, the others patches; empty when a patch changes nothing.
private func staleRoundMutations(
    _ key: RecordLogRecordKey, kind: RecordLogWriteKind, fields: [String: JSONValue],
    changes: [(String, RecordLogMemberChanges)]
) -> [RecordLogMutation] {
    var rounds: [String: [[String: Bool]]] = [:]
    for (field, change) in changes {
        let maps = change.rounds().filter { !$0.isEmpty }
        if !maps.isEmpty { rounds[field] = maps }
    }
    if kind == .patch && fields.isEmpty && rounds.isEmpty { return [] }
    let count = max(1, rounds.values.map(\.count).max() ?? 1)
    return (0..<count).map { round in
        let deltas = rounds.compactMapValues { round < $0.count ? $0[round] : nil }
        return RecordLogMutation(
            model: key.model, id: key.id, kind: round == 0 ? kind : .patch,
            fields: round == 0 && (kind == .create || !fields.isEmpty) ? fields : nil,
            stringSetDeltas: deltas.isEmpty ? nil : deltas
        )
    }
}

/// A create of `key` holding `row`'s values: a string set travels as its
/// members (`stringSetDeltas`), never as an array, each member by its bytes.
private func staleCreating(_ key: RecordLogRecordKey, _ row: [String: JSONValue]) -> [RecordLogMutation] {
    let (fields, sets) = staleValuesOf(row)
    let changes = sets.map { field, members -> (String, RecordLogMemberChanges) in
        var change = RecordLogMemberChanges()
        for member in members { change.set(member, true) }
        return (field, change)
    }
    return staleRoundMutations(key, kind: .create, fields: fields, changes: changes)
}

/// A patch of `key`, now `now`, to `values`: a string set as the members to
/// add and remove, compared by their bytes; every scalar field written, as
/// js-bao's `patching` writes it, so the merged intent is guarded and rebases
/// what waits behind it. With `changesOnly`, a scalar field already holding
/// its value is left out too: empty then when the merge changes nothing.
private func stalePatching(
    _ key: RecordLogRecordKey, _ now: RecordLogRow, _ values: [String: JSONValue], changesOnly: Bool = false
) -> [RecordLogMutation] {
    var (fields, sets) = staleValuesOf(values)
    if changesOnly { fields = fields.filter { staleCanonical(now[$0.key]) != staleCanonical($0.value) } }
    let changes = sets.map { field, members -> (String, RecordLogMemberChanges) in
        let held = now[field]?.arrayValue?.map { $0.stringValue ?? RecordLogJSON.text($0) } ?? []
        var change = RecordLogMemberChanges()
        for member in held where !members.contains(where: { recordLogSameText($0, member) }) { change.set(member, false) }
        for member in members where !held.contains(where: { recordLogSameText($0, member) }) { change.set(member, true) }
        return (field, change)
    }
    return staleRoundMutations(key, kind: .patch, fields: fields, changes: changes)
}

/// The resolver's pass ending: the saves it was asked about, its answers to
/// them, and, by save, the `current` row of each record it was given.
struct StaleResolverPass: Sendable {
    var asked: [String]
    var answers: [StaleWriteResolution]
    var seen: [String: [StaleSeenRow]] = [:]
}

/// A record's `current` row as the app was given it when it answered.
struct StaleSeenRow: Sendable, Equatable {
    var model: String
    var id: String
    var row: RecordLogRow?

    var json: JSONValue { ["model": .string(model), "id": .string(id), "row": row.map(JSONValue.object) ?? .null] }

    init(model: String, id: String, row: RecordLogRow?) {
        self.model = model
        self.id = id
        self.row = row
    }

    init?(json: JSONValue?) {
        guard let model = json?["model"]?.stringValue, let id = json?["id"]?.stringValue else { return nil }
        self.init(model: model, id: id, row: json?["row"]?.objectValue)
    }

    var key: RecordLogRecordKey { RecordLogRecordKey(model: model, id: id) }
}

/// What answering saves refused as stale did, and the records whose rows may have changed.
struct StaleAnswered {
    var recovered: StaleRecovery
    var touched: [RecordLogRecordKey]
}

/// A listed save's stored detail, as JSON: its records as listed, the app's
/// answer once it gave one, and the `current` rows it answered over.
private func staleDetailObject(_ value: Format2SqlValue?) -> [String: JSONValue] {
    staleJSON(value)?.objectValue ?? [:]
}

/// The saves the app answered are applied, each atomically, in their order,
/// and every save waiting behind a listed one is judged again against the
/// expected rows the answers leave (the saves before it rebase them):
///
/// - `mine` re-sends the save with no generated guard; the app's own guards
///   stay on its records not in conflict and go on the ones in conflict; a
///   record others deleted is created again holding `mine` (an increment
///   counted once);
/// - `theirs` drops it;
/// - `merged` replaces it with one save writing the merged records, guarded
///   against the `current` rows the app was given when it answered; a record
///   changed since sends it back to resolution (a merged save those guards
///   cannot be sent for is listed `unsupported`, never offered to the
///   resolver again).
///
/// The answers are those stored with ``staleRecordAnswers(_:docId:answers:current:)``
/// (state `answered`). With `resolver`, its pass ends too: each save asked
/// of it in state `resolving` takes its answer, kept with the rows the
/// resolver was given, and one it left out enters the list. With `defer`
/// (the room's wire version is not known: the writer is not open) the
/// resolver's answers are stored and nothing is judged. js-bao's `answerStaleSaves`.
func staleAnswerSaves(
    _ ctx: StaleRecoveryContext, bases: [RecordLogRecordKey: StaleBase], resolver: StaleResolverPass? = nil, defer deferred: Bool = false
) throws -> StaleAnswered {
    let sql = ctx.sql
    var touched: [RecordLogRecordKey] = []
    var early = StaleRecovery()
    if let resolver {
        var answers: [String: StaleWriteResolution] = [:]
        for answer in resolver.answers { answers[answer.saveId] = answer }
        for save in resolver.asked {
            guard let row = try sql.first(
                "SELECT entry, detail FROM record_log_stale_saves WHERE doc_id = ? AND save_id = ? AND state = 'resolving'",
                [ctx.doc, .text(save)]
            ) else { continue }
            var detail = staleDetailObject(row["detail"])
            let keys = RecordLogPendingEntry(stored: staleJSON(row["entry"]))?.keys ?? []
            if let answer = answers[save] {
                detail["answer"] = answer.json
                if let seen = resolver.seen[save] { detail["seen"] = .array(seen.map(\.json)) }
                try sql.exec(
                    "UPDATE record_log_stale_saves SET state = 'answered', detail = ? WHERE doc_id = ? AND save_id = ?",
                    [.text(RecordLogJSON.text(.object(detail))), ctx.doc, .text(save)]
                )
            } else {
                // Left out (or the resolver failed): into the list, its rows reverted.
                try sql.exec("UPDATE record_log_stale_saves SET state = 'conflict' WHERE doc_id = ? AND save_id = ?", [ctx.doc, .text(save)])
                var reasons: [StaleWriteReason] = []
                for record in detail["records"]?.arrayValue ?? [] {
                    if let reason = StaleWriteConflictRecord(json: record)?.reason, !reasons.contains(reason) { reasons.append(reason) }
                }
                early.unresolved.append(StaleRecovery.Listed(seq: -1, save: save, reasons: reasons))
            }
            touched.append(contentsOf: keys)
        }
    }

    if deferred { return StaleAnswered(recovered: early, touched: touched) }

    let rows = try sql.rows(
        "SELECT save_id, ord, entry, uncertain, state, detail FROM record_log_stale_saves WHERE doc_id = ? ORDER BY ord", [ctx.doc]
    )
    if !rows.contains(where: { $0["state"].stringValue == "answered" || $0["state"].stringValue == "waiting" }) {
        return StaleAnswered(recovered: early, touched: touched)
    }
    // The saves judged in this pass hold nothing back while they are judged.
    try sql.exec("UPDATE record_log_stale_saves SET state = 'judging' WHERE doc_id = ? AND state IN ('answered', 'waiting')", [ctx.doc])
    let judge = try StaleJudge(ctx, bases: bases)
    judge.out.unresolved.append(contentsOf: early.unresolved)

    for row in rows {
        guard let save = row["save_id"].stringValue, let original = RecordLogPendingEntry(stored: staleJSON(row["entry"])) else { continue }
        let mutations = original.mutations
        let keys = staleRecordsOf(mutations)
        let item = StaleJudgeItem(
            save: save, original: original, ord: row["ord"].intValue, uncertain: row["uncertain"].intValue == 1, seq: -1, stored: true
        )
        let state = row["state"].stringValue
        let detail = staleDetailObject(row["detail"])
        if state == "waiting" {
            touched.append(contentsOf: keys)
            try judge.judge(item)
            continue
        }
        var before: StaleRows = [:]
        for key in keys { before.updateValue(try judge.expectedOf(key), forKey: key) }
        let mine = staleRowsAfter(mutations, before)
        guard state == "answered", let answer = StaleWriteResolution(json: detail["answer"]) else {
            // Re-sent and unanswered, listed, or with the resolver: the saves after
            // it were written over what it leaves; a re-send's rows are on their way.
            if state == "resent" { for m in mutations { try judge.lay(m) } }
            for key in keys { judge.expected.updateValue(mine.rowOf(key), forKey: key) }
            continue
        }
        touched.append(contentsOf: keys)
        for key in keys { judge.name(key) }
        try staleAnswerOne(judge, item, keys, mutations, before, mine, detail, answer)
    }
    try judge.finish()
    for key in touched { try pruneStaleBase(sql, docId: ctx.docId, key) }
    return StaleAnswered(recovered: judge.out, touched: touched)
}

/// Apply the app's answer to one save, as ``staleAnswerSaves(_:bases:resolver:defer:)`` says.
private func staleAnswerOne(
    _ judge: StaleJudge, _ item: StaleJudgeItem, _ keys: [RecordLogRecordKey], _ mutations: [RecordLogMutation],
    _ before: StaleRows, _ mine: StaleRows, _ detail: [String: JSONValue], _ answer: StaleWriteResolution
) throws {
    let ctx = judge.ctx
    func advance(_ rows: StaleRows) {
        for key in keys { judge.expected.updateValue(rows.rowOf(key), forKey: key) }
    }
    let records = (detail["records"]?.arrayValue ?? []).compactMap { StaleWriteConflictRecord(json: $0) }

    switch answer.answer {
    case .theirs:
        try staleForgetSave(ctx.sql, docId: ctx.docId, item.save)
        judge.out.discarded.append(item.save)
        ctx.tables.logStale("[record-log] stale-resolution \(ctx.docId): save \(item.save) answered \"theirs\"; dropped")
        // The saves after it were written over what it would have left.
        return advance(mine)

    case .mine:
        // The save as the app wrote it, over what others wrote.
        let inConflict = Set(records.filter { $0.reason != nil }.map(\.key))
        var send: [RecordLogMutation] = []
        for key in keys {
            let own = mutations.filter { $0.key == key }
            let now = try judge.workingRow(key)
            let after = mine.rowOf(key)
            if now == nil, let after, own[0].kind != .create {
                // Others deleted it: created again holding what the save left. On a
                // record not in conflict the app's own condition stays (one that
                // needs a live record then fails, and the save is handed back whole).
                var revive = staleCreating(key, after)
                let conditions = inConflict.contains(key) ? [] : own.compactMap(\.condition)
                if !conditions.isEmpty { revive[0].condition = conditions.count == 1 ? conditions[0] : ["$and": .array(conditions)] }
                send.append(contentsOf: revive)
                continue
            }
            for m in own {
                // A delete of a record that is gone is a no-op.
                if m.kind == .delete && now == nil { continue }
                var copy = m
                if inConflict.contains(key) {
                    copy.condition = nil
                    copy.ifNotExists = false
                }
                send.append(copy)
            }
        }
        ctx.tables.logStale("[record-log] stale-resolution \(ctx.docId): save \(item.save) answered \"mine\"; re-sent unguarded")
        if send.isEmpty {
            try judge.applied(item, keys)
        } else if try !judge.roomInBudget() {
            try judge.keepAnswered(item, keys)
        } else {
            try judge.resend(item, keys, send, [], before, shown: true, ts: item.original.ts)
        }
        return advance(mine)

    case .merged(let merged):
        // One save writing the merged records, guarded against the rows the
        // app was given when it answered (the rows now, for a record it was
        // not given): a change it never saw sends the save back to resolution.
        var seen: StaleRows = [:]
        for row in (detail["seen"]?.arrayValue ?? []).compactMap({ StaleSeenRow(json: $0) }) { seen.updateValue(row.row, forKey: row.key) }
        func seenRow(_ key: RecordLogRecordKey) throws -> RecordLogRow? {
            if let row = seen[key] { return row }
            return try judge.workingRow(key)
        }
        var send: [RecordLogMutation] = []
        // Whether the merge writes nothing the rows it was given do not hold already (E13).
        var changesNothing = true
        for record in merged {
            let key = record.key
            let was = try seenRow(key)
            switch record {
            case .delete:
                // A delete of a record that is gone (as seen, or now) is a no-op.
                if was != nil, try judge.workingRow(key) != nil {
                    send.append(RecordLogMutation(model: key.model, id: key.id, kind: .delete))
                    changesNothing = false
                }
            case .values(_, _, let values):
                if let was {
                    send.append(contentsOf: stalePatching(key, was, values))
                    if !stalePatching(key, was, values, changesOnly: true).isEmpty { changesNothing = false }
                } else {
                    send.append(contentsOf: staleCreating(key, values))
                    changesNothing = false
                }
            }
        }
        let mergedKeys = staleRecordsOf(send)
        var replaced = item.original
        if let first = send.first { replaced.m = first }
        replaced.also = send.count > 1 ? Array(send.dropFirst()) : nil
        replaced.upsertOn = nil
        replaced.alias = nil
        var was: StaleRows = [:]
        for key in mergedKeys { was.updateValue(try seenRow(key), forKey: key) }
        // The merged records now expect what the merge leaves over what was expected; the others what the save left.
        var expectedBefore: StaleRows = [:]
        for key in mergedKeys { expectedBefore.updateValue(try judge.expectedOf(key), forKey: key) }
        var leaves = mine
        for (key, row) in staleRowsAfter(send, expectedBefore) { leaves.updateValue(row, forKey: key) }
        if send.isEmpty {
            try judge.applied(item, keys)
            return advance(leaves)
        }
        let built = staleWriteGuards(send) { was.rowOf($0) }
        // A merge that writes only what the rows it was given hold counts as
        // applied with nothing sent, but only while the rows now still hold
        // all of it (its guards, which cover every field it names, hold): a
        // field changed meanwhile sends it back to resolution below (6918-C9).
        if changesNothing, try built.records.allSatisfy({ try staleGuardHolds(ctx.sql, documentId: ctx.docId, $0, try judge.workingRow($0.key)) }) {
            try judge.applied(item, keys)
            return advance(leaves)
        }
        var mergedItem = item
        mergedItem.original = replaced
        let unsupported = built.problem != nil || built.wire > ctx.wire
            || staleGuardDepthProblem(ctx.sql, documentId: ctx.docId, built.mutations) != nil
            || staleEntryBytes(built.mutations) > RecordLogTransport.entryMaxBytes
        if unsupported {
            // Listed, never offered to the resolver again: nothing it answers can be sent.
            ctx.tables.logStale(
                "[record-log] stale-unsupported \(ctx.docId): the merged answer to save \(item.save) needs a later wire version "
                    + "than the room's \(ctx.wire), or a guard past the limits; listed"
            )
            var reasons: [RecordLogRecordKey: StaleWriteReason] = [:]
            for key in mergedKeys { reasons[key] = .unsupported }
            try judge.conflict(mergedItem, mergedKeys, was, staleRowsAfter(send, was), reasons, [:], listed: true)
            return advance(leaves)
        }
        // Judged against the rows now: a record changed since the app was given it
        // goes back to resolution with the new `current`, the merged save as mine.
        var reasons: [RecordLogRecordKey: StaleWriteReason] = [:]
        var fieldsOf: [RecordLogRecordKey: [String]] = [:]
        for guardOf in built.records {
            let key = guardOf.key
            let now = try judge.workingRow(key)
            let prior = was.rowOf(key)
            if try staleGuardHolds(ctx.sql, documentId: ctx.docId, guardOf, now) { continue }
            guard let first = send.first(where: { $0.key == key }) else { continue }
            if now == nil && prior != nil {
                reasons[key] = .deleted
            } else if guardOf.ifNotExists && now != nil {
                reasons[key] = .exists
            } else {
                reasons[key] = .changed
                let fields = first.kind == .delete || first.kind == .create ? nil : send.filter { $0.key == key }.flatMap(staleWrittenFields)
                fieldsOf[key] = staleChangedFields(prior, now, fields)
            }
        }
        if !reasons.isEmpty {
            ctx.tables.logStale(
                "[record-log] stale-conflict \(ctx.docId): the merged answer to save \(item.save) was given rows that changed since; "
                    + "back to resolution"
            )
            try judge.conflict(mergedItem, mergedKeys, was, staleRowsAfter(send, was), reasons, fieldsOf)
            return advance(leaves)
        }
        if try !judge.roomInBudget() {
            try judge.keepAnswered(item, keys)
            return advance(leaves)
        }
        ctx.tables.logStale(
            "[record-log] stale-resolution \(ctx.docId): save \(item.save) answered with a merge; re-sent guarded against the rows it was given"
        )
        try judge.resend(mergedItem, mergedKeys, built.mutations, built.records, was, shown: true, ts: item.original.ts)
        advance(leaves)
    }
}

/// Store the app's answers to listed conflicts, durably, for
/// ``staleAnswerSaves(_:bases:resolver:defer:)`` to apply once the db3 is
/// live. Each answer names a save in the list; an unknown one throws, naming
/// it, and nothing is stored. Each is kept with its records' `current` rows
/// as they are now, the rows a merged answer is guarded against.
///
/// - Throws: `JsBaoError(.invalidArgument)` naming each `saveId` that is not in the list.
@discardableResult
func staleRecordAnswers(
    _ sql: RecordLogSql, docId: String, answers: [StaleWriteResolution], current: (RecordLogRecordKey) throws -> RecordLogRow?
) throws -> Int {
    var listed: [String: [String: JSONValue]] = [:]
    for row in try sql.rows("SELECT save_id, detail FROM record_log_stale_saves WHERE doc_id = ? AND state = 'conflict'", [.text(docId)]) {
        if let save = row["save_id"].stringValue { listed[save] = staleDetailObject(row["detail"]) }
    }
    let unknown = answers.map(\.saveId).filter { listed[$0] == nil }
    if !unknown.isEmpty {
        throw JsBaoError(
            code: .invalidArgument,
            message: "[record-log] \(docId): no listed conflict has the saveId \(unknown.map { "\"\($0)\"" }.joined(separator: ", ")); "
                + "nothing was answered",
            details: ["documentId": .string(docId), "saveIds": .array(unknown.map(JSONValue.string))]
        )
    }
    for answer in answers {
        var detail = listed[answer.saveId] ?? [:]
        let records = (detail["records"]?.arrayValue ?? []).compactMap { StaleWriteConflictRecord(json: $0) }
        detail["answer"] = answer.json
        detail["seen"] = .array(try records.map { StaleSeenRow(model: $0.model, id: $0.id, row: try current($0.key)).json })
        try sql.exec(
            "UPDATE record_log_stale_saves SET state = 'answered', detail = ? WHERE doc_id = ? AND save_id = ?",
            [.text(RecordLogJSON.text(.object(detail))), .text(docId), .text(answer.saveId)]
        )
    }
    return answers.count
}

/// Whether the document holds saves that wait for an answer to be applied
/// (`answered`), for the resolver (`resolving`), or for room in this
/// client's copy of the epoch budget (`budget`: waiting, marked so).
struct StaleAnswersWaiting: Equatable, Sendable {
    var answered = false
    var resolving = false
    var budget = false
}

func staleReadAnswersWaiting(_ sql: RecordLogSql, docId: String) throws -> StaleAnswersWaiting {
    var out = StaleAnswersWaiting()
    for row in try sql.rows(
        """
        SELECT DISTINCT state FROM record_log_stale_saves
         WHERE doc_id = ? AND (state IN ('answered', 'resolving') OR (state = 'waiting' AND json_extract(detail, '$.budget') = 1))
        """,
        [.text(docId)]
    ) {
        switch row["state"].stringValue {
        case "answered": out.answered = true
        case "resolving": out.resolving = true
        default: out.budget = true
        }
    }
    return out
}

/// A recovery save the view shows: its id, its place in the order, the save
/// as the app wrote it, its records as listed, and the records it holds
/// (those its entry names, and the record a queued upsert's guess landed on).
struct StaleShownSave {
    var save: String
    var ord: Int
    var entry: RecordLogPendingEntry
    var records: [StaleWriteConflictRecord]
    var keys: [RecordLogRecordKey]
}

/// The recovery saves whose guesses the view shows, in their order: each
/// with the resolver or waiting for the epoch budget, and each waiting
/// behind one that is not blocked behind a listed conflict. Reads nothing
/// more when none is with the resolver or waiting for the budget.
func shownStaleSaves(_ sql: RecordLogSql, docId: String) throws -> [StaleShownSave] {
    guard try sql.first(
        """
        SELECT 1 AS one FROM record_log_stale_saves
         WHERE doc_id = ? AND (state = 'resolving' OR (state = 'waiting' AND json_extract(detail, '$.budget') = 1)) LIMIT 1
        """,
        [.text(docId)]
    ) != nil else { return [] }
    var blocked = Set<RecordLogRecordKey>()
    var out: [StaleShownSave] = []
    for row in try sql.rows(
        """
        SELECT save_id, ord, state, entry, detail FROM record_log_stale_saves
         WHERE doc_id = ? AND state IN ('conflict', 'answered', 'waiting', 'resolving') ORDER BY ord
        """,
        [.text(docId)]
    ) {
        guard let save = row["save_id"].stringValue, let entry = RecordLogPendingEntry(stored: staleJSON(row["entry"])) else { continue }
        let detail = staleJSON(row["detail"])
        var keys = entry.keys
        if let model = detail?["landed"]?["model"]?.stringValue, let id = detail?["landed"]?["id"]?.stringValue {
            keys.append(RecordLogRecordKey(model: model, id: id))
        }
        let state = row["state"].stringValue
        if state == "conflict" || state == "answered" || (state == "waiting" && keys.contains { blocked.contains($0) }) {
            for key in keys { blocked.insert(key) }
            continue
        }
        out.append(StaleShownSave(
            save: save, ord: row["ord"].intValue ?? 0, entry: entry,
            records: (detail?["records"]?.arrayValue ?? []).compactMap { StaleWriteConflictRecord(json: $0) }, keys: keys
        ))
    }
    return out
}

/// Lay a shown recovery save's guess on `table`. A record the save does not
/// create that others deleted shows the client's row (`mine` as listed: the
/// save over the row it expected, an increment counted once), since a patch
/// of no row guesses nothing; its other records take its mutations.
///
/// - Returns: The records the guess names.
@discardableResult
func applyShownStaleSave(_ table: RecordLogRowTable, _ shown: StaleShownSave) throws -> [RecordLogRecordKey] {
    let mutations = shown.entry.mutations
    var mine: [RecordLogRecordKey: RecordLogRow?] = [:]
    for record in shown.records { mine.updateValue(record.mine, forKey: record.key) }
    var revived = Set<RecordLogRecordKey>()
    for key in staleRecordsOf(mutations) {
        guard let first = mutations.first(where: { $0.key == key }), first.kind != .create,
              let row = mine[key] ?? nil, try table.row(key) == nil else { continue }
        var shownRow = row
        shownRow["id"] = .string(key.id)
        try table.set(key, shownRow)
        revived.insert(key)
    }
    if revived.isEmpty {
        try recordLogApplyGuess(table, shown.entry)
    } else {
        let rest = mutations.filter { !revived.contains($0.key) }
        if let m = rest.first {
            try recordLogApplyGuess(table, RecordLogPendingEntry(
                seq: shown.entry.seq, e: shown.entry.e, k: shown.entry.k, m: m, also: rest.count > 1 ? Array(rest.dropFirst()) : nil
            ))
        }
    }
    return shown.entry.keys
}

/// A new save of `writer` (its entry `entry`, just committed) on a record a
/// recovery save with the resolver, or one shown waiting behind it, touches:
/// it joins the queue behind them, so it never lands under their answer. Its
/// entry stays in line as a void marker, so the room moves past its number,
/// and the save waits (state `waiting`, last in the order) to be judged once
/// the saves before it are answered, against the rows they leave. A save on
/// other records only is left to commit as it is.
///
/// Each record the waiting save names keeps a stored base, taken now where
/// it has none: its expected row is the row the save was written over, so a
/// change others make to it while the save waits is judged as one.
///
/// - Returns: The save's id, or `nil` when it was left to commit.
func queueBehindUndecided(
    _ ctx: StaleRecoveryContext, entry: RecordLogPendingEntry, current: (RecordLogRecordKey) throws -> RecordLogRow?,
    landed: RecordLogRecordKey? = nil
) throws -> String? {
    if entry.isVoid || entry.stale != nil { return nil }
    let sql = ctx.sql
    var held = Set<RecordLogRecordKey>()
    // What each held record shows after the shown saves: the row the new save was written over.
    var shownRow: StaleRows = [:]
    for shown in try shownStaleSaves(sql, docId: ctx.docId) {
        for key in shown.keys { held.insert(key) }
        for record in shown.records { shownRow.updateValue(record.mine, forKey: record.key) }
    }
    let own = entry.keys
    let extra = entry.upsertOn != nil && landed != nil && !own.contains(landed!) ? [landed!] : []
    let named = own + extra
    guard named.contains(where: { held.contains($0) }) else { return nil }
    let save = "\(ctx.writer):\(entry.seq)"
    var original = entry
    original.stale = nil
    let bases = try readStaleBases(sql, docId: ctx.docId)
    func before(_ key: RecordLogRecordKey) throws -> RecordLogRow? {
        if let row = shownRow[key] { return row }
        return try current(key)
    }
    for key in named where bases[key] == nil {
        let row = try before(key)
        try sql.exec(
            "INSERT OR IGNORE INTO record_log_stale_bases (doc_id, _type, _id, base, expected) VALUES (?, ?, ?, ?, ?)",
            [ctx.doc, .text(key.model), .text(key.id), staleRowText(row), staleRowText(row)]
        )
    }
    let records = try staleSaveRecords(
        original, before: before, current: current, base: { key, row in bases[key].map(\.base) ?? row }
    ).records
    var detail: [String: JSONValue] = ["records": .array(records.map(\.json))]
    if let landing = extra.first { detail["landed"] = ["model": .string(landing.model), "id": .string(landing.id)] }
    try stalePutSave(ctx, id: save, entry: original, uncertain: false, state: "waiting", seq: nil, detail: detail)
    var marker = entry
    marker.isVoid = true
    try ctx.tables.putPending(ctx.writer, marker)
    ctx.tables.logStale("[record-log] stale-queue \(ctx.docId): save \(save) waits behind a save refused as stale that is with the resolver")
    return save
}

/// The saves the resolver is to answer: each in state `resolving`, in its
/// order, with every record it writes (`current` read now).
func staleResolvingConflicts(
    _ sql: RecordLogSql, docId: String, current: (RecordLogRecordKey) throws -> RecordLogRow?
) throws -> [StaleWriteConflict] {
    try sql.rows(
        "SELECT save_id, detail FROM record_log_stale_saves WHERE doc_id = ? AND state = 'resolving' ORDER BY ord", [.text(docId)]
    ).compactMap { row in
        guard let save = row["save_id"].stringValue else { return nil }
        let records = try (staleJSON(row["detail"])?["records"]?.arrayValue ?? []).compactMap {
            StaleWriteConflictRecord(json: $0)
        }.map { $0.reading(current: try current($0.key)) }
        return StaleWriteConflict(saveId: save, records: records)
    }
}

/// What a re-send records of itself: the guards it carries and the expected rows they were built from.
private struct StaleResentDetail {
    var guards: [StaleRecordGuard] = []
    var expected: StaleRows = [:]
    var code: String?

    init(_ detail: JSONValue?) {
        guard let resent = detail?["resent"] else { return }
        guards = resent["guards"]?.arrayValue?.compactMap { StaleRecordGuard(json: $0) } ?? []
        for item in resent["expected"]?.arrayValue ?? [] {
            guard let model = item["model"]?.stringValue, let id = item["id"]?.stringValue else { continue }
            expected.updateValue(item["row"]?.objectValue, forKey: RecordLogRecordKey(model: model, id: id))
        }
        code = resent["code"]?.stringValue
    }
}

/// A save's records as the conflict list carries them, and the rows it
/// leaves: `before` is each record's expected row before it, `reasons` and
/// `fields` the records in conflict.
private func staleSaveRecords(
    _ entry: RecordLogPendingEntry, before: (RecordLogRecordKey) throws -> RecordLogRow?,
    current: (RecordLogRecordKey) throws -> RecordLogRow?, base: (RecordLogRecordKey, RecordLogRow?) -> RecordLogRow?,
    reasons: [RecordLogRecordKey: StaleWriteReason] = [:], fields: [RecordLogRecordKey: [String]] = [:]
) throws -> (records: [StaleWriteConflictRecord], mine: StaleRows, keys: [RecordLogRecordKey]) {
    let mutations = entry.mutations
    let keys = staleRecordsOf(mutations)
    var was: StaleRows = [:]
    for key in keys { was.updateValue(try before(key), forKey: key) }
    let mine = staleRowsAfter(mutations, was)
    let records = try keys.map { key in
        let reason = reasons[key]
        return StaleWriteConflictRecord(
            model: key.model, id: key.id, base: base(key, was.rowOf(key)), mine: mine.rowOf(key), current: try current(key),
            fields: reason == nil ? [] : (fields[key] ?? []), reason: reason
        )
    }
    return (records, mine, keys)
}

/// Expected rows read from the stored bases, else the confirmed rows, and advanced as saves are listed.
private final class StaleExpectedRows {
    var rows: StaleRows
    let bases: [RecordLogRecordKey: StaleBase]
    let confirmed: RecordLogRowTable
    init(_ rows: StaleRows, bases: [RecordLogRecordKey: StaleBase], confirmed: RecordLogRowTable) {
        self.rows = rows
        self.bases = bases
        self.confirmed = confirmed
    }
    func of(_ key: RecordLogRecordKey) throws -> RecordLogRow? {
        if let known = rows[key] { return known }
        let row = try bases[key].map(\.expected) ?? confirmed.row(key)
        rows.updateValue(row, forKey: key)
        return row
    }
    func base(_ key: RecordLogRecordKey, _ before: RecordLogRow?) -> RecordLogRow? { bases[key].map(\.base) ?? before }
}

/// The room refused a stale save's re-send at record scope
/// (``isResendRefusal(_:)``): when the refusal answers the re-send's
/// generated guard, the save goes to resolution, and the writer's later
/// entries the refusal withdrew wait behind it, in order.
///
/// - `DB3_CONDITION_NOT_MET` answers the generated guard when that guard
///   fails on the refusal's `current` row; when it holds there, the app's own
///   `condition` (or a create's own `ifNotExists`) failed, and the refusal is
///   the app's to hear of.
/// - `DB3_RECORD_NOT_FOUND` (an increment whose record is gone) is a
///   `deleted` conflict when the record's expected row is live; an increment
///   that never had a live record is the app's to hear of.
///
/// Call it in the transaction that withdrew the entries, with the bases read
/// before the withdrawal. Answers `nil` when the refusal is not one of a
/// re-send's generated guard (it is handed back as before).
func recoverRefusedResend(
    _ ctx: StaleRecoveryContext, refusal: RecordLogRefusal, withdrawn: [RecordLogPendingEntry], bases: [RecordLogRecordKey: StaleBase]
) throws -> StaleRecovery? {
    let sql = ctx.sql
    guard let refused = withdrawn.first(where: { $0.seq == refusal.seq }), refused.stale != nil,
          let refusedCurrent = refusal.current,
          let stored = try sql.first(
              "SELECT save_id, entry, detail FROM record_log_stale_saves WHERE doc_id = ? AND writer = ? AND seq = ? AND state = 'resent'",
              [ctx.doc, .text(ctx.writer), .integer(Int64(refusal.seq))]
          ),
          let save = stored["save_id"].stringValue,
          let original = RecordLogPendingEntry(stored: staleJSON(stored["entry"]))
    else { return nil }
    let detail = StaleResentDetail(staleJSON(stored["detail"]))
    let at = RecordLogRecordKey(model: refusedCurrent.model, id: refusedCurrent.id)
    let own = original.mutations.filter { $0.key == at }
    guard let first = own.first else { return nil }
    let was = detail.expected[at] ?? bases[at]?.expected
    let now = refusedCurrent.row

    let reason: StaleWriteReason
    var fields: [String] = []
    if refusal.code == "DB3_RECORD_NOT_FOUND" {
        guard was != nil else { return nil }
        reason = .deleted
    } else {
        guard let guardOf = detail.guards.first(where: { $0.key == at }), guardOf.condition != nil || guardOf.ifNotExists else { return nil }
        if first.kind == .create && first.ifNotExists && now != nil { return nil }
        if try staleGuardHolds(sql, documentId: ctx.docId, guardOf, now) { return nil }
        if now == nil {
            reason = .deleted
        } else if guardOf.ifNotExists {
            reason = .exists
        } else {
            reason = .changed
            fields = staleChangedFields(was, now, first.kind == .delete || first.kind == .create ? nil : own.flatMap(staleWrittenFields))
        }
    }

    let confirmed = try ctx.tables.confirmed()
    let current: (RecordLogRecordKey) throws -> RecordLogRow? = { key in key == at ? now : try confirmed.row(key) }
    // Each record's expected row: the listed save's own, then what each save before leaves.
    let expected = StaleExpectedRows(detail.expected, bases: bases, confirmed: confirmed)
    var kept = Set<RecordLogRecordKey>()
    func keepBases(_ keys: [RecordLogRecordKey]) throws {
        for key in keys where kept.insert(key).inserted {
            let row = try expected.of(key)
            try staleKeepBase(ctx, key, base: expected.base(key, row), expected: row)
        }
    }

    var out = StaleRecovery()
    let listed = try staleSaveRecords(
        original, before: expected.of, current: current, base: expected.base, reasons: [at: reason], fields: [at: fields]
    )
    try keepBases(listed.keys)
    // To the resolver when one is registered, else into the list.
    let state = ctx.resolver ? "resolving" : "conflict"
    try sql.exec(
        "UPDATE record_log_stale_saves SET state = ?, seq = NULL, detail = ? WHERE doc_id = ? AND save_id = ?",
        [.text(state), .text(RecordLogJSON.text(["records": .array(listed.records.map(\.json))])), ctx.doc, .text(save)]
    )
    for (key, row) in listed.mine { expected.rows.updateValue(row, forKey: key) }
    let listedSave = StaleRecovery.Listed(seq: refusal.seq, save: save, reasons: [reason])
    if state == "resolving" { out.resolving.append(listedSave) } else { out.unresolved.append(listedSave) }
    ctx.tables.logStale("[record-log] stale-conflict \(ctx.docId): the re-send of save \(save) was refused \(refusal.code): \(reason.rawValue)")

    let priorThrough = try stalePriorThrough(ctx)
    for p in withdrawn where p.seq != refusal.seq {
        let id = p.stale?.save ?? "\(ctx.writer):\(p.seq)"
        let already = p.stale == nil ? nil : try sql.first(
            "SELECT entry FROM record_log_stale_saves WHERE doc_id = ? AND save_id = ?", [ctx.doc, .text(id)]
        ).flatMap { RecordLogPendingEntry(stored: staleJSON($0["entry"])) }
        var entry = already ?? p
        entry.stale = nil
        let waiting = try staleSaveRecords(entry, before: expected.of, current: current, base: expected.base)
        try keepBases(waiting.keys)
        if already != nil {
            try sql.exec(
                "UPDATE record_log_stale_saves SET state = 'waiting', seq = NULL, detail = ? WHERE doc_id = ? AND save_id = ?",
                [.text(RecordLogJSON.text(["records": .array(waiting.records.map(\.json))])), ctx.doc, .text(id)]
            )
        } else {
            try stalePutSave(
                ctx, id: id, entry: entry, uncertain: p.seq <= priorThrough, state: "waiting", seq: nil,
                detail: ["records": .array(waiting.records.map(\.json))]
            )
        }
        for (key, row) in waiting.mine { expected.rows.updateValue(row, forKey: key) }
        out.waiting.append(StaleRecovery.Waiting(seq: p.seq, save: id))
    }
    return out
}

/// The room the writer opened on reports a wire version below what a pending
/// re-send's guards need (a room rolled back since the re-send was made): no
/// frame carrying an operator the room refuses leaves. Each such re-send the
/// room has not judged (above `judgedThrough`) is withdrawn and its save
/// enters the conflict list, `unsupported` on the records whose conditions
/// need more; the writer's later entries on its records, unsupported
/// re-sends among them, wait behind it, in order. A withdrawn entry stays in
/// line as a void marker, so the room moves past its number.
///
/// - Returns: What became of the withdrawn saves, with the records whose rows
///   changed, or `nil` when every pending re-send can be sent.
func staleWithdrawUnsupportedResends(
    _ ctx: StaleRecoveryContext, judgedThrough: Int, bases: [RecordLogRecordKey: StaleBase]
) throws -> (recovered: StaleRecovery, touched: [RecordLogRecordKey])? {
    let sql = ctx.sql
    var resent: [Int: (save: String, entry: RecordLogPendingEntry, detail: StaleResentDetail)] = [:]
    for row in try sql.rows(
        "SELECT save_id, seq, entry, detail FROM record_log_stale_saves WHERE doc_id = ? AND writer = ? AND state = 'resent' AND seq > ?",
        [ctx.doc, .text(ctx.writer), .integer(Int64(judgedThrough))]
    ) {
        guard let seq = row["seq"].intValue, let save = row["save_id"].stringValue,
              let entry = RecordLogPendingEntry(stored: staleJSON(row["entry"])) else { continue }
        resent[seq] = (save, entry, StaleResentDetail(staleJSON(row["detail"])))
    }
    if resent.isEmpty { return nil }
    let pending = try ctx.tables.pending(ctx.writer).filter { !$0.isVoid && $0.seq > judgedThrough }
    // The re-sends the room cannot judge, each with the records whose conditions need more.
    var unsupported: [Int: Set<RecordLogRecordKey>] = [:]
    for p in pending where p.stale != nil && resent[p.seq] != nil {
        let records = Set(p.mutations.filter { m in m.condition.map { staleConditionWire($0) > ctx.wire } ?? false }.map(\.key))
        if !records.isEmpty { unsupported[p.seq] = records }
    }
    if unsupported.isEmpty { return nil }

    let confirmed = try ctx.tables.confirmed()
    let current: (RecordLogRecordKey) throws -> RecordLogRow? = { try confirmed.row($0) }
    let expected = StaleExpectedRows([:], bases: bases, confirmed: confirmed)
    var kept = Set<RecordLogRecordKey>()
    let priorThrough = try stalePriorThrough(ctx)

    var out = StaleRecovery()
    var touched: [RecordLogRecordKey] = []
    var held = Set<RecordLogRecordKey>()
    for p in pending {
        let keys = p.keys
        // Behind a save this pass listed or held back, directly or through
        // another waiting save, it waits, unsupported or not: it is judged once
        // the save before it is answered.
        let blocked = keys.contains { held.contains($0) }
        let listed = blocked ? nil : unsupported[p.seq]
        if listed == nil && !blocked { continue }
        let id = p.stale?.save ?? "\(ctx.writer):\(p.seq)"
        let save = resent[p.seq]
        var entry = save?.entry ?? p
        entry.stale = nil
        // Its records' expected rows before it: as the re-send recorded them, else what the saves before leave.
        for (key, row) in save?.detail.expected ?? [:] where expected.rows[key] == nil { expected.rows.updateValue(row, forKey: key) }
        var reasons: [RecordLogRecordKey: StaleWriteReason] = [:]
        for key in listed ?? [] { reasons[key] = .unsupported }
        let records = try staleSaveRecords(entry, before: expected.of, current: current, base: expected.base, reasons: reasons)
        for key in records.keys where kept.insert(key).inserted {
            let row = try expected.of(key)
            try staleKeepBase(ctx, key, base: expected.base(key, row), expected: row)
        }
        let state = listed != nil ? "conflict" : "waiting"
        let detail: JSONValue = ["records": .array(records.records.map(\.json))]
        if save != nil {
            try sql.exec(
                "UPDATE record_log_stale_saves SET state = ?, seq = NULL, detail = ? WHERE doc_id = ? AND save_id = ?",
                [.text(state), .text(RecordLogJSON.text(detail)), ctx.doc, .text(id)]
            )
        } else {
            try stalePutSave(ctx, id: id, entry: entry, uncertain: p.seq <= priorThrough, state: state, seq: nil, detail: detail.objectValue)
        }
        var marker = p
        marker.isVoid = true
        try ctx.tables.putPending(ctx.writer, marker)
        touched.append(contentsOf: keys)
        for key in records.keys { held.insert(key) }
        for (key, row) in records.mine { expected.rows.updateValue(row, forKey: key) }
        if listed != nil {
            out.unresolved.append(StaleRecovery.Listed(seq: p.seq, save: id, reasons: [.unsupported]))
            ctx.tables.logStale(
                "[record-log] stale-unsupported \(ctx.docId): the re-send of save \(id) needs a later wire version than the room's \(ctx.wire); listed"
            )
        } else {
            out.waiting.append(StaleRecovery.Waiting(seq: p.seq, save: id))
        }
    }
    return (out, touched)
}

/// A save handed back to the app: the save as the app wrote it, the refusal
/// code that withdrew it, and `seq`, its re-send's number (`resent`), or the
/// number it was written with (a save that had no re-send pending).
struct StaleHandedBack: Sendable {
    var seq: Int
    var save: String
    var entry: RecordLogPendingEntry
    var code: String
    /// Whether a pending re-send was withdrawn for it; otherwise only its recovery row went.
    var resent: Bool
}

/// The client now refuses stale saves (`staleWrites: .refuse`) while some are
/// still undecided: each re-send of the writer the room has not judged (above
/// `judgedThrough`) is withdrawn, never sent, and its save leaves recovery,
/// to be handed back with the code of the refusal that withdrew it and its
/// writes as the app made them. A withdrawn re-send stays in line as a void
/// marker, so the room moves past its number. The other undecided saves of
/// the document go back the same way: each with the resolver, and each
/// waiting (for the epoch budget, or behind one with the resolver) that is
/// not blocked behind a listed conflict. Listed conflicts, answered ones, and
/// the saves waiting behind them stay.
func staleHandBackResends(
    _ ctx: StaleRecoveryContext, judgedThrough: Int
) throws -> (handed: [StaleHandedBack], touched: [RecordLogRecordKey]) {
    let sql = ctx.sql
    var resent: [Int: (save: String, entry: RecordLogPendingEntry, code: String?)] = [:]
    for row in try sql.rows(
        "SELECT save_id, seq, entry, detail FROM record_log_stale_saves WHERE doc_id = ? AND writer = ? AND state = 'resent' AND seq > ?",
        [ctx.doc, .text(ctx.writer), .integer(Int64(judgedThrough))]
    ) {
        guard let seq = row["seq"].intValue, let save = row["save_id"].stringValue,
              let entry = RecordLogPendingEntry(stored: staleJSON(row["entry"])) else { continue }
        resent[seq] = (save, entry, StaleResentDetail(staleJSON(row["detail"])).code)
    }
    var handed: [StaleHandedBack] = []
    var touched: [RecordLogRecordKey] = []
    for p in resent.isEmpty ? [] : try ctx.tables.pending(ctx.writer) {
        guard let save = resent[p.seq], !p.isVoid else { continue }
        var marker = p
        marker.isVoid = true
        try ctx.tables.putPending(ctx.writer, marker)
        try staleForgetSave(sql, docId: ctx.docId, save.save)
        var entry = save.entry
        entry.seq = p.seq
        entry.stale = nil
        handed.append(StaleHandedBack(seq: p.seq, save: save.save, entry: entry, code: save.code ?? "DOCUMENT_OFFLINE_WINDOW_EXPIRED", resent: true))
        touched.append(contentsOf: p.keys)
    }
    // The undecided saves with no re-send pending, in their order; a save
    // behind a listed (or answered) one on its records stays with it.
    var blocked = Set<RecordLogRecordKey>()
    var undecided: [(save: String, entry: RecordLogPendingEntry, keys: [RecordLogRecordKey], code: String)] = []
    for row in try sql.rows(
        """
        SELECT save_id, state, entry, detail FROM record_log_stale_saves
         WHERE doc_id = ? AND state IN ('conflict', 'answered', 'waiting', 'resolving') ORDER BY ord
        """,
        [ctx.doc]
    ) {
        guard let save = row["save_id"].stringValue, let entry = RecordLogPendingEntry(stored: staleJSON(row["entry"])) else { continue }
        let detail = staleJSON(row["detail"])
        var keys = entry.keys
        if let model = detail?["landed"]?["model"]?.stringValue, let id = detail?["landed"]?["id"]?.stringValue {
            keys.append(RecordLogRecordKey(model: model, id: id))
        }
        let state = row["state"].stringValue
        if state == "conflict" || state == "answered" || (state == "waiting" && keys.contains { blocked.contains($0) }) {
            for key in keys { blocked.insert(key) }
            continue
        }
        undecided.append((save, entry, keys, detail?["code"]?.stringValue ?? "DOCUMENT_OFFLINE_WINDOW_EXPIRED"))
    }
    for item in undecided {
        try staleForgetSave(sql, docId: ctx.docId, item.save)
        for key in item.keys { try pruneStaleBase(sql, docId: ctx.docId, key) }
        var entry = item.entry
        entry.stale = nil
        handed.append(StaleHandedBack(seq: entry.seq, save: item.save, entry: entry, code: item.code, resent: false))
        touched.append(contentsOf: item.keys)
    }
    return (handed, touched)
}

/// An entry of a writer of this store settled as applied: each record it
/// names that keeps a stored base now expects the entry's own outcome, so a
/// later save on it (another writer's, or one waiting) is judged against
/// what this device wrote rather than the rows before it.
///
/// - `outcome` given: the entry's result was applied just now, in log order,
///   so the confirmed rows it reads are the entry's own outcome.
/// - otherwise (a `duplicate` answer, an acknowledgement behind the cursor, an
///   earlier entry settled by a later one): the expected row with the entry's
///   own mutations applied.
///
/// An upsert, whose record the key resolves to elsewhere, leaves the expected
/// rows as they are (the conservative side).
func advanceStaleExpected(
    _ sql: RecordLogSql, docId: String, _ entry: RecordLogPendingEntry, outcome: ((RecordLogRecordKey) throws -> RecordLogRow?)?
) throws {
    if entry.isVoid || entry.upsertOn != nil || entry.alias != nil { return }
    let doc = Format2SqlValue.text(docId)
    for key in entry.keys {
        guard let stored = try sql.first(
            "SELECT expected FROM record_log_stale_bases WHERE doc_id = ? AND _type = ? AND _id = ?", [doc, .text(key.model), .text(key.id)]
        ) else { continue }
        var row: RecordLogRow?
        if let outcome {
            row = try outcome(key)
        } else {
            row = staleRowOf(stored["expected"])
            for m in entry.mutations where m.key == key {
                row = recordLogPlainRowAfter(row, m) ?? (m.kind == .delete ? nil : row)
            }
        }
        try sql.exec(
            "UPDATE record_log_stale_bases SET expected = ? WHERE doc_id = ? AND _type = ? AND _id = ?",
            [staleRowText(row), doc, .text(key.model), .text(key.id)]
        )
    }
}

/// The recovery saves a settled entry re-sent leave the store: `writer`'s
/// entry `seq` was answered and is no longer pending.
func forgetResentSave(_ sql: RecordLogSql, docId: String, writer: String, seq: Int) throws {
    for row in try sql.rows(
        "SELECT save_id FROM record_log_stale_saves WHERE doc_id = ? AND writer = ? AND seq = ? AND state = 'resent'",
        [.text(docId), .text(writer), .integer(Int64(seq))]
    ) {
        if let save = row["save_id"].stringValue { try staleForgetSave(sql, docId: docId, save) }
    }
}

/// The document's conflict list: each save in state `conflict`, in its
/// original order, with every record it writes (`current` read now), and the
/// saves waiting behind it, each under the first listed save one of its
/// records waits on.
func listStaleConflicts(
    _ sql: RecordLogSql, docId: String, current: (RecordLogRecordKey) throws -> RecordLogRow?
) throws -> [StaleWriteConflict] {
    // Built as mutable nodes, then frozen.
    final class Node {
        let saveId: String
        let records: [StaleWriteConflictRecord]
        var waiting: [Node]?
        init(saveId: String, records: [StaleWriteConflictRecord], waiting: [Node]?) {
            self.saveId = saveId
            self.records = records
            self.waiting = waiting
        }
        var frozen: StaleWriteConflict {
            StaleWriteConflict(saveId: saveId, records: records, waiting: waiting?.map(\.frozen))
        }
    }
    var out: [Node] = []
    var owner: [RecordLogRecordKey: Node] = [:]
    for row in try sql.rows(
        "SELECT save_id, state, detail FROM record_log_stale_saves WHERE doc_id = ? AND state IN ('conflict', 'waiting') ORDER BY ord",
        [.text(docId)]
    ) {
        guard let save = row["save_id"].stringValue else { continue }
        let records = try (staleJSON(row["detail"])?["records"]?.arrayValue ?? []).compactMap {
            StaleWriteConflictRecord(json: $0)
        }.map { $0.reading(current: try current($0.key)) }
        let parent: Node
        if row["state"].stringValue == "conflict" {
            parent = Node(saveId: save, records: records, waiting: [])
            out.append(parent)
        } else {
            guard let found = records.lazy.compactMap({ owner[$0.key] }).first else { continue }
            found.waiting?.append(Node(saveId: save, records: records, waiting: nil))
            parent = found
        }
        for record in records { owner[record.key] = parent }
    }
    return out.map(\.frozen)
}

// MARK: - Depth

/// Why a re-send's guarded mutations nest deeper than a room judges, or `nil`.
/// Measured on this engine's SQLite against ``staleGuardMaxDepth``
/// (js-bao's `staleGuardDepthProblem`).
func staleGuardDepthProblem(_ sql: RecordLogSql, documentId: String, _ mutations: [RecordLogMutation]) -> String? {
    for mutation in mutations {
        guard let condition = mutation.condition, recordLogConditionDeeperThan(sql, model: mutation.model, condition, staleGuardMaxDepth) else {
            continue
        }
        return "the condition on \(mutation.model) id=\(mutation.id) nests deeper than \(staleGuardMaxDepth) levels, more than a room judges"
    }
    return nil
}

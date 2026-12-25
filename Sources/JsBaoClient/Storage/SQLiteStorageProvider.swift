import Foundation
import JsBaoSQLite

/// SQLite-backed implementation of ``StorageProvider``.
///
/// Uses the SQLite C API of the package's bundled SQLite (`JsBaoSQLite`, the
/// release sqlite-wasm carries), not the OS's, so every supported OS runs the
/// same SQL.
/// Thread safety is achieved via an internal serial `DispatchQueue`
/// that serializes all database access.
public final class SQLiteStorageProvider: StorageProvider, @unchecked Sendable {

    // MARK: - Private state

    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "com.jsbao.sqlite-storage", qos: .userInitiated)
    private let databasePath: String?
    private var _isReady = false
    private var resolvedPath: String?

    /// Where the database file is, once it is open.
    ///
    /// What a document may keep is a property of the volume this file is on.
    /// `nil` for an in-memory provider, which has no file and no volume.
    public var databaseDirectory: String? {
        // The queue is the mutex, and this may be asked from inside a call
        // that already holds it — so the same re-entrancy check every other
        // hopping method here makes (#3436).
        let read = { () -> String? in
            guard let path = self.resolvedPath, path != ":memory:" else { return nil }
            return (path as NSString).deletingLastPathComponent
        }
        if DispatchQueue.getSpecific(key: Self.queueKey) == queueToken { return read() }
        return queue.sync(execute: read)
    }

    /// The database file this provider was configured with, or `nil` when it
    /// was given none or an in-memory one: a side store sits beside this file.
    var databaseFilePath: String? {
        guard let databasePath, databasePath != ":memory:", !databasePath.hasPrefix("file::memory:") else { return nil }
        return databasePath
    }

    // MARK: - Init

    /// Create a provider that stores its database at `path`.
    /// - Parameter path: Full file path for the SQLite database.
    ///   Pass `nil` to use an in-memory database (useful for tests).
    public init(path: String? = nil) {
        self.databasePath = path
        // Tag the queue with this provider, so a nested `withRawConnection`
        // running on it can recognize that it already holds the lock (#3436).
        queue.setSpecific(key: Self.queueKey, value: queueToken)
        recordLogGroup = RecordLogGroupCommit(host: self)
    }

    // MARK: - StorageProvider

    public func initialize(namespace: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    let candidatePath: String
                    if let databasePath {
                        candidatePath = databasePath
                    } else {
                        let dir = Self.defaultDirectory(namespace: namespace)
                        candidatePath = (dir as NSString).appendingPathComponent("jsbao_storage.sqlite")
                    }
                    // Always ensure the parent directory exists — when
                    // `JsBaoClient.setupStorage` pre-resolves a stable
                    // per-appId path (#853 fix), the
                    // `databasePath`-supplied branch skipped the
                    // mkdir and `sqlite3_open_v2` failed with
                    // "unable to open database file" on first run.
                    let parentDir = (candidatePath as NSString).deletingLastPathComponent
                    if !parentDir.isEmpty {
                        try FileManager.default.createDirectory(
                            atPath: parentDir, withIntermediateDirectories: true
                        )
                    }

                    // Idempotent: if already initialized to this exact path, no-op.
                    // If a caller is trying to re-bind us to a *different* file (auth
                    // namespace vs. offline namespace, etc.), refuse — the SQLite
                    // connection is single-DB and silently swapping it out of under
                    // existing callers leads to data going to the wrong file.
                    if let existing = self.resolvedPath {
                        if existing == candidatePath {
                            continuation.resume()
                            return
                        } else {
                            throw SQLiteStorageError.openFailed(message:
                                "SQLiteStorageProvider already initialized to \(existing); refusing to re-bind to \(candidatePath). " +
                                "Use a separate SQLiteStorageProvider instance for each distinct namespace/path."
                            )
                        }
                    }
                    let resolvedPath = candidatePath

                    var dbPointer: OpaquePointer?
                    let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
                    let rc = sqlite3_open_v2(resolvedPath, &dbPointer, flags, nil)
                    guard rc == SQLITE_OK, let dbPointer else {
                        // Per the SQLite docs, dbPointer may be set even when open fails,
                        // in which case it carries the error message. Read it from dbPointer
                        // (not self.db, which has not been assigned yet) and close it.
                        let msg = dbPointer.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
                        if let dbPointer { sqlite3_close_v2(dbPointer) }
                        throw SQLiteStorageError.openFailed(message: msg)
                    }
                    self.db = dbPointer

                    // A device vector index's triggers convert its values with this function (#5230).
                    guard RecordLogVectorFunction.register(on: dbPointer) == SQLITE_OK else {
                        throw SQLiteStorageError.openFailed(message: "\(RecordLogVectorFunction.name) could not be registered: \(self.lastError())")
                    }

                    // Enable WAL mode for better concurrent read performance.
                    try self.exec("PRAGMA journal_mode=WAL")

                    try self.exec("""
                        CREATE TABLE IF NOT EXISTS kv_store (
                            store TEXT NOT NULL,
                            key TEXT NOT NULL,
                            value TEXT,
                            metadata TEXT,
                            updated_at TEXT,
                            PRIMARY KEY (store, key)
                        )
                        """)

                    self._isReady = true
                    self.resolvedPath = resolvedPath
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func close() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                flushDeferredRecordLogCommit()
                // The record-log connection's compiled statements go first, and
                // the connection with them: a reopened handle can land at the
                // same address, and must not find statements of the closed one.
                format2Connection?.finalizeStatements()
                format2Connection = nil
                if let db {
                    sqlite3_close_v2(db)
                    self.db = nil
                }
                self._isReady = false
                self.resolvedPath = nil
                continuation.resume()
            }
        }
    }

    public func isReady() -> Bool {
        queue.sync { _isReady }
    }

    public func get<T: Codable>(store: String, key: String) async throws -> StorageRecord<T>? {
        try await onQueue {
            try self.ensureReady()

            let sql = "SELECT value, metadata, updated_at FROM kv_store WHERE store = ? AND key = ?"
            var stmt: OpaquePointer?
            try self.prepare(sql, statement: &stmt)
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, store, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, key, -1, Self.SQLITE_TRANSIENT)

            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return try self.recordFromRow(stmt: stmt!, key: key)
        }
    }

    public func put<T: Codable>(store: String, key: String, value: T, metadata: [String: String]?) async throws {
        try await onQueue {
            try self.ensureReady()

            let valueJSON = try self.encode(value)
            let metaJSON = try self.encodeMetadata(metadata)
            let now = Self.iso8601Now()

            let sql = """
                INSERT INTO kv_store (store, key, value, metadata, updated_at)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(store, key) DO UPDATE SET value = excluded.value, metadata = excluded.metadata, updated_at = excluded.updated_at
                """
            var stmt: OpaquePointer?
            try self.prepare(sql, statement: &stmt)
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, store, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, key, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, valueJSON, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 4, metaJSON, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 5, now, -1, Self.SQLITE_TRANSIENT)

            let rc = sqlite3_step(stmt)
            guard rc == SQLITE_DONE else {
                throw SQLiteStorageError.executionFailed(message: self.lastError())
            }
        }
    }

    public func putBatch<T: Codable>(store: String, records: [(key: String, value: T, metadata: [String: String]?)]) async throws {
        try await onQueue {
            try self.ensureReady()

            try self.exec("BEGIN TRANSACTION")
            do {
                let sql = """
                    INSERT INTO kv_store (store, key, value, metadata, updated_at)
                    VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT(store, key) DO UPDATE SET value = excluded.value, metadata = excluded.metadata, updated_at = excluded.updated_at
                    """
                var stmt: OpaquePointer?
                try self.prepare(sql, statement: &stmt)
                defer { sqlite3_finalize(stmt) }

                let now = Self.iso8601Now()

                for record in records {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)

                    let valueJSON = try self.encode(record.value)
                    let metaJSON = try self.encodeMetadata(record.metadata)

                    sqlite3_bind_text(stmt, 1, store, -1, Self.SQLITE_TRANSIENT)
                    sqlite3_bind_text(stmt, 2, record.key, -1, Self.SQLITE_TRANSIENT)
                    sqlite3_bind_text(stmt, 3, valueJSON, -1, Self.SQLITE_TRANSIENT)
                    sqlite3_bind_text(stmt, 4, metaJSON, -1, Self.SQLITE_TRANSIENT)
                    sqlite3_bind_text(stmt, 5, now, -1, Self.SQLITE_TRANSIENT)

                    let rc = sqlite3_step(stmt)
                    guard rc == SQLITE_DONE else {
                        throw SQLiteStorageError.executionFailed(message: self.lastError())
                    }
                }

                try self.exec("COMMIT")
            } catch {
                try? self.exec("ROLLBACK")
                throw error
            }
        }
    }

    public func delete(store: String, key: String) async throws {
        try await onQueue {
            try self.ensureReady()

            let sql = "DELETE FROM kv_store WHERE store = ? AND key = ?"
            var stmt: OpaquePointer?
            try self.prepare(sql, statement: &stmt)
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, store, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, key, -1, Self.SQLITE_TRANSIENT)

            let rc = sqlite3_step(stmt)
            guard rc == SQLITE_DONE else {
                throw SQLiteStorageError.executionFailed(message: self.lastError())
            }
        }
    }

    public func clear(store: String) async throws {
        try await onQueue {
            try self.ensureReady()

            let sql = "DELETE FROM kv_store WHERE store = ?"
            var stmt: OpaquePointer?
            try self.prepare(sql, statement: &stmt)
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, store, -1, Self.SQLITE_TRANSIENT)

            let rc = sqlite3_step(stmt)
            guard rc == SQLITE_DONE else {
                throw SQLiteStorageError.executionFailed(message: self.lastError())
            }
        }
    }

    public func iterate<T: Codable>(store: String, callback: @escaping (StorageRecord<T>) throws -> Void) async throws {
        try await onQueue {
            try self.ensureReady()

            let sql = "SELECT key, value, metadata, updated_at FROM kv_store WHERE store = ? ORDER BY rowid ASC"
            var stmt: OpaquePointer?
            try self.prepare(sql, statement: &stmt)
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, store, -1, Self.SQLITE_TRANSIENT)

            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let keyPtr = sqlite3_column_text(stmt, 0) else { continue }
                let key = String(cString: keyPtr)
                let record: StorageRecord<T> = try self.recordFromRow(stmt: stmt!, key: key, valueColumn: 1, metadataColumn: 2, updatedAtColumn: 3)
                try callback(record)
            }
        }
    }

    public func keys(store: String) async throws -> [String] {
        try await onQueue {
            try self.ensureReady()

            let sql = "SELECT key FROM kv_store WHERE store = ? ORDER BY rowid ASC"
            var stmt: OpaquePointer?
            try self.prepare(sql, statement: &stmt)
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, store, -1, Self.SQLITE_TRANSIENT)

            var result: [String] = []
            var rc = sqlite3_step(stmt)
            while rc == SQLITE_ROW {
                if let ptr = sqlite3_column_text(stmt, 0) {
                    result.append(String(cString: ptr))
                }
                rc = sqlite3_step(stmt)
            }
            // A scan that stops short of `SQLITE_DONE` read part of the
            // rows; a `wipeLocal` decides what to delete from these lists,
            // so a partial one has to fail rather than pass for complete.
            guard rc == SQLITE_DONE else {
                throw SQLiteStorageError.executionFailed(message: self.lastError())
            }
            return result
        }
    }

    func storeNames(withPrefix prefix: String) async throws -> [String] {
        try await onQueue {
            try self.ensureReady()

            let sql = "SELECT DISTINCT store FROM kv_store WHERE substr(store, 1, ?) = ?"
            var stmt: OpaquePointer?
            try self.prepare(sql, statement: &stmt)
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_int(stmt, 1, Int32(prefix.unicodeScalars.count))
            sqlite3_bind_text(stmt, 2, prefix, -1, Self.SQLITE_TRANSIENT)

            var result: [String] = []
            var rc = sqlite3_step(stmt)
            while rc == SQLITE_ROW {
                if let ptr = sqlite3_column_text(stmt, 0) {
                    result.append(String(cString: ptr))
                }
                rc = sqlite3_step(stmt)
            }
            guard rc == SQLITE_DONE else {
                throw SQLiteStorageError.executionFailed(message: self.lastError())
            }
            return result
        }
    }

    public func has(store: String, key: String) async throws -> Bool {
        try await onQueue {
            try self.ensureReady()

            let sql = "SELECT 1 FROM kv_store WHERE store = ? AND key = ? LIMIT 1"
            var stmt: OpaquePointer?
            try self.prepare(sql, statement: &stmt)
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, store, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, key, -1, Self.SQLITE_TRANSIENT)

            return sqlite3_step(stmt) == SQLITE_ROW
        }
    }

    // MARK: - Direct connection access (#3436)

    /// Run `body` on the serial queue with this provider's own connection.
    ///
    /// A record-log document's records are real SQL tables, not `kv_store`
    /// rows — a large document read one JSON blob at a time is not a
    /// document — so the record-log layer needs the handle itself. It reuses THIS connection
    /// and THIS queue deliberately: `JsBaoClient.setupStorage` records that a
    /// second handle on the same WAL file produced `SQLITE_BUSY` under
    /// concurrent auth and data writes, and serializing on one queue is what
    /// removes the second writer rather than retrying around it.
    ///
    /// `internal` to the module and reached through ``Format2SqlHost``, so the
    /// public ``StorageProvider`` surface is unchanged and no app can take a
    /// raw handle out of the provider.
    ///
    /// Any other caller's work first closes a record-log group left open
    /// (`flushingGroup`, see ``RecordLogGroupCommitHost``); only the record-log
    /// store's own work joins it.
    func withRawConnection<T>(
        flushingGroup: Bool = true, _ body: (OpaquePointer) throws -> T
    ) throws -> T {
        try withoutActuallyEscaping(body) { body in
            let work = QueueWork { () throws -> T in
                guard self._isReady, let db = self.db else {
                    throw Format2SqlError.notInitialized
                }
                return try body(db)
            }
            // RE-ENTRANT, and it has to be. The queue is the mutex, so being
            // on it already means this call holds it — and the record-log layer
            // genuinely nests: a store command runs inside `transaction`,
            // which is itself inside this call, and asks for the connection
            // again. A plain `queue.sync` from the queue's own
            // thread deadlocks (it traps under the test runner), so the
            // nested call runs inline on the lock it already owns.
            if DispatchQueue.getSpecific(key: Self.queueKey) == queueToken {
                return try work.run()
            }
            return try queue.sync {
                if flushingGroup { flushDeferredRecordLogCommit() }
                return try work.run()
            }
        }
    }

    /// Identifies THIS provider's queue from code running on it, so a nested
    /// `withRawConnection` can tell "I already hold this lock" from "another
    /// provider's queue happens to be running me".
    private static let queueKey = DispatchSpecificKey<UUID>()

    /// A token rather than `self`: a queue holds its specific values
    /// strongly, so tagging the queue with the provider would be a retain
    /// cycle the provider never escapes.
    private let queueToken = UUID()

    /// The one `Format2SqlConnection` handed to every `withConnection` caller.
    ///
    /// One instance, not one per call, because the transaction DEPTH lives on
    /// it: a fold nested inside a `transaction` has to reuse the open
    /// transaction, and a fresh connection per call would reset the counter
    /// and issue a second `BEGIN IMMEDIATE` that SQLite refuses.
    private var format2Connection: SQLiteFormat2Connection?

    /// Must be called on `queue`.
    func format2ConnectionOnQueue(_ db: OpaquePointer) -> SQLiteFormat2Connection {
        if let existing = format2Connection, existing.owns(db) { return existing }
        let created = SQLiteFormat2Connection(db: db)
        format2Connection = created
        return created
    }

    // MARK: - The record-log group commit

    /// The record-log store's group of saves on this connection; set in `init`.
    private var recordLogGroup: RecordLogGroupCommit?

    /// The commit that closes an open record-log group, run before any other
    /// work on the queue. Read and written only on `queue`.
    private var deferredRecordLogCommit: ((any Format2SqlConnection) -> Void)?

    /// Must be called on `queue`.
    private func flushDeferredRecordLogCommit() {
        guard let commit = deferredRecordLogCommit, let db else { return }
        deferredRecordLogCommit = nil
        commit(format2ConnectionOnQueue(db))
    }

    // MARK: - Private helpers

    /// The SQLite SQLITE_TRANSIENT destructor constant, telling SQLite to copy bound values immediately.
    private static let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func ensureReady() throws {
        guard _isReady, db != nil else {
            throw SQLiteStorageError.notInitialized
        }
    }

    private func exec(_ sql: String) throws {
        let rc = sqlite3_exec(db, sql, nil, nil, nil)
        guard rc == SQLITE_OK else {
            throw SQLiteStorageError.executionFailed(message: lastError())
        }
    }

    private func prepare(_ sql: String, statement: inout OpaquePointer?) throws {
        let rc = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard rc == SQLITE_OK else {
            throw SQLiteStorageError.prepareFailed(message: lastError())
        }
    }

    private func lastError() -> String {
        db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
    }

    private func encode<T: Codable>(_ value: T) throws -> String {
        let data = try JSONEncoder().encode(value)
        guard let str = String(data: data, encoding: .utf8) else {
            throw SQLiteStorageError.encodingFailed
        }
        return str
    }

    private func encodeMetadata(_ metadata: [String: String]?) throws -> String? {
        guard let metadata else { return nil }
        let data = try JSONEncoder().encode(metadata)
        return String(data: data, encoding: .utf8)
    }

    private func decodeMetadata(_ json: String?) -> [String: String]? {
        guard let json, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([String: String].self, from: data)
    }

    /// Build a ``StorageRecord`` from the current row of a statement.
    /// Default column indices match the `get` query (value=0, metadata=1, updated_at=2).
    private func recordFromRow<T: Codable>(
        stmt: OpaquePointer,
        key: String,
        valueColumn: Int32 = 0,
        metadataColumn: Int32 = 1,
        updatedAtColumn: Int32 = 2
    ) throws -> StorageRecord<T> {
        guard let valuePtr = sqlite3_column_text(stmt, valueColumn) else {
            throw SQLiteStorageError.decodingFailed
        }
        let valueJSON = String(cString: valuePtr)
        guard let valueData = valueJSON.data(using: .utf8) else {
            throw SQLiteStorageError.decodingFailed
        }
        let value = try JSONDecoder().decode(T.self, from: valueData)

        let metaStr: String? = sqlite3_column_text(stmt, metadataColumn).map { String(cString: $0) }
        let metadata = decodeMetadata(metaStr)

        let updatedAt: String? = sqlite3_column_text(stmt, updatedAtColumn).map { String(cString: $0) }

        return StorageRecord(key: key, value: value, metadata: metadata, updatedAt: updatedAt)
    }

    /// Carries the closure ``onQueue(_:)`` runs across the hop onto ``queue``.
    ///
    /// `DispatchQueue.async` takes a `@Sendable` closure, and the work this
    /// provider hands it is a plain `() throws -> Output` built from generic
    /// parameters the public ``StorageProvider`` protocol does not constrain to
    /// `Sendable`. Without this box the compiler reports the capture
    /// (`#SendableClosureCaptures`, 11 diagnostics from the one site);
    /// constraining the protocol instead would push the same annotation onto
    /// every caller of `iterate` (Fork 1).
    ///
    /// **What the `@unchecked` claim means here.** It contains the storage
    /// layer's *existing* API contract at the queue boundary; it is not a proof
    /// that the wrapped closure's captures are safe to share:
    ///
    /// * `queue` is a serial `DispatchQueue`, so at most one boxed closure runs
    ///   at a time, and the caller stays suspended on the continuation for the
    ///   whole hop — the provider never touches the closure from two places.
    /// * The box is created and consumed inside ``onQueue(_:)`` and never
    ///   stored, so no reference to it outlives the hop.
    /// * It says nothing about whether a caller still holds its own reference
    ///   to the `value`, `records` or `callback` it passed in. That exposure is
    ///   the shape of the public protocol, it predates this box, and this box
    ///   neither widens nor narrows it.
    ///
    /// The first two points are what `SwiftSixLanguageModeTests` checks in
    /// source text — a change that makes `queue` concurrent, or that stores the
    /// box, invalidates the claim.
    private struct QueueWork<Output>: @unchecked Sendable {
        let run: () throws -> Output
    }

    /// Execute a throwing closure on the serial queue, bridging back to async/await.
    private func onQueue<T>(_ work: @escaping () throws -> T) async throws -> T {
        let work = QueueWork(run: work)
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                self.flushDeferredRecordLogCommit()
                do {
                    let result = try work.run()
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func defaultDirectory(namespace: String) -> String {
        #if os(macOS)
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!.path
        #else
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!.path
        #endif
        return (base as NSString).appendingPathComponent("JsBaoClient/\(namespace)")
    }

    /// Stable default SQLite file path for a given `appId`, used by
    /// `JsBaoClient.setupStorage()` when no explicit storage directory
    /// is supplied. Keyed on `appId` only — NOT the full
    /// `initialize(namespace:)` string — so auth-scoped and
    /// user-scoped initialize calls resolve to the same file and the
    /// shared provider doesn't trip the re-bind guard. Logical
    /// per-namespace isolation continues to happen via the `store`
    /// column inside `kv_store`.
    public static func defaultDatabasePath(appId: String) -> String {
        let dir = defaultDirectory(namespace: appId)
        return (dir as NSString).appendingPathComponent("jsbao_storage.sqlite")
    }

    private static func iso8601Now() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}

// MARK: - Errors

public enum SQLiteStorageError: Error, LocalizedError {
    case notInitialized
    case openFailed(message: String)
    case prepareFailed(message: String)
    case executionFailed(message: String)
    case encodingFailed
    case decodingFailed

    public var errorDescription: String? {
        switch self {
        case .notInitialized:
            return "SQLiteStorageProvider has not been initialized"
        case .openFailed(let message):
            return "Failed to open SQLite database: \(message)"
        case .prepareFailed(let message):
            return "Failed to prepare SQL statement: \(message)"
        case .executionFailed(let message):
            return "SQL execution failed: \(message)"
        case .encodingFailed:
            return "Failed to encode value to JSON"
        case .decodingFailed:
            return "Failed to decode value from JSON"
        }
    }
}

// MARK: - The record-log group commit (format 3)

extension SQLiteStorageProvider: RecordLogGroupCommitHost {

    var recordLogGroupCommit: RecordLogGroupCommit { recordLogGroup! }

    func withRecordLogConnection<T>(_ body: (any Format2SqlConnection) throws -> T) throws -> T {
        try withRawConnection(flushingGroup: false) { db in
            try body(format2ConnectionOnQueue(db))
        }
    }

    func registerDeferredCommit(_ commit: @escaping (any Format2SqlConnection) -> Void) {
        deferredRecordLogCommit = commit
    }

    func clearDeferredCommit() {
        deferredRecordLogCommit = nil
    }

    func scheduleOnQueue(afterMilliseconds milliseconds: Int, _ work: @escaping @Sendable () -> Void) {
        queue.asyncAfter(deadline: .now() + .milliseconds(milliseconds), execute: work)
    }
}

extension SQLiteStorageProvider: StoreNameListing {}

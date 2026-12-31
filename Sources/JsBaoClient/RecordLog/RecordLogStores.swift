import Foundation
import JsBaoSQLite

/// Each user's record-log store on this device.
///
/// Every user has a SQLite file of their own beside the app file (the
/// client's storage provider), named from the app file's full name and the
/// user id: `<app file name>.record-log.<32 hex of SHA-256(user id)>.sqlite`,
/// opened as a ``SQLiteStorageProvider`` whose `record_log_owner` names that
/// user. This is the JS client's layout, which opens a store namespaced by
/// app and user when a user signs in. A user switch only points the client at
/// the other user's store: nothing of the previous user's is reset or
/// migrated, so their unsent writes are sent at their next sign-in.
///
/// The app file keeps the key-value store and no record-log table. An older
/// build kept one record-log store in the app file for the user its owner row
/// names; the first time a store is asked for, that store becomes its
/// owner's file (``moveSharedStore(app:appPath:fallbackOwner:)``), once, and
/// a local-only db3 its reset kept tagged to another user becomes that
/// user's.
///
/// A store is only ever answered for its own user: a store that cannot be
/// opened, or a file another user owns, throws, and is never answered with
/// another user's store. No user known, no store.
///
/// `@unchecked Sendable`: every mutable property is read and written under
/// `lock`, which is never held across an `await`.
final class RecordLogStores: @unchecked Sendable {

    private let lock = NSLock()
    private var _appHost: (any Format2SqlHost)?
    private var _activeUser: String?
    private var _stores: [String: SQLiteStorageProvider] = [:]
    private var _opening: [String: (token: UUID, task: Task<SQLiteStorageProvider, Error>)] = [:]
    /// Whether the shared store of an older build was looked for in the
    /// attached app file (and moved, when there was one to move).
    private var _sharedStoreChecked = false
    private var _switching: (userId: String, task: Task<Void, Never>)?
    /// The stores a caller holds (`leaseStore`), by provider, with the number
    /// of holds each has.
    private var _leases: [ObjectIdentifier: Int] = [:]
    /// The stores a switch took out of use while they were held: each closes
    /// when its last hold is released.
    private var _closeAfterLease: [ObjectIdentifier: SQLiteStorageProvider] = [:]
    /// The close in progress of each user's store: an open of that user's
    /// file waits for it (`closeStoreLocked`).
    private var _closing: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    /// Set by `closeAll()`, for good: no store is opened for a client that is gone.
    private var _closedForGood = false

    // MARK: - Who

    /// The user whose store binds go to.
    var activeUser: String? { lock.withLock { _activeUser } }

    /// Point the router at `host`, the client's storage provider; a different
    /// provider than before starts over.
    func attach(_ host: any Format2SqlHost) {
        lock.withLock {
            guard _appHost !== host else { return }
            _appHost = host
            _stores = [:]
            _opening = [:]
            _sharedStoreChecked = false
        }
    }

    /// Move binds to `userId`'s store, once: `close` runs with the user whose
    /// store binds went to until now (`nil` when none was yet) and closes
    /// every open db3, then `userId` is active. A caller arriving while the
    /// same switch is in flight waits for it; one arriving during a switch to
    /// someone else waits for that one, then switches. Nothing is opened
    /// here, so a store that then fails to open leaves `userId` active with
    /// no store, never the previous user.
    func switchTo(_ userId: String, close: @escaping @Sendable (String?) async -> Void) async {
        while true {
            let (wait, done) = lock.withLock { () -> (Task<Void, Never>?, Bool) in
                if let running = _switching { return (running.task, running.userId == userId) }
                if _activeUser == userId { return (nil, true) }
                let previous = _activeUser
                let task = Task {
                    await close(previous)
                    await self.activate(userId)
                    self.lock.withLock { self._switching = nil }
                }
                _switching = (userId, task)
                return (task, true)
            }
            if let wait { await wait.value }
            if done { return }
        }
    }

    /// `userId` is active: every open store of another user is closed.
    private func activate(_ userId: String) async {
        let closing = lock.withLock { () -> [Task<Void, Never>] in
            _activeUser = userId
            let others = _stores.filter { $0.key != userId }
            for key in others.keys { _stores.removeValue(forKey: key) }
            // A store still held (a wipe purging it) closes when the hold
            // ends, not under the holder.
            var now: [Task<Void, Never>] = []
            for (user, provider) in others {
                let key = ObjectIdentifier(provider)
                if _leases[key, default: 0] > 0 { _closeAfterLease[key] = provider } else { now.append(closeStoreLocked(provider, of: user)) }
            }
            return now
        }
        for close in closing { await close.value }
    }

    /// Start closing `provider`, `userId`'s store taken out of use in the same
    /// critical section, and with `delete` remove its file once closed. Until
    /// that is done an open of the file waits: SQLite refuses a connection
    /// opened while another one's close holds the file's lock ("database is
    /// locked"), and a file about to be deleted must not be opened. The
    /// caller holds `lock`.
    private func closeStoreLocked(_ provider: SQLiteStorageProvider, of userId: String, delete: Bool = false) -> Task<Void, Never> {
        let before = _closing[userId]?.task
        let token = UUID()
        let task = Task {
            await before?.value
            let path = provider.databaseFilePath
            await provider.close()
            if delete, let path { Self.removeDatabaseFiles(path) }
            self.lock.withLock { if self._closing[userId]?.token == token { self._closing.removeValue(forKey: userId) } }
        }
        _closing[userId] = (token, task)
        return task
    }

    // MARK: - Stores

    /// `userId`'s store, opened on first use. With `create` false, `nil`
    /// when the user has none on this device yet (or its deletion is in
    /// progress), and nothing is created.
    ///
    /// - Throws: `FORMAT2_STORAGE_UNAVAILABLE` when the app file has no path
    ///   a store can sit beside, or once `closeAll()` ran; the open's failure
    ///   when the user's file cannot be opened or its owner names another
    ///   user; the move's failure when an older build's shared store could
    ///   not become its owner's.
    func store(for userId: String, create: Bool = true) async throws -> (any Format2SqlHost)? {
        let (app, open, closed) = lock.withLock { (_appHost, _stores[userId], _closedForGood) }
        guard !closed else { throw Format2Storage.clientDestroyed() }
        guard let app else { throw Format2Storage.unavailable(reason: .notPersistent) }
        if let open { return open }
        guard let appPath = (app as? SQLiteStorageProvider)?.databaseFilePath else {
            throw Format2Storage.unavailable(reason: .notPersistent)
        }
        try checkSharedStore(app: app, appPath: appPath, fallbackOwner: userId)
        let path = Self.storePath(appPath: appPath, userId: userId)
        return try await openStore(userId, path: path, create: create)
    }

    /// Move an older build's shared store to its owner's file, once per
    /// attached app file; `fallbackOwner` is who it goes to when it names
    /// no owner. Done at the first store asked for, and at a sign-in.
    func checkSharedStore(fallbackOwner: String) throws {
        guard let app = lock.withLock({ _appHost }),
              let appPath = (app as? SQLiteStorageProvider)?.databaseFilePath
        else { return }
        try checkSharedStore(app: app, appPath: appPath, fallbackOwner: fallbackOwner)
    }

    private func checkSharedStore(app: any Format2SqlHost, appPath: String, fallbackOwner: String) throws {
        guard !lock.withLock({ _sharedStoreChecked }) else { return }
        try Self.moveSharedStore(app: app, appPath: appPath, fallbackOwner: fallbackOwner)
        lock.withLock { if _appHost === app { _sharedStoreChecked = true } }
    }

    /// `userId`'s store, as `store(for:)` with `create` false, held open
    /// until `release` is called: a switch to another user landing meanwhile
    /// takes it out of use but closes it only once released. `release(true)`
    /// also deletes the store's file once nobody holds it. For the wiping
    /// logout, which purges the user signing out while another may sign in.
    func leaseStore(
        for userId: String
    ) async throws -> (host: any Format2SqlHost, release: @Sendable (_ delete: Bool) async -> Void)? {
        while true {
            guard let host = try await store(for: userId, create: false) else { return nil }
            guard let provider = host as? SQLiteStorageProvider else { return (host, { _ in }) }
            let key = ObjectIdentifier(provider)
            let held = lock.withLock { () -> Bool in
                // A switch closed it between the answer and here: open it again.
                guard _stores[userId] === provider else { return false }
                _leases[key, default: 0] += 1
                return true
            }
            guard held else { continue }
            return (host, { [self] delete in
                let closing = lock.withLock { () -> Task<Void, Never>? in
                    let left = _leases[key, default: 1] - 1
                    if left > 0 { _leases[key] = left; return nil }
                    _leases.removeValue(forKey: key)
                    if let parked = _closeAfterLease.removeValue(forKey: key) {
                        return closeStoreLocked(parked, of: userId, delete: delete)
                    }
                    guard delete, _stores[userId] === provider else { return nil }
                    _stores.removeValue(forKey: userId)
                    return closeStoreLocked(provider, of: userId, delete: true)
                }
                await closing?.value
            })
        }
    }

    /// `userId`'s store when it is open now; never opens one.
    func openStore(for userId: String) -> (any Format2SqlHost)? {
        lock.withLock { _stores[userId] }
    }

    /// Close every store, for `destroy()`: the open ones, the ones still being
    /// opened, and the ones a switch or a wipe is already closing are all
    /// closed when this returns. Nothing opens after it: a lookup waiting for
    /// a close, and any later one, throws. Only a store a wipe holds after a
    /// switch took it out of use closes later, when the wipe releases it.
    func closeAll() async {
        let (opening, closing) = lock.withLock { () -> ([Task<SQLiteStorageProvider, Error>], [Task<Void, Never>]) in
            _closedForGood = true
            for (user, provider) in _stores { _ = closeStoreLocked(provider, of: user) }
            defer { _stores = [:]; _opening = [:] }
            return (_opening.values.map(\.task), _closing.values.map(\.task))
        }
        for task in opening { if let provider = try? await task.value { await provider.close() } }
        for task in closing { await task.value }
    }

    /// The file `userId`'s store lives in beside the app file at `appPath`.
    static func storePath(appPath: String, userId: String) -> String {
        let hex = hashSHA256(Data(userId.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return appPath + ".record-log." + hex + ".sqlite"
    }

    // MARK: - Opening a store

    /// A test's turn in `store(for:)` after its first look for an open store
    /// missed, before it opens one: another caller's open may finish here.
    var openMissForTest: (@Sendable (String) async -> Void)? {
        get { lock.withLock { _openMissForTest } }
        set { lock.withLock { _openMissForTest = newValue } }
    }
    private var _openMissForTest: (@Sendable (String) async -> Void)?

    /// `userId`'s store: the one open now, else the open in flight, else a
    /// new open, chosen in one critical section, so two first binds of one
    /// user share one provider (a read spanning db3s needs one host). While
    /// the store's close is in progress this waits, then chooses again: the
    /// close may delete the file, so with `create` false whether there is one
    /// to open (`nil` when not) is only known once it is done. Once
    /// `closeAll()` ran this throws, however far it had got.
    private func openStore(_ userId: String, path: String, create: Bool) async throws -> SQLiteStorageProvider? {
        await openMissForTest?(userId)
        enum Claim { case open(SQLiteStorageProvider), opening(UUID, Task<SQLiteStorageProvider, Error>), closing(Task<Void, Never>), none, closedForGood }
        let token: UUID, task: Task<SQLiteStorageProvider, Error>
        choosing: while true {
            let claim = lock.withLock { () -> Claim in
                if _closedForGood { return .closedForGood }
                if let open = _stores[userId] { return .open(open) }
                if let running = _opening[userId] { return .opening(running.token, running.task) }
                if let closing = _closing[userId]?.task { return .closing(closing) }
                if !create, !FileManager.default.fileExists(atPath: path) { return .none }
                let token = UUID()
                let task = Task { try await Self.open(path, userId: userId) }
                _opening[userId] = (token, task)
                return .opening(token, task)
            }
            switch claim {
            case .open(let open): return open
            case .none: return nil
            case .closedForGood: throw Format2Storage.clientDestroyed()
            case .closing(let closing): await closing.value
            case .opening(let claimed, let running):
                (token, task) = (claimed, running)
                break choosing
            }
        }
        do {
            let provider = try await task.value
            return try lock.withLock {
                // `closeAll()` closes the provider it found being opened.
                if _closedForGood { throw Format2Storage.clientDestroyed() }
                if _opening[userId]?.token == token {
                    _opening.removeValue(forKey: userId)
                    _stores[userId] = provider
                }
                return _stores[userId] ?? provider
            }
        } catch {
            lock.withLock { if _opening[userId]?.token == token { _opening.removeValue(forKey: userId) } }
            throw error
        }
    }

    /// Open the file at `path` for `userId`: claim it when new, refuse it
    /// when another user owns it.
    private static func open(_ path: String, userId: String) async throws -> SQLiteStorageProvider {
        let provider = SQLiteStorageProvider(path: path)
        do {
            try await provider.initialize(namespace: "record-log")
            let owner = try RecordLogStore.owner(host: provider)
            if let owner, owner != userId {
                throw JsBaoError(
                    code: .format2StorageUnavailable,
                    message: "The record-log store at \(path) belongs to another user; it was left as it is.",
                    details: ["reason": "another-users-store"]
                )
            }
            if owner == nil { try RecordLogStore.setOwner(host: provider, userId: userId) }
            return provider
        } catch {
            await provider.close()
            throw error
        }
    }

    static func removeDatabaseFiles(_ path: String) {
        for suffix in ["", "-wal", "-shm", "-journal"] {
            try? FileManager.default.removeItem(atPath: path + suffix)
        }
    }

    // MARK: - An older build's shared store

    /// Whether `name` is one of the record-log store's schema objects: its
    /// tables and their indexes and triggers, and the device index tables.
    static func isRecordLogObject(_ name: String) -> Bool {
        name.hasPrefix("record_log_") || name.hasPrefix("idx_record_log_")
    }

    /// The suffix a store's file carries while the shared store is copied into it.
    static let movingSuffix = ".moving"

    /// One move at a time per app file in this process: two clients over the
    /// same file must not copy it into the same place at once.
    private static let moveLock = NSLock()

    /// Make the record-log store an older build kept in the app file the
    /// store of the user its owner row names (`fallbackOwner` when it names
    /// none). The tables are copied whole into a file beside the owner's
    /// (`VACUUM INTO`), the copy keeps only the record-log objects, the app
    /// file's record-log objects are dropped, and the copy takes the owner's
    /// file name. Nothing is reset: the owner's unsent writes are in their
    /// store, and their next bind migrates it as it always would.
    ///
    /// A local-only db3 the older build's user-switch reset left tagged to
    /// another user (`local_owner:<id>`, #5155) goes to that user's store in
    /// the same move, so it stays theirs and sits beside their other db3s:
    /// each such user gets a copy of their own that keeps only their tagged
    /// db3s, and the owner's copy keeps everything but them. Only then are
    /// the copies brought to the current storage version (each user's next
    /// bind would) so the split meets the current tables; a store with no
    /// such db3 is copied unmigrated. Each copy keeps its device index
    /// tables, which are named per document.
    ///
    /// A move that was interrupted is finished at the next call: copies
    /// standing beside an app file that still holds the tables are made
    /// again; ones beside an app file whose tables are gone take their names.
    /// An owner who already has a file of their own keeps it, and the app
    /// file's tables are left in place, unread; so are the tagged db3s of a
    /// user who already has one (they stay in the owner's copy).
    static func moveSharedStore(app: any Format2SqlHost, appPath: String, fallbackOwner: String) throws {
        moveLock.lock()
        defer { moveLock.unlock() }
        let directory = (appPath as NSString).deletingLastPathComponent
        let prefix = (appPath as NSString).lastPathComponent + ".record-log."
        let leftovers = ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [])
            .filter { $0.hasPrefix(prefix) && $0.hasSuffix(".sqlite" + movingSuffix) }
            .map { (directory as NSString).appendingPathComponent($0) }
        let objects = try app.withConnection { connection in
            try connection.query("SELECT type, name FROM sqlite_master WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\'")
                .compactMap { row -> (type: String, name: String)? in
                    guard let type = row["type"].stringValue, let name = row["name"].stringValue, isRecordLogObject(name) else { return nil }
                    return (type, name)
                }
        }
        guard !objects.isEmpty else {
            // The app file's tables are gone: an interrupted move's copies are complete.
            for copy in leftovers {
                let target = String(copy.dropLast(movingSuffix.count))
                if FileManager.default.fileExists(atPath: target) { removeDatabaseFiles(copy) } else { try FileManager.default.moveItem(atPath: copy, toPath: target) }
            }
            return
        }
        for copy in leftovers { removeDatabaseFiles(copy) }
        let owner = try RecordLogStore.owner(host: app) ?? fallbackOwner
        let target = storePath(appPath: appPath, userId: owner)
        guard !FileManager.default.fileExists(atPath: target) else { return }
        let tagged = try RecordLogStore.taggedLocalOnlyDocuments(host: app).filter { user, _ in
            user != owner && !FileManager.default.fileExists(atPath: storePath(appPath: appPath, userId: user))
        }
        let moved = Set(tagged.values.joined())
        let copies: [(path: String, user: String, keep: (String) -> Bool)] =
            [(target + movingSuffix, owner, { !moved.contains($0) })]
            + tagged.keys.sorted().map { user in
                let own = Set(tagged[user] ?? [])
                return (storePath(appPath: appPath, userId: user) + movingSuffix, user, { own.contains($0) })
            }
        for copy in copies {
            try app.withConnection { connection in
                try connection.executeScript("VACUUM INTO '\(copy.path.replacingOccurrences(of: "'", with: "''"))'")
            }
            if !moved.isEmpty { try splitCopy(copy.path, user: copy.user, keep: copy.keep) }
            try keepOnlyRecordLogObjects(copy.path)
        }
        try app.withConnection { connection in
            try connection.transaction {
                // Virtual tables first: each drops its own shadow tables.
                let virtual = try connection.query(
                    "SELECT name FROM sqlite_master WHERE type = 'table' AND sql LIKE 'CREATE VIRTUAL TABLE%'"
                ).compactMap { $0["name"].stringValue }.filter(isRecordLogObject)
                for name in virtual { try connection.executeScript("DROP TABLE IF EXISTS \"\(name)\"") }
                for object in objects where object.type == "view" { try connection.executeScript("DROP VIEW IF EXISTS \"\(object.name)\"") }
                for object in objects where object.type == "table" { try connection.executeScript("DROP TABLE IF EXISTS \"\(object.name)\"") }
            }
        }
        for copy in copies {
            try FileManager.default.moveItem(atPath: copy.path, toPath: String(copy.path.dropLast(movingSuffix.count)))
        }
    }

    /// Bring the copy at `path` to the current storage version, delete every
    /// document `keep` refuses, and make `user` its owner, in one transaction
    /// after the migration. A db3 kept for its tagged user loses the tag: the
    /// store's owner is that user now.
    private static func splitCopy(_ path: String, user: String, keep: (String) -> Bool) throws {
        let host = try FileHost(path: path)
        defer { host.close() }
        let store = RecordLogStore(host: host, documentId: "", clientId: "")
        try store.initialize()
        // One transaction (`command` is one).
        try store.command { sql in
            for documentId in try RecordLogStore.documentIds(sql).sorted() where !keep(documentId) {
                try RecordLogStore.deleteDocument(sql, documentId: documentId)
            }
            for row in try sql.rows("SELECT key FROM record_log_meta WHERE key LIKE 'local\\_owner:%' ESCAPE '\\' AND value = ?", [.text(user)]) {
                if let key = row["key"].stringValue { try sql.exec("DELETE FROM record_log_meta WHERE key = ?", [.text(key)]) }
            }
            try sql.exec("DELETE FROM record_log_owner")
            try sql.exec("INSERT INTO record_log_owner (user_id) VALUES (?)", [.text(user)])
        }
    }

    /// A record-log host over one file, for the move's copies: no key-value
    /// store, one connection, closed by the caller.
    private final class FileHost: Format2SqlHost, @unchecked Sendable {
        private let db: OpaquePointer
        private let connection: SQLiteFormat2Connection

        init(path: String) throws {
            var handle: OpaquePointer?
            guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let handle else {
                let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open \(path)"
                sqlite3_close_v2(handle)
                throw SQLiteStorageError.openFailed(message: message)
            }
            // A device vector index's triggers convert their values with it (#5230).
            guard RecordLogVectorFunction.register(on: handle) == SQLITE_OK else {
                sqlite3_close_v2(handle)
                throw SQLiteStorageError.openFailed(message: "\(RecordLogVectorFunction.name) could not be registered")
            }
            db = handle
            connection = SQLiteFormat2Connection(db: handle)
        }

        func withConnection<T>(_ body: (any Format2SqlConnection) throws -> T) throws -> T { try body(connection) }

        func close() {
            connection.finalizeStatements()
            sqlite3_close_v2(db)
        }
    }

    /// Drop every table and view of the file at `path` that is not a
    /// record-log object, and compact it so nothing of them stays in its pages.
    private static func keepOnlyRecordLogObjects(_ path: String) throws {
        var db: OpaquePointer?
        defer { sqlite3_close_v2(db) }
        func fail() -> Error {
            SQLiteStorageError.openFailed(message: db.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open \(path)")
        }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else { throw fail() }
        func names(_ sql: String) throws -> [String] {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw fail() }
            defer { sqlite3_finalize(statement) }
            var out: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                if let text = sqlite3_column_text(statement, 0) { out.append(String(cString: text)) }
            }
            return out
        }
        func exec(_ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw fail() }
        }
        let virtual = try names("SELECT name FROM sqlite_master WHERE type = 'table' AND sql LIKE 'CREATE VIRTUAL TABLE%'")
        for name in virtual where !isRecordLogObject(name) { try exec("DROP TABLE IF EXISTS \"\(name)\"") }
        for name in try names("SELECT name FROM sqlite_master WHERE type = 'view'") where !isRecordLogObject(name) {
            try exec("DROP VIEW IF EXISTS \"\(name)\"")
        }
        for name in try names("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\'")
            where !isRecordLogObject(name) {
            try exec("DROP TABLE IF EXISTS \"\(name)\"")
        }
        try exec("VACUUM")
    }
}

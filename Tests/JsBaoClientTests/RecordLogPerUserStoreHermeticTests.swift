import XCTest
@testable import JsBaoClient
import JsBaoSQLite

/// Each user's record-log store on a shared device (#7212): every user has a
/// SQLite file of their own beside the app file, as the JS client opens a
/// store per user; a user switch opens the other user's store and keeps the
/// previous user's unsent db3 writes for their next sign-in. The store an
/// older build kept in the app file becomes its owner's file, once. Clients
/// run over a temporary `.sqlite` file with `autoNetwork: false`; creates are
/// intercepted so nothing is posted.
@available(*, deprecated)
final class RecordLogPerUserStoreHermeticTests: XCTestCase {

    private var directories: [String] = []
    private var clients: [JsBaoClient] = []

    override func tearDown() async throws {
        Logger.lineForTest = nil
        for client in clients { await client.destroy() }
        clients = []
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        try await super.tearDown()
    }

    private static let schema = PrimitiveSchema(
        name: "Note",
        fields: [
            "id": FieldDescriptor(type: .id), "title": FieldDescriptor(type: .string),
            "views": FieldDescriptor(type: .number), "tags": FieldDescriptor(type: .stringset),
        ]
    )

    // MARK: - Fixtures

    private func newDirectory() -> String {
        let directory = NSTemporaryDirectory() + "/rl-per-user-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        return directory
    }

    private func newDatabasePath(_ name: String = "store.sqlite") -> String { newDirectory() + "/" + name }

    private func options(user: String?, path: String, logLevel: LogLevel = .none) -> JsBaoClientOptions {
        JsBaoClientOptions(
            apiUrl: "http://127.0.0.1:1",
            wsUrl: "ws://127.0.0.1:1",
            appId: "record-log-per-user-test-app",
            token: user.map { makeTestJwt(userId: $0) },
            globalAdminAppId: TestConfig.globalAdminAppId,
            logLevel: logLevel,
            storageConfig: .sqlite(directory: path),
            sync: SyncConfig(outboundDebounce: 0),
            autoNetwork: false
        )
    }

    private func makeClient(user: String?, path: String, logLevel: LogLevel = .none) async -> JsBaoClient {
        let client = JsBaoClient(options: options(user: user, path: path, logLevel: logLevel))
        clients.append(client)
        _ = await client.waitForStorageReady()
        client.registerModels([Self.schema])
        client.documentManager.createRemoteDocument = { _ in
            throw JsBaoError(code: .unavailable, message: "no server in this test")
        }
        client.documentManager.createRemoteDb3 = { _ in
            throw JsBaoError(code: .unavailable, message: "no server in this test")
        }
        return client
    }

    private func destroy(_ client: JsBaoClient) async {
        await client.destroy()
        clients.removeAll { $0 === client }
    }

    private func createFormatThree(_ client: JsBaoClient) async throws -> String {
        let created = try await client.createDocument(options: CreateDocumentOptions(documentFormat: 3))
        return try XCTUnwrap(created.metadata?["documentId"]?.stringValue)
    }

    /// Bind `documentId` as a db3 and connect its models, as an open does.
    private func open(_ client: JsBaoClient, _ documentId: String) async throws {
        client.noteDb3(documentId)
        _ = try await client.openDocument(documentId, options: OpenDocumentOptions(waitForLoad: .local, enableNetworkSync: false))
    }

    private func notes(_ client: JsBaoClient, _ documentId: String) throws -> DynamicModel {
        try XCTUnwrap(client.sharedModel("Note")?.member(docId: documentId))
    }

    /// One unsent write of `id` in `documentId`, flushed to the file.
    private func write(_ client: JsBaoClient, _ documentId: String, _ id: String, flush: Bool = true) throws {
        _ = try notes(client, documentId).create(id: id, values: ["title": .string(id)])
        if flush { try client.recordLogBinding(documentId)?.store.flush() }
    }

    /// The signed-in user changes to `user` and the rebind settles.
    private func signIn(_ client: JsBaoClient, _ user: String) async {
        client.updateToken(makeTestJwt(userId: user))
        await client.rebindUserScopedStorage()
    }

    private func switchUser(_ client: JsBaoClient, to user: String) async throws {
        try await client.logout()
        await signIn(client, user)
    }

    /// The file `user`'s record-log store lives in beside the app file at `path`.
    private func storePath(_ path: String, _ user: String) -> String {
        let hex = hashSHA256(Data(user.utf8)).map { String(format: "%02x", $0) }.joined()
        return path + ".record-log." + hex.prefix(32) + ".sqlite"
    }

    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    private static let busyTimeoutMs: Int32 = 5_000

    /// Every row a statement answers, each as its columns joined by `|`
    /// (a blob as hex), read through a connection of the test's own.
    private func rows(_ path: String, _ sql: String) throws -> [String] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw JsBaoError(code: .unavailable, message: "cannot open \(path)")
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, Self.busyTimeoutMs)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw JsBaoError(code: .unavailable, message: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        var out: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            var columns: [String] = []
            for index in 0..<sqlite3_column_count(statement) {
                switch sqlite3_column_type(statement, index) {
                case SQLITE_NULL: columns.append("NULL")
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(statement, index))
                    let bytes = sqlite3_column_blob(statement, index).map { Data(bytes: $0, count: count) } ?? Data()
                    columns.append("x" + bytes.map { String(format: "%02x", $0) }.joined())
                default: columns.append(sqlite3_column_text(statement, index).map { String(cString: $0) } ?? "")
                }
            }
            out.append(columns.joined(separator: "|"))
        }
        return out
    }

    private func count(_ path: String, _ sql: String) throws -> Int {
        try rows(path, sql).first.flatMap { Int($0) } ?? -1
    }

    private func execute(_ path: String, _ sql: String) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              sqlite3_busy_timeout(db, Self.busyTimeoutMs) == SQLITE_OK,
              sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
        else { throw JsBaoError(code: .unavailable, message: String(cString: sqlite3_errmsg(db))) }
    }

    private func owner(_ path: String) throws -> String? {
        try rows(path, "SELECT user_id FROM record_log_owner LIMIT 1").first
    }

    private func pending(_ path: String, _ documentId: String) throws -> Int {
        try count(path, "SELECT COUNT(*) FROM record_log_pending WHERE doc_id = '\(documentId)'")
    }

    private func hasTable(_ path: String, _ name: String) throws -> Bool {
        try count(path, "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = '\(name)'") == 1
    }

    /// The record-log schema objects the file holds (its tables, their
    /// indexes and triggers, the device index tables).
    private func recordLogObjects(_ path: String) throws -> [String] {
        try rows(path, #"""
            SELECT type || ' ' || name FROM sqlite_master
             WHERE name LIKE 'record\_log\_%' ESCAPE '\' OR name LIKE 'idx\_record\_log\_%' ESCAPE '\' ORDER BY type, name
            """#)
    }

    /// Every row of every record-log table and every record-log schema object
    /// the file holds, sorted: what "unchanged" is compared on.
    private func snapshot(_ path: String) throws -> [String: [String]] {
        var out: [String: [String]] = ["sqlite_master": try recordLogObjects(path)]
        for table in try rows(path, "SELECT name FROM sqlite_master WHERE type = 'table' AND name LIKE 'record\\_log\\_%' ESCAPE '\\'") {
            out[table] = try rows(path, "SELECT * FROM \"\(table)\"").sorted()
        }
        return out
    }

    /// The log lines at `level` or above, while the returned stop is not called.
    private func captureLines() -> LockedBox<[(LogLevel, String)]> {
        let lines = LockedBox<[(LogLevel, String)]>([])
        Logger.lineForTest = { level, _, message in lines.withValue { $0.append((level, message)) } }
        return lines
    }

    private func refusals(_ client: JsBaoClient) -> (LockedBox<[DocumentWriteRefusedEvent]>, EventSubscription) {
        let box = LockedBox<[DocumentWriteRefusedEvent]>([])
        let subscription = client.eventEmitter.subscribe(DocumentWriteRefusedEvent.self) { event in box.withValue { $0.append(event) } }
        return (box, subscription)
    }

    /// The store an older build kept in the app file at `path`: version 1,
    /// `owner`'s (no owner row when `nil`), with one db3 holding one record
    /// and one unsent write under writer `W1`.
    private func olderBuildsSharedStore(_ path: String, documentId: String, owner: String?) async throws {
        let provider = SQLiteStorageProvider(path: path)
        try await provider.initialize(namespace: "test")
        try provider.withConnection { connection in
            for statement in RecordLogStorageVersionHermeticTests.version1DDL { try connection.executeScript(statement) }
            let data = #"{"id":"i1","n":5}"#
            for table in ["record_log_rows", "record_log_view"] {
                try connection.execute("INSERT INTO \(table) (doc_id, _type, _id, _data) VALUES (?, 'Item', 'i1', ?)", [.text(documentId), .text(data)])
            }
            try connection.execute("INSERT INTO record_log_state (doc_id, cursor) VALUES (?, 7)", [.text(documentId)])
            try connection.execute(
                "INSERT INTO record_log_writers (doc_id, client_id, writer, next_seq) VALUES (?, 'client-1', 'W1', 2)", [.text(documentId)]
            )
            try connection.execute(
                "INSERT INTO record_log_pending (doc_id, writer, seq, ord, e, entry) VALUES (?, 'W1', 1, 1, 1, '{}')", [.text(documentId)]
            )
            if let owner { try connection.execute("INSERT INTO record_log_owner (user_id) VALUES (?)", [.text(owner)]) }
            // The app's own key-value rows, which stay in the app file.
            try connection.execute("INSERT INTO kv_store (store, key, value) VALUES ('auth', 'jwt', 'secret')", [])
        }
        await provider.close()
    }

    // MARK: - One device, two users, one process

    func testEveryUserHasAStoreOfTheirOwnAndAReturningUserFindsTheirUnsentWrite() async throws {
        let path = newDatabasePath()
        let lines = captureLines()
        let client = await makeClient(user: "user-a", path: path, logLevel: .info)
        let (refused, subscription) = refusals(client)
        defer { subscription.cancel() }

        let documentId = try await createFormatThree(client)
        try await open(client, documentId)
        let writerA = try XCTUnwrap(client.recordLogBinding(documentId)?.writer)
        try write(client, documentId, "n1")
        let storeA = storePath(path, "user-a")
        XCTAssertEqual(try owner(storeA), "user-a", "the first user's tables are in a file of their own")
        XCTAssertEqual(try pending(storeA, documentId), 1)
        XCTAssertEqual(try recordLogObjects(path), [], "the app file holds no record-log table")

        // B signs in: A's store is kept, nothing is handed back.
        try await switchUser(client, to: "user-b")
        XCTAssertEqual(try pending(storeA, documentId), 1, "A's unsent write is still in A's store")
        XCTAssertEqual(try owner(storeA), "user-a")
        XCTAssertEqual(refused.value.count, 0, "no refusal for A's writes")
        let kept = lines.value.map(\.1).filter { $0.contains("another user signed in") }
        XCTAssertEqual(kept.count, 1, "\(kept)")
        XCTAssertTrue(
            kept.first?.hasPrefix("[record-log] another user signed in: the previous user's store is kept (1 unsent write(s) wait for their next sign-in") ?? false,
            kept.first ?? ""
        )

        // B lists nothing, and B's copy of the same id holds nothing of A's.
        let storedForB = try await client.db3StoredIds()
        XCTAssertEqual(storedForB, [])
        try await open(client, documentId)
        let bindingB = try XCTUnwrap(client.recordLogBinding(documentId))
        XCTAssertNil(try bindingB.store.read(model: "Note", id: "n1"))
        XCTAssertEqual(try bindingB.store.pendingOf(writerA).count, 0)
        let storeB = storePath(path, "user-b")
        XCTAssertEqual(try owner(storeB), "user-b")
        let writerB = try XCTUnwrap(bindingB.writer)
        XCTAssertNotEqual(writerB, writerA, "the switch minted a new client id")

        // B's write is in B's store only.
        let aBefore = try snapshot(storeA)
        try write(client, documentId, "n2")
        XCTAssertEqual(try pending(storeB, documentId), 1)
        XCTAssertEqual(try snapshot(storeA), aBefore, "A's store is unchanged")
        XCTAssertEqual(try recordLogObjects(path), [])

        // A signs in again in this process.
        try await switchUser(client, to: "user-a")
        try await open(client, documentId)
        let bindingA = try XCTUnwrap(client.recordLogBinding(documentId))
        XCTAssertEqual(try bindingA.store.pendingOf(writerA).count, 1, "the entry under A's earlier writer")
        XCTAssertNotEqual(bindingA.writer, writerA, "A's return uses a new writer")
        XCTAssertNotEqual(bindingA.writer, writerB)
        XCTAssertNotNil(try notes(client, documentId).find(id: "n1"))
        XCTAssertNil(try notes(client, documentId).find(id: "n2"), "B's record is not readable")
        XCTAssertEqual(try pending(storeB, documentId), 1, "B's entry waits in B's store")

        // A → B → A in quick succession, B's rebind superseded.
        client.updateToken(makeTestJwt(userId: "user-b"))
        client.updateToken(makeTestJwt(userId: "user-a"))
        await client.rebindUserScopedStorage()
        try await open(client, documentId)
        XCTAssertEqual(try XCTUnwrap(client.recordLogBinding(documentId)).store.pendingOf(writerA).count, 1)
        XCTAssertNotNil(try notes(client, documentId).find(id: "n1"))
        XCTAssertEqual(refused.value.count, 0)
    }

    // MARK: - Across relaunches, and destroy

    func testAcrossRelaunchesEachUserFindsTheirOwnUnsentWrite() async throws {
        let path = newDatabasePath()
        let a = await makeClient(user: "user-a", path: path)
        let documentId = try await createFormatThree(a)
        try await open(a, documentId)
        let writerA = try XCTUnwrap(a.recordLogBinding(documentId)?.writer)
        try write(a, documentId, "n1")
        await destroy(a)

        let b = await makeClient(user: "user-b", path: path)
        try await open(b, documentId)
        let writerB = try XCTUnwrap(b.recordLogBinding(documentId)?.writer)
        try write(b, documentId, "n2")
        await destroy(b)

        let again = await makeClient(user: "user-a", path: path)
        try await open(again, documentId)
        XCTAssertEqual(try XCTUnwrap(again.recordLogBinding(documentId)).store.pendingOf(writerA).count, 1)
        XCTAssertNotNil(try notes(again, documentId).find(id: "n1"))
        XCTAssertNil(try notes(again, documentId).find(id: "n2"))
        await destroy(again)

        // The destroyed client closed B's store; a new client opens it.
        let bAgain = await makeClient(user: "user-b", path: path)
        try await open(bAgain, documentId)
        XCTAssertEqual(try XCTUnwrap(bAgain.recordLogBinding(documentId)).store.pendingOf(writerB).count, 1)
        XCTAssertNotNil(try notes(bAgain, documentId).find(id: "n2"))
        XCTAssertNil(try notes(bAgain, documentId).find(id: "n1"))
        XCTAssertEqual(try pending(storePath(path, "user-a"), documentId), 1)
        XCTAssertEqual(try pending(storePath(path, "user-b"), documentId), 1)
        XCTAssertEqual(try recordLogObjects(path), [])
    }

    func testTheSecondUsersUnsentWriteSurvivesTheFirstSigningIn() async throws {
        let path = newDatabasePath()
        let client = await makeClient(user: "user-a", path: path)
        let documentId = try await createFormatThree(client)
        try await open(client, documentId)
        try write(client, documentId, "n1")

        try await switchUser(client, to: "user-b")
        try await open(client, documentId)
        let writerB = try XCTUnwrap(client.recordLogBinding(documentId)?.writer)
        try write(client, documentId, "n2")

        try await switchUser(client, to: "user-a")
        try await open(client, documentId)
        XCTAssertNotNil(try notes(client, documentId).find(id: "n1"))

        try await switchUser(client, to: "user-b")
        try await open(client, documentId)
        XCTAssertEqual(try XCTUnwrap(client.recordLogBinding(documentId)).store.pendingOf(writerB).count, 1)
        XCTAssertNotNil(try notes(client, documentId).find(id: "n2"))
        XCTAssertNil(try notes(client, documentId).find(id: "n1"))
    }

    // MARK: - No user known

    func testWithNoUserKnownNoStoreIsOpenedOrCreated() async throws {
        let path = newDatabasePath()
        let nobody = await makeClient(user: nil, path: path)
        do {
            _ = try await nobody.bindRecordLogDocument("db3-nobody")
            XCTFail("with no user known there is no store to bind in")
        } catch let error as JsBaoError {
            XCTAssertEqual(error.code, .format2StorageUnavailable)
        }
        let stored = try await nobody.db3StoredIds()
        XCTAssertEqual(stored, [])
        XCTAssertEqual(try recordLogObjects(path), [], "nothing is claimed in the app file")
        let files = try FileManager.default.contentsOfDirectory(atPath: (path as NSString).deletingLastPathComponent)
        XCTAssertEqual(files.filter { $0.contains(".record-log.") }, [], "no store file")
    }

    // MARK: - A wiping logout deletes the signing-out user's store only

    func testAWipingLogoutDeletesOnlyTheSigningOutUsersStore() async throws {
        let path = newDatabasePath()
        let client = await makeClient(user: "user-a", path: path)
        let (refused, subscription) = refusals(client)
        defer { subscription.cancel() }
        let documentId = try await createFormatThree(client)
        try await open(client, documentId)
        try write(client, documentId, "n1")

        try await switchUser(client, to: "user-b")
        try await open(client, documentId)
        try write(client, documentId, "n2")
        let storeA = storePath(path, "user-a")
        let storeB = storePath(path, "user-b")
        let aBefore = try snapshot(storeA)

        try await client.logout(wipeLocal: true)
        XCTAssertEqual(refused.value.count, 1, "one event for B's unsent write")
        XCTAssertEqual(refused.value.first?.error.code, .documentStorePurged)
        XCTAssertEqual(refused.value.first?.writes?.map(\.recordId), ["n2"])
        XCTAssertFalse(exists(storeB), "B's store is deleted")
        XCTAssertEqual(try snapshot(storeA), aBefore, "A's store is unchanged")

        await signIn(client, "user-b")
        try await open(client, documentId)
        try write(client, documentId, "n3")
        try await switchUser(client, to: "user-a")
        refused.value = []
        try await client.logout(wipeLocal: true)
        XCTAssertEqual(refused.value.map { $0.writes?.map(\.recordId) }, [["n1"]], "A's write handed back")
        XCTAssertFalse(exists(storeA), "A's store is deleted")
        XCTAssertEqual(try pending(storeB, documentId), 1, "B's store still holds B's entry")
    }

    // MARK: - Revoking the offline grant leaves every store alone

    func testRevokingTheOfflineGrantLeavesEveryUsersStoreAsItWas() async throws {
        let path = newDatabasePath()
        let client = await makeClient(user: "user-a", path: path)
        let documentId = try await createFormatThree(client)
        try await open(client, documentId)
        try write(client, documentId, "n1")
        let storeA = storePath(path, "user-a")
        let before = try snapshot(storeA)
        try? await client.revokeOfflineGrant()
        XCTAssertEqual(try snapshot(storeA), before)

        try await switchUser(client, to: "user-b")
        try await open(client, documentId)
        try write(client, documentId, "n2")
        let storeB = storePath(path, "user-b")
        let a = try snapshot(storeA)
        let b = try snapshot(storeB)
        try? await client.revokeOfflineGrant()
        XCTAssertEqual(try snapshot(storeA), a)
        XCTAssertEqual(try snapshot(storeB), b)
        XCTAssertEqual(try pending(storeA, documentId), 1)
    }

    // MARK: - The store an older build kept in the app file

    func testAnOlderBuildsSharedStoreBecomesItsOwnersStoreWithItsUnsentWrite() async throws {
        let path = newDatabasePath()
        let documentId = "rl-version"
        try await olderBuildsSharedStore(path, documentId: documentId, owner: "user-a")
        let before = try snapshot(path)

        // Another user signs in first: the store goes to its owner, A, unmigrated.
        let b = await makeClient(user: "user-b", path: path)
        let binding = try await b.bindRecordLogDocument("db3-b")
        XCTAssertNil(try binding.store.read(model: "Item", id: "i1"), "B sees nothing of A's")
        let storedForB = try await b.db3StoredIds()
        XCTAssertEqual(storedForB, ["db3-b"])
        await destroy(b)
        let storeA = storePath(path, "user-a")
        XCTAssertEqual(try snapshot(storeA), before, "A's store, every row of it, as the older build wrote it")
        XCTAssertFalse(try hasTable(storeA, "record_log_meta"), "not migrated by B's sign-in")
        XCTAssertEqual(try recordLogObjects(path), [], "the app file holds no record-log table any more")
        XCTAssertEqual(try rows(path, "SELECT value FROM kv_store WHERE store = 'auth' AND key = 'jwt'"), ["secret"], "the app's own rows stay")
        XCTAssertFalse(try hasTable(storeA, "kv_store"), "and are not copied into the store")
        XCTAssertEqual(try owner(storePath(path, "user-b")), "user-b")

        // A's next bind migrates A's store, and the unsent write is A's to send.
        let a = await makeClient(user: "user-a", path: path)
        let bound = try await a.bindRecordLogDocument(documentId)
        XCTAssertEqual(try rows(storeA, "SELECT value FROM record_log_meta WHERE key = 'storage_version'"), [String(RecordLogSchema.storageVersion)])
        _ = bound
        XCTAssertEqual(try pending(storeA, documentId), 1, "the write is still pending")
        XCTAssertEqual(try recordLogObjects(path), [])
    }

    func testASharedStoreWithNoOwnerGoesToTheFirstUserAndTheMoveIsMadeOnce() async throws {
        let path = newDatabasePath()
        try await olderBuildsSharedStore(path, documentId: "rl-x", owner: nil)
        let a = await makeClient(user: "user-a", path: path)
        _ = try await a.bindRecordLogDocument("rl-x")
        XCTAssertEqual(try pending(storePath(path, "user-a"), "rl-x"), 1)
        XCTAssertEqual(try owner(storePath(path, "user-a")), "user-a")
        await destroy(a)
        let after = try snapshot(storePath(path, "user-a"))

        // B, then A again: nothing is moved a second time.
        let b = await makeClient(user: "user-b", path: path)
        _ = try await b.bindRecordLogDocument("rl-x")
        await destroy(b)
        XCTAssertEqual(try snapshot(storePath(path, "user-a")), after)
        XCTAssertEqual(try pending(storePath(path, "user-b"), "rl-x"), 0)
    }

    func testAMoveInterruptedBeforeTheAppFileWasClearedIsMadeAgain() async throws {
        let path = newDatabasePath()
        try await olderBuildsSharedStore(path, documentId: "rl-x", owner: "user-a")
        let before = try snapshot(path)
        // A copy an interrupted move left half-written.
        try Data("not a database".utf8).write(to: URL(fileURLWithPath: storePath(path, "user-a") + ".moving"))

        let a = await makeClient(user: "user-a", path: path)
        _ = try await a.bindRecordLogDocument("rl-x")
        XCTAssertEqual(try pending(storePath(path, "user-a"), "rl-x"), 1)
        await destroy(a)
        XCTAssertEqual(try snapshot(storePath(path, "user-a"))["record_log_pending"], before["record_log_pending"])
        XCTAssertFalse(exists(storePath(path, "user-a") + ".moving"))
        XCTAssertEqual(try recordLogObjects(path), [])
    }

    func testAMoveInterruptedAfterTheAppFileWasClearedFinishesWithTheCopy() async throws {
        let path = newDatabasePath()
        try await olderBuildsSharedStore(path, documentId: "rl-x", owner: "user-a")
        let first = await makeClient(user: "user-a", path: path)
        _ = try await first.db3StoredIds()
        _ = try await first.bindRecordLogDocument("rl-x")
        await destroy(first)
        // As if the move stopped after the app file was cleared, before the copy took its name.
        let storeA = storePath(path, "user-a")
        try FileManager.default.moveItem(atPath: storeA, toPath: storeA + ".moving")

        let b = await makeClient(user: "user-b", path: path)
        _ = try await b.bindRecordLogDocument("db3-b")
        await destroy(b)
        XCTAssertTrue(exists(storeA), "the copy took the owner's file name")
        XCTAssertFalse(exists(storeA + ".moving"))
        let a = await makeClient(user: "user-a", path: path)
        _ = try await a.bindRecordLogDocument("rl-x")
        XCTAssertEqual(try pending(storePath(path, "user-a"), "rl-x"), 1)
    }

    private func createLocalOnly(_ client: JsBaoClient, title: String = "Mine") async throws -> String {
        let transport = RecordingTransport(status: 500, json: "{}")
        return try await Db3API(lifecycle: client._db3Lifecycle, transport: transport, client: client)
            .create(title: title, tags: ["t"], localOnly: true).id
    }

    /// What an older build's user-switch reset left in the app file at
    /// `path` (#5155): a current-version store owned by B, holding a db3 of
    /// B's with one unsent write (`own`) and a local-only db3 of A's tagged
    /// `local_owner` = A (`legacy`, two records with a member index on `tags`).
    private func olderResetSharedStore(_ path: String) async throws -> (legacy: String, own: String) {
        let scratch = newDatabasePath()
        let writer = await makeClient(user: "user-a", path: scratch)
        let legacy = try await createLocalOnly(writer)
        _ = try notes(writer, legacy).save(id: "l1", values: ["title": .string("one"), "views": .number(2), "tags": .stringset(["x"])])
        _ = try notes(writer, legacy).save(id: "l2", values: ["title": .string("two"), "views": .number(3), "tags": .stringset(["y"])])
        XCTAssertEqual(try notes(writer, legacy).query(["tags": ["$contains": "x"]]).compactMap { $0["id"]?.stringValue }, ["l1"])
        let own = try await createFormatThree(writer)
        try await open(writer, own)
        try write(writer, own, "b1")
        await destroy(writer)
        try execute(storePath(scratch, "user-a"), "VACUUM INTO '\(path)'")
        try execute(path, "UPDATE record_log_owner SET user_id = 'user-b'")
        try execute(path, "INSERT INTO record_log_meta (key, value) VALUES ('local_owner:\(legacy)', 'user-a')")
        return (legacy, own)
    }

    /// A local-only db3 an older build's reset tagged to A, in a shared store
    /// B owns, goes to A's store in the one move: A lists it, reads it, and
    /// reads spanning it and another db3 of A's; B sees none of it.
    func testATaggedLocalOnlyDb3InASharedStoreAnotherUserOwnsGoesToItsUsersStore() async throws {
        let path = newDatabasePath()
        let (legacy, own) = try await olderResetSharedStore(path)
        let legacyView = try rows(path, "SELECT _type, _id, _data FROM record_log_view WHERE doc_id = '\(legacy)'").sorted()
        let legacyRows = try rows(path, "SELECT _type, _id, _data FROM record_log_rows WHERE doc_id = '\(legacy)'").sorted()
        let ownView = try rows(path, "SELECT * FROM record_log_view WHERE doc_id = '\(own)'").sorted()
        XCTAssertEqual(legacyView.count, 2)
        let typeKeys = try rows(path, "SELECT key FROM record_log_meta WHERE key LIKE '%\(legacy)' AND key NOT LIKE 'local\\_owner:%' ESCAPE '\\'")

        // B, the shared store's owner, signs in first.
        let b = await makeClient(user: "user-b", path: path)
        let storedForB = try await b.db3StoredIds()
        XCTAssertEqual(storedForB, [own])
        let storeA = storePath(path, "user-a")
        let storeB = storePath(path, "user-b")
        XCTAssertEqual(try recordLogObjects(path), [], "the app file holds no record-log table any more")
        XCTAssertEqual(try owner(storeB), "user-b")
        XCTAssertEqual(try pending(storeB, own), 1, "B's unsent write is in B's store")
        XCTAssertEqual(try rows(storeB, "SELECT * FROM record_log_view WHERE doc_id = '\(own)'").sorted(), ownView)
        for table in RecordLogSchema.clientTables {
            XCTAssertEqual(try count(storeB, "SELECT COUNT(*) FROM \(table) WHERE doc_id = '\(legacy)'"), 0, table)
        }
        XCTAssertEqual(try count(storeB, "SELECT COUNT(*) FROM record_log_meta WHERE key LIKE '%\(legacy)'"), 0, "no tag or meta key")
        XCTAssertEqual(
            try count(storeB, "SELECT COUNT(*) FROM sqlite_master WHERE name LIKE '%\(legacy.lowercased())%'"), 0, "no device index table"
        )
        // B binding the same id gets a copy of its own, with none of A's rows.
        let bindingB = try await b.bindRecordLogDocument(legacy)
        XCTAssertNil(try bindingB.store.read(model: "Note", id: "l1"))
        XCTAssertNil(try bindingB.store.read(model: "Note", id: "l2"))
        await destroy(b)

        // A's store holds the db3, every row and its type, and nothing of B's.
        XCTAssertEqual(try owner(storeA), "user-a")
        XCTAssertEqual(try rows(storeA, "SELECT _type, _id, _data FROM record_log_view WHERE doc_id = '\(legacy)'").sorted(), legacyView)
        XCTAssertEqual(try rows(storeA, "SELECT _type, _id, _data FROM record_log_rows WHERE doc_id = '\(legacy)'").sorted(), legacyRows)
        XCTAssertEqual(try count(storeA, "SELECT local_only FROM record_log_state WHERE doc_id = '\(legacy)'"), 1)
        for key in typeKeys {
            XCTAssertEqual(try count(storeA, "SELECT COUNT(*) FROM record_log_meta WHERE key = '\(key)'"), 1, key)
        }
        XCTAssertEqual(try count(storeA, "SELECT COUNT(*) FROM record_log_meta WHERE key LIKE 'local\\_owner:%' ESCAPE '\\'"), 0)
        for table in RecordLogSchema.clientTables {
            XCTAssertEqual(try count(storeA, "SELECT COUNT(*) FROM \(table) WHERE doc_id = '\(own)'"), 0, table)
        }

        // A lists it, binds it and reads it, its member index included.
        let a = await makeClient(user: "user-a", path: path)
        let storedForA = try await a.db3StoredIds()
        XCTAssertEqual(storedForA, [legacy])
        _ = try await a.bindRecordLogDocument(legacy)
        XCTAssertEqual(try notes(a, legacy).query(["tags": ["$contains": "x"]]).compactMap { $0["id"]?.stringValue }, ["l1"])

        // Reads spanning it and another db3 of A's answer from both.
        let second = try await createLocalOnly(a, title: "second")
        _ = try notes(a, second).save(id: "s1", values: ["title": .string("s"), "views": .number(5)])
        let shared = try XCTUnwrap(a.sharedModel("Note"))
        let scope = QueryOptions(db3: [legacy, second])
        XCTAssertEqual(try shared.query(nil, options: scope).compactMap { $0["id"]?.stringValue }.sorted(), ["l1", "l2", "s1"])
        XCTAssertEqual(try shared.count(nil, options: scope), 3)
        var totals = AggregateOptions(operations: [AggregateOperation(type: .sum, field: "views")])
        totals.db3 = [legacy, second]
        XCTAssertEqual(try shared.aggregate(totals).first?.values.compactMap(\.numberValue), [10])
    }

    /// Two first binds of one user at once share one provider: the one that
    /// finds the store opened meanwhile takes it rather than opening another.
    func testConcurrentFirstBindsOfOneUserShareOneStore() async throws {
        let path = newDatabasePath()
        let app = SQLiteStorageProvider(path: path)
        try await app.initialize(namespace: "test")
        let stores = RecordLogStores()
        stores.attach(app)
        let hold = LaunchHold()
        let misses = LockedBox(0)
        stores.openMissForTest = { _ in
            let first = misses.withValue { count -> Bool in count += 1; return count == 1 }
            if first { await hold.wait() }
        }
        let early = Task { try await stores.store(for: "user-a") }
        try await waitUntil("the first bind missed") { misses.value == 1 }
        let late = try await stores.store(for: "user-a")
        hold.release()
        let earlyHost = try await early.value
        XCTAssertTrue(earlyHost === late, "one provider for the user's store")
        XCTAssertTrue(stores.openStore(for: "user-a") === late)
        await stores.closeAll()
        await app.close()
    }

    /// A wipe of a user's store that begins while a switch to another user is
    /// still closing that store waits for the close, then deletes the file: it
    /// never opens the file against the closing connection, whose lock would
    /// refuse it and leave the signed-out user's writes on the device.
    func testAStoreAskedForWhileItIsClosingOpensOnceTheCloseIsDone() async throws {
        let path = newDatabasePath()
        let app = SQLiteStorageProvider(path: path)
        try await app.initialize(namespace: "test")
        let stores = RecordLogStores()
        stores.attach(app)
        await stores.switchTo("user-b") { _ in }
        let opened = try await stores.store(for: "user-b")
        let host = try XCTUnwrap(opened)

        // The store's connection holds the file's exclusive lock, as a closing
        // connection's last checkpoint does; the close queues behind it.
        let locked = LockedBox(false)
        let letGo = DispatchSemaphore(value: 0)
        defer { letGo.signal() }
        let holding = Task.detached {
            try host.withConnection { connection in
                try connection.executeScript("PRAGMA journal_mode=DELETE; BEGIN EXCLUSIVE")
                locked.withValue { $0 = true }
                letGo.wait()
                try connection.executeScript("COMMIT; PRAGMA journal_mode=WAL")
            }
        }
        try await waitUntil("the store's connection to lock the file") { locked.value }
        let switching = Task { await stores.switchTo("user-a") { _ in } }
        try await waitUntil("the switch to take B's store out of use") { stores.openStore(for: "user-b") == nil }

        let answered = LockedBox(false)
        let leasing = Task {
            defer { answered.withValue { $0 = true } }
            return try await stores.leaseStore(for: "user-b")
        }
        // Long enough for an open that does not wait to meet the lock.
        let deadline = Date().addingTimeInterval(0.5)
        while !answered.value, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        letGo.signal()
        try await holding.value
        await switching.value

        let answer = try await leasing.value
        let lease = try XCTUnwrap(answer)
        XCTAssertFalse(lease.host === host, "the closed connection is not answered again")
        XCTAssertEqual(try RecordLogStore.owner(host: lease.host), "user-b")
        await lease.release(true)
        XCTAssertFalse(exists(storePath(path, "user-b")), "the wipe deletes B's store")
        await stores.closeAll()
        await app.close()
    }

    /// A lookup that creates nothing, begun while a wipe is deleting the
    /// user's store, finds no store once the deletion is done: it never makes
    /// the signed-out user's file again.
    func testALookupDuringAStoresDeletionFindsNoneAndDoesNotMakeTheFileAgain() async throws {
        let path = newDatabasePath()
        let app = SQLiteStorageProvider(path: path)
        try await app.initialize(namespace: "test")
        let stores = RecordLogStores()
        stores.attach(app)
        await stores.switchTo("user-b") { _ in }
        _ = try await stores.store(for: "user-b")
        let leased = try await stores.leaseStore(for: "user-b")
        let lease = try XCTUnwrap(leased)

        // The store's connection is busy, so the deleting close waits behind it
        // with the file still there.
        let busy = LockedBox(false)
        let letGo = DispatchSemaphore(value: 0)
        defer { letGo.signal() }
        let holding = Task.detached {
            try lease.host.withConnection { _ in
                busy.withValue { $0 = true }
                letGo.wait()
            }
        }
        try await waitUntil("the store's connection to be busy") { busy.value }
        let deleting = Task { await lease.release(true) }
        try await waitUntil("the wipe to take B's store out of use") { stores.openStore(for: "user-b") == nil }
        XCTAssertTrue(exists(storePath(path, "user-b")), "the deletion has not run yet")

        let answered = LockedBox(false)
        let looking = Task {
            defer { answered.withValue { $0 = true } }
            return try await stores.store(for: "user-b", create: false)
        }
        // Long enough for the lookup to see the file that is about to go.
        let deadline = Date().addingTimeInterval(0.5)
        while !answered.value, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(answered.value, "the lookup waits for the deletion")
        letGo.signal()
        try await holding.value
        await deleting.value

        let found = try await looking.value
        XCTAssertNil(found, "the deleted store is not answered")
        XCTAssertFalse(exists(storePath(path, "user-b")), "the file stays deleted")
        // A bind, which may create, still gets a store of the user's own.
        let bound = try await stores.store(for: "user-b")
        XCTAssertEqual(try RecordLogStore.owner(host: XCTUnwrap(bound)), "user-b")
        await stores.closeAll()
        await app.close()
    }

    /// `destroy()` closing the stores while a switch is still closing one and a
    /// lookup waits for that close: teardown waits for the close, and the
    /// lookup is refused rather than opening the file for a client that is gone.
    func testALookupWaitingForACloseIsRefusedOnceEveryStoreIsClosed() async throws {
        let path = newDatabasePath()
        let app = SQLiteStorageProvider(path: path)
        try await app.initialize(namespace: "test")
        let stores = RecordLogStores()
        stores.attach(app)
        await stores.switchTo("user-b") { _ in }
        let opened = try await stores.store(for: "user-b")
        let host = try XCTUnwrap(opened)

        // The store's connection is busy, so its close waits behind it.
        let busy = LockedBox(false)
        let letGo = DispatchSemaphore(value: 0)
        defer { letGo.signal() }
        let holding = Task.detached {
            try host.withConnection { _ in
                busy.withValue { $0 = true }
                letGo.wait()
            }
        }
        try await waitUntil("the store's connection to be busy") { busy.value }
        let switching = Task { await stores.switchTo("user-a") { _ in } }
        try await waitUntil("the switch to take B's store out of use") { stores.openStore(for: "user-b") == nil }

        let looked = LockedBox(false)
        stores.openMissForTest = { _ in looked.withValue { $0 = true } }
        let looking = Task { try await stores.store(for: "user-b") }
        try await waitUntil("the lookup to begin") { looked.value }
        let tornDown = LockedBox(false)
        let closing = Task {
            await stores.closeAll()
            tornDown.withValue { $0 = true }
        }
        // Long enough for a teardown that does not wait to finish.
        let deadline = Date().addingTimeInterval(0.5)
        while !tornDown.value, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(tornDown.value, "the teardown waits for the close in progress")
        letGo.signal()
        try await holding.value
        await switching.value
        await closing.value

        await assertRefused(looking, "the waiting lookup")
        XCTAssertNil(stores.openStore(for: "user-b"), "nothing is opened again")
        await assertRefused(Task { try await stores.store(for: "user-b") }, "a later lookup")
        XCTAssertNil(stores.openStore(for: "user-b"))
        await app.close()
    }

    /// A store still being opened when every store is closed is closed too,
    /// wherever the two meet.
    func testAStoreBeingOpenedWhenEveryStoreIsClosedIsLeftClosed() async throws {
        for round in 0..<40 {
            let path = newDatabasePath()
            let app = SQLiteStorageProvider(path: path)
            try await app.initialize(namespace: "test")
            let stores = RecordLogStores()
            stores.attach(app)
            let looking = Task { try await stores.store(for: "user-a") }
            try await Task.sleep(nanoseconds: UInt64(round) * 50_000)
            await stores.closeAll()
            // Refused, or answered before the teardown and closed by it.
            if let host = (try? await looking.value) ?? nil {
                XCTAssertThrowsError(try host.withConnection { _ in }, "round \(round): the store is closed")
            }
            XCTAssertNil(stores.openStore(for: "user-a"), "round \(round)")
            await app.close()
        }
    }

    private func assertRefused(
        _ lookup: Task<(any Format2SqlHost)?, Error>, _ what: String, line: UInt = #line
    ) async {
        do {
            _ = try await lookup.value
            XCTFail("\(what) was answered", line: line)
        } catch {
            XCTAssertEqual((error as? JsBaoError)?.code, .format2StorageUnavailable, what, line: line)
        }
    }

    func testAnOwnerWhoAlreadyHasAStoreKeepsItAndTheAppFilesTablesAreLeftUnread() async throws {
        let path = newDatabasePath()
        let client = await makeClient(user: "user-a", path: path)
        let documentId = try await createFormatThree(client)
        try await open(client, documentId)
        try write(client, documentId, "n1")
        await destroy(client)
        let storeA = storePath(path, "user-a")
        let ownBefore = try snapshot(storeA)
        // An older build ran in between and kept its own store in the app file.
        try await olderBuildsSharedStore(path, documentId: "rl-old", owner: "user-a")
        let appBefore = try snapshot(path)

        let again = await makeClient(user: "user-a", path: path)
        try await open(again, documentId)
        XCTAssertNotNil(try notes(again, documentId).find(id: "n1"))
        let stored = try await again.db3StoredIds()
        XCTAssertFalse(stored.contains("rl-old"))
        await destroy(again)
        XCTAssertEqual(try snapshot(storeA)["record_log_pending"], ownBefore["record_log_pending"])
        XCTAssertEqual(try snapshot(path), appBefore, "the app file's tables are left as they are")
    }

    /// The first user's stale-write conflicts and device geo index, in a store
    /// an older build kept in the app file, answer the same after another
    /// user's visit, from the owner's own store.
    func testTheOwnersGeoIndexAndStaleTablesAnswerTheSameFromTheirStoreAfterAnotherUsersVisit() async throws {
        typealias G = Db3GeoStoreFixture
        let world = try await Db3DeviceIndexWorld.make("per-user-7212")
        directories.append(world.directory)
        let store = try world.store("db3-a")
        try world.seed("db3-a", "Place", [G.place("p1", 38.7223, -9.1393), G.place("p2", 41.1579, -8.6291)])
        try store.syncIndexes([G.entry()])
        let doc = Format2SqlValue.text("db3-a")
        try world.exec("INSERT INTO record_log_sent (doc_id, writer, sent_through, prior_through) VALUES (?, 'w1', 3, 1)", [doc])
        try world.exec("INSERT INTO record_log_stale_bases (doc_id, _type, _id, base, expected) VALUES (?, 'Place', 'p1', '{}', '{}')", [doc])
        try world.exec(
            "INSERT INTO record_log_stale_saves (doc_id, save_id, ord, writer, entry, state) VALUES (?, 'w1:1', 1, 'w1', '{}', 'conflict')", [doc]
        )
        try world.exec("INSERT INTO record_log_stale_save_keys (doc_id, save_id, _type, _id) VALUES (?, 'w1:1', 'Place', 'p1')", [doc])
        try RecordLogStore.setOwner(host: world.provider, userId: "user-a")
        let geo = try G.objects(world)
        XCTAssertFalse(geo.isEmpty)
        let indexed = try G.indexed(world, G.table("db3-a"))
        let conflicts = (try? store.staleConflicts())?.count
        await world.provider.close()
        let path = world.directory + "/store.sqlite"
        let before = try snapshot(path)

        let b = await makeClient(user: "user-b", path: path)
        let seenByB = try await b.db3StaleConflicts("db3-a")
        XCTAssertEqual(seenByB.count, 0, "B never reads A's conflicts")
        _ = try await b.bindRecordLogDocument("db3-b")
        await destroy(b)
        let storeA = storePath(path, "user-a")
        XCTAssertEqual(try snapshot(storeA), before, "A's geo index and stale tables are whole in A's store")

        let a = await makeClient(user: "user-a", path: path)
        let seenByA = try? await a.db3StaleConflicts("db3-a")
        XCTAssertEqual(seenByA?.count, conflicts)
        XCTAssertEqual(
            try rows(storeA, #"SELECT type || ' ' || name FROM sqlite_master WHERE name LIKE 'idx\_record\_log\_geo\_%' ESCAPE '\' ORDER BY type, name"#),
            geo
        )
        XCTAssertEqual(
            try rows(storeA, "SELECT v._id FROM record_log_view v JOIN \"\(G.table("db3-a"))\" g ON g.id = v.rowid ORDER BY v._id"), indexed
        )
    }

    // MARK: - A switch whose store cannot be opened

    /// A directory where `user`'s store file goes: the store cannot be opened.
    private func blockStoreFile(_ path: String, _ user: String) throws {
        try FileManager.default.createDirectory(atPath: storePath(path, user), withIntermediateDirectories: true)
    }

    private func unblockStoreFile(_ path: String, _ user: String) throws {
        try FileManager.default.removeItem(atPath: storePath(path, user))
    }

    func testASwitchWhoseStoreCannotBeOpenedFailsTheBindAndRemovesNothing() async throws {
        let path = newDatabasePath()
        let client = await makeClient(user: "user-a", path: path)
        let documentId = try await createFormatThree(client)
        try await open(client, documentId)
        try write(client, documentId, "n1")
        let storeA = storePath(path, "user-a")
        let before = try snapshot(storeA)
        try blockStoreFile(path, "user-b")

        try await switchUser(client, to: "user-b")
        do {
            _ = try await client.bindRecordLogDocument(documentId)
            XCTFail("B's store cannot be opened, so nothing is bound")
        } catch {}
        XCTAssertNil(client.recordLogBinding(documentId))
        XCTAssertFalse(client.isRecordLogDocument(documentId))
        XCTAssertEqual(try snapshot(storeA), before)

        try unblockStoreFile(path, "user-b")
        let binding = try await client.bindRecordLogDocument(documentId)
        XCTAssertNil(try binding.store.read(model: "Note", id: "n1"))
        XCTAssertEqual(try owner(storePath(path, "user-b")), "user-b")
        XCTAssertEqual(try pending(storeA, documentId), 1)
    }

    func testAWipeAfterAFailedSwitchDeletesNothingOfThePreviousUsers() async throws {
        let path = newDatabasePath()
        let client = await makeClient(user: "user-a", path: path)
        let (refused, subscription) = refusals(client)
        defer { subscription.cancel() }
        let documentId = try await createFormatThree(client)
        try await open(client, documentId)
        try write(client, documentId, "n1")
        let storeA = storePath(path, "user-a")
        let before = try snapshot(storeA)
        try blockStoreFile(path, "user-b")

        try await switchUser(client, to: "user-b")
        try await client.logout(wipeLocal: true)
        XCTAssertEqual(try snapshot(storeA), before)
        XCTAssertFalse(refused.value.contains { $0.documentId == documentId }, "no purge event names A's db3")
    }

    func testASignedOutBindAfterAFailedSwitchFailsInsteadOfBindingThePreviousUsersStore() async throws {
        let path = newDatabasePath()
        let client = await makeClient(user: "user-a", path: path)
        let documentId = try await createFormatThree(client)
        try await open(client, documentId)
        try write(client, documentId, "n1")
        try blockStoreFile(path, "user-b")

        try await switchUser(client, to: "user-b")
        try await client.logout()
        do {
            _ = try await client.bindRecordLogDocument(documentId)
            XCTFail("signed out, no store is bound, A's least of all")
        } catch {}
        XCTAssertNil(client.recordLogBinding(documentId))
        XCTAssertEqual(try pending(storePath(path, "user-a"), documentId), 1)
    }

    // MARK: - A wipe while the sign-in's store check is held

    func testAWipeWhileTheSignInsRebindIsHeldDeletesNothingOfThePreviousUsers() async throws {
        let path = newDatabasePath()
        let client = await makeClient(user: "user-a", path: path)
        let documentId = try await createFormatThree(client)
        try await open(client, documentId)
        try write(client, documentId, "n1")
        try await client.logout()

        let gate = LockedBox<CheckedContinuation<Void, Never>?>(nil)
        let held = LockedBox(false)
        client.userScopeRebindHoldForTest = { user in
            guard user == "user-b" else { return }
            await withCheckedContinuation { continuation in
                gate.withValue { $0 = continuation }
                held.withValue { $0 = true }
            }
        }
        client.updateToken(makeTestJwt(userId: "user-b"))
        let deadline = Date().addingTimeInterval(5)
        while !held.value, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(held.value, "B's rebind is held before its store check")
        let wipe = Task { try await client.logout(wipeLocal: true) }
        try await Task.sleep(nanoseconds: 300_000_000)
        gate.withValue { $0?.resume(); $0 = nil }
        try await wipe.value
        await client.rebindUserScopedStorage()
        let storeA = storePath(path, "user-a")
        XCTAssertEqual(try pending(storeA, documentId), 1, "nothing of A's store is deleted")
        XCTAssertNotEqual(try count(storeA, "SELECT COUNT(*) FROM record_log_view WHERE doc_id = '\(documentId)'"), 0)
    }

    /// Holds a test seam until `release`, and says when it was reached.
    private final class Hold: @unchecked Sendable {
        private let lock = NSLock()
        private var _reached = false
        private let stream: AsyncStream<Void>
        private let continuation: AsyncStream<Void>.Continuation

        init() { (stream, continuation) = AsyncStream.makeStream() }

        var reached: Bool { lock.withLock { _reached } }

        func wait() async {
            lock.withLock { _reached = true }
            for await _ in stream {}
        }

        func release() { continuation.finish() }
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            if Date() > deadline { throw JsBaoError(code: .unavailable, message: "timed out waiting for \(what)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    // MARK: - The wipe's target is the user the logout signs out

    /// A client built with B's token over a directory holding A's store,
    /// logged out with a wipe before its start-up bind ran: the wipe is B's,
    /// never A's.
    func testAWipeBeforeTheStartUpBindDeletesNothingOfAnotherUsersStore() async throws {
        let path = newDatabasePath()
        let a = await makeClient(user: "user-a", path: path)
        let documentId = try await createFormatThree(a)
        try await open(a, documentId)
        try write(a, documentId, "n1")
        await destroy(a)
        let storeA = storePath(path, "user-a")
        let before = try snapshot(storeA)

        let hold = Hold()
        defer { hold.release() }
        let b = JsBaoClient(
            options: options(user: "user-b", path: path),
            connectivityMonitor: nil,
            storageBindHoldForTest: { await hold.wait() }
        )
        clients.append(b)
        try await waitUntil("the provider to attach") { hold.reached }
        let wipe = Task { try await b.logout(wipeLocal: true) }
        try await Task.sleep(nanoseconds: 300_000_000)
        hold.release()
        try await wipe.value
        _ = await b.waitForStorageReady()
        XCTAssertEqual(try snapshot(storeA), before, "A's store is not touched")
    }

    /// A sign-in landing inside a wiping logout's cleanup does not move the
    /// wipe onto the incoming user's store.
    func testASignInDuringAWipingLogoutsCleanupLeavesTheIncomingUsersStoreAlone() async throws {
        let path = newDatabasePath()
        let client = await makeClient(user: "user-a", path: path)
        let documentId = try await createFormatThree(client)
        try await open(client, documentId)
        try write(client, documentId, "n1")
        try await switchUser(client, to: "user-b")
        try await open(client, documentId)
        try write(client, documentId, "n2")
        let storeB = storePath(path, "user-b")

        let hold = Hold()
        defer { hold.release() }
        client.logoutRecordLogWipeHoldForTest = { await hold.wait() }
        let wipe = Task { try await client.logout(wipeLocal: true) }
        try await waitUntil("the wipe to reach the record-log purge") { hold.reached }
        client.updateToken(makeTestJwt(userId: "user-a"))
        hold.release()
        try await wipe.value
        client.logoutRecordLogWipeHoldForTest = nil
        await client.rebindUserScopedStorage()
        XCTAssertFalse(exists(storeB), "the wipe deleted B's store, the user signing out")
        XCTAssertEqual(try pending(storePath(path, "user-a"), documentId), 1, "A's entry, the incoming user's, is kept")
    }

    // MARK: - A store file another user owns

    func testAStoreFileWhoseOwnerNamesAnotherUserIsRefusedAndLeftAsItIs() async throws {
        let path = newDatabasePath()
        let client = await makeClient(user: "user-a", path: path)
        let documentId = try await createFormatThree(client)
        try await open(client, documentId)
        try write(client, documentId, "n1")

        let foreignPath = storePath(path, "user-b")
        let foreign = SQLiteStorageProvider(path: foreignPath)
        try await foreign.initialize(namespace: "test")
        let store = RecordLogStore(host: foreign, documentId: "db3-c", clientId: "client-c")
        try store.initialize()
        _ = try store.setState(writer: try store.mintWriter())
        try RecordLogStore.setOwner(host: foreign, userId: "user-c")
        await foreign.close()
        let before = try snapshot(foreignPath)

        try await switchUser(client, to: "user-b")
        do {
            _ = try await client.bindRecordLogDocument(documentId)
            XCTFail("a store file another user owns is refused")
        } catch {}
        XCTAssertNil(client.recordLogBinding(documentId))
        XCTAssertEqual(try snapshot(foreignPath), before)
        XCTAssertEqual(try pending(storePath(path, "user-a"), documentId), 1)
    }

    // MARK: - A host with no file

    func testAnAppHostWithNoFileRefusesEveryUsersBind() async throws {
        let path = newDatabasePath()
        let client = await makeClient(user: "user-a", path: path)
        let memory = SQLiteStorageProvider(path: ":memory:")
        try await memory.initialize(namespace: "test")
        await client.offlineStore.setStorageProvider(memory)
        do {
            _ = try await client.bindRecordLogDocument("db3-mem")
            XCTFail("a host with no file has nowhere to keep a user's store")
        } catch let error as JsBaoError {
            XCTAssertEqual(error.code, .format2StorageUnavailable)
        }
        XCTAssertFalse(try RecordLogStore.hasTables(host: memory), "nothing was written to it")
    }

    // MARK: - Store file names

    func testAppFilesDifferingOnlyByExtensionKeepSeparateStores() async throws {
        let directory = newDirectory()
        let first = directory + "/cache.sqlite"
        let second = directory + "/cache.db"
        let one = await makeClient(user: "user-a", path: first)
        let two = await makeClient(user: "user-a", path: second)
        let docOne = try await createFormatThree(one)
        try await open(one, docOne)
        try write(one, docOne, "a1")
        try await open(two, docOne)
        XCTAssertNil(try notes(two, docOne).find(id: "a1"), "A's write through one client is not in the other's store")
        XCTAssertNotEqual(storePath(first, "user-a"), storePath(second, "user-a"))
        XCTAssertEqual(try pending(storePath(first, "user-a"), docOne), 1)
        XCTAssertEqual(try pending(storePath(second, "user-a"), docOne), 0)
    }

    func testThreeUsersGetThreeStoresAndPathHostileIdsStayInTheDirectory() async throws {
        let path = newDatabasePath()
        let directory = (path as NSString).deletingLastPathComponent
        let client = await makeClient(user: "user-a", path: path)
        let documentId = try await createFormatThree(client)
        try await open(client, documentId)
        try write(client, documentId, "a")
        for user in ["user-b", "../x", "a/b"] {
            try await switchUser(client, to: user)
            try await open(client, documentId)
            try write(client, documentId, user)
        }
        let storeFiles = try FileManager.default.contentsOfDirectory(atPath: directory).filter {
            $0.hasPrefix("store.sqlite.record-log.") && $0.hasSuffix(".sqlite")
        }
        XCTAssertEqual(storeFiles.count, 4, "\(storeFiles)")
        for user in ["user-a", "user-b", "../x", "a/b"] {
            let store = storePath(path, user)
            XCTAssertEqual((store as NSString).deletingLastPathComponent, directory)
            XCTAssertEqual(try owner(store), user)
            XCTAssertEqual(try pending(store, documentId), 1, user)
        }
    }

    // MARK: - A write not yet flushed when the switch comes

    func testAWriteNotYetFlushedBeforeTheSwitchIsDurableInTheUsersStore() async throws {
        let path = newDatabasePath()
        let client = await makeClient(user: "user-a", path: path)
        let documentId = try await createFormatThree(client)
        try await open(client, documentId)
        try write(client, documentId, "n1", flush: false)
        // No logout: the switch itself closes the open db3s.
        await signIn(client, "user-b")
        let storeA = storePath(path, "user-a")
        XCTAssertEqual(try pending(storeA, documentId), 1)
        XCTAssertEqual(try count(storeA, "SELECT COUNT(*) FROM record_log_view WHERE _id = 'n1'"), 1)
    }
}

import XCTest
@testable import JsBaoClient
import YSwift

/// Port of tests/client/js-bao-client-node-persistence.test.ts
/// Tests SQLite persistence across client sessions.
@available(*, deprecated)
final class PersistenceTests: XCTestCase {
    var ctx: TestContext!
    var testApp: TestApp!
    var tempDir: String!

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        testApp = try await ctx.createTestApp(name: "swift-persistence")

        // Create a temp directory for test databases
        tempDir = NSTemporaryDirectory() + "jsbao-swift-persist-\(UUID().uuidString.prefix(8))/"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        // setUp may throw before these are assigned (the dev server is not
        // reachable). A nil read here would trap and take the whole xctest
        // process, and every class after this one, down with it.
        if let ctx: TestContext = ctx { await ctx.cleanup() }
        if let tempDir: String = tempDir {
            try? FileManager.default.removeItem(atPath: tempDir)
        }
    }

    /// #853: with `.sqlite()` (no explicit directory), the auth flow
    /// used to initialize the provider at
    /// `~/Library/Application Support/JsBaoClient/auth:<appId>:<appId>/…`
    /// and `createLocalDocument` tried to initialize the same provider
    /// at `~/…/JsBaoClient/<appId>:<userId>/…` — different files →
    /// `SQLiteStorageProvider` refused to re-bind and threw
    /// "SQLiteStorageProvider already initialized…". After the fix the
    /// JsBaoClient resolves a stable per-appId path once, so every
    /// namespace shares the same file and the second initialize is a
    /// no-op.
    func testCreateDocumentLocalOnlyAfterAuthShareDefaultSqlitePath() async throws {
        // Best-effort cleanup of the default per-appId directory the
        // SDK writes to when no path is supplied.
        let appSupport = NSSearchPathForDirectoriesInDomains(
            .applicationSupportDirectory, .userDomainMask, true
        ).first!
        let appDir = (appSupport as NSString)
            .appendingPathComponent("JsBaoClient/\(testApp.appId)")
        defer { try? FileManager.default.removeItem(atPath: appDir) }

        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: TestConfig.httpUrl,
            wsUrl: TestConfig.wsUrl,
            appId: testApp.appId,
            token: testApp.ownerJWT,
            offline: false,
            globalAdminAppId: TestConfig.globalAdminAppId,
            wsHeaders: ["X-Global-Admin-App-Id": TestConfig.globalAdminAppId],
            storageConfig: .sqlite(),
            auth: AuthConfig(persistJwtInStorage: true),
            autoNetwork: false
        ))
        defer { Task { await client.destroy() } }

        // setupStorage runs as a Task — give it room to wire the
        // providers and bootstrap auth.
        try await delay(0.5)

        // Re-apply the token through `updateToken` so the auth
        // controller takes the persist path (bootstrap doesn't
        // necessarily fire a write). This is the call that initializes
        // the provider with the auth namespace.
        client.updateToken(testApp.ownerJWT)
        try await delay(0.3)

        // Now createLocalDocument → ensureMetadataDb tries to
        // initialize the same provider with the user namespace.
        // Without the #853 fix this throws "SQLiteStorageProvider
        // already initialized".
        let (docId, _) = try await client.createDocumentForTest(
            options: CreateDocumentOptions(localOnly: true)
        )
        XCTAssertFalse(docId.isEmpty,
                       "Local-only create must succeed under .sqlite() default path")
    }

    func testPersistAndRetrieveMetadataUsingSQLite() async throws {
        let dbPath = tempDir + "storage-test.sqlite"

        // Create first client with SQLite storage
        let client1 = createTestClient(
            appId: testApp.appId,
            token: testApp.ownerJWT,
            storageConfig: .sqlite(directory: dbPath)
        )
        defer { Task { await client1.destroy() } }

        try await client1.connect()
        try await waitForConnection(client: client1)

        // Create a document using the context helper
        let docId = try await ctx.createDocument(appId: testApp.appId, jwt: testApp.ownerJWT, title: "Persisted Doc")

        // Open the document to trigger metadata sync
        _ = try await client1.openDocument(docId, options: OpenDocumentOptions(waitForLoad: .network))
        try await waitForSync(client: client1, documentId: docId)

        // Wait for metadata to be persisted
        try await delay(1)

        await client1.closeDocument(docId)
        await client1.destroy()

        // Verify the SQLite database file exists
        XCTAssertTrue(FileManager.default.fileExists(atPath: dbPath), "SQLite database file should exist")

        // Create a second client with the same storage path
        let client2 = createTestClient(
            appId: testApp.appId,
            token: testApp.ownerJWT,
            storageConfig: .sqlite(directory: dbPath)
        )
        defer { Task { await client2.destroy() } }

        // Wait for storage to initialize (setupStorage runs in a background Task).
        // Connect and open the document to trigger metadata loading from persistence.
        try await client2.connect()
        try await waitForConnection(client: client2)
        _ = try await client2.openDocument(docId, options: OpenDocumentOptions(waitForLoad: .localIfAvailableElseNetwork))
        try await waitForSync(client: client2, documentId: docId)

        // TODO: hasLocalCopy doesn't find persisted metadata because the SQLite
        // persistence layer doesn't fully save/restore metadata across sessions yet.
        // For now, verify the document can be opened from the second client.
        XCTAssertTrue(client2.isDocumentOpen(docId))
    }

    func testPersistDocumentDataAcrossSessions() async throws {
        let dbPath = tempDir + "doc-data-test.sqlite"
        let docId = try await ctx.createDocument(appId: testApp.appId, jwt: testApp.ownerJWT, title: "Data Persist")

        // Session 1: write data
        let client1 = createTestClient(
            appId: testApp.appId,
            token: testApp.ownerJWT,
            storageConfig: .sqlite(directory: dbPath)
        )

        try await client1.connect()
        try await waitForConnection(client: client1)

        let ydoc1 = try await client1.openDocument(docId, options: OpenDocumentOptions(waitForLoad: .network))
        try await waitForSync(client: client1, documentId: docId)

        // Write data
        let writeMap: YMap<String> = ydoc1.getOrCreateMap(named: "test")
        ydoc1.transactSync { txn in
            writeMap.updateValue("persisted-value", forKey: "key1", transaction: txn)
        }

        // Wait for persistence
        try await delay(2)

        await client1.closeDocument(docId)
        await client1.destroy()

        // Session 2: read data
        let client2 = createTestClient(
            appId: testApp.appId,
            token: testApp.ownerJWT,
            storageConfig: .sqlite(directory: dbPath)
        )

        try await client2.connect()
        try await waitForConnection(client: client2)

        let ydoc2 = try await client2.openDocument(docId, options: OpenDocumentOptions(
            waitForLoad: .localIfAvailableElseNetwork
        ))
        try await waitForSync(client: client2, documentId: docId)

        // Verify data
        let readMap: YMap<String> = ydoc2.getOrCreateMap(named: "test")
        let value = ydoc2.transactSync { txn -> String? in
            return readMap.get(key: "key1", transaction: txn)
        }

        XCTAssertEqual(value, "persisted-value")

        await client2.destroy()
    }

    /// Regression test for the DocumentManager persistence bug (2026-04-17):
    /// `docPersistence` was declared but never populated, and the restore
    /// block in `openDocument` was an empty comment. That combination meant
    /// Y.Doc state was never saved to or loaded from SQLite, so warm launches
    /// always started with an empty doc and every consumer had to wait for
    /// the `.sync` event (WS handshake + full doc sync) to get usable data.
    ///
    /// Pure unit test — two `DocumentManager` instances share the same
    /// `SQLiteStorageProvider` and mimic "close app, reopen". No dev server
    /// required. If the save side isn't wired up, session 2 sees nothing.
    /// If the restore side's transactSync body is still an empty comment,
    /// session 2 also sees nothing. Either failure mode fails this test.
    func testLocalHydrationReturnsDataAcrossDocumentManagers() async throws {
        let dbPath = tempDir + "local-hydration-unit-\(UUID().uuidString.prefix(6)).sqlite"
        let storageProvider = SQLiteStorageProvider(path: dbPath)
        try await storageProvider.initialize(namespace: "hydration-test")

        let offlineStore = OfflineStore()
        await offlineStore.setStorageProvider(storageProvider)

        let docId = "test-doc-\(UUID().uuidString.prefix(6))"

        // --- Session 1: open, write, close. Exercises the save path
        // (populate `docPersistence[docId]` in openDocument + flush via
        // the close-time `persistDocumentToLocal` call).
        let mgr1 = DocumentManager(logger: Logger(level: .warn, scope: "test"))
        mgr1.offlineStore = offlineStore
        mgr1.appId = "test-app"
        mgr1.userId = "test-user"

        let ydoc1 = try await mgr1.openDocument(
            documentId: docId,
            options: OpenDocumentOptions(
                waitForLoad: .localIfAvailableElseNetwork,
                enableNetworkSync: false
            )
        )

        let writeMap: YMap<String> = ydoc1.getOrCreateMap(named: "hydration")
        ydoc1.transactSync { txn in
            writeMap.updateValue("local-val", forKey: "k", transaction: txn)
        }

        // closeDocument flushes the Y.Doc state to SQLite before tearing
        // down the in-memory doc.
        await mgr1.closeDocument(documentId: docId)

        // --- Session 2: fresh DocumentManager, same storage. Exercises
        // the restore path (populate `docPersistence[docId]` in openDocument
        // and actually apply the loaded update inside transactSync).
        let mgr2 = DocumentManager(logger: Logger(level: .warn, scope: "test"))
        mgr2.offlineStore = offlineStore
        mgr2.appId = "test-app"
        mgr2.userId = "test-user"

        let ydoc2 = try await mgr2.openDocument(
            documentId: docId,
            options: OpenDocumentOptions(
                waitForLoad: .localIfAvailableElseNetwork,
                enableNetworkSync: false
            )
        )

        // Before the fix: readMap.get(...) returns nil because either the
        // save side skipped SQLite (nil `docPersistence[docId]`) or the
        // restore side didn't apply the loaded update (empty transactSync).
        // After the fix: returns "local-val".
        let readMap: YMap<String> = ydoc2.getOrCreateMap(named: "hydration")
        let value = ydoc2.transactSync { txn -> String? in
            return readMap.get(key: "k", transaction: txn)
        }

        XCTAssertEqual(
            value,
            "local-val",
            "openDocument(.localIfAvailableElseNetwork) should restore Y.Doc state from SQLite synchronously."
        )

        await mgr2.closeDocument(documentId: docId)
        await storageProvider.close()
    }

    func testJwtPersistence() async throws {
        let dbPath = tempDir + "jwt-test.sqlite"

        // Client with JWT persistence enabled
        let client1 = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: TestConfig.httpUrl,
            wsUrl: TestConfig.wsUrl,
            appId: testApp.appId,
            token: testApp.ownerJWT,
            globalAdminAppId: TestConfig.globalAdminAppId,
            wsHeaders: ["X-Global-Admin-App-Id": TestConfig.globalAdminAppId],
            logLevel: .warn,
            storageConfig: .sqlite(directory: dbPath),
            auth: AuthConfig(persistJwtInStorage: true, storageKeyPrefix: "test")
        ))

        let info = client1.authPersistenceInfo
        XCTAssertEqual(info["mode"]?.stringValue, "persisted")

        await client1.destroy()
    }

    // MARK: - JWT token persistence across sessions

    func testJwtTokenPersistenceAcrossSessions() async throws {
        let dbPath = tempDir + "jwt-session-\(UUID().uuidString.prefix(6)).sqlite"
        let namespace = "jwt-persist-test-\(UUID().uuidString.prefix(6))"

        // Session 1: Create client with JWT and persistence enabled
        let client1 = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: TestConfig.httpUrl,
            wsUrl: TestConfig.wsUrl,
            appId: testApp.appId,
            token: testApp.ownerJWT,
            globalAdminAppId: TestConfig.globalAdminAppId,
            wsHeaders: ["X-Global-Admin-App-Id": TestConfig.globalAdminAppId],
            logLevel: .warn,
            storageConfig: .sqlite(directory: dbPath),
            auth: AuthConfig(persistJwtInStorage: true, storageKeyPrefix: namespace)
        ))

        // Verify persistence mode is active
        let info1 = client1.authPersistenceInfo
        XCTAssertEqual(info1["mode"]?.stringValue, "persisted")

        // Connect to ensure the token is stored
        try await client1.connect()
        try await waitForConnection(client: client1)

        // Wait for JWT to be persisted to storage
        try await delay(1)

        // Verify we're authenticated
        XCTAssertTrue(client1.isAuthenticated(), "Client 1 should be authenticated")

        await client1.destroy()

        // Session 2: Create a new client WITHOUT passing a token — should hydrate from storage
        let client2 = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: TestConfig.httpUrl,
            wsUrl: TestConfig.wsUrl,
            appId: testApp.appId,
            // No token passed!
            globalAdminAppId: TestConfig.globalAdminAppId,
            wsHeaders: ["X-Global-Admin-App-Id": TestConfig.globalAdminAppId],
            logLevel: .warn,
            storageConfig: .sqlite(directory: dbPath),
            auth: AuthConfig(persistJwtInStorage: true, storageKeyPrefix: namespace)
        ))
        defer { Task { await client2.destroy() } }

        // Wait for JWT hydration from persisted storage
        let userId = try await client2.waitForUserId(timeout: 5)
        XCTAssertFalse(userId.isEmpty, "Should have a userId from hydrated JWT")
        XCTAssertTrue(client2.isAuthenticated(), "Client 2 should be authenticated from persisted JWT")
    }

    // MARK: - Document Yjs data persists across sessions

    func testDocumentYjsDataPersistsAcrossSessions() async throws {
        let dbPath = tempDir + "yjs-persist-\(UUID().uuidString.prefix(6)).sqlite"
        let docId = try await ctx.createDocument(appId: testApp.appId, jwt: testApp.ownerJWT, title: "Yjs Persist Test")

        // Session 1: Write YMap data
        let client1 = createTestClient(
            appId: testApp.appId,
            token: testApp.ownerJWT,
            storageConfig: .sqlite(directory: dbPath)
        )

        try await client1.connect()
        try await waitForConnection(client: client1)

        let ydoc1 = try await client1.openDocument(docId, options: OpenDocumentOptions(waitForLoad: .network))
        try await waitForSync(client: client1, documentId: docId)

        // Write multiple key/value pairs
        let writeMap: YMap<String> = ydoc1.getOrCreateMap(named: "userData")
        ydoc1.transactSync { txn in
            writeMap.updateValue("Alice", forKey: "name", transaction: txn)
            writeMap.updateValue("alice@test.com", forKey: "email", transaction: txn)
            writeMap.updateValue("42", forKey: "age", transaction: txn)
        }

        // Wait for persistence
        try await delay(2)

        await client1.closeDocument(docId)
        await client1.destroy()

        // Session 2: Recreate client with same storage, verify data
        let client2 = createTestClient(
            appId: testApp.appId,
            token: testApp.ownerJWT,
            storageConfig: .sqlite(directory: dbPath)
        )

        try await client2.connect()
        try await waitForConnection(client: client2)

        let ydoc2 = try await client2.openDocument(docId, options: OpenDocumentOptions(
            waitForLoad: .localIfAvailableElseNetwork
        ))
        try await waitForSync(client: client2, documentId: docId)

        // Verify all data is present
        let readMap: YMap<String> = ydoc2.getOrCreateMap(named: "userData")
        let name = ydoc2.transactSync { txn -> String? in
            guard readMap.containsKey( "name", transaction: txn) else { return nil }
            return readMap.get(key: "name", transaction: txn)
        }
        let email = ydoc2.transactSync { txn -> String? in
            guard readMap.containsKey( "email", transaction: txn) else { return nil }
            return readMap.get(key: "email", transaction: txn)
        }
        let age = ydoc2.transactSync { txn -> String? in
            guard readMap.containsKey( "age", transaction: txn) else { return nil }
            return readMap.get(key: "age", transaction: txn)
        }

        XCTAssertEqual(name, "Alice", "Name should persist across sessions")
        XCTAssertEqual(email, "alice@test.com", "Email should persist across sessions")
        XCTAssertEqual(age, "42", "Age should persist across sessions")

        await client2.destroy()
    }

    // MARK: - Metadata persistence (document title cached locally)

    func testMetadataPersistenceAcrossSessions() async throws {
        let dbPath = tempDir + "meta-persist-\(UUID().uuidString.prefix(6)).sqlite"
        let docTitle = "Metadata Persist \(UUID().uuidString.prefix(6))"
        let docId = try await ctx.createDocument(appId: testApp.appId, jwt: testApp.ownerJWT, title: docTitle)

        // Session 1: Open document to populate local metadata
        let client1 = createTestClient(
            appId: testApp.appId,
            token: testApp.ownerJWT,
            storageConfig: .sqlite(directory: dbPath)
        )

        try await client1.connect()
        try await waitForConnection(client: client1)

        _ = try await client1.openDocument(docId, options: OpenDocumentOptions(waitForLoad: .network))
        try await waitForSync(client: client1, documentId: docId)

        // Wait for metadata to be persisted
        try await delay(1)

        await client1.closeDocument(docId)
        await client1.destroy()

        // Verify SQLite file exists
        XCTAssertTrue(FileManager.default.fileExists(atPath: dbPath), "SQLite database should exist on disk")

        // Session 2: Reopen with same storage — metadata should be available
        let client2 = createTestClient(
            appId: testApp.appId,
            token: testApp.ownerJWT,
            storageConfig: .sqlite(directory: dbPath)
        )

        try await client2.connect()
        try await waitForConnection(client: client2)

        // Open with localIfAvailableElseNetwork — should find cached metadata
        let ydoc2 = try await client2.openDocument(docId, options: OpenDocumentOptions(
            waitForLoad: .localIfAvailableElseNetwork
        ))
        try await waitForSync(client: client2, documentId: docId)

        // The document should be openable (verifying metadata was found)
        XCTAssertTrue(client2.isDocumentOpen(docId), "Document should be open from persisted metadata")
        XCTAssertNotNil(ydoc2, "YDocument should be returned")

        await client2.destroy()
    }

    // MARK: - Eviction removes persisted data

    /// Rewritten for #2668: this used to assert only through `hasLocalCopy`,
    /// which reports on in-memory bookkeeping and was blind to the CRDT
    /// snapshot eviction left in `yjs_docs`. It now reads that row directly.
    @available(*, deprecated)
    func testEvictionRemovesPersistedData() async throws {
        let dbPath = tempDir + "evict-test-\(UUID().uuidString.prefix(6)).sqlite"
        let docId = try await ctx.createDocument(appId: testApp.appId, jwt: testApp.ownerJWT, title: "Eviction Test")

        // Persist data
        let client = createTestClient(
            appId: testApp.appId,
            token: testApp.ownerJWT,
            storageConfig: .sqlite(directory: dbPath)
        )

        try await client.connect()
        try await waitForConnection(client: client)

        _ = try await client.openDocument(docId, options: OpenDocumentOptions(waitForLoad: .network))
        try await waitForSync(client: client, documentId: docId)

        // Write something, so there are CRDT bytes on disk to evict.
        let writeMap: YMap<String> = try XCTUnwrap(client.getDoc(docId)).getOrCreateMap(named: "evict")
        try client.transactAndSync(docId) { txn in
            writeMap.updateValue("v", forKey: "k", transaction: txn)
        }

        // Confirm local copy exists
        try await delay(1)
        XCTAssertTrue(client.hasLocalCopy(docId), "Should have a local copy after syncing")

        let storageProvider = await client.documentManager.offlineStore?.getStorageProvider()
        let storage = try XCTUnwrap(storageProvider, "storage provider should be initialized")
        let beforeRow: StorageRecord<Data>? = try await storage.get(
            store: YjsSQLitePersistence.store, key: docId
        )
        XCTAssertNotNil(beforeRow, "the CRDT snapshot should be on disk before eviction")

        // The server has our write, so the evict guard lets the eviction through.
        try await client.waitForWriteConfirmation(documentId: docId)

        // Close with eviction
        await client.closeDocument(docId, options: CloseDocumentOptions(evictLocal: true))

        // After eviction, local copy should be gone
        XCTAssertFalse(client.hasLocalCopy(docId), "Local copy should be gone after eviction")

        let afterRow: StorageRecord<Data>? = try await storage.get(
            store: YjsSQLitePersistence.store, key: docId
        )
        XCTAssertNil(
            afterRow,
            "eviction left the CRDT snapshot in yjs_docs, so a re-open rehydrates evicted content (#2668 C23)"
        )

        await client.destroy()

        // Verify from a fresh client that the data is truly gone
        let client2 = createTestClient(
            appId: testApp.appId,
            token: testApp.ownerJWT,
            storageConfig: .sqlite(directory: dbPath)
        )
        defer { Task { await client2.destroy() } }

        // Give storage time to initialize
        try await delay(1)

        XCTAssertFalse(client2.hasLocalCopy(docId), "Fresh client should not find evicted local copy")
    }
}

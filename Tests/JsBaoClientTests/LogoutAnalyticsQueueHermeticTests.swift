import XCTest
@testable import JsBaoClient

/// #6597 — a logout leaves the analytics buffer empty, and nothing the
/// signed-out user logged is sent or persisted under the next user.
///
/// Each event the signed-out user logged is sent under their session,
/// persisted under their own key, or dropped. The client-level tests run with
/// no server, so the events cannot be sent and are persisted; the queue-level
/// tests drive the send through a stubbed transport.
final class LogoutAnalyticsQueueHermeticTests: XCTestCase {

    private static let appId = "logout-analytics-6597"
    private var directories: [String] = []
    private var clients: [JsBaoClient] = []

    override func tearDown() async throws {
        for client in clients { await client.destroy() }
        clients = []
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        try await super.tearDown()
    }

    /// A client signed in as `user-a` over its own SQLite store, networking stopped.
    private func offlineClient() async throws -> JsBaoClient {
        let directory = NSTemporaryDirectory() + "/logout-analytics-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: "http://127.0.0.1:1",
            wsUrl: "ws://127.0.0.1:1",
            appId: Self.appId,
            token: makeTestJwt(userId: "user-a"),
            logLevel: .none,
            storageConfig: .sqlite(directory: directory + "/store.sqlite"),
            autoNetwork: false
        ))
        clients.append(client)
        _ = await client.waitForStorageReady()
        await client.goOffline()
        return client
    }

    private func signIn(_ client: JsBaoClient, as userId: String) async {
        client.updateToken(makeTestJwt(userId: userId))
        await client.rebindUserScopedStorage()
    }

    private static func actions(_ events: [[String: JSONValue]]) -> [String] {
        events.compactMap { $0["action"]?.stringValue }.filter { $0.hasPrefix("test_") }
    }

    private func stored(_ client: JsBaoClient, _ userId: String) async throws -> [String] {
        Self.actions(try await client.offlineStore.loadAnalyticsQueue(appId: Self.appId, userId: userId))
    }

    // MARK: - The buffer is empty when the logout returns

    func testALogoutEmptiesTheBufferAndKeepsTheUnsentEventsUnderTheSignedOutUser() async throws {
        let client = try await offlineClient()
        await client.analytics.logEventAsync(AnalyticsEventInput(action: "test_a1"))
        await client.analytics.logEventAsync(AnalyticsEventInput(action: "test_a2"))
        let before = await client.analyticsQueue.bufferedEvents
        XCTAssertEqual(Self.actions(before), ["test_a1", "test_a2"], "precondition")

        try await client.logout()

        let after = await client.analyticsQueue.bufferedEvents
        XCTAssertEqual(after.count, 0, "the buffer is empty when the logout returns")
        let storedA = try await stored(client, "user-a")
        XCTAssertEqual(storedA, ["test_a1", "test_a2"], "the unsent events are kept under user-a")
        let storedB = try await stored(client, "user-b")
        XCTAssertEqual(storedB, [], "nothing of user-a's is stored for user-b")
    }

    func testAWipingLogoutEmptiesTheBufferAndStoresNothingForTheNextUser() async throws {
        let client = try await offlineClient()
        await client.analytics.logEventAsync(AnalyticsEventInput(action: "test_a1"))

        try await client.logout(wipeLocal: true)

        let after = await client.analyticsQueue.bufferedEvents
        XCTAssertEqual(after.count, 0, "the buffer is empty when the logout returns")
        let storedB = try await stored(client, "user-b")
        XCTAssertEqual(storedB, [], "nothing of user-a's is stored for user-b")
        let storedA = try await stored(client, "user-a")
        XCTAssertEqual(storedA, [], "a wiping logout leaves none of user-a's unsent events stored")
    }

    // MARK: - Another user's token without a logout

    func testAnotherUsersTokenWithoutALogoutDropsThePreviousUsersBufferedEvents() async throws {
        let client = try await offlineClient()
        await client.analytics.logEventAsync(AnalyticsEventInput(action: "test_a1"))
        let before = await client.analyticsQueue.bufferedEvents
        XCTAssertEqual(Self.actions(before), ["test_a1"], "precondition")

        await signIn(client, as: "user-b")

        let buffered = await client.analyticsQueue.bufferedEvents
        XCTAssertEqual(Self.actions(buffered), [], "user-a's event is not in user-b's buffer")
        await client.analytics.logEventAsync(AnalyticsEventInput(action: "test_b1"))
        // What a failed send persists.
        await client.analyticsQueue.persistBuffer()
        let storedB = try await stored(client, "user-b")
        XCTAssertEqual(storedB, ["test_b1"], "user-a's event is not in user-b's stored row")
    }

    func testAClearedTokenThenAnotherUsersSignInDropsThePreviousUsersBufferedEvents() async throws {
        let client = try await offlineClient()
        await client.analytics.logEventAsync(AnalyticsEventInput(action: "test_a1"))

        client.updateToken(nil)
        await client.rebindUserScopedStorage()
        await signIn(client, as: "user-b")

        let buffered = await client.analyticsQueue.bufferedEvents
        XCTAssertEqual(Self.actions(buffered), [], "user-a's event is not in user-b's buffer")
        await client.analytics.logEventAsync(AnalyticsEventInput(action: "test_b1"))
        await client.analyticsQueue.persistBuffer()
        let storedB = try await stored(client, "user-b")
        XCTAssertEqual(storedB, ["test_b1"], "user-a's event is not in user-b's stored row")
    }

    // MARK: - Nothing of the signed-out user's goes out under the next one

    func testTheNextUserNeitherSendsNorPersistsTheSignedOutUsersEvents() async throws {
        let client = try await offlineClient()
        await client.analytics.logEventAsync(AnalyticsEventInput(action: "test_a1"))
        try await client.logout()

        await signIn(client, as: "user-b")
        await client.analytics.logEventAsync(AnalyticsEventInput(action: "test_b1"))
        // What a failed send persists, and what the next launch restores.
        await client.analyticsQueue.persistBuffer()
        await client.analyticsQueue.restoreBuffer()

        let buffered = await client.analyticsQueue.bufferedEvents
        XCTAssertFalse(Self.actions(buffered).contains("test_a1"), "user-a's event is not in user-b's buffer")
        let storedB = try await stored(client, "user-b")
        XCTAssertEqual(storedB, ["test_b1"], "only user-b's event is stored for user-b")
        let storedA = try await stored(client, "user-a")
        XCTAssertEqual(storedA, ["test_a1"], "user-a's event stays under user-a")
    }

    // MARK: - The next session of the same user gets their kept events back

    func testASignInAfterALogoutRestoresTheEventsKeptForThatUser() async throws {
        let client = try await offlineClient()
        await client.analytics.logEventAsync(AnalyticsEventInput(action: "test_a1"))
        try await client.logout()

        await signIn(client, as: "user-a")
        let buffered = await client.analyticsQueue.bufferedEvents
        XCTAssertEqual(Self.actions(buffered), ["test_a1"], "user-a's kept event is back in their session")

        await client.analytics.logEventAsync(AnalyticsEventInput(action: "test_a2"))
        try await client.logout()
        let storedA = try await stored(client, "user-a")
        XCTAssertEqual(storedA, ["test_a1", "test_a2"], "the second logout keeps both, not just its own")
    }

    func testEachUserGetsOnlyTheirOwnKeptEventsAcrossAThenBThenA() async throws {
        let client = try await offlineClient()
        await client.analytics.logEventAsync(AnalyticsEventInput(action: "test_a1"))
        try await client.logout()

        await signIn(client, as: "user-b")
        let bufferedB = await client.analyticsQueue.bufferedEvents
        XCTAssertEqual(Self.actions(bufferedB), [], "nothing of user-a's in user-b's session")
        await client.analytics.logEventAsync(AnalyticsEventInput(action: "test_b1"))
        try await client.logout()

        await signIn(client, as: "user-a")
        let bufferedA = await client.analyticsQueue.bufferedEvents
        XCTAssertEqual(Self.actions(bufferedA), ["test_a1"], "user-a's kept event, and only theirs")
        let storedB = try await stored(client, "user-b")
        XCTAssertEqual(storedB, ["test_b1"], "user-b's kept event stays under user-b")
    }

    func testAPersistBeforeTheSignInRestoreDoesNotWriteOverTheKeptEvents() async throws {
        let store = OfflineStore()
        await store.setStorageProvider(MemoryStorageProvider())
        try await store.persistAnalyticsQueue(
            appId: "app", userId: "user-a",
            events: [["action": .string("test_kept"), "user_ulid": .string("user-a")]]
        )
        let queue = AnalyticsQueue(
            logger: Logger(level: .none, scope: "logout-restore"),
            appId: "app",
            offlineStore: store,
            getUserId: { "user-a" }
        )
        await queue.logEvent(AnalyticsEventInput(action: "test_new"))

        // What a failed send does, before anything restored this session.
        await queue.persistBuffer()

        let storedA = try await store.loadAnalyticsQueue(appId: "app", userId: "user-a")
        XCTAssertEqual(Self.actions(storedA), ["test_kept", "test_new"])
    }

    // MARK: - The queue's logout drain

    /// What the transport was handed.
    private final class Sent: @unchecked Sendable {
        private let lock = NSLock()
        private var _messages: [String] = []
        func record(_ message: String) { lock.withLock { _messages.append(message) } }
        var messages: [String] { lock.withLock { _messages } }
    }

    func testTheDrainSendsTheBufferWhileTheSessionIsUp() async throws {
        let sent = Sent()
        let store = OfflineStore()
        await store.setStorageProvider(MemoryStorageProvider())
        let queue = AnalyticsQueue(
            logger: Logger(level: .none, scope: "logout-drain"),
            appId: "app",
            offlineStore: store,
            sendMessage: { sent.record($0) },
            getConnectionId: { "conn-a" },
            getUserId: { "user-a" }
        )
        await queue.logEvent(AnalyticsEventInput(action: "test_a1"))

        await queue.drainForLogout()

        XCTAssertEqual(sent.messages.count, 1, "the buffer is sent on user-a's connection")
        XCTAssertTrue(sent.messages.first?.contains("test_a1") ?? false)
        let after = await queue.bufferedEvents
        XCTAssertEqual(after.count, 0)
        let storedA = try await store.loadAnalyticsQueue(appId: "app", userId: "user-a")
        XCTAssertEqual(Self.actions(storedA), [])
    }

    func testAFailedSendAtTheDrainIsPersistedUnderTheSignedOutUser() async throws {
        struct SendFailed: Error {}
        let store = OfflineStore()
        await store.setStorageProvider(MemoryStorageProvider())
        let queue = AnalyticsQueue(
            logger: Logger(level: .none, scope: "logout-drain"),
            appId: "app",
            offlineStore: store,
            sendMessage: { _ in throw SendFailed() },
            getConnectionId: { "conn-a" },
            getUserId: { "user-a" }
        )
        await queue.logEvent(AnalyticsEventInput(action: "test_a1"))

        await queue.drainForLogout()

        let after = await queue.bufferedEvents
        XCTAssertEqual(after.count, 0, "the drain empties the buffer")
        let storedA = try await store.loadAnalyticsQueue(appId: "app", userId: "user-a")
        XCTAssertEqual(Self.actions(storedA), ["test_a1"])
        let storedB = try await store.loadAnalyticsQueue(appId: "app", userId: "user-b")
        XCTAssertEqual(Self.actions(storedB), [])
    }

    // MARK: - Overlapping sends

    /// A send held open until `open()`; then it fails.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = lock.withLock { () -> Bool in
                    if opened { return true }
                    waiters.append(continuation)
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }
        func open() {
            let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                opened = true
                defer { waiters = [] }
                return waiters
            }
            pending.forEach { $0.resume() }
        }
    }

    /// Who is signed in, as the queue's `getUserId` reads it.
    private final class SignedIn: @unchecked Sendable {
        private let lock = NSLock()
        private var _userId: String?
        init(_ userId: String?) { _userId = userId }
        var userId: String? {
            get { lock.withLock { _userId } }
            set { lock.withLock { _userId = newValue } }
        }
    }

    /// A queue whose send of a batch naming `test_slow` waits on `gate` and
    /// then fails; every other batch is sent at once.
    private func overlappingQueue(
        store: OfflineStore, gate: Gate, signedIn: SignedIn
    ) -> AnalyticsQueue {
        struct SendFailed: Error {}
        return AnalyticsQueue(
            logger: Logger(level: .none, scope: "logout-overlap"),
            appId: "app",
            offlineStore: store,
            sendMessage: { message in
                if message.contains("test_slow") {
                    await gate.wait()
                    throw SendFailed()
                }
            },
            getConnectionId: { "conn" },
            getUserId: { signedIn.userId }
        )
    }

    func testTheDrainWaitsForAnOlderSendThatIsStillOut() async throws {
        let store = OfflineStore()
        await store.setStorageProvider(MemoryStorageProvider())
        let gate = Gate()
        let signedIn = SignedIn("user-a")
        let queue = overlappingQueue(store: store, gate: gate, signedIn: signedIn)

        await queue.logEvent(AnalyticsEventInput(action: "test_slow"))
        await queue.flush() // still out when the next batch goes
        await queue.logEvent(AnalyticsEventInput(action: "test_a2"))
        await queue.flushAndWait()

        let opener = Task {
            try? await Task.sleep(nanoseconds: 100_000_000)
            gate.open()
        }
        await queue.drainForLogout()
        signedIn.userId = "user-b"
        await queue.discardForLogout()
        await opener.value
        await queue.awaitPendingPersistence()
        try? await Task.sleep(nanoseconds: 100_000_000)

        let after = await queue.bufferedEvents
        XCTAssertEqual(Self.actions(after), [], "the older batch's failure does not refill the buffer")
        let storedA = try await store.loadAnalyticsQueue(appId: "app", userId: "user-a")
        XCTAssertEqual(Self.actions(storedA), ["test_slow"], "the older batch's failure is kept under user-a")
        let storedB = try await store.loadAnalyticsQueue(appId: "app", userId: "user-b")
        XCTAssertEqual(Self.actions(storedB), [], "nothing of user-a's is stored for user-b")
    }

    func testADrainWhoseSendNeverSettlesReturnsWithinTheLogoutBound() async throws {
        let store = OfflineStore()
        await store.setStorageProvider(MemoryStorageProvider())
        let gate = Gate()
        let signedIn = SignedIn("user-a")
        let queue = overlappingQueue(store: store, gate: gate, signedIn: signedIn)
        await queue.logEvent(AnalyticsEventInput(action: "test_slow"))
        // Holds the send far past the bound; a drain that waits for it fails the timing below.
        let opener = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            gate.open()
        }

        let started = Date()
        await queue.drainForLogout()
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertLessThan(elapsed, 3.0, "a stalled send does not hold the logout past its bound")
        XCTAssertGreaterThanOrEqual(elapsed, 1.5, "the drain gives the send its bound before it gives up")
        let after = await queue.bufferedEvents
        XCTAssertEqual(after.count, 0, "the drain empties the buffer")

        // The stalled send fails after the logout: its events are not handed on.
        signedIn.userId = "user-b"
        await queue.discardForLogout()
        gate.open()
        await opener.value
        await queue.awaitPendingPersistence()
        let late = await queue.bufferedEvents
        XCTAssertEqual(Self.actions(late), [], "a late failure does not refill user-b's buffer")
        let storedB = try await store.loadAnalyticsQueue(appId: "app", userId: "user-b")
        XCTAssertEqual(Self.actions(storedB), [], "a late failure is not persisted under user-b")
    }

    func testABatchThatFailsAfterTheLogoutIsNotHandedToTheNextUser() async throws {
        let store = OfflineStore()
        await store.setStorageProvider(MemoryStorageProvider())
        let gate = Gate()
        let signedIn = SignedIn("user-a")
        let queue = overlappingQueue(store: store, gate: gate, signedIn: signedIn)

        await queue.drainForLogout()
        // Logged after the drain, while user-a's token is still up; its send is
        // still out when the logout finishes and user-b signs in.
        await queue.logEvent(AnalyticsEventInput(action: "test_slow"))
        await queue.flush()
        signedIn.userId = "user-b"

        let opener = Task {
            try? await Task.sleep(nanoseconds: 100_000_000)
            gate.open()
        }
        await queue.discardForLogout()
        await opener.value
        await queue.awaitPendingPersistence()
        try? await Task.sleep(nanoseconds: 100_000_000)

        let after = await queue.bufferedEvents
        XCTAssertEqual(Self.actions(after), [], "a late failure does not refill user-b's buffer")
        let storedB = try await store.loadAnalyticsQueue(appId: "app", userId: "user-b")
        XCTAssertEqual(Self.actions(storedB), [], "a late failure is not persisted under user-b")
    }

    // MARK: - A restore that is still loading when the user changes

    /// A memory provider whose analytics reads wait on `gate` once armed.
    private final class SlowAnalyticsReads: StorageProvider, @unchecked Sendable {
        let base = MemoryStorageProvider()
        let gate = Gate()
        let armed = LockedBox(false)
        let parked = LockedBox(0)

        func initialize(namespace: String) async throws { try await base.initialize(namespace: namespace) }
        func close() async { await base.close() }
        func isReady() -> Bool { base.isReady() }
        func get<T: Codable>(store: String, key: String) async throws -> StorageRecord<T>? {
            if store == OfflineStore.storeAnalytics, armed.value {
                parked.withValue { $0 += 1 }
                await gate.wait()
            }
            return try await base.get(store: store, key: key)
        }
        func put<T: Codable>(store: String, key: String, value: T, metadata: [String: String]?) async throws {
            try await base.put(store: store, key: key, value: value, metadata: metadata)
        }
        func putBatch<T: Codable>(store: String, records: [(key: String, value: T, metadata: [String: String]?)]) async throws {
            try await base.putBatch(store: store, records: records)
        }
        func delete(store: String, key: String) async throws { try await base.delete(store: store, key: key) }
        func clear(store: String) async throws { try await base.clear(store: store) }
        func iterate<T: Codable>(store: String, callback: @escaping (StorageRecord<T>) throws -> Void) async throws {
            try await base.iterate(store: store, callback: callback)
        }
        func keys(store: String) async throws -> [String] { try await base.keys(store: store) }
        func has(store: String, key: String) async throws -> Bool { try await base.has(store: store, key: key) }
    }

    /// SO-003: a persist (what a failed send does) waits for the session's
    /// first restore. When another user's token replaces the first user's
    /// while that restore is loading, the persist must not then pick the new
    /// user as its destination and store the first user's buffer there.
    func testAPersistWhoseRestoreOverlapsAUserChangeStoresNothingForTheNextUser() async throws {
        let provider = SlowAnalyticsReads()
        let store = OfflineStore()
        await store.setStorageProvider(provider)
        let signedIn = SignedIn("user-a")
        let queue = AnalyticsQueue(
            logger: Logger(level: .none, scope: "logout-restore-overlap"),
            appId: "app",
            offlineStore: store,
            getUserId: { signedIn.userId }
        )
        await queue.logEvent(AnalyticsEventInput(action: "test_a1"))

        provider.armed.value = true
        let persist = Task { await queue.persistBuffer() }
        var waited = 0
        while provider.parked.value == 0 && waited < 500 {
            try await Task.sleep(nanoseconds: 10_000_000)
            waited += 1
        }
        XCTAssertEqual(provider.parked.value, 1, "precondition: the startup restore is loading")

        // user-b's token replaces user-a's before the queue hears of it.
        signedIn.userId = "user-b"
        provider.armed.value = false
        provider.gate.open()
        await persist.value

        let buffered = await queue.bufferedEvents
        XCTAssertEqual(Self.actions(buffered), [], "user-a's event is not in user-b's buffer")
        let storedB = try await store.loadAnalyticsQueue(appId: "app", userId: "user-b")
        XCTAssertEqual(Self.actions(storedB), [], "user-a's event is not stored under user-b")
    }
}

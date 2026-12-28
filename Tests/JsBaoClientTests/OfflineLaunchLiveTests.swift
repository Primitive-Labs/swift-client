import XCTest
@testable import JsBaoClient

/// An offline launch resumes the last signed-in user, reconnects as them, and
/// only a 401 or `logout()` ends them (#7192). Against the test service, with
/// a real SQLite file and a real keychain (the test process's throwaway one).
///
/// The network is cut by a gate in front of the client's auth requests: while
/// open it forwards each request, unchanged, to the test service and returns
/// the service's own answer; while closed every request fails as a refused
/// connection. That is the only fault injected. A refresh the server answers
/// 401 is produced for real, by removing the refresh cookie from the cookie
/// storage the requests are sent from.
@available(*, deprecated)
final class OfflineLaunchLiveTests: XCTestCase {
    private var ctx: TestContext!
    private var app: TestApp!
    private var rl: RecordLogLiveApp!
    /// The user who signs in: an app user, so the server mints a refresh
    /// token for them.
    private var user: TestUser!
    private var directory: String!
    private var live: [JsBaoClient] = []

    private static let note = PrimitiveSchema(
        name: "Note", fields: ["id": FieldDescriptor(type: .id), "title": FieldDescriptor(type: .string)]
    )

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        app = try await ctx.createTestApp(name: "swift-7192")
        rl = try RecordLogLiveApp(ctx: ctx, app: app)
        user = try await ctx.createTestUser(appId: app.appId)
        directory = NSTemporaryDirectory() + "jsbao-7192-\(UUID().uuidString.prefix(8))/"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for client in live { await client.destroy() }
        live.removeAll()
        if app != nil {
            removeRefreshCookies()
            try? keychain.delete(key: "grant")
        }
        await rl?.destroy()
        if let directory { try? FileManager.default.removeItem(atPath: directory) }
        await ctx?.cleanup()
    }

    // MARK: - Vehicle

    private var dbPath: String { directory + "app.sqlite" }
    private var cookieName: String { "rt-\(app.appId)" }
    /// The store the client keeps its grant in: under the tests, a keychain
    /// of the test process's own, never the login keychain (#7323).
    private var keychain: ThrowawayGrantKeychain { ThrowawayGrantKeychain(service: "com.primitive.\(app.appId).offline") }

    /// Install a real refresh token for `userId` (the test's user by
    /// default) as the app's cookie.
    private func installRefreshCookie(userId: String? = nil) async throws {
        let token = try await ctx.mintRefreshToken(appId: app.appId, userId: userId ?? user.userId)
        Self.installCookie(appId: app.appId, token: token)
    }

    /// The cookie is installed without `Secure` because the test service is
    /// plain HTTP, where a `Secure` cookie is never sent.
    static func installCookie(appId: String, token: String) {
        let path = "/app/\(appId)/api/"
        let url = URL(string: "\(TestConfig.httpUrl)\(path)auth/refresh")!
        let header = "rt-\(appId)=\(token); Path=\(path); Max-Age=604800; HttpOnly; SameSite=None"
        HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: url)
            .forEach { HTTPCookieStorage.shared.setCookie($0) }
    }

    /// The server rotates the refresh cookie on every refresh and marks the
    /// new one `Secure`, which the plain-HTTP test service would never be
    /// sent: the gate carries the rotated token into the cookie storage as
    /// the device would hold it.
    static func carryRotatedCookie(appId: String, from response: TransportResponse) {
        guard let header = response.headers.first(where: { $0.key.lowercased() == "set-cookie" })?.value else { return }
        let name = "rt-\(appId)="
        for part in header.components(separatedBy: CharacterSet(charactersIn: ";,")) {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix(name) else { continue }
            let token = String(trimmed.dropFirst(name.count))
            if !token.isEmpty { installCookie(appId: appId, token: token) }
        }
    }

    private func removeRefreshCookies() {
        for cookie in HTTPCookieStorage.shared.cookies ?? [] where cookie.name == cookieName {
            HTTPCookieStorage.shared.deleteCookie(cookie)
        }
    }

    /// What one launch emitted.
    final class Events: @unchecked Sendable {
        let states = LockedBox<[AuthStateEvent]>([])
        let successes = LockedBox(0)
        /// The expiry the grant status gave as each sign-in was reported.
        let grantExpiryAtSuccess = LockedBox<[String?]>([])
        let failed = LockedBox(0)
        let unlocked = LockedBox(0)
        let unlockFailures = LockedBox<[String]>([])
        let refused = LockedBox<[DocumentWriteRefusedEvent]>([])
        var subscriptions: [EventSubscription] = []

        init(_ client: JsBaoClient) {
            let emitter = client.eventEmitter
            subscriptions = [
                emitter.subscribe(AuthStateEvent.self) { [states] e in states.withValue { $0.append(e) } },
                emitter.subscribe(AuthSuccessEvent.self) { [successes, grantExpiryAtSuccess, weak client] _ in
                    successes.withValue { $0 += 1 }
                    let expiry = client?.offlineGrantStatus.expiresAt
                    grantExpiryAtSuccess.withValue { $0.append(expiry) }
                },
                emitter.subscribe(AuthFailedEvent.self) { [failed] _ in failed.withValue { $0 += 1 } },
                emitter.subscribe(OfflineAuthUnlockedEvent.self) { [unlocked] _ in unlocked.withValue { $0 += 1 } },
                emitter.subscribe(OfflineAuthFailedEvent.self) { [unlockFailures] e in unlockFailures.withValue { $0.append(e.reason) } },
                emitter.subscribe(DocumentWriteRefusedEvent.self) { [refused] e in refused.withValue { $0.append(e) } },
            ]
        }
    }

    struct Launch {
        let client: JsBaoClient
        let gate: LockedBox<Bool>
        let auth: RecordingTransport
        let events: Events

        var refreshes: Int { auth.calls(to: "/auth/refresh").count }
        func open() { gate.value = true }
        func close() { gate.value = false }
    }

    /// Launch a client with no token on the test's file, its auth requests
    /// behind the gate from the first one, and wait until the launch settled.
    private func launch(
        open: Bool, persist: Bool = false, autoUnlock: Bool = true, fastRetry: Bool = false,
        autoNetwork: Bool = true
    ) async -> Launch {
        let hold = LaunchHold()
        let client = JsBaoClient(
            options: JsBaoClientOptions(
                apiUrl: TestConfig.httpUrl,
                wsUrl: TestConfig.wsUrl,
                appId: app.appId,
                token: nil,
                globalAdminAppId: TestConfig.globalAdminAppId,
                wsHeaders: ["X-Global-Admin-App-Id": TestConfig.globalAdminAppId],
                logLevel: .warn,
                storageConfig: .sqlite(directory: dbPath),
                auth: AuthConfig(persistJwtInStorage: persist, storageKeyPrefix: app.appId),
                autoNetwork: autoNetwork,
                autoUnlockOfflineOnInit: autoUnlock
            ),
            connectivityMonitor: autoNetwork ? FakeConnectivityMonitor(initialValue: true) : nil,
            storageSetupHoldForTest: { await hold.wait() }
        )
        client.registerModels([Self.note])
        live.append(client)
        if fastRetry {
            client.authController.refreshBackoffBaseMs = 200
            client.authController.refreshBackoffCapMs = 1000
        }
        let gate = LockedBox(open)
        let http = HttpClient(config: HttpClientConfig(
            apiUrl: TestConfig.httpUrl,
            appId: app.appId,
            getToken: { [weak client] in client?.authController.getToken() },
            getConnectionId: { nil },
            getGlobalAdminAppId: { TestConfig.globalAdminAppId },
            logger: Logger(level: .error),
            refreshAccessToken: { .invalid }
        ))
        let appId = app.appId
        let auth = RecordingTransport { call in
            guard gate.value else { throw URLError(.cannotConnectToHost) }
            let response = try await http.execute(method: call.method, path: call.path, body: call.body, options: call.options)
            Self.carryRotatedCookie(appId: appId, from: response)
            return response
        }
        client.authController.replaceTransportForTesting(auth)
        let events = Events(client)
        hold.release()
        _ = await client.waitForStorageReady(timeout: 15)
        await client.authController.waitForAuthReady()
        return Launch(client: client, gate: gate, auth: auth, events: events)
    }

    private func shutDown(_ launch: Launch) async {
        launch.events.subscriptions.forEach { $0.cancel() }
        await launch.client.destroy()
        live.removeAll { $0 === launch.client }
    }

    /// Sign the test's user in from a real cookie, with the gate open.
    private func signIn(
        persist: Bool = false, userId: String? = nil, autoNetwork: Bool = true
    ) async throws -> Launch {
        try await installRefreshCookie(userId: userId)
        let signedIn = await launch(open: true, persist: persist, autoNetwork: autoNetwork)
        XCTAssertNotNil(signedIn.client.authController.getToken(), "the launch signed in from the cookie")
        return signedIn
    }

    private func titles(_ client: JsBaoClient, _ id: String) throws -> [String] {
        try client.sharedModel(for: Self.note).query(nil, options: QueryOptions(db3: [id]))
            .compactMap { $0["title"]?.stringValue }.sorted()
    }

    private func slot(_ client: JsBaoClient) async -> LastUserSlot {
        await client.offlineStore.loadLastUser(appId: app.appId, namespace: app.appId)
    }

    private func storedGrant() throws -> OfflineGrant? {
        guard let data = try keychain.load(key: "grant") else { return nil }
        return try JSONDecoder().decode(OfflineGrant.self, from: data)
    }

    /// A db3 of the signed-in user's with two rows the room accepted,
    /// resident on `client` and unsubscribed.
    private func residentDb3(on client: JsBaoClient) async throws -> String {
        try await waitForConnection(client: client, timeout: 15)
        let created = try await createAdmittedDb3(client, title: "offline launch")
        let handle = created.handle
        _ = try rl.member(client, created.id, "Note").save(id: "r1", values: ["title": .string("row 1")])
        _ = try rl.member(client, created.id, "Note").save(id: "r2", values: ["title": .string("row 2")])
        try await rl.settled(client, created.id)
        handle.dispose()
        return created.id
    }

    private func roomRows(_ id: String) async throws -> [String: [String: Any]] {
        try await ctx.roomRows(appId: app.appId, documentId: id, model: "Note", jwt: user.jwt)
    }

    // MARK: - The gate (verified first)

    func testTheGateCarriesARealRefreshAndARealRejection() async throws {
        let signedIn = try await signIn()
        XCTAssertEqual(signedIn.client.userId, user.userId)
        XCTAssertEqual(signedIn.refreshes, 1, "the launch refresh went through the open gate")

        signedIn.close()
        let cut = await signedIn.client.authController.refreshAccessToken(cause: "test")
        guard case .network = cut else { return XCTFail("a closed gate fails the refresh as a refused connection") }

        signedIn.open()
        let again = await signedIn.client.authController.refreshAccessToken(cause: "test")
        XCTAssertEqual(again, .success, "the open gate carries the rotated cookie to a real refresh")

        removeRefreshCookies()
        let rejected = await signedIn.client.authController.refreshAccessToken(cause: "test")
        XCTAssertEqual(rejected, .invalid, "with the cookie removed the server answers 401")
    }

    // MARK: - The grant status (#7754)

    /// A launch that signs its user in from the refresh cookie knows the
    /// stored grant by the time it says who signed in.
    func testTheGrantStatusIsKnownWhenARestoredSessionIsReported() async throws {
        let first = try await signIn()
        _ = try await first.client.enableOfflineAccess()
        let expiresAt = try XCTUnwrap(first.client.offlineGrantStatus.expiresAt)
        await shutDown(first)
        // As in a new process, which knows only what is stored.
        OfflineGrantCoordinator.forgetForTesting(service: "com.primitive.\(app.appId).offline")

        let again = await launch(open: true)
        XCTAssertEqual(again.client.userId, user.userId)
        XCTAssertEqual(again.events.grantExpiryAtSuccess.value, [expiresAt])
    }

    // MARK: - Behaviors 28, 31, 33

    func testAnUnreachableLaunchResumesTheUserAndReconnectsAsThemWhenTheGateOpens() async throws {
        let first = try await signIn()
        let id = try await residentDb3(on: first.client)
        await shutDown(first)

        let offline = await launch(open: false, fastRetry: true)
        let client = offline.client
        XCTAssertGreaterThanOrEqual(offline.refreshes, 1, "the launch tried the refresh")
        XCTAssertEqual(client.userId, user.userId)
        XCTAssertTrue(client.isAuthenticated())
        XCTAssertNil(client.authController.getToken())
        XCTAssertTrue(client.authState.authenticated)
        XCTAssertTrue(client.authState.offline)
        XCTAssertEqual(offline.events.states.value.filter(\.offline).count, 1, "one offline AuthStateEvent")
        XCTAssertEqual(offline.events.successes.value, 0, "no token was obtained")

        // Behavior 31: the stored db3 is bound and readable with no network.
        XCTAssertTrue(client.isRecordLogDocument(id), "the stored db3 is bound")
        XCTAssertEqual(try titles(client, id), ["row 1", "row 2"])
        let bindingOffline = try rl.binding(client, id)
        _ = try rl.member(client, id, "Note").save(id: "offline-1", values: ["title": .string("written offline")])

        // Behavior 33: the gate opens and the next retry signs the same user in.
        offline.open()
        try await eventually(timeout: 20, description: "a token for the same user") {
            client.authController.getToken() != nil
        }
        XCTAssertEqual(client.userId, user.userId)
        XCTAssertFalse(client.authState.offline)
        XCTAssertGreaterThanOrEqual(offline.events.successes.value, 1, "AuthSuccessEvent fired")
        XCTAssertTrue(try rl.binding(client, id) === bindingOffline, "no db3 release began")
        try await waitForConnection(client: client, timeout: 15)
        let handle = try client.db3.subscribe(id)
        try await handle.ready()
        try await eventually(timeout: 20, description: "the offline write on the server") {
            try await self.roomRows(id)["offline-1"] != nil
        }
        handle.dispose()
    }

    // MARK: - #7774: the same launch with `autoNetwork: false`

    func testWithoutAutoNetworkAConnectionAskedForOfflineOpensWhenTheSessionReturns() async throws {
        let first = try await signIn(persist: true)
        let id = try await residentDb3(on: first.client)
        _ = try await first.client.enableOfflineAccess(options: EnableOfflineAccessOptions(ttlDays: 14))
        await first.client.authController.awaitPendingPersistence()
        await shutDown(first)
        // The stored session is gone, so the launch needs the refresh.
        let provider = SQLiteStorageProvider(path: dbPath)
        let store = OfflineStore()
        await store.setAuthStorageProvider(provider)
        try await store.clearPersistedJwt(appId: app.appId, namespace: app.appId)
        await provider.close()

        let offline = await launch(open: false, persist: true, fastRetry: true, autoNetwork: false)
        let client = offline.client
        XCTAssertTrue(client.authState.offline, "the launch resumed the user with no token")
        let asked = Task { await client.setShouldConnect(true) }
        let handle = try client.db3.subscribe(id)
        try await handle.available()
        _ = try rl.member(client, id, "Note").save(id: "offline-1", values: ["title": .string("written offline")])
        await asked.value
        XCTAssertFalse(client.isConnected)
        XCTAssertEqual(try rl.pending(client, id).count, 1)

        // No further call from the app: the refresh alone brings it back.
        offline.open()
        try await eventually(timeout: 20, description: "the session to return") {
            client.authController.getToken() != nil
        }
        try await eventually(timeout: 15, description: "the socket to open") { client.isConnected }
        try await eventually(timeout: 20, description: "the db3 to be live") { handle.state.phase == .live }
        try await eventually(timeout: 20, description: "the offline write on the server") {
            try await self.roomRows(id)["offline-1"] != nil
        }
        XCTAssertEqual(client.networkMode, .auto, "the mode is untouched")
        handle.dispose()
    }

    /// Nobody to resume: the launch is signed out until a refresh of the
    /// device's real cookie reaches the server.
    func testWithoutAutoNetworkAConnectionAskedForSignedOutOpensWhenARefreshSignsIn() async throws {
        try await installRefreshCookie()
        let signedOut = await launch(open: false, fastRetry: true, autoNetwork: false)
        let client = signedOut.client
        XCTAssertFalse(client.isAuthenticated(), "the device has no last user")
        await client.setShouldConnect(true)
        XCTAssertFalse(client.isConnected)

        signedOut.open()
        try await eventually(timeout: 20, description: "the refresh to sign in") {
            client.authController.getToken() != nil
        }
        XCTAssertEqual(client.userId, user.userId)
        try await eventually(timeout: 15, description: "the socket to open") { client.isConnected }
    }

    /// The same refresh opens no socket the app did not ask for.
    func testWithoutAutoNetworkARefreshAloneOpensNoSocket() async throws {
        let signedIn = try await signIn(autoNetwork: false)
        try await delay(1)
        XCTAssertFalse(signedIn.client.isConnected)
        XCTAssertFalse(signedIn.client.wsManager.isConnecting)
    }

    // MARK: - Behaviors 29 and 35

    func testAPersistedTokenSurvivesTheNetworkFailureAndA401EndsTheIdentity() async throws {
        let first = try await signIn(persist: true)
        await first.client.authController.awaitPendingPersistence()
        await shutDown(first)
        // The stored expiry is rewritten into the past.
        let provider = SQLiteStorageProvider(path: dbPath)
        let store = OfflineStore()
        await store.setAuthStorageProvider(provider)
        let loaded = try await store.loadPersistedJwt(appId: app.appId, namespace: app.appId)
        var record = try XCTUnwrap(loaded)
        record.expiresAt = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-60))
        try await store.persistJwt(appId: app.appId, namespace: app.appId, record: record)
        await provider.close()

        let offline = await launch(open: false, persist: true, fastRetry: true)
        let client = offline.client
        XCTAssertEqual(client.userId, user.userId, "the launch resumed")
        XCTAssertNil(client.authController.getToken())
        let kept = try await client.offlineStore.loadPersistedJwt(appId: app.appId, namespace: app.appId)
        XCTAssertNotNil(kept, "the persisted record is kept after the network failure")

        // Behavior 35, second half: refreshes failing at the gate change nothing.
        let before = offline.refreshes
        try await eventually(timeout: 10, description: "a retry at the closed gate") { offline.refreshes > before }
        XCTAssertEqual(client.userId, user.userId)
        guard case .active = await slot(client) else { return XCTFail("the slot is unchanged") }

        // A refresh the server answers 401 ends the identity.
        removeRefreshCookies()
        let statesBefore = offline.events.states.value.count
        offline.open()
        try await eventually(timeout: 20, description: "the identity to end") { client.userId == nil }
        XCTAssertFalse(client.isAuthenticated())
        try await eventually(timeout: 5, description: "AuthFailedEvent") { offline.events.failed.value >= 1 }
        XCTAssertTrue(
            offline.events.states.value.dropFirst(statesBefore).contains { !$0.authenticated },
            "an unauthenticated AuthStateEvent"
        )
        await client.authController.awaitPendingPersistence()
        guard case .ended(let marker) = await slot(client) else { return XCTFail("an ended marker") }
        XCTAssertEqual(marker.cause, "rejected")
        let deleted = try await client.offlineStore.loadPersistedJwt(appId: app.appId, namespace: app.appId)
        XCTAssertNil(deleted, "the 401 deleted the persisted record")
        await shutDown(offline)

        let next = await launch(open: false, persist: true)
        XCTAssertNil(next.client.userId, "the next unreachable launch is signed out")
        XCTAssertFalse(next.client.isAuthenticated())
    }

    // MARK: - Behaviors 38 and 36

    func testTheStoredGrantKeepsItsTokenUnlocksOfflineAndA401StopsItUntilTheNextSignIn() async throws {
        let first = try await signIn()
        _ = try await first.client.enableOfflineAccess()
        let grant = try XCTUnwrap(try storedGrant(), "the grant is in the Keychain")
        XCTAssertEqual(grant.userId, user.userId)
        XCTAssertFalse((grant.token ?? "").isEmpty, "the grant keeps the server's signed token")
        XCTAssertEqual(grant.method, "signed")
        await shutDown(first)

        let unlockedLaunch = await launch(open: false)
        XCTAssertEqual(unlockedLaunch.events.unlocked.value, 1, "the default launch unlocked the grant")
        XCTAssertEqual(unlockedLaunch.client.offlineIdentity?.method, "signed")
        XCTAssertEqual(unlockedLaunch.client.userId, user.userId)
        XCTAssertTrue(unlockedLaunch.client.isAuthenticated())
        await shutDown(unlockedLaunch)

        let recordLaunch = await launch(open: false, autoUnlock: false, fastRetry: true)
        XCTAssertEqual(recordLaunch.events.unlocked.value, 0)
        XCTAssertEqual(recordLaunch.client.offlineIdentity?.method, "lastUser")
        XCTAssertEqual(recordLaunch.client.userId, user.userId)

        // Behavior 36: a 401 with the grant still stored.
        removeRefreshCookies()
        recordLaunch.open()
        try await eventually(timeout: 20, description: "the identity to end") { recordLaunch.client.userId == nil }
        await recordLaunch.client.authController.awaitPendingPersistence()
        await shutDown(recordLaunch)
        XCTAssertNotNil(try storedGrant(), "the grant is still stored")

        let stopped = await launch(open: false)
        XCTAssertNil(stopped.client.userId, "the next unreachable launch is signed out")
        XCTAssertEqual(stopped.events.unlocked.value, 0, "and unlocks no grant")
        await shutDown(stopped)

        let again = try await signIn()
        await again.client.authController.awaitPendingPersistence()
        await shutDown(again)
        let resumed = await launch(open: false)
        XCTAssertEqual(resumed.events.unlocked.value, 1, "after a new sign-in the grant unlocks again")
        XCTAssertEqual(resumed.client.userId, user.userId)
    }

    // MARK: - Behavior 39

    func testAnotherUsersGrantDoesNotChooseTheLaunchUser() async throws {
        let owner = try await signIn()
        _ = try await owner.client.enableOfflineAccess()
        await shutDown(owner)

        let member = try await ctx.createTestUser(appId: app.appId)
        let v = try await signIn(userId: member.userId)
        XCTAssertEqual(v.client.userId, member.userId)
        try await waitForConnection(client: v.client, timeout: 15)
        let created = try await createAdmittedDb3(v.client, title: "V's")
        let handle = created.handle
        handle.dispose()
        await v.client.authController.awaitPendingPersistence()
        await shutDown(v)

        let offline = await launch(open: false)
        XCTAssertEqual(offline.client.userId, member.userId, "the launch starts as the last signed-in user")
        XCTAssertEqual(offline.client.offlineIdentity?.method, "lastUser")
        XCTAssertEqual(offline.events.unlocked.value, 0)
        XCTAssertEqual(try storedGrant()?.userId, user.userId, "U's grant is left in the Keychain")
        _ = try rl.member(offline.client, created.id, "Note").save(id: "v-1", values: ["title": .string("V offline")])
        XCTAssertEqual(try rl.pending(offline.client, created.id).count, 1)
        await shutDown(offline)

        let again = await launch(open: false)
        XCTAssertEqual(again.client.userId, member.userId)
        XCTAssertEqual(try titles(again.client, created.id), ["V offline"], "V's unsent record is still in the store")
    }

    // MARK: - Behaviors 40, 49 and 42

    func testAPinGrantIsNeverUnlockedAndASignedGrantUnlocksWithItsDb3sBound() async throws {
        let first = try await signIn()
        let id = try await residentDb3(on: first.client)
        // A `pin` grant as a build before #7211 stored it: every claim in
        // clear and no PIN wrapping. This build never writes one.
        let expiresAt = ISO8601DateFormatter().string(from: Date().addingTimeInterval(14 * 86_400))
        let legacy = #"{"key":"grant","userId":"\#(user.userId)","appId":"\#(app.appId)","email":"\#(user.email)","expiresAt":"\#(expiresAt)","method":"pin","token":"h.legacy.s"}"#
        try keychain.save(key: "grant", data: Data(legacy.utf8), requireBiometric: false)
        try await first.client.offlineStore.putGrant(
            appId: app.appId, userId: user.userId, key: "grant",
            record: JSONDecoder().decode(OfflineGrant.self, from: Data(legacy.utf8))
        )
        XCTAssertEqual(try storedGrant()?.method, "pin")
        XCTAssertEqual(try storedGrant()?.isPinWrapped, false)
        await first.client.authController.awaitPendingPersistence()
        await shutDown(first)

        // Behavior 40: the launch at default options is signed out.
        let pinned = await launch(open: false)
        let client = pinned.client
        XCTAssertNil(client.userId)
        XCTAssertFalse(client.isAuthenticated())
        XCTAssertEqual(pinned.events.unlocked.value, 0)
        XCTAssertFalse(client.isRecordLogDocument(id), "no db3 is bound")

        // Behavior 49: an explicit unlock refuses it and changes nothing.
        let slotBefore = await slot(client)
        let modeBefore = client.networkMode
        let statesBefore = pinned.events.states.value.count
        let unlocked = try await client.unlockOffline()
        XCTAssertFalse(unlocked)
        XCTAssertEqual(pinned.events.unlockFailures.value, ["pin_unverified"])
        XCTAssertEqual(pinned.events.unlocked.value, 0)
        XCTAssertEqual(pinned.events.states.value.count, statesBefore, "no AuthStateEvent")
        XCTAssertFalse(client.isAuthenticated())
        XCTAssertNil(client.userId)
        XCTAssertEqual(client.networkMode, modeBefore)
        let slotAfter = await slot(client)
        XCTAssertEqual(slotAfter, slotBefore, "the last-user slot is unchanged")
        XCTAssertFalse(client.isRecordLogDocument(id))
        XCTAssertEqual(try storedGrant()?.method, "pin", "the grant is still stored")
        await shutDown(pinned)

        // Control, and behavior 42: a signed grant on a client that started
        // signed out (after logout(), which keeps the grant).
        let again = try await signIn()
        _ = try await again.client.enableOfflineAccess()
        try await again.client.logout(wipeLocal: false)
        await shutDown(again)
        let signedOut = await launch(open: false)
        XCTAssertFalse(signedOut.client.isAuthenticated(), "the launch after logout() is signed out")
        let unlockedSigned = try await signedOut.client.unlockOffline()
        XCTAssertTrue(unlockedSigned, "a signed grant unlocks")
        XCTAssertTrue(signedOut.client.isAuthenticated())
        XCTAssertTrue(signedOut.client.authState.offline)
        XCTAssertEqual(signedOut.client.userId, user.userId)
        XCTAssertTrue(signedOut.client.isRecordLogDocument(id), "the stored db3 is bound when the call returns")
    }

    // MARK: - Behavior 45

    /// After a 401 ends the offline user's session and another user signs in
    /// on the same client, the first user's unsent write stays in their own
    /// record-log store, nothing is handed back for it, and it is sent when
    /// the first user signs in again (#7212).
    func testAnotherUserAfterA401KeepsTheFirstUsersUnsentWriteAndItIsSentWhenTheyReturn() async throws {
        let first = try await signIn()
        let id = try await residentDb3(on: first.client)
        await first.client.authController.awaitPendingPersistence()
        await shutDown(first)

        let offline = await launch(open: false, fastRetry: true)
        let client = offline.client
        XCTAssertEqual(client.userId, user.userId)
        _ = try rl.member(client, id, "Note").save(id: "u-1", values: ["title": .string("unsent")])
        try rl.binding(client, id).store.flush()
        let storeOfFirst = try await recordLogStoreFile(of: client, user.userId)
        removeRefreshCookies()
        offline.open()
        try await eventually(timeout: 20, description: "the 401 to end the identity") { client.userId == nil }

        let member = try await ctx.createTestUser(appId: app.appId)
        client.updateToken(member.jwt)
        await client.rebindUserScopedStorage()
        // The member's socket settles first, so the first user's return
        // connects as them rather than reusing the member's connect attempt.
        try await waitForConnection(client: client, timeout: 15)
        XCTAssertEqual(
            try recordLogStoreCount(storeOfFirst, "SELECT COUNT(*) FROM record_log_pending WHERE doc_id = ? AND void = 0 AND acked IS NULL", [id]),
            1, "the first user's unsent write waits in their own store"
        )
        XCTAssertEqual(offline.events.refused.value.filter { $0.documentId == id }.count, 0, "nothing is handed back for it")

        client.updateToken(user.jwt)
        await client.rebindUserScopedStorage()
        try await waitForConnection(client: client, timeout: 15)
        let handle = try client.db3.subscribe(id)
        try await handle.ready()
        try await eventually(timeout: 20, description: "the kept write on the server") {
            try await self.roomRows(id)["u-1"] != nil
        }
        handle.dispose()
    }
}

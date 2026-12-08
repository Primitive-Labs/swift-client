import XCTest
@testable import JsBaoClient

/// A sign-out stays signed out across a relaunch, however soon the app is
/// terminated (#6743).
///
/// Against the test service with a real SQLite file. The server does not
/// revoke a refresh token at sign-out, so a real refresh token minted for the
/// app owner and installed as the `rt-{appId}` cookie gets a valid answer from
/// `POST /auth/refresh` after a sign-out: the condition an app killed before
/// its cookie deletion reached disk wakes up in. The cookie is installed
/// without `Secure` because the test service is plain HTTP.
final class SignOutRelaunchLiveTests: XCTestCase {
    private var ctx: TestContext!
    private var app: TestApp!
    private var directory: String!
    private var live: [JsBaoClient] = []

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        app = try await ctx.createTestApp(name: "swift-6743")
        directory = NSTemporaryDirectory() + "jsbao-6743-\(UUID().uuidString.prefix(8))/"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for client in live { await client.destroy() }
        live.removeAll()
        if app != nil { removeRefreshCookies() }
        if let directory { try? FileManager.default.removeItem(atPath: directory) }
        await ctx?.cleanup()
    }

    // MARK: - Helpers

    private var dbPath: String { directory + "app.sqlite" }
    private var cookieName: String { "rt-\(app.appId)" }

    /// Install a real refresh token for the app owner as the app's cookie.
    private func installRefreshCookie() async throws {
        let token = try await ctx.mintRefreshToken(appId: app.appId, userId: app.ownerUserId)
        let path = "/app/\(app.appId)/api/"
        let url = URL(string: "\(TestConfig.httpUrl)\(path)auth/refresh")!
        let header = "\(cookieName)=\(token); Path=\(path); Max-Age=604800; HttpOnly; SameSite=None"
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: url)
        XCTAssertEqual(cookies.count, 1, "the refresh cookie parses")
        cookies.forEach { HTTPCookieStorage.shared.setCookie($0) }
    }

    private func refreshCookieInStorage() -> Bool {
        (HTTPCookieStorage.shared.cookies ?? []).contains { $0.name == cookieName }
    }

    private func removeRefreshCookies() {
        for cookie in HTTPCookieStorage.shared.cookies ?? [] where cookie.name == cookieName {
            HTTPCookieStorage.shared.deleteCookie(cookie)
        }
    }

    /// A client launched on the test's SQLite file, with its auth requests
    /// recorded from the first one.
    private struct Launch {
        let client: JsBaoClient
        let auth: RecordingTransport
        let hold: LaunchHold
        let failed: LockedBox<Int>
        let successes: LockedBox<Int>
        let subscriptions: [EventSubscription]

        var refreshes: Int { auth.calls(to: "/auth/refresh").count }
    }

    /// Construct a client with no token unless one is given. Its storage
    /// setup waits until `hold.release()`; `holdSetup: false` releases it once
    /// the recorder is installed.
    private func launch(
        prefix: String? = nil,
        persist: Bool = true,
        token: String? = nil,
        holdSetup: Bool = false
    ) -> Launch {
        let hold = LaunchHold()
        let client = JsBaoClient(
            options: JsBaoClientOptions(
                apiUrl: TestConfig.httpUrl,
                wsUrl: TestConfig.wsUrl,
                appId: app.appId,
                token: token,
                globalAdminAppId: TestConfig.globalAdminAppId,
                wsHeaders: ["X-Global-Admin-App-Id": TestConfig.globalAdminAppId],
                logLevel: .warn,
                storageConfig: .sqlite(directory: dbPath),
                auth: AuthConfig(persistJwtInStorage: persist, storageKeyPrefix: prefix ?? app.appId),
                autoNetwork: false
            ),
            connectivityMonitor: nil,
            storageSetupHoldForTest: { await hold.wait() }
        )
        live.append(client)
        let recorder = recordAuthRequests(of: client, appId: app.appId)
        let failed = LockedBox(0)
        let successes = LockedBox(0)
        let subscriptions = [
            client.eventEmitter.subscribe(AuthFailedEvent.self) { _ in failed.withValue { $0 += 1 } },
            client.eventEmitter.subscribe(AuthSuccessEvent.self) { _ in successes.withValue { $0 += 1 } },
        ]
        if !holdSetup { hold.release() }
        return Launch(
            client: client, auth: recorder, hold: hold, failed: failed,
            successes: successes, subscriptions: subscriptions
        )
    }

    /// Wait until the launch restore has finished, signed in or not.
    private func settled(_ launch: Launch) async {
        let ready = await launch.client.waitForStorageReady(timeout: 15)
        XCTAssertTrue(ready, "storage became ready")
        await launch.client.authController.waitForAuthReady()
    }

    private func shutDown(_ launch: Launch) async {
        launch.subscriptions.forEach { $0.cancel() }
        await launch.client.destroy()
        live.removeAll { $0 === launch.client }
    }

    /// Sign in from a real cookie, sign out, put the same kind of cookie back
    /// and launch again on the same file.
    private func signOutThenRelaunch(prefix: String? = nil, persist: Bool = true) async throws -> Launch {
        try await installRefreshCookie()
        let first = launch(prefix: prefix, persist: persist)
        try await first.client.waitForAuthReady(timeout: 10)
        XCTAssertTrue(first.client.isAuthenticated(), "the first launch restored from the cookie")
        try await first.client.logout(wipeLocal: true)
        await shutDown(first)

        try await installRefreshCookie()
        let relaunched = launch(prefix: prefix, persist: persist)
        await settled(relaunched)
        return relaunched
    }

    private func persistedJwt(prefix: String? = nil) async -> PersistedJwtRecord? {
        let provider = SQLiteStorageProvider(path: dbPath)
        let store = OfflineStore()
        await store.setAuthStorageProvider(provider)
        let record = try? await store.loadPersistedJwt(appId: app.appId, namespace: prefix ?? app.appId)
        await provider.close()
        return record
    }

    // MARK: - Behavior 1

    func testARelaunchAfterSignOutStaysSignedOutWithAValidCookie() async throws {
        let relaunched = try await signOutThenRelaunch()

        XCTAssertFalse(relaunched.client.isAuthenticated(), "the relaunch is signed out")
        XCTAssertEqual(relaunched.refreshes, 0, "the relaunch sent no /auth/refresh")
        XCTAssertEqual(relaunched.failed.value, 0, "a signed-out launch is not an auth failure")
        XCTAssertFalse(refreshCookieInStorage(), "the refresh cookie is gone from the cookie storage")
    }

    // MARK: - Behavior 3

    func testARequestAnswered401AfterTheRelaunchDoesNotSignIn() async throws {
        let relaunched = try await signOutThenRelaunch()
        XCTAssertFalse(relaunched.client.isAuthenticated(), "the relaunch is signed out")
        try await installRefreshCookie()

        do {
            _ = try await relaunched.client.requestJSON(method: .get, path: "/me")
            XCTFail("a request with no session must not succeed")
        } catch {}

        XCTAssertFalse(relaunched.client.isAuthenticated(), "the 401 refresh did not sign the client in")
        XCTAssertEqual(relaunched.successes.value, 0, "no token was applied")
        await shutDown(relaunched)
        let persisted = await persistedJwt()
        XCTAssertNil(persisted, "no token was persisted")
    }

    // MARK: - Behavior 4

    func testARequestStartedBeforeTheLaunchCheckWaitsForItAndDoesNotSignIn() async throws {
        let relaunched = try await signOutThenRelaunch()
        XCTAssertFalse(relaunched.client.isAuthenticated(), "the store holds the record")
        await shutDown(relaunched)

        try await installRefreshCookie()
        let held = launch(holdSetup: true)
        let client = held.client
        let request = Task { () -> Bool in
            do {
                _ = try await client.requestJSON(method: .get, path: "/me")
                return true
            } catch {
                return false
            }
        }
        // The request's 401 asks for a refresh while the launch restore is held.
        try await Task.sleep(nanoseconds: 500_000_000)
        held.hold.release()
        let succeeded = await request.value
        await settled(held)

        XCTAssertFalse(succeeded, "the request was not answered under a session")
        XCTAssertEqual(held.successes.value, 0, "no token was applied, not even for a moment")
        XCTAssertFalse(held.client.isAuthenticated(), "the client is signed out")
        await shutDown(held)

        try await installRefreshCookie()
        let again = launch()
        await settled(again)
        XCTAssertFalse(again.client.isAuthenticated(), "the record is still present")
        XCTAssertEqual(again.refreshes, 0)
    }

    /// The wait delays the refresh; it does not drop it. (Only the request is
    /// asserted: over plain HTTP the refresh answer's `Secure` cookie replaces
    /// the installed one, so a second refresh in the same launch has no
    /// cookie to send.)
    func testWithNoRecordARequestDuringTheLaunchStillRefreshesOnceTheCheckPasses() async throws {
        try await installRefreshCookie()
        let held = launch(holdSetup: true)
        let client = held.client
        let request = Task { try await client.requestJSON(method: .get, path: "/me") }
        try await Task.sleep(nanoseconds: 500_000_000)
        held.hold.release()

        let answer = try await request.value
        XCTAssertEqual(answer?.objectValue?["userId"]?.stringValue, app.ownerUserId, "the retry succeeded")
        await settled(held)
    }

    // MARK: - Behavior 5

    func testASignInWhoseRemovalIsStillQueuedCannotUndoALaterSignOut() async throws {
        let provider = HeldRecordRemovalStore(SQLiteStorageProvider(path: dbPath))
        let store = OfflineStore()
        await store.setStorageProvider(provider)
        await store.setAuthStorageProvider(provider)
        let controller = AuthController(
            appId: app.appId,
            apiUrl: TestConfig.httpUrl,
            logger: Logger(level: .error),
            offlineStore: store,
            emitter: EventEmitter(),
            refreshProxy: nil,
            persistConfig: AuthConfig(persistJwtInStorage: true, storageKeyPrefix: app.appId)
        )
        let http = HttpClient(config: HttpClientConfig(
            apiUrl: TestConfig.httpUrl,
            appId: app.appId,
            getToken: { [weak controller] in controller?.getToken() },
            getConnectionId: { nil },
            getGlobalAdminAppId: { TestConfig.globalAdminAppId },
            logger: Logger(level: .error),
            refreshAccessToken: { [weak controller] in
                await controller?.refreshAccessToken(cause: AuthController.httpRequestCause) ?? .network(nil)
            }
        ))
        controller.setTransport(http)

        controller.updateToken(app.ownerJWT)
        let held = await provider.waitUntilHeld(timeout: 5)
        XCTAssertTrue(held, "the sign-in's record removal reached the store and is held there")

        let logout = Task { try await controller.logout(wipeLocal: true) }
        try await Task.sleep(nanoseconds: 300_000_000)
        provider.release()
        try await logout.value
        await controller.awaitPendingPersistence()
        controller.destroy()
        await provider.close()

        try await installRefreshCookie()
        let relaunched = launch()
        await settled(relaunched)
        XCTAssertFalse(relaunched.client.isAuthenticated(), "the sign-out's record survived the earlier removal")
        XCTAssertEqual(relaunched.refreshes, 0)
    }

    // MARK: - Behavior 6

    func testAnExplicitSignInAfterTheRelaunchSignsInAndTheNextLaunchRestoresIt() async throws {
        let relaunched = try await signOutThenRelaunch()
        XCTAssertFalse(relaunched.client.isAuthenticated(), "the relaunch is signed out")

        relaunched.client.updateToken(app.ownerJWT)
        XCTAssertTrue(relaunched.client.isAuthenticated(), "updateToken signs in")
        await shutDown(relaunched)

        removeRefreshCookies()
        let next = launch()
        await settled(next)
        XCTAssertTrue(next.client.isAuthenticated(), "the next launch restores the persisted session")
        XCTAssertEqual(next.client.userId, app.ownerUserId)
        XCTAssertEqual(next.refreshes, 0, "restored from the persisted token, not the cookie")
        await shutDown(next)

        // An interactive sign-in, with JWT persistence off: the next launch
        // restores from the cookie.
        let base = "relaunch-\(UUID().uuidString.prefix(8).lowercased())@test.local"
        try await ctx.updateAppSettings(
            appId: app.appId,
            settings: ["emailSignInEnabled": true, "testAccountBaseEmails": [base]]
        )
        let email = "\(base.split(separator: "@")[0])+primitivetest-otp@test.local"
        let otpOut = try await signOutThenRelaunch(prefix: "otp", persist: false)
        XCTAssertFalse(otpOut.client.isAuthenticated(), "the relaunch is signed out")
        _ = try await otpOut.client.auth.otpVerify(email: email, code: "000000")
        XCTAssertTrue(otpOut.client.isAuthenticated(), "otpVerify signs in")
        await shutDown(otpOut)

        try await installRefreshCookie()
        let otpNext = launch(prefix: "otp", persist: false)
        await settled(otpNext)
        XCTAssertTrue(otpNext.client.isAuthenticated(), "the next launch restores from the cookie")
        XCTAssertEqual(otpNext.refreshes, 1)
    }

    // MARK: - Behavior 7

    func testTwoPrefixesOnOneFileKeepTheirOwnSignedOutRecord() async throws {
        let first = try await signOutThenRelaunch(prefix: "first", persist: false)
        XCTAssertFalse(first.client.isAuthenticated(), "the first prefix is signed out")
        await shutDown(first)

        try await installRefreshCookie()
        let second = launch(prefix: "second", persist: false)
        await settled(second)
        XCTAssertTrue(second.client.isAuthenticated(), "the other prefix restores from the cookie")
        XCTAssertEqual(second.refreshes, 1, "the other prefix sent its startup refresh")
        second.client.updateToken(app.ownerJWT)
        await shutDown(second)

        try await installRefreshCookie()
        let firstAgain = launch(prefix: "first", persist: false)
        await settled(firstAgain)
        XCTAssertFalse(firstAgain.client.isAuthenticated(), "the other prefix's sign-in did not remove the record")
        XCTAssertEqual(firstAgain.refreshes, 0)
    }

    // MARK: - Behavior 8

    func testASessionEndedByARejectedRefreshLeavesNoRecord() async throws {
        try await installRefreshCookie()
        let first = launch()
        try await first.client.waitForAuthReady(timeout: 10)
        XCTAssertTrue(first.client.isAuthenticated())

        removeRefreshCookies()
        let outcome = await first.client.authController.refreshAccessToken(cause: AuthController.httpRequestCause)
        XCTAssertEqual(outcome, .invalid, "the service rejects a refresh with no cookie")
        XCTAssertFalse(first.client.isAuthenticated())
        await shutDown(first)

        try await installRefreshCookie()
        let next = launch()
        try await next.client.waitForAuthReady(timeout: 10)
        XCTAssertTrue(next.client.isAuthenticated(), "the next launch signs in from the cookie")
        XCTAssertEqual(next.refreshes, 1)
    }

    // MARK: - Edge cases

    func testAConstructorTokenSignsInOverTheRecordAndRemovesIt() async throws {
        let relaunched = try await signOutThenRelaunch()
        XCTAssertFalse(relaunched.client.isAuthenticated())
        await shutDown(relaunched)

        let withToken = launch(token: app.ownerJWT)
        await settled(withToken)
        XCTAssertTrue(withToken.client.isAuthenticated(), "the constructor token signs in")
        await withToken.client.authController.awaitPendingPersistence()
        await shutDown(withToken)

        removeRefreshCookies()
        let next = launch()
        await settled(next)
        XCTAssertTrue(next.client.isAuthenticated(), "a later launch with no token restores the session")
        XCTAssertEqual(next.refreshes, 0)
    }

    func testASignInBeforeStorageBindsKeepsTheSessionAndRemovesTheRecord() async throws {
        let relaunched = try await signOutThenRelaunch()
        XCTAssertFalse(relaunched.client.isAuthenticated())
        await shutDown(relaunched)

        let held = launch(holdSetup: true)
        held.client.updateToken(app.ownerJWT)
        held.hold.release()
        await settled(held)
        XCTAssertTrue(held.client.isAuthenticated(), "the sign-in survives the launch restore")
        await shutDown(held)

        try await installRefreshCookie()
        let next = launch()
        await settled(next)
        XCTAssertTrue(next.client.isAuthenticated(), "the record is gone, so the next launch restores")
    }

    func testASignOutWhileSignedOutWritesTheRecord() async throws {
        let signedOut = launch()
        await settled(signedOut)
        XCTAssertFalse(signedOut.client.isAuthenticated(), "no cookie, no session")
        try await signedOut.client.logout()
        await shutDown(signedOut)

        try await installRefreshCookie()
        let next = launch()
        await settled(next)
        XCTAssertFalse(next.client.isAuthenticated(), "the sign-out wrote the record")
        XCTAssertEqual(next.refreshes, 0)

        next.client.updateToken(app.ownerJWT)
        XCTAssertTrue(next.client.isAuthenticated(), "a later explicit sign-in works")
    }

    /// A sign-out made before storage binds cannot reach the store yet; it is
    /// kept and stored once the store binds, so the next launch still finds it.
    func testASignOutBeforeStorageBindsIsRecordedOnceItBinds() async throws {
        let early = launch(token: app.ownerJWT, holdSetup: true)
        XCTAssertTrue(early.client.isAuthenticated(), "the constructor token signs in")
        let client = early.client
        let logout = Task { try await client.logout() }
        // The sign-out's record write runs at once, while storage is unbound.
        try await Task.sleep(nanoseconds: 300_000_000)
        early.hold.release()
        try await logout.value
        await settled(early)
        await early.client.authController.awaitPendingPersistence()
        XCTAssertFalse(early.client.isAuthenticated(), "the client is signed out")
        await shutDown(early)

        try await installRefreshCookie()
        let next = launch()
        await settled(next)
        XCTAssertFalse(next.client.isAuthenticated(), "the sign-out made before storage bound was recorded")
        XCTAssertEqual(next.refreshes, 0, "the launch sent no /auth/refresh")
    }

    /// The launch's cleanup after it finds the record cannot undo an explicit
    /// sign-in that lands while the cleanup is still running: the sign-in's
    /// persisted token and its refresh cookie survive.
    func testASignInDuringTheSignedOutCleanupKeepsItsSession() async throws {
        let relaunched = try await signOutThenRelaunch()
        XCTAssertFalse(relaunched.client.isAuthenticated(), "the store holds the record")
        await shutDown(relaunched)

        // Holds the cleanup's deletion of the persisted token in the store.
        let provider = HeldRecordRemovalStore(SQLiteStorageProvider(path: dbPath)) { $0 == "session" }
        let store = OfflineStore()
        await store.setStorageProvider(provider)
        await store.setAuthStorageProvider(provider)
        let controller = AuthController(
            appId: app.appId,
            apiUrl: TestConfig.httpUrl,
            logger: Logger(level: .error),
            offlineStore: store,
            emitter: EventEmitter(),
            refreshProxy: nil,
            persistConfig: AuthConfig(persistJwtInStorage: true, storageKeyPrefix: app.appId)
        )

        try await installRefreshCookie()
        let restore = Task { await controller.tryRestoreSession() }
        let held = await provider.waitUntilHeld(timeout: 5)
        XCTAssertTrue(held, "the launch decided to stay signed out and its cleanup reached the store")

        controller.updateToken(app.ownerJWT)
        // The cookie the sign-in's response would leave.
        try await installRefreshCookie()
        provider.release()
        await restore.value
        await controller.awaitPendingPersistence()

        XCTAssertNotNil(controller.getToken(), "the explicit sign-in holds")
        XCTAssertTrue(refreshCookieInStorage(), "the sign-in's refresh cookie survived the cleanup")
        controller.destroy()
        await provider.close()

        removeRefreshCookies()
        let next = launch()
        await settled(next)
        XCTAssertTrue(next.client.isAuthenticated(), "the sign-in's persisted session survived the cleanup")
        XCTAssertEqual(next.refreshes, 0, "restored from the persisted token")
    }

    func testWithPersistenceOffTheRecordIsWrittenHonoredAndRemoved() async throws {
        let relaunched = try await signOutThenRelaunch(persist: false)
        XCTAssertFalse(relaunched.client.isAuthenticated(), "the record is honored with persistence off")
        XCTAssertEqual(relaunched.refreshes, 0)
        relaunched.client.updateToken(app.ownerJWT)
        await shutDown(relaunched)

        try await installRefreshCookie()
        let next = launch(persist: false)
        await settled(next)
        XCTAssertTrue(next.client.isAuthenticated(), "the sign-in removed the record")
    }
}

/// Holds a client's storage setup until released.
final class LaunchHold: Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        (stream, continuation) = AsyncStream.makeStream()
    }

    func wait() async {
        for await _ in stream {}
    }

    func release() {
        continuation.finish()
    }
}

/// A store over a real one that holds the first removal of a signed-out
/// record (or of whatever key `holding` picks) until released, and passes
/// everything else straight through.
final class HeldRecordRemovalStore: StorageProvider, @unchecked Sendable {
    private let base: StorageProvider
    private let holding: @Sendable (String) -> Bool
    private let state = LockedBox<(held: Bool, released: Bool, waiting: [CheckedContinuation<Void, Never>])>(
        (false, false, [])
    )

    init(_ base: StorageProvider, holding: @escaping @Sendable (String) -> Bool = { $0.hasPrefix("signed-out") }) {
        self.base = base
        self.holding = holding
    }

    /// Whether a removal reached the store and is held, polled up to `timeout`.
    func waitUntilHeld(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if state.value.held { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return state.value.held
    }

    func release() {
        let waiting = state.withValue { value -> [CheckedContinuation<Void, Never>] in
            value.released = true
            defer { value.waiting.removeAll() }
            return value.waiting
        }
        waiting.forEach { $0.resume() }
    }

    func initialize(namespace: String) async throws { try await base.initialize(namespace: namespace) }
    func close() async { await base.close() }
    func isReady() -> Bool { base.isReady() }
    func get<T: Codable>(store: String, key: String) async throws -> StorageRecord<T>? {
        try await base.get(store: store, key: key)
    }
    func put<T: Codable>(store: String, key: String, value: T, metadata: [String: String]?) async throws {
        try await base.put(store: store, key: key, value: value, metadata: metadata)
    }
    func putBatch<T: Codable>(store: String, records: [(key: String, value: T, metadata: [String: String]?)]) async throws {
        try await base.putBatch(store: store, records: records)
    }
    func delete(store: String, key: String) async throws {
        if holding(key) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let park = state.withValue { value -> Bool in
                    if value.released || value.held { return false }
                    value.held = true
                    value.waiting.append(continuation)
                    return true
                }
                if !park { continuation.resume() }
            }
        }
        try await base.delete(store: store, key: key)
    }
    func clear(store: String) async throws { try await base.clear(store: store) }
    func iterate<T: Codable>(store: String, callback: @escaping (StorageRecord<T>) throws -> Void) async throws {
        try await base.iterate(store: store, callback: callback)
    }
    func keys(store: String) async throws -> [String] { try await base.keys(store: store) }
    func has(store: String, key: String) async throws -> Bool { try await base.has(store: store, key: key) }
}

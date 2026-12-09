import XCTest
@testable import JsBaoClient

/// A sign-out stays signed out across a relaunch (#6743): the fault cases the
/// live service cannot produce. A sign-out whose `POST /auth/logout` is still
/// open or fails, a store whose write throws, and the refresh-proxy routing
/// need a scripted transport or a scripted store; everything else is in
/// `SignOutRelaunchLiveTests`, against the test service.
///
/// Every controller here runs over a real SQLite file, so what one controller
/// writes is what the next one launched over the same file reads.
final class SignedOutRecordHermeticTests: XCTestCase {
    private var directories: [String] = []
    private var providers: [StorageProvider] = []

    override func tearDown() async throws {
        for provider in providers { await provider.close() }
        providers.removeAll()
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories.removeAll()
        SignedOutProxyStub.reset()
    }

    private static let apiUrl = "http://localhost:8787"

    private static let refreshRejected = TransportResponse(
        status: 401,
        headers: ["Content-Type": "application/json"],
        body: Data(#"{"error":"invalid_refresh_token"}"#.utf8)
    )

    private static func refreshAnswered(_ token: String) -> TransportResponse {
        TransportResponse(
            status: 200,
            headers: ["Content-Type": "application/json"],
            body: Data(#"{"token":"\#(token)"}"#.utf8)
        )
    }

    private static let logoutAnswered = TransportResponse(
        status: 200,
        headers: ["Content-Type": "application/json"],
        body: Data(#"{"success":true}"#.utf8)
    )

    /// A token the store keeps: usable for an hour.
    private static func freshToken(_ userId: String) -> String {
        makeTestJwt(userId: userId, exp: Int(Date().timeIntervalSince1970) + 3600)
    }

    /// An `OfflineStore` over a new SQLite file, optionally through `wrap`.
    private func makeStore(wrap: ((StorageProvider) -> StorageProvider)? = nil) async -> OfflineStore {
        let directory = NSTemporaryDirectory() + "jsbao-6743-\(UUID().uuidString.prefix(8))/"
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let sqlite = SQLiteStorageProvider(path: directory + "app.sqlite")
        let provider = wrap?(sqlite) ?? sqlite
        providers.append(provider)
        let store = OfflineStore()
        await store.setStorageProvider(provider)
        await store.setAuthStorageProvider(provider)
        return store
    }

    private func makeController(
        appId: String = "signed-out-app",
        store: OfflineStore,
        emitter: EventEmitter = EventEmitter(),
        refreshProxy: RefreshProxyConfig? = nil,
        networkSession: URLSession = NetworkSession.uncached,
        responder: @escaping @Sendable (RecordedRequest) async throws -> TransportResponse
    ) -> (controller: AuthController, transport: RecordingTransport) {
        let controller = AuthController(
            appId: appId,
            apiUrl: Self.apiUrl,
            logger: Logger(level: .error),
            offlineStore: store,
            emitter: emitter,
            refreshProxy: refreshProxy,
            persistConfig: AuthConfig(persistJwtInStorage: true, storageKeyPrefix: "main"),
            networkSession: networkSession
        )
        let transport = RecordingTransport(responder: responder)
        controller.setTransport(transport)
        return (controller, transport)
    }

    private func persistedJwt(_ store: OfflineStore, appId: String = "signed-out-app") async -> PersistedJwtRecord? {
        try? await store.loadPersistedJwt(appId: appId, namespace: "main")
    }

    // MARK: - Behavior 2: a relaunch while the server logout is still open

    func testALaunchWhileTheServerLogoutIsOpenStartsSignedOut() async throws {
        let store = await makeStore()
        let logoutRelease = OneShotRelease()
        let logoutReached = OneShotRelease()
        let (first, _) = makeController(store: store) { call in
            if call.path == "/auth/logout" {
                await logoutReached.release()
                await logoutRelease.wait()
                return Self.logoutAnswered
            }
            return Self.refreshRejected
        }
        first.updateToken(Self.freshToken("u-6743"))
        await first.awaitPendingPersistence()
        let persistedBefore = await persistedJwt(store)
        XCTAssertNotNil(persistedBefore, "the sign-in persisted its token")

        let logout = Task { try await first.logout(wipeLocal: true) }
        await logoutReached.wait()

        // The app is killed here and launched again over the same store; the
        // server would answer the refresh with a valid token.
        let (relaunched, relaunchTransport) = makeController(store: store) { call in
            call.path == "/auth/refresh" ? Self.refreshAnswered(Self.freshToken("u-6743")) : Self.refreshRejected
        }
        await relaunched.tryRestoreSession()

        XCTAssertNil(relaunched.getToken(), "the relaunch is signed out")
        XCTAssertTrue(
            relaunchTransport.calls.filter { $0.path == "/auth/refresh" }.isEmpty,
            "the relaunch sends no refresh"
        )
        let persistedAfter = await persistedJwt(store)
        XCTAssertNil(persistedAfter, "the relaunch deleted the persisted token the open sign-out had not reached yet")

        await logoutRelease.release()
        try await logout.value
        first.destroy()
        relaunched.destroy()
    }

    // MARK: - Behavior 9: sign-out removes the app's refresh cookie

    func testLogoutRemovesTheRefreshCookieEvenWhenTheServerLogoutFails() async throws {
        let appId = "cookie-\(UUID().uuidString.prefix(8).lowercased())"
        let otherAppId = "other-\(UUID().uuidString.prefix(8).lowercased())"
        let own = Self.installCookie(appId: appId)
        let other = Self.installCookie(appId: otherAppId)
        defer {
            HTTPCookieStorage.shared.deleteCookie(own)
            HTTPCookieStorage.shared.deleteCookie(other)
        }
        XCTAssertTrue(Self.hasCookie(appId: appId), "the cookie is installed")

        let store = await makeStore()
        let (controller, transport) = makeController(appId: appId, store: store) { call in
            if call.path == "/auth/logout" { throw HttpError(status: 500, message: "boom") }
            return Self.refreshRejected
        }
        controller.updateToken(Self.freshToken("u-cookie"))

        try await controller.logout()

        XCTAssertTrue(transport.calls.contains { $0.path == "/auth/logout" }, "the server logout was attempted")
        XCTAssertNil(controller.getToken())
        XCTAssertFalse(Self.hasCookie(appId: appId), "the app's refresh cookie is gone")
        XCTAssertTrue(Self.hasCookie(appId: otherAppId), "another app's refresh cookie is untouched")
        controller.destroy()
    }

    private static func installCookie(appId: String) -> HTTPCookie {
        let path = "/app/\(appId)/api/"
        let url = URL(string: "\(apiUrl)\(path)auth/refresh")!
        let header = "rt-\(appId)=refresh-\(appId); Path=\(path); Max-Age=604800; HttpOnly; SameSite=None"
        let cookie = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: url)[0]
        HTTPCookieStorage.shared.setCookie(cookie)
        return cookie
    }

    private static func hasCookie(appId: String) -> Bool {
        (HTTPCookieStorage.shared.cookies ?? []).contains { $0.name == "rt-\(appId)" }
    }

    // MARK: - Edge cases

    /// A controller used on its own never runs the launch restore, so nothing
    /// holds its refresh back.
    func testAStandaloneControllerRefreshesWithoutWaiting() async throws {
        let store = await makeStore()
        let (controller, transport) = makeController(store: store) { _ in
            Self.refreshAnswered(Self.freshToken("u-standalone"))
        }

        let outcome = await withTaskGroup(of: RefreshOutcome?.self) { group -> RefreshOutcome? in
            group.addTask { await controller.refreshAccessToken(cause: "http") }
            group.addTask {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }

        XCTAssertEqual(outcome, .success, "the refresh completed without waiting for a launch check")
        XCTAssertEqual(transport.calls.filter { $0.path == "/auth/refresh" }.count, 1)
        XCTAssertNotNil(controller.getToken())
        controller.destroy()
    }

    /// The signed-out record failing to write does not stop the sign-out.
    func testASignOutWhoseRecordWriteFailsStillSignsOut() async throws {
        let failing = LockedBox<FailingRecordStore?>(nil)
        let store = await makeStore { base in
            let wrapped = FailingRecordStore(base)
            failing.value = wrapped
            return wrapped
        }
        let emitter = EventEmitter()
        let completed = LockedBox(0)
        let subscription = emitter.subscribe(AuthLogoutCompleteEvent.self) { _ in completed.withValue { $0 += 1 } }
        defer { subscription.cancel() }
        let (controller, _) = makeController(store: store, emitter: emitter) { call in
            call.path == "/auth/logout" ? Self.logoutAnswered : Self.refreshRejected
        }
        controller.updateToken(Self.freshToken("u-failing"))
        await controller.awaitPendingPersistence()
        let persistedBefore = await persistedJwt(store)
        XCTAssertNotNil(persistedBefore)

        try await controller.logout()

        XCTAssertNil(controller.getToken(), "the token is cleared")
        let persistedAfter = await persistedJwt(store)
        XCTAssertNil(persistedAfter, "the persisted token is deleted")
        XCTAssertEqual(completed.value, 1, "AuthLogoutCompleteEvent is emitted")
        XCTAssertGreaterThan(failing.value?.failedRecordWrites ?? 0, 0, "the record write was attempted and failed")
        controller.destroy()
    }

    /// A launch that cannot read the record fails closed: it starts signed
    /// out and sends no refresh, while an explicit sign-in still works. No
    /// sign-out is confirmed, so the persisted token is left for a later
    /// launch that can read the store.
    func testALaunchThatCannotReadTheRecordStartsSignedOut() async throws {
        let unreadable = LockedBox<UnreadableRecordStore?>(nil)
        let store = await makeStore { base in
            let wrapped = UnreadableRecordStore(base)
            unreadable.value = wrapped
            return wrapped
        }
        let (first, _) = makeController(store: store) { call in
            call.path == "/auth/logout" ? Self.logoutAnswered : Self.refreshRejected
        }
        first.updateToken(Self.freshToken("u-unreadable"))
        try await first.logout()
        first.destroy()
        let recorded = try await store.loadSignedOutRecord(appId: "signed-out-app", namespace: "main")
        XCTAssertNotNil(recorded, "the sign-out wrote the record")
        // A token on disk the relaunch could otherwise hydrate from.
        let onDisk = PersistedJwtRecord(
            key: "session", token: Self.freshToken("u-unreadable"),
            expiresAt: nil, storedAt: nil, userId: "u-unreadable", version: 1
        )
        try await store.persistJwt(appId: "signed-out-app", namespace: "main", record: onDisk)

        unreadable.value?.failReads = true
        let (relaunched, transport) = makeController(store: store) { call in
            call.path == "/auth/refresh" ? Self.refreshAnswered(Self.freshToken("u-unreadable")) : Self.refreshRejected
        }
        await relaunched.tryRestoreSession()

        XCTAssertGreaterThan(unreadable.value?.failedReads ?? 0, 0, "the record read was attempted and failed")
        XCTAssertNil(relaunched.getToken(), "the launch starts signed out")
        XCTAssertTrue(transport.calls.filter { $0.path == "/auth/refresh" }.isEmpty, "the launch sends no refresh")
        _ = await relaunched.refreshAccessToken(cause: AuthController.httpRequestCause)
        XCTAssertNil(relaunched.getToken(), "a later non-interactive refresh does not sign in")
        let persisted = await persistedJwt(store)
        XCTAssertNotNil(persisted, "the persisted token is left in place: no sign-out was confirmed")

        relaunched.updateToken(Self.freshToken("u-unreadable"))
        XCTAssertNotNil(relaunched.getToken(), "an explicit sign-in still works")
        await relaunched.awaitPendingPersistence()
        relaunched.destroy()
    }

    /// Refresh-proxy mode: a relaunch after a sign-out sends nothing to the
    /// proxy's `auth/refresh`.
    func testAProxyModeRelaunchAfterSignOutSendsNoProxyRefresh() async throws {
        let store = await makeStore()
        let proxy = RefreshProxyConfig(baseUrl: "http://proxy.stub.local/proxy")
        let session = makeStubSession(protocolClass: SignedOutProxyStub.self)
        let (first, _) = makeController(store: store, refreshProxy: proxy, networkSession: session) { _ in
            Self.refreshRejected
        }
        first.updateToken(Self.freshToken("u-proxy"))
        try await first.logout()
        first.destroy()

        let (relaunched, _) = makeController(store: store, refreshProxy: proxy, networkSession: session) { _ in
            Self.refreshRejected
        }
        await relaunched.tryRestoreSession()

        XCTAssertNil(relaunched.getToken(), "the relaunch is signed out")
        XCTAssertEqual(SignedOutProxyStub.refreshCount, 0, "no request reached the proxy's auth/refresh")
        relaunched.destroy()
    }
}

/// One-shot async release for holding a scripted response or a store write.
private actor OneShotRelease {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func release() {
        released = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }

    func wait() async {
        if released { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

/// A store over a real one whose writes of the signed-out record throw.
private final class FailingRecordStore: StorageProvider, @unchecked Sendable {
    private let base: StorageProvider
    private let failures = LockedBox(0)

    init(_ base: StorageProvider) { self.base = base }

    var failedRecordWrites: Int { failures.value }

    func initialize(namespace: String) async throws { try await base.initialize(namespace: namespace) }
    func close() async { await base.close() }
    func isReady() -> Bool { base.isReady() }
    func get<T: Codable>(store: String, key: String) async throws -> StorageRecord<T>? {
        try await base.get(store: store, key: key)
    }
    func put<T: Codable>(store: String, key: String, value: T, metadata: [String: String]?) async throws {
        if key.hasPrefix("signed-out") {
            failures.withValue { $0 += 1 }
            throw SQLiteStorageError.executionFailed(message: "scripted record write failure")
        }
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

/// A store over a real one whose reads of the signed-out record throw once
/// `failReads` is set.
private final class UnreadableRecordStore: StorageProvider, @unchecked Sendable {
    private let base: StorageProvider
    private let state = LockedBox<(failReads: Bool, failures: Int)>((false, 0))

    init(_ base: StorageProvider) { self.base = base }

    var failReads: Bool {
        get { state.value.failReads }
        set { state.withValue { $0.failReads = newValue } }
    }

    var failedReads: Int { state.value.failures }

    func initialize(namespace: String) async throws { try await base.initialize(namespace: namespace) }
    func close() async { await base.close() }
    func isReady() -> Bool { base.isReady() }
    func get<T: Codable>(store: String, key: String) async throws -> StorageRecord<T>? {
        if key.hasPrefix("signed-out") {
            let fail = state.withValue { value -> Bool in
                guard value.failReads else { return false }
                value.failures += 1
                return true
            }
            if fail { throw SQLiteStorageError.executionFailed(message: "scripted record read failure") }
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

/// Answers the refresh proxy: counts `auth/refresh` and answers it with a
/// valid token, answers `auth/logout` with success.
final class SignedOutProxyStub: URLProtocol {
    private static let refreshes = LockedBox(0)

    static var refreshCount: Int { refreshes.value }
    static func reset() { refreshes.value = 0 }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        var body = Data(#"{"success":true}"#.utf8)
        if url.path.hasSuffix("/auth/refresh") {
            Self.refreshes.withValue { $0 += 1 }
            let token = makeTestJwt(userId: "u-proxy", exp: Int(Date().timeIntervalSince1970) + 3600)
            body = Data(#"{"token":"\#(token)"}"#.utf8)
        }
        let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

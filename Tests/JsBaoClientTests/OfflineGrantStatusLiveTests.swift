import XCTest
@testable import JsBaoClient

/// `offlineGrantStatus` and `isOfflineGrantAvailable()` for grants the test
/// service issued (#7754): after an enable, a relaunch while online, a
/// renewal, a revoke and a sign-out. The offline store is a real SQLite file;
/// the grant store is in memory and counts its reads, each one of a biometric
/// item being a prompt on a device.
final class OfflineGrantStatusLiveTests: XCTestCase {
    private var ctx: TestContext!
    private var app: TestApp!
    private var user: TestUser!
    private var directory: String!
    private var clients: [JsBaoClient] = []

    private static let options: [(method: String, options: @Sendable (Int) -> EnableOfflineAccessOptions)] = [
        ("signed", { EnableOfflineAccessOptions(ttlDays: $0) }),
        ("largeBlob", { EnableOfflineAccessOptions(preferBiometric: true, ttlDays: $0) }),
        ("pin", { EnableOfflineAccessOptions(allowPinFallback: true, ttlDays: $0, pinProvider: { "4821" }) }),
    ]

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        app = try await ctx.createTestApp(name: "swift-7754-status")
        user = try await ctx.createTestUser(appId: app.appId)
        directory = NSTemporaryDirectory() + "jsbao-7754-\(UUID().uuidString.prefix(8))/"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for client in clients { await client.destroy() }
        clients.removeAll()
        if let directory { try? FileManager.default.removeItem(atPath: directory) }
        await ctx?.cleanup()
    }

    /// The next launch is as in a new process: no client here changed the grant.
    private func startNewProcess() {
        OfflineGrantCoordinator.forgetForTesting(service: "com.primitive.\(app.appId).offline")
    }

    /// Launch the app online as `member` (the test's user by default), over
    /// the SQLite file named `file`.
    private func launch(_ keychain: MemoryGrantKeychain, file: String, as member: TestUser? = nil) async -> JsBaoClient {
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: TestConfig.httpUrl, wsUrl: TestConfig.wsUrl, appId: app.appId, token: (member ?? user).jwt,
            globalAdminAppId: TestConfig.globalAdminAppId,
            wsHeaders: ["X-Global-Admin-App-Id": TestConfig.globalAdminAppId],
            logLevel: .error, storageConfig: .sqlite(directory: directory + file + ".sqlite"),
            auth: AuthConfig(persistJwtInStorage: false, storageKeyPrefix: app.appId)
        ))
        clients.append(client)
        client.authController.replaceKeychainForTesting(keychain)
        _ = await client.waitForStorageReady(timeout: 15)
        return client
    }

    /// The status is a usable grant's, expiring about `days` from now.
    @discardableResult
    private func assertStatus(_ client: JsBaoClient, _ method: String, days: Int, line: UInt = #line) throws -> String {
        let status = client.offlineGrantStatus
        XCTAssertTrue(status.available, method, line: line)
        XCTAssertTrue(client.isOfflineGrantAvailable(), method, line: line)
        XCTAssertEqual(status.method, method, line: line)
        XCTAssertEqual(status.daysLeft, days - 1, method, line: line)
        let expiresAt = try XCTUnwrap(status.expiresAt, method, line: line)
        let left = try XCTUnwrap(AuthController.parseIsoDate(expiresAt), line: line).timeIntervalSinceNow
        XCTAssertEqual(left, Double(days) * 86_400, accuracy: 60, method, line: line)
        return expiresAt
    }

    private func assertNone(_ client: JsBaoClient, stored: Bool, _ name: String, line: UInt = #line) {
        XCTAssertFalse(client.offlineGrantStatus.available, name, line: line)
        XCTAssertNil(client.offlineGrantStatus.expiresAt, name, line: line)
        XCTAssertFalse(client.isOfflineGrantAvailable(), name, line: line)
        XCTAssertEqual(client.auth.hasOfflineGrantStored(), stored, name, line: line)
    }

    func testEnableRelaunchAndRenewalAnswerForTheStoredGrant() async throws {
        for (method, options) in Self.options {
            let keychain = MemoryGrantKeychain()
            let first = await launch(keychain, file: method)
            assertNone(first, stored: false, "\(method): before enabling")
            let result = try await first.enableOfflineAccess(options: options(5))
            XCTAssertEqual(result.method, method)
            let enabled = try assertStatus(first, method, days: 5)
            await first.destroy()
            startNewProcess()

            let prompts = keychain.loadCount
            let second = await launch(keychain, file: method)
            XCTAssertEqual(try assertStatus(second, method, days: 5), enabled)
            XCTAssertNil(second.offlineIdentity, "nothing was unlocked")
            XCTAssertEqual(keychain.loadCount, prompts, "\(method): no prompt")

            let renewed = try await second.renewOfflineGrantOnline(options: options(9))
            XCTAssertTrue(renewed, method)
            let renewal = try assertStatus(second, method, days: 9)
            await second.destroy()
            startNewProcess()
            let third = await launch(keychain, file: method)
            XCTAssertEqual(try assertStatus(third, method, days: 9), renewal)
        }
    }

    func testARevokeAndASignOutEndTheStatusAndAKeptGrantIsBackWithItsUser() async throws {
        let keychain = MemoryGrantKeychain()
        let client = await launch(keychain, file: "app")
        _ = try await client.enableOfflineAccess()
        try await client.revokeOfflineGrant()
        assertNone(client, stored: false, "revoked")

        _ = try await client.enableOfflineAccess(options: EnableOfflineAccessOptions(preferBiometric: true))
        try await client.logout()
        assertNone(client, stored: true, "signed out")
        client.updateToken(user.jwt, cause: "otpVerify")
        try assertStatus(client, "largeBlob", days: 14)
    }

    /// The grant is one per app, but clients may keep different offline stores,
    /// and a change writes only one of them: the copy in another is older.
    func testAnOlderCopyInAnotherStoreDoesNotAnswerForTheGrantStoredSince() async throws {
        let keychain = MemoryGrantKeychain()
        let other = try await ctx.createTestUser(appId: app.appId)
        let first = await launch(keychain, file: "a")
        _ = try await first.enableOfflineAccess(options: EnableOfflineAccessOptions(ttlDays: 5))
        await first.destroy()

        let theirs = await launch(keychain, file: "b", as: other)
        _ = try await theirs.enableOfflineAccess(options: EnableOfflineAccessOptions(ttlDays: 7))
        assertNone(await launch(keychain, file: "a"), stored: true, "replaced by another user's")
        try assertStatus(theirs, "signed", days: 7)

        let elsewhere = await launch(keychain, file: "c")
        _ = try await elsewhere.enableOfflineAccess(options: EnableOfflineAccessOptions(ttlDays: 9))
        try assertStatus(await launch(keychain, file: "a"), "signed", days: 9)
        assertNone(await launch(keychain, file: "b", as: other), stored: true, "replaced again")
    }

    /// Every client of an app in a process keeps its grant in the same
    /// Keychain item, so one answers for what another did.
    func testAClientAnswersForAGrantAnotherClientEnabledOrRevoked() async throws {
        let keychain = MemoryGrantKeychain()
        let first = await launch(keychain, file: "shared")
        let second = await launch(keychain, file: "shared")
        for (method, options) in Self.options {
            _ = try await first.enableOfflineAccess(options: options(5))
            try assertStatus(second, method, days: 5)
            _ = try await second.enableOfflineAccess(options: options(9))
            try assertStatus(first, method, days: 9)
        }
        try await second.revokeOfflineGrant()
        assertNone(first, stored: false, "revoked by the other client")
    }
}

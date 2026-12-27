import XCTest
@testable import JsBaoClient

/// `enableOfflineAccess` with both `preferBiometric` and `allowPinFallback`,
/// against the test service (#7621): with no usable biometrics the grant the
/// server signed is stored under the PIN, and only that PIN opens it; with
/// usable biometrics it is a biometric grant and no PIN is asked. The grant
/// store is in memory and says whether biometrics are usable, which a test
/// machine cannot be told to be.
final class OfflineBiometricFallbackLiveTests: XCTestCase {
    private var ctx: TestContext!
    private var app: TestApp!
    private var user: TestUser!
    private var client: JsBaoClient!
    private var keychain: MemoryGrantKeychain!
    private var sent: ForwardingRecordingTransport!
    private var subscriptions: [EventSubscription] = []

    private static let pin = "4821"

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        app = try await ctx.createTestApp(name: "swift-7621")
        user = try await ctx.createTestUser(appId: app.appId)
        client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: TestConfig.httpUrl,
            wsUrl: TestConfig.wsUrl,
            appId: app.appId,
            token: user.jwt,
            globalAdminAppId: TestConfig.globalAdminAppId,
            wsHeaders: ["X-Global-Admin-App-Id": TestConfig.globalAdminAppId],
            logLevel: .warn,
            storageConfig: .memory,
            auth: AuthConfig(persistJwtInStorage: false, storageKeyPrefix: app.appId)
        ))
        _ = await client.waitForStorageReady(timeout: 15)
        keychain = MemoryGrantKeychain()
        client.authController.replaceKeychainForTesting(keychain)
        let held = client.authController
        sent = ForwardingRecordingTransport(HttpClient(config: HttpClientConfig(
            apiUrl: TestConfig.httpUrl,
            appId: app.appId,
            getToken: { [weak held] in held?.getToken() },
            getConnectionId: { nil },
            getGlobalAdminAppId: { TestConfig.globalAdminAppId },
            logger: Logger(level: .error),
            refreshAccessToken: { .invalid }
        )))
        client.authController.replaceTransportForTesting(sent)
    }

    override func tearDown() async throws {
        subscriptions.forEach { $0.cancel() }
        subscriptions.removeAll()
        await client?.destroy()
        await ctx?.cleanup()
    }

    private var grantRequests: Int { sent.calls(to: "/auth/offline-grant").count }

    private func options(pin: String?, asked: LockedBox<Int>) -> EnableOfflineAccessOptions {
        EnableOfflineAccessOptions(
            preferBiometric: true,
            allowPinFallback: true,
            pinProvider: pin.map { pin in { @Sendable in asked.withValue { $0 += 1 }; return pin } }
        )
    }

    private func stored() throws -> OfflineGrant? {
        try keychain.load(key: "grant").map { try JSONDecoder().decode(OfflineGrant.self, from: $0) }
    }

    func testWithNoUsableBiometricsThePinProtectsTheGrantAndOnlyItOpensIt() async throws {
        keychain.biometricsUsable = false
        let enabled = LockedBox<[String]>([])
        let failed = LockedBox<[String]>([])
        subscriptions = [
            client.eventEmitter.subscribe(OfflineAuthEnabledEvent.self) { e in enabled.withValue { $0.append(e.method) } },
            client.eventEmitter.subscribe(OfflineAuthFailedEvent.self) { e in failed.withValue { $0.append(e.reason) } },
        ]
        let asked = LockedBox(0)

        let result = try await client.enableOfflineAccess(options: options(pin: Self.pin, asked: asked))
        XCTAssertTrue(result.enabled)
        XCTAssertEqual(asked.value, 1)
        XCTAssertEqual(enabled.value, ["pin"])
        let grant = try XCTUnwrap(try stored())
        XCTAssertEqual(grant.method, "pin")
        XCTAssertTrue(grant.isPinWrapped)
        XCTAssertNil(grant.email, "nothing of the user is stored in clear")
        XCTAssertNil(grant.token)
        XCTAssertEqual(keychain.savedRequiringBiometric, false, "a PIN grant sits behind no biometric prompt")

        let noPin = try await client.unlockOffline()
        XCTAssertFalse(noPin)
        let wrong = try await client.unlockOffline(pinProvider: { "0000" })
        XCTAssertFalse(wrong)
        XCTAssertEqual(failed.value, ["pin_required", "pin_incorrect"])
        let right = try await client.unlockOffline(pinProvider: { Self.pin })
        XCTAssertTrue(right)
        XCTAssertEqual(client.offlineIdentity?.method, "pin")
        XCTAssertEqual(client.offlineIdentity?.email, user.email)
    }

    func testWithNoUsableBiometricsAndNoPinNothingIsRequestedOrStored() async throws {
        keychain.biometricsUsable = false
        let asked = LockedBox(0)
        for pin in [nil, ""] {
            let result = try await client.enableOfflineAccess(options: options(pin: pin, asked: asked))
            XCTAssertEqual(result, EnableOfflineAccessResult(enabled: false, reason: "pin_required"))
        }
        XCTAssertEqual(asked.value, 1, "the empty PIN was asked for")
        XCTAssertEqual(grantRequests, 0)
        XCTAssertNil(try stored())
    }

    func testWithUsableBiometricsTheGrantIsBiometricAndNoPinIsAsked() async throws {
        keychain.biometricsUsable = true
        let asked = LockedBox(0)
        let result = try await client.enableOfflineAccess(options: options(pin: Self.pin, asked: asked))
        XCTAssertTrue(result.enabled)
        XCTAssertEqual(asked.value, 0)
        XCTAssertEqual(try stored()?.method, "largeBlob")
        XCTAssertEqual(keychain.savedRequiringBiometric, true)
    }
}

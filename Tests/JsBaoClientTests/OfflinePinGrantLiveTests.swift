import XCTest
@testable import JsBaoClient

/// A PIN-protected offline grant against the test service (#7211): enabling
/// stores the grant the server signed, sealed under the PIN; renewing keeps
/// the protection; the client unlocks what a real enable stored only with the
/// PIN. A real SQLite file and the test process's throwaway keychain, and the
/// `OfflineLaunchLiveTests` gate in front of the client's auth requests: open,
/// it forwards each request unchanged and returns the service's answer;
/// closed, every request fails as a refused connection. A
/// `ForwardingRecordingTransport` around the gate records what was sent.
@available(*, deprecated)
final class OfflinePinGrantLiveTests: XCTestCase {
    private var ctx: TestContext!
    private var app: TestApp!
    private var rl: RecordLogLiveApp!
    private var user: TestUser!
    private var directory: String!
    private var live: [JsBaoClient] = []

    private static let pin = "4821"
    private static let note = PrimitiveSchema(
        name: "Note", fields: ["id": FieldDescriptor(type: .id), "title": FieldDescriptor(type: .string)]
    )

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        app = try await ctx.createTestApp(name: "swift-7211")
        rl = try RecordLogLiveApp(ctx: ctx, app: app)
        user = try await ctx.createTestUser(appId: app.appId)
        directory = NSTemporaryDirectory() + "jsbao-7211-\(UUID().uuidString.prefix(8))/"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for client in live { await client.destroy() }
        live.removeAll()
        if app != nil {
            for cookie in HTTPCookieStorage.shared.cookies ?? [] where cookie.name == "rt-\(app.appId)" {
                HTTPCookieStorage.shared.deleteCookie(cookie)
            }
            try? keychain.delete(key: "grant")
        }
        await rl?.destroy()
        if let directory { try? FileManager.default.removeItem(atPath: directory) }
        await ctx?.cleanup()
    }

    // MARK: - Vehicle

    private var keychain: ThrowawayGrantKeychain { ThrowawayGrantKeychain(service: "com.primitive.\(app.appId).offline") }

    final class Events: @unchecked Sendable {
        let enabled = LockedBox<[String]>([])
        let renewed = LockedBox(0)
        let unlocked = LockedBox(0)
        let failed = LockedBox<[String]>([])
        var subscriptions: [EventSubscription] = []

        init(_ client: JsBaoClient) {
            let emitter = client.eventEmitter
            subscriptions = [
                emitter.subscribe(OfflineAuthEnabledEvent.self) { [enabled] e in enabled.withValue { $0.append(e.method) } },
                emitter.subscribe(OfflineAuthRenewedEvent.self) { [renewed] _ in renewed.withValue { $0 += 1 } },
                emitter.subscribe(OfflineAuthUnlockedEvent.self) { [unlocked] _ in unlocked.withValue { $0 += 1 } },
                emitter.subscribe(OfflineAuthFailedEvent.self) { [failed] e in failed.withValue { $0.append(e.reason) } },
            ]
        }
    }

    struct Launch {
        let client: JsBaoClient
        let gate: LockedBox<Bool>
        let sent: ForwardingRecordingTransport
        let events: Events

        var grantRequests: Int { sent.calls(to: "/auth/offline-grant").count }
        func open() { gate.value = true }
    }

    /// Launch a client with no token on the test's file, its auth requests
    /// behind the gate and recorded from the first one, and wait until the
    /// launch settled.
    private func launch(open: Bool) async -> Launch {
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
                storageConfig: .sqlite(directory: directory + "app.sqlite"),
                auth: AuthConfig(persistJwtInStorage: false, storageKeyPrefix: app.appId),
                autoNetwork: true
            ),
            connectivityMonitor: FakeConnectivityMonitor(initialValue: true),
            storageSetupHoldForTest: { await hold.wait() }
        )
        client.registerModels([Self.note])
        live.append(client)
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
        let gated = RecordingTransport { call in
            guard gate.value else { throw URLError(.cannotConnectToHost) }
            let response = try await http.execute(method: call.method, path: call.path, body: call.body, options: call.options)
            OfflineLaunchLiveTests.carryRotatedCookie(appId: appId, from: response)
            return response
        }
        let sent = ForwardingRecordingTransport(gated)
        client.authController.replaceTransportForTesting(sent)
        let events = Events(client)
        hold.release()
        _ = await client.waitForStorageReady(timeout: 15)
        await client.authController.waitForAuthReady()
        return Launch(client: client, gate: gate, sent: sent, events: events)
    }

    private func shutDown(_ launch: Launch) async {
        launch.events.subscriptions.forEach { $0.cancel() }
        await launch.client.authController.awaitPendingPersistence()
        await launch.client.destroy()
        live.removeAll { $0 === launch.client }
    }

    private func signIn() async throws -> Launch {
        let token = try await ctx.mintRefreshToken(appId: app.appId, userId: user.userId)
        OfflineLaunchLiveTests.installCookie(appId: app.appId, token: token)
        let signedIn = await launch(open: true)
        XCTAssertNotNil(signedIn.client.authController.getToken(), "the launch signed in from the cookie")
        return signedIn
    }

    private func pinOptions(_ pin: String, asked: LockedBox<Int>? = nil, check: (@Sendable () -> Void)? = nil) -> EnableOfflineAccessOptions {
        EnableOfflineAccessOptions(allowPinFallback: true, pinProvider: {
            check?()
            asked?.withValue { $0 += 1 }
            return pin
        })
    }

    private func storedBytes() throws -> Data? { try keychain.load(key: "grant") }

    private func storedGrant() throws -> OfflineGrant? {
        guard let data = try storedBytes() else { return nil }
        return try JSONDecoder().decode(OfflineGrant.self, from: data)
    }

    private func storeCopy(_ client: JsBaoClient) async throws -> OfflineGrant? {
        try await client.offlineStore.getGrant(appId: app.appId, userId: user.userId, key: "grant")
    }

    // MARK: - Behavior 4 and edge case 12

    func testEnablingWithAPinAsksBeforeTheRequestAndStoresTheGrantSealed() async throws {
        let signedIn = try await signIn()
        let client = signedIn.client

        // Edge case 12: a signed grant first, its claims in clear.
        _ = try await client.enableOfflineAccess()
        let signedCopy = try await storeCopy(client)
        XCTAssertEqual(signedCopy?.email, user.email, "a signed grant's copy holds the email")
        XCTAssertNotNil(signedCopy?.token)
        let before = signedIn.grantRequests

        let asked = LockedBox(0)
        let requestsWhenAsked = LockedBox<[Int]>([])
        let sent = signedIn.sent
        let result = try await client.enableOfflineAccess(options: pinOptions(Self.pin, asked: asked, check: {
            requestsWhenAsked.withValue { $0.append(sent.calls(to: "/auth/offline-grant").count) }
        }))
        XCTAssertTrue(result.enabled)
        XCTAssertEqual(asked.value, 1, "the provider is asked once")
        XCTAssertEqual(requestsWhenAsked.value, [before], "asked before the grant was requested")
        XCTAssertEqual(signedIn.grantRequests, before + 1)
        XCTAssertEqual(signedIn.events.enabled.value.last, "pin")

        let raw = try XCTUnwrap(try storedBytes())
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
        XCTAssertEqual(object["method"] as? String, "pin")
        XCTAssertEqual(object["userId"] as? String, user.userId)
        XCTAssertEqual(object["appId"] as? String, app.appId)
        XCTAssertNotNil(object["expiresAt"] as? String)
        for absent in ["email", "name", "rootDocId", "token"] {
            XCTAssertNil(object[absent], "\(absent) is not stored in clear")
        }
        let pinParams = try XCTUnwrap(object["pin"] as? [String: Any])
        let salt = try XCTUnwrap(pinParams["saltB64"] as? String)
        XCTAssertEqual(OfflinePinCipher.decodeBase64Url(salt)?.count, 16)
        XCTAssertEqual(pinParams["iterations"] as? Int, 150_000)
        let wrappedDek = try XCTUnwrap(pinParams["wrappedDek"] as? [String: Any])
        XCTAssertNotNil(wrappedDek["ivB64"] as? String)
        XCTAssertNotNil(wrappedDek["ctB64"] as? String)
        XCTAssertNotNil(object["ivB64"] as? String)
        XCTAssertNotNil(object["ciphertextB64"] as? String)
        let rawText = try XCTUnwrap(String(data: raw, encoding: .utf8))
        XCTAssertFalse(rawText.contains(user.email), "the Keychain bytes hold no email")
        XCTAssertFalse(rawText.contains("\"token\""), "the Keychain bytes hold no token field")

        let storedCopy = try await storeCopy(client)
        let copy = try XCTUnwrap(storedCopy)
        XCTAssertEqual(copy.method, "pin")
        XCTAssertNil(copy.email)
        XCTAssertNil(copy.name)
        XCTAssertNil(copy.rootDocId)
        XCTAssertNil(copy.token)
        XCTAssertNil(copy.ciphertextB64)
        let copyText = try XCTUnwrap(String(data: JSONEncoder().encode(copy), encoding: .utf8))
        XCTAssertFalse(copyText.contains(user.email))
        XCTAssertFalse(copyText.contains("\"token\""))
    }

    // MARK: - Behavior 5

    func testEnablingWithPinFallbackAndNoPinStoresNothingAndSaysPinRequired() async throws {
        let signedIn = try await signIn()
        let client = signedIn.client
        _ = try await client.enableOfflineAccess(options: pinOptions(Self.pin))
        let stored = try XCTUnwrap(try storedBytes())
        let requests = signedIn.grantRequests
        let enabledEvents = signedIn.events.enabled.value.count

        let noProvider = try await client.enableOfflineAccess(
            options: EnableOfflineAccessOptions(preferBiometric: false, allowPinFallback: true)
        )
        XCTAssertEqual(noProvider, EnableOfflineAccessResult(enabled: false, reason: "pin_required"))
        let emptyPin = try await client.enableOfflineAccess(options: pinOptions(""))
        XCTAssertEqual(emptyPin, EnableOfflineAccessResult(enabled: false, reason: "pin_required"))

        XCTAssertEqual(signedIn.grantRequests, requests, "no further grant request")
        XCTAssertEqual(signedIn.events.enabled.value.count, enabledEvents, "no OfflineAuthEnabledEvent")
        XCTAssertEqual(try storedBytes(), stored, "the stored grant is the same bytes")
    }

    // MARK: - Behavior 11

    func testUnlockWithThePinPinsOfflineAndARefreshPutsTheModeBack() async throws {
        let first = try await signIn()
        _ = try await first.client.enableOfflineAccess(options: pinOptions(Self.pin))
        await shutDown(first)

        let offline = await launch(open: false)
        let client = offline.client
        XCTAssertFalse(client.isAuthenticated(), "the launch is signed out")
        let modeBefore = client.networkMode

        let wrong = try await client.unlockOffline(pinProvider: { "0000" })
        XCTAssertFalse(wrong)
        XCTAssertEqual(offline.events.failed.value, ["pin_incorrect"])
        XCTAssertEqual(client.networkMode, modeBefore, "a wrong PIN changes no mode")
        XCTAssertFalse(client.isAuthenticated())
        XCTAssertFalse(client.authState.offline)

        let unlocked = try await client.unlockOffline(pinProvider: { Self.pin })
        XCTAssertTrue(unlocked)
        XCTAssertTrue(client.isAuthenticated())
        XCTAssertTrue(client.authState.offline)
        XCTAssertEqual(client.networkMode, .offline, "the unlock pins offline")
        XCTAssertEqual(client.offlineIdentity?.method, "pin")
        XCTAssertEqual(client.offlineIdentity?.email, user.email, "the sealed email")

        offline.open()
        let refreshed = await client.authController.refreshAccessToken(cause: "test")
        XCTAssertEqual(refreshed, .success, "a real refresh through the opened gate")
        try await eventually(timeout: 10, description: "the replaced mode back") { client.networkMode == modeBefore }
        XCTAssertEqual(client.userId, user.userId)
    }

    // MARK: - Behavior 12

    func testRenewalWithoutAPinKeepsTheGrantAndWithOneSealsItUnderTheNewPin() async throws {
        let signedIn = try await signIn()
        let client = signedIn.client
        _ = try await client.enableOfflineAccess(options: pinOptions(Self.pin))
        let stored = try XCTUnwrap(try storedBytes())
        let original = try XCTUnwrap(try storedGrant())
        let requests = signedIn.grantRequests

        let unprotected = try await client.renewOfflineGrantOnline()
        XCTAssertFalse(unprotected)
        XCTAssertEqual(signedIn.grantRequests, requests, "no further grant request")
        XCTAssertEqual(signedIn.events.renewed.value, 0, "no OfflineAuthRenewedEvent")
        XCTAssertEqual(try storedBytes(), stored, "the stored grant is the same bytes")

        let newPin = "9753"
        let renewed = try await client.renewOfflineGrantOnline(options: pinOptions(newPin))
        XCTAssertTrue(renewed)
        XCTAssertEqual(signedIn.events.renewed.value, 1)
        XCTAssertEqual(signedIn.grantRequests, requests + 1)
        let fresh = try XCTUnwrap(try storedGrant())
        XCTAssertTrue(fresh.isPinWrapped)
        XCTAssertNotEqual(fresh.pin?.saltB64, original.pin?.saltB64, "a new salt")
        XCTAssertNotEqual(fresh.ciphertextB64, original.ciphertextB64, "a new ciphertext")

        let withOld = try await client.authController.unlockOffline(pinProvider: { Self.pin })
        XCTAssertFalse(withOld, "the earlier PIN no longer opens it")
        XCTAssertEqual(signedIn.events.failed.value.last, "pin_incorrect")
        let withNew = try await client.authController.unlockOffline(pinProvider: { newPin })
        XCTAssertTrue(withNew, "the PIN the provider answered opens it")
    }

    // MARK: - Behavior 13

    func testEndToEndAPinGrantUnlocksOfflineWithTheRightPinAndItsDb3Bound() async throws {
        let first = try await signIn()
        try await waitForConnection(client: first.client, timeout: 15)
        let created = try await createAdmittedDb3(first.client, title: "offline pin")
        let handle = created.handle
        _ = try rl.member(first.client, created.id, "Note").save(id: "r1", values: ["title": .string("row 1")])
        try await rl.settled(first.client, created.id)
        handle.dispose()
        _ = try await first.client.enableOfflineAccess(options: pinOptions(Self.pin))
        await shutDown(first)

        let offline = await launch(open: false)
        let client = offline.client
        XCTAssertNil(client.userId, "the launch with the gate closed is signed out")
        XCTAssertEqual(offline.events.unlocked.value, 0)
        XCTAssertFalse(client.isRecordLogDocument(created.id))

        let wrong = try await client.unlockOffline(pinProvider: { "1111" })
        XCTAssertFalse(wrong)
        XCTAssertEqual(offline.events.failed.value, ["pin_incorrect"])
        XCTAssertNil(client.userId)

        let right = try await client.unlockOffline(pinProvider: { Self.pin })
        XCTAssertTrue(right)
        XCTAssertEqual(client.userId, user.userId)
        XCTAssertTrue(client.authState.offline)
        XCTAssertTrue(client.isRecordLogDocument(created.id), "the resident db3 is bound when the call returns")
    }
}

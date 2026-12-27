import XCTest
@testable import JsBaoClient

/// What the Swift client keeps of an offline grant's protection, retention
/// and user, against the test service (#7621): a renewal never weakens a
/// grant, `preserveOnSignOut: false` removes it at sign-out, a change of user
/// while a grant is enabled, renewed or unlocked stores and unlocks nothing,
/// and the enable's result names the protection stored. Every grant is the
/// server's and its copy is in a real SQLite file; the grant store is in memory, counts its reads (each one of a
/// biometric item is a prompt on a device) and says whether biometrics are
/// usable, which a test machine cannot be told to be.
final class OfflineGrantSessionLiveTests: XCTestCase {
    private var ctx: TestContext!
    private var app: TestApp!
    private var user: TestUser!
    private var other: TestUser!
    private var devices: [Device] = []
    private var directory: String!

    private static let pin = "4821"

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        app = try await ctx.createTestApp(name: "swift-7621-session")
        user = try await ctx.createTestUser(appId: app.appId)
        other = try await ctx.createTestUser(appId: app.appId)
        directory = NSTemporaryDirectory() + "jsbao-7621-\(UUID().uuidString.prefix(8))/"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for device in devices {
            device.subscriptions.forEach { $0.cancel() }
            await device.client.destroy()
        }
        devices.removeAll()
        if let directory { try? FileManager.default.removeItem(atPath: directory) }
        await ctx?.cleanup()
    }

    // MARK: - Vehicle

    typealias Action = @Sendable (JsBaoClient) async throws -> Void

    /// One client signed in as `user` over its own grant store.
    private final class Device: @unchecked Sendable {
        let client: JsBaoClient
        let keychain: MemoryGrantKeychain
        let sent: RecordingTransport
        /// Runs once, after the server answered the next grant request and
        /// before the client gets the answer.
        let whileRequested: LockedBox<Action?>
        let enabled = LockedBox<[String]>([])
        let renewed = LockedBox(0)
        let revoked = LockedBox(0)
        let unlocked = LockedBox(0)
        let failed = LockedBox<[String]>([])
        var subscriptions: [EventSubscription] = []

        var grantRequests: Int { sent.calls.filter { $0.path == "/auth/offline-grant" }.count }
        var bytes: Data? { (try? keychain.load(key: "grant")) ?? nil }
        var grant: OfflineGrant? { bytes.flatMap { try? JSONDecoder().decode(OfflineGrant.self, from: $0) } }

        init(client: JsBaoClient, keychain: MemoryGrantKeychain, sent: RecordingTransport, whileRequested: LockedBox<Action?>) {
            self.client = client
            self.keychain = keychain
            self.sent = sent
            self.whileRequested = whileRequested
            let emitter = client.eventEmitter
            subscriptions = [
                emitter.subscribe(OfflineAuthEnabledEvent.self) { [enabled] e in enabled.withValue { $0.append(e.method) } },
                emitter.subscribe(OfflineAuthRenewedEvent.self) { [renewed] _ in renewed.withValue { $0 += 1 } },
                emitter.subscribe(OfflineAuthRevokedEvent.self) { [revoked] _ in revoked.withValue { $0 += 1 } },
                emitter.subscribe(OfflineAuthUnlockedEvent.self) { [unlocked] _ in unlocked.withValue { $0 += 1 } },
                emitter.subscribe(OfflineAuthFailedEvent.self) { [failed] e in failed.withValue { $0.append(e.reason) } },
            ]
        }
    }

    /// `file` names the SQLite file; clients given the same one share it.
    private func makeDevice(keychain: MemoryGrantKeychain = MemoryGrantKeychain(), file: String? = nil) async -> Device {
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: TestConfig.httpUrl,
            wsUrl: TestConfig.wsUrl,
            appId: app.appId,
            token: user.jwt,
            globalAdminAppId: TestConfig.globalAdminAppId,
            wsHeaders: ["X-Global-Admin-App-Id": TestConfig.globalAdminAppId],
            logLevel: .error,
            storageConfig: .sqlite(directory: directory + (file ?? "app-\(devices.count).sqlite")),
            auth: AuthConfig(persistJwtInStorage: false, storageKeyPrefix: app.appId)
        ))
        _ = await client.waitForStorageReady(timeout: 15)
        client.authController.replaceKeychainForTesting(keychain)
        let http = HttpClient(config: HttpClientConfig(
            apiUrl: TestConfig.httpUrl,
            appId: app.appId,
            getToken: { [weak client] in client?.authController.getToken() },
            getConnectionId: { nil },
            getGlobalAdminAppId: { TestConfig.globalAdminAppId },
            logger: Logger(level: .error),
            refreshAccessToken: { .invalid }
        ))
        let whileRequested = LockedBox<Action?>(nil)
        let sent = RecordingTransport { [weak client] call in
            let answer = try await http.execute(method: call.method, path: call.path, body: call.body, options: call.options)
            if call.path == "/auth/offline-grant", let client,
               let action = whileRequested.withValue({ (held: inout Action?) -> Action? in defer { held = nil }; return held }) {
                try await action(client)
            }
            return answer
        }
        client.authController.replaceTransportForTesting(sent)
        let device = Device(client: client, keychain: keychain, sent: sent, whileRequested: whileRequested)
        devices.append(device)
        return device
    }

    private func signIn(_ device: Device, as who: TestUser) {
        device.client.authController.updateToken(who.jwt)
    }

    private static let biometric = EnableOfflineAccessOptions(preferBiometric: true)
    private static let withPin = EnableOfflineAccessOptions(allowPinFallback: true, pinProvider: { "4821" })
    private static let protections: [(method: String, options: EnableOfflineAccessOptions)] = [
        ("signed", EnableOfflineAccessOptions()), ("largeBlob", biometric), ("pin", withPin),
    ]

    private func storeCopy(_ device: Device) async -> OfflineGrant? {
        guard case .found(let copy) = await device.client.offlineStore.lookupGrant() else { return nil }
        return copy
    }

    /// What ends the session a call began in.
    private func sessionEnds() -> [(name: String, action: Action)] {
        let (mine, theirs) = (user.jwt, other.jwt)
        return [
            ("sign-out", { try await $0.logout() }),
            ("another user", { $0.authController.updateToken(theirs) }),
            ("sign-out and back in", { try await $0.logout(); $0.authController.updateToken(mine) }),
        ]
    }

    // MARK: - 1. Renewal

    func testARenewalWithNoOptionsKeepsABiometricGrantBiometricAndPromptsForNothing() async throws {
        let device = await makeDevice()
        _ = try await device.client.enableOfflineAccess(options: Self.biometric)
        let before = try XCTUnwrap(device.grant?.token)
        let prompts = device.keychain.loadCount

        // The server stamps a grant to the millisecond.
        try await Task.sleep(nanoseconds: 20_000_000)
        let renewed = try await device.client.renewOfflineGrantOnline()
        XCTAssertTrue(renewed)
        XCTAssertEqual(device.keychain.loadCount, prompts, "a renewal shows no Face ID / Touch ID prompt")
        XCTAssertEqual(device.grant?.method, "largeBlob")
        XCTAssertNotEqual(device.grant?.token, before, "a new grant is stored")
        XCTAssertEqual(device.keychain.savedRequiringBiometric, true)
        XCTAssertEqual(device.renewed.value, 1)
    }

    func testARenewalThatCannotKeepTheBiometricProtectionAnswersFalseAndLeavesTheGrant() async throws {
        let device = await makeDevice()
        _ = try await device.client.enableOfflineAccess(options: Self.biometric)
        let stored = device.bytes
        let requests = device.grantRequests
        device.keychain.biometricsUsable = false
        let asked = LockedBox(0)
        let pinOnly = EnableOfflineAccessOptions(allowPinFallback: true, pinProvider: { asked.withValue { $0 += 1 }; return "4821" })
        for (name, options) in [("no options", EnableOfflineAccessOptions()), ("a PIN", pinOnly)] {
            let renewed = try await device.client.renewOfflineGrantOnline(options: options)
            XCTAssertFalse(renewed, name)
            XCTAssertEqual(device.bytes, stored, "\(name): the grant is the same bytes")
        }
        XCTAssertEqual(asked.value, 0, "a PIN protects less than Face ID / Touch ID, so none is asked")
        XCTAssertEqual(device.grantRequests, requests)
        XCTAssertEqual(device.renewed.value, 0)
    }

    /// The offline store's copy can lag behind the grant store: a renewal
    /// with no options still never leaves a biometric grant unprotected.
    func testARenewalTrustsTheStoredGrantOverAStaleCopy() async throws {
        let device = await makeDevice()
        _ = try await device.client.enableOfflineAccess(options: Self.biometric)
        var stale = try XCTUnwrap(device.grant)
        stale.method = "signed"
        try await device.client.offlineStore.putGrant(appId: app.appId, userId: user.userId, key: "grant", record: stale)
        let stored = device.bytes

        device.keychain.loadError = KeychainError.biometricCancelled
        let cancelled = try await device.client.renewOfflineGrantOnline()
        XCTAssertFalse(cancelled, "the grant could not be read, so its protection is unknown")
        device.keychain.loadError = nil
        XCTAssertEqual(device.bytes, stored)

        let renewed = try await device.client.renewOfflineGrantOnline()
        XCTAssertTrue(renewed)
        XCTAssertEqual(device.grant?.method, "largeBlob")
        XCTAssertEqual(device.keychain.savedRequiringBiometric, true)
    }

    func testARenewalNeverReplacesAGrantEnabledOrRevokedWhileItRuns() async throws {
        let device = await makeDevice()
        _ = try await device.client.enableOfflineAccess()
        device.whileRequested.value = { client in
            _ = try await client.enableOfflineAccess(options: Self.withPin)
        }
        let overEnable = try await device.client.renewOfflineGrantOnline()
        XCTAssertFalse(overEnable)
        XCTAssertEqual(device.grant?.method, "pin", "the PIN grant enabled meanwhile stands")
        let copy = await storeCopy(device)
        XCTAssertEqual(copy?.method, "pin")

        _ = try await device.client.enableOfflineAccess()
        device.whileRequested.value = { try await $0.revokeOfflineGrant() }
        let overRevoke = try await device.client.renewOfflineGrantOnline()
        XCTAssertFalse(overRevoke)
        XCTAssertNil(device.bytes, "the revoked grant does not come back")
        XCTAssertEqual(device.renewed.value, 0)
    }

    /// Every client of an app keeps its grant in the same Keychain item.
    func testARenewalNeverReplacesAGrantAnotherClientEnabledOrRevokedWhileItRuns() async throws {
        let keychain = MemoryGrantKeychain()
        let first = await makeDevice(keychain: keychain, file: "shared.sqlite")
        let second = await makeDevice(keychain: keychain, file: "shared.sqlite")
        for (method, options) in Self.protections where method != "signed" {
            _ = try await first.client.enableOfflineAccess()
            let theirs = LockedBox<Data?>(nil)
            first.whileRequested.value = { _ in
                _ = try await second.client.enableOfflineAccess(options: options)
                theirs.value = second.bytes
            }
            let renewed = try await first.client.renewOfflineGrantOnline()
            XCTAssertFalse(renewed, method)
            XCTAssertEqual(first.grant?.method, method)
            XCTAssertEqual(first.bytes, theirs.value, "\(method): the other client's grant is the same bytes")
            let copy = await storeCopy(first)
            XCTAssertEqual(copy?.method, method)
        }

        for (method, options) in Self.protections {
            _ = try await first.client.enableOfflineAccess(options: options)
            first.whileRequested.value = { _ in try await second.client.revokeOfflineGrant() }
            let renewed = try await first.client.renewOfflineGrantOnline(options: options)
            XCTAssertFalse(renewed, method)
            XCTAssertNil(first.bytes, "\(method): the revoked grant does not come back")
            let copy = await storeCopy(first)
            XCTAssertNil(copy, method)
        }
        XCTAssertEqual(first.renewed.value, 0)
    }

    /// CSO-7621-002: a PIN renewal writes the store's copy before the grant.
    /// A biometric grant enabled during that write, by the same client or
    /// another, keeps a copy that says so, and the next offline launch does
    /// not sign its user in from the last-user record.
    func testABiometricGrantEnabledDuringAPinRenewalsCopyWriteStaysTheOnlyWayIn() async throws {
        for shared in [false, true] {
            let why = shared ? "another client" : "the same client"
            let keychain = MemoryGrantKeychain()
            let file = "overtaken-\(shared).sqlite"
            let device = await makeDevice(keychain: keychain, file: file)
            let enabler = shared ? await makeDevice(keychain: keychain, file: file) : device
            _ = try await device.client.enableOfflineAccess()

            let enabling = LockedBox<Task<EnableOfflineAccessResult, Error>?>(nil)
            let bound = await device.client.offlineStore.getStorageProvider()
            let writes = GrantWriteHook(try XCTUnwrap(bound)) {
                let done = LockedBox(false)
                enabling.value = Task {
                    defer { done.value = true }
                    return try await enabler.client.enableOfflineAccess(options: Self.biometric)
                }
                // Long enough for the enable to finish, unless it waits for
                // this write.
                let deadline = Date().addingTimeInterval(2)
                while !done.value, Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
            }
            await device.client.offlineStore.setStorageProvider(writes)

            _ = try await device.client.renewOfflineGrantOnline(options: Self.withPin)
            let enable = try XCTUnwrap(enabling.value, why)
            let result = try await enable.value
            XCTAssertEqual(result, EnableOfflineAccessResult(enabled: true, method: "largeBlob"), why)
            XCTAssertEqual(device.grant?.method, "largeBlob", why)
            let copy = await storeCopy(device)
            XCTAssertEqual(copy?.method, "largeBlob", "\(why): the copy describes the stored grant")
            XCTAssertEqual(copy?.token, device.grant?.token, why)

            await device.client.authController.awaitPendingPersistence()
            let launch = AuthController(
                appId: app.appId,
                apiUrl: TestConfig.httpUrl,
                logger: Logger(level: .error),
                offlineStore: device.client.offlineStore,
                emitter: EventEmitter(),
                refreshProxy: nil,
                persistConfig: AuthConfig(persistJwtInStorage: false, storageKeyPrefix: app.appId),
                autoUnlockOfflineOnInit: false,
                keychain: keychain
            )
            launch.setTransport(RecordingTransport { _ in throw URLError(.cannotConnectToHost) })
            await launch.tryRestoreSession()
            XCTAssertNil(launch.getUserId(), "\(why): an offline launch needs the biometric grant")
            launch.destroy()
        }
    }

    /// The grant store holds one grant per device, whoever's it is.
    func testARenewalByAnotherUserLeavesAPinGrant() async throws {
        let device = await makeDevice()
        _ = try await device.client.enableOfflineAccess(options: Self.withPin)
        let stored = device.bytes
        signIn(device, as: other)
        let renewed = try await device.client.renewOfflineGrantOnline()
        XCTAssertFalse(renewed)
        XCTAssertEqual(device.bytes, stored)
    }

    func testAPinGrantTheGrantStoreRefusesLeavesTheEarlierGrantUsable() async throws {
        let device = await makeDevice()
        _ = try await device.client.enableOfflineAccess()
        let stored = device.bytes
        device.keychain.saveError = KeychainError.saveFailed(errSecNotAvailable)
        do {
            _ = try await device.client.enableOfflineAccess(options: Self.withPin)
            XCTFail("the save fails")
        } catch is KeychainError {}
        XCTAssertEqual(device.bytes, stored)
        let copy = await storeCopy(device)
        XCTAssertEqual(copy?.method, "signed")
        let unlocked = try await device.client.unlockOffline()
        XCTAssertTrue(unlocked)
    }

    // MARK: - 2. Retention

    func testAGrantEnabledWithPreserveOnSignOutFalseIsRemovedByAPlainLogout() async throws {
        for (method, base) in Self.protections {
            for preserve in [false, true, nil] as [Bool?] {
                let why = "\(method), preserveOnSignOut \(String(describing: preserve))"
                let device = await makeDevice()
                var options = base
                options.retention = OfflineRetentionOptions(preserveOnSignOut: preserve)
                _ = try await device.client.enableOfflineAccess(options: options)
                XCTAssertTrue(device.keychain.exists(key: "grant"), why)
                let prompts = device.keychain.loadCount

                try await device.client.logout()
                XCTAssertEqual(device.keychain.exists(key: "grant"), preserve != false, why)
                XCTAssertEqual(device.keychain.loadCount, prompts, "\(why): a sign-out shows no prompt")
                XCTAssertEqual(device.revoked.value, preserve == false ? 1 : 0, why)
                let copy = await storeCopy(device)
                XCTAssertEqual(copy != nil, preserve != false, why)
                XCTAssertNil(device.client.offlineIdentity, why)
            }
        }
    }

    func testTheRetentionPolicyOutlivesTheClientAndARenewalAndEndsWithTheNextEnable() async throws {
        let keychain = MemoryGrantKeychain()
        let first = await makeDevice(keychain: keychain)
        _ = try await first.client.enableOfflineAccess(options: EnableOfflineAccessOptions(
            preferBiometric: true, retention: OfflineRetentionOptions(preserveOnSignOut: false)
        ))

        // Another client over the same grant store, as after a relaunch.
        let second = await makeDevice(keychain: keychain)
        let renewed = try await second.client.renewOfflineGrantOnline(options: Self.biometric)
        XCTAssertTrue(renewed)
        try await second.client.logout()
        XCTAssertFalse(keychain.exists(key: "grant"), "the renewed grant keeps the policy")

        signIn(second, as: user)
        _ = try await second.client.enableOfflineAccess(options: EnableOfflineAccessOptions(
            retention: OfflineRetentionOptions(preserveOnSignOut: false)
        ))
        _ = try await second.client.enableOfflineAccess()
        try await second.client.logout()
        XCTAssertTrue(keychain.exists(key: "grant"), "a grant enabled again with no retention is kept")
    }

    // MARK: - 3. A change of user

    func testNoGrantIsStoredWhenTheSessionEndsWhileOneIsEnabled() async throws {
        for (method, options) in Self.protections {
            for (name, end) in sessionEnds() {
                let why = "\(method), \(name)"
                let device = await makeDevice()
                device.whileRequested.value = end
                await expectOvertaken(why) { _ = try await device.client.enableOfflineAccess(options: options) }
                XCTAssertNil(device.bytes, "\(why): no grant is stored for anyone")
                let copy = await storeCopy(device)
                XCTAssertNil(copy, why)
                XCTAssertEqual(device.enabled.value, [], why)
                XCTAssertNil(device.client.offlineIdentity, why)
            }
        }
    }

    func testNothingIsRequestedWhenTheSessionEndsWhileThePinIsAsked() async throws {
        for (name, end) in sessionEnds() {
            let device = await makeDevice()
            let client = device.client
            let options = EnableOfflineAccessOptions(allowPinFallback: true, pinProvider: {
                try? await end(client)
                return "4821"
            })
            await expectOvertaken(name) { _ = try await client.enableOfflineAccess(options: options) }
            XCTAssertEqual(device.grantRequests, 0, name)
            XCTAssertNil(device.bytes, name)
        }
    }

    func testARenewalAnswersFalseAndLeavesTheGrantWhenTheSessionEnds() async throws {
        for (method, options) in Self.protections {
            for (name, end) in sessionEnds() {
                let why = "\(method), \(name)"
                let device = await makeDevice()
                _ = try await device.client.enableOfflineAccess(options: options)
                let stored = device.bytes
                device.whileRequested.value = end
                let renewed = try await device.client.renewOfflineGrantOnline(options: options)
                XCTAssertFalse(renewed, why)
                XCTAssertEqual(device.bytes, stored, "\(why): the stored grant is the same bytes")
                let copy = await storeCopy(device)
                XCTAssertEqual(copy?.method, method, why)
                XCTAssertEqual(copy?.expiresAt, device.grant?.expiresAt, "\(why): the copy is the stored grant's")
                XCTAssertEqual(device.renewed.value, 0, why)
            }
        }
    }

    private func expectOvertaken(_ why: String, _ call: () async throws -> Void) async {
        do {
            try await call()
            XCTFail("\(why): the enable stored a grant")
        } catch let error as JsBaoError {
            XCTAssertEqual(error.code, .unavailable, why)
        } catch {
            XCTFail("\(why): \(error)")
        }
    }

    // MARK: - 4. An overtaken Face ID / Touch ID unlock

    func testASignOutOrAnotherSignInDuringTheBiometricPromptInterruptsTheUnlock() async throws {
        for (name, end) in sessionEnds() {
            let device = await makeDevice()
            _ = try await device.client.enableOfflineAccess(options: Self.biometric)
            let prompts = device.keychain.loadCount
            let timedOut = LockedBox(false)
            let client = device.client
            // The read of a biometric item is the prompt: the session ends
            // before the read returns.
            device.keychain.afterLoad = { number in
                guard number == prompts + 1 else { return }
                let done = DispatchSemaphore(value: 0)
                Task.detached {
                    try? await end(client)
                    done.signal()
                }
                if done.wait(timeout: .now() + 10) == .timedOut { timedOut.value = true }
            }
            let unlocked = try await client.unlockOffline()
            XCTAssertFalse(timedOut.value, name)
            XCTAssertFalse(unlocked, name)
            XCTAssertEqual(device.failed.value, ["interrupted"], name)
            XCTAssertEqual(device.unlocked.value, 0, name)
            XCTAssertNil(client.offlineIdentity, name)
            XCTAssertEqual(device.keychain.loadCount, prompts + 1, "\(name): one prompt")
        }
    }

    func testAnotherClientsRevokeDuringTheBiometricPromptInterruptsTheUnlock() async throws {
        let keychain = MemoryGrantKeychain()
        let device = await makeDevice(keychain: keychain, file: "revoked.sqlite")
        let second = await makeDevice(keychain: keychain, file: "revoked.sqlite")
        _ = try await device.client.enableOfflineAccess(options: Self.biometric)
        try await device.client.logout()
        let prompts = keychain.loadCount
        let timedOut = LockedBox(false)
        let client = second.client
        keychain.afterLoad = { number in
            guard number == prompts + 1 else { return }
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                try? await client.revokeOfflineGrant()
                done.signal()
            }
            if done.wait(timeout: .now() + 10) == .timedOut { timedOut.value = true }
        }
        let unlocked = try await device.client.unlockOffline()
        XCTAssertFalse(timedOut.value)
        XCTAssertFalse(unlocked)
        XCTAssertEqual(device.failed.value, ["interrupted"])
        XCTAssertNil(device.client.offlineIdentity)
    }

    func testABiometricUnlockPromptsOnce() async throws {
        let device = await makeDevice()
        _ = try await device.client.enableOfflineAccess(options: Self.biometric)
        try await device.client.logout()
        let prompts = device.keychain.loadCount
        let unlocked = try await device.client.unlockOffline()
        XCTAssertTrue(unlocked)
        XCTAssertEqual(device.keychain.loadCount, prompts + 1)
        XCTAssertEqual(device.client.offlineIdentity?.method, "largeBlob")
        XCTAssertEqual(device.client.offlineIdentity?.userId, user.userId)
    }

    // MARK: - 5. No usable biometrics and no PIN fallback

    func testPreferBiometricAloneWithNoUsableBiometricsRequestsNothingAndKeepsTheStoredGrant() async throws {
        let device = await makeDevice()
        device.keychain.biometricsUsable = false
        let unavailable = EnableOfflineAccessResult(enabled: false, reason: "biometric_unavailable")
        let first = try await device.client.enableOfflineAccess(options: Self.biometric)
        XCTAssertEqual(first, unavailable)
        XCTAssertNil(device.bytes)

        _ = try await device.client.enableOfflineAccess(options: Self.withPin)
        let stored = try XCTUnwrap(device.bytes)
        let requests = device.grantRequests
        let again = try await device.client.enableOfflineAccess(options: Self.biometric)
        XCTAssertEqual(again, unavailable)
        XCTAssertEqual(device.bytes, stored)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(device.grantRequests, requests, "nothing is requested")
        XCTAssertEqual(device.enabled.value, ["pin"])
        let renewed = try await device.client.renewOfflineGrantOnline(options: Self.biometric)
        XCTAssertFalse(renewed)
        XCTAssertEqual(device.bytes, stored)
    }

    // MARK: - 6. The result's method

    func testTheEnableResultNamesTheProtectionStored() async throws {
        let device = await makeDevice()
        for (method, options) in Self.protections {
            let result = try await device.client.enableOfflineAccess(options: options)
            XCTAssertEqual(result, EnableOfflineAccessResult(enabled: true, method: method))
        }
        device.keychain.biometricsUsable = false
        var fallback = Self.withPin
        fallback.preferBiometric = true
        let result = try await device.client.enableOfflineAccess(options: fallback)
        XCTAssertEqual(result, EnableOfflineAccessResult(enabled: true, method: "pin"))
        XCTAssertEqual(device.grant?.method, "pin")
    }
}

/// A store over a real one that runs `beforeWrite` once, before the next
/// write of the offline grant's copy.
private final class GrantWriteHook: StorageProvider, @unchecked Sendable {
    private let base: StorageProvider
    private let beforeWrite: LockedBox<(@Sendable () async -> Void)?>

    init(_ base: StorageProvider, beforeWrite: @escaping @Sendable () async -> Void) {
        self.base = base
        self.beforeWrite = LockedBox(beforeWrite)
    }

    func initialize(namespace: String) async throws { try await base.initialize(namespace: namespace) }
    func close() async { await base.close() }
    func isReady() -> Bool { base.isReady() }
    func get<T: Codable>(store: String, key: String) async throws -> StorageRecord<T>? {
        try await base.get(store: store, key: key)
    }
    func put<T: Codable>(store: String, key: String, value: T, metadata: [String: String]?) async throws {
        if store == OfflineStore.storeGrants,
           let hook = beforeWrite.withValue({ (held: inout (@Sendable () async -> Void)?) -> (@Sendable () async -> Void)? in
               defer { held = nil }
               return held
           }) {
            await hook()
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

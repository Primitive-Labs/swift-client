import XCTest
@testable import JsBaoClient

/// An offline launch resumes the last signed-in user (#7192): the cases a
/// live service cannot produce deterministically. Write ordering on the
/// persistence chain, retry counting past the backoff cap, aged or
/// hand-written slots, a stored grant from an older build and a Keychain
/// read that fails need a scripted transport and a grant store the test
/// controls; the success criteria are proved against the test service in
/// `OfflineLaunchLiveTests`.
///
/// Every controller runs over a real SQLite file, so what one controller
/// writes is what the next one launched over the same file reads. The only
/// fault a responder injects is a connection failure, except where a refresh
/// answer is the case under test.
final class OfflineLaunchHermeticTests: XCTestCase {
    private var directories: [String] = []
    private var providers: [StorageProvider] = []
    private var controllers: [AuthController] = []

    private static let appId = "offline-launch-app"
    private static let namespace = "main"

    override func tearDown() async throws {
        for controller in controllers { controller.destroy() }
        controllers.removeAll()
        for provider in providers { await provider.close() }
        providers.removeAll()
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories.removeAll()
    }

    // MARK: - Helpers

    /// A JWT whose payload carries the nested user claim the server issues.
    static func token(_ userId: String, exp: TimeInterval = Date().timeIntervalSince1970 + 1800,
                      iat: TimeInterval = Date().timeIntervalSince1970) -> String {
        let payload: [String: Any] = ["user": ["userId": userId, "email": "\(userId)@example.com"], "exp": exp, "iat": iat]
        let data = try! JSONSerialization.data(withJSONObject: payload)
        let b64 = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "h.\(b64).s"
    }

    static let unreachable: @Sendable (RecordedRequest) async throws -> TransportResponse = { _ in
        throw URLError(.cannotConnectToHost)
    }

    static func answered(_ status: Int, _ json: String) -> TransportResponse {
        TransportResponse(status: status, headers: ["Content-Type": "application/json"], body: Data(json.utf8))
    }

    private func makeStore() async -> (OfflineStore, SQLiteStorageProvider) {
        let directory = NSTemporaryDirectory() + "jsbao-7192-\(UUID().uuidString.prefix(8))/"
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let sqlite = SQLiteStorageProvider(path: directory + "app.sqlite")
        try? await sqlite.initialize(namespace: "auth:\(Self.appId):\(Self.namespace)")
        providers.append(sqlite)
        let store = OfflineStore()
        await store.setStorageProvider(sqlite)
        await store.setAuthStorageProvider(sqlite)
        return (store, sqlite)
    }

    private func makeController(
        store: OfflineStore,
        persist: Bool = false,
        autoUnlock: Bool = true,
        keychain: MemoryGrantKeychain = MemoryGrantKeychain(),
        emitter: EventEmitter = EventEmitter(),
        responder: @escaping @Sendable (RecordedRequest) async throws -> TransportResponse = unreachable
    ) -> (controller: AuthController, transport: RecordingTransport) {
        let controller = AuthController(
            appId: Self.appId,
            apiUrl: "http://localhost:8787",
            logger: Logger(level: .error),
            offlineStore: store,
            emitter: emitter,
            refreshProxy: nil,
            persistConfig: AuthConfig(persistJwtInStorage: persist, storageKeyPrefix: Self.namespace),
            autoUnlockOfflineOnInit: autoUnlock,
            keychain: keychain
        )
        let transport = RecordingTransport(responder: responder)
        controller.setTransport(transport)
        controllers.append(controller)
        return (controller, transport)
    }

    private func slot(_ store: OfflineStore) async -> LastUserSlot {
        await store.loadLastUser(appId: Self.appId, namespace: Self.namespace)
    }

    private func writeSlot(_ store: OfflineStore, _ record: LastUserRecord) async throws {
        try await store.persistLastUser(appId: Self.appId, namespace: Self.namespace, record: record)
    }

    private func grant(_ userId: String, method: String = "signed", expiresIn: TimeInterval = 86_400) -> OfflineGrant {
        OfflineGrant(
            key: "grant", userId: userId, appId: Self.appId, rootDocId: nil, email: nil, name: nil,
            expiresAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(expiresIn)), method: method,
            token: "signed-grant"
        )
    }

    /// Store a grant as `enableOfflineAccess` does: in the grant store and as
    /// the offline store's copy.
    private func storeGrant(_ grant: OfflineGrant, keychain: MemoryGrantKeychain, store: OfflineStore) async throws {
        try keychain.save(key: "grant", data: JSONEncoder().encode(grant), requireBiometric: false)
        try await store.putGrant(appId: Self.appId, userId: grant.userId, key: "grant", record: grant)
    }

    private func refreshes(_ transport: RecordingTransport) -> Int { transport.calls(to: "/auth/refresh").count }

    // MARK: - Behavior 27

    func testASignInWritesTheActiveRecordAndLogoutReplacesItWithTheEndedMarker() async throws {
        let (store, _) = await makeStore()
        let (controller, _) = makeController(store: store) { call in
            if call.path == "/auth/logout" { return Self.answered(200, #"{"success":true}"#) }
            throw URLError(.cannotConnectToHost)
        }
        let before = Date().timeIntervalSince1970 * 1000
        controller.updateToken(Self.token("u-27"))
        await controller.awaitPendingPersistence()

        guard case .active(let record) = await slot(store) else { return XCTFail("the sign-in wrote an active record") }
        XCTAssertEqual(record.userId, "u-27")
        XCTAssertEqual(record.email, "u-27@example.com")
        let at = try XCTUnwrap(record.lastOnlineAt)
        XCTAssertGreaterThanOrEqual(at, before - 1000)
        XCTAssertLessThanOrEqual(at, Date().timeIntervalSince1970 * 1000 + 1000)

        try await controller.logout(wipeLocal: false)
        await controller.awaitPendingPersistence()
        guard case .ended(let ended) = await slot(store) else { return XCTFail("logout() left an ended marker") }
        XCTAssertEqual(ended.cause, "logout")
        XCTAssertEqual(ended.userId, "u-27")
        let signedOut = try await store.loadSignedOutRecord(appId: Self.appId, namespace: Self.namespace)
        XCTAssertNotNil(signedOut, "the signed-out record was written with the marker")
    }

    // MARK: - Behavior 30

    func testAnExpiredPersistedJwtWithNoSlotResumesTheUserItNamesAndWritesTheRecord() async throws {
        let (store, _) = await makeStore()
        let storedAt = Date().addingTimeInterval(-3600)
        let expired = Self.token("u-30", exp: Date().timeIntervalSince1970 - 600, iat: Date().timeIntervalSince1970 - 2400)
        try await store.persistJwt(appId: Self.appId, namespace: Self.namespace, record: PersistedJwtRecord(
            key: "session", token: expired,
            expiresAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(-600)),
            storedAt: ISO8601DateFormatter().string(from: storedAt), userId: "u-30", version: 1
        ))
        let (controller, transport) = makeController(store: store, persist: true)
        await controller.tryRestoreSession()
        await controller.awaitPendingPersistence()

        XCTAssertEqual(refreshes(transport), 1, "the refresh was tried")
        XCTAssertEqual(controller.getUserId(), "u-30")
        XCTAssertTrue(controller.isAuthenticated())
        XCTAssertNil(controller.getToken())
        XCTAssertEqual(controller.getOfflineIdentity()?.method, "lastUser")
        guard case .active(let record) = await slot(store) else { return XCTFail("an active record was derived") }
        XCTAssertEqual(record.userId, "u-30")
        XCTAssertEqual(try XCTUnwrap(record.lastOnlineAt) / 1000, storedAt.timeIntervalSince1970, accuracy: 1)
        let persisted = try await store.loadPersistedJwt(appId: Self.appId, namespace: Self.namespace)
        XCTAssertNotNil(persisted, "the expired record is kept after a network failure")
    }

    func testAPersistedRecordWithNoUserIdAndNoStoredTimeResumesFromTheTokensClaims() async throws {
        let (store, _) = await makeStore()
        let iat = (Date().timeIntervalSince1970 - 86_400).rounded()
        let expired = Self.token("u-30b", exp: iat + 1800, iat: iat)
        try await store.persistJwt(appId: Self.appId, namespace: Self.namespace, record: PersistedJwtRecord(
            key: "session", token: expired, expiresAt: nil, storedAt: nil, userId: nil, version: nil
        ))
        let (controller, _) = makeController(store: store, persist: true)
        await controller.tryRestoreSession()
        await controller.awaitPendingPersistence()

        XCTAssertEqual(controller.getUserId(), "u-30b")
        guard case .active(let record) = await slot(store) else { return XCTFail("an active record was derived") }
        XCTAssertEqual(record.lastOnlineAt, iat * 1000, "dated from the token's iat")
    }

    // MARK: - Behavior 32

    func testASignedOutRecordStillWinsOverAnActiveRecord() async throws {
        let (store, _) = await makeStore()
        try await store.persistSignedOutRecord(
            appId: Self.appId, namespace: Self.namespace,
            record: SignedOutRecord(version: 1, signedOutAt: ISO8601DateFormatter().string(from: Date()))
        )
        try await writeSlot(store, .active(userId: "u-32"))
        let (controller, transport) = makeController(store: store)
        await controller.tryRestoreSession()

        XCTAssertNil(controller.getUserId(), "the launch is signed out")
        XCTAssertFalse(controller.isAuthenticated())
        XCTAssertEqual(refreshes(transport), 0, "no refresh was sent")
    }

    // MARK: - Behavior 34

    func testWithAUserKnownAndNoTokenTheRefreshIsRetriedPastTheCap() async throws {
        let (store, _) = await makeStore()
        try await writeSlot(store, .active(userId: "u-34"))
        let (controller, transport) = makeController(store: store)
        controller.refreshBackoffBaseMs = 25
        controller.refreshBackoffCapMs = 100
        await controller.tryRestoreSession()
        XCTAssertEqual(controller.getUserId(), "u-34", "the launch resumed")

        // The old rule allowed the launch refresh and two retries (25 + 50 ms)
        // before it took the client offline at the 100 ms cap.
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertGreaterThanOrEqual(refreshes(transport), 6, "the refresh kept being retried past the cap")
        XCTAssertEqual(controller.getNetworkMode(), .auto, "the mode stayed auto")
        XCTAssertEqual(controller.getUserId(), "u-34", "a network failure keeps the identity")
    }

    // MARK: - Behavior 37 and the window's edges

    func testAnActiveRecordOlderThanSevenDaysWithNoGrantIsNotHonoured() async throws {
        let (store, _) = await makeStore()
        let aged = LastUserRecord.active(userId: "u-37", lastOnlineAt: Date().addingTimeInterval(-8 * 86_400))
        try await writeSlot(store, aged)
        let (controller, _) = makeController(store: store)
        await controller.tryRestoreSession()

        XCTAssertNil(controller.getUserId(), "an 8-day-old record is not honoured")
        let slotNow = await slot(store); XCTAssertEqual(slotNow, .active(aged), "the record stays")

        // Control: six days old resumes.
        let (store2, _) = await makeStore()
        try await writeSlot(store2, .active(userId: "u-37", lastOnlineAt: Date().addingTimeInterval(-6 * 86_400)))
        let (control, _) = makeController(store: store2)
        await control.tryRestoreSession()
        XCTAssertEqual(control.getUserId(), "u-37")
    }

    // MARK: - Behavior 41

    func testABiometricGrantWhoseKeychainReadFailsLeavesTheLaunchSignedOut() async throws {
        let (store, _) = await makeStore()
        try await writeSlot(store, .active(userId: "u-41"))
        let keychain = MemoryGrantKeychain()
        try await storeGrant(grant("u-41", method: "largeBlob"), keychain: keychain, store: store)
        keychain.loadError = KeychainError.biometricCancelled
        let emitter = EventEmitter()
        let failed = LockedBox<[String]>([])
        let sub = emitter.subscribe(OfflineAuthFailedEvent.self) { event in failed.withValue { $0.append(event.reason) } }
        defer { sub.cancel() }
        let (controller, _) = makeController(store: store, keychain: keychain, emitter: emitter)
        await controller.tryRestoreSession()

        XCTAssertNil(controller.getUserId(), "the record does not stand in for a protected grant")
        XCTAssertFalse(controller.isAuthenticated())
        XCTAssertEqual(failed.value, ["biometric_cancelled"])
    }

    // MARK: - Behavior 43

    func testUnlockWhileAnotherUsersTokenIsHeldIsRefused() async throws {
        let (store, _) = await makeStore()
        let keychain = MemoryGrantKeychain()
        try await storeGrant(grant("u-grant"), keychain: keychain, store: store)
        let emitter = EventEmitter()
        let failed = LockedBox<[String]>([])
        let sub = emitter.subscribe(OfflineAuthFailedEvent.self) { event in failed.withValue { $0.append(event.reason) } }
        defer { sub.cancel() }
        let (controller, _) = makeController(store: store, keychain: keychain, emitter: emitter)
        controller.updateToken(Self.token("u-token"))

        let unlocked = try await controller.unlockOffline()
        XCTAssertFalse(unlocked)
        XCTAssertEqual(failed.value, ["user_mismatch"])
        XCTAssertEqual(controller.getUserId(), "u-token")
        XCTAssertNil(controller.getOfflineIdentity())
    }

    // MARK: - Behavior 44

    func testAReachabilityRestoreUndoesOnlyTheModeAnUnlockSet() async throws {
        let monitor = FakeConnectivityMonitor(initialValue: true)
        let hold = LaunchHold()
        let client = JsBaoClient(
            options: JsBaoClientOptions(
                apiUrl: "http://127.0.0.1:9", wsUrl: "ws://127.0.0.1:9", appId: Self.appId,
                logLevel: .error, storageConfig: .memory, autoNetwork: true
            ),
            connectivityMonitor: monitor,
            storageSetupHoldForTest: { await hold.wait() }
        )
        let keychain = MemoryGrantKeychain()
        try keychain.save(key: "grant", data: JSONEncoder().encode(grant("u-44")), requireBiometric: false)
        client.authController.replaceKeychainForTesting(keychain)
        let serverAnswers = LockedBox(false)
        let transport = RecordingTransport { call in
            guard call.path == "/auth/refresh" else { throw URLError(.cannotConnectToHost) }
            if serverAnswers.value { return Self.answered(200, #"{"token":"\#(Self.token("u-44"))"}"#) }
            return Self.answered(401, #"{"error":"invalid_refresh_token"}"#)
        }
        client.authController.replaceTransportForTesting(transport)
        hold.release()
        _ = await client.waitForStorageReady(timeout: 10)
        await client.authController.waitForAuthReady()
        XCTAssertFalse(client.isAuthenticated(), "the launch is signed out")

        let unlocked = try await client.unlockOffline()
        XCTAssertTrue(unlocked)
        XCTAssertEqual(client.networkMode, .offline, "the unlock pins offline")
        let refreshesAtUnlock = refreshes(transport)

        serverAnswers.value = true
        monitor.push(false)
        try await Task.sleep(nanoseconds: 250_000_000)
        monitor.push(true)
        try await eventually(timeout: 5, description: "the mode back to auto and a token") {
            client.networkMode == .auto && client.authController.getToken() != nil
        }
        XCTAssertGreaterThan(refreshes(transport), refreshesAtUnlock, "the restore ran the refresh")
        XCTAssertEqual(client.userId, "u-44")

        // The app's own pin is never undone.
        client.setNetworkMode(.offline)
        monitor.push(false)
        try await Task.sleep(nanoseconds: 250_000_000)
        monitor.push(true)
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertEqual(client.networkMode, .offline, "a restore leaves the app's offline pin")
        await client.destroy()
    }

    // MARK: - Behavior 46

    func testAGrantStoredByThePreviousBuildStillDecodesAndUnlocks() async throws {
        let (store, _) = await makeStore()
        let keychain = MemoryGrantKeychain()
        let expiresAt = ISO8601DateFormatter().string(from: Date().addingTimeInterval(86_400))
        let legacy = #"{"key":"grant","userId":"u-46","appId":"\#(Self.appId)","rootDocId":"root-46","expiresAt":"\#(expiresAt)","method":"signed"}"#
        try keychain.save(key: "grant", data: Data(legacy.utf8), requireBiometric: false)
        let (controller, _) = makeController(store: store, keychain: keychain)

        let unlocked = try await controller.unlockOffline()
        XCTAssertTrue(unlocked)
        XCTAssertEqual(controller.getOfflineIdentity()?.rootDocId, "root-46")
        XCTAssertEqual(controller.getUserId(), "u-46")
        XCTAssertTrue(controller.isAuthenticated())
        XCTAssertTrue(controller.getAuthState().offline)
    }

    // MARK: - Edge cases

    func testASignInThatLandsWhileTheLaunchRefreshIsInFlightWins() async throws {
        let (store, _) = await makeStore()
        try await writeSlot(store, .active(userId: "u-old"))
        let release = OneShotRelease()
        let reached = OneShotRelease()
        let (controller, _) = makeController(store: store) { _ in
            await reached.release()
            await release.wait()
            throw URLError(.cannotConnectToHost)
        }
        let launch = Task { await controller.tryRestoreSession() }
        await reached.wait()
        controller.updateToken(Self.token("u-new"))
        await release.release()
        await launch.value
        await controller.awaitPendingPersistence()

        XCTAssertEqual(controller.getUserId(), "u-new")
        XCTAssertNotNil(controller.getToken())
        XCTAssertNil(controller.getOfflineIdentity(), "the resume did not overwrite the sign-in")
        guard case .active(let record) = await slot(store) else { return XCTFail("an active record") }
        XCTAssertEqual(record.userId, "u-new")
    }

    func testAConstructorTokenReplacesAnActiveRecordAndAnEndedMarker() async throws {
        let (store, _) = await makeStore()
        try await writeSlot(store, .active(userId: "u-old"))
        let (first, transport) = makeController(store: store)
        first.bootstrapToken(Self.token("u-ctor"))
        await first.awaitPendingPersistence()
        guard case .active(let record) = await slot(store) else { return XCTFail("an active record") }
        XCTAssertEqual(record.userId, "u-ctor")
        XCTAssertEqual(refreshes(transport), 0, "no resume and no refresh ran")

        try await writeSlot(store, .endedMarker(userId: "u-ctor", cause: "logout"))
        let (second, _) = makeController(store: store)
        second.bootstrapToken(Self.token("u-ctor2"))
        await second.awaitPendingPersistence()
        guard case .active(let next) = await slot(store) else { return XCTFail("the marker became an active record") }
        XCTAssertEqual(next.userId, "u-ctor2")
    }

    func testAnOrdinaryRefreshThatFailsOnTheNetworkKeepsTheOfflineIdentity() async throws {
        let (store, _) = await makeStore()
        try await writeSlot(store, .active(userId: "u-54"))
        let (controller, transport) = makeController(store: store)
        await controller.tryRestoreSession()
        let outcome = await controller.refreshAccessToken(cause: AuthController.httpRequestCause)
        guard case .network = outcome else { return XCTFail("the refresh failed on the network") }
        XCTAssertGreaterThanOrEqual(refreshes(transport), 2)
        XCTAssertEqual(controller.getUserId(), "u-54")
        guard case .active(let record) = await slot(store) else { return XCTFail("the slot is unchanged") }
        XCTAssertEqual(record.userId, "u-54")
    }

    func testARefreshForAnotherUserThanTheOfflineIdentityIsAChangeOfUser() async throws {
        let (store, _) = await makeStore()
        try await writeSlot(store, .active(userId: "u-53"))
        let serverAnswers = LockedBox(false)
        let (controller, _) = makeController(store: store) { call in
            guard serverAnswers.value, call.path == "/auth/refresh" else { throw URLError(.cannotConnectToHost) }
            return Self.answered(200, #"{"token":"\#(Self.token("u-53-other"))"}"#)
        }
        let changes = LockedBox<[String?]>([])
        controller.setIdentityChangedHandler { [weak controller] _, _ in
            changes.withValue { $0.append(controller?.getUserId()) }
        }
        await controller.tryRestoreSession()
        XCTAssertEqual(changes.value, ["u-53"], "the resume bound the offline user")

        serverAnswers.value = true
        let outcome = await controller.refreshAccessToken(cause: "test")
        XCTAssertEqual(outcome, .success)
        XCTAssertEqual(controller.getUserId(), "u-53-other")
        XCTAssertNil(controller.getOfflineIdentity(), "the offline identity ended")
        XCTAssertEqual(changes.value, ["u-53", "u-53-other"], "the other user's token is a change of user")
    }

    func testAFailedAuthStoreReadAtLaunchStillStartsSignedOut() async throws {
        let directory = NSTemporaryDirectory() + "jsbao-7192-\(UUID().uuidString.prefix(8))/"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let sqlite = SQLiteStorageProvider(path: directory + "app.sqlite")
        try await sqlite.initialize(namespace: "auth:\(Self.appId):\(Self.namespace)")
        let failing = SignedOutReadFails(sqlite)
        providers.append(failing)
        let store = OfflineStore()
        await store.setStorageProvider(failing)
        await store.setAuthStorageProvider(failing)
        try await writeSlot(store, .active(userId: "u-58"))
        let (controller, transport) = makeController(store: store)
        await controller.tryRestoreSession()

        XCTAssertNil(controller.getUserId(), "the fail-closed signed-out start is unchanged")
        XCTAssertEqual(refreshes(transport), 0)
    }

    func testLogoutWhileOfflineResumedEndsTheIdentity() async throws {
        let (store, _) = await makeStore()
        try await writeSlot(store, .active(userId: "u-55"))
        let emitter = EventEmitter()
        let states = LockedBox<[Bool]>([])
        let sub = emitter.subscribe(AuthStateEvent.self) { event in states.withValue { $0.append(event.authenticated) } }
        defer { sub.cancel() }
        let (controller, _) = makeController(store: store, emitter: emitter)
        await controller.tryRestoreSession()
        XCTAssertEqual(controller.getUserId(), "u-55")

        try await controller.logout(wipeLocal: false)
        await controller.awaitPendingPersistence()
        XCTAssertNil(controller.getUserId())
        XCTAssertFalse(controller.isAuthenticated())
        XCTAssertEqual(states.value, [true, false], "the resume and the logout each reported the state")
        guard case .ended(let ended) = await slot(store) else { return XCTFail("an ended marker") }
        XCTAssertEqual(ended.userId, "u-55")
        XCTAssertEqual(ended.cause, "logout")
        let signedOut = try await store.loadSignedOutRecord(appId: Self.appId, namespace: Self.namespace)
        XCTAssertNotNil(signedOut)
    }

    /// #7212: a wiping logout deletes the store of the user it signs out. When
    /// no user is known as it starts, that is the last user known, an offline
    /// identity's as much as a token's: never an earlier token user's.
    func testALogoutAfterAnOfflineIdentityEndedSignsOutThatUserNotAnEarlierTokensUser() async throws {
        let (store, _) = await makeStore()
        let keychain = MemoryGrantKeychain()
        let (controller, _) = makeController(store: store, keychain: keychain)
        let signingOut = LockedBox<[String?]>([])
        controller.onLogoutCleanup = { _, user in signingOut.withValue { $0.append(user) } }

        controller.updateToken(Self.token("u-token-a"))
        controller.updateToken(nil)
        XCTAssertNil(controller.getUserId())
        try await storeGrant(grant("u-offline-b"), keychain: keychain, store: store)
        let unlocked = try await controller.unlockOffline()
        XCTAssertTrue(unlocked)
        XCTAssertEqual(controller.getUserId(), "u-offline-b")
        try await controller.revokeOfflineGrant()
        XCTAssertNil(controller.getUserId(), "B's identity ended")

        try await controller.logout(wipeLocal: true)
        XCTAssertEqual(signingOut.value, ["u-offline-b"], "the logout signs out B, the last user known, not A")
    }

    func testAnExplicitUnlockWithAnEndedMarkerSucceedsAndLeavesTheMarker() async throws {
        let (store, _) = await makeStore()
        let marker = LastUserRecord.endedMarker(userId: "u-56", cause: "rejected")
        try await writeSlot(store, marker)
        let keychain = MemoryGrantKeychain()
        try await storeGrant(grant("u-56"), keychain: keychain, store: store)
        let (launched, _) = makeController(store: store, keychain: keychain)
        await launched.tryRestoreSession()
        XCTAssertNil(launched.getUserId(), "the marker keeps the launch signed out")

        let unlocked = try await launched.unlockOffline()
        XCTAssertTrue(unlocked)
        XCTAssertEqual(launched.getUserId(), "u-56")
        await launched.awaitPendingPersistence()
        let slotNow = await slot(store); XCTAssertEqual(slotNow, .ended(marker), "the unlock left the marker")

        let (next, _) = makeController(store: store, keychain: keychain)
        await next.tryRestoreSession()
        XCTAssertNil(next.getUserId(), "the next launch is signed out again")
    }

    func testAnUnreadableSlotLeavesTheLaunchSignedOutAndUnlocksNoGrant() async throws {
        let (store, sqlite) = await makeStore()
        try await sqlite.put(
            store: OfflineStore.storeAuth, key: OfflineStore.lastUserKey(appId: Self.appId, namespace: Self.namespace),
            value: "not a record", metadata: nil
        )
        let keychain = MemoryGrantKeychain()
        try await storeGrant(grant("u-57"), keychain: keychain, store: store)
        let emitter = EventEmitter()
        let unlocked = LockedBox(0)
        let sub = emitter.subscribe(OfflineAuthUnlockedEvent.self) { _ in unlocked.withValue { $0 += 1 } }
        defer { sub.cancel() }
        let (controller, _) = makeController(store: store, keychain: keychain, emitter: emitter)
        await controller.tryRestoreSession()

        let slotNow = await slot(store); XCTAssertEqual(slotNow, .unreadable)
        XCTAssertNil(controller.getUserId())
        XCTAssertEqual(unlocked.value, 0, "no grant was unlocked")
    }

    func testTheMarkerAndALaterSignInKeepTheirOrderOnThePersistenceChain() async throws {
        let (store, _) = await makeStore()
        let (controller, _) = makeController(store: store) { call in
            if call.path == "/auth/logout" { return Self.answered(200, #"{"success":true}"#) }
            throw URLError(.cannotConnectToHost)
        }
        controller.updateToken(Self.token("u-60"))
        try await controller.logout(wipeLocal: false)
        controller.updateToken(Self.token("u-60b"))
        await controller.awaitPendingPersistence()
        guard case .active(let record) = await slot(store) else { return XCTFail("the sign-in's record is the last") }
        XCTAssertEqual(record.userId, "u-60b")
    }

    func testAnExpiredGrantWithAFreshRecordResumesFromTheRecord() async throws {
        let (store, _) = await makeStore()
        try await writeSlot(store, .active(userId: "u-61"))
        let keychain = MemoryGrantKeychain()
        try await storeGrant(grant("u-61", expiresIn: -60), keychain: keychain, store: store)
        let (controller, _) = makeController(store: store, keychain: keychain)
        await controller.tryRestoreSession()
        XCTAssertEqual(controller.getUserId(), "u-61")
        XCTAssertEqual(controller.getOfflineIdentity()?.method, "lastUser")
    }

    func testAnUndecodablePersistedJwtDerivesNothing() async throws {
        let (store, _) = await makeStore()
        try await store.persistJwt(appId: Self.appId, namespace: Self.namespace, record: PersistedJwtRecord(
            key: "session", token: "not-a-jwt", expiresAt: nil, storedAt: nil, userId: nil, version: 1
        ))
        let (controller, _) = makeController(store: store, persist: true)
        await controller.tryRestoreSession()
        await controller.awaitPendingPersistence()
        XCTAssertNil(controller.getUserId(), "nothing to resume")
        let slotNow = await slot(store); XCTAssertEqual(slotNow, .absent, "nothing was derived")

        // A grant an older client stored is unlocked as before (the
        // grant-only start).
        let keychain = MemoryGrantKeychain()
        try await storeGrant(grant("u-62"), keychain: keychain, store: store)
        let (legacy, _) = makeController(store: store, persist: true, keychain: keychain)
        await legacy.tryRestoreSession()
        XCTAssertEqual(legacy.getUserId(), "u-62")
        XCTAssertEqual(legacy.getOfflineIdentity()?.method, "signed")
    }

    /// `enableOfflineAccess` called with nobody signed in stores a grant with
    /// an empty user id. Such a grant names nobody, so neither the launch's
    /// grant-only start nor an explicit `unlockOffline()` makes it an identity.
    func testAGrantThatNamesNoUserIsNeverUnlocked() async throws {
        let (store, _) = await makeStore()
        let keychain = MemoryGrantKeychain()
        try await storeGrant(grant(""), keychain: keychain, store: store)

        let emitter = EventEmitter()
        let unlocked = LockedBox(0)
        let sub = emitter.subscribe(OfflineAuthUnlockedEvent.self) { _ in unlocked.withValue { $0 += 1 } }
        defer { sub.cancel() }

        let (controller, _) = makeController(store: store, keychain: keychain, emitter: emitter)
        await controller.tryRestoreSession()
        XCTAssertNil(controller.getUserId(), "a grant naming no user does not start the launch as anyone")
        XCTAssertFalse(controller.isAuthenticated())
        XCTAssertNil(controller.getOfflineIdentity())

        let explicit = try await controller.unlockOffline()
        XCTAssertFalse(explicit, "an explicit unlock refuses it too")
        XCTAssertNil(controller.getUserId())
        XCTAssertEqual(unlocked.value, 0, "no OfflineAuthUnlockedEvent")
        XCTAssertTrue(keychain.exists(key: "grant"), "the grant is left in place")
    }

    // MARK: - Code review (CSO-7192-009 to 014)

    /// The server writes the grant's expiry as `toISOString()` does, with
    /// milliseconds.
    private static func serverTimestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    /// CSO-7192-009: a grant whose server-shaped expiry has passed, or that
    /// has no expiry, is not unlocked, at launch or explicitly, and an 8-day
    /// record does not stand in for it.
    func testAGrantPastItsServerShapedExpiryOrWithNoExpiryIsNotUnlocked() async throws {
        for expiresAt in [Self.serverTimestamp(Date().addingTimeInterval(-3600)), nil] {
            let (store, _) = await makeStore()
            try await writeSlot(store, .active(userId: "u-c9", lastOnlineAt: Date().addingTimeInterval(-8 * 86_400)))
            let keychain = MemoryGrantKeychain()
            var stale = grant("u-c9")
            stale.expiresAt = expiresAt
            try await storeGrant(stale, keychain: keychain, store: store)
            let emitter = EventEmitter()
            let failed = LockedBox<[String]>([])
            let sub = emitter.subscribe(OfflineAuthFailedEvent.self) { event in failed.withValue { $0.append(event.reason) } }
            defer { sub.cancel() }
            let (controller, _) = makeController(store: store, keychain: keychain, emitter: emitter)
            await controller.tryRestoreSession()
            XCTAssertNil(controller.getUserId(), "expiry \(expiresAt ?? "none"): the launch is signed out")

            let explicit = try await controller.unlockOffline()
            XCTAssertFalse(explicit, "expiry \(expiresAt ?? "none"): an explicit unlock refuses it")
            XCTAssertEqual(failed.value, ["expired"])
            XCTAssertNil(controller.getUserId())
        }

        // Control: a server-shaped expiry still ahead unlocks.
        let (store, _) = await makeStore()
        try await writeSlot(store, .active(userId: "u-c9", lastOnlineAt: Date().addingTimeInterval(-8 * 86_400)))
        let keychain = MemoryGrantKeychain()
        var fresh = grant("u-c9")
        fresh.expiresAt = Self.serverTimestamp(Date().addingTimeInterval(86_400))
        try await storeGrant(fresh, keychain: keychain, store: store)
        let (controller, _) = makeController(store: store, keychain: keychain)
        await controller.tryRestoreSession()
        XCTAssertEqual(controller.getUserId(), "u-c9")
        XCTAssertEqual(controller.getOfflineIdentity()?.method, "signed")
        XCTAssertNotNil(controller.getOfflineGrantStatus().daysLeft, "the server-shaped expiry is read")
    }

    /// CSO-7192-010: with no copy in the offline store, a protected grant of
    /// the record's user still in the Keychain is not stood in for by the
    /// record.
    func testAProtectedGrantOnlyInTheKeychainIsNotStoodInForByTheRecord() async throws {
        // A `pin` grant: never unlocked at launch, and the record is not used.
        do {
            let (store, _) = await makeStore()
            try await writeSlot(store, .active(userId: "u-c10"))
            let keychain = MemoryGrantKeychain()
            try keychain.save(key: "grant", data: JSONEncoder().encode(grant("u-c10", method: "pin")), requireBiometric: false)
            let (controller, _) = makeController(store: store, keychain: keychain)
            await controller.tryRestoreSession()
            XCTAssertNil(controller.getUserId(), "a pin grant with no copy leaves the launch signed out")
            XCTAssertTrue(keychain.exists(key: "grant"))
        }
        // A biometric grant whose read is cancelled.
        do {
            let (store, _) = await makeStore()
            try await writeSlot(store, .active(userId: "u-c10"))
            let keychain = MemoryGrantKeychain()
            try keychain.save(key: "grant", data: JSONEncoder().encode(grant("u-c10", method: "largeBlob")), requireBiometric: true)
            keychain.loadError = KeychainError.biometricCancelled
            let emitter = EventEmitter()
            let failed = LockedBox<[String]>([])
            let sub = emitter.subscribe(OfflineAuthFailedEvent.self) { event in failed.withValue { $0.append(event.reason) } }
            defer { sub.cancel() }
            let (controller, _) = makeController(store: store, keychain: keychain, emitter: emitter)
            await controller.tryRestoreSession()
            XCTAssertNil(controller.getUserId(), "a cancelled biometric read with no copy leaves the launch signed out")
            XCTAssertEqual(failed.value, ["biometric_cancelled"])
        }
        // Control: another user's grant only in the Keychain does not stop
        // the record's user from resuming.
        do {
            let (store, _) = await makeStore()
            try await writeSlot(store, .active(userId: "u-c10"))
            let keychain = MemoryGrantKeychain()
            try keychain.save(key: "grant", data: JSONEncoder().encode(grant("u-c10-other", method: "largeBlob")), requireBiometric: true)
            let (controller, _) = makeController(store: store, keychain: keychain)
            await controller.tryRestoreSession()
            XCTAssertEqual(controller.getUserId(), "u-c10")
            XCTAssertEqual(controller.getOfflineIdentity()?.method, "lastUser")
        }
    }

    /// CSO-7192-011: the identity the user-scoped stores read (the upload
    /// queue's) names the resumed user, and a same-user token keeps its epoch.
    func testTheUploadIdentityNamesTheResumedUserAndASameUserTokenKeepsItsEpoch() async throws {
        let (store, _) = await makeStore()
        try await writeSlot(store, .active(userId: "u-c11"))
        let (controller, _) = makeController(store: store)
        let before = controller.identity()
        XCTAssertNil(before.userId)
        await controller.tryRestoreSession()

        let resumed = controller.identity()
        XCTAssertEqual(resumed.userId, "u-c11", "the resumed user")
        XCTAssertNil(resumed.token)
        XCTAssertNotEqual(resumed.epoch, before.epoch, "the resume is a change of user")

        controller.updateToken(Self.token("u-c11"))
        let refreshed = controller.identity()
        XCTAssertEqual(refreshed.userId, "u-c11")
        XCTAssertNotNil(refreshed.token)
        XCTAssertEqual(refreshed.epoch, resumed.epoch, "the same user's token keeps the epoch")

        controller.updateToken(Self.token("u-c11-other"))
        XCTAssertNotEqual(controller.identity().epoch, refreshed.epoch, "another user's token changes it")
    }

    /// CSO-7192-012: a refresh that succeeds after an explicit unlock puts
    /// back the mode the unlock replaced, with no reachability change.
    func testARefreshThatSucceedsAfterAnUnlockPutsBackTheModeItReplaced() async throws {
        let monitor = FakeConnectivityMonitor(initialValue: true)
        let hold = LaunchHold()
        let client = JsBaoClient(
            options: JsBaoClientOptions(
                apiUrl: "http://127.0.0.1:9", wsUrl: "ws://127.0.0.1:9", appId: Self.appId,
                logLevel: .error, storageConfig: .memory, autoNetwork: true
            ),
            connectivityMonitor: monitor,
            storageSetupHoldForTest: { await hold.wait() }
        )
        let keychain = MemoryGrantKeychain()
        try keychain.save(key: "grant", data: JSONEncoder().encode(grant("u-c12")), requireBiometric: false)
        client.authController.replaceKeychainForTesting(keychain)
        let serverAnswers = LockedBox(false)
        let transport = RecordingTransport { call in
            guard call.path == "/auth/refresh" else { throw URLError(.cannotConnectToHost) }
            if serverAnswers.value { return Self.answered(200, #"{"token":"\#(Self.token("u-c12"))"}"#) }
            return Self.answered(401, #"{"error":"invalid_refresh_token"}"#)
        }
        client.authController.replaceTransportForTesting(transport)
        hold.release()
        _ = await client.waitForStorageReady(timeout: 10)
        await client.authController.waitForAuthReady()

        let unlocked = try await client.unlockOffline()
        XCTAssertTrue(unlocked)
        XCTAssertEqual(client.networkMode, .offline)

        serverAnswers.value = true
        let outcome = await client.authController.refreshAccessToken(cause: "test")
        XCTAssertEqual(outcome, .success)
        try await eventually(timeout: 5, description: "the mode back to auto") { client.networkMode == .auto }
        XCTAssertEqual(client.userId, "u-c12")
        await client.destroy()
    }

    /// CSO-7192-013: an app-supplied null token ends an offline identity
    /// whatever cause it names.
    func testANullTokenNamedLogoutStillEndsTheOfflineIdentity() async throws {
        let (store, _) = await makeStore()
        try await writeSlot(store, .active(userId: "u-c13"))
        let (controller, _) = makeController(store: store)
        await controller.tryRestoreSession()
        XCTAssertEqual(controller.getUserId(), "u-c13")

        controller.updateToken(nil, cause: "logout")
        await controller.awaitPendingPersistence()
        XCTAssertNil(controller.getUserId())
        XCTAssertFalse(controller.isAuthenticated())
        XCTAssertNil(controller.getOfflineIdentity())
        XCTAssertFalse(controller.getAuthState().offline)
        guard case .ended(let ended) = await slot(store) else { return XCTFail("an ended marker") }
        XCTAssertEqual(ended.userId, "u-c13")
    }

    /// CSO-7192-014: a resumed last user is not a grant.
    func testAResumedLastUserIsNotReportedAsAGrant() async throws {
        let (store, _) = await makeStore()
        try await writeSlot(store, .active(userId: "u-c14"))
        let (controller, _) = makeController(store: store)
        await controller.tryRestoreSession()
        XCTAssertEqual(controller.getOfflineIdentity()?.method, "lastUser")

        let status = controller.getOfflineGrantStatus()
        XCTAssertFalse(status.available, "no grant was ever enabled")
        XCTAssertEqual(status.available, controller.isOfflineGrantAvailable())
        XCTAssertNil(status.method)
    }
}

/// A grant store in memory, standing in for the Keychain. `loadError` makes
/// every read throw it, as a cancelled Face ID prompt does.
final class MemoryGrantKeychain: OfflineGrantKeychain, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: (data: Data, biometric: Bool, owner: String?)] = [:]
    private var _loadError: Error?

    var loadError: Error? {
        get { lock.withLock { _loadError } }
        set { lock.withLock { _loadError = newValue } }
    }

    private var _biometricsUsable = true
    private var _savedRequiringBiometric: Bool?

    /// Whether this device could ask for a biometric (#7621).
    var biometricsUsable: Bool {
        get { lock.withLock { _biometricsUsable } }
        set { lock.withLock { _biometricsUsable = newValue } }
    }

    /// The `requireBiometric` of the last save.
    var savedRequiringBiometric: Bool? { lock.withLock { _savedRequiringBiometric } }

    private var _saveError: Error?

    /// Every save throws this, storing nothing.
    var saveError: Error? {
        get { lock.withLock { _saveError } }
        set { lock.withLock { _saveError = newValue } }
    }

    func save(key: String, data: Data, requireBiometric: Bool, owner: String?) throws {
        try lock.withLock {
            if let error = _saveError { throw error }
            items[key] = (data, requireBiometric, owner)
            _savedRequiringBiometric = requireBiometric
        }
    }

    private var _afterLoad: (@Sendable (_ loadNumber: Int) -> Void)?
    private var loads = 0

    /// How often a stored item was read: each read of a biometric item is a
    /// Face ID / Touch ID prompt on a device.
    var loadCount: Int { lock.withLock { loads } }

    /// Run after each read, outside this keychain's lock, with the read's
    /// number (1 for the first), after the value it returns was taken.
    var afterLoad: (@Sendable (_ loadNumber: Int) -> Void)? {
        get { lock.withLock { _afterLoad } }
        set { lock.withLock { _afterLoad = newValue } }
    }

    func load(key: String) throws -> Data? {
        let (data, number, hook): (Data?, Int, (@Sendable (Int) -> Void)?) = try lock.withLock {
            if let error = _loadError { throw error }
            loads += 1
            return (items[key]?.data, loads, _afterLoad)
        }
        hook?(number)
        return data
    }

    func loadWithoutPrompt(key: String) throws -> Data? {
        if lock.withLock({ items[key]?.biometric == true }) { throw KeychainError.loadFailed(errSecInteractionNotAllowed) }
        return try load(key: key)
    }

    func owner(key: String) throws -> String? {
        try lock.withLock {
            if let error = _loadError { throw error }
            return items[key]?.owner
        }
    }

    func delete(key: String) throws {
        lock.withLock { items[key] = nil }
    }

    func exists(key: String) -> Bool {
        lock.withLock { items[key] != nil }
    }
}

/// One-shot async release for holding a scripted response.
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

/// A store over a real one whose reads of the signed-out record throw.
private final class SignedOutReadFails: StorageProvider, @unchecked Sendable {
    private let base: StorageProvider
    init(_ base: StorageProvider) { self.base = base }

    func initialize(namespace: String) async throws { try await base.initialize(namespace: namespace) }
    func close() async { await base.close() }
    func isReady() -> Bool { base.isReady() }
    func get<T: Codable>(store: String, key: String) async throws -> StorageRecord<T>? {
        if key.hasPrefix("signed-out:") { throw URLError(.cannotOpenFile) }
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

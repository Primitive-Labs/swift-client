import XCTest
@testable import JsBaoClient

/// Unlocking a PIN-protected offline grant (#7211): the cases that send no
/// request a service answers. Every stored record is either a JSON literal (a
/// grant in the shape an earlier build stored, or a malformed one) or made by
/// the production `OfflineGrant.pinWrapped(claims:pin:)`, and the transport
/// only refuses the connection, as in `OfflineLaunchHermeticTests`. Enabling,
/// renewing and unlocking what a real enable stored are proved against the
/// test service in `OfflinePinGrantLiveTests`.
final class OfflinePinGrantHermeticTests: XCTestCase {
    private var directories: [String] = []
    private var providers: [StorageProvider] = []
    private var controllers: [AuthController] = []

    private static let appId = "offline-pin-app"
    private static let namespace = "main"
    private static let pin = "4821"

    override func tearDown() async throws {
        for controller in controllers { controller.destroy() }
        controllers.removeAll()
        for provider in providers { await provider.close() }
        providers.removeAll()
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories.removeAll()
    }

    // MARK: - Vehicle

    private func makeStore() async -> OfflineStore {
        let directory = NSTemporaryDirectory() + "jsbao-7211-\(UUID().uuidString.prefix(8))/"
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let sqlite = SQLiteStorageProvider(path: directory + "app.sqlite")
        try? await sqlite.initialize(namespace: "auth:\(Self.appId):\(Self.namespace)")
        providers.append(sqlite)
        let store = OfflineStore()
        await store.setStorageProvider(sqlite)
        await store.setAuthStorageProvider(sqlite)
        return store
    }

    /// What one controller emitted.
    final class Events: @unchecked Sendable {
        let failed = LockedBox<[String]>([])
        let unlocked = LockedBox<[String]>([])
        let states = LockedBox<[AuthStateEvent]>([])
        var subscriptions: [EventSubscription] = []
        /// Held here: the controller holds its emitter weakly.
        let emitter: EventEmitter

        init(_ emitter: EventEmitter) {
            self.emitter = emitter
            subscriptions = [
                emitter.subscribe(OfflineAuthFailedEvent.self) { [failed] e in failed.withValue { $0.append(e.reason) } },
                emitter.subscribe(OfflineAuthUnlockedEvent.self) { [unlocked] e in unlocked.withValue { $0.append(e.userId) } },
                emitter.subscribe(AuthStateEvent.self) { [states] e in states.withValue { $0.append(e) } },
            ]
        }
    }

    private func makeController(
        store: OfflineStore, keychain: MemoryGrantKeychain
    ) -> (controller: AuthController, events: Events, transport: RecordingTransport) {
        let emitter = EventEmitter()
        let events = Events(emitter)
        let controller = AuthController(
            appId: Self.appId,
            apiUrl: "http://localhost:8787",
            logger: Logger(level: .error),
            offlineStore: store,
            emitter: emitter,
            refreshProxy: nil,
            persistConfig: AuthConfig(persistJwtInStorage: false, storageKeyPrefix: Self.namespace),
            autoUnlockOfflineOnInit: true,
            keychain: keychain
        )
        let transport = RecordingTransport(responder: OfflineLaunchHermeticTests.unreachable)
        controller.setTransport(transport)
        controllers.append(controller)
        return (controller, events, transport)
    }

    private static func iso(_ offset: TimeInterval) -> String {
        ISO8601DateFormatter().string(from: Date().addingTimeInterval(offset))
    }

    /// The full claims of a grant, as the server answers them.
    private func claims(_ userId: String, expiresIn: TimeInterval = 86_400) -> OfflineGrant {
        OfflineGrant(
            key: "grant", userId: userId, appId: Self.appId, rootDocId: "root-\(userId)",
            email: "\(userId)@example.com", name: "Name \(userId)",
            expiresAt: Self.iso(expiresIn), method: "pin", token: "h.grant-\(userId).s"
        )
    }

    private func wrapped(_ userId: String, pin: String = OfflinePinGrantHermeticTests.pin, expiresIn: TimeInterval = 86_400) throws -> OfflineGrant {
        try XCTUnwrap(OfflineGrant.pinWrapped(claims: claims(userId, expiresIn: expiresIn), pin: pin))
    }

    /// Store a PIN-protected grant as an enable does: the sealed record in
    /// the Keychain and its clear part as the offline store's copy.
    @discardableResult
    private func storeWrapped(_ record: OfflineGrant, keychain: MemoryGrantKeychain, store: OfflineStore?) async throws -> Data {
        let data = try JSONEncoder().encode(record)
        try keychain.save(key: "grant", data: data, requireBiometric: false)
        if let store {
            try await store.putGrant(appId: Self.appId, userId: record.userId, key: "grant", record: record.pinHeader)
        }
        return data
    }

    /// A `pin` grant in the shape a build before this change stored it:
    /// every claim in clear and no wrapping.
    private func legacyPinJson(_ userId: String) -> String {
        #"{"key":"grant","userId":"\#(userId)","appId":"\#(Self.appId)","rootDocId":"root-\#(userId)","email":"\#(userId)@example.com","expiresAt":"\#(Self.iso(86_400))","method":"pin","token":"h.legacy.s"}"#
    }

    private func storeLegacyPin(_ userId: String, keychain: MemoryGrantKeychain, store: OfflineStore) async throws {
        let json = legacyPinJson(userId)
        try keychain.save(key: "grant", data: Data(json.utf8), requireBiometric: false)
        let grant = try JSONDecoder().decode(OfflineGrant.self, from: Data(json.utf8))
        try await store.putGrant(appId: Self.appId, userId: userId, key: "grant", record: grant)
    }

    /// Make the offline store's copy of the grant unreadable: a row that does
    /// not decode as a grant.
    private func makeStoreCopyUnreadable(_ store: OfflineStore, userId: String) async throws {
        try await store.putGrant(appId: Self.appId, userId: userId, key: "grant", record: claims(userId))
        let provider = try XCTUnwrap(providers.last)
        try await provider.put(store: OfflineStore.storeGrants, key: "grant", value: ["unexpected": 1], metadata: nil)
        guard case .unreadable = await store.lookupGrant() else { return XCTFail("the store's copy should be unreadable") }
    }

    /// A provider that answers `pin` and counts how often it was asked.
    private func provider(_ pin: String, asked: LockedBox<Int>) -> @Sendable () async -> String {
        { asked.withValue { $0 += 1 }; return pin }
    }

    private func writeSlot(_ store: OfflineStore, _ record: LastUserRecord) async throws {
        try await store.persistLastUser(appId: Self.appId, namespace: Self.namespace, record: record)
    }

    // MARK: - Behavior 6

    func testTheRightPinUnlocksTheSealedIdentityAndReportsIt() async throws {
        let store = await makeStore()
        let keychain = MemoryGrantKeychain()
        try await storeWrapped(try wrapped("u-6"), keychain: keychain, store: store)
        let (controller, events, _) = makeController(store: store, keychain: keychain)
        let asked = LockedBox(0)

        let unlocked = try await controller.unlockOffline(pinProvider: provider(Self.pin, asked: asked))
        XCTAssertTrue(unlocked)
        XCTAssertEqual(asked.value, 1, "the provider is asked once")
        let identity = try XCTUnwrap(controller.getOfflineIdentity())
        XCTAssertEqual(identity.userId, "u-6")
        XCTAssertEqual(identity.method, "pin")
        XCTAssertEqual(identity.email, "u-6@example.com", "the sealed email")
        XCTAssertEqual(identity.name, "Name u-6", "the sealed name")
        XCTAssertEqual(identity.rootDocId, "root-u-6", "the sealed rootDocId")
        XCTAssertEqual(controller.getUserId(), "u-6")
        XCTAssertTrue(controller.isAuthenticated())
        XCTAssertEqual(events.unlocked.value, ["u-6"])
        XCTAssertEqual(events.failed.value, [])
        let state = try XCTUnwrap(events.states.value.last)
        XCTAssertTrue(state.authenticated)
        XCTAssertTrue(state.offline)
        XCTAssertEqual(state.userId, "u-6")
        XCTAssertEqual(controller.getOfflineGrantStatus().method, "pin")
    }

    // MARK: - Behavior 7

    func testAWrongPinIsRefusedAndChangesNothingAndTheRightOneThenUnlocks() async throws {
        let store = await makeStore()
        let keychain = MemoryGrantKeychain()
        let stored = try await storeWrapped(try wrapped("u-7"), keychain: keychain, store: store)
        let (controller, events, _) = makeController(store: store, keychain: keychain)
        let asked = LockedBox(0)

        let wrong = try await controller.unlockOffline(pinProvider: provider("4822", asked: asked))
        XCTAssertFalse(wrong)
        XCTAssertEqual(asked.value, 1)
        XCTAssertEqual(events.failed.value, ["pin_incorrect"])
        XCTAssertEqual(events.unlocked.value, [])
        XCTAssertEqual(events.states.value.count, 0, "no AuthStateEvent")
        XCTAssertNil(controller.getOfflineIdentity())
        XCTAssertNil(controller.getUserId())
        XCTAssertEqual(try keychain.load(key: "grant"), stored, "the stored grant is unchanged byte for byte")

        let right = try await controller.unlockOffline(pinProvider: provider(Self.pin, asked: asked))
        XCTAssertTrue(right)
        XCTAssertEqual(controller.getUserId(), "u-7")
    }

    // MARK: - Behavior 8

    func testUnlockWithNoProviderOnAPinGrantIsRefusedAsPinRequired() async throws {
        let store = await makeStore()
        let keychain = MemoryGrantKeychain()
        let stored = try await storeWrapped(try wrapped("u-8"), keychain: keychain, store: store)
        let (controller, events, _) = makeController(store: store, keychain: keychain)

        let unlocked = try await controller.unlockOffline()
        XCTAssertFalse(unlocked)
        XCTAssertEqual(events.failed.value, ["pin_required"])
        XCTAssertEqual(events.unlocked.value, [])
        XCTAssertEqual(events.states.value.count, 0)
        XCTAssertNil(controller.getOfflineIdentity())
        XCTAssertEqual(try keychain.load(key: "grant"), stored)
    }

    // MARK: - Behavior 9 (pin) and edge case 1

    func testAPinGrantAnEarlierBuildStoredIsNeverUnlocked() async throws {
        let store = await makeStore()
        try await writeSlot(store, .active(userId: "u-9"))
        let keychain = MemoryGrantKeychain()
        try await storeLegacyPin("u-9", keychain: keychain, store: store)
        let (controller, events, _) = makeController(store: store, keychain: keychain)

        await controller.tryRestoreSession()
        XCTAssertNil(controller.getUserId(), "the launch stays signed out")
        XCTAssertEqual(events.unlocked.value, [])

        let unlocked = try await controller.unlockOffline()
        XCTAssertFalse(unlocked)
        XCTAssertEqual(events.failed.value, ["pin_unverified"])
        XCTAssertTrue(keychain.exists(key: "grant"), "the grant is still stored")

        // Edge case 1: with a provider, refused the same way and never asked.
        let asked = LockedBox(0)
        let withPin = try await controller.unlockOffline(pinProvider: provider(Self.pin, asked: asked))
        XCTAssertFalse(withPin)
        XCTAssertEqual(asked.value, 0, "the provider is never asked")
        XCTAssertEqual(events.failed.value, ["pin_unverified", "pin_unverified"])
        XCTAssertNil(controller.getOfflineIdentity())
    }

    // MARK: - Behavior 10 (pin)

    func testAnOfflineLaunchNeverUnlocksAPinProtectedGrant() async throws {
        for copyPresent in [true, false] {
            let store = await makeStore()
            try await writeSlot(store, .active(userId: "u-10"))
            let keychain = MemoryGrantKeychain()
            try await storeWrapped(try wrapped("u-10"), keychain: keychain, store: copyPresent ? store : nil)
            let (controller, events, _) = makeController(store: store, keychain: keychain)
            await controller.tryRestoreSession()
            XCTAssertNil(controller.getUserId(), "signed out (store copy present: \(copyPresent))")
            XCTAssertNil(controller.getOfflineIdentity())
            XCTAssertEqual(events.unlocked.value, [])
            XCTAssertTrue(keychain.exists(key: "grant"))
        }
    }

    // MARK: - Behavior 15

    func testAnAuthAPIBuiltWithTheEarlierArgumentsHasNoPinUnlock() async throws {
        let calls = LockedBox(0)
        let api = AuthAPI(
            getUserId: { nil },
            getToken: { nil },
            isAuthenticated: { false },
            magicLinkVerify: { _ in throw JsBaoError(code: .unavailable) },
            otpVerify: { _, _ in throw JsBaoError(code: .unavailable) },
            getAuthConfig: { throw JsBaoError(code: .unavailable) },
            logout: { _ in },
            enableOfflineAccess: { _ in throw JsBaoError(code: .unavailable) },
            unlockOffline: { calls.withValue { $0 += 1 }; return true },
            getOfflineGrantStatus: { OfflineGrantStatus(available: false, expiresAt: nil, daysLeft: nil, method: nil) },
            renewOfflineGrant: { _ in false },
            revokeOfflineGrant: { _ in },
            hasOfflineGrantStored: { false }
        )
        let unlocked = try await api.unlockOffline()
        XCTAssertTrue(unlocked)
        XCTAssertEqual(calls.value, 1, "unlockOffline() calls the closure it was given")

        let asked = LockedBox(0)
        do {
            _ = try await api.unlockOffline(pinProvider: provider(Self.pin, asked: asked))
            XCTFail("an unwired PIN unlock throws")
        } catch let error as JsBaoError {
            XCTAssertTrue(error.message.contains("not wired on this AuthAPI instance"), error.message)
        }
        XCTAssertEqual(asked.value, 0, "the provider is not asked")
        XCTAssertEqual(calls.value, 1, "the PIN unlock does not fall back to the no-PIN path")
    }

    // MARK: - Edge case 2

    func testAPinLabelOnOneCopyWithoutWrappingIsRefused() async throws {
        // The store's copy says pin; the Keychain grant is a signed one.
        do {
            let store = await makeStore()
            let keychain = MemoryGrantKeychain()
            var signed = claims("u-e2")
            signed.method = "signed"
            try keychain.save(key: "grant", data: JSONEncoder().encode(signed), requireBiometric: false)
            try await store.putGrant(appId: Self.appId, userId: "u-e2", key: "grant", record: signed.pinHeader)
            let (controller, events, _) = makeController(store: store, keychain: keychain)
            let asked = LockedBox(0)
            let unlocked = try await controller.unlockOffline(pinProvider: provider(Self.pin, asked: asked))
            XCTAssertFalse(unlocked)
            XCTAssertEqual(events.failed.value, ["pin_unverified"])
            XCTAssertEqual(asked.value, 0)
            XCTAssertNil(controller.getOfflineIdentity())
        }
        // The store's copy is a signed one; the Keychain grant says pin with no wrapping.
        do {
            let store = await makeStore()
            let keychain = MemoryGrantKeychain()
            try keychain.save(key: "grant", data: Data(legacyPinJson("u-e2b").utf8), requireBiometric: false)
            var signed = claims("u-e2b")
            signed.method = "signed"
            try await store.putGrant(appId: Self.appId, userId: "u-e2b", key: "grant", record: signed)
            let (controller, events, _) = makeController(store: store, keychain: keychain)
            let unlocked = try await controller.unlockOffline(pinProvider: provider(Self.pin, asked: LockedBox(0)))
            XCTAssertFalse(unlocked)
            XCTAssertEqual(events.failed.value, ["pin_unverified"])
        }
    }

    // MARK: - Edge case 3

    func testWithTheStoreCopyAbsentOrUnreadableTheRightPinStillUnlocks() async throws {
        do {
            let store = await makeStore()
            let keychain = MemoryGrantKeychain()
            try await storeWrapped(try wrapped("u-e3"), keychain: keychain, store: nil)
            let (controller, _, _) = makeController(store: store, keychain: keychain)
            let unlocked = try await controller.unlockOffline(pinProvider: provider(Self.pin, asked: LockedBox(0)))
            XCTAssertTrue(unlocked, "store copy absent")
            XCTAssertEqual(controller.getUserId(), "u-e3")
        }
        do {
            let store = await makeStore()
            let keychain = MemoryGrantKeychain()
            try await storeWrapped(try wrapped("u-e3b"), keychain: keychain, store: nil)
            try await makeStoreCopyUnreadable(store, userId: "u-e3b")
            let (controller, _, _) = makeController(store: store, keychain: keychain)
            let unlocked = try await controller.unlockOffline(pinProvider: provider(Self.pin, asked: LockedBox(0)))
            XCTAssertTrue(unlocked, "store copy unreadable")
            XCTAssertEqual(controller.getUserId(), "u-e3b")
        }
    }

    // MARK: - Edge cases 4 and 5

    func testAnExpiredGrantAndAnotherUsersTokenAreRefusedBeforeThePinIsAsked() async throws {
        do {
            let store = await makeStore()
            let keychain = MemoryGrantKeychain()
            try await storeWrapped(try wrapped("u-e4", expiresIn: -60), keychain: keychain, store: store)
            let (controller, events, _) = makeController(store: store, keychain: keychain)
            let asked = LockedBox(0)
            let unlocked = try await controller.unlockOffline(pinProvider: provider(Self.pin, asked: asked))
            XCTAssertFalse(unlocked)
            XCTAssertEqual(events.failed.value, ["expired"])
            XCTAssertEqual(asked.value, 0)
        }
        do {
            let store = await makeStore()
            let keychain = MemoryGrantKeychain()
            try await storeWrapped(try wrapped("u-e5"), keychain: keychain, store: store)
            let (controller, events, _) = makeController(store: store, keychain: keychain)
            controller.updateToken(OfflineLaunchHermeticTests.token("u-e5-other"))
            let asked = LockedBox(0)
            let unlocked = try await controller.unlockOffline(pinProvider: provider(Self.pin, asked: asked))
            XCTAssertFalse(unlocked)
            XCTAssertEqual(events.failed.value, ["user_mismatch"])
            XCTAssertEqual(asked.value, 0)
            XCTAssertEqual(controller.getUserId(), "u-e5-other")
            XCTAssertNil(controller.getOfflineIdentity())
        }
    }

    // MARK: - Edge cases 6 and 7

    /// Ask for the PIN, hold the answer until `during` ran, then answer the
    /// right PIN.
    private func unlockHeld(
        _ controller: AuthController, during: @escaping @Sendable () async throws -> Void
    ) async throws -> Bool {
        let asked = Gate()
        let answer = Gate()
        let pin = Self.pin
        async let result = controller.unlockOffline(pinProvider: {
            await asked.open()
            await answer.wait()
            return pin
        })
        await asked.wait()
        try await during()
        await answer.open()
        return try await result
    }

    func testASignOutATokenOrARevokeWhileThePinIsAskedInterruptsTheUnlock() async throws {
        let actions: [(String, @Sendable (AuthController) async throws -> Void)] = [
            ("logout", { try await $0.logout(options: LogoutOptions()) }),
            ("token", { $0.updateToken(OfflineLaunchHermeticTests.token("u-e6")) }),
            ("revoke", { try await $0.revokeOfflineGrant() }),
        ]
        for (name, action) in actions {
            let store = await makeStore()
            let keychain = MemoryGrantKeychain()
            try await storeWrapped(try wrapped("u-e6"), keychain: keychain, store: store)
            let (controller, events, _) = makeController(store: store, keychain: keychain)
            let unlocked = try await unlockHeld(controller) { try await action(controller) }
            XCTAssertFalse(unlocked, name)
            XCTAssertEqual(events.failed.value.last, "interrupted", name)
            XCTAssertEqual(events.unlocked.value, [], name)
            XCTAssertNil(controller.getOfflineIdentity(), name)
        }
    }

    /// A revocation that runs after the unlock's final read of the record and
    /// finishes before the unlock installs the identity: the unlock does not
    /// put back the identity the revocation removed.
    func testARevokeAfterTheFinalRecordReadInterruptsTheUnlock() async throws {
        let store = await makeStore()
        let keychain = MemoryGrantKeychain()
        try await storeWrapped(try wrapped("u-e6r"), keychain: keychain, store: store)
        let (controller, events, _) = makeController(store: store, keychain: keychain)
        let asked = LockedBox(false)
        let fired = LockedBox(false)
        let revokeTimedOut = LockedBox(false)
        // The first read after the PIN was asked is the commit's own: the
        // value it returns was taken before the revocation below runs.
        keychain.afterLoad = { [controller] _ in
            guard asked.value, !fired.value else { return }
            fired.withValue { $0 = true }
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                try? await controller.revokeOfflineGrant()
                done.signal()
            }
            if done.wait(timeout: .now() + 10) == .timedOut { revokeTimedOut.withValue { $0 = true } }
        }
        let pin = Self.pin
        let unlocked = try await controller.unlockOffline(pinProvider: {
            asked.withValue { $0 = true }
            return pin
        })
        XCTAssertTrue(fired.value, "the revocation ran after the final read")
        XCTAssertFalse(revokeTimedOut.value, "the revocation finished before the commit")
        XCTAssertFalse(unlocked)
        XCTAssertEqual(events.failed.value, ["interrupted"])
        XCTAssertEqual(events.unlocked.value, [])
        XCTAssertNil(controller.getOfflineIdentity(), "the revoked identity is not installed")
        XCTAssertNil(controller.getUserId())
        XCTAssertFalse(keychain.exists(key: "grant"))
    }

    func testAStoredGrantReplacedWhileThePinIsAskedInterruptsTheUnlock() async throws {
        let store = await makeStore()
        let keychain = MemoryGrantKeychain()
        try await storeWrapped(try wrapped("u-e7"), keychain: keychain, store: store)
        let (controller, events, _) = makeController(store: store, keychain: keychain)
        let replacement = try wrapped("u-e7")
        let unlocked = try await unlockHeld(controller) {
            try keychain.save(key: "grant", data: JSONEncoder().encode(replacement), requireBiometric: false)
        }
        XCTAssertFalse(unlocked)
        XCTAssertEqual(events.failed.value, ["interrupted"])
        XCTAssertNil(controller.getOfflineIdentity())
        XCTAssertNil(controller.getUserId())
    }

    // MARK: - Edge case 8

    func testAClearPartEditedAfterSealingIsRefusedAsInvalid() async throws {
        let edits: [(String, (inout OfflineGrant) -> Void)] = [
            ("expiresAt", { $0.expiresAt = Self.iso(30 * 86_400) }),
            ("userId", { $0.userId = "u-e8-other" }),
        ]
        for (name, edit) in edits {
            let store = await makeStore()
            let keychain = MemoryGrantKeychain()
            var record = try wrapped("u-e8")
            edit(&record)
            try await storeWrapped(record, keychain: keychain, store: store)
            let (controller, events, _) = makeController(store: store, keychain: keychain)
            let asked = LockedBox(0)
            let unlocked = try await controller.unlockOffline(pinProvider: provider(Self.pin, asked: asked))
            XCTAssertFalse(unlocked, name)
            XCTAssertEqual(asked.value, 1, name)
            XCTAssertEqual(events.failed.value, ["invalid_grant"], name)
            XCTAssertNil(controller.getOfflineIdentity(), name)
        }
    }

    // MARK: - Edge case 9

    func testAWrappingThatDoesNotDecodeIsRefusedAsInvalidBeforeThePinIsAsked() async throws {
        let edits: [(String, (inout OfflineGrant) -> Void)] = [
            ("salt", { $0.pin?.saltB64 = "!!not base64!!" }),
            ("wrapped IV", { $0.pin?.wrappedDek.ivB64 = "%%%" }),
            ("wrapped key", { $0.pin?.wrappedDek.ctB64 = "a" }),
            ("IV", { $0.ivB64 = "***" }),
            ("ciphertext", { $0.ciphertextB64 = "?" }),
            ("zero iterations", { $0.pin?.iterations = 0 }),
            ("iterations above the ceiling", { $0.pin?.iterations = OfflinePinCipher.maxIterations + 1 }),
        ]
        for (name, edit) in edits {
            let store = await makeStore()
            let keychain = MemoryGrantKeychain()
            var record = try wrapped("u-e9")
            edit(&record)
            XCTAssertTrue(record.isPinWrapped, name)
            try await storeWrapped(record, keychain: keychain, store: store)
            let (controller, events, _) = makeController(store: store, keychain: keychain)
            let asked = LockedBox(0)
            let unlocked = try await controller.unlockOffline(pinProvider: provider(Self.pin, asked: asked))
            XCTAssertFalse(unlocked, name)
            XCTAssertEqual(asked.value, 0, "\(name): the provider is never asked")
            XCTAssertEqual(events.failed.value, ["invalid_grant"], name)
            XCTAssertTrue(keychain.exists(key: "grant"), name)
        }
    }

    // MARK: - The status of a grant an unlock refused (#7754)

    /// A grant an unlock refused as one that can never be opened is not
    /// available to its signed-in user, until another is read; a wrong PIN or
    /// none refuses only that unlock.
    func testAGrantRefusedAsInvalidStopsBeingAvailable() async throws {
        let service = "com.primitive.\(Self.appId).offline"
        defer { OfflineGrantCoordinator.forgetForTesting(service: service) }
        let user = "u-7754"
        let good = try wrapped(user)
        var salt = good, expiry = good, unwrapped = good
        salt.pin?.saltB64 = "!!not base64!!"
        expiry.expiresAt = Self.iso(30 * 86_400)
        unwrapped.pin = nil
        let encoder = JSONEncoder()
        var forms: [(name: String, data: Data, reason: String)] = [
            ("a salt that does not decode", try encoder.encode(salt), "invalid_grant"),
            ("an expiry edited after sealing", try encoder.encode(expiry), "invalid_grant"),
            ("no wrapping", try encoder.encode(unwrapped), "pin_unverified"),
            ("a signed grant under a copy that says pin", try encoder.encode(with(claims(user)) { $0.method = "signed" }), "pin_unverified"),
        ]
        forms += malformedPinRecords(user).map { ($0.0, Data($0.1.utf8), "pin_unverified") }

        for (name, data, reason) in forms {
            OfflineGrantCoordinator.forgetForTesting(service: service)
            let store = await makeStore()
            let keychain = MemoryGrantKeychain()
            try await storeWrapped(good, keychain: keychain, store: store)
            let (controller, events, _) = makeController(store: store, keychain: keychain)
            controller.updateToken(OfflineLaunchHermeticTests.token(user))
            await controller.readStoredGrant()
            for answer in ["0000", ""] {
                let unlocked = try await controller.unlockOffline(pinProvider: provider(answer, asked: LockedBox(0)))
                XCTAssertFalse(unlocked, name)
                XCTAssertTrue(controller.getOfflineGrantStatus().available, "\(name): after a wrong PIN")
            }

            try keychain.save(key: "grant", data: data, requireBiometric: false)
            let refused = try await controller.unlockOffline(pinProvider: provider(Self.pin, asked: LockedBox(0)))
            XCTAssertFalse(refused, name)
            XCTAssertEqual(events.failed.value, ["pin_incorrect", "pin_incorrect", reason], name)
            XCTAssertFalse(controller.getOfflineGrantStatus().available, name)
            XCTAssertNil(controller.getOfflineGrantStatus().expiresAt, name)
            XCTAssertFalse(controller.isOfflineGrantAvailable(), name)
            XCTAssertTrue(controller.hasOfflineGrantStored(), name)
            // A launch's read of the copy does not bring it back.
            await controller.readStoredGrant()
            XCTAssertFalse(controller.isOfflineGrantAvailable(), name)

            try await storeWrapped(good, keychain: keychain, store: store)
            let unlocked = try await controller.unlockOffline(pinProvider: provider(Self.pin, asked: LockedBox(0)))
            XCTAssertTrue(unlocked, name)
            XCTAssertEqual(controller.getOfflineGrantStatus().expiresAt, good.expiresAt, name)
        }
    }

    private func with(_ grant: OfflineGrant, _ edit: (inout OfflineGrant) -> Void) -> OfflineGrant {
        var edited = grant
        edit(&edited)
        return edited
    }

    // MARK: - Edge case 10

    func testAnEmptyPinIsIncorrectWithNoDerivation() async throws {
        let store = await makeStore()
        let keychain = MemoryGrantKeychain()
        var record = try wrapped("u-e10")
        // A derivation at the ceiling takes seconds; an empty PIN runs none.
        record.pin?.iterations = OfflinePinCipher.maxIterations
        try await storeWrapped(record, keychain: keychain, store: store)
        let (controller, events, _) = makeController(store: store, keychain: keychain)
        let started = Date()
        let unlocked = try await controller.unlockOffline(pinProvider: provider("", asked: LockedBox(0)))
        XCTAssertFalse(unlocked)
        XCTAssertEqual(events.failed.value, ["pin_incorrect"])
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0, "no derivation ran")
    }

    // MARK: - Edge case 13

    func testTwoSealsOfTheSameClaimsDiffer() throws {
        let a = try wrapped("u-e13")
        let b = try wrapped("u-e13")
        XCTAssertNotEqual(a.pin?.saltB64, b.pin?.saltB64)
        XCTAssertNotEqual(a.pin?.wrappedDek.ivB64, b.pin?.wrappedDek.ivB64)
        XCTAssertNotEqual(a.pin?.wrappedDek.ctB64, b.pin?.wrappedDek.ctB64)
        XCTAssertNotEqual(a.ivB64, b.ivB64)
        XCTAssertNotEqual(a.ciphertextB64, b.ciphertextB64)
        // Only the header is in clear.
        for record in [a, b] {
            XCTAssertEqual(record.method, "pin")
            XCTAssertEqual(record.userId, "u-e13")
            XCTAssertNil(record.email)
            XCTAssertNil(record.name)
            XCTAssertNil(record.rootDocId)
            XCTAssertNil(record.token)
            XCTAssertEqual(record.pin?.iterations, 150_000)
        }
    }

    // MARK: - Edge case 14

    func testRevokeRemovesAPinGrantWithNoPinAsked() async throws {
        let store = await makeStore()
        let keychain = MemoryGrantKeychain()
        try await storeWrapped(try wrapped("u-e14"), keychain: keychain, store: store)
        let (controller, _, _) = makeController(store: store, keychain: keychain)
        try await controller.revokeOfflineGrant()
        XCTAssertFalse(keychain.exists(key: "grant"))
        XCTAssertFalse(controller.hasOfflineGrantStored())
        XCTAssertFalse(controller.isOfflineGrantAvailable())
        guard case .absent = await store.lookupGrant() else { return XCTFail("the store's copy is removed") }
    }

    // MARK: - Behavior 16

    /// A `pin` record for `userId` in each malformed form: the wrapping of
    /// the wrong type or incomplete, or a header that does not decode.
    private func malformedPinRecords(_ userId: String) -> [(String, String)] {
        let expires = Self.iso(86_400)
        let head = #""key":"grant","userId":"\#(userId)","method":"pin""#
        let app = #""appId":"\#(Self.appId)""#
        let wrapping = #""ivB64":"AAAAAAAAAAAAAAAA","ciphertextB64":"AAAAAAAAAAAAAAAAAAAAAA""#
        let dek = #""wrappedDek":{"ivB64":"AAAAAAAAAAAAAAAA","ctB64":"AAAAAAAAAAAAAAAAAAAAAA"}"#
        return [
            ("pin a string", #"{\#(head),\#(app),"expiresAt":"\#(expires)","pin":"4821",\#(wrapping)}"#),
            ("pin.iterations a string", #"{\#(head),\#(app),"expiresAt":"\#(expires)","pin":{"saltB64":"AAAA","iterations":"150000",\#(dek)},\#(wrapping)}"#),
            ("wrappedDek missing", #"{\#(head),\#(app),"expiresAt":"\#(expires)","pin":{"saltB64":"AAAA","iterations":150000},\#(wrapping)}"#),
            ("ciphertextB64 a number", #"{\#(head),\#(app),"expiresAt":"\#(expires)","pin":{"saltB64":"AAAA","iterations":150000,\#(dek)},"ivB64":"AAAAAAAAAAAAAAAA","ciphertextB64":42}"#),
            ("appId missing", #"{\#(head),"expiresAt":"\#(expires)","pin":{"saltB64":"AAAA","iterations":150000,\#(dek)},\#(wrapping)}"#),
            ("expiresAt a number", #"{\#(head),\#(app),"expiresAt":1893456000,"pin":{"saltB64":"AAAA","iterations":150000,\#(dek)},\#(wrapping)}"#),
            // A number no Swift numeric type represents: the method must
            // still be read apart from it.
            ("expiresAt an unrepresentable number", #"{\#(head),\#(app),"expiresAt":1e400,"pin":{"saltB64":"AAAA","iterations":150000,\#(dek)},\#(wrapping)}"#),
        ]
    }

    func testAMalformedPinRecordKeepsTheLaunchSignedOutAndIsRefusedOnUnlock() async throws {
        for (form, json) in malformedPinRecords("u-16") {
            for copyUnreadable in [false, true] {
                let label = "\(form), store copy \(copyUnreadable ? "unreadable" : "absent")"
                let store = await makeStore()
                try await writeSlot(store, .active(userId: "u-16"))
                let keychain = MemoryGrantKeychain()
                try keychain.save(key: "grant", data: Data(json.utf8), requireBiometric: false)
                if copyUnreadable { try await makeStoreCopyUnreadable(store, userId: "u-16") }
                let (controller, events, _) = makeController(store: store, keychain: keychain)

                await controller.tryRestoreSession()
                XCTAssertNil(controller.getUserId(), "\(label): the launch stays signed out")
                XCTAssertNil(controller.getOfflineIdentity(), "\(label): the last-user record does not stand in")
                XCTAssertEqual(events.unlocked.value, [], label)

                let asked = LockedBox(0)
                let unlocked = try await controller.unlockOffline(pinProvider: provider(Self.pin, asked: asked))
                XCTAssertFalse(unlocked, label)
                XCTAssertEqual(asked.value, 0, "\(label): the provider is never asked")
                XCTAssertEqual(events.failed.value.last, "pin_unverified", label)
                XCTAssertEqual(try keychain.load(key: "grant"), Data(json.utf8), "\(label): the record is left stored")
            }
        }
    }

    // MARK: - Edge case 17 (pin)

    func testAMalformedPinRecordOfAnotherUserOrARecordThatSaysNoPinBehavesAsBefore() async throws {
        // Another user's malformed pin record: ignored, the last user resumes.
        do {
            let store = await makeStore()
            try await writeSlot(store, .active(userId: "u-17"))
            let keychain = MemoryGrantKeychain()
            let json = try XCTUnwrap(malformedPinRecords("u-17-other").first { $0.0 == "appId missing" }?.1)
            try keychain.save(key: "grant", data: Data(json.utf8), requireBiometric: false)
            let (controller, _, _) = makeController(store: store, keychain: keychain)
            await controller.tryRestoreSession()
            XCTAssertEqual(controller.getUserId(), "u-17")
            XCTAssertEqual(controller.getOfflineIdentity()?.method, "lastUser")
        }
        // A record that does not decode and does not say pin: as before.
        do {
            let store = await makeStore()
            try await writeSlot(store, .active(userId: "u-17b"))
            let keychain = MemoryGrantKeychain()
            try keychain.save(key: "grant", data: Data(#"{"key":"grant","userId":"u-17b","method":"signed"}"#.utf8), requireBiometric: false)
            let (controller, _, _) = makeController(store: store, keychain: keychain)
            await controller.tryRestoreSession()
            XCTAssertEqual(controller.getUserId(), "u-17b")
            XCTAssertEqual(controller.getOfflineIdentity()?.method, "lastUser")
        }
    }

    // MARK: - Behavior 12: a stale store copy

    /// The Keychain holds the signed-in user's PIN-protected grant while the
    /// offline store's copy is a `signed` one (a store write that failed or
    /// was cut short): renewal without a PIN still declines, sends nothing
    /// and keeps the protected grant. The transport only refuses the
    /// connection, so a renewal that went ahead would throw.
    func testRenewalWithAStaleSignedStoreCopyStillKeepsAPinGrant() async throws {
        let store = await makeStore()
        let keychain = MemoryGrantKeychain()
        let stored = try await storeWrapped(try wrapped("u-r12"), keychain: keychain, store: nil)
        var signed = claims("u-r12")
        signed.method = "signed"
        try await store.putGrant(appId: Self.appId, userId: "u-r12", key: "grant", record: signed)
        let (controller, _, transport) = makeController(store: store, keychain: keychain)
        controller.updateToken(OfflineLaunchHermeticTests.token("u-r12"))
        XCTAssertEqual(controller.getUserId(), "u-r12")

        let renewed = try await controller.renewOfflineGrantOnline()
        XCTAssertFalse(renewed)
        XCTAssertEqual(transport.calls(to: "/auth/offline-grant").count, 0, "nothing is requested")
        XCTAssertEqual(try keychain.load(key: "grant"), stored, "the protected grant is kept byte for byte")
    }

    /// A Keychain read that fails does not show that the stored grant is
    /// unprotected, whatever the offline store's copy says: renewal without a
    /// PIN declines, sends nothing and keeps the grant. With a PIN the read
    /// does not matter, so that renewal goes ahead.
    func testRenewalWithAnUnreadableKeychainGrantRequestsNothingAndKeepsIt() async throws {
        for copy in ["pin", "signed", "absent"] {
            let store = await makeStore()
            let keychain = MemoryGrantKeychain()
            let record = try wrapped("u-r12k")
            let stored = try await storeWrapped(record, keychain: keychain, store: copy == "pin" ? store : nil)
            if copy == "signed" {
                var signed = claims("u-r12k")
                signed.method = "signed"
                try await store.putGrant(appId: Self.appId, userId: "u-r12k", key: "grant", record: signed)
            }
            let (controller, _, transport) = makeController(store: store, keychain: keychain)
            controller.updateToken(OfflineLaunchHermeticTests.token("u-r12k"))
            XCTAssertEqual(controller.getUserId(), "u-r12k")

            keychain.loadError = KeychainError.loadFailed(errSecInteractionNotAllowed)
            do {
                let renewed = try await controller.renewOfflineGrantOnline()
                XCTAssertFalse(renewed, "store copy: \(copy)")
            } catch {
                XCTFail("the renewal went ahead to the refused connection (store copy: \(copy)): \(error)")
            }
            XCTAssertEqual(transport.calls(to: "/auth/offline-grant").count, 0, "nothing is requested (store copy: \(copy))")

            let asked = LockedBox(0)
            let withPin = EnableOfflineAccessOptions(allowPinFallback: true, pinProvider: provider(Self.pin, asked: asked))
            _ = try? await controller.renewOfflineGrantOnline(options: withPin)
            XCTAssertEqual(asked.value, 1, "a renewal under a PIN asks for it (store copy: \(copy))")
            XCTAssertEqual(transport.calls(to: "/auth/offline-grant").count, 1, "and is requested (store copy: \(copy))")

            keychain.loadError = nil
            XCTAssertEqual(try keychain.load(key: "grant"), stored, "the protected grant is kept byte for byte (store copy: \(copy))")
        }
    }

    // MARK: - Edge case 15

    func testPreferBiometricWithPinFallbackNeverAsksForThePin() async throws {
        let store = await makeStore()
        let keychain = MemoryGrantKeychain()
        let (controller, _, transport) = makeController(store: store, keychain: keychain)
        let asked = LockedBox(0)
        let options = EnableOfflineAccessOptions(
            preferBiometric: true, allowPinFallback: true, pinProvider: provider(Self.pin, asked: asked)
        )
        do {
            _ = try await controller.enableOfflineAccess(options: options)
            XCTFail("the refused connection fails the enable")
        } catch let error as JsBaoError {
            XCTAssertNotEqual(error.code, .invalidArgument, "not an argument error: \(error)")
        } catch {
            // The connection error itself.
        }
        XCTAssertEqual(transport.calls(to: "/auth/offline-grant").count, 1, "the request was attempted")
        XCTAssertEqual(asked.value, 0, "the provider is never asked")
        XCTAssertFalse(keychain.exists(key: "grant"))
    }
}

/// A one-shot async gate.
private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

import XCTest
@testable import JsBaoClient

/// `offlineGrantStatus` and `isOfflineGrantAvailable()` for a grant an earlier
/// launch stored (#7754): each case seeds the grant store and the offline
/// store's SQLite file with a record, launches a client over them and reads
/// the status. Aged, foreign, older-build and incomplete records cannot be
/// had from a service; what a real enable, renewal and sign-out store is
/// proved in `OfflineGrantStatusLiveTests`.
final class OfflineGrantStatusHermeticTests: XCTestCase {
    private var directory: String!
    private var appId: String!
    private var clients: [JsBaoClient] = []

    private static let day: TimeInterval = 86_400

    override func setUp() async throws {
        // An app of its own per test: clients of one app share what they know
        // of the stored grant.
        appId = "grant-status-\(UUID().uuidString.prefix(8).lowercased())"
        directory = NSTemporaryDirectory() + "jsbao-7754-\(UUID().uuidString.prefix(8))/"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for client in clients { await client.destroy() }
        clients.removeAll()
        if let directory { try? FileManager.default.removeItem(atPath: directory) }
    }

    // MARK: - Vehicle

    private var file: String { directory + "app.sqlite" }

    private func grant(_ userId: String, method: String = "signed", expiresIn: TimeInterval? = 13.5 * day) -> OfflineGrant {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return OfflineGrant(
            key: "grant", userId: userId, appId: appId, rootDocId: "root-1", email: "\(userId)@example.com", name: "Name",
            expiresAt: expiresIn.map { formatter.string(from: Date().addingTimeInterval($0)) }, method: method, token: "h.grant.s"
        )
    }

    /// Store `grant` as an enable leaves it: the record in the grant store
    /// and, unless `copied` is false, the offline store's copy.
    private func seed(_ grant: OfflineGrant, in keychain: MemoryGrantKeychain, copied: Bool = true) async throws {
        var record = grant
        if grant.method == "pin" { record = try XCTUnwrap(OfflineGrant.pinWrapped(claims: grant, pin: "4821")) }
        try await seedRecords(record, copy: copied ? (grant.method == "pin" ? record.pinHeader : record) : nil, in: keychain)
    }

    private func seedRecords(_ record: OfflineGrant, copy: OfflineGrant?, in keychain: MemoryGrantKeychain) async throws {
        try keychain.save(key: "grant", data: JSONEncoder().encode(record), requireBiometric: record.method == "largeBlob")
        guard let copy else { return }
        let sqlite = SQLiteStorageProvider(path: file)
        let store = OfflineStore()
        await store.setStorageProvider(sqlite)
        try await store.putGrant(appId: appId, userId: copy.userId, key: "grant", record: copy)
        await sqlite.close()
    }

    /// Launch the app over the seeded stores, signed in as `userId`.
    private func launch(as userId: String?, keychain: MemoryGrantKeychain) async -> JsBaoClient {
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: "http://127.0.0.1:9", wsUrl: "ws://127.0.0.1:9", appId: appId,
            token: userId.map { OfflineLaunchHermeticTests.token($0) },
            logLevel: .error, storageConfig: .sqlite(directory: file), autoNetwork: false
        ))
        clients.append(client)
        client.authController.replaceKeychainForTesting(keychain)
        let ready = await client.waitForStorageReady(timeout: 15)
        XCTAssertTrue(ready)
        return client
    }

    private func assertAvailable(
        _ client: JsBaoClient, _ grant: OfflineGrant, daysLeft: Int = 13, _ name: String = "", line: UInt = #line
    ) {
        let status = client.offlineGrantStatus
        XCTAssertTrue(status.available, name, line: line)
        XCTAssertEqual(status.expiresAt, grant.expiresAt, name, line: line)
        XCTAssertEqual(status.daysLeft, daysLeft, name, line: line)
        XCTAssertEqual(status.method, grant.method, name, line: line)
        XCTAssertEqual(client.auth.offlineGrantStatus.expiresAt, grant.expiresAt, name, line: line)
        XCTAssertTrue(client.isOfflineGrantAvailable(), name, line: line)
    }

    private func assertUnavailable(_ client: JsBaoClient, stored: Bool, _ name: String = "", line: UInt = #line) {
        let status = client.offlineGrantStatus
        XCTAssertFalse(status.available, name, line: line)
        XCTAssertNil(status.expiresAt, name, line: line)
        XCTAssertNil(status.daysLeft, name, line: line)
        XCTAssertNil(status.method, name, line: line)
        XCTAssertFalse(client.isOfflineGrantAvailable(), name, line: line)
        XCTAssertEqual(client.auth.hasOfflineGrantStored(), stored, "\(name): whether a grant is stored", line: line)
    }

    // MARK: - After a relaunch

    func testARelaunchedOnlineClientAnswersForTheStoredGrantWithNoPrompt() async throws {
        for method in ["signed", "largeBlob", "pin"] {
            let keychain = MemoryGrantKeychain()
            let stored = grant("u-1", method: method)
            try await seed(stored, in: keychain)
            let client = await launch(as: "u-1", keychain: keychain)
            assertAvailable(client, stored, method)
            XCTAssertNil(client.offlineIdentity, "\(method): nothing was unlocked")
            XCTAssertEqual(keychain.loadCount, 0, "\(method): reading a biometric grant's item prompts")
        }
    }

    // MARK: - Not available

    func testAnExpiredGrantOneWithNoExpiryAndAnotherUsersAreNotAvailable() async throws {
        for (name, stored) in [
            ("expired", grant("u-3", expiresIn: -60)),
            ("expired PIN grant", grant("u-3", method: "pin", expiresIn: -60)),
            ("no expiry", grant("u-3", expiresIn: nil)),
            ("another user's", grant("u-other")),
            ("another user's biometric grant", grant("u-other", method: "largeBlob")),
            ("nobody's", grant("")),
        ] {
            let keychain = MemoryGrantKeychain()
            try await seed(stored, in: keychain)
            assertUnavailable(await launch(as: "u-3", keychain: keychain), stored: true, name)
        }
    }

    func testAGrantKeptAtSignOutIsNotAvailableUntilItsUserSignsBackIn() async throws {
        let keychain = MemoryGrantKeychain()
        let stored = grant("u-4")
        try await seed(stored, in: keychain)
        let client = await launch(as: "u-4", keychain: keychain)
        assertAvailable(client, stored)

        try await client.logout()
        assertUnavailable(client, stored: true, "signed out")
        client.updateToken(OfflineLaunchHermeticTests.token("u-other"), cause: "otpVerify")
        assertUnavailable(client, stored: true, "another user signed in")
        client.updateToken(OfflineLaunchHermeticTests.token("u-4"), cause: "otpVerify")
        assertAvailable(client, stored, "back")

        try await client.logout(options: LogoutOptions(revokeOffline: true))
        client.updateToken(OfflineLaunchHermeticTests.token("u-4"), cause: "otpVerify")
        assertUnavailable(client, stored: false, "revoked")
    }

    /// A `pin` grant an earlier build stored with its claims in clear is never
    /// unlocked, and a copy left behind by a Keychain item that is gone (a
    /// device restored from a backup) describes no grant.
    func testAGrantThatCannotBeUnlockedIsNotAvailable() async throws {
        let unprotected = grant("u-5", method: "pin")
        let keychain = MemoryGrantKeychain()
        try await seedRecords(unprotected, copy: unprotected, in: keychain)
        assertUnavailable(await launch(as: "u-5", keychain: keychain), stored: true, "unprotected PIN grant")

        try await seed(grant("u-5"), in: keychain)
        try keychain.delete(key: "grant")
        assertUnavailable(await launch(as: "u-5", keychain: keychain), stored: false, "no Keychain item")
    }

    /// With no copy in the offline store (the app was deleted and installed
    /// again, which keeps the Keychain), whose grant it is shows once it is
    /// unlocked.
    func testAGrantWithNoReadableCopyIsAvailableOnceUnlocked() async throws {
        let keychain = MemoryGrantKeychain()
        let stored = grant("u-6")
        try await seed(stored, in: keychain, copied: false)
        let client = await launch(as: "u-6", keychain: keychain)
        assertUnavailable(client, stored: true, "before the unlock")
        let unlocked = try await client.unlockOffline()
        XCTAssertTrue(unlocked)
        assertAvailable(client, stored, "unlocked")
    }

    func testAnUnlockedGrantStopsBeingAvailableAtItsExpiry() async throws {
        let keychain = MemoryGrantKeychain()
        let stored = grant("u-7", expiresIn: 2)
        try await seed(stored, in: keychain)
        let client = await launch(as: "u-7", keychain: keychain)
        let unlocked = try await client.unlockOffline()
        XCTAssertTrue(unlocked)
        assertAvailable(client, stored, daysLeft: 0)
        try await Task.sleep(nanoseconds: 2_100_000_000)
        assertUnavailable(client, stored: true)
    }
}

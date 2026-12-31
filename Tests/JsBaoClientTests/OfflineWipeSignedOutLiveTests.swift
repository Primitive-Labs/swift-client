import XCTest
@testable import JsBaoClient

/// A wipe with nobody signed in, after a relaunch whose session the test
/// service refused (#7833): `revokeOfflineGrant` with `wipeLocal: true`
/// deletes what the grant's owner stored on the device, and `logout` with
/// `wipeLocal: true` what the last member signed in stored, their local-only
/// db3s included. Each test reads the device again after a further relaunch,
/// over the same SQLite file, with no connection to fetch anything back.
///
/// The refusal is the server's own 401: the relaunch has no token and no
/// refresh cookie.
@available(*, deprecated)
final class OfflineWipeSignedOutLiveTests: XCTestCase {
    private var ctx: TestContext!
    private var app: TestApp!
    private var member: TestUser!
    private var other: TestUser!
    private var directory: String!
    private var keychain: MemoryGrantKeychain!
    private var live: [JsBaoClient] = []

    private static let note = PrimitiveSchema(
        name: "Note", fields: ["id": FieldDescriptor(type: .id), "title": FieldDescriptor(type: .string)]
    )

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        app = try await ctx.createTestApp(name: "swift-7833-wipe")
        member = try await ctx.createTestUser(appId: app.appId)
        other = try await ctx.createTestUser(appId: app.appId)
        keychain = MemoryGrantKeychain()
        directory = NSTemporaryDirectory() + "jsbao-7833-\(UUID().uuidString.prefix(8))/"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for client in live { await client.destroy() }
        live.removeAll()
        if let directory { try? FileManager.default.removeItem(atPath: directory) }
        await ctx?.cleanup()
    }

    // MARK: - Vehicle

    private var dbPath: String { directory + "app.sqlite" }

    /// The next launch, as in a new process unless `inSameProcess`. With no
    /// `user` it has no token and no cookie, so its refresh is answered 401.
    /// `file` names another store than the app's, `persist` keeps the session
    /// for the next launch. `starting` runs before the device's storage is set
    /// up, and `beforeReady` once it is, as the last thing before it is ready.
    private func launch(
        as user: TestUser?, online: Bool = true, file: String? = nil, inSameProcess: Bool = false,
        persist: Bool = false, beforeReady: (@Sendable () async -> Void)? = nil, starting: ((JsBaoClient) async throws -> Void)? = nil
    ) async rethrows -> JsBaoClient {
        if !inSameProcess { OfflineGrantCoordinator.forgetForTesting(service: "com.primitive.\(app.appId).offline") }
        let hold = LaunchHold()
        let client = JsBaoClient(
            options: JsBaoClientOptions(
                apiUrl: TestConfig.httpUrl, wsUrl: TestConfig.wsUrl, appId: app.appId, token: user?.jwt,
                globalAdminAppId: TestConfig.globalAdminAppId,
                wsHeaders: ["X-Global-Admin-App-Id": TestConfig.globalAdminAppId],
                logLevel: .error, storageConfig: .sqlite(directory: file.map { directory + "\($0).sqlite" } ?? dbPath),
                auth: AuthConfig(persistJwtInStorage: persist, storageKeyPrefix: app.appId),
                autoNetwork: online
            ),
            connectivityMonitor: online ? FakeConnectivityMonitor(initialValue: true) : nil,
            storageSetupHoldForTest: { await hold.wait() },
            storageReadyHoldForTest: beforeReady
        )
        live.append(client)
        client.authController.replaceKeychainForTesting(keychain)
        client.registerModels([Self.note])
        defer { hold.release() }
        try await starting?(client)
        hold.release()
        _ = await client.waitForStorageReady(timeout: 15)
        await client.authController.waitForAuthReady()
        return client
    }

    private func quit(_ client: JsBaoClient) async {
        await client.authController.awaitPendingPersistence()
        await client.destroy()
        live.removeAll { $0 === client }
    }

    /// What one member keeps on the device.
    private struct Kept {
        let synced: String
        let localOnly: String
        let document: String
        var db3s: Set<String> { [synced, localOnly] }
        var all: Set<String> { [synced, localOnly, document] }
    }

    /// `user` signs in and stores a db3 the server holds, one that lives only
    /// here and an ordinary document, then quits.
    private func store(as user: TestUser, name: String, grant: Bool) async throws -> Kept {
        let client = await launch(as: user)
        try await waitForConnection(client: client, timeout: 15)
        let created = try await createAdmittedDb3(client, title: "\(name) synced")
        _ = try XCTUnwrap(client.sharedModel("Note")?.member(docId: created.id)).save(id: "n1", values: ["title": .string("one")])
        created.handle.dispose()
        let here = try await client.db3.create(title: "\(name) only here", localOnly: true)
        let document = try await client.createDocument(options: CreateDocumentOptions(title: "\(name) document", localOnly: true))
        if grant { _ = try await client.enableOfflineAccess() }
        let kept = Kept(synced: created.id, localOnly: here.id, document: try XCTUnwrap(document.metadata?["documentId"]?.stringValue))
        await quit(client)
        try await assertStored(kept, by: user, "\(name) before")
        return kept
    }

    /// The launch whose session was refused.
    private func refusedLaunch() async -> JsBaoClient {
        let client = await launch(as: nil)
        XCTAssertNil(client.userId)
        XCTAssertFalse(client.isAuthenticated())
        return client
    }

    /// What `user` finds on the device at a further launch, with no
    /// connection: their db3 copies and the rows that hold their titles.
    private func onDevice(_ user: TestUser) async throws -> (db3s: Set<String>, rows: Set<String>) {
        let client = await launch(as: user, online: false)
        let db3s = Set(try await client.db3.stored().map(\.id))
        let rows = Set(try await client.offlineStore.loadAllMetadata(appId: app.appId, userId: user.userId).map(\.documentId))
        await quit(client)
        return (db3s, rows)
    }

    private func assertStored(_ kept: Kept, by user: TestUser, _ name: String, line: UInt = #line) async throws {
        let found = try await onDevice(user)
        XCTAssertTrue(found.db3s.isSuperset(of: kept.db3s), "\(name): the db3s are kept", line: line)
        XCTAssertTrue(found.rows.isSuperset(of: kept.all), "\(name): the rows are kept", line: line)
    }

    private func assertNothingStored(by user: TestUser, _ name: String, line: UInt = #line) async throws {
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: recordLogStoreFile(dbPath, user.userId)), "\(name): their db3 store is deleted", line: line
        )
        let found = try await onDevice(user)
        XCTAssertEqual(found.db3s, [], "\(name): no db3 is left", line: line)
        XCTAssertEqual(found.rows, [], "\(name): no title is left", line: line)
    }

    /// Hold the wipe as it begins, sign `other` in, and let it go on once the
    /// device's storage is theirs.
    private func signInDuringTheWipe(_ client: JsBaoClient, _ wipe: @escaping @Sendable () async throws -> Void) async throws {
        let hold = LaunchHold()
        let reached = LockedBox(false)
        client.logoutRecordLogWipeHoldForTest = {
            reached.value = true
            await hold.wait()
        }
        let running = Task { try await wipe() }
        do {
            try await eventually(timeout: 15, description: "the wipe to begin") { reached.value }
            client.updateToken(other.jwt)
            let theirs = other.userId
            try await eventually(timeout: 15, description: "the storage to be the incoming member's") {
                client.documentManager.userId == theirs
            }
        } catch {
            hold.release()
            _ = try? await running.value
            throw error
        }
        hold.release()
        try await running.value
        client.logoutRecordLogWipeHoldForTest = nil
        await client.rebindUserScopedStorage()
    }

    // MARK: - revokeOfflineGrant

    func testARevokeThatWipesInARefusedSessionRemovesWhatTheGrantsOwnerStored() async throws {
        let theirs = try await store(as: other, name: "other", grant: false)
        for protection in ["signed", "largeBlob", "pin"] {
            _ = try await store(as: member, name: "member \(protection)", grant: false)
            let signedIn = await launch(as: member)
            let options = protection == "largeBlob"
                ? EnableOfflineAccessOptions(preferBiometric: true)
                : EnableOfflineAccessOptions(allowPinFallback: protection == "pin", pinProvider: { "4821" })
            let enabled = try await signedIn.enableOfflineAccess(options: options)
            XCTAssertEqual(enabled.method, protection)
            await quit(signedIn)

            let client = await refusedLaunch()
            let prompts = keychain.loadCount
            try await client.revokeOfflineGrant(options: RevokeOfflineGrantOptions(wipeLocal: true))
            if protection == "largeBlob" { XCTAssertEqual(keychain.loadCount, prompts, "no Face ID / Touch ID prompt") }
            XCTAssertFalse(client.auth.hasOfflineGrantStored(), protection)
            await quit(client)

            try await assertNothingStored(by: member, protection)
            try await assertStored(theirs, by: other, "\(protection): another member")
        }
    }

    func testARevokeThatWipesWithNoGrantStoredDeletesNothing() async throws {
        let mine = try await store(as: member, name: "member", grant: false)
        let client = await refusedLaunch()
        try await client.revokeOfflineGrant(options: RevokeOfflineGrantOptions(wipeLocal: true))
        await quit(client)
        try await assertStored(mine, by: member, "no grant")
    }

    /// Whose data to wipe is read before the grant goes, so a grant whose
    /// owner cannot be read is left for a later call.
    func testARevokeThatWipesAGrantItCannotReadThrowsAndALaterOneRemovesBoth() async throws {
        _ = try await store(as: member, name: "member", grant: true)
        let client = await refusedLaunch()
        try await client.offlineStore.deleteGrant(appId: app.appId, userId: member.userId, key: "grant")
        keychain.loadError = KeychainError.loadFailed(-25308)
        do {
            try await client.revokeOfflineGrant(options: RevokeOfflineGrantOptions(wipeLocal: true))
            XCTFail("the owner of the grant could not be read")
        } catch {}
        XCTAssertTrue(client.auth.hasOfflineGrantStored(), "nothing was removed")
        keychain.loadError = nil
        try await client.revokeOfflineGrant(options: RevokeOfflineGrantOptions(wipeLocal: true))
        XCTAssertFalse(client.auth.hasOfflineGrantStored())
        await quit(client)
        try await assertNothingStored(by: member, "a later call")
    }

    func testARevokeThatWipesInALiveSessionRemovesLocalOnlyAndSubscribedDb3sToo() async throws {
        let mine = try await store(as: member, name: "member", grant: true)
        let theirs = try await store(as: other, name: "other", grant: false)
        // The signed-in member is the one whose data goes, as in the JS client.
        let client = await launch(as: member)
        try await waitForConnection(client: client, timeout: 15)
        let subscription = try client.db3.subscribe(mine.synced)
        try await subscription.ready()
        let evicted = LockedBox<Set<String>>([])
        let listening = client.eventEmitter.subscribe(Db3EvictedEvent.self) { e in evicted.withValue { _ = $0.insert(e.id) } }
        defer { listening.cancel() }

        try await client.revokeOfflineGrant(options: RevokeOfflineGrantOptions(wipeLocal: true))
        let left = try await client.db3.stored().map(\.id)
        XCTAssertEqual(left, [])
        XCTAssertEqual(evicted.value, mine.db3s)
        XCTAssertEqual(client.userId, member.userId, "the session goes on")
        await quit(client)

        let found = try await onDevice(member)
        XCTAssertEqual(found.db3s, [])
        XCTAssertEqual(found.rows.intersection(mine.all), [])
        try await assertStored(theirs, by: other, "another member")
    }

    /// The same call on `client.auth` wipes the same.
    func testARevokeThatWipesThroughClientAuthRemovesTheMembersDataToo() async throws {
        _ = try await store(as: member, name: "member", grant: true)
        for signedIn in [false, true] {
            if signedIn { _ = try await store(as: member, name: "member again", grant: true) }
            let client = signedIn ? await launch(as: member, online: false) : await refusedLaunch()
            try await client.auth.revokeOfflineGrant(options: RevokeOfflineGrantOptions(wipeLocal: true))
            await quit(client)
            let found = try await onDevice(member)
            XCTAssertEqual(found.db3s, [], "signed in: \(signedIn)")
            XCTAssertEqual(found.rows, [], "signed in: \(signedIn)")
        }
    }

    /// A session unlocked offline stands on the grant, so it ends with it:
    /// its db3 subscriptions end, and what its member stored goes.
    func testARevokeThatWipesInASessionUnlockedOfflineEndsItsSubscriptionsAndRemovesTheMembersData() async throws {
        let theirs = try await store(as: other, name: "other", grant: false)
        let mine = try await store(as: member, name: "member", grant: true)
        let client = await launch(as: nil, online: false)
        if client.userId == nil { _ = try await client.unlockOffline() }
        XCTAssertEqual(client.userId, member.userId)
        for id in mine.db3s { _ = try client.db3.subscribe(id) }
        try await eventually(timeout: 15, description: "the db3s to be bound") {
            mine.db3s.allSatisfy { client.recordLogBinding($0) != nil }
        }

        try await client.revokeOfflineGrant(options: RevokeOfflineGrantOptions(wipeLocal: true))
        XCTAssertNil(client.userId)
        for id in mine.db3s {
            XCTAssertFalse(client._db3Lifecycle.isSubscribed(id), "its subscription ended")
            XCTAssertNil(client.recordLogBinding(id), "nothing of it answers reads")
        }
        await quit(client)
        try await assertNothingStored(by: member, "the member")
        try await assertStored(theirs, by: other, "another member")
    }

    func testAMemberWhoSignsInDuringARevokeThatWipesKeepsWhatTheyStored() async throws {
        let theirs = try await store(as: other, name: "other", grant: false)
        _ = try await store(as: member, name: "member", grant: true)
        let client = await refusedLaunch()
        try await signInDuringTheWipe(client) {
            try await client.revokeOfflineGrant(options: RevokeOfflineGrantOptions(wipeLocal: true))
        }
        XCTAssertEqual(client.userId, other.userId)
        XCTAssertTrue(client.isRecordLogDocument(theirs.synced), "their db3s are bound")
        XCTAssertNotNil(client.documentManager.getLocalMetadata(theirs.localOnly), "their rows are loaded")
        await quit(client)
        try await assertStored(theirs, by: other, "the member who signed in")
        try await assertNothingStored(by: member, "the grant's owner")
    }

    /// A client's store keeps a copy of the grant it enabled, which another
    /// store's enable does not replace: it does not say whose grant is stored.
    func testARevokeThatWipesDoesNotTakeAnOlderCopyForTheGrantsOwner() async throws {
        let mine = try await store(as: member, name: "member", grant: false)
        for preferBiometric in [true, false] {
            let name = preferBiometric ? "biometric" : "signed"
            let options = EnableOfflineAccessOptions(preferBiometric: true)
            let first = await launch(as: member)
            _ = try await first.enableOfflineAccess(options: options)
            await quit(first)
            let elsewhere = await launch(as: other, file: "elsewhere")
            _ = try await elsewhere.enableOfflineAccess(options: EnableOfflineAccessOptions(preferBiometric: preferBiometric))
            await quit(elsewhere)

            let client = await refusedLaunch()
            try await client.revokeOfflineGrant(options: RevokeOfflineGrantOptions(wipeLocal: true))
            XCTAssertFalse(client.auth.hasOfflineGrantStored(), name)
            await quit(client)
            try await assertStored(mine, by: member, "\(name): the member whose grant was replaced")
        }
    }

    /// A biometric grant an earlier build stored does not say whose it is
    /// without a prompt; one that is damaged, or names nobody, never does.
    func testARevokeThatWipesAGrantThatNamesNoOwnerThrowsAndRemovesNothing() async throws {
        let mine = try await store(as: member, name: "member", grant: true)
        let grant = try JSONEncoder().encode(OfflineGrant(key: "grant", userId: member.userId, appId: app.appId, method: "largeBlob"))
        let grants: [(String, Data, Bool)] = [
            ("malformed", Data("not a grant".utf8), false),
            ("no owner", Data(#"{"key":"grant","userId":"","appId":"\#(app.appId)","method":"signed"}"#.utf8), false),
            ("biometric", grant, true),
        ]
        for (name, data, biometric) in grants {
            try keychain.save(key: "grant", data: data, requireBiometric: biometric)
            let client = await refusedLaunch()
            let prompts = keychain.loadCount
            do {
                try await client.revokeOfflineGrant(options: RevokeOfflineGrantOptions(wipeLocal: true))
                XCTFail("\(name): whose grant it is is not known")
            } catch {}
            if biometric { XCTAssertEqual(keychain.loadCount, prompts, "no Face ID / Touch ID prompt") }
            XCTAssertTrue(client.auth.hasOfflineGrantStored(), "\(name): the grant is left")
            await quit(client)
            try await assertStored(mine, by: member, name)

            // Without a wipe it needs no owner.
            let again = await refusedLaunch()
            try await again.revokeOfflineGrant()
            XCTAssertFalse(again.auth.hasOfflineGrantStored(), name)
            await quit(again)
        }
    }

    /// Whose data goes is fixed as the call is made, before it waits for the
    /// device's storage.
    func testAMemberWhoSignsInWhileStorageStartsKeepsWhatTheyStored() async throws {
        let theirs = try await store(as: other, name: "other", grant: false)
        _ = try await store(as: member, name: "member", grant: true)
        let revoking = LockedBox<Task<Void, Error>?>(nil)
        let jwt = other.jwt
        let launched = LockedBox<JsBaoClient?>(nil)
        // They sign in once the launch's own refresh was refused.
        let client = try await launch(as: nil, beforeReady: { launched.value?.updateToken(jwt) }, starting: { client in
            launched.value = client
            revoking.value = Task { try await client.revokeOfflineGrant(options: RevokeOfflineGrantOptions(wipeLocal: true)) }
            try await Task.sleep(nanoseconds: 300_000_000)
        })
        try await revoking.value?.value
        XCTAssertEqual(client.userId, other.userId)
        XCTAssertFalse(client.auth.hasOfflineGrantStored())
        launched.value = nil
        await quit(client)
        try await assertStored(theirs, by: other, "the member who signed in")
        try await assertNothingStored(by: member, "the grant's owner")
    }

    /// A grant stored after the call was made is not the one it is about.
    func testARevokeThatWipesStopsWhenAnotherMembersGrantReplacesTheOneItIsAbout() async throws {
        let theirs = try await store(as: other, name: "other", grant: false)
        let mine = try await store(as: member, name: "member", grant: true)
        let revoking = LockedBox<Task<Void, Error>?>(nil)
        let client = try await launch(as: nil, starting: { [self] client in
            revoking.value = Task { try await client.revokeOfflineGrant(options: RevokeOfflineGrantOptions(wipeLocal: true)) }
            try await Task.sleep(nanoseconds: 300_000_000)
            let elsewhere = await launch(as: other, file: "elsewhere", inSameProcess: true)
            _ = try await elsewhere.enableOfflineAccess()
            await quit(elsewhere)
        })
        do {
            try await revoking.value?.value
            XCTFail("the grant was replaced")
        } catch {}
        XCTAssertTrue(client.auth.hasOfflineGrantStored(), "the other member's grant is left")
        await quit(client)
        try await assertStored(theirs, by: other, "the member whose grant is stored now")
        try await assertStored(mine, by: member, "the member whose grant was replaced")
    }

    /// A session that comes up as the client starts is the one the call was
    /// made in, though nobody was signed in yet.
    func testARevokeThatWipesCalledBeforeTheSessionIsRestoredRemovesItsMembersData() async throws {
        _ = try await store(as: member, name: "member", grant: false)
        await quit(await launch(as: member, persist: true))
        let revoking = LockedBox<Task<Void, Error>?>(nil)
        let client = try await launch(as: nil, persist: true, starting: { client in
            revoking.value = Task { try await client.revokeOfflineGrant(options: RevokeOfflineGrantOptions(wipeLocal: true)) }
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertNil(client.userId)
        })
        try await revoking.value?.value
        XCTAssertEqual(client.userId, member.userId, "the session goes on")
        await quit(client)
        let found = try await onDevice(member)
        XCTAssertEqual(found.db3s, [])
        XCTAssertEqual(found.rows, [])
    }

    /// Right after a change of user the device's storage is still the previous
    /// member's for a moment: a wipe asked for then is the new member's.
    func testARevokeThatWipesDuringAChangeOfUserRemovesTheNewMembersDataOnly() async throws {
        let mine = try await store(as: member, name: "member", grant: false)
        _ = try await store(as: other, name: "other", grant: true)
        let client = await launch(as: member)
        let hold = LaunchHold()
        let reached = LockedBox(false)
        client.userScopeRebindHoldForTest = { _ in
            reached.value = true
            await hold.wait()
        }
        client.updateToken(other.jwt)
        let revoking = Task { try await client.revokeOfflineGrant(options: RevokeOfflineGrantOptions(wipeLocal: true)) }
        do {
            try await eventually(timeout: 15, description: "the change of user to be under way") { reached.value }
        } catch {
            hold.release()
            throw error
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        hold.release()
        try await revoking.value
        client.userScopeRebindHoldForTest = nil
        XCTAssertEqual(client.userId, other.userId)
        await quit(client)
        try await assertStored(mine, by: member, "the member who was signed in before")
        let found = try await onDevice(other)
        XCTAssertEqual(found.db3s, [])
        XCTAssertEqual(found.rows, [])
    }

    // MARK: - logout

    func testALogoutThatWipesInARefusedSessionRemovesWhatTheLastMemberStored() async throws {
        let theirs = try await store(as: other, name: "other", grant: false)
        _ = try await store(as: member, name: "member", grant: false)
        // The refusal was some launches ago: the device still says who was last.
        await quit(await refusedLaunch())
        let client = await refusedLaunch()
        try await client.logout(options: LogoutOptions(wipeLocal: true))
        await quit(client)
        try await assertNothingStored(by: member, "the last member")
        try await assertStored(theirs, by: other, "an earlier member")
    }

    func testALogoutThatWipesOnADeviceWithNoRecordOfTheLastMemberDeletesNobodysData() async throws {
        let mine = try await store(as: member, name: "member", grant: false)
        for (name, record) in [
            ("names nobody", LastUserRecord.endedMarker(userId: nil, cause: "rejected")),
            ("is unreadable", LastUserRecord(version: 99)),
        ] {
            let provider = SQLiteStorageProvider(path: dbPath)
            try await provider.initialize(namespace: "test")
            for key in try await provider.keys(store: OfflineStore.storeAuth) where key.contains("last-user") {
                try await provider.put(store: OfflineStore.storeAuth, key: key, value: record, metadata: nil)
            }
            await provider.close()

            let client = await refusedLaunch()
            try await client.logout(options: LogoutOptions(wipeLocal: true))
            await quit(client)
            // Read without a sign-in, which would name the member again.
            let store = SQLiteStorageProvider(path: dbPath)
            try await store.initialize(namespace: "test")
            let rows = Set(try await store.keys(store: OfflineStore.metadataStore(appId: app.appId, userId: member.userId)))
            await store.close()
            XCTAssertTrue(rows.isSuperset(of: mine.all), "a record that \(name)")
        }
        try await assertStored(mine, by: member, "no record")
    }

    func testAMemberWhoSignsInDuringALogoutThatWipesKeepsWhatTheyStored() async throws {
        let theirs = try await store(as: other, name: "other", grant: false)
        _ = try await store(as: member, name: "member", grant: false)
        for refused in [true, false] {
            let name = refused ? "a refused session" : "a live session"
            if !refused { _ = try await store(as: member, name: "member again", grant: false) }
            let client = refused ? await refusedLaunch() : await launch(as: member)
            try await signInDuringTheWipe(client) { try await client.logout(options: LogoutOptions(wipeLocal: true)) }
            XCTAssertEqual(client.userId, other.userId, name)
            await quit(client)
            try await assertStored(theirs, by: other, "\(name): the member who signed in")
            try await assertNothingStored(by: member, "\(name): the member signed out")
        }
    }

    /// Who a logout signs out is fixed as it is called: a sign-in from the
    /// app's own `AuthLogoutEvent` handler does not make the wipe theirs.
    func testAMemberSignedInByTheLogoutEventsHandlerKeepsWhatTheyStored() async throws {
        let theirs = try await store(as: other, name: "other", grant: false)
        _ = try await store(as: member, name: "member", grant: false)
        let client = await refusedLaunch()
        let jwt = other.jwt
        let listening = client.eventEmitter.subscribe(AuthLogoutEvent.self) { [weak client] _ in client?.updateToken(jwt) }
        defer { listening.cancel() }
        try await client.logout(options: LogoutOptions(wipeLocal: true))
        await quit(client)
        try await assertStored(theirs, by: other, "the member who signed in")
        try await assertNothingStored(by: member, "the last member")
    }
}

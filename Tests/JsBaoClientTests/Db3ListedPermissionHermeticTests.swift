import XCTest
@testable import JsBaoClient

/// #7757 — a document listing that changes the level of a db3 the client
/// holds and has not subscribed to reaches the db3's store, as in the JS client
/// (`upsertServerDocuments`).
///
/// - An upgraded reader's save is accepted, and a downgraded writer's is
///   refused on the device; the `PermissionEvent` is heard once per change.
/// - A listing that lands before the db3's store is bound is applied once it is.
/// - A listing older than a level the server sent meanwhile changes nothing.
/// - The listing read at connect is read by a client that holds only db3s.
/// - A listing names a member's direct grant only: one that lists less than
///   the known level is confirmed with the document's own read.
/// - A listing older than a newer read of the db3 changes nothing.
/// - A `deleted` heard before the bind drops the level a listing brought.
/// - A listing fetched for one user never reaches the next user's db3.
///
/// Server-free: a `LoopbackAPIServer` answers the client's real requests.
@available(*, deprecated)
final class Db3ListedPermissionHermeticTests: XCTestCase {
    typealias H = RecordLogReceiptHarness

    private static let db3Id = "01JD7757L1STEDPERMXXXXXXXX"

    /// The level the server lists the db3 with, and the hold on the shared half of a listing.
    private final class Script: @unchecked Sendable {
        let level = LockedBox<String>("reader")
        /// The level the db3's own read answers with: the listed one while `nil`.
        let effective = LockedBox<String?>(nil)
        /// The hold on the owned half of a listing.
        let ownedHold = LockedBox<H.Gate?>(nil)
        let ownedAsked = LockedBox<Bool>(false)
        let hold = LockedBox<H.Gate?>(nil)
        let asked = LockedBox<Bool>(false)
    }

    private var directories: [String] = []
    private var clients: [JsBaoClient] = []
    private var servers: [LoopbackAPIServer] = []
    private var gates: [H.Gate] = []

    override func tearDown() async throws {
        for gate in gates { gate.open() }
        gates = []
        for client in clients { await client.destroy() }
        clients = []
        for server in servers { server.stop() }
        servers = []
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        try await super.tearDown()
    }

    private func gate() -> H.Gate {
        let gate = H.Gate()
        gates.append(gate)
        return gate
    }

    /// A client that holds the db3 at `level`, bound and never subscribed to.
    private func holding(_ level: DocumentPermission) async throws -> (client: JsBaoClient, script: Script) {
        let script = Script()
        script.level.value = level.rawValue
        let server = try LoopbackAPIServer(deferredResponder: { request, respond in
            switch request.apiPathOnly {
            case "/me/owned-documents":
                let row = #"{"documentId":"\#(Self.db3Id)","title":"Held","permission":"\#(script.level.value)","documentFormat":3}"#
                let answer = #"{"items":[\#(row)],"hasMore":false}"#
                guard let hold = script.ownedHold.value else { return respond(.json(answer)) }
                script.ownedAsked.value = true
                Task {
                    await hold.wait()
                    respond(.json(answer))
                }
            case "/documents/\(Self.db3Id)":
                let level = script.effective.value ?? script.level.value
                respond(.json(#"{"documentId":"\#(Self.db3Id)","title":"Held","permission":"\#(level)","documentFormat":3}"#))
            case "/me/shared-documents":
                guard let hold = script.hold.value else { return respond(.json(#"{"items":[],"hasMore":false}"#)) }
                script.asked.value = true
                Task {
                    await hold.wait()
                    respond(.json(#"{"items":[],"hasMore":false}"#))
                }
            default:
                respond(.status(404, "unscripted path \(request.apiPathOnly)"))
            }
        })
        let apiUrl = try server.start()
        servers.append(server)
        let directory = NSTemporaryDirectory() + "/db3-listed-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: apiUrl, wsUrl: "ws://127.0.0.1:1", appId: "db3-listed-7757",
            token: makeTestJwt(userId: "user-a"), offline: false, logLevel: .none,
            storageConfig: .sqlite(directory: directory + "/store.sqlite"), autoNetwork: false
        ))
        clients.append(client)
        _ = await client.waitForStorageReady()
        client.registerModels([H.schema])
        var row = LocalMetadataEntry(documentId: Self.db3Id)
        row.permission = level.rawValue
        row.lastKnownPermission = level.rawValue
        row.documentFormat = 3
        client.documentManager.setMetadata(Self.db3Id, entry: row)
        try await client.bindStoredDb3(Self.db3Id)
        try XCTUnwrap(client.recordLogBinding(Self.db3Id)).applyPermissionChange(level)
        return (client, script)
    }

    private func save(_ client: JsBaoClient, _ id: String) throws {
        _ = try XCTUnwrap(client.sharedModel("Note")?.member(docId: Self.db3Id)).save(id: id, values: ["title": .string(id)])
    }

    private func assertRefused(_ client: JsBaoClient, _ id: String, line: UInt = #line) {
        XCTAssertThrowsError(try save(client, id), "a reader's save is refused on the device", line: line) { error in
            XCTAssertEqual((error as? JsBaoError)?.code, .writeAccessDenied, line: line)
        }
    }

    private func levels(_ client: JsBaoClient) -> (heard: LockedBox<[DocumentPermission]>, subscription: Any) {
        let heard = LockedBox<[DocumentPermission]>([])
        let subscription = client.eventEmitter.subscribe(PermissionEvent.self) { event in
            if event.documentId == Self.db3Id { heard.withValue { $0.append(event.permission) } }
        }
        return (heard, subscription)
    }

    func testAListedUpgradeLetsTheHeldDb3BeWritten() async throws {
        let (client, script) = try await holding(.reader)
        assertRefused(client, "before")
        let (heard, subscription) = levels(client)
        script.level.value = "read-write"
        try await client.syncMetadata()
        try save(client, "after")
        let state = try await client.db3.state(Self.db3Id)
        XCTAssertEqual(state.permission, .readWrite)
        XCTAssertEqual(state.pendingWrites, 1)
        XCTAssertFalse(state.subscribed)
        try await client.syncMetadata()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(heard.value, [.readWrite], "one event for the change, none for a listing that repeats the level")
        withExtendedLifetime(subscription) {}
    }

    func testAListedDowngradeRefusesSavesToTheHeldDb3() async throws {
        let (client, script) = try await holding(.readWrite)
        try save(client, "before")
        let (heard, subscription) = levels(client)
        script.level.value = "reader"
        try await client.syncMetadata()
        assertRefused(client, "after")
        let state = try await client.db3.state(Self.db3Id)
        XCTAssertEqual(state.permission, .reader)
        XCTAssertEqual(state.pendingWrites, 1, "what was saved before stays for the room to judge")
        XCTAssertFalse(state.subscribed)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(heard.value, [.reader])
        withExtendedLifetime(subscription) {}
    }

    func testTheListingReadAtConnectReachesAClientHoldingOnlyDb3s() async throws {
        let (client, script) = try await holding(.reader)
        script.level.value = "read-write"
        await client._documents.reconcileScopeAtConnect(force: true)
        try save(client, "after")
    }

    func testAListingThatLandsBeforeTheBindIsAppliedOnceBound() async throws {
        for (stored, listed) in [(DocumentPermission.reader, DocumentPermission.readWrite), (.readWrite, .reader)] {
            let (client, script) = try await holding(stored)
            await client.unbindRecordLogDocument(Self.db3Id)
            let release = gate()
            let reached = gate()
            client.db3BindHoldForTest = { _ in
                reached.open()
                await release.wait()
            }
            let bind = Task { try await client.bindStoredDb3(Self.db3Id) }
            await reached.wait()
            script.level.value = listed.rawValue
            try await client.syncMetadata()
            release.open()
            try await bind.value
            if listed == .reader { assertRefused(client, "bound") } else { try save(client, "bound") }
        }
    }

    func testAListingOlderThanALevelTheServerSentChangesNothing() async throws {
        for (stored, sent) in [(DocumentPermission.reader, DocumentPermission.readWrite), (.readWrite, .reader)] {
            for atConnect in [false, true] {
                // The listing reads the stored level, then waits for its second half.
                let (client, script) = try await holding(stored)
                let release = gate()
                script.hold.value = release
                let listing = Task {
                    if atConnect { await client._documents.reconcileScopeAtConnect(force: true) } else { try await client.syncMetadata() }
                }
                let deadline = Date().addingTimeInterval(5)
                while !script.asked.value, Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
                XCTAssertTrue(script.asked.value, "the listing is read, with only a db3 held (at connect: \(atConnect))")
                await client.documentManager.applyDocumentMetadataUpdate(
                    documentId: Self.db3Id, metadata: ["permission": .string(sent.rawValue)], changedFields: ["permission"],
                    action: "updated", source: "server"
                )
                release.open()
                try await listing.value
                if sent == .reader { assertRefused(client, "newer") } else { try save(client, "newer") }
                let state = try await client.db3.state(Self.db3Id)
                XCTAssertEqual(state.permission?.rawValue, sent.rawValue)
            }
        }
    }

    private func waitUntil(_ what: String, _ done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !done(), Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(done(), what)
    }

    func testAListedDirectGrantBelowAGroupsLeavesTheDb3Writable() async throws {
        for atConnect in [false, true] {
            let (client, script) = try await holding(.readWrite)
            let (heard, subscription) = levels(client)
            script.level.value = "reader"
            script.effective.value = "read-write"
            if atConnect { await client._documents.reconcileScopeAtConnect(force: true) } else { try await client.syncMetadata() }
            try save(client, "after")
            let state = try await client.db3.state(Self.db3Id)
            XCTAssertEqual(state.permission, .readWrite)
            XCTAssertEqual(client.documentManager.getLocalMetadata(Self.db3Id)?.lastKnownPermission, "read-write")
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertEqual(heard.value, [])
            withExtendedLifetime(subscription) {}
        }
    }

    func testAListedDirectReaderGrantIsConfirmedForAHeldDb3WithNoKnownLevel() async throws {
        for effective in ["read-write", "reader"] {
            let (client, script) = try await holding(.readWrite)
            var row = try XCTUnwrap(client.documentManager.getLocalMetadata(Self.db3Id))
            row.permission = nil
            row.lastKnownPermission = nil
            client.documentManager.setMetadata(Self.db3Id, entry: row)
            script.level.value = "reader"
            script.effective.value = effective
            let (heard, subscription) = levels(client)
            try await client.syncMetadata()
            if effective == "reader" { assertRefused(client, "after") } else { try save(client, "after") }
            XCTAssertEqual(client.documentManager.getLocalMetadata(Self.db3Id)?.lastKnownPermission, effective)
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertFalse(effective == "read-write" && heard.value.contains(.reader), "the direct grant is never reported")
            withExtendedLifetime(subscription) {}
        }
    }

    func testAListingOlderThanANewerReadOfTheDb3ChangesNothing() async throws {
        for (newer, older) in [(DocumentPermission.reader, DocumentPermission.readWrite), (.readWrite, .reader)] {
            let (client, script) = try await holding(newer)
            let release = gate()
            script.hold.value = release
            script.level.value = older.rawValue
            let listing = Task { try await client.syncMetadata() }
            try await waitUntil("the listing's owned half was read") { script.asked.value }
            script.level.value = newer.rawValue
            try await client.syncMetadata(options: SyncMetadataOptions(documentId: Self.db3Id))
            release.open()
            try await listing.value
            if newer == .reader { assertRefused(client, "newer") } else { try save(client, "newer") }
            let state = try await client.db3.state(Self.db3Id)
            XCTAssertEqual(state.permission?.rawValue, newer.rawValue)
        }
    }

    func testADeletedHeardDuringTheBindDropsTheListedLevel() async throws {
        let (client, script) = try await holding(.reader)
        await client.unbindRecordLogDocument(Self.db3Id)
        let release = gate()
        let reached = gate()
        client.db3BindHoldForTest = { _ in
            reached.open()
            await release.wait()
        }
        let bind = Task { try await client.bindStoredDb3(Self.db3Id) }
        await reached.wait()
        let (heard, subscription) = levels(client)
        script.level.value = "read-write"
        try await client.syncMetadata()
        await client.documentManager.applyDocumentMetadataUpdate(
            documentId: Self.db3Id, metadata: nil, changedFields: ["deleted"], action: "deleted", source: "server"
        )
        release.open()
        try await bind.value
        assertRefused(client, "revoked")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(heard.value, [])
        withExtendedLifetime(subscription) {}
    }

    func testAListingFetchedForThePreviousUserChangesNothingForTheNext() async throws {
        let (client, script) = try await holding(.owner)
        let release = gate()
        script.ownedHold.value = release
        _ = try await client.me.ownedDocuments()
        try await waitUntil("the background refresh was asked") { script.ownedAsked.value }
        client.updateToken(makeTestJwt(userId: "user-b"))
        try await waitUntil("the previous user's rows are gone") { client.documentManager.getLocalMetadata(Self.db3Id) == nil }
        try await client.db3IdentityRelease.wait()
        XCTAssertNil(client.recordLogBinding(Self.db3Id))
        var row = LocalMetadataEntry(documentId: Self.db3Id)
        row.permission = "reader"
        row.lastKnownPermission = "reader"
        row.documentFormat = 3
        client.documentManager.setMetadata(Self.db3Id, entry: row)
        try await client.bindStoredDb3(Self.db3Id)
        try XCTUnwrap(client.recordLogBinding(Self.db3Id)).applyPermissionChange(.reader)
        release.open()
        await client.me.awaitBackgroundRefresh()
        XCTAssertEqual(client.documentManager.getLocalMetadata(Self.db3Id)?.lastKnownPermission, "reader")
        assertRefused(client, "next user")
    }
}

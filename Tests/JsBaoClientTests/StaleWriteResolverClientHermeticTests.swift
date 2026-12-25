import XCTest
@testable import JsBaoClient
import JsBaoSQLite

/// #6918 phase 3 — the resolver slot and the answers on `JsBaoClient`, with
/// no server: clients over a temporary `.sqlite` directory, `autoNetwork: false`.
///
/// - Behavior 35: `onStaleWriteConflict` and `setStaleWriteResolver` fill one
///   slot; the later registration replaces the earlier; the closure
///   `onStaleWriteConflict` returns empties it only while it still holds that
///   resolver; `setStaleWriteResolver(nil)` empties it.
/// - E18: a slot filled before any db3 is open is the one a db3 opened later uses.
/// - Behavior 44 (client half): `resolveStaleWriteConflicts(documentId:_:)`
///   on a db3 that is not open stores the answers durably; an unknown
///   `saveId` throws naming it and stores nothing.
@available(*, deprecated)
final class StaleWriteResolverClientHermeticTests: XCTestCase {

    private var directories: [String] = []

    override func tearDown() {
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        super.tearDown()
    }

    private static let schema = PrimitiveSchema(
        name: "Note",
        fields: ["id": FieldDescriptor(type: .id), "title": FieldDescriptor(type: .string)]
    )

    private func newDatabasePath() -> String {
        let directory = NSTemporaryDirectory() + "/stale-client-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        return directory + "/store.sqlite"
    }

    private func makeClient(path: String) async -> JsBaoClient {
        let client = JsBaoClient(options: JsBaoClientOptions(
            // No server answers here: a live one would refuse the test token.
            apiUrl: "http://127.0.0.1:1",
            wsUrl: "ws://127.0.0.1:1",
            appId: "stale-write-client-test-app",
            token: makeTestJwt(userId: "user-a"),
            globalAdminAppId: TestConfig.globalAdminAppId,
            logLevel: .none,
            storageConfig: .sqlite(directory: path),
            sync: SyncConfig(outboundDebounce: 0),
            autoNetwork: false
        ))
        _ = await client.waitForStorageReady()
        client.registerModels([Self.schema])
        client.documentManager.createRemoteDocument = { _ in
            throw JsBaoError(code: .unavailable, message: "no server in this test")
        }
        return client
    }

    private func openDb3(_ client: JsBaoClient) async throws -> String {
        let created = try await client.createDocument(options: CreateDocumentOptions(documentFormat: 3))
        let documentId = try XCTUnwrap(created.metadata?["documentId"]?.stringValue)
        _ = try await client.openDocument(documentId, options: OpenDocumentOptions(waitForLoad: .local, enableNetworkSync: false))
        return documentId
    }

    /// One integer a statement answers, read straight off the file.
    private func count(_ path: String, _ sql: String) throws -> Int {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw JsBaoError(code: .unavailable, message: "cannot open \(path)")
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 5_000)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw JsBaoError(code: .unavailable, message: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return -1 }
        return Int(sqlite3_column_int64(statement, 0))
    }

    /// The tag of the resolver the client's slot holds (each answers with its tag), or `nil` for none.
    private func slot(_ client: JsBaoClient) async throws -> String? {
        guard let resolver = client.recordLogState.staleWriteResolver else { return nil }
        return try await resolver(StaleWriteConflictEvent(documentId: "d", conflicts: [])).first?.saveId
    }

    private static func answering(_ tag: String) -> StaleWriteResolver {
        { _ in [.mine(tag)] }
    }

    // MARK: - Behavior 35

    func testBothRegistrationsFillOneSlotAndAnOnClosureEmptiesItOnlyWhileItHoldsItsResolver() async throws {
        let client = await makeClient(path: newDatabasePath())
        defer { Task { await client.destroy() } }
        var held = try await slot(client)
        XCTAssertNil(held)

        let stopA = client.onStaleWriteConflict(Self.answering("a"))
        held = try await slot(client)
        XCTAssertEqual(held, "a")
        let stopB = client.onStaleWriteConflict(Self.answering("b"))
        held = try await slot(client)
        XCTAssertEqual(held, "b", "the later registration replaces the earlier")
        stopA()
        held = try await slot(client)
        XCTAssertEqual(held, "b", "a closure empties the slot only while it holds its resolver")
        stopB()
        held = try await slot(client)
        XCTAssertNil(held)

        client.setStaleWriteResolver(Self.answering("c"))
        held = try await slot(client)
        XCTAssertEqual(held, "c")
        let stopD = client.onStaleWriteConflict(Self.answering("d"))
        held = try await slot(client)
        XCTAssertEqual(held, "d")
        client.setStaleWriteResolver(Self.answering("e"))
        stopD()
        held = try await slot(client)
        XCTAssertEqual(held, "e", "set replaced it, so the closure does not empty it")
        client.setStaleWriteResolver(nil)
        held = try await slot(client)
        XCTAssertNil(held)
    }

    // MARK: - E18

    func testASlotFilledBeforeAnyDb3OpensIsTheOneADb3OpenedLaterUses() async throws {
        let client = await makeClient(path: newDatabasePath())
        defer { Task { await client.destroy() } }
        client.setStaleWriteResolver(Self.answering("early"))

        let documentId = try await openDb3(client)

        let session = try XCTUnwrap(client.recordLogState.session(documentId))
        let registered = await session.staleResolver()
        let tag = try await registered?(StaleWriteConflictEvent(documentId: documentId, conflicts: [])).first?.saveId
        XCTAssertEqual(tag, "early")
        client.setStaleWriteResolver(nil)
        let emptied = await session.staleResolver()
        XCTAssertNil(emptied, "the session reads the client's slot when it asks")
    }

    // MARK: - Behavior 44 (client half)

    func testResolveOnADb3ThatIsNotOpenStoresTheAnswersAndAnUnknownSaveIdStoresNothing() async throws {
        let path = newDatabasePath()
        let client = await makeClient(path: path)
        defer { Task { await client.destroy() } }
        let documentId = try await openDb3(client)
        // A save refused for the window that another client's change put in the list.
        let binding = try XCTUnwrap(client.recordLogBinding(documentId))
        let store = binding.store
        let writer = binding.writer
        _ = try store.receive(writer: writer, items: [
            .result(RecordLogResult(l: 1, e: 1, changes: [RecordLogChange(model: "Note", id: "r1", row: ["id": "r1", "title": "a0"])])),
        ])
        _ = try store.commitEntries(writer: writer, writes: [
            RecordLogWrite(mutations: [RecordLogMutation(model: "Note", id: "r1", kind: .patch, fields: ["title": "mine"])]),
        ])
        let seq = try XCTUnwrap(try store.pendingOf(writer).map(\.seq).max())
        _ = try store.captureStaleBases()
        _ = try store.receive(writer: writer, items: [
            .result(RecordLogResult(l: 2, e: 1, changes: [RecordLogChange(model: "Note", id: "r1", row: ["id": "r1", "title": "theirs"])])),
        ])
        _ = try store.refused(
            writer: writer, refusal: RecordLogRefusal(seq: seq, code: "DOCUMENT_OFFLINE_WINDOW_EXPIRED", scope: .writer, from: seq),
            stale: (8, false)
        )
        try store.flush()
        let save = "\(writer):\(seq)"
        let listed = try await client.staleWriteConflicts(documentId: documentId)
        XCTAssertEqual(listed.map(\.saveId), [save])
        _ = await client.closeDocument(documentId)

        // An unknown saveId throws naming it, and nothing is stored.
        do {
            try await client.resolveStaleWriteConflicts(documentId: documentId, [.theirs(save), .mine("nobody:1")])
            XCTFail("an unknown saveId must throw")
        } catch let error as JsBaoError {
            XCTAssertEqual(error.code, .invalidArgument)
            XCTAssertTrue(error.message.contains("nobody:1"), error.message)
        }
        let unchanged = try await client.staleWriteConflicts(documentId: documentId)
        XCTAssertEqual(unchanged.map(\.saveId), [save])

        // Answered while the db3 is not open: stored, for its next open.
        try await client.resolveStaleWriteConflicts(documentId: documentId, [.theirs(save)])
        let after = try await client.staleWriteConflicts(documentId: documentId)
        XCTAssertEqual(after, [], "no longer waiting for an answer")
        XCTAssertEqual(try count(recordLogStoreFile(path, "user-a"), "SELECT COUNT(*) FROM record_log_stale_saves WHERE state = 'answered'"), 1, "stored durably")
    }

    // MARK: - Another user signs in (6918-C12)

    /// User A's db3 holds a listed conflict, in the store A owns.
    private func listedConflict(_ client: JsBaoClient) async throws -> (documentId: String, save: String) {
        let documentId = try await openDb3(client)
        let binding = try XCTUnwrap(client.recordLogBinding(documentId))
        let store = binding.store
        let writer = binding.writer
        _ = try store.receive(writer: writer, items: [
            .result(RecordLogResult(l: 1, e: 1, changes: [RecordLogChange(model: "Note", id: "r1", row: ["id": "r1", "title": "a0"])])),
        ])
        _ = try store.commitEntries(writer: writer, writes: [
            RecordLogWrite(mutations: [RecordLogMutation(model: "Note", id: "r1", kind: .patch, fields: ["title": "mine"])]),
        ])
        let seq = try XCTUnwrap(try store.pendingOf(writer).map(\.seq).max())
        _ = try store.captureStaleBases()
        _ = try store.receive(writer: writer, items: [
            .result(RecordLogResult(l: 2, e: 1, changes: [RecordLogChange(model: "Note", id: "r1", row: ["id": "r1", "title": "theirs"])])),
        ])
        _ = try store.refused(
            writer: writer, refusal: RecordLogRefusal(seq: seq, code: "DOCUMENT_OFFLINE_WINDOW_EXPIRED", scope: .writer, from: seq),
            stale: (8, false)
        )
        try store.flush()
        let save = "\(writer):\(seq)"
        let listed = try await client.staleWriteConflicts(documentId: documentId)
        XCTAssertEqual(listed.map(\.saveId), [save])
        return (documentId, save)
    }

    /// B's token lands and B's rebind of the user-scoped storage is held
    /// before it released A's db3s and reset A's store. Answers the gate that
    /// releases it.
    private func signInAnotherUserHeld(_ client: JsBaoClient) async throws -> RecordLogReceiptHarness.Gate {
        let reached = RecordLogReceiptHarness.Gate()
        let release = RecordLogReceiptHarness.Gate()
        client.userScopeRebindHoldForTest = { userId in
            guard userId == "user-b" else { return }
            reached.open()
            await release.wait()
        }
        client.updateToken(makeTestJwt(userId: "user-b"))
        await reached.wait()
        return release
    }

    func testWhileAnotherUsersRebindIsHeldTheListIsNeverReadFromThePreviousUsersStore() async throws {
        for keepOpen in [false, true] {
            let client = await makeClient(path: newDatabasePath())
            let (documentId, _) = try await listedConflict(client)
            if !keepOpen { _ = await client.closeDocument(documentId) }
            let release = try await signInAnotherUserHeld(client)

            let read = Task { try await client.staleWriteConflicts(documentId: documentId) }
            try await Task.sleep(nanoseconds: 300_000_000)
            release.open()
            let listed = try await read.value
            XCTAssertEqual(listed, [], "user B is never given user A's conflicts (db3 \(keepOpen ? "open" : "closed"))")
            await client.destroy()
        }
    }

    func testWhileAnotherUsersRebindIsHeldNoAnswerIsStoredAgainstThePreviousUsersConflicts() async throws {
        for keepOpen in [false, true] {
            let path = newDatabasePath()
            let client = await makeClient(path: path)
            let (documentId, save) = try await listedConflict(client)
            if !keepOpen { _ = await client.closeDocument(documentId) }
            let release = try await signInAnotherUserHeld(client)

            let answer = Task { try await client.resolveStaleWriteConflicts(documentId: documentId, [.theirs(save)]) }
            try await Task.sleep(nanoseconds: 300_000_000)
            release.open()
            do {
                try await answer.value
                XCTFail("user B has no listed conflict to answer (db3 \(keepOpen ? "open" : "closed"))")
            } catch let error as JsBaoError {
                XCTAssertEqual(error.code, .invalidArgument)
            }
            XCTAssertEqual(
                try count(recordLogStoreFile(path, "user-a"), "SELECT COUNT(*) FROM record_log_stale_saves WHERE state = 'answered'"), 0,
                "nothing is answered against user A's conflicts"
            )
            await client.destroy()
        }
    }
}

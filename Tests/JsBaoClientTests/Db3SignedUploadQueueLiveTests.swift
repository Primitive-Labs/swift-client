import XCTest
@testable import JsBaoClient

/// #6565 behaviors 38, 39, 40 and 43 — a member's signed upload through the
/// db3 blob upload queue, against the dev server.
///
/// A server function the test pushes mints each slot for a db3 the app owner
/// holds, naming a member as `uploader`; the slot is decoded straight into
/// `Db3SignedUploadSlot`. The member, with read-only access, uploads through
/// `client.db3.blobs(_:).upload(data:options:signedUpload:)`:
///
/// - 38: online, the call returns the slot's blob id, the progress and
///   completed events fire, and the server holds the blob as the member's.
/// - 39: with networking off the call returns the queued result, it is
///   listed, and it lands once networking is back.
/// - 40: queued by a client that cannot reach the server, it is restored by
///   the next client over the same storage and lands, sent with its token
///   (a reader's upload lands only with it).
/// - 43: a slot that expired before it was sent ends the upload with a
///   terminal failed event whose `lastErrorCode` is `SIGNED_UPLOAD_EXPIRED`.
final class Db3SignedUploadQueueLiveTests: XCTestCase {
    private var ctx: TestContext!
    private var live: RecordLogLiveApp!
    private var owner: JsBaoClient!
    private var reader: TestUser!
    private var functionKey = ""
    private var directories: [String] = []
    private var clients: [JsBaoClient] = []

    /// Runs one `ctx.api` call by its dotted name.
    private static let bundle = """
    export default async function (input, ctx) {
      let fn = ctx.api;
      for (const part of input.call.split(".")) fn = fn[part];
      return fn(input.args);
    }
    """

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        live = try RecordLogLiveApp(ctx: ctx, app: try await ctx.createTestApp(name: "swift-db3-signed-queue-6565"))
        owner = try await live.client("owner", models: [])
        reader = try await ctx.createTestUser(appId: live.app.appId)
        functionKey = "db3-signed-queue-6565-\(UUID().uuidString.prefix(8).lowercased())"
        try await ctx.pushFunction(appId: live.app.appId, functionKey: functionKey, bundle: Self.bundle)
    }

    override func tearDown() async throws {
        for client in clients.reversed() { await client.destroy() }
        clients = []
        await live?.destroy()
        await ctx?.cleanup()
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
    }

    // MARK: - Helpers

    /// One `ctx.api` call in the pushed function, invoked by the owner.
    private func call<T: Decodable & Sendable>(_ name: String, _ args: [String: JSONValue], as _: T.Type = T.self) async throws -> T {
        let result: FunctionResult<JSONValue> = try await owner.functions.invoke(
            functionKey, input: JSONValue.object(["call": .string(name), "args": .object(args)]), timeout: 60
        )
        guard result.failure == nil, let output = result.output else {
            throw TestSetupError("\(name) failed: \(String(describing: result.failure))")
        }
        return try JSONDecoder().decode(T.self, from: JSONEncoder().encode(output))
    }

    /// A db3 the owner holds, which `reader` may read.
    private func sharedDb3() async throws -> String {
        let created = try await ctx.appRequest(method: "POST", appId: live.app.appId, path: "/db3", body: ["title": "Swift 6565"], jwt: live.app.ownerJWT)
        let db3Id = try XCTUnwrap(created["id"] as? String)
        try await ctx.appRequest(
            method: "PUT", appId: live.app.appId, path: "/db3/\(db3Id)/permissions",
            body: ["userId": reader.userId, "permission": "reader"], jwt: live.app.ownerJWT
        )
        return db3Id
    }

    /// A slot for `db3Id` naming `reader` as uploader, decoded from the mint's answer.
    private func slot(_ db3Id: String, expiresInSeconds: Int = 300) async throws -> Db3SignedUploadSlot {
        try await call("db3.blobs.signedUploadUrl", [
            "db3Id": .string(db3Id),
            "body": .object([
                "maxBytes": .number(64), "contentType": .string("text/plain"), "filename": .string("slot.txt"),
                "uploader": .string(reader.userId), "expiresInSeconds": .number(Double(expiresInSeconds)),
            ]),
        ])
    }

    /// The owner's view of a blob.
    private func stored(_ db3Id: String, _ blobId: String) async throws -> [String: Any] {
        try await ctx.appRequest(method: "GET", appId: live.app.appId, path: "/db3/\(db3Id)/blobs/\(blobId)", body: nil, jwt: live.app.ownerJWT)
    }

    private func databasePath() throws -> String {
        let directory = NSTemporaryDirectory() + "jsbao-db3-signed-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        return directory + "/jsbao_storage.sqlite"
    }

    /// A reader's client over the SQLite file at `path`; `apiUrl` defaults to the dev server.
    private func readerClient(path: String, apiUrl: String = TestConfig.httpUrl, beforeStorage: (JsBaoClient) -> Void = { _ in }) async -> JsBaoClient {
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: apiUrl,
            wsUrl: TestConfig.wsUrl,
            appId: live.app.appId,
            token: reader.jwt,
            offline: false,
            globalAdminAppId: TestConfig.globalAdminAppId,
            wsHeaders: ["X-Global-Admin-App-Id": TestConfig.globalAdminAppId],
            logLevel: .warn,
            storageConfig: .sqlite(directory: path),
            autoNetwork: false
        ))
        clients.append(client)
        beforeStorage(client)
        _ = await client.waitForStorageReady()
        return client
    }

    /// The failed events a client emits, with their codes.
    private func failures(_ client: JsBaoClient) -> (LockedBox<[BlobUploadFailedEvent]>, EventSubscription) {
        let box = LockedBox([BlobUploadFailedEvent]())
        let subscription = client.eventEmitter.subscribe(BlobUploadFailedEvent.self) { event in box.withValue { $0.append(event) } }
        return (box, subscription)
    }

    // MARK: - Behavior 38

    func testAReadersSignedUploadOnlineReturnsTheSlotsIdFiresItsEventsAndIsStoredAsTheirs() async throws {
        let db3Id = try await sharedDb3()
        let slot = try await slot(db3Id)
        let client = try await live.client("reader", models: [], token: reader.jwt)
        let events = Db3BlobEventLog(client)
        defer { events.cancel() }

        let result = try await client.db3.blobs(db3Id).upload(data: Data("a photo, online".utf8), signedUpload: slot)
        XCTAssertEqual(result.blobId, slot.blobId)
        XCTAssertEqual(result.bytesTransferred, 15)
        try await eventually(timeout: 5, description: "the completed event") { events.kinds(slot.blobId).contains("completed") }
        XCTAssertTrue(events.kinds(slot.blobId).contains { $0.hasPrefix("progress:") }, "\(events.kinds(slot.blobId))")
        let blob = try await stored(db3Id, slot.blobId)
        XCTAssertEqual(blob["createdBy"] as? String, reader.userId)
        XCTAssertEqual(blob["filename"] as? String, "slot.txt")
        XCTAssertEqual(blob["contentType"] as? String, "text/plain")
    }

    // MARK: - Behavior 39

    func testWithNetworkingOffTheSignedUploadIsQueuedListedAndLandsWhenNetworkingReturns() async throws {
        let db3Id = try await sharedDb3()
        let slot = try await slot(db3Id)
        let client = try await live.client("reader", models: [], token: reader.jwt)
        let blobs = client.db3.blobs(db3Id)
        client.setNetworkMode(.offline)

        let queued = try await blobs.upload(data: Data("queued offline".utf8), signedUpload: slot)
        XCTAssertEqual(queued.blobId, slot.blobId)
        XCTAssertEqual(queued.bytesTransferred, 0)
        let listed = await blobs.uploadsAsync()
        XCTAssertEqual(listed.map(\.blobId), [slot.blobId])

        client.setNetworkMode(.online)
        try await eventually(timeout: 30, description: "the queued signed upload lands") {
            await blobs.uploadsAsync().isEmpty
        }
        let blob = try await stored(db3Id, slot.blobId)
        XCTAssertEqual(blob["createdBy"] as? String, reader.userId)
        XCTAssertEqual(blob["numBytes"] as? Int, 14)
    }

    // MARK: - Behavior 40

    func testASignedUploadQueuedByAClientThatCouldNotReachTheServerIsRestoredAndSentWithItsToken() async throws {
        let db3Id = try await sharedDb3()
        let slot = try await slot(db3Id)
        let path = try databasePath()

        let first = await readerClient(path: path, apiUrl: "http://127.0.0.1:9")
        let queued = try await first.db3.blobs(db3Id).upload(data: Data("across a restart".utf8), signedUpload: slot)
        XCTAssertEqual(queued.bytesTransferred, 0)
        await first.destroy()

        let next = await readerClient(path: path)
        try await eventually(timeout: 30, description: "the restored signed upload lands") {
            ((try? await self.stored(db3Id, slot.blobId))?["blobId"] as? String) == slot.blobId
        }
        let blob = try await stored(db3Id, slot.blobId)
        XCTAssertEqual(blob["createdBy"] as? String, reader.userId, "a reader's upload lands only with its token")
        XCTAssertEqual(blob["numBytes"] as? Int, 16)
        try await eventually(timeout: 10, description: "the next client's queue drains") {
            await next.db3.blobs(db3Id).uploadsAsync().isEmpty
        }
    }

    // MARK: - Behavior 43

    func testAnExpiredSlotEndsTheUploadWithATerminalFailureCarryingItsCode() async throws {
        let db3Id = try await sharedDb3()
        let slot = try await slot(db3Id, expiresInSeconds: 30)
        let client = try await live.client("reader", models: [], token: reader.jwt)
        let (failed, subscription) = failures(client)
        defer { subscription.cancel() }
        let blobs = client.db3.blobs(db3Id)
        client.setNetworkMode(.offline)
        _ = try await blobs.upload(data: Data("too late".utf8), signedUpload: slot)
        try await Task.sleep(nanoseconds: 33_000_000_000)

        client.setNetworkMode(.online)
        try await eventually(timeout: 30, description: "the terminal failure") {
            failed.value.contains { $0.blobId == slot.blobId && !$0.willRetry }
        }
        let terminal = try XCTUnwrap(failed.value.last { $0.blobId == slot.blobId })
        XCTAssertFalse(terminal.willRetry)
        XCTAssertEqual(terminal.lastErrorCode, "SIGNED_UPLOAD_EXPIRED")
        let left = await blobs.uploadsAsync()
        XCTAssertTrue(left.isEmpty, "the record is removed")
        let cached = await client.blobManager.hasCachedBytes(documentId: db3Id, blobId: slot.blobId, family: .db3)
        XCTAssertFalse(cached, "and its bytes")
        let ids = try await live.serverBlobIds("/db3/\(db3Id)/blobs")
        XCTAssertFalse(ids.contains(slot.blobId))
    }
}

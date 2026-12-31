import XCTest
@testable import JsBaoClient

/// #6247 behaviors 11, 12 and 13 (criterion 6) — a bucket upload made
/// offline, or by a client that cannot reach the server, is queued, kept
/// across a restart in the client's SQLite file, and completed once the
/// server can be reached, against the dev server.
final class BucketBlobQueueLiveTests: XCTestCase {
    private var ctx: TestContext!
    private var live: RecordLogLiveApp!
    private var extraClients: [JsBaoClient] = []

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        live = try RecordLogLiveApp(ctx: ctx, app: try await ctx.createTestApp(name: "swift-bucket-queue-6247"))
    }

    override func tearDown() async throws {
        for client in extraClients { await client.destroy() }
        extraClients = []
        await live?.destroy()
        await ctx?.cleanup()
    }

    /// A bucket made through the admin API: no app user manages buckets (#6968).
    private func bucket() async throws -> BlobBucketInfo {
        try await ctx.createBlobBucket(appId: live.app.appId, params: CreateBlobBucketParams(
            bucketKey: "swift6247q-\(ULID.generate().lowercased())", name: "Swift 6247 queue", ttlTier: .permanent,
            preset: .authenticated
        ))
    }

    /// A client over the SQLite file at `path`, never connecting.
    private func client(token: String, path: String, apiUrl: String = TestConfig.httpUrl) async -> JsBaoClient {
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: apiUrl, wsUrl: TestConfig.wsUrl, appId: live.app.appId, token: token, offline: false,
            globalAdminAppId: TestConfig.globalAdminAppId, wsHeaders: ["X-Global-Admin-App-Id": TestConfig.globalAdminAppId],
            logLevel: .warn, storageConfig: .sqlite(directory: path), autoNetwork: false
        ))
        extraClients.append(client)
        _ = await client.waitForStorageReady()
        return client
    }

    // MARK: - Behavior 11

    func testAnOfflineUploadIsQueuedServedLocallyAndListedOnceOnline() async throws {
        let owner = try await live.client("owner", models: [])
        let info = try await bucket()
        let user = try await ctx.createTestUser(appId: live.app.appId)
        let member = try await live.client("member", models: [], token: user.jwt)
        let blobs = member.blobBuckets.blobs(info.bucketKey)
        let bytes = Data("offline \(UUID().uuidString)".utf8)

        member.setNetworkMode(.offline)
        let queued = try await blobs.upload(data: bytes, options: BucketBlobUploadOptions(filename: "offline.txt", tags: ["q"]))
        XCTAssertEqual(queued.bytesTransferred, 0)
        let listed = await blobs.uploadsAsync()
        XCTAssertEqual(listed.map(\.blobId), [queued.blobId])
        XCTAssertEqual(listed.first?.status, "pending")
        XCTAssertEqual(listed.first?.attempts, 0)
        let served = try await blobs.read(blobId: queued.blobId)
        XCTAssertEqual(served, bytes)
        let notYet = try await owner.blobBuckets.blobs(info.bucketId).list(limit: 100)
        XCTAssertFalse(notYet.items.contains { $0.blobId == queued.blobId }, "nothing was sent")

        member.setNetworkMode(.online)
        try await eventually(timeout: 20, description: "the server lists the blob") {
            try await owner.blobBuckets.blobs(info.bucketId).list(limit: 100).items.contains { $0.blobId == queued.blobId }
        }
        try await eventually(timeout: 5, description: "the queue empties") { await blobs.uploadsAsync().isEmpty }
        let landed = try await owner.blobBuckets.blobs(info.bucketId).get(blobId: queued.blobId)
        XCTAssertEqual(landed.tags, ["q"])
    }

    // MARK: - Behaviors 12 and 13

    func testAnUploadThatCannotReachTheServerIsQueuedAndCompletedByTheNextClient() async throws {
        let owner = try await live.client("owner", models: [])
        let info = try await bucket()
        let user = try await ctx.createTestUser(appId: live.app.appId)
        let path = live.file("restart-\(UUID().uuidString.prefix(6))")
        let bytes = Data("before the restart \(UUID().uuidString)".utf8)

        let unreachable = await client(token: user.jwt, path: path, apiUrl: "http://127.0.0.1:9")
        let events = Db3BlobEventLog(unreachable)
        let queued = try await unreachable.blobBuckets.blobs(info.bucketKey).upload(
            data: bytes, options: BucketBlobUploadOptions(filename: "restart.txt", contentType: "text/plain", tags: ["r1", "r2"])
        )
        XCTAssertEqual(queued.bytesTransferred, 0, "the queued result, not a throw")
        let failed = events.of(queued.blobId).filter { $0.kind == "failed" }
        XCTAssertEqual(failed.first?.willRetry, true)
        XCTAssertEqual(failed.first?.documentId, info.bucketKey, "the bucket as documentId")
        events.cancel()
        let listed = await unreachable.blobBuckets.blobs(info.bucketKey).uploadsAsync()
        XCTAssertEqual(listed.map(\.blobId), [queued.blobId])
        await unreachable.destroy()

        let next = await client(token: user.jwt, path: path)
        try await eventually(timeout: 30, description: "the restored upload completes") {
            await next.blobBuckets.blobs(info.bucketKey).uploadsAsync().isEmpty
        }
        let landed = try await owner.blobBuckets.blobs(info.bucketId).get(blobId: queued.blobId)
        XCTAssertEqual(landed.blobId, queued.blobId)
        XCTAssertEqual(landed.filename, "restart.txt")
        XCTAssertEqual(landed.contentType, "text/plain")
        XCTAssertEqual(landed.tags, ["r1", "r2"])
        XCTAssertEqual(landed.numBytes, bytes.count)
        let served = try await BucketBlobTest.serverBytes(owner, bucket: info.bucketId, blobId: queued.blobId)
        XCTAssertEqual(served, bytes)
    }
}

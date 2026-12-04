import XCTest
@testable import JsBaoClient

/// #6247 behaviors 29, 31 and 48 and edge case E9 (criterion 8) — the cache
/// rules against the dev server.
///
/// A member's bucket copy, 31 minutes old, is removed once the bucket is
/// `admin-only` (403) or the blob is deleted (404); a db3 reader's copy is
/// removed once the grant is revoked; an unchanged blob revalidates to 304,
/// whether the device downloaded it or uploaded it (the upload answer's tag
/// is the download route's). An evicted db3's copies are gone. A blob
/// deleted and stored again with other bytes is read as the new bytes. A
/// signed-out copy is not served after a sign-in.
final class BlobCacheRulesLiveTests: XCTestCase {
    private var ctx: TestContext!
    private var live: RecordLogLiveApp!
    private static let stale: TimeInterval = 31 * 60

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        live = try RecordLogLiveApp(ctx: ctx, app: try await ctx.createTestApp(name: "swift-blob-cache-rules-6247"))
    }

    override func tearDown() async throws {
        await live?.destroy()
        await ctx?.cleanup()
    }

    private func bucket(_ client: JsBaoClient, _ preset: BlobBucketPreset) async throws -> BlobBucketInfo {
        try await client.blobBuckets.createBucket(params: CreateBlobBucketParams(
            bucketKey: "swift6247c-\(ULID.generate().lowercased())", name: "Swift 6247 cache", ttlTier: .permanent, preset: preset
        ))
    }

    private func isOffline(_ body: () async throws -> Void) async -> Bool {
        await db3BlobRefusal(body).1 == JsBaoErrorCode.offline.rawValue
    }

    private func lastRevalidation(_ client: JsBaoClient, _ family: BlobRouteFamily, _ container: String, _ blobId: String) async -> Int? {
        await client.blobManager.lastRevalidation(family: family, documentId: container, blobId: blobId, disposition: .inline)
    }

    // MARK: - Behavior 29

    func testStaleBucketCopiesAreRemovedWhenAccessEndsAndKeptWhenUnchanged() async throws {
        let owner = try await live.client("owner", models: [])
        let info = try await bucket(owner, .authenticated)
        let user = try await ctx.createTestUser(appId: live.app.appId)
        let member = try await live.client("member", models: [], token: user.jwt)
        let blobs = member.blobBuckets.blobs(info.bucketKey)
        let ownerBlobs = owner.blobBuckets.blobs(info.bucketId)

        let downloaded = try await ownerBlobs.upload(data: Data("downloaded".utf8))
        let deleted = try await ownerBlobs.upload(data: Data("to delete".utf8))
        let revoked = try await ownerBlobs.upload(data: Data("to revoke".utf8))
        _ = try await blobs.read(blobId: downloaded.blobId)
        _ = try await blobs.read(blobId: deleted.blobId)
        _ = try await blobs.read(blobId: revoked.blobId)
        let uploaded = try await blobs.upload(data: Data("uploaded here".utf8))
        let uploadCopy = await member.blobManager.localCopy(family: .bucket, documentId: info.bucketKey, blobId: uploaded.blobId, disposition: .inline)
        XCTAssertNotNil(uploadCopy?.etag, "the upload's answer carried a tag")

        // Unchanged: 304, for a downloaded copy and for this device's upload.
        await member.blobManager.backdateLocalCopies(by: Self.stale)
        let same = try await blobs.read(blobId: downloaded.blobId)
        XCTAssertEqual(same, Data("downloaded".utf8))
        let downloadedOutcome = await lastRevalidation(member, .bucket, info.bucketKey, downloaded.blobId)
        XCTAssertEqual(downloadedOutcome, 304)
        let mine = try await blobs.read(blobId: uploaded.blobId)
        XCTAssertEqual(mine, Data("uploaded here".utf8))
        let uploadedOutcome = await lastRevalidation(member, .bucket, info.bucketKey, uploaded.blobId)
        XCTAssertEqual(uploadedOutcome, 304, "the upload answer's tag is the download route's")

        // Deleted by another client: 404 removes the copy.
        _ = try await owner.blobBuckets.delete(bucketIdOrKey: info.bucketId, blobId: deleted.blobId)
        let notFound = await db3BlobRefusal { _ = try await blobs.read(blobId: deleted.blobId) }
        XCTAssertEqual(notFound.0, 404)

        // The bucket switched to admin-only: 403 removes the copy.
        _ = try await owner.blobBuckets.updateBucket(bucketIdOrKey: info.bucketId, params: UpdateBlobBucketParams(preset: .adminOnly))
        let refused = await db3BlobRefusal { _ = try await blobs.read(blobId: revoked.blobId) }
        XCTAssertEqual(refused.0, 403)

        member.setNetworkMode(.offline)
        let deletedGone = await isOffline { _ = try await blobs.read(blobId: deleted.blobId) }
        let revokedGone = await isOffline { _ = try await blobs.read(blobId: revoked.blobId) }
        XCTAssertTrue(deletedGone, "the 404 removed the copy")
        XCTAssertTrue(revokedGone, "the 403 removed the copy")
        member.setNetworkMode(.online)
    }

    func testAStaleDb3CopyIsRemovedAfterTheGrantIsRevoked() async throws {
        let owner = try await live.client("owner", models: [])
        let db3Id = try await createdOnServer(owner, title: "Revoked").id
        let stored = try await owner.db3.blobs(db3Id).upload(data: Data("shared".utf8))
        let reader = try await ctx.createTestUser(appId: live.app.appId)
        _ = try await owner.db3.permissions(db3Id).set(.user(reader.userId, permission: "reader"))
        let readerClient = try await live.client("reader", models: [], token: reader.jwt)
        let blobs = readerClient.db3.blobs(db3Id)
        _ = try await blobs.read(blobId: stored.blobId)

        try await owner.db3.permissions(db3Id).remove(.userId(reader.userId))
        await readerClient.blobManager.backdateLocalCopies(by: Self.stale)
        let refused = await db3BlobRefusal { _ = try await blobs.read(blobId: stored.blobId) }
        XCTAssertEqual(refused.0, 403)
        readerClient.setNetworkMode(.offline)
        let gone = await isOffline { _ = try await blobs.read(blobId: stored.blobId) }
        XCTAssertTrue(gone)
        readerClient.setNetworkMode(.online)
    }

    // MARK: - Behavior 31

    func testAnEvictedDb3sCopiesAreGone() async throws {
        let owner = try await live.client("owner", models: [])
        let db3Id = try await createdOnServer(owner, title: "Evicted").id
        let blobs = owner.db3.blobs(db3Id)
        let stored = try await blobs.upload(data: Data("cached".utf8))
        let other = try await owner.db3.blobs(db3Id).upload(data: Data("read".utf8))
        _ = try await blobs.read(blobId: other.blobId, force: true)
        try await owner.db3.evict(db3Id)
        try await eventually(timeout: 5, description: "the db3's copies are dropped") {
            await owner.blobManager.localCopy(family: .db3, documentId: db3Id, blobId: other.blobId, disposition: .inline) == nil
        }
        owner.setNetworkMode(.offline)
        let uploadedGone = await isOffline { _ = try await blobs.read(blobId: stored.blobId) }
        let readGone = await isOffline { _ = try await blobs.read(blobId: other.blobId) }
        XCTAssertTrue(uploadedGone)
        XCTAssertTrue(readGone)
        owner.setNetworkMode(.online)
    }

    // MARK: - Behavior 48

    func testABlobStoredAgainWithOtherBytesIsReadAsTheNewBytes() async throws {
        let owner = try await live.client("owner", models: [])
        let info = try await bucket(owner, .authenticated)
        let user = try await ctx.createTestUser(appId: live.app.appId)
        let device = try await live.client("device", models: [], token: user.jwt)
        let blobs = device.blobBuckets.blobs(info.bucketKey)
        let blobId = ULID.generate()
        _ = try await blobs.upload(data: Data("old bytes".utf8), options: BucketBlobUploadOptions(blobId: blobId))
        let oldCopy = await device.blobManager.localCopy(family: .bucket, documentId: info.bucketKey, blobId: blobId, disposition: .inline)
        XCTAssertEqual(oldCopy?.data, Data("old bytes".utf8))

        let ownerBlobs = owner.blobBuckets.blobs(info.bucketId)
        _ = try await ownerBlobs.delete(blobId: blobId)
        _ = try await ownerBlobs.upload(data: Data("new bytes!".utf8), options: BucketBlobUploadOptions(blobId: blobId))

        await device.blobManager.backdateLocalCopies(by: Self.stale)
        let read = try await blobs.read(blobId: blobId)
        XCTAssertEqual(read, Data("new bytes!".utf8), "the old bytes are never confirmed")
        let outcome = await lastRevalidation(device, .bucket, info.bucketKey, blobId)
        XCTAssertEqual(outcome, 200)
        let newCopy = await device.blobManager.localCopy(family: .bucket, documentId: info.bucketKey, blobId: blobId, disposition: .inline)
        XCTAssertEqual(newCopy?.data, Data("new bytes!".utf8))
        XCTAssertNotNil(newCopy?.etag)
        XCTAssertNotEqual(newCopy?.etag, oldCopy?.etag, "kept under the new tag")
        device.setNetworkMode(.offline)
        let next = try await blobs.read(blobId: blobId)
        XCTAssertEqual(next, Data("new bytes!".utf8), "the next read is the copy")
        device.setNetworkMode(.online)
    }

    // MARK: - E9

    func testASignedOutCopyIsNotServedAfterASignIn() async throws {
        let owner = try await live.client("owner", models: [])
        let info = try await bucket(owner, .publicAccess)
        let stored = try await owner.blobBuckets.blobs(info.bucketId).upload(data: Data("public".utf8))
        let signedOut = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: TestConfig.httpUrl, wsUrl: TestConfig.wsUrl, appId: live.app.appId, token: nil, offline: false,
            globalAdminAppId: TestConfig.globalAdminAppId, wsHeaders: ["X-Global-Admin-App-Id": TestConfig.globalAdminAppId],
            logLevel: .warn, storageConfig: .memory, autoNetwork: false
        ))
        defer { Task { await signedOut.destroy() } }
        _ = await signedOut.waitForStorageReady()
        let blobs = signedOut.blobBuckets.blobs(info.bucketKey)
        let read = try await blobs.read(blobId: stored.blobId)
        XCTAssertEqual(read, Data("public".utf8))
        let kept = await signedOut.blobManager.localCopy(family: .bucket, documentId: info.bucketKey, blobId: stored.blobId, disposition: .inline)
        XCTAssertNotNil(kept)
        XCTAssertNil(kept?.userId, "kept under no user")
        signedOut.setNetworkMode(.offline)
        let copy = try await blobs.read(blobId: stored.blobId)
        XCTAssertEqual(copy, Data("public".utf8))

        let user = try await ctx.createTestUser(appId: live.app.appId)
        signedOut.updateToken(user.jwt)
        let afterSignIn = await isOffline { _ = try await blobs.read(blobId: stored.blobId) }
        XCTAssertTrue(afterSignIn, "not served once a user signs in")
    }
}

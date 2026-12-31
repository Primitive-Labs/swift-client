import XCTest
@testable import JsBaoClient

/// #6247 (project `blob-api-unification` phase 4, criterion 6) — the bucket
/// blob object, `client.blobBuckets.blobs(bucket)`, against the dev server.
///
/// Behaviors 1, 2, 4, 5, 6, 8, 9, 10, 18, 37 and 38 and edge case E3:
/// every method answers what it documents for a member of an
/// `authenticated` bucket; a member of an `admin-only` bucket gets the
/// server's 403 from each and nothing is cached or queued; a key of another
/// app is refused.
final class BucketBlobsLiveTests: XCTestCase {
    private var ctx: TestContext!
    private var live: RecordLogLiveApp!

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        live = try RecordLogLiveApp(ctx: ctx, app: try await ctx.createTestApp(name: "swift-bucket-blobs-6247"))
    }

    override func tearDown() async throws {
        await live?.destroy()
        await ctx?.cleanup()
    }

    /// A bucket made through the admin API: no app user manages buckets (#6968).
    private func bucket(_ preset: BlobBucketPreset, in app: RecordLogLiveApp? = nil) async throws -> BlobBucketInfo {
        try await ctx.createBlobBucket(appId: (app ?? live).app.appId, params: CreateBlobBucketParams(
            bucketKey: "swift6247-\(ULID.generate().lowercased())", name: "Swift 6247", ttlTier: .permanent, preset: preset
        ))
    }

    private func member() async throws -> (TestUser, JsBaoClient) {
        let user = try await ctx.createTestUser(appId: live.app.appId)
        return (user, try await live.client("member-\(user.userId.prefix(6))", models: [], token: user.jwt))
    }

    private func isOffline(_ body: () async throws -> Void) async -> Bool {
        await db3BlobRefusal(body).1 == JsBaoErrorCode.offline.rawValue
    }

    private struct Note: Codable, Equatable { let text: String }

    // MARK: - Behaviors 1, 2, 4, 5, 6, 8, 9, 10, 18 and E3

    func testEveryMethodAnswersForAMemberOfAnAuthenticatedBucket() async throws {
        let owner = try await live.client("owner", models: [])
        let info = try await bucket(.authenticated)
        let (user, client) = try await member()
        let blobs = client.blobBuckets.blobs(info.bucketKey)
        XCTAssertEqual(blobs.bucket, info.bucketKey)

        // 1: the upload lands and is listed with its tags.
        let bytes = Data("tagged \(UUID().uuidString)".utf8)
        let uploaded = try await blobs.upload(
            data: bytes, options: BucketBlobUploadOptions(filename: "tagged.txt", contentType: "text/plain", tags: ["a", "b"])
        )
        XCTAssertEqual(uploaded.bytesTransferred, bytes.count)
        XCTAssertEqual(uploaded.numBytes, bytes.count)
        let page = try await owner.blobBuckets.blobs(info.bucketId).list(limit: 100)
        XCTAssertEqual(page.items.first { $0.blobId == uploaded.blobId }?.tags, ["a", "b"])
        // 4
        let file = try await blobs.uploadFile(data: Data("file".utf8), options: BucketBlobUploadOptions(filename: "f.txt"))
        XCTAssertEqual(file.numBytes, 4)
        XCTAssertEqual(file.bytesTransferred, 4)

        // 2: an id of the caller's; the same bytes again; other bytes.
        let chosen = ULID.generate()
        let first = try await blobs.upload(data: Data("chosen".utf8), options: BucketBlobUploadOptions(blobId: chosen))
        XCTAssertEqual(first.blobId, chosen)
        XCTAssertEqual(first.bytesTransferred, 6)
        let again = try await blobs.upload(data: Data("chosen".utf8), options: BucketBlobUploadOptions(blobId: chosen))
        XCTAssertEqual(again.bytesTransferred, 0)
        let conflict = await db3BlobRefusal {
            _ = try await blobs.upload(data: Data("other!".utf8), options: BucketBlobUploadOptions(blobId: chosen))
        }
        XCTAssertEqual(conflict.0, 409)
        let queuedAfterConflict = await blobs.uploadsAsync()
        XCTAssertTrue(queuedAfterConflict.isEmpty, "a 409 queues nothing")
        let stored = try await owner.blobBuckets.blobs(info.bucketId).list(limit: 100)
        XCTAssertEqual(stored.items.filter { $0.blobId == chosen }.count, 1, "one object stored")

        // 5: three blobs page as two and one; get answers the ten fields.
        let paged = try await bucket(.authenticated)
        let pagedBlobs = client.blobBuckets.blobs(paged.bucketId)
        for n in 1...3 { _ = try await pagedBlobs.upload(data: Data("page \(n)".utf8)) }
        let firstPage = try await pagedBlobs.list(limit: 2)
        XCTAssertEqual(firstPage.items.count, 2)
        XCTAssertTrue(firstPage.hasMore)
        let cursor = try XCTUnwrap(firstPage.nextCursor)
        let secondPage = try await pagedBlobs.list(limit: 2, cursor: cursor)
        XCTAssertEqual(secondPage.items.count, 1)
        XCTAssertEqual(Set((firstPage.items + secondPage.items).map(\.blobId)).count, 3)
        let got = try await blobs.get(blobId: uploaded.blobId)
        XCTAssertEqual(got.blobId, uploaded.blobId)
        XCTAssertEqual(got.bucketId, info.bucketId)
        XCTAssertEqual(got.filename, "tagged.txt")
        XCTAssertEqual(got.contentType, "text/plain")
        XCTAssertEqual(got.numBytes, bytes.count)
        XCTAssertEqual(got.sha256, BlobManager.sha256Base64(bytes))
        XCTAssertEqual(got.tags, ["a", "b"])
        XCTAssertEqual(got.createdBy, user.userId)
        XCTAssertNotNil(got.createdAt)
        XCTAssertNotNil(got.etag)

        // 6: read, then the copy with no request; the typed forms.
        let other = owner.blobBuckets.blobs(info.bucketId)
        let json = try await other.upload(data: try JSONEncoder().encode(Note(text: "hi")), options: BucketBlobUploadOptions(contentType: "application/json"))
        let read = try await blobs.read(blobId: uploaded.blobId)
        XCTAssertEqual(read, bytes)
        let text = try await blobs.read(blobId: uploaded.blobId, as: String.self)
        XCTAssertEqual(text, String(data: bytes, encoding: .utf8))
        let note = try await blobs.read(blobId: json.blobId, as: Note.self)
        XCTAssertEqual(note, Note(text: "hi"))
        client.setNetworkMode(.offline)
        let copy = try await blobs.read(blobId: json.blobId)
        XCTAssertEqual(try JSONDecoder().decode(Note.self, from: copy), Note(text: "hi"), "the second read is the copy")
        client.setNetworkMode(.online)

        // 8: the request carries the token; the bare URL does not.
        let request = try blobs.downloadRequest(blobId: uploaded.blobId)
        let (sent, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(sent, bytes)
        var bare = URLRequest(url: try XCTUnwrap(URL(string: blobs.downloadUrl(blobId: uploaded.blobId))))
        bare.setValue(TestConfig.globalAdminAppId, forHTTPHeaderField: "X-Global-Admin-App-Id")
        let (_, bareResponse) = try await URLSession(configuration: .ephemeral).data(for: bare)
        // The bucket route answers every preset refusal, a signed-out one
        // included, with 403 (the db3 route answers 401).
        XCTAssertEqual((bareResponse as? HTTPURLResponse)?.statusCode, 403, "the bare URL is refused")

        // 18: prefetch keeps what it can and skips a refusal.
        let p1 = try await other.upload(data: Data("p1".utf8))
        let p2 = try await other.upload(data: Data("p2".utf8))
        let missing = ULID.generate()
        await blobs.prefetch(blobIds: [p1.blobId, missing, p2.blobId])
        client.setNetworkMode(.offline)
        let r1 = try await blobs.read(blobId: p1.blobId)
        let r2 = try await blobs.read(blobId: p2.blobId)
        XCTAssertEqual(r1, Data("p1".utf8))
        XCTAssertEqual(r2, Data("p2".utf8))
        let skipped = await isOffline { _ = try await blobs.read(blobId: missing) }
        XCTAssertTrue(skipped, "the refused id was skipped")

        // E3: retainLocal false keeps no copy once it lands.
        client.setNetworkMode(.online)
        let unkept = try await blobs.upload(data: Data("unkept".utf8), options: BucketBlobUploadOptions(retainLocal: false))
        client.setNetworkMode(.offline)
        let unkeptGone = await isOffline { _ = try await blobs.read(blobId: unkept.blobId) }
        XCTAssertTrue(unkeptGone)
        client.setNetworkMode(.online)

        // 9: delete removes it on the server and here.
        let deleted = try await blobs.delete(blobId: uploaded.blobId)
        XCTAssertTrue(deleted.deleted)
        let afterDelete = await db3BlobRefusal { _ = try await other.get(blobId: uploaded.blobId) }
        XCTAssertEqual(afterDelete.0, 404)
        client.setNetworkMode(.offline)
        let deletedGone = await isOffline { _ = try await blobs.read(blobId: uploaded.blobId) }
        XCTAssertTrue(deletedGone, "the copy goes")
        client.setNetworkMode(.online)

        // 10: one batch.
        let batch = try await blobs.deleteBatch(blobIds: [p1.blobId, p2.blobId])
        XCTAssertEqual(batch.deleted, 2)
        XCTAssertEqual(batch.bucketId, info.bucketId)
        let remaining = try await owner.blobBuckets.blobs(info.bucketId).list(limit: 100).items.map(\.blobId)
        XCTAssertFalse(remaining.contains(p1.blobId))
        XCTAssertFalse(remaining.contains(p2.blobId))
        client.setNetworkMode(.offline)
        let batchGone = await isOffline { _ = try await blobs.read(blobId: p1.blobId) }
        XCTAssertTrue(batchGone)
        client.setNetworkMode(.online)
    }

    // MARK: - Behavior 37

    func testAMemberOfAnAdminOnlyBucketIsRefusedByEveryMethod() async throws {
        let info = try await bucket(.adminOnly)
        let stored = try await live.console().blobBuckets.blobs(info.bucketId).upload(data: Data("admin".utf8))
        let (_, client) = try await member()
        let blobs = client.blobBuckets.blobs(info.bucketKey)
        let chosen = ULID.generate()

        let upload = await db3BlobRefusal { _ = try await blobs.upload(data: Data("x".utf8), options: BucketBlobUploadOptions(blobId: chosen)) }
        let read = await db3BlobRefusal { _ = try await blobs.read(blobId: stored.blobId) }
        let list = await db3BlobRefusal { _ = try await blobs.list() }
        let get = await db3BlobRefusal { _ = try await blobs.get(blobId: stored.blobId) }
        let delete = await db3BlobRefusal { _ = try await blobs.delete(blobId: stored.blobId) }
        let batch = await db3BlobRefusal { _ = try await blobs.deleteBatch(blobIds: [stored.blobId]) }
        for (name, outcome) in [("upload", upload), ("read", read), ("list", list), ("get", get), ("delete", delete), ("deleteBatch", batch)] {
            XCTAssertEqual(outcome.0, 403, "\(name): \(String(describing: outcome.1))")
        }
        let queued = await blobs.uploadsAsync()
        XCTAssertTrue(queued.isEmpty, "nothing is queued")
        client.setNetworkMode(.offline)
        let noUploadCopy = await isOffline { _ = try await blobs.read(blobId: chosen) }
        let noReadCopy = await isOffline { _ = try await blobs.read(blobId: stored.blobId) }
        XCTAssertTrue(noUploadCopy, "no copy of the refused upload")
        XCTAssertTrue(noReadCopy, "no copy of the refused read")
        client.setNetworkMode(.online)
    }

    // MARK: - Behavior 38

    func testABucketKeyThatExistsOnlyInAnotherAppIsRefused() async throws {
        let otherApp = try RecordLogLiveApp(ctx: ctx, app: try await ctx.createTestApp(name: "swift-bucket-blobs-6247-b"))
        do {
            let otherOwner = try await otherApp.client("owner-b", models: [])
            let info = try await bucket(.authenticated, in: otherApp)
            let stored = try await otherOwner.blobBuckets.blobs(info.bucketId).upload(data: Data("in app B".utf8))
            let owner = try await live.client("owner", models: [])
            let blobs = owner.blobBuckets.blobs(info.bucketKey)
            let chosen = ULID.generate()
            let read = await db3BlobRefusal { _ = try await blobs.read(blobId: stored.blobId) }
            let upload = await db3BlobRefusal {
                _ = try await blobs.upload(data: Data("x".utf8), options: BucketBlobUploadOptions(blobId: chosen))
            }
            XCTAssertNotNil(read.0, "read is refused")
            XCTAssertTrue((400..<500).contains(read.0 ?? 0), "\(read)")
            XCTAssertTrue((400..<500).contains(upload.0 ?? 0), "\(upload)")
            let queued = await blobs.uploadsAsync()
            XCTAssertTrue(queued.isEmpty)
            owner.setNetworkMode(.offline)
            let noCopy = await isOffline { _ = try await blobs.read(blobId: stored.blobId) }
            let noUploadCopy = await isOffline { _ = try await blobs.read(blobId: chosen) }
            XCTAssertTrue(noCopy)
            XCTAssertTrue(noUploadCopy)
            owner.setNetworkMode(.online)
        } catch {
            await otherApp.destroy()
            throw error
        }
        await otherApp.destroy()
    }
}

import XCTest
@testable import JsBaoClient

/// #7704 behavior 5 — the five deprecated bucket calls still work against
/// the dev server for a console admin's token, the one session the server
/// admits: released apps can call them, so they are deprecated, not removed.
/// Every other suite makes its buckets with `TestContext`'s admin-route
/// helpers. The tests are marked deprecated because they call the five on
/// purpose; `pnpm swift:check:warnings` refuses such a call anywhere else.
final class BucketAdminCallsDeprecatedLiveTests: XCTestCase {
    private var ctx: TestContext!
    private var live: RecordLogLiveApp!

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        live = try RecordLogLiveApp(ctx: ctx, app: try await ctx.createTestApp(name: "swift-bucket-admin-7704"))
    }

    override func tearDown() async throws {
        await live?.destroy()
        await ctx?.cleanup()
    }

    @available(*, deprecated)
    func testAConsoleTokenStillCreatesReadsChangesAndDeletesABucket() async throws {
        let buckets = try await live.console().blobBuckets
        let key = "swift7704-\(ULID.generate().lowercased())"

        let created = try await buckets.createBucket(params: CreateBlobBucketParams(
            bucketKey: key, name: "Swift 7704", ttlTier: .permanent, preset: .authenticated, description: "first"
        ))
        XCTAssertEqual(created.bucketKey, key)
        XCTAssertEqual(created.name, "Swift 7704")
        XCTAssertEqual(created.description, "first")
        XCTAssertEqual(created.preset, .authenticated)
        let read = try await buckets.getBucket(bucketIdOrKey: key)
        XCTAssertEqual(read, created)
        let listed = try await buckets.listBuckets()
        XCTAssertEqual(listed.filter { $0.bucketId == created.bucketId }, [created])

        let updated = try await buckets.updateBucket(
            bucketIdOrKey: key, params: UpdateBlobBucketParams(preset: .adminOnly, name: "Renamed", description: .clear)
        )
        XCTAssertEqual(updated.bucketId, created.bucketId)
        XCTAssertEqual(updated.name, "Renamed")
        XCTAssertEqual(updated.preset, .adminOnly)
        XCTAssertNil(updated.description)
        let reread = try await buckets.getBucket(bucketIdOrKey: created.bucketId)
        XCTAssertEqual(reread, updated)

        let deleted = try await buckets.deleteBucket(bucketIdOrKey: created.bucketId)
        XCTAssertTrue(deleted.deleted)
        let gone = await db3BlobRefusal { _ = try await buckets.getBucket(bucketIdOrKey: created.bucketId) }
        XCTAssertEqual(gone.0, 404)
    }

    /// The admin-route helpers every other suite uses: the same answers.
    @available(*, deprecated)
    func testTheAdminRouteHelpersCreateChangeAndDeleteABucket() async throws {
        let appId = live.app.appId
        let console = try await live.console().blobBuckets
        let created = try await ctx.createBlobBucket(appId: appId, params: CreateBlobBucketParams(
            bucketKey: "swift7704h-\(ULID.generate().lowercased())", name: "Helper", ttlTier: .permanent, preset: .authenticated
        ))
        let updated = try await ctx.updateBlobBucket(appId: appId, bucketIdOrKey: created.bucketId, params: UpdateBlobBucketParams(name: "Changed"))
        XCTAssertEqual(updated.name, "Changed")
        let read = try await console.getBucket(bucketIdOrKey: created.bucketKey)
        XCTAssertEqual(read, updated)
        let deleted = try await ctx.deleteBlobBucket(appId: appId, bucketIdOrKey: created.bucketId)
        XCTAssertTrue(deleted.deleted)
        let gone = await db3BlobRefusal { _ = try await console.getBucket(bucketIdOrKey: created.bucketId) }
        XCTAssertEqual(gone.0, 404)
    }
}

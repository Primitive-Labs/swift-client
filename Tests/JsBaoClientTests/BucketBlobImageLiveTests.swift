import SwiftUI
import XCTest
@testable import JsBaoClient
@testable import JsBaoClientUI

/// #6247 behavior 35 (criterion 7) — `BlobImage` shows a bucket blob from
/// the dev server: a signed-in member of an `authenticated` bucket, with no
/// local copy, reaches `.success`; a member of an `admin-only` bucket ends in
/// `.failure` carrying the route's 403.
@MainActor
final class BucketBlobImageLiveTests: XCTestCase {

    /// A 1x1 transparent PNG.
    private static let png = Data(
        base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="
    )!

    func testAMemberSeesTheImageAndAnAdminOnlyBucketRefusesIt() async throws {
        let ctx = TestContext()
        try await ctx.initialize()
        let live = try RecordLogLiveApp(ctx: ctx, app: try await ctx.createTestApp(name: "swift-bucket-image-6247"))
        do {
            let owner = try await live.client("owner", models: [])
            // The buckets are made through the admin API, and only the console writes to the admin-only one (#6968).
            let console = try await live.console()
            let appId = live.app.appId
            func bucket(_ preset: BlobBucketPreset) async throws -> BlobBucketInfo {
                try await ctx.createBlobBucket(appId: appId, params: CreateBlobBucketParams(
                    bucketKey: "swift6247i-\(ULID.generate().lowercased())", name: "Pictures", ttlTier: .permanent, preset: preset
                ))
            }
            let open = try await bucket(.authenticated)
            let closed = try await bucket(.adminOnly)
            let options = BucketBlobUploadOptions(filename: "dot.png", contentType: "image/png")
            let shownId = try await owner.blobBuckets.blobs(open.bucketId).upload(data: Self.png, options: options).blobId
            let refusedId = try await console.blobBuckets.blobs(closed.bucketId).upload(data: Self.png, options: options).blobId

            let member = try await ctx.createTestUser(appId: live.app.appId)
            let memberClient = try await live.client("member", models: [], token: member.jwt)
            let shown = BlobImageLoader()
            await shown.load(memberClient.blobBuckets.blobs(open.bucketKey), blobId: shownId)
            XCTAssertNotNil(shown.phase.image, "\(String(describing: shown.phase.error))")

            let request = try memberClient.blobBuckets.blobs(open.bucketKey).downloadRequest(blobId: shownId)
            let (bytes, response) = try await URLSession(configuration: .ephemeral).data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(bytes, Self.png)

            let refused = BlobImageLoader()
            await refused.load(memberClient.blobBuckets.blobs(closed.bucketKey), blobId: refusedId)
            XCTAssertNil(refused.phase.image)
            XCTAssertEqual((refused.phase.error as? HttpError)?.status, 403, "\(String(describing: refused.phase.error))")
        } catch {
            await live.destroy()
            await ctx.cleanup()
            throw error
        }
        await live.destroy()
        await ctx.cleanup()
    }
}

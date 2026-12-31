import XCTest
@testable import JsBaoClient

/// #6244 behavior 28 — a bucket's blob object speaks the db3 blob contract
/// against the dev server (project `blob-api-unification` phase 2), through
/// `client.blobBuckets.blobs(_:)` since #6254 removed the flat calls.
///
/// `upload` stores under the `blobId` it is given, or a ULID it mints, with
/// the bytes' size and SHA-256: the same bytes again transfer nothing, other
/// bytes throw 409, and a non-ULID id is refused on the device. `get`, `read`
/// and `list` read the routes, and `BucketBlobInfo` decodes `createdAt`. The
/// bytes are also read by a raw download, so they are the server's and not a
/// local copy.
final class BlobBucketsContractLiveTests: XCTestCase {

    private func isULID(_ id: String) -> Bool {
        id.range(of: "^[0-7][0-9A-HJKMNP-TV-Z]{25}$", options: .regularExpression) != nil
    }

    private func thrown(_ call: () async throws -> BlobUploadResult) async -> (any Error)? {
        do {
            _ = try await call()
            return nil
        } catch {
            return error
        }
    }

    func testUploadUnderAnIdRepeatsConflictsAndReadsThroughTheNewRoutes() async throws {
        let ctx = TestContext()
        try await ctx.initialize()
        let live = try RecordLogLiveApp(ctx: ctx, app: try await ctx.createTestApp(name: "swift-bucket-contract-6244"))
        do {
            let owner = try await live.client("owner", models: [])
            let bucket = try await ctx.createBlobBucket(
                appId: live.app.appId,
                params: CreateBlobBucketParams(
                    bucketKey: "swift6244-\(ULID.generate().lowercased())",
                    name: "Swift contract",
                    ttlTier: .permanent,
                    preset: .authenticated
                )
            )
            let blobs = owner.blobBuckets.blobs(bucket.bucketId)

            let minted = try await blobs.upload(
                data: Data("minted".utf8), options: BucketBlobUploadOptions(filename: "minted.txt", contentType: "text/plain")
            )
            XCTAssertTrue(isULID(minted.blobId), minted.blobId)
            XCTAssertEqual(minted.bytesTransferred, 6)
            let mintedMeta = try await blobs.get(blobId: minted.blobId)
            XCTAssertNotNil(mintedMeta.createdAt)

            let blobId = ULID.generate()
            let chosen = try await blobs.upload(
                data: Data("chosen".utf8),
                options: BucketBlobUploadOptions(filename: "chosen.txt", contentType: "text/plain", tags: ["t"], blobId: blobId)
            )
            XCTAssertEqual(chosen.blobId, blobId)
            XCTAssertEqual(chosen.bytesTransferred, 6)
            let chosenMeta = try await blobs.get(blobId: blobId)

            let again = try await blobs.upload(
                data: Data("chosen".utf8),
                options: BucketBlobUploadOptions(filename: "chosen.txt", contentType: "text/plain", blobId: blobId)
            )
            XCTAssertEqual(again.bytesTransferred, 0)
            let afterRepeat = try await blobs.get(blobId: blobId)
            XCTAssertEqual(afterRepeat.createdAt, chosenMeta.createdAt)

            let conflict = await thrown {
                try await blobs.upload(data: Data("other!".utf8), options: BucketBlobUploadOptions(filename: "chosen.txt", blobId: blobId))
            }
            XCTAssertEqual((conflict as? HttpError)?.status, 409, String(describing: conflict))
            let badId = await thrown {
                try await blobs.upload(data: Data("x".utf8), options: BucketBlobUploadOptions(filename: "x.txt", blobId: "not-a-ulid"))
            }
            XCTAssertEqual((badId as? JsBaoError)?.code, .invalidArgument, String(describing: badId))

            let meta = try await blobs.get(blobId: blobId)
            XCTAssertEqual(meta.blobId, blobId)
            XCTAssertEqual(meta.filename, "chosen.txt")
            XCTAssertEqual(meta.tags, ["t"])
            XCTAssertEqual(meta.createdAt, chosenMeta.createdAt)
            XCTAssertNotNil(meta.etag)

            let bytes = try await blobs.read(blobId: blobId)
            XCTAssertEqual(String(data: bytes, encoding: .utf8), "chosen")
            let served = try await BucketBlobTest.serverBytes(owner, bucket: bucket.bucketId, blobId: blobId)
            XCTAssertEqual(String(data: served, encoding: .utf8), "chosen")

            let listed = try await blobs.list(limit: 100)
            let item = listed.items.first { $0.blobId == blobId }
            XCTAssertEqual(item?.createdAt, meta.createdAt)
        } catch {
            await live.destroy()
            await ctx.cleanup()
            throw error
        }
        await live.destroy()
        await ctx.cleanup()
    }
}

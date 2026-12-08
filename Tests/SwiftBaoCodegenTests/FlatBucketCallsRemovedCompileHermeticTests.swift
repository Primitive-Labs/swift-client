import Foundation
import XCTest

/// #6254 behaviors 12 and 13 — the flat bucket blob calls are gone from
/// `BlobBucketsAPI`, held by the compiler (`swiftc -typecheck` against the
/// `JsBaoClient` module this test run built, through `LibraryTypecheck`).
///
/// - 12: a call to `upload(bucketIdOrKey:…)`, `list(bucketIdOrKey:)`,
///   `getMetadata`, `download`, either `delete(bucketIdOrKey:…)` or
///   `getSignedUrl`, and a use of `BlobSignedUrlResult`, each fail on their
///   own line, and no other line does.
/// - 13: bucket administration, `BlobBucketsAPI(transport:)`, `blobs(_:)`
///   with its object's calls, `uploadSigned(url:data:)` and the result types
///   the object and administration answer typecheck with no diagnostic.
final class FlatBucketCallsRemovedCompileHermeticTests: XCTestCase {

    private var directories: [URL] = []

    override func tearDown() {
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
        directories = []
        super.tearDown()
    }

    private func typecheck(_ source: String) throws -> (status: Int32, output: String) {
        let directory = try LibraryTypecheck.scratch("flat-bucket-calls-6254")
        directories.append(directory)
        let file = directory.appending(path: "usage.swift")
        try source.write(to: file, atomically: true, encoding: .utf8)
        return try LibraryTypecheck.typecheck([file], for: Self.self)
    }

    // MARK: - Behavior 12

    private static let refused = """
        import Foundation
        import JsBaoClient

        func flat(_ api: BlobBucketsAPI) async throws {
            _ = try await api.upload(bucketIdOrKey: "avatars", data: Data(), filename: "a.txt") // REFUSE
            _ = try await api.list(bucketIdOrKey: "avatars") // REFUSE
            _ = try await api.getMetadata(bucketIdOrKey: "avatars", blobId: "b") // REFUSE
            _ = try await api.download(bucketIdOrKey: "avatars", blobId: "b") // REFUSE
            _ = try await api.delete(bucketIdOrKey: "avatars", blobId: "b") // REFUSE
            _ = try await api.delete(bucketIdOrKey: "avatars", blobIds: ["b"]) // REFUSE
            _ = try await api.getSignedUrl(bucketIdOrKey: "avatars", blobId: "b") // REFUSE
        }

        func signedUrl(_ result: BlobSignedUrlResult) -> String { result.url } // REFUSE
        """

    func testEachFlatCallAndTheSignedUrlResultTypeFailOnTheirLine() throws {
        let result = try typecheck(Self.refused)
        XCTAssertNotEqual(result.status, 0, result.output)
        XCTAssertEqual(LibraryTypecheck.errorLines(result.output, file: "usage.swift"), LibraryTypecheck.refuseLines(Self.refused), result.output)
    }

    // MARK: - Behavior 13

    private static let accepted = """
        import Foundation
        import JsBaoClient

        func administration(_ api: BlobBucketsAPI) async throws {
            let created: BlobBucketInfo = try await api.createBucket(
                params: CreateBlobBucketParams(bucketKey: "avatars", name: "Avatars", ttlTier: .permanent, preset: .authenticated)
            )
            let all: [BlobBucketInfo] = try await api.listBuckets()
            let one: BlobBucketInfo = try await api.getBucket(bucketIdOrKey: created.bucketId)
            let updated: BlobBucketInfo = try await api.updateBucket(bucketIdOrKey: one.bucketId, params: UpdateBlobBucketParams(name: "A"))
            let removed: BlobDeletedResult = try await api.deleteBucket(bucketIdOrKey: updated.bucketId)
            _ = (all, removed.deleted)
        }

        func object(_ api: BlobBucketsAPI, png: Data) async throws {
            let blobs: BucketBlobContext = api.blobs("avatars")
            let uploaded: BlobUploadResult = try await blobs.upload(data: png, options: BucketBlobUploadOptions(contentType: "image/png"))
            let page: BucketBlobListResult = try await blobs.list(limit: 10, cursor: nil)
            let first: BucketBlobInfo? = page.items.first
            let info: BucketBlobInfo = try await blobs.get(blobId: uploaded.blobId)
            let bytes: Data = try await blobs.read(blobId: info.blobId)
            let signed: BlobSignedUrlsResult = try await blobs.getSignedUrls(blobIds: [info.blobId], expiresInSeconds: 600)
            let single: BlobDeleteResult = try await blobs.delete(blobId: info.blobId)
            let batch: BatchBlobDeleteResult = try await blobs.deleteBatch(blobIds: [info.blobId])
            let stored: BucketSignedUploadResult = try await api.uploadSigned(url: "https://example.test/blob-upload/t", data: png)
            _ = (first, bytes, signed, single, batch, stored)
        }

        func standalone(_ transport: any Transport) -> BucketBlobContext {
            BlobBucketsAPI(transport: transport).blobs("avatars")
        }
        """

    func testTheKeptSurfaceTypechecks() throws {
        let result = try typecheck(Self.accepted)
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertFalse(result.output.contains("error:"), result.output)
    }
}

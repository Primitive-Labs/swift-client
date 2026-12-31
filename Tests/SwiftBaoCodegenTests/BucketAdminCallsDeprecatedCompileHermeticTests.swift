import Foundation
import XCTest

/// #7704 behavior 4 — `BlobBucketsAPI.createBucket`, `updateBucket`,
/// `deleteBucket`, `listBuckets` and `getBucket` still compile, and each call draws a deprecation warning on
/// its own line; the calls an app user can make draw none. Held by the
/// compiler (`swiftc -typecheck` against the `JsBaoClient` module this test
/// run built, through `LibraryTypecheck`).
final class BucketAdminCallsDeprecatedCompileHermeticTests: XCTestCase {

    private static let source = """
        import Foundation
        import JsBaoClient

        func administration(_ api: BlobBucketsAPI) async throws {
            let params = CreateBlobBucketParams(bucketKey: "avatars", name: "Avatars", ttlTier: .permanent, preset: .authenticated)
            let created: BlobBucketInfo = try await api.createBucket(params: params) // WARN
            let updated: BlobBucketInfo = try await api.updateBucket(bucketIdOrKey: created.bucketId, params: UpdateBlobBucketParams(name: "A")) // WARN
            let removed: BlobDeletedResult = try await api.deleteBucket(bucketIdOrKey: updated.bucketId) // WARN
            let all: [BlobBucketInfo] = try await api.listBuckets() // WARN
            let one: BlobBucketInfo = try await api.getBucket(bucketIdOrKey: "avatars") // WARN
            _ = (removed.deleted, all, one)
        }

        func kept(_ api: BlobBucketsAPI, png: Data) async throws {
            let blobs: BucketBlobContext = api.blobs("avatars")
            let stored: BucketSignedUploadResult = try await api.uploadSigned(url: "https://example.test/blob-upload/t", data: png)
            _ = (blobs, stored)
        }
        """

    func testTheFiveBucketCallsCompileWithOneDeprecationWarningEach() throws {
        let directory = try LibraryTypecheck.scratch("bucket-admin-calls-7704")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "usage.swift")
        try Self.source.write(to: file, atomically: true, encoding: .utf8)
        let result = try LibraryTypecheck.typecheck([file], for: Self.self)

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(
            LibraryTypecheck.warningLines(result.output, file: "usage.swift"),
            LibraryTypecheck.lines(of: Self.source, marked: "// WARN"),
            result.output
        )
        for call in ["createBucket(params:)", "updateBucket(bucketIdOrKey:params:)", "deleteBucket(bucketIdOrKey:)", "listBuckets()", "getBucket(bucketIdOrKey:)"] {
            XCTAssertTrue(result.output.contains("warning: '\(call)' is deprecated"), "\(call): \(result.output)")
        }
    }
}

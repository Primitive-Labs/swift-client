import SwiftUI
import XCTest
@_spi(JsBaoClientUI) @testable import JsBaoClient
@testable import JsBaoClientUI

/// #6247 behaviors 33 and 34 (criterion 7) — `BlobImage` shows a bucket
/// blob, `BlobImage(client.blobBuckets.blobs(bucket), blobId:)`, the way the
/// bucket object's `read` reads it.
///
/// The loader serves the local copy first, else downloads with the client's
/// auth; it publishes `.success` for image bytes, `.failure` with
/// `.invalidArgument` for bytes that are not an image, and `.failure` with
/// the thrown error for a refusal or an offline miss. The load key tells a
/// bucket from a db3 of the same id string, and changes with the client, the
/// bucket and the blob. Downloads are counted at a capturing `URLProtocol`.
@MainActor
final class BucketBlobImageHermeticTests: XCTestCase {
    private typealias T = BucketBlobTest

    /// A 1x1 transparent PNG.
    private static let png = Data(
        base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="
    )!

    override func setUp() {
        super.setUp()
        BlobDownloadCaptureURLProtocol.reset()
    }

    private func manager(online: Bool = true, token: String = "image-token") -> (BlobManager, RecordingTransport) {
        let transport = T.transport()
        let manager = T.manager(
            transport, online: LockedBox(online), token: { token }, session: makeCaptureSession()
        )
        return (manager, transport)
    }

    private func bucket(_ bucket: String = "pictures", online: Bool = true) -> BucketBlobContext {
        let (manager, transport) = manager(online: online)
        return T.blobs(transport, manager, bucket)
    }

    private func code(_ phase: BlobImagePhase) -> JsBaoErrorCode? {
        (phase.error as? JsBaoError)?.code
    }

    // MARK: - Behavior 33

    func testTheThreeInitializersTakeABucketsBlobs() {
        let context = bucket()
        let plain = BlobImage(context, blobId: "B1")
        let withPlaceholder = BlobImage(context, blobId: "B1") { image in
            image.resizable()
        } placeholder: {
            ProgressView()
        }
        let phased = BlobImage(context, blobId: "B1") { phase in
            switch phase {
            case .success(let image): image.resizable()
            case .failure: Color.red
            case .empty: ProgressView()
            }
        }
        XCTAssertTrue(type(of: plain) == BlobImage<Image>.self)
        _ = (withPlaceholder, phased)
    }

    func testTheLocalCopyIsShownWithNothingSent() async throws {
        let context = bucket()
        let blobId = try await context.upload(data: Self.png, options: BucketBlobUploadOptions(contentType: "image/png")).blobId
        let loader = BlobImageLoader()
        await loader.load(context, blobId: blobId)
        XCTAssertNotNil(loader.phase.image, "\(String(describing: loader.phase.error))")
        XCTAssertEqual(loader.loadedKey?.blobId, blobId)
        XCTAssertTrue(BlobDownloadCaptureURLProtocol.requests.isEmpty)
    }

    func testWithNoCopyItDownloadsOnceWithTheClientsAuth() async throws {
        let context = bucket()
        BlobDownloadCaptureURLProtocol.configure(status: 200, body: Self.png)
        let loader = BlobImageLoader()
        await loader.load(context, blobId: "B1")
        XCTAssertNotNil(loader.phase.image, "\(String(describing: loader.phase.error))")
        let sent = BlobDownloadCaptureURLProtocol.requests
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.url, context.downloadUrl(blobId: "B1", disposition: .inline))
        XCTAssertEqual(sent.first?.headers["Authorization"], "Bearer image-token")
    }

    func testBytesThatAreNotAnImageFailInvalidArgument() async throws {
        let context = bucket()
        let blobId = try await context.upload(data: Data("not a picture".utf8)).blobId
        let loader = BlobImageLoader()
        await loader.load(context, blobId: blobId)
        XCTAssertNil(loader.phase.image)
        XCTAssertEqual(code(loader.phase), .invalidArgument)
    }

    func testARefusalAndAnOfflineMissFailWithTheThrownError() async {
        let refused = bucket()
        BlobDownloadCaptureURLProtocol.configure(status: 403, body: Data(#"{"error":"Access denied"}"#.utf8))
        let loader = BlobImageLoader()
        await loader.load(refused, blobId: "B1")
        XCTAssertNil(loader.phase.image)
        XCTAssertEqual((loader.phase.error as? HttpError)?.status, 403)

        BlobDownloadCaptureURLProtocol.reset()
        let offline = bucket(online: false)
        await loader.load(offline, blobId: "B1")
        XCTAssertEqual(code(loader.phase), .offline)
        XCTAssertTrue(BlobDownloadCaptureURLProtocol.requests.isEmpty)
    }

    // MARK: - Behavior 34

    func testTheLoadKeyTellsABucketFromADb3AndChangesWithEachPart() async throws {
        let (manager, transport) = manager()
        let buckets = BlobBucketsAPI(transport: transport, blobManager: manager)
        let db3 = Db3API(lifecycle: Db3Lifecycle(deps: Db3LifecycleDeps()), transport: transport, blobManager: manager)
        let bucketKey = BlobImageLoadKey(buckets.blobs("X"), blobId: "B1")
        XCTAssertEqual(bucketKey, BlobImageLoadKey(buckets.blobs("X"), blobId: "B1"), "a new context of the same bucket")
        XCTAssertNotEqual(bucketKey, BlobImageLoadKey(db3.blobs("X"), blobId: "B1"), "a db3 of the same id string")
        XCTAssertNotEqual(bucketKey, BlobImageLoadKey(buckets.blobs("Y"), blobId: "B1"), "another bucket")
        XCTAssertNotEqual(bucketKey, BlobImageLoadKey(buckets.blobs("X"), blobId: "B2"), "another blob")
        XCTAssertNotEqual(bucketKey, BlobImageLoadKey(bucket("X"), blobId: "B1"), "another client")

        // The loader restarts: a db3's image, then a bucket's of the same ids, offline with no copy.
        let blobId = try await db3.blobs("X").upload(data: Self.png, options: BlobUploadSourceOptions(contentType: "image/png")).blobId
        let loader = BlobImageLoader()
        await loader.load(db3.blobs("X"), blobId: blobId)
        XCTAssertNotNil(loader.phase.image)
        let offlineBucket = bucket("X", online: false)
        await loader.load(offlineBucket, blobId: blobId)
        XCTAssertNil(loader.phase.image, "the db3's image is not kept for the bucket")
        XCTAssertEqual(code(loader.phase), .offline)
        XCTAssertEqual(loader.loadedKey, BlobImageLoadKey(offlineBucket, blobId: blobId))
    }
}

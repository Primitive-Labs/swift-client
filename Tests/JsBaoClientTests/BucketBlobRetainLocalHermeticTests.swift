import XCTest
@testable import JsBaoClient

/// #6247 edge case E3 — a bucket upload made with `retainLocal: false`
/// keeps no local copy once it lands, whether its first PUT landed or it
/// went from the queue; while it is queued its bytes are kept, so an offline
/// read is served.
final class BucketBlobRetainLocalHermeticTests: XCTestCase {
    private typealias T = BucketBlobTest

    override func setUp() {
        super.setUp()
        BlobDownloadCaptureURLProtocol.reset()
    }

    func testRetainLocalFalseKeepsNoCopyOnceTheUploadLands() async throws {
        let transport = T.transport()
        let online = LockedBox(true)
        let manager = T.manager(transport, online: online, identity: LockedBox(T.identity("u-a")), session: makeCaptureSession())
        let blobs = T.blobs(transport, manager)
        let options = BucketBlobUploadOptions(retainLocal: false)

        // At once.
        let immediate = try await blobs.upload(data: Data("at once".utf8), options: options)
        XCTAssertEqual(immediate.bytesTransferred, 7)
        let immediateCopy = await manager.hasCachedBytes(documentId: "bkt", blobId: immediate.blobId, family: .bucket)
        XCTAssertFalse(immediateCopy, "no copy once the first PUT lands")

        // From the queue.
        online.value = false
        let queued = try await blobs.upload(data: Data("from the queue".utf8), options: options)
        XCTAssertEqual(queued.bytesTransferred, 0)
        let whileQueued = try await blobs.read(blobId: queued.blobId)
        XCTAssertEqual(whileQueued, Data("from the queue".utf8), "a queued upload keeps its bytes")
        online.value = true
        await manager.networkingChanged()
        try await eventually(timeout: 5, description: "the queued upload lands") { await blobs.uploadsAsync().isEmpty }
        let queuedCopy = await manager.hasCachedBytes(documentId: "bkt", blobId: queued.blobId, family: .bucket)
        XCTAssertFalse(queuedCopy, "no copy once it lands from the queue")
        XCTAssertEqual(T.puts(transport).count, 2)

        // The default keeps the copy.
        let kept = try await blobs.upload(data: Data("kept".utf8))
        let keptCopy = await manager.hasCachedBytes(documentId: "bkt", blobId: kept.blobId, family: .bucket)
        XCTAssertTrue(keptCopy)
        XCTAssertTrue(BlobDownloadCaptureURLProtocol.requests.isEmpty)
    }
}

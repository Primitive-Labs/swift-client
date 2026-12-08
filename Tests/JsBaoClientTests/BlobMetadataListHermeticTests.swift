import XCTest
@testable import JsBaoClient

/// #6755 behavior 25 — what the device decides before `getMetadataBatch` or
/// `list` with signed URLs sends anything. A bucket or db3 id of exactly `.`
/// or `..` throws `.invalidArgument`, and a db3 that lives only on this
/// device throws its existing refusal; in each case the transport saw no
/// call. No answer is involved: the recording transport is never asked.
final class BlobMetadataListHermeticTests: XCTestCase {
    private func recorder() -> RecordingTransport {
        RecordingTransport { call in
            XCTFail("no request may be sent: \(call.method.rawValue) \(call.path)")
            return BucketBlobTest.refusal(500)
        }
    }

    func testADotSegmentBucketIsRefusedOnTheDeviceAndNothingIsSent() async throws {
        for bucket in [".", ".."] {
            let transport = recorder()
            let blobs = BucketBlobTest.blobs(transport, BucketBlobTest.manager(transport), bucket)
            let batch = await BucketBlobTest.thrown { _ = try await blobs.getMetadataBatch(blobIds: [ULID.generate()]) }
            XCTAssertEqual(BucketBlobTest.code(batch), .invalidArgument, bucket)
            let list = await BucketBlobTest.thrown { _ = try await blobs.list(signedUrls: true, expiresInSeconds: 60) }
            XCTAssertEqual(BucketBlobTest.code(list), .invalidArgument, bucket)
            XCTAssertTrue(transport.calls.isEmpty, bucket)
        }
    }

    func testADotSegmentDb3IsRefusedOnTheDeviceAndNothingIsSent() async throws {
        for db3Id in [".", ".."] {
            let transport = recorder()
            let blobs = Db3BlobContext(db3Id: db3Id, transport: transport, blobManager: BucketBlobTest.manager(transport))
            let batch = await BucketBlobTest.thrown { _ = try await blobs.getMetadataBatch(blobIds: [ULID.generate()]) }
            XCTAssertEqual(BucketBlobTest.code(batch), .invalidArgument, db3Id)
            let list = await BucketBlobTest.thrown { _ = try await blobs.list(signedUrls: true, disposition: .inline) }
            XCTAssertEqual(BucketBlobTest.code(list), .invalidArgument, db3Id)
            XCTAssertTrue(transport.calls.isEmpty, db3Id)
        }
    }

    func testADb3ThatLivesOnlyOnThisDeviceIsRefusedAndNothingIsSent() async throws {
        let transport = recorder()
        let db3Id = ULID.generate()
        let blobs = Db3BlobContext(
            db3Id: db3Id, transport: transport, blobManager: BucketBlobTest.manager(transport),
            refusal: { JsBaoClient.db3LocalOnlyError(db3Id, call: "client.db3.blobs", instead: "it holds no blobs") }
        )
        let batch = await BucketBlobTest.thrown { _ = try await blobs.getMetadataBatch(blobIds: [ULID.generate()]) }
        XCTAssertEqual(BucketBlobTest.code(batch), .db3LocalOnly)
        let list = await BucketBlobTest.thrown { _ = try await blobs.list(signedUrls: true) }
        XCTAssertEqual(BucketBlobTest.code(list), .db3LocalOnly)
        XCTAssertTrue(transport.calls.isEmpty)
    }
}

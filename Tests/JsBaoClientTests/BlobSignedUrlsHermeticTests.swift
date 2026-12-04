import XCTest
@testable import JsBaoClient

/// #6250 behavior 25 — what the device decides before `getSignedUrls` sends
/// anything. A bucket or db3 id of exactly `.` or `..` throws
/// `.invalidArgument`, and a db3 that lives only on this device throws its
/// existing refusal; in each case the transport saw no call. No answer is
/// involved: the recording transport is never asked.
final class BlobSignedUrlsHermeticTests: XCTestCase {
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
            let error = await BucketBlobTest.thrown { _ = try await blobs.getSignedUrls(blobIds: [ULID.generate()]) }
            XCTAssertEqual(BucketBlobTest.code(error), .invalidArgument, bucket)
            XCTAssertTrue(transport.calls.isEmpty, bucket)
        }
    }

    func testADotSegmentDb3IsRefusedOnTheDeviceAndNothingIsSent() async throws {
        for db3Id in [".", ".."] {
            let transport = recorder()
            let blobs = Db3BlobContext(db3Id: db3Id, transport: transport, blobManager: BucketBlobTest.manager(transport))
            let error = await BucketBlobTest.thrown {
                _ = try await blobs.getSignedUrls(blobIds: [ULID.generate()], expiresInSeconds: 60, disposition: .inline)
            }
            XCTAssertEqual(BucketBlobTest.code(error), .invalidArgument, db3Id)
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
        let error = await BucketBlobTest.thrown { _ = try await blobs.getSignedUrls(blobIds: [ULID.generate()]) }
        XCTAssertEqual(BucketBlobTest.code(error), .db3LocalOnly)
        XCTAssertTrue(transport.calls.isEmpty)
    }
}

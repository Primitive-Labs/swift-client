import XCTest
@testable import JsBaoClient

/// #6247 (intent row R4b) — a db3 upload answered 409 is terminal, the same
/// rule as a bucket 409: 409 means other bytes are stored under that id, and
/// no retry changes that. A first PUT answered 409 throws and queues nothing;
/// a queued attempt answered 409 is dropped with one `willRetry: false`
/// event. `NOT_A_DB3` stays terminal and a document upload's 409 is still
/// retried.
final class Db3BlobConflictHermeticTests: XCTestCase {
    private typealias T = BucketBlobTest

    func testAFirstDb3PutAnswered409ThrowsAndKeepsNothing() async throws {
        let transport = T.transport(put: { _ in T.refusal(409, code: "SAME_CONTENT_CONFLICT") })
        let manager = T.manager(transport, identity: LockedBox(T.identity("u-a")))
        let error = await T.thrown {
            _ = try await manager.uploadFromSource(
                documentId: "D1", source: Data("other bytes".utf8), options: BlobUploadSourceOptions(), family: .db3
            )
        }
        XCTAssertEqual(T.status(error), 409, String(describing: error))
        let listed = await manager.listUploads(documentId: "D1", family: .db3)
        XCTAssertTrue(listed.isEmpty, "nothing queued")
        XCTAssertEqual(T.puts(transport).count, 1)
        XCTAssertTrue(T.puts(transport).allSatisfy { $0.path.hasPrefix("/db3/D1/blobs/") })
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(T.puts(transport).count, 1, "a 409 is not retried")
    }

    func testAQueuedDb3AttemptAnswered409IsDroppedWithOneTerminalEvent() async throws {
        let transport = T.transport(put: { _ in T.refusal(409, code: "SAME_CONTENT_CONFLICT") })
        let online = LockedBox(false)
        let events = BucketBlobEventSink()
        let manager = T.manager(transport, online: online, identity: LockedBox(T.identity("u-a")), emit: events.emit)
        let queued = try await manager.uploadFromSource(
            documentId: "D1", source: Data("queued".utf8), options: BlobUploadSourceOptions(), family: .db3
        )
        XCTAssertEqual(queued.bytesTransferred, 0)
        online.value = true
        await manager.networkingChanged()
        try await eventually(timeout: 5, description: "the queued attempt is dropped") {
            await manager.listUploads(documentId: "D1", family: .db3).isEmpty
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(T.puts(transport).count, 1, "a 409 is not retried")
        XCTAssertEqual(events.failed(queued.blobId).map(\.willRetry), [false])
        let copy = await manager.hasCachedBytes(documentId: "D1", blobId: queued.blobId, family: .db3)
        XCTAssertFalse(copy, "the retained bytes go with the upload")
    }

    func testTheRuleCoversDb3And409OnlyAndLeavesDocumentsAlone() {
        let conflict = HttpError(status: 409, message: "x")
        XCTAssertFalse(BlobManager.shouldQueueError(conflict, family: .db3))
        XCTAssertFalse(BlobManager.shouldQueueError(conflict, family: .bucket))
        XCTAssertTrue(BlobManager.shouldQueueError(conflict, family: .documents), "a document upload's 409 is still retried")
        for status in [408, 429, 500, 503] {
            XCTAssertTrue(BlobManager.shouldQueueError(HttpError(status: status, message: "x"), family: .db3), "\(status)")
        }
        for status in [400, 403, 404, 413] {
            XCTAssertFalse(BlobManager.shouldQueueError(HttpError(status: status, message: "x"), family: .db3), "\(status)")
        }
    }
}

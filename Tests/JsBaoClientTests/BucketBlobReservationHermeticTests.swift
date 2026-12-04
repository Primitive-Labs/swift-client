import XCTest
@testable import JsBaoClient

/// #6247 code second opinion (CSO-6247-008 and -009).
///
/// - 008: a bucket or blob id of exactly `.` or `..` is refused on the
///   device before any request. URL parsing removes those segments, so
///   `DELETE /blob-buckets/<bucket>/blobs/..` would reach the route that
///   deletes the whole bucket.
/// - 009: an upload of an id, deleted and then made again with the same id,
///   is a different upload: the first one's attempt, still in flight when
///   it was deleted, neither completes nor fails the second.
final class BucketBlobReservationHermeticTests: XCTestCase {
    private typealias T = BucketBlobTest

    override func setUp() {
        super.setUp()
        BlobDownloadCaptureURLProtocol.reset()
    }

    // MARK: - CSO-6247-008

    func testADotSegmentIsRefusedBeforeAnyRequest() async throws {
        let transport = RecordingTransport { call in
            if call.method == .put { return T.putAnswer(call) }
            if call.method == .delete { return T.json(["deleted": true]) }
            return T.json([:])
        }
        let manager = T.manager(transport, session: makeCaptureSession())
        let blobs = T.blobs(transport, manager)
        let valid = ULID.generate()

        for dots in [".", ".."] {
            var error = await T.thrown { _ = try await blobs.delete(blobId: dots) }
            XCTAssertEqual(T.code(error), .invalidArgument, "delete(\(dots))")
            error = await T.thrown { _ = try await blobs.get(blobId: dots) }
            XCTAssertEqual(T.code(error), .invalidArgument, "get(\(dots))")
            error = await T.thrown { _ = try await blobs.read(blobId: dots) }
            XCTAssertEqual(T.code(error), .invalidArgument, "read(\(dots))")
            error = await T.thrown { _ = try await blobs.deleteBatch(blobIds: [valid, dots]) }
            XCTAssertEqual(T.code(error), .invalidArgument, "deleteBatch with \(dots)")
            error = await T.thrown { _ = try blobs.downloadRequest(blobId: dots) }
            XCTAssertEqual(T.code(error), .invalidArgument, "downloadRequest(\(dots))")
            XCTAssertEqual(blobs.downloadUrl(blobId: dots), "", "no URL names \(dots)")
            await blobs.prefetch(blobIds: [dots])

            // The bucket itself.
            let bucket = T.blobs(transport, manager, dots)
            error = await T.thrown { _ = try await bucket.delete(blobId: valid) }
            XCTAssertEqual(T.code(error), .invalidArgument, "bucket \(dots): delete")
            error = await T.thrown { _ = try await bucket.list() }
            XCTAssertEqual(T.code(error), .invalidArgument, "bucket \(dots): list")
            error = await T.thrown { _ = try await bucket.get(blobId: valid) }
            XCTAssertEqual(T.code(error), .invalidArgument, "bucket \(dots): get")
            error = await T.thrown { _ = try await bucket.deleteBatch(blobIds: [valid]) }
            XCTAssertEqual(T.code(error), .invalidArgument, "bucket \(dots): deleteBatch")
            error = await T.thrown { _ = try await bucket.upload(data: Data("x".utf8)) }
            XCTAssertEqual(T.code(error), .invalidArgument, "bucket \(dots): upload")
            error = await T.thrown { _ = try await bucket.read(blobId: valid) }
            XCTAssertEqual(T.code(error), .invalidArgument, "bucket \(dots): read")
            XCTAssertEqual(bucket.downloadUrl(blobId: valid), "")
            let queued = await bucket.uploadsAsync()
            XCTAssertTrue(queued.isEmpty, "bucket \(dots): nothing queued")
        }
        XCTAssertEqual(transport.calls.map(\.path), [], "nothing was sent through the transport")
        XCTAssertEqual(BlobDownloadCaptureURLProtocol.requests.map(\.url), [], "and no download was sent")

        // A real id is still sent, encoded once.
        _ = try await blobs.delete(blobId: valid)
        XCTAssertEqual(transport.calls.map(\.path), ["/blob-buckets/bkt/blobs/\(valid)"])
        await manager.shutdown()
    }

    // MARK: - CSO-6247-009

    /// Holds the first upload's queued PUT until released.
    private final class FirstPutGate: @unchecked Sendable {
        private let state = LockedBox<(open: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))

        func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let parked = state.withValue { (state: inout (open: Bool, waiting: [CheckedContinuation<Void, Never>])) in
                    if state.open { return false }
                    state.waiting.append(continuation)
                    return true
                }
                if !parked { continuation.resume() }
            }
        }

        func release() {
            let parked = state.withValue { (state: inout (open: Bool, waiting: [CheckedContinuation<Void, Never>])) in
                state.open = true
                defer { state.waiting.removeAll() }
                return state.waiting
            }
            parked.forEach { $0.resume() }
        }
    }

    /// Upload X is queued and its attempt is in flight (held); X is deleted,
    /// and a new upload of X with other bytes is queued. When the first
    /// attempt answers, success or refusal, the new upload stays queued as
    /// it was and is then sent with its own bytes.
    func testAnAttemptOfADeletedUploadDoesNotSettleItsReplacement() async throws {
        for answer in [201, 409] {
            let gate = FirstPutGate()
            let first = Data("the deleted upload".utf8)
            let second = Data("the replacement".utf8)
            let transport = RecordingTransport { call in
                if call.method == .put {
                    if call.body == first {
                        await gate.wait()
                        return answer == 201 ? T.putAnswer(call) : T.refusal(409, code: "SAME_CONTENT_CONFLICT")
                    }
                    return T.putAnswer(call)
                }
                if call.method == .delete { return T.json(["deleted": true]) }
                return T.json([:])
            }
            let online = LockedBox(false)
            let manager = T.manager(transport, online: online)
            let blobs = T.blobs(transport, manager)
            let blobId = ULID.generate()

            let queued = try await blobs.upload(data: first, options: BucketBlobUploadOptions(blobId: blobId))
            XCTAssertEqual(queued.bytesTransferred, 0, "\(answer): queued while offline")
            online.value = true
            await manager.networkingChanged()
            try await eventually(timeout: 5, description: "the first upload's attempt is in flight") {
                T.puts(transport).count == 1
            }

            online.value = false
            _ = try await blobs.delete(blobId: blobId)
            let replacement = try await blobs.upload(data: second, options: BucketBlobUploadOptions(blobId: blobId))
            XCTAssertEqual(replacement.bytesTransferred, 0, "\(answer): the replacement is queued")

            gate.release()
            // Let the first attempt's outcome be applied.
            try await Task.sleep(nanoseconds: 300_000_000)
            let listed = await blobs.uploadsAsync()
            XCTAssertEqual(listed.map(\.blobId), [blobId], "\(answer): the replacement is still queued")
            XCTAssertEqual(listed.first?.attempts, 0, "\(answer): and the first attempt was not counted against it")
            let copy = await manager.hasCachedBytes(documentId: "bkt", blobId: blobId, family: .bucket)
            XCTAssertTrue(copy, "\(answer): the replacement's copy stays")

            online.value = true
            await manager.networkingChanged()
            try await eventually(timeout: 5, description: "\(answer): the replacement lands") {
                await blobs.uploadsAsync().isEmpty
            }
            XCTAssertEqual(T.puts(transport).map(\.body), [first, second], "\(answer): the replacement is sent with its own bytes")
            await manager.shutdown()
        }
    }
}

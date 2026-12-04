import XCTest
@testable import JsBaoClient

/// #6247 behaviors 43, 44 and 45 (criterion 8) — a removal is final for
/// requests already running: a download or revalidation that started before
/// a copy was removed (a db3 that is gone or evicted, another read's 403 or
/// 404, a delete, a change of user) returns its bytes to its caller and
/// keeps nothing. Requests for other containers are not affected.
///
/// Each download is held at `BlobGateURLProtocol` until the removal has run.
final class BlobCacheRemovalRaceHermeticTests: XCTestCase {
    private typealias T = BucketBlobTest
    private typealias P = BlobGateURLProtocol
    private static let stale: TimeInterval = 31 * 60

    override func setUp() {
        super.setUp()
        P.reset()
    }

    private func manager(
        online: LockedBox<Bool> = LockedBox(true),
        identity: LockedBox<UploadIdentity> = LockedBox(T.identity("u-a")),
        transport: RecordingTransport = T.transport()
    ) -> BlobManager {
        T.manager(transport, online: online, identity: identity, session: makeBlobGateSession())
    }

    private func held(_ path: String) -> P.Gate {
        P.hold { $0.url.contains(path) }
    }

    private func copy(_ manager: BlobManager, _ family: BlobRouteFamily, _ container: String, _ blobId: String) async -> LocalBlobCopy? {
        await manager.localCopy(family: family, documentId: container, blobId: blobId, disposition: .inline)
    }

    // MARK: - Behavior 43

    func testADownloadRunningWhenItsDb3IsGoneOrEvictedKeepsNothing() async throws {
        let events: [any JsBaoEventPayload] = [Db3GoneEvent(id: "D1", reason: .permission), Db3EvictedEvent(id: "D1", reason: .explicit)]
        for event in events {
            P.reset()
            let online = LockedBox(true)
            let manager = manager(online: online)
            let mine = held("/db3/D1/blobs/B1/")
            let prefetched = held("/db3/D1/blobs/B2/")
            let otherDb3 = held("/db3/D2/blobs/B3/")
            let bucket = held("/blob-buckets/D1/blobs/B4/")
            let reading = Task { try await manager.read(family: .db3, documentId: "D1", blobId: "B1") }
            let prefetching = Task { await manager.prefetch(family: .db3, documentId: "D1", blobIds: ["B2"]) }
            let readingOther = Task { try await manager.read(family: .db3, documentId: "D2", blobId: "B3") }
            let readingBucket = Task { try await manager.read(family: .bucket, documentId: "D1", blobId: "B4") }
            for gate in [mine, prefetched, otherDb3, bucket] { try await gate.waitUntilHeld() }

            // The lifecycle's event, through the hook the client's emit runs.
            let drop = manager.dropLocalCopies(onDb3Loss: event)
            XCTAssertNotNil(drop, "\(event) schedules a drop")
            await drop?.value

            for gate in [mine, prefetched, otherDb3, bucket] { gate.release(.ok(Data("bytes".utf8), etag: "\"e\"")) }
            let read = try await reading.value
            XCTAssertEqual(read, Data("bytes".utf8), "the read returns its bytes")
            await prefetching.value
            _ = try await readingOther.value
            _ = try await readingBucket.value
            let kept = await copy(manager, .db3, "D1", "B1")
            let keptPrefetch = await copy(manager, .db3, "D1", "B2")
            let keptOther = await copy(manager, .db3, "D2", "B3")
            let keptBucket = await copy(manager, .bucket, "D1", "B4")
            XCTAssertNil(kept, "\(event): no copy kept")
            XCTAssertNil(keptPrefetch, "\(event): nor by the prefetch")
            XCTAssertNotNil(keptOther, "\(event): another db3's download is kept")
            XCTAssertNotNil(keptBucket, "\(event): a bucket's download is kept")
            online.value = false
            let offline = await T.thrown { _ = try await manager.read(family: .db3, documentId: "D1", blobId: "B1") }
            XCTAssertEqual(T.code(offline), .offline)
        }
        XCTAssertNil(T.manager(T.transport()).dropLocalCopies(onDb3Loss: BlobsQueueDrainedEvent()), "another event drops nothing")
    }

    // MARK: - Behavior 44

    func testASecondRevalidationAfterAnotherReadsRefusalKeepsNothing() async throws {
        for (family, container) in [(BlobRouteFamily.db3, "D1"), (.bucket, "bkt")] {
            for refusal in [403, 404] {
                for second in [P.Answer.ok(Data("v2".utf8), etag: "\"e2\""), .notModified] {
                    P.reset()
                    P.respond { _ in .ok(Data("v1".utf8), etag: "\"e1\"") }
                    let manager = manager()
                    _ = try await manager.read(family: family, documentId: container, blobId: "B1")
                    await manager.backdateLocalCopies(by: Self.stale)
                    let firstGate = P.hold { $0.ifNoneMatch == "\"e1\"" }
                    let secondGate = P.hold { $0.ifNoneMatch == "\"e1\"" }
                    let first = Task { await T.thrown { _ = try await manager.read(family: family, documentId: container, blobId: "B1") } }
                    try await firstGate.waitUntilHeld()
                    let secondRead = Task { try await manager.read(family: family, documentId: container, blobId: "B1") }
                    try await secondGate.waitUntilHeld()

                    firstGate.release(.refusal(refusal))
                    let refused = await first.value
                    XCTAssertEqual(T.status(refused), refusal)
                    secondGate.release(second)
                    let answered = try await secondRead.value
                    XCTAssertFalse(answered.isEmpty, "the second read returns to its caller")
                    let kept = await copy(manager, family, container, "B1")
                    XCTAssertNil(kept, "\(family) \(refusal) then \(second.status): no copy comes back")
                }
            }
        }
    }

    func testAReadRunningWhileADeleteSucceedsKeepsNothing() async throws {
        let transport = RecordingTransport { call in
            if call.method == .delete { return T.json(["deleted": true]) }
            return T.json([:])
        }
        let manager = manager(transport: transport)
        let blobs = T.blobs(transport, manager)
        let gate = held("/blob-buckets/bkt/blobs/B1/")
        let reading = Task { try await blobs.read(blobId: "B1") }
        try await gate.waitUntilHeld()
        _ = try await blobs.delete(blobId: "B1")
        gate.release(.ok(Data("old".utf8), etag: "\"e\""))
        let read = try await reading.value
        XCTAssertEqual(read, Data("old".utf8))
        let kept = await copy(manager, .bucket, "bkt", "B1")
        XCTAssertNil(kept, "the delete is final for the read already running")
    }

    // MARK: - Behavior 45

    func testADownloadBegunForOneUserAndAnsweredAfterAnotherSignedInKeepsNothing() async throws {
        for (family, container) in [(BlobRouteFamily.db3, "D1"), (.bucket, "bkt")] {
            P.reset()
            let identity = LockedBox(T.identity("u-a", epoch: 1))
            let manager = manager(identity: identity)
            let gate = held("/blobs/B1/")
            let reading = Task { try await manager.read(family: family, documentId: container, blobId: "B1") }
            try await gate.waitUntilHeld()
            identity.value = T.identity("u-b", epoch: 2)
            await manager.syncIdentity()
            gate.release(.ok(Data("A's bytes".utf8), etag: "\"e\""))
            _ = try await reading.value
            let kept = await copy(manager, family, container, "B1")
            XCTAssertNil(kept, "\(family): kept under neither user")
            identity.value = T.identity("u-a", epoch: 3)
            await manager.syncIdentity()
            let keptForA = await copy(manager, family, container, "B1")
            XCTAssertNil(keptForA)
        }
    }
}

import XCTest
@testable import JsBaoClient

/// #6247 code second opinion (CSO-6247-001 to -005): an upload naming its own
/// `blobId` is never admitted over a stored or in-flight upload it was not
/// checked against.
///
/// - 001: a change of user between the restore and the admission sends the
///   upload back to wait for the new user's restore.
/// - 002: a restore that could not list the records, or read a row's bytes,
///   does not count as a restore of that row.
/// - 003: another user's upload of the same id does not hide a stored row
///   from its owner's restore.
/// - 004: an unbound upload's id is held while its first PUT is in flight.
/// - 005: `shutdown()` ends a wait on a restore whose read never returns.
final class BucketBlobAdmissionGapsHermeticTests: XCTestCase {
    private typealias T = BucketBlobTest
    private static let appId = "app1"

    private func rows(_ path: String, _ userId: String) async throws -> UploadRows {
        try await UploadRows.read(path, appId: Self.appId, userId: userId)
    }

    /// An identity that answers `before` until armed, then for `flipAfter`
    /// more reads, and `after` from then on.
    private final class FlippingIdentity: @unchecked Sendable {
        private let state: LockedBox<(reads: Int, flipAfter: Int?)> = LockedBox((0, nil))
        let before: UploadIdentity
        let after: UploadIdentity

        init(before: UploadIdentity, after: UploadIdentity) {
            self.before = before
            self.after = after
        }

        func arm(flipAfter reads: Int) {
            state.withValue { $0 = (0, reads) }
        }

        var value: UploadIdentity {
            state.withValue { (state: inout (reads: Int, flipAfter: Int?)) -> UploadIdentity in
                guard let flipAfter = state.flipAfter else { return before }
                state.reads += 1
                return state.reads <= flipAfter ? before : after
            }
        }
    }

    /// Holds every PUT until released.
    private final class PutGate: @unchecked Sendable {
        private let gate = LockedBox<(open: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))

        func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let parked = gate.withValue { (state: inout (open: Bool, waiting: [CheckedContinuation<Void, Never>])) in
                    if state.open { return false }
                    state.waiting.append(continuation)
                    return true
                }
                if !parked { continuation.resume() }
            }
        }

        func release() {
            let parked = gate.withValue { (state: inout (open: Bool, waiting: [CheckedContinuation<Void, Never>])) in
                state.open = true
                defer { state.waiting.removeAll() }
                return state.waiting
            }
            parked.forEach { $0.resume() }
        }
    }

    // MARK: - CSO-6247-001

    /// User B's stored upload of an id survives an upload of that id with
    /// other bytes that waited for A's restore, when B signs in before it is
    /// admitted: it waits for B's restore (held here) and is then refused.
    /// The change of user is made at the read of the user just after the
    /// restore wait has seen A's restore done (`flipAfter: 1`) and at the
    /// admission's own read (`flipAfter: 2`).
    func testAChangeOfUserBeforeAdmissionWaitsForTheNewUsersRestore() async throws {
        for flipAfter in [1, 2] {
            try await assertChangeOfUserBeforeAdmission(flipAfter: flipAfter)
        }
    }

    private func assertChangeOfUserBeforeAdmission(flipAfter: Int) async throws {
        let path = try BlobUploadPersistence.databasePath()
        let blobId = ULID.generate()
        let original = Data("B's upload from an earlier launch".utf8)
        let seeded = T.storedRecord(blobId: blobId, data: original)
        try await UploadRows.seed(path, seeded, bytes: original, appId: Self.appId, userId: "u-b")
        let gated = GatedStorageProvider(
            SQLiteStorageProvider(path: path), gating: OfflineStore.blobUploadsStore(appId: Self.appId, userId: "u-b")
        )
        let store = OfflineStore()
        await store.setStorageProvider(gated)
        let identity = FlippingIdentity(before: T.identity("u-a", epoch: 1), after: T.identity("u-b", epoch: 2))
        let transport = T.transport()
        let manager = T.manager(
            transport, online: LockedBox(false), store: store, currentIdentity: { identity.value }
        )
        let blobs = T.blobs(transport, manager)
        await manager.storageDidBecomeReady()

        identity.arm(flipAfter: flipAfter)
        let returned = LockedBox(false)
        let conflicting = Task { () -> (any Error)? in
            defer { returned.value = true }
            return await T.thrown {
                _ = try await blobs.upload(data: Data("other bytes".utf8), options: BucketBlobUploadOptions(blobId: blobId))
            }
        }
        try await eventually(timeout: 5, description: "B's stored uploads are being read") { gated.reads.value >= 1 }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(returned.value, "flipAfter \(flipAfter): the upload waits for B's restore")
        await manager.awaitPendingPersistence()
        let during = try await rows(path, "u-b")
        XCTAssertEqual(during.record(blobId), seeded, "flipAfter \(flipAfter): nothing replaced B's record")
        XCTAssertEqual(during.bytes["bkt::\(blobId)"], original, "flipAfter \(flipAfter): nor B's bytes")

        gated.release()
        let refusal = await conflicting.value
        XCTAssertEqual(T.code(refusal), .invalidArgument, "flipAfter \(flipAfter): \(String(describing: refusal))")
        await manager.awaitPendingPersistence()
        let after = try await rows(path, "u-b")
        XCTAssertEqual(after.record(blobId), seeded, "flipAfter \(flipAfter): B's record is the original's")
        XCTAssertEqual(after.bytes["bkt::\(blobId)"], original, "flipAfter \(flipAfter): and so are B's bytes")
        let aRows = try await rows(path, "u-a")
        XCTAssertTrue(aRows.records.isEmpty, "flipAfter \(flipAfter): nothing is stored for A")
        let listed = await blobs.uploadsAsync()
        XCTAssertEqual(listed.map(\.blobId), [blobId], "flipAfter \(flipAfter): B's upload is queued")
        XCTAssertTrue(transport.calls.isEmpty)
        await manager.shutdown()
        await manager.awaitPendingPersistence()
        await store.closeStorage()
    }

    // MARK: - CSO-6247-002

    /// The stored records cannot be listed: the restore is read again, and
    /// while that fails too the upload throws `.unavailable` and the stored
    /// upload is untouched; once the listing works it is restored and the
    /// upload with other bytes is refused.
    func testARestoreThatCouldNotListTheRecordsAdmitsNoSuppliedId() async throws {
        let path = try BlobUploadPersistence.databasePath()
        let blobId = ULID.generate()
        let original = Data("stored by an earlier launch".utf8)
        let seeded = T.storedRecord(blobId: blobId, data: original)
        try await UploadRows.seed(path, seeded, bytes: original, appId: Self.appId, userId: "u-a")
        let gated = GatedStorageProvider(
            SQLiteStorageProvider(path: path),
            failingLists: OfflineStore.blobUploadsStore(appId: Self.appId, userId: "u-a"), failLists: 2
        )
        gated.release()
        let store = OfflineStore()
        await store.setStorageProvider(gated)
        let transport = T.transport()
        let manager = T.manager(transport, online: LockedBox(false), identity: LockedBox(T.identity("u-a")), store: store)
        let blobs = T.blobs(transport, manager)
        await manager.storageDidBecomeReady()

        let first = await T.thrown {
            _ = try await blobs.upload(data: Data("other bytes".utf8), options: BucketBlobUploadOptions(blobId: blobId))
        }
        XCTAssertEqual(T.code(first), .unavailable, "\(String(describing: first))")
        XCTAssertEqual(gated.failLists.value, 0, "the restore was read once more before refusing")
        await manager.awaitPendingPersistence()
        let during = try await rows(path, "u-a")
        XCTAssertEqual(during.record(blobId), seeded, "the stored record is the original's")
        XCTAssertEqual(during.bytes["bkt::\(blobId)"], original, "and so are the stored bytes")

        let second = await T.thrown {
            _ = try await blobs.upload(data: Data("other bytes".utf8), options: BucketBlobUploadOptions(blobId: blobId))
        }
        XCTAssertEqual(T.code(second), .invalidArgument, "\(String(describing: second))")
        await manager.awaitPendingPersistence()
        let after = try await rows(path, "u-a")
        XCTAssertEqual(after.record(blobId), seeded)
        XCTAssertEqual(after.bytes["bkt::\(blobId)"], original)
        let listed = await blobs.uploadsAsync()
        XCTAssertEqual(listed.map(\.blobId), [blobId], "the stored upload is restored")
        XCTAssertTrue(transport.calls.isEmpty)
        await manager.shutdown()
        await manager.awaitPendingPersistence()
        await store.closeStorage()
    }

    /// A stored row whose bytes cannot be read stays stored, and an upload
    /// naming its id is refused rather than written over it; another id is
    /// admitted.
    func testARowWhoseBytesCouldNotBeReadIsNotOverwritten() async throws {
        let path = try BlobUploadPersistence.databasePath()
        let blobId = ULID.generate()
        let original = Data("stored by an earlier launch".utf8)
        let seeded = T.storedRecord(blobId: blobId, data: original)
        try await UploadRows.seed(path, seeded, bytes: original, appId: Self.appId, userId: "u-a")
        let gated = GatedStorageProvider(SQLiteStorageProvider(path: path), failByteReads: 2)
        gated.release()
        let store = OfflineStore()
        await store.setStorageProvider(gated)
        let transport = T.transport()
        let manager = T.manager(transport, online: LockedBox(false), identity: LockedBox(T.identity("u-a")), store: store)
        let blobs = T.blobs(transport, manager)
        await manager.storageDidBecomeReady()

        let refused = await T.thrown {
            _ = try await blobs.upload(data: Data("other bytes".utf8), options: BucketBlobUploadOptions(blobId: blobId))
        }
        XCTAssertEqual(T.code(refused), .invalidArgument, "\(String(describing: refused))")
        XCTAssertEqual(gated.failByteReads.value, 0, "the restore was read once more before refusing")
        await manager.awaitPendingPersistence()
        let after = try await rows(path, "u-a")
        XCTAssertEqual(after.record(blobId), seeded, "the stored record is the original's")
        XCTAssertEqual(after.bytes["bkt::\(blobId)"], original, "and so are the stored bytes")

        let other = ULID.generate()
        let admitted = try await blobs.upload(data: Data("free id".utf8), options: BucketBlobUploadOptions(blobId: other))
        XCTAssertEqual(admitted.blobId, other, "an id with nothing stored is admitted")
        XCTAssertTrue(transport.calls.isEmpty)
        await manager.shutdown()
        await manager.awaitPendingPersistence()
        await store.closeStorage()
    }

    // MARK: - CSO-6247-003

    /// A's upload of an id B holds stored does not hide B's row: once A's
    /// upload has landed, B's sign-in restores it. While A's upload of the
    /// id is still queued, B's row stays stored (not replacing A's task) and
    /// an upload by B naming the id with other bytes is refused.
    func testAnotherUsersUploadOfTheIdDoesNotHideAStoredRow() async throws {
        let path = try BlobUploadPersistence.databasePath()
        let landed = ULID.generate()
        let queued = ULID.generate()
        let landedBytes = Data("B's stored upload".utf8)
        let queuedBytes = Data("B's other stored upload".utf8)
        let landedRecord = T.storedRecord(blobId: landed, data: landedBytes)
        let queuedRecord = T.storedRecord(blobId: queued, data: queuedBytes)
        try await UploadRows.seed(path, landedRecord, bytes: landedBytes, appId: Self.appId, userId: "u-b")
        try await UploadRows.seed(path, queuedRecord, bytes: queuedBytes, appId: Self.appId, userId: "u-b")
        let store = OfflineStore()
        await store.setStorageProvider(SQLiteStorageProvider(path: path))
        let identity = LockedBox(T.identity("u-a", epoch: 1))
        let online = LockedBox(true)
        let transport = T.transport()
        let manager = T.manager(transport, online: online, identity: identity, store: store)
        let blobs = T.blobs(transport, manager)
        await manager.storageDidBecomeReady()

        // A's upload of `landed` lands; A's upload of `queued` stays queued.
        let first = try await blobs.upload(data: Data("A's bytes".utf8), options: BucketBlobUploadOptions(blobId: landed))
        XCTAssertGreaterThan(first.bytesTransferred ?? 0, 0, "A's upload landed")
        online.value = false
        _ = try await blobs.upload(data: Data("A's queued bytes".utf8), options: BucketBlobUploadOptions(blobId: queued))
        await manager.awaitPendingPersistence()

        identity.value = T.identity("u-b", epoch: 2)
        await manager.syncIdentity()
        _ = try await manager.uploadsRestored()
        let listed = await blobs.uploadsAsync()
        XCTAssertEqual(listed.map(\.blobId), [landed], "B's row of the landed id is restored; the other waits stored")

        let refused = await T.thrown {
            _ = try await blobs.upload(data: Data("B's new bytes".utf8), options: BucketBlobUploadOptions(blobId: queued))
        }
        XCTAssertEqual(T.code(refused), .invalidArgument, "\(String(describing: refused))")
        await manager.awaitPendingPersistence()
        let bRows = try await rows(path, "u-b")
        XCTAssertEqual(bRows.record(queued), queuedRecord, "B's stored record is unchanged")
        XCTAssertEqual(bRows.bytes["bkt::\(queued)"], queuedBytes, "and so are its bytes")
        XCTAssertEqual(bRows.record(landed), landedRecord)
        let aRows = try await rows(path, "u-a")
        XCTAssertEqual(aRows.bytes["bkt::\(queued)"], Data("A's queued bytes".utf8), "A's queued upload is unchanged")
        await manager.shutdown()
        await manager.awaitPendingPersistence()
        await store.closeStorage()
    }

    // MARK: - CSO-6247-004

    /// With nobody signed in (and on the manager `BlobBucketsAPI(transport:)`
    /// builds for itself), an upload's id is held while its first PUT is in
    /// flight: another upload naming it with other bytes or for another
    /// bucket is refused and sends nothing, and one with the same bytes for
    /// the same bucket answers the queued result.
    func testAnUnboundUploadHoldsItsIdWhileItsFirstPutIsInFlight() async throws {
        let gate = PutGate()
        let transport = RecordingTransport { call in
            if call.method == .put {
                await gate.wait()
                return T.putAnswer(call)
            }
            return T.json([:])
        }
        let manager = T.manager(transport)
        let blobs = T.blobs(transport, manager)
        let other = T.blobs(transport, manager, "bkt2")
        let blobId = ULID.generate()
        let bytes = Data("the first upload".utf8)

        let first = Task { try await blobs.upload(data: bytes, options: BucketBlobUploadOptions(blobId: blobId)) }
        try await eventually(timeout: 5, description: "the first PUT is in flight") { T.puts(transport).count == 1 }

        let otherBytes = await T.finishes(within: 5) {
            try await blobs.upload(data: Data("other bytes".utf8), options: BucketBlobUploadOptions(blobId: blobId))
        }
        XCTAssertEqual(T.code(Self.failure(otherBytes)), .invalidArgument, "other bytes are refused")
        let otherBucket = await T.finishes(within: 5) {
            try await other.upload(data: bytes, options: BucketBlobUploadOptions(blobId: blobId))
        }
        XCTAssertEqual(T.code(Self.failure(otherBucket)), .invalidArgument, "another bucket is refused")
        let same = await T.finishes(within: 5) {
            try await blobs.upload(data: bytes, options: BucketBlobUploadOptions(blobId: blobId))
        }
        let sameResult = try XCTUnwrap(same, "the same upload answers at once").get()
        XCTAssertEqual(sameResult.bytesTransferred, 0, "the same bytes answer the queued result")
        XCTAssertEqual(T.puts(transport).count, 1, "only the first upload is sent")

        gate.release()
        let landed = try await first.value
        XCTAssertEqual(landed.bytesTransferred, bytes.count, "the first upload lands")
        let held = await manager.hasQueuedUpload(blobId)
        XCTAssertFalse(held)
        // Once the first PUT has settled the id is free again.
        let later = try await other.upload(data: Data("later".utf8), options: BucketBlobUploadOptions(blobId: blobId))
        XCTAssertEqual(later.blobId, blobId)
        await manager.shutdown()
    }

    private static func failure<V>(_ result: Result<V, any Error>?) -> (any Error)? {
        guard case .failure(let error)? = result else { return nil }
        return error
    }

    // MARK: - CSO-6247-005

    /// `shutdown()` while an upload naming its own id waits on a restore whose
    /// read is held ends the call with `.unavailable` before the read
    /// returns, and stores nothing for it.
    func testShutdownEndsAWaitOnARestoreUnderWay() async throws {
        let path = try BlobUploadPersistence.databasePath()
        let gated = GatedStorageProvider(
            SQLiteStorageProvider(path: path), gating: OfflineStore.blobUploadsStore(appId: Self.appId, userId: "u-a")
        )
        let store = OfflineStore()
        await store.setStorageProvider(gated)
        let transport = T.transport()
        let manager = T.manager(transport, online: LockedBox(false), identity: LockedBox(T.identity("u-a")), store: store)
        let blobs = T.blobs(transport, manager)
        let ready = Task { await manager.storageDidBecomeReady() }
        try await eventually(timeout: 5, description: "the stored uploads are being read") { gated.reads.value >= 1 }

        let blobId = ULID.generate()
        let waiting = Task { () -> (any Error)? in
            await T.thrown { _ = try await blobs.upload(data: Data("x".utf8), options: BucketBlobUploadOptions(blobId: blobId)) }
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        await manager.shutdown()
        let ended = await T.finishes(within: 5) { await waiting.value.map { "\($0)" } }
        XCTAssertNotNil(ended, "the wait ends while the read is still held")
        // Released only now, so a wait that did not end fails above rather
        // than hanging here.
        gated.release()
        let error = await waiting.value
        XCTAssertEqual(T.code(error), .unavailable, "\(String(describing: error))")

        await ready.value
        await manager.awaitPendingPersistence()
        XCTAssertTrue(transport.calls.isEmpty)
        let queued = await manager.hasQueuedUpload(blobId)
        XCTAssertFalse(queued)
        await store.closeStorage()
        let stored = try await UploadRows.countAll(path)
        XCTAssertEqual(stored, 0, "nothing is stored")
    }
}

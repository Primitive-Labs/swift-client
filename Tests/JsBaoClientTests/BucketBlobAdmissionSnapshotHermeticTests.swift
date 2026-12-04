import XCTest
@testable import JsBaoClient

/// #6247 code second opinion, second round (CSO-6247-006 and -007): an upload
/// naming its own `blobId` is never written over a stored upload it was not
/// checked against.
///
/// - 006: the admission decides and reserves under one read of the user
///   signed in, so a change of user after that read cannot bind the upload
///   to a user whose stored uploads were not restored.
/// - 007: a stored upload record that could not be read is a gap of the
///   restore, as a row whose bytes could not be read is.
final class BucketBlobAdmissionSnapshotHermeticTests: XCTestCase {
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

    // MARK: - CSO-6247-006

    /// The user changes from A to B at the first read after the admission's
    /// own read (`flipAfter: 3`, one later than the cases
    /// `BucketBlobAdmissionGapsHermeticTests` covers), with B's restore held.
    /// The upload was decided under A, so it is A's: it is stored for A, and
    /// B's stored upload of the same id, its record and its bytes are never
    /// touched, while B's restore is held and after it is released.
    func testAChangeOfUserAfterTheAdmissionsReadLeavesTheNewUsersStoredUploadAlone() async throws {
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

        identity.arm(flipAfter: 3)
        let aBytes = Data("A's bytes".utf8)
        let result = await T.finishes(within: 5) {
            try await blobs.upload(data: aBytes, options: BucketBlobUploadOptions(blobId: blobId))
        }
        let queued = try XCTUnwrap(result, "the upload decided under A returns").get()
        XCTAssertEqual(queued.bytesTransferred, 0, "it is queued (offline)")
        await manager.awaitPendingPersistence()

        let during = try await rows(path, "u-b")
        XCTAssertEqual(during.record(blobId), seeded, "nothing replaced B's record")
        XCTAssertEqual(during.bytes["bkt::\(blobId)"], original, "nor B's bytes")
        let aRows = try await rows(path, "u-a")
        XCTAssertEqual(aRows.bytes["bkt::\(blobId)"], aBytes, "the upload is stored for A, under whom it was decided")

        gated.release()
        _ = try await manager.uploadsRestored()
        await manager.awaitPendingPersistence()
        let after = try await rows(path, "u-b")
        XCTAssertEqual(after.record(blobId), seeded, "B's record is the original's")
        XCTAssertEqual(after.bytes["bkt::\(blobId)"], original, "and so are B's bytes")
        let listed = await blobs.uploadsAsync()
        XCTAssertTrue(listed.isEmpty, "A's upload is not listed to B: \(listed.map(\.blobId))")

        let refused = await T.thrown {
            _ = try await blobs.upload(data: Data("B's new bytes".utf8), options: BucketBlobUploadOptions(blobId: blobId))
        }
        XCTAssertEqual(T.code(refused), .invalidArgument, "\(String(describing: refused))")
        await manager.awaitPendingPersistence()
        let last = try await rows(path, "u-b")
        XCTAssertEqual(last.record(blobId), seeded)
        XCTAssertEqual(last.bytes["bkt::\(blobId)"], original)
        XCTAssertTrue(transport.calls.isEmpty)
        await manager.shutdown()
        await manager.awaitPendingPersistence()
        await store.closeStorage()
    }

    // MARK: - CSO-6247-007

    /// A stored upload record that cannot be read (while the listing and
    /// every write succeed) stays stored: the restore is read once more, and
    /// while the record still cannot be read an upload naming its id is
    /// refused rather than written over it. Another id is admitted.
    func testARecordThatCouldNotBeReadIsNotOverwritten() async throws {
        let path = try BlobUploadPersistence.databasePath()
        let blobId = ULID.generate()
        let original = Data("stored by an earlier launch".utf8)
        let seeded = T.storedRecord(blobId: blobId, data: original)
        try await UploadRows.seed(path, seeded, bytes: original, appId: Self.appId, userId: "u-a")
        let gated = GatedStorageProvider(SQLiteStorageProvider(path: path), failRecordReads: 2)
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
        XCTAssertEqual(gated.failRecordReads.value, 0, "the restore was read once more before refusing")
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
}

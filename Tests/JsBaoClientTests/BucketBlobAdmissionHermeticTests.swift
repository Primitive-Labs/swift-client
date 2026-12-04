import XCTest
@testable import JsBaoClient

/// #6247 behaviors 46 and 47 and edge cases E14 and E15 — an upload that
/// names its own `blobId` is admitted only after the requesting user's stored
/// uploads are restored, and never takes over an upload held for another
/// user.
///
/// The store's read of stored uploads is held by a gated provider; the
/// bucket object is the one `client.blobBuckets.blobs(_:)` builds. Rows are
/// read back through a second connection to the SQLite file.
final class BucketBlobAdmissionHermeticTests: XCTestCase {
    private typealias T = BucketBlobTest
    private static let appId = "app1"

    private func rows(_ path: String, _ userId: String = "u-a") async throws -> UploadRows {
        try await UploadRows.read(path, appId: Self.appId, userId: userId)
    }

    // MARK: - Behavior 46

    func testAStoredIdWaitsForTheRestoreAndOtherBytesAreRefused() async throws {
        let path = try BlobUploadPersistence.databasePath()
        let blobId = ULID.generate()
        let original = Data("stored by an earlier launch".utf8)
        let seeded = T.storedRecord(blobId: blobId, data: original)
        try await UploadRows.seed(path, seeded, bytes: original, appId: Self.appId, userId: "u-a")
        let gated = GatedStorageProvider(
            SQLiteStorageProvider(path: path), gating: OfflineStore.blobUploadsStore(appId: Self.appId, userId: "u-a")
        )
        let store = OfflineStore()
        await store.setStorageProvider(gated)
        let online = LockedBox(false)
        let transport = T.transport()
        let manager = T.manager(transport, online: online, identity: LockedBox(T.identity("u-a")), store: store)
        let blobs = T.blobs(transport, manager)

        let ready = Task { await manager.storageDidBecomeReady() }
        try await eventually(timeout: 5, description: "the stored uploads are being read") { gated.reads.value >= 1 }

        let returned = LockedBox(false)
        let conflicting = Task { () -> (any Error)? in
            defer { returned.value = true }
            return await T.thrown {
                _ = try await blobs.upload(data: Data("other bytes".utf8), options: BucketBlobUploadOptions(blobId: blobId))
            }
        }
        // An upload with a minted id does not wait for the held restore.
        let minted = await T.finishes(within: 5) {
            try await blobs.upload(data: Data("minted".utf8), options: BucketBlobUploadOptions(filename: "m.txt"))
        }
        let mintedResult = try XCTUnwrap(minted, "a minted id returns while the restore is held").get()
        XCTAssertEqual(mintedResult.bytesTransferred, 0)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(returned.value, "the upload naming a stored id waits for the restore")

        gated.release()
        await ready.value
        let refusal = await conflicting.value
        XCTAssertEqual(T.code(refusal), .invalidArgument, "\(String(describing: refusal))")
        await manager.awaitPendingPersistence()
        let after = try await rows(path)
        XCTAssertEqual(after.record(blobId), seeded, "the stored record is the original's")
        XCTAssertEqual(after.bytes["bkt::\(blobId)"], original, "and so are the stored bytes")
        XCTAssertTrue(transport.calls.isEmpty)

        online.value = true
        await manager.networkingChanged()
        try await eventually(timeout: 5, description: "the original upload is sent") {
            T.puts(transport).contains { $0.path == "/blob-buckets/bkt/blobs/\(blobId)" }
        }
        let sent = T.puts(transport).first { $0.path == "/blob-buckets/bkt/blobs/\(blobId)" }
        XCTAssertEqual(sent?.body, original, "with its own bytes")
        XCTAssertEqual(sent?.options?.customHeaders["X-Blob-Tags"], #"["kept"]"#, "and its stored tags")
        XCTAssertEqual(sent?.options?.customHeaders["X-Blob-Filename"], "stored.txt")
        await manager.shutdown()
        await manager.awaitPendingPersistence()
        await store.closeStorage()
    }

    func testAStoredIdWithTheSameBytesAnswersTheQueuedResult() async throws {
        let path = try BlobUploadPersistence.databasePath()
        let blobId = ULID.generate()
        let original = Data("the same bytes".utf8)
        try await UploadRows.seed(path, T.storedRecord(blobId: blobId, data: original), bytes: original, appId: Self.appId, userId: "u-a")
        let store = OfflineStore()
        await store.setStorageProvider(SQLiteStorageProvider(path: path))
        let transport = T.transport()
        let manager = T.manager(transport, online: LockedBox(false), identity: LockedBox(T.identity("u-a")), store: store)
        let blobs = T.blobs(transport, manager)
        let ready = Task { await manager.storageDidBecomeReady() }

        let again = try await blobs.upload(data: original, options: BucketBlobUploadOptions(blobId: blobId))
        await ready.value
        XCTAssertEqual(again.blobId, blobId)
        XCTAssertEqual(again.bytesTransferred, 0)
        let listed = await blobs.uploadsAsync()
        XCTAssertEqual(listed.map(\.blobId), [blobId], "the queue holds one entry")
        XCTAssertEqual(listed.first?.filename, "stored.txt", "the stored upload's")
        await manager.shutdown()
        await manager.awaitPendingPersistence()
        await store.closeStorage()
    }

    // MARK: - Behavior 47 and E7

    func testAnotherUsersHeldUploadIsNeverAnsweredAsTheirs() async throws {
        let path = try BlobUploadPersistence.databasePath()
        let store = OfflineStore()
        await store.setStorageProvider(SQLiteStorageProvider(path: path))
        let identity = LockedBox(T.identity("u-a", epoch: 1))
        let online = LockedBox(false)
        let transport = T.transport()
        let manager = T.manager(transport, online: online, identity: identity, store: store)
        await manager.storageDidBecomeReady()
        let blobs = T.blobs(transport, manager)
        let blobId = ULID.generate()
        let data = Data("A's upload".utf8)
        let options = BucketBlobUploadOptions(filename: "a.txt", blobId: blobId)
        _ = try await blobs.upload(data: data, options: options)
        await manager.awaitPendingPersistence()
        let before = try await rows(path)

        identity.value = T.identity("u-b", epoch: 2)
        await manager.syncIdentity()
        let refused = await T.thrown { _ = try await blobs.upload(data: data, options: options) }
        XCTAssertEqual(T.code(refused), .invalidArgument)
        XCTAssertFalse((refused as? JsBaoError)?.message.contains("u-a") ?? true, "the message names no user")
        let bListed = await blobs.uploadsAsync()
        XCTAssertTrue(bListed.isEmpty, "B lists nothing")
        let held = await manager.hasQueuedUpload(blobId)
        XCTAssertTrue(held, "A's upload stays queued")
        await manager.awaitPendingPersistence()
        let during = try await rows(path)
        XCTAssertEqual(during.record(blobId), before.record(blobId))
        XCTAssertEqual(during.bytes["bkt::\(blobId)"], data)
        let bRows = try await rows(path, "u-b")
        XCTAssertTrue(bRows.records.isEmpty, "nothing is stored for B")

        // E7: inert while B is signed in, sent with A's token after A signs in again.
        online.value = true
        await manager.networkingChanged()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(T.puts(transport).isEmpty, "A's upload is not sent while B is signed in")
        identity.value = T.identity("u-a", epoch: 3)
        await manager.syncIdentity()
        await manager.networkingChanged()
        try await eventually(timeout: 5, description: "A's upload is sent") { !T.puts(transport).isEmpty }
        let sent = try XCTUnwrap(T.puts(transport).first)
        XCTAssertEqual(sent.path, "/blob-buckets/bkt/blobs/\(blobId)")
        XCTAssertEqual(sent.options?.customHeaders["Authorization"], "Bearer token-u-a")
        XCTAssertEqual(sent.body, data)
        await manager.shutdown()
        await manager.awaitPendingPersistence()
        await store.closeStorage()
    }

    // MARK: - E14

    func testWithNoStoreOrNoUserThereIsNothingToWaitFor() async throws {
        let transport = T.transport()
        let noStore = T.blobs(transport, T.manager(transport, identity: LockedBox(T.identity("u-a"))))
        let first = await T.finishes(within: 5) {
            try await noStore.upload(data: Data("x".utf8), options: BucketBlobUploadOptions(blobId: ULID.generate()))
        }
        XCTAssertNotNil(try first?.get(), "no offline store: no wait")

        // A store that is never bound, with nobody signed in.
        let store = OfflineStore()
        await store.setStorageProvider(SQLiteStorageProvider(path: try BlobUploadPersistence.databasePath()))
        let signedOut = T.blobs(transport, T.manager(transport, identity: LockedBox(T.identity(nil)), store: store))
        let second = await T.finishes(within: 5) {
            try await signedOut.upload(data: Data("y".utf8), options: BucketBlobUploadOptions(blobId: ULID.generate()))
        }
        XCTAssertNotNil(try second?.get(), "signed out: no wait")
        await store.closeStorage()
    }

    // MARK: - E15

    func testShutdownEndsTheWaitWithUnavailableAndStoresNothing() async throws {
        let path = try BlobUploadPersistence.databasePath()
        let store = OfflineStore()
        await store.setStorageProvider(SQLiteStorageProvider(path: path))
        let transport = T.transport()
        let manager = T.manager(transport, identity: LockedBox(T.identity("u-a")), store: store)
        let blobs = T.blobs(transport, manager)
        let blobId = ULID.generate()
        let waiting = Task { () -> (any Error)? in
            await T.thrown { _ = try await blobs.upload(data: Data("x".utf8), options: BucketBlobUploadOptions(blobId: blobId)) }
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        await manager.shutdown()
        let error = await waiting.value
        XCTAssertEqual(T.code(error), .unavailable, "\(String(describing: error))")
        XCTAssertTrue(transport.calls.isEmpty)
        let queued = await manager.hasQueuedUpload(blobId)
        XCTAssertFalse(queued)
        await store.closeStorage()
        let stored = try await UploadRows.countAll(path)
        XCTAssertEqual(stored, 0, "nothing is stored")
    }
}

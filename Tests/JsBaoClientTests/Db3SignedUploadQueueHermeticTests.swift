import XCTest
@testable import JsBaoClient

/// #6565 behaviors 41, 42 and 44 — a member's signed upload through the db3
/// blob upload queue, hermetic.
///
/// - 41: the PUT carries `X-Blob-Upload-Token` with the slot's token, the
///   slot's content type and filename, and the slot's blob id in its path,
///   sent at once or from the queue; an upload with no slot sends no token.
/// - 42: a persisted upload record written without a token decodes and
///   uploads as before, and one written with a token round-trips it and is
///   sent with it after a restore.
/// - 44: a slot whose blob id is not a ULID, whose token is empty, or whose
///   id is held here for another db3 or other bytes throws `.invalidArgument`
///   before anything is stored; the same slot and bytes queued twice leave one
///   upload.
///
/// The db3 blob object is the one `client.db3.blobs(_:)` builds, over a
/// `BlobManager` and a `RecordingTransport` answering every PUT as the db3
/// route does.
final class Db3SignedUploadQueueHermeticTests: XCTestCase {
    private typealias T = BucketBlobTest
    private static let appId = "app1"
    private static let token = "v3.payload.signature"

    private func blobs(_ transport: RecordingTransport, _ manager: BlobManager, _ db3Id: String = "D1") -> Db3BlobContext {
        Db3BlobContext(db3Id: db3Id, transport: transport, blobManager: manager)
    }

    private func slot(_ blobId: String = ULID.generate(), token: String = token) -> Db3SignedUploadSlot {
        Db3SignedUploadSlot(token: token, blobId: blobId, contentType: "text/plain", filename: "slot.txt")
    }

    // MARK: - Behavior 41

    func testTheSignedPutCarriesTheTokenTheSlotsTypeAndFilenameAndTheSlotsIdAtOnceAndFromTheQueue() async throws {
        let transport = T.transport()
        let online = LockedBox(true)
        let manager = T.manager(transport, online: online, identity: LockedBox(T.identity("u-a")))
        let db3 = blobs(transport, manager)

        let atOnce = slot()
        let result = try await db3.upload(
            data: Data("sent at once".utf8),
            options: BlobUploadSourceOptions(filename: "picked.png", contentType: "image/png"),
            signedUpload: atOnce
        )
        XCTAssertEqual(result.blobId, atOnce.blobId)
        XCTAssertEqual(result.bytesTransferred, 12)
        let sent = try XCTUnwrap(T.puts(transport).last)
        XCTAssertEqual(sent.path, "/db3/D1/blobs/\(atOnce.blobId)")
        XCTAssertEqual(sent.options?.customHeaders["X-Blob-Upload-Token"], Self.token)
        XCTAssertEqual(sent.options?.customHeaders["Content-Type"], "text/plain", "the slot's type, not the options'")
        XCTAssertEqual(sent.options?.customHeaders["X-Blob-Filename"], "slot.txt")

        online.value = false
        let queued = slot(token: "v3.queued.token")
        let answer = try await db3.uploadFile(data: Data("sent from the queue".utf8), signedUpload: queued)
        XCTAssertEqual(answer.blobId, queued.blobId)
        XCTAssertEqual(answer.bytesTransferred, 0)
        online.value = true
        await manager.networkingChanged()
        try await eventually(timeout: 5, description: "the queued signed upload is sent") {
            T.puts(transport).contains { $0.path == "/db3/D1/blobs/\(queued.blobId)" }
        }
        let fromQueue = try XCTUnwrap(T.puts(transport).last { $0.path == "/db3/D1/blobs/\(queued.blobId)" })
        XCTAssertEqual(fromQueue.options?.customHeaders["X-Blob-Upload-Token"], "v3.queued.token")
        XCTAssertEqual(fromQueue.options?.customHeaders["Content-Type"], "text/plain")

        let plain = try await db3.upload(data: Data("no slot".utf8), options: BlobUploadSourceOptions(filename: "p.txt"))
        let plainPut = try XCTUnwrap(T.puts(transport).last { $0.path == "/db3/D1/blobs/\(plain.blobId)" })
        XCTAssertNil(plainPut.options?.customHeaders["X-Blob-Upload-Token"], "an upload with no slot sends no token")
        await manager.shutdown()
    }

    /// CSO-6565-006: a repeat of a slot that already landed is answered 200
    /// with `bytesTransferred: 0`, and the result reports the server's count,
    /// as JS does.
    func testARepeatOfALandedSlotReportsTheServersByteCount() async throws {
        let sent = LockedBox(0)
        let transport = T.transport(put: { call in
            let count = sent.withValue { value -> Int in
                value += 1
                return value
            }
            return count == 1 ? T.putAnswer(call) : T.putAnswer(call, status: 200, bytesTransferred: 0)
        })
        let manager = T.manager(transport, online: LockedBox(true), identity: LockedBox(T.identity("u-a")))
        let db3 = blobs(transport, manager)
        let landed = slot()
        let bytes = Data("landed once".utf8)

        let first = try await db3.upload(data: bytes, signedUpload: landed)
        XCTAssertEqual(first.bytesTransferred, bytes.count)
        let repeated = try await db3.upload(data: bytes, signedUpload: landed)
        XCTAssertEqual(repeated.blobId, landed.blobId)
        XCTAssertEqual(repeated.bytesTransferred, 0, "the server stored nothing the second time")
        let file = try await db3.uploadFile(data: bytes, signedUpload: landed)
        XCTAssertEqual(file.bytesTransferred, 0)
        XCTAssertEqual(T.puts(transport).count, 3)
        await manager.shutdown()
    }

    // MARK: - Behavior 42

    func testARecordWithoutATokenDecodesAndUploadsAsBeforeAndOneWithATokenRoundTripsIt() async throws {
        let legacy = Data(#"{"queueId":"01J00000000000000000000000","documentId":"D1","blobId":"01J00000000000000000000000","filename":"a.txt","contentType":"text/plain","sha256Base64":"","numBytes":1,"status":"pending","attempts":0,"nextAttemptAt":0,"createdAt":0,"updatedAt":0,"destination":{"kind":"db3","documentId":"D1"}}"#.utf8)
        let decoded = try JSONDecoder().decode(PersistedUploadRecord.self, from: legacy)
        XCTAssertNil(decoded.uploadToken)
        XCTAssertEqual(decoded.destination, .db3("D1"))

        var withToken = decoded
        withToken.uploadToken = Self.token
        let encoded = try JSONEncoder().encode(withToken)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(object["uploadToken"] as? String, Self.token)
        XCTAssertEqual(try JSONDecoder().decode(PersistedUploadRecord.self, from: encoded), withToken)

        // Restored from storage, each is sent as it was stored.
        let path = try BlobUploadPersistence.databasePath()
        let plainId = ULID.generate()
        let signedId = ULID.generate()
        let plainBytes = Data("stored without a token".utf8)
        let signedBytes = Data("stored with a token".utf8)
        try await UploadRows.seed(path, record(plainId, plainBytes, token: nil), bytes: plainBytes, appId: Self.appId, userId: "u-a")
        try await UploadRows.seed(path, record(signedId, signedBytes, token: Self.token), bytes: signedBytes, appId: Self.appId, userId: "u-a")
        let store = OfflineStore()
        await store.setStorageProvider(SQLiteStorageProvider(path: path))
        let transport = T.transport()
        let online = LockedBox(false)
        let manager = T.manager(transport, online: online, identity: LockedBox(T.identity("u-a")), store: store)
        await manager.storageDidBecomeReady()
        let listed = await blobs(transport, manager).uploadsAsync().map(\.blobId).sorted()
        XCTAssertEqual(listed, [plainId, signedId].sorted())

        online.value = true
        await manager.networkingChanged()
        try await eventually(timeout: 5, description: "both restored uploads are sent") { T.puts(transport).count == 2 }
        let plainPut = try XCTUnwrap(T.puts(transport).first { $0.path == "/db3/D1/blobs/\(plainId)" })
        let signedPut = try XCTUnwrap(T.puts(transport).first { $0.path == "/db3/D1/blobs/\(signedId)" })
        XCTAssertNil(plainPut.options?.customHeaders["X-Blob-Upload-Token"])
        XCTAssertEqual(plainPut.body, plainBytes)
        XCTAssertEqual(signedPut.options?.customHeaders["X-Blob-Upload-Token"], Self.token)
        XCTAssertEqual(signedPut.body, signedBytes)
        await manager.shutdown()
        await manager.awaitPendingPersistence()
        await store.closeStorage()
    }

    func testAQueuedSignedUploadIsStoredWithItsToken() async throws {
        let path = try BlobUploadPersistence.databasePath()
        let store = OfflineStore()
        await store.setStorageProvider(SQLiteStorageProvider(path: path))
        let transport = T.transport()
        let manager = T.manager(transport, online: LockedBox(false), identity: LockedBox(T.identity("u-a")), store: store)
        await manager.storageDidBecomeReady()
        let queued = slot()
        _ = try await blobs(transport, manager).upload(data: Data("kept with its token".utf8), signedUpload: queued)
        await manager.awaitPendingPersistence()
        let rows = try await UploadRows.read(path, appId: Self.appId, userId: "u-a")
        XCTAssertEqual(rows.record(queued.blobId)?.uploadToken, Self.token)
        XCTAssertEqual(rows.record(queued.blobId)?.destination, .db3("D1"))
        XCTAssertEqual(rows.record(queued.blobId)?.contentType, "text/plain")
        await manager.shutdown()
        await manager.awaitPendingPersistence()
        await store.closeStorage()
    }

    // MARK: - Behavior 44

    func testABadSlotThrowsBeforeAnythingIsStoredAndTheSameSlotAndBytesQueueOnce() async throws {
        let path = try BlobUploadPersistence.databasePath()
        let store = OfflineStore()
        await store.setStorageProvider(SQLiteStorageProvider(path: path))
        let transport = T.transport()
        let manager = T.manager(transport, online: LockedBox(false), identity: LockedBox(T.identity("u-a")), store: store)
        await manager.storageDidBecomeReady()
        let db3 = blobs(transport, manager)
        let bytes = Data("one slot".utf8)

        let notUlid = await T.thrown { _ = try await db3.upload(data: bytes, signedUpload: self.slot("not-a-ulid")) }
        XCTAssertEqual(T.code(notUlid), .invalidArgument, "\(String(describing: notUlid))")
        let noToken = await T.thrown { _ = try await db3.upload(data: bytes, signedUpload: self.slot(token: "")) }
        XCTAssertEqual(T.code(noToken), .invalidArgument, "\(String(describing: noToken))")
        let noId = await T.thrown { _ = try await db3.upload(data: bytes, signedUpload: self.slot("")) }
        XCTAssertEqual(T.code(noId), .invalidArgument, "\(String(describing: noId))")
        await manager.awaitPendingPersistence()
        var rows = try await UploadRows.read(path, appId: Self.appId, userId: "u-a")
        XCTAssertTrue(rows.records.isEmpty, "nothing is stored")

        let held = slot()
        _ = try await db3.upload(data: bytes, signedUpload: held)
        await manager.awaitPendingPersistence()
        let stored = try await UploadRows.read(path, appId: Self.appId, userId: "u-a")
        XCTAssertEqual(stored.records.map(\.blobId), [held.blobId])

        let elsewhere = await T.thrown { _ = try await self.blobs(transport, manager, "D2").upload(data: bytes, signedUpload: held) }
        XCTAssertEqual(T.code(elsewhere), .invalidArgument, "another db3")
        let otherBytes = await T.thrown { _ = try await db3.upload(data: Data("other bytes".utf8), signedUpload: held) }
        XCTAssertEqual(T.code(otherBytes), .invalidArgument, "other bytes")
        await manager.awaitPendingPersistence()
        rows = try await UploadRows.read(path, appId: Self.appId, userId: "u-a")
        XCTAssertEqual(rows.record(held.blobId), stored.record(held.blobId), "the held upload is unchanged")

        let again = try await db3.upload(data: bytes, signedUpload: held)
        XCTAssertEqual(again.blobId, held.blobId)
        XCTAssertEqual(again.bytesTransferred, 0)
        let listed = await db3.uploadsAsync()
        XCTAssertEqual(listed.map(\.blobId), [held.blobId], "one upload")
        XCTAssertTrue(transport.calls.isEmpty, "nothing was sent")
        await manager.shutdown()
        await manager.awaitPendingPersistence()
        await store.closeStorage()
    }

    // MARK: - Helpers

    private func record(_ blobId: String, _ data: Data, token: String?) -> PersistedUploadRecord {
        var record = PersistedUploadRecord(
            queueId: blobId, documentId: "D1", blobId: blobId, filename: "stored.txt", contentType: "text/plain",
            sha256Base64: BlobManager.sha256Base64(data), disposition: nil, retainLocal: nil, numBytes: data.count,
            status: "pending", attempts: 0, nextAttemptAt: 0, createdAt: 1, updatedAt: 1,
            lastError: nil, lastErrorCode: nil, destination: .db3("D1")
        )
        record.uploadToken = token
        return record
    }
}

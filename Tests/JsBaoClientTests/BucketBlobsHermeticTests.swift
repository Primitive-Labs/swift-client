import XCTest
@testable import JsBaoClient

/// #6247 (project `blob-api-unification` phase 4) — `client.blobBuckets
/// .blobs(bucket)`, the bucket blob object, over a recording transport.
///
/// Behaviors 1 (the PUT's headers), 3, 7, 9, 10, 14, 15, 16 and 19 and edge
/// cases E4, E5 and E6: an upload PUTs the bucket route with the bytes' size,
/// SHA-256 and tags; a caller's `blobId` must be a ULID; the download URL and
/// request are the bucket route's; delete and batch delete clean the device
/// only after the server accepts; refusals queue nothing; the queue controls
/// act on this bucket's uploads only; a held id is answered or refused; a
/// bucket's copies are its own; stored bucket rows restore; ids are encoded
/// once. The live suites prove what the server answers.
final class BucketBlobsHermeticTests: XCTestCase {
    private typealias T = BucketBlobTest

    override func setUp() {
        super.setUp()
        BlobDownloadCaptureURLProtocol.reset()
    }

    private func isULID(_ id: String) -> Bool {
        id.range(of: "^[0-7][0-9A-HJKMNP-TV-Z]{25}$", options: .regularExpression) != nil
    }

    // MARK: - Behavior 1 (and 4): the PUT

    func testAnUploadPutsTheBucketRouteWithSizeHashAndTags() async throws {
        let transport = T.transport()
        let manager = T.manager(transport)
        let blobs = T.blobs(transport, manager)
        let data = Data("bucket bytes".utf8)

        let result = try await blobs.upload(
            data: data, options: BucketBlobUploadOptions(filename: "notes.txt", contentType: "text/plain", tags: ["a", "b"])
        )
        XCTAssertTrue(isULID(result.blobId), result.blobId)
        XCTAssertEqual(result.numBytes, data.count)
        XCTAssertEqual(result.bytesTransferred, data.count)
        XCTAssertEqual(result.contentType, "text/plain")

        let put = try XCTUnwrap(T.puts(transport).first)
        XCTAssertEqual(put.path, "/blob-buckets/bkt/blobs/\(result.blobId)")
        XCTAssertEqual(put.body, data)
        let headers = put.options?.customHeaders ?? [:]
        XCTAssertEqual(headers["Content-Type"], "text/plain")
        XCTAssertEqual(headers["X-Blob-Filename"], "notes.txt")
        XCTAssertEqual(headers["X-Blob-Size"], "\(data.count)")
        XCTAssertEqual(headers["X-Blob-Sha256"], BlobManager.sha256Base64(data))
        XCTAssertEqual(headers["X-Blob-Tags"], #"["a","b"]"#)
        XCTAssertNil(headers["X-Blob-Disposition"], "the bucket route takes no disposition")

        // No tags, no tag header.
        _ = try await blobs.upload(data: Data("plain".utf8))
        XCTAssertNil(T.puts(transport).last?.options?.customHeaders["X-Blob-Tags"])

        // Behavior 4: uploadFile answers the narrowed shape.
        let file = try await blobs.uploadFile(data: data, options: BucketBlobUploadOptions(filename: "f.txt"))
        XCTAssertEqual(file.numBytes, data.count)
        XCTAssertEqual(file.bytesTransferred, data.count)
        XCTAssertTrue(isULID(file.blobId))
        let uploads = await blobs.uploadsAsync()
        XCTAssertTrue(uploads.isEmpty, "a landed upload is not queued")
    }

    func testAnUploadNamingItsIdUsesItAndARepeatAnswersTheServersCount() async throws {
        let transport = T.transport(put: { call in
            T.putAnswer(call, status: 200, bytesTransferred: 0)
        })
        let blobs = T.blobs(transport, T.manager(transport))
        let blobId = ULID.generate()
        let repeated = try await blobs.upload(data: Data("same".utf8), options: BucketBlobUploadOptions(blobId: blobId))
        XCTAssertEqual(repeated.blobId, blobId)
        XCTAssertEqual(repeated.bytesTransferred, 0, "the server's count, not the bytes sent")
        XCTAssertEqual(T.puts(transport).map(\.path), ["/blob-buckets/bkt/blobs/\(blobId)"])
    }

    // MARK: - Behavior 3

    func testABlobIdThatIsNotAULIDIsRefusedOnTheDevice() async throws {
        let transport = T.transport()
        let manager = T.manager(transport)
        let blobs = T.blobs(transport, manager)
        for bad in ["not-a-ulid", "", "01ARZ3NDEKTSV4RRFFQ69G5FA", "81ARZ3NDEKTSV4RRFFQ69G5FAV", "01ARZ3NDEKTSV4RRFFQ69G5FAI"] {
            let error = await T.thrown { _ = try await blobs.upload(data: Data("x".utf8), options: BucketBlobUploadOptions(blobId: bad)) }
            XCTAssertEqual(T.code(error), .invalidArgument, "\(bad): \(String(describing: error))")
        }
        XCTAssertTrue(transport.calls.isEmpty, "no request")
        let uploads = await blobs.uploadsAsync()
        XCTAssertTrue(uploads.isEmpty, "nothing queued")
        let lowercase = ULID.generate().lowercased()
        let accepted = try await blobs.upload(data: Data("x".utf8), options: BucketBlobUploadOptions(blobId: lowercase))
        XCTAssertEqual(accepted.blobId, lowercase, "a ULID is read without regard to case")
    }

    // MARK: - Behavior 7 and E6

    func testTheDownloadUrlAndRequestAreTheBucketRoute() throws {
        let token = LockedBox<String?>("t1")
        let transport = T.transport()
        let blobs = T.blobs(transport, T.manager(transport, token: { token.value }))
        XCTAssertEqual(blobs.bucket, "bkt")
        XCTAssertEqual(blobs.downloadUrl(blobId: "B1"), "https://api.test/app/app1/api/blob-buckets/bkt/blobs/B1/download")
        XCTAssertEqual(
            blobs.downloadUrl(blobId: "B1", disposition: .attachment),
            "https://api.test/app/app1/api/blob-buckets/bkt/blobs/B1/download?disposition=attachment"
        )
        let request = try blobs.downloadRequest(blobId: "B1", disposition: .inline)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.absoluteString, blobs.downloadUrl(blobId: "B1", disposition: .inline))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer t1")
        token.value = "t2"
        XCTAssertEqual(try blobs.downloadRequest(blobId: "B1").value(forHTTPHeaderField: "Authorization"), "Bearer t2")
        token.value = nil
        XCTAssertNil(try blobs.downloadRequest(blobId: "B1").value(forHTTPHeaderField: "Authorization"))

        for manager in [T.manager(transport, apiUrl: nil), T.manager(transport, appId: nil)] {
            XCTAssertThrowsError(try T.blobs(transport, manager).downloadRequest(blobId: "B1")) { error in
                XCTAssertEqual((error as? JsBaoError)?.code, .invalidArgument)
            }
        }
    }

    func testEveryPartIsEncodedOnce() async throws {
        let transport = RecordingTransport { call in
            if call.method == .put { return T.putAnswer(call) }
            return T.json(["items": [Any](), "hasMore": false])
        }
        let blobs = T.blobs(transport, T.manager(transport), "my bucket/x")
        let uploaded = try await blobs.upload(data: Data("x".utf8))
        _ = try await blobs.list(limit: 2, cursor: "c 1")
        XCTAssertEqual(transport.calls.map(\.path), [
            "/blob-buckets/my%20bucket%2Fx/blobs/\(uploaded.blobId)",
            "/blob-buckets/my%20bucket%2Fx/blobs?limit=2&cursor=c%201",
        ])
        XCTAssertEqual(
            blobs.downloadUrl(blobId: "B/1"),
            "https://api.test/app/app1/api/blob-buckets/my%20bucket%2Fx/blobs/B%2F1/download"
        )
    }

    // MARK: - Behaviors 9 and 10, E4

    func testDeleteCleansThisBucketOnlyAfterTheServerAccepts() async throws {
        let refuse = LockedBox(true)
        let transport = RecordingTransport { call in
            if call.method == .put { return T.putAnswer(call) }
            if call.method == .delete { return refuse.value ? T.refusal(403) : T.json(["deleted": true]) }
            return T.json([:])
        }
        let online = LockedBox(false)
        let manager = T.manager(transport, online: online, identity: LockedBox(T.identity("u-a")))
        let blobs = T.blobs(transport, manager)
        let other = T.blobs(transport, manager, "other")
        let queued = try await blobs.upload(data: Data("queued".utf8))
        let elsewhere = try await other.upload(data: Data("elsewhere".utf8))
        XCTAssertEqual(queued.bytesTransferred, 0)

        let refused = await T.thrown { _ = try await blobs.delete(blobId: queued.blobId) }
        XCTAssertEqual(T.status(refused), 403)
        var listed = await blobs.uploadsAsync()
        XCTAssertEqual(listed.map(\.blobId), [queued.blobId], "a refused delete leaves the queue")
        var copy = await manager.hasCachedBytes(documentId: "bkt", blobId: queued.blobId, family: .bucket)
        XCTAssertTrue(copy, "and the copy")

        refuse.value = false
        let deleted = try await blobs.delete(blobId: queued.blobId)
        XCTAssertTrue(deleted.deleted)
        XCTAssertEqual(transport.calls.filter { $0.method == .delete }.map(\.path), [
            "/blob-buckets/bkt/blobs/\(queued.blobId)", "/blob-buckets/bkt/blobs/\(queued.blobId)",
        ])
        listed = await blobs.uploadsAsync()
        XCTAssertTrue(listed.isEmpty, "the upload queued for this bucket is cancelled")
        copy = await manager.hasCachedBytes(documentId: "bkt", blobId: queued.blobId, family: .bucket)
        XCTAssertFalse(copy, "the copy goes")
        // Deleting another bucket's id here leaves that bucket's upload.
        _ = try await blobs.delete(blobId: elsewhere.blobId)
        let otherListed = await other.uploadsAsync()
        XCTAssertEqual(otherListed.map(\.blobId), [elsewhere.blobId])
    }

    func testABatchDeleteCleansEachNamedIdOfThisBucketAndLeavesADb3sUpload() async throws {
        let refuse = LockedBox(false)
        let transport = RecordingTransport { call in
            if call.method == .put { return T.putAnswer(call) }
            if call.method == .post, call.path == "/blob-buckets/bkt/blobs/delete" {
                if refuse.value { return T.refusal(400) }
                let body = (try? JSONSerialization.jsonObject(with: call.body ?? Data())) as? [String: Any]
                let ids = body?["blobIds"] as? [String] ?? []
                return T.json(["deleted": ids.count, "blobIds": ids, "bucketId": "bucket-id"])
            }
            return T.json([:])
        }
        let manager = T.manager(transport, online: LockedBox(false), identity: LockedBox(T.identity("u-a")))
        let blobs = T.blobs(transport, manager)
        let first = try await blobs.upload(data: Data("first".utf8))
        let second = try await blobs.upload(data: Data("second".utf8))
        let db3Upload = try await manager.uploadFromSource(
            documentId: "bkt", source: Data("db3".utf8), options: BlobUploadSourceOptions(), family: .db3
        )

        // E4: an empty batch changes nothing; a refused one neither.
        let empty = try await blobs.deleteBatch(blobIds: [])
        XCTAssertEqual(empty.deleted, 0)
        refuse.value = true
        let tooMany = (0...500).map { _ in ULID.generate() } + [first.blobId]
        let refused = await T.thrown { _ = try await blobs.deleteBatch(blobIds: tooMany) }
        XCTAssertEqual(T.status(refused), 400)
        var listed = await blobs.uploadsAsync()
        XCTAssertEqual(Set(listed.map(\.blobId)), [first.blobId, second.blobId])
        refuse.value = false

        let result = try await blobs.deleteBatch(blobIds: [first.blobId, second.blobId, db3Upload.blobId])
        XCTAssertEqual(result.deleted, 3)
        XCTAssertEqual(result.bucketId, "bucket-id")
        XCTAssertEqual(transport.calls.filter { $0.method == .post }.count, 3, "one request per batch")
        listed = await blobs.uploadsAsync()
        XCTAssertTrue(listed.isEmpty)
        for id in [first.blobId, second.blobId] {
            let copy = await manager.hasCachedBytes(documentId: "bkt", blobId: id, family: .bucket)
            XCTAssertFalse(copy)
        }
        let db3Listed = await manager.listUploads(documentId: "bkt", family: .db3)
        XCTAssertEqual(db3Listed.map(\.blobId), [db3Upload.blobId], "a db3's upload of the same id stays queued")
        let db3Copy = await manager.hasCachedBytes(documentId: "bkt", blobId: db3Upload.blobId, family: .db3)
        XCTAssertTrue(db3Copy)
    }

    // MARK: - Behavior 14

    func testAFirstPutRefusedThrowsAndKeepsNothing() async throws {
        for status in [403, 404, 409, 413] {
            let transport = T.transport(put: { _ in T.refusal(status) })
            let manager = T.manager(transport, identity: LockedBox(T.identity("u-a")))
            let blobs = T.blobs(transport, manager)
            let blobId = ULID.generate()
            let error = await T.thrown { _ = try await blobs.upload(data: Data("x".utf8), options: BucketBlobUploadOptions(blobId: blobId)) }
            XCTAssertEqual(T.status(error), status)
            let listed = await blobs.uploadsAsync()
            XCTAssertTrue(listed.isEmpty, "\(status): nothing queued")
            let copy = await manager.hasCachedBytes(documentId: "bkt", blobId: blobId, family: .bucket)
            XCTAssertFalse(copy, "\(status): no copy")
            XCTAssertEqual(T.puts(transport).count, 1, "\(status): no retry")
        }
    }

    func testAQueuedAttemptRefusedIsDroppedWithOneTerminalEvent() async throws {
        let transport = T.transport(put: { _ in T.refusal(409, code: "SAME_CONTENT_CONFLICT") })
        let online = LockedBox(false)
        let events = BucketBlobEventSink()
        let manager = T.manager(transport, online: online, identity: LockedBox(T.identity("u-a")), emit: events.emit)
        let blobs = T.blobs(transport, manager)
        let queued = try await blobs.upload(data: Data("queued".utf8))
        online.value = true
        await manager.networkingChanged()
        try await eventually(timeout: 5, description: "the queued attempt is dropped") {
            await blobs.uploadsAsync().isEmpty
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(T.puts(transport).count, 1, "a 409 is not retried")
        XCTAssertEqual(events.failed(queued.blobId).map(\.willRetry), [false])
        XCTAssertEqual(events.failed(queued.blobId).first?.documentId, "bkt")
        let copy = await manager.hasCachedBytes(documentId: "bkt", blobId: queued.blobId, family: .bucket)
        XCTAssertFalse(copy)
    }

    // MARK: - Behavior 15

    func testTheQueueControlsActOnThisBucketsUploadsOnly() async throws {
        let transport = T.transport()
        let manager = T.manager(transport, online: LockedBox(false), identity: LockedBox(T.identity("u-a")))
        let blobs = T.blobs(transport, manager)
        let other = T.blobs(transport, manager, "other")
        let mine = try await blobs.upload(data: Data("mine".utf8))
        let theirs = try await other.upload(data: Data("theirs".utf8))
        let db3 = try await manager.uploadFromSource(documentId: "bkt", source: Data("db3".utf8), options: BlobUploadSourceOptions(), family: .db3)

        let listed = await blobs.uploadsAsync()
        XCTAssertEqual(listed.map(\.blobId), [mine.blobId])
        XCTAssertEqual(listed.first?.documentId, "bkt")
        XCTAssertEqual(listed.first?.status, "pending")
        let pausedOther = await blobs.pauseUploadAsync(blobId: theirs.blobId)
        let pausedDb3 = await blobs.pauseUploadAsync(blobId: db3.blobId)
        XCTAssertFalse(pausedOther)
        XCTAssertFalse(pausedDb3)
        await blobs.pauseAllAsync()
        var statuses = await manager.listUploads().reduce(into: [String: String]()) { $0[$1.blobId] = $1.status }
        XCTAssertEqual(statuses[mine.blobId], "paused")
        XCTAssertEqual(statuses[theirs.blobId], "pending")
        XCTAssertEqual(statuses[db3.blobId], "pending")
        await other.pauseAllAsync()
        await manager.pauseAll(documentId: "bkt", family: .db3)
        await blobs.resumeAllAsync()
        statuses = await manager.listUploads().reduce(into: [String: String]()) { $0[$1.blobId] = $1.status }
        XCTAssertEqual(statuses[mine.blobId], "pending")
        XCTAssertEqual(statuses[theirs.blobId], "paused")
        XCTAssertEqual(statuses[db3.blobId], "paused")
        let resumedDb3 = await blobs.resumeUploadAsync(blobId: db3.blobId)
        XCTAssertFalse(resumedDb3)
        let pausedMine = await blobs.pauseUploadAsync(blobId: mine.blobId)
        let resumedMine = await blobs.resumeUploadAsync(blobId: mine.blobId)
        XCTAssertTrue(pausedMine)
        XCTAssertTrue(resumedMine)
    }

    // MARK: - Behavior 16

    func testAHeldIdIsAnsweredForTheSameUploadAndRefusedOtherwise() async throws {
        let path = try BlobUploadPersistence.databasePath()
        let store = OfflineStore()
        await store.setStorageProvider(SQLiteStorageProvider(path: path))
        let transport = T.transport()
        let manager = T.manager(
            transport, online: LockedBox(false), identity: LockedBox(T.identity("u-a")), store: store
        )
        await manager.storageDidBecomeReady()
        let blobs = T.blobs(transport, manager)
        let blobId = ULID.generate()
        let data = Data("held".utf8)
        let options = BucketBlobUploadOptions(filename: "held.txt", contentType: "text/plain", tags: ["t"], blobId: blobId)
        let first = try await blobs.upload(data: data, options: options)
        XCTAssertEqual(first.bytesTransferred, 0)
        await manager.awaitPendingPersistence()
        let before = try await UploadRows.read(path, appId: "app1")

        let again = try await blobs.upload(data: data, options: options)
        XCTAssertEqual(again.blobId, blobId)
        XCTAssertEqual(again.bytesTransferred, 0, "the queued result")
        var listed = await blobs.uploadsAsync()
        XCTAssertEqual(listed.map(\.blobId), [blobId], "one entry")

        let otherBytes = await T.thrown { _ = try await blobs.upload(data: Data("other bytes".utf8), options: options) }
        XCTAssertEqual(T.code(otherBytes), .invalidArgument)
        XCTAssertTrue((otherBytes as? JsBaoError)?.message.contains("already held on this device") ?? false)
        let otherBucket = await T.thrown {
            _ = try await T.blobs(transport, manager, "other").upload(data: data, options: options)
        }
        XCTAssertEqual(T.code(otherBucket), .invalidArgument)
        let db3 = try await manager.uploadFromSource(documentId: "bkt", source: data, options: BlobUploadSourceOptions(), family: .db3)
        let db3Held = await T.thrown {
            _ = try await blobs.upload(data: data, options: BucketBlobUploadOptions(blobId: db3.blobId))
        }
        XCTAssertEqual(T.code(db3Held), .invalidArgument)

        listed = await blobs.uploadsAsync()
        XCTAssertEqual(listed.map(\.blobId), [blobId], "the first upload stays queued")
        let otherListed = await T.blobs(transport, manager, "other").uploadsAsync()
        XCTAssertTrue(otherListed.isEmpty)
        await manager.awaitPendingPersistence()
        let after = try await UploadRows.read(path, appId: "app1")
        XCTAssertEqual(after.record(blobId), before.record(blobId), "its stored record is unchanged")
        XCTAssertEqual(after.bytes["bkt::\(blobId)"], data, "and its stored bytes")
        XCTAssertEqual(after.record(blobId)?.tags, ["t"])
        XCTAssertEqual(after.record(blobId)?.destination, .bucket("bkt"))
        XCTAssertTrue(transport.calls.isEmpty)
        await manager.shutdown()
        await manager.awaitPendingPersistence()
        await store.closeStorage()
    }

    // MARK: - Behavior 19

    func testABucketsCopiesAreItsOwn() async throws {
        let transport = T.transport()
        let online = LockedBox(true)
        let manager = T.manager(transport, online: online, session: makeCaptureSession())
        let blobs = T.blobs(transport, manager, "shared")
        let uploaded = try await blobs.upload(data: Data("bucket copy".utf8))
        let db3Uploaded = try await manager.uploadFromSource(
            documentId: "shared", source: Data("db3 copy".utf8), options: BlobUploadSourceOptions(), family: .db3
        )

        online.value = false
        let served = try await blobs.read(blobId: uploaded.blobId)
        XCTAssertEqual(served, Data("bucket copy".utf8))
        let asDb3 = await T.thrown { _ = try await manager.read(family: .db3, documentId: "shared", blobId: uploaded.blobId) }
        XCTAssertEqual(T.code(asDb3), .offline, "a db3 of the same id string is not served the bucket's copy")
        let asOtherBucket = await T.thrown { _ = try await T.blobs(transport, manager, "other").read(blobId: uploaded.blobId) }
        XCTAssertEqual(T.code(asOtherBucket), .offline)
        let db3AsBucket = await T.thrown { _ = try await blobs.read(blobId: db3Uploaded.blobId) }
        XCTAssertEqual(T.code(db3AsBucket), .offline, "a db3's copy is not served to a bucket")
        XCTAssertTrue(BlobDownloadCaptureURLProtocol.requests.isEmpty)

        // A document of the same id string asks the server.
        BlobDownloadCaptureURLProtocol.configure(status: 404, body: Data())
        let asDocument = await T.thrown { _ = try await manager.read(documentId: "shared", blobId: uploaded.blobId) }
        XCTAssertEqual(T.status(asDocument), 404)
        XCTAssertEqual(BlobDownloadCaptureURLProtocol.requests.count, 1)
    }

    // MARK: - E5

    func testAStoredBucketRowRestoresAndOlderRowsAreUnchanged() throws {
        func decode(_ json: String) throws -> PersistedUploadRecord {
            try JSONDecoder().decode(PersistedUploadRecord.self, from: Data(json.utf8))
        }
        let bucketRow = try decode(#"{"blobId":"B1","documentId":"bkt","destination":{"kind":"bucket","bucketId":"bkt"}}"#)
        XCTAssertEqual(bucketRow.destination, .bucket("bkt"))
        XCTAssertNil(bucketRow.tags)
        let restored = UploadTask(restoring: bucketRow, data: Data("x".utf8), userId: "u", generation: 0)
        XCTAssertEqual(restored.destination, .bucket("bkt"))
        XCTAssertEqual(restored.family, .bucket)
        XCTAssertNil(restored.tags)

        let tagged = try decode(#"{"blobId":"B2","documentId":"bkt","tags":["x","y"],"destination":{"kind":"bucket","bucketId":"bkt"}}"#)
        XCTAssertEqual(UploadTask(restoring: tagged, data: Data(), userId: "u", generation: 0).tags, ["x", "y"])

        XCTAssertEqual(try decode(#"{"blobId":"B3","documentId":"d"}"#).destination, nil)
        XCTAssertEqual(try decode(#"{"blobId":"B4","documentId":"d","destination":{"kind":"db3","documentId":"d"}}"#).destination, .db3("d"))
        XCTAssertEqual(
            try decode(#"{"blobId":"B5","documentId":"d","destination":{"kind":"agent-session","sessionId":"s"}}"#).destination,
            .agentSession("s")
        )

        let task = UploadTask(
            blobId: "B6", documentId: "bkt", data: Data("x".utf8), options: BlobUploadSourceOptions(), sha256: "s",
            attempts: 0, lastError: nil, destination: .bucket("bkt"), tags: ["t"]
        )
        let encoded = try JSONCoding.decodeData(JSONValue.self, from: JSONEncoder().encode(task.persistedRecord))
        XCTAssertEqual(encoded["destination"], ["kind": "bucket", "bucketId": "bkt"])
        XCTAssertEqual(encoded["tags"], ["t"])
        let untagged = UploadTask(
            blobId: "B7", documentId: "d", data: Data("x".utf8), options: BlobUploadSourceOptions(), sha256: "s",
            attempts: 0, lastError: nil, destination: .db3("d")
        )
        let untaggedEncoded = try JSONCoding.decodeData(JSONValue.self, from: JSONEncoder().encode(untagged.persistedRecord))
        XCTAssertNil(untaggedEncoded["tags"], "a row with no tags writes no key")
    }
}

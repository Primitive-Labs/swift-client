import XCTest
@testable import JsBaoClient

/// #6755 (project `blob-api-unification` phase 5, criterion 9) —
/// `getMetadataBatch(blobIds:)` and `list(limit:cursor:signedUrls:expiresInSeconds:disposition:)`
/// on the bucket and db3 blob contexts, against the dev server.
///
/// Behaviors 19–24 and the Swift halves of edge cases E1, E2 and E9. Each
/// context is built as `client.blobBuckets.blobs(_:)` and
/// `client.db3.blobs(_:)` build it, over a `ForwardingRecordingTransport`
/// wrapping the client's own gated transport: every request reaches the
/// server and every answer is the server's, and the test reads what was
/// sent. A signed URL is fetched by a plain `URLSession` request with no token.
final class BlobMetadataListLiveTests: XCTestCase {
    private var ctx: TestContext!
    private var live: RecordLogLiveApp!

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        live = try RecordLogLiveApp(ctx: ctx, app: try await ctx.createTestApp(name: "swift-metadata-list-6755"))
    }

    override func tearDown() async throws {
        Logger.lineForTest = nil
        await live?.destroy()
        await ctx?.cleanup()
    }

    /// A bucket made through the admin API: no app user manages buckets (#6968).
    private func bucket(_ preset: BlobBucketPreset) async throws -> BlobBucketInfo {
        try await ctx.createBlobBucket(appId: live.app.appId, params: CreateBlobBucketParams(
            bucketKey: "swift6755-\(ULID.generate().lowercased())", name: "Swift 6755", ttlTier: .permanent, preset: preset
        ))
    }

    private func member() async throws -> (TestUser, JsBaoClient) {
        let user = try await ctx.createTestUser(appId: live.app.appId)
        return (user, try await live.client("member-\(user.userId.prefix(6))", models: [], token: user.jwt))
    }

    private func bucketBlobs(_ client: JsBaoClient, _ bucket: String) -> (BucketBlobContext, ForwardingRecordingTransport) {
        let transport = ForwardingRecordingTransport(client.gatedTransport)
        return (BucketBlobContext(bucket: bucket, transport: transport, blobManager: client.blobManager), transport)
    }

    private func db3Blobs(_ client: JsBaoClient, _ db3Id: String) -> (Db3BlobContext, ForwardingRecordingTransport) {
        let transport = ForwardingRecordingTransport(client.gatedTransport)
        return (Db3BlobContext(db3Id: db3Id, transport: transport, blobManager: client.blobManager), transport)
    }

    /// A plain GET of a signed URL on the test server, with no token.
    private func fetchSigned(_ url: String) async throws -> (Int, Data, HTTPURLResponse?) {
        let minted = try XCTUnwrap(URLComponents(string: url))
        var local = try XCTUnwrap(URLComponents(string: TestConfig.httpUrl))
        local.percentEncodedPath = minted.percentEncodedPath
        local.percentEncodedQuery = minted.percentEncodedQuery
        var request = URLRequest(url: try XCTUnwrap(local.url))
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        let http = response as? HTTPURLResponse
        return (http?.statusCode ?? 0, data, http)
    }

    /// A refusal's status and server code; `-1` and the code for a `JsBaoError`.
    private func refusal(_ body: () async throws -> Void) async -> (Int?, String?) {
        await db3BlobRefusal(body)
    }

    /// A db3 blob's metadata as JSON with sorted keys, to compare two answers.
    private func json(_ info: BlobInfo) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(info), as: UTF8.self)
    }

    // MARK: - Behaviors 19, 20, E1, E2 (bucket)

    func testBucketMetadataBatchSendsOnePostAndAnswersEachIdsGetInInputOrder() async throws {
        let owner = try await live.client("owner", models: [])
        let info = try await bucket(.authenticated)
        let stored = owner.blobBuckets.blobs(info.bucketId)
        let a = try await stored.upload(data: Data("swift meta a".utf8), options: BucketBlobUploadOptions(contentType: "text/plain"))
        let b = try await stored.upload(data: Data("swift meta b".utf8), options: BucketBlobUploadOptions(contentType: "text/plain"))
        let (_, client) = try await member()
        let (blobs, transport) = bucketBlobs(client, info.bucketId)
        let absent = ULID.generate()

        let result: BlobMetadataBatchResult<BucketBlobInfo> = try await blobs.getMetadataBatch(blobIds: [b.blobId, absent, a.blobId, b.blobId, absent])
        // 19: one POST whose body has the key blobIds only.
        let sent = transport.calls
        XCTAssertEqual(sent.map(\.method), [.post])
        XCTAssertEqual(sent.first?.path, "/blob-buckets/\(info.bucketId)/blobs/metadata")
        XCTAssertEqual(sent.first?.status, 200)
        let body = try XCTUnwrap(sent.first?.jsonBody)
        XCTAssertEqual(Set(body.keys), ["blobIds"])
        XCTAssertEqual(body["blobIds"] as? [String], [b.blobId, absent, a.blobId, b.blobId, absent])

        // 20, E2: each found id's get answer, in input order; the rest in missing, per occurrence.
        XCTAssertEqual(result.items.map(\.blobId), [b.blobId, a.blobId, b.blobId])
        XCTAssertEqual(result.missing, [absent, absent])
        for item in result.items {
            let single = try await blobs.get(blobId: item.blobId)
            XCTAssertEqual(item, single)
            XCTAssertNil(item.signedUrl)
        }

        // E1: an empty batch answers empty.
        let empty = try await blobs.getMetadataBatch(blobIds: [])
        XCTAssertTrue(empty.items.isEmpty)
        XCTAssertTrue(empty.missing.isEmpty)

        // 20: 101 ids are sent and refused by the server.
        let tooMany = (0..<101).map { _ in ULID.generate() }
        let refused = await refusal { _ = try await blobs.getMetadataBatch(blobIds: tooMany) }
        XCTAssertEqual(refused.0, 400)
        XCTAssertEqual(refused.1, "METADATA_BATCH_OPTIONS_INVALID")
        XCTAssertEqual(transport.calls(to: "/metadata").last?.status, 400)
    }

    // MARK: - Behaviors 19, 20, E1, E2 (db3)

    func testDb3MetadataBatchSendsOnePostAndAnswersEachIdsGetInInputOrder() async throws {
        let owner = try await live.client("owner", models: [])
        let db3Id = try await createdOnServer(owner, title: "Metadata").id
        let stored = owner.db3.blobs(db3Id)
        let one = try await stored.upload(data: Data("swift db3 one".utf8), options: BlobUploadSourceOptions(filename: "1.txt", contentType: "text/plain"))
        let two = try await stored.upload(data: Data("swift db3 two".utf8), options: BlobUploadSourceOptions(filename: "2.txt", contentType: "text/plain"))
        let (blobs, transport) = db3Blobs(owner, db3Id)
        let absent = ULID.generate()

        let result: BlobMetadataBatchResult<BlobInfo> = try await blobs.getMetadataBatch(blobIds: [two.blobId, absent, "not-a-ulid", one.blobId, two.blobId])
        let sent = transport.calls
        XCTAssertEqual(sent.map(\.method), [.post])
        XCTAssertEqual(sent.first?.path, "/db3/\(db3Id)/blobs/metadata")
        XCTAssertEqual(sent.first?.status, 200)
        XCTAssertEqual(Set(try XCTUnwrap(sent.first?.jsonBody).keys), ["blobIds"])

        XCTAssertEqual(result.items.map(\.blobId), [two.blobId, one.blobId, two.blobId])
        XCTAssertEqual(result.missing, [absent, "not-a-ulid"])
        for item in result.items {
            let single = try await blobs.get(blobId: item.blobId)
            XCTAssertEqual(try json(item), try json(single))
        }

        let empty = try await blobs.getMetadataBatch(blobIds: [])
        XCTAssertTrue(empty.items.isEmpty)
        XCTAssertTrue(empty.missing.isEmpty)

        let refused = await refusal { _ = try await blobs.getMetadataBatch(blobIds: (0..<101).map { _ in ULID.generate() }) }
        XCTAssertEqual(refused.0, 400)
        XCTAssertEqual(refused.1, "METADATA_BATCH_OPTIONS_INVALID")
    }

    // MARK: - Behaviors 21 and 23

    func testListWithSignedUrlsSendsOnlyTheOptionsGivenAndEachUrlDownloadsWithNoToken() async throws {
        let owner = try await live.client("owner", models: [])
        let info = try await bucket(.authenticated)
        _ = try await owner.blobBuckets.blobs(info.bucketId).upload(data: Data("signed bucket a".utf8), options: BucketBlobUploadOptions(contentType: "text/plain"))
        _ = try await owner.blobBuckets.blobs(info.bucketId).upload(data: Data("signed bucket b".utf8), options: BucketBlobUploadOptions(contentType: "text/plain"))
        let db3Id = try await createdOnServer(owner, title: "Signed list").id
        _ = try await owner.db3.blobs(db3Id).upload(data: Data("signed db3 a".utf8), options: BlobUploadSourceOptions(filename: "a.txt", contentType: "text/plain"))
        _ = try await owner.db3.blobs(db3Id).upload(data: Data("signed db3 b".utf8), options: BlobUploadSourceOptions(filename: "b.txt", contentType: "text/plain"))
        let (bucketContext, bucketTransport) = bucketBlobs(owner, info.bucketId)
        let (db3Context, db3Transport) = db3Blobs(owner, db3Id)

        typealias Page = [(blobId: String, signedUrl: String?, expiresAt: Int?)]
        typealias SignedList = (_ limit: Int?, _ seconds: Int?, _ disposition: BlobDisposition?) async throws -> Page
        let cases: [(String, SignedList, ForwardingRecordingTransport, String, Set<String>)] = [
            ("bucket", { limit, seconds, disposition in
                try await bucketContext.list(limit: limit, signedUrls: true, expiresInSeconds: seconds, disposition: disposition)
                    .items.map { ($0.blobId, $0.signedUrl, $0.signedUrlExpiresAt) }
            }, bucketTransport, "/blob-buckets/\(info.bucketId)/blobs", ["signed bucket a", "signed bucket b"]),
            ("db3", { limit, seconds, disposition in
                try await db3Context.list(limit: limit, signedUrls: true, expiresInSeconds: seconds, disposition: disposition)
                    .items.map { ($0.blobId, $0.signedUrl, $0.signedUrlExpiresAt) }
            }, db3Transport, "/db3/\(db3Id)/blobs", ["signed db3 a", "signed db3 b"]),
        ]
        for (kind, list, transport, path, texts) in cases {
            let before = Int(Date().timeIntervalSince1970)
            let page = try await list(nil, 600, .attachment)
            XCTAssertEqual(page.count, 2, kind)
            var downloaded = Set<String>()
            for item in page {
                let url = try XCTUnwrap(item.signedUrl, kind)
                let expiresAt = try XCTUnwrap(item.expiresAt, kind)
                XCTAssertGreaterThanOrEqual(expiresAt, before + 600, kind)
                XCTAssertLessThanOrEqual(expiresAt, Int(Date().timeIntervalSince1970) + 600, kind)
                let (status, bytes, response) = try await fetchSigned(url)
                XCTAssertEqual(status, 200, kind)
                XCTAssertTrue((response?.value(forHTTPHeaderField: "Content-Disposition") ?? "").hasPrefix("attachment"), kind)
                downloaded.insert(String(decoding: bytes, as: UTF8.self))
            }
            XCTAssertEqual(downloaded, texts, kind)

            _ = try await list(1, nil, nil)
            // 21: one GET each, holding signedUrls and only the options given.
            XCTAssertEqual(transport.calls.map(\.method), [.get, .get], kind)
            XCTAssertEqual(transport.calls.map(\.path), [
                "\(path)?signedUrls=true&expiresInSeconds=600&disposition=attachment",
                "\(path)?limit=1&signedUrls=true",
            ], kind)
        }

        // 23: limit 101 with URLs on a bucket is the server's 400.
        let refused = await refusal { _ = try await bucketContext.list(limit: 101, signedUrls: true) }
        XCTAssertEqual(refused.0, 400)
        XCTAssertEqual(refused.1, "SIGNED_URL_OPTIONS_INVALID")
        XCTAssertEqual(bucketTransport.calls.last?.path, "/blob-buckets/\(info.bucketId)/blobs?limit=101&signedUrls=true")
    }

    // MARK: - Behavior 22 (pin), E9 (pin)

    func testTheExistingListSendsWhatItSentAndNoItemCarriesAUrl() async throws {
        let owner = try await live.client("owner", models: [])
        let info = try await bucket(.authenticated)
        _ = try await owner.blobBuckets.blobs(info.bucketId).upload(data: Data("plain a".utf8))
        _ = try await owner.blobBuckets.blobs(info.bucketId).upload(data: Data("plain b".utf8))
        let db3Id = try await createdOnServer(owner, title: "Plain list").id
        _ = try await owner.db3.blobs(db3Id).upload(data: Data("plain db3 a".utf8))
        _ = try await owner.db3.blobs(db3Id).upload(data: Data("plain db3 b".utf8))
        let (bucketContext, bucketTransport) = bucketBlobs(owner, info.bucketId)
        let (db3Context, db3Transport) = db3Blobs(owner, db3Id)

        let bucketAll = try await bucketContext.list()
        let bucketFirst = try await bucketContext.list(limit: 1)
        let bucketNext = try await bucketContext.list(limit: 1, cursor: try XCTUnwrap(bucketFirst.nextCursor))
        for item in bucketAll.items + bucketFirst.items + bucketNext.items {
            XCTAssertNil(item.signedUrl)
            XCTAssertNil(item.signedUrlExpiresAt)
        }
        let bucketPaths = bucketTransport.calls.map(\.path)
        XCTAssertEqual(Array(bucketPaths.prefix(2)), ["/blob-buckets/\(info.bucketId)/blobs", "/blob-buckets/\(info.bucketId)/blobs?limit=1"])
        XCTAssertTrue(bucketPaths[2].hasPrefix("/blob-buckets/\(info.bucketId)/blobs?limit=1&cursor="))
        XCTAssertFalse(bucketPaths.joined().contains("signedUrls"))

        let db3All = try await db3Context.list()
        let db3First = try await db3Context.list(limit: 1)
        let db3Next = try await db3Context.list(limit: 1, cursor: try XCTUnwrap(db3First.nextCursor))
        for item in db3All.items + db3First.items + db3Next.items {
            XCTAssertNil(item.signedUrl)
            XCTAssertNil(item.signedUrlExpiresAt)
        }
        let db3Paths = db3Transport.calls.map(\.path)
        XCTAssertEqual(Array(db3Paths.prefix(2)), ["/db3/\(db3Id)/blobs", "/db3/\(db3Id)/blobs?limit=1"])
        XCTAssertTrue(db3Paths[2].hasPrefix("/db3/\(db3Id)/blobs?limit=1&cursor="))

        // E9: a bucket blob's metadata and a db3 blob's metadata carry neither field.
        let ownerBlobs = owner.blobBuckets.blobs(info.bucketId)
        let plain = try await ownerBlobs.upload(
            data: Data("plain c".utf8), options: BucketBlobUploadOptions(filename: "c.txt", contentType: "text/plain")
        )
        let plainMeta: BucketBlobInfo = try await ownerBlobs.get(blobId: plain.blobId)
        XCTAssertNil(plainMeta.signedUrl)
        XCTAssertNil(plainMeta.signedUrlExpiresAt)
        let single = try await db3Context.get(blobId: db3All.items[0].blobId)
        XCTAssertNil(single.signedUrl)
        XCTAssertNil(single.signedUrlExpiresAt)
    }

    @available(*, deprecated)
    func testADocumentBlobListAndGetCarryNoUrlFields() async throws {
        let owner = try await live.client("owner", models: [])
        let plain = try await ctx.createDocument(appId: live.app.appId, jwt: live.app.ownerJWT, title: "format-1")
        let blobs = owner.documents.blobs(documentId: plain)
        let uploaded = try await blobs.upload(data: Data("documents".utf8))
        let listed = try await blobs.list()
        XCTAssertEqual(listed.items.map(\.blobId), [uploaded.blobId])
        XCTAssertNil(listed.items[0].signedUrl)
        XCTAssertNil(listed.items[0].signedUrlExpiresAt)
    }

    // MARK: - Behavior 24 (a)

    func testRefusalsOnAnAdminOnlyBucketAndFromAnotherApp() async throws {
        let owner = try await live.client("owner", models: [])
        let adminOnly = try await bucket(.adminOnly)
        let secret = try await live.console().blobBuckets.blobs(adminOnly.bucketId).upload(data: Data("secret".utf8))
        let (_, client) = try await member()
        let (memberBucket, _) = bucketBlobs(client, adminOnly.bucketId)
        let batch = await refusal { _ = try await memberBucket.getMetadataBatch(blobIds: [secret.blobId]) }
        XCTAssertEqual(batch.0, 403)
        let listed = await refusal { _ = try await memberBucket.list(signedUrls: true) }
        XCTAssertEqual(listed.0, 403)

        let info = try await bucket(.authenticated)
        let blob = try await owner.blobBuckets.blobs(info.bucketId).upload(data: Data("app a".utf8))
        let db3Id = try await createdOnServer(owner, title: "App A").id
        let db3Blob = try await owner.db3.blobs(db3Id).upload(data: Data("app a db3".utf8))
        let otherApp = try RecordLogLiveApp(ctx: ctx, app: try await ctx.createTestApp(name: "swift-metadata-list-6755-b"))
        do {
            let stranger = try await otherApp.client("stranger", models: [])
            let (strangerBucket, _) = bucketBlobs(stranger, info.bucketId)
            let (strangerDb3, _) = db3Blobs(stranger, db3Id)
            let calls: [(String, () async throws -> Void)] = [
                ("bucket batch", { _ = try await strangerBucket.getMetadataBatch(blobIds: [blob.blobId]) }),
                ("bucket list", { _ = try await strangerBucket.list(signedUrls: true) }),
                ("db3 batch", { _ = try await strangerDb3.getMetadataBatch(blobIds: [db3Blob.blobId]) }),
                ("db3 list", { _ = try await strangerDb3.list(signedUrls: true) }),
            ]
            for (name, call) in calls {
                let refused = await refusal(call)
                XCTAssertNotNil(refused.0, "\(name) is refused")
                XCTAssertTrue((403...404).contains(refused.0 ?? 0), "\(name): \(String(describing: refused))")
            }
        }
        await otherApp.destroy()
    }

    // MARK: - Behavior 24 (b)

    func testOfflineBothCallsThrowSendNothingAndQueueNothing() async throws {
        let owner = try await live.client("owner", models: [])
        let info = try await bucket(.authenticated)
        let blob = try await owner.blobBuckets.blobs(info.bucketId).upload(data: Data("held here".utf8))
        let db3Id = try await createdOnServer(owner, title: "Offline").id
        let db3Blob = try await owner.db3.blobs(db3Id).upload(data: Data("held db3".utf8))
        let (bucketContext, bucketTransport) = bucketBlobs(owner, info.bucketId)
        let (db3Context, db3Transport) = db3Blobs(owner, db3Id)
        owner.setNetworkMode(.offline)
        let calls: [(String, () async throws -> Void)] = [
            ("bucket batch", { _ = try await bucketContext.getMetadataBatch(blobIds: [blob.blobId]) }),
            ("bucket list", { _ = try await bucketContext.list(signedUrls: true) }),
            ("db3 batch", { _ = try await db3Context.getMetadataBatch(blobIds: [db3Blob.blobId]) }),
            ("db3 list", { _ = try await db3Context.list(signedUrls: true) }),
        ]
        for (name, call) in calls {
            let refused = await refusal(call)
            XCTAssertEqual(refused.1, JsBaoErrorCode.offline.rawValue, name)
        }
        XCTAssertEqual((bucketTransport.calls + db3Transport.calls).compactMap(\.status), [], "no request got an answer")
        let bucketQueued = await bucketContext.uploadsAsync()
        let db3Queued = await db3Context.uploadsAsync()
        XCTAssertTrue(bucketQueued.isEmpty)
        XCTAssertTrue(db3Queued.isEmpty)
        owner.setNetworkMode(.online)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual((bucketTransport.calls + db3Transport.calls).compactMap(\.status), [], "nothing is sent again on its own")
    }

    // MARK: - Behavior 24 (c)

    func testOnlineNeitherCallKeepsAnythingOrLogsAUrl() async throws {
        let owner = try await live.client("owner", models: [])
        let info = try await bucket(.authenticated)
        let blob = try await owner.blobBuckets.blobs(info.bucketId).upload(
            data: Data("not kept".utf8), options: BucketBlobUploadOptions(contentType: "text/plain", retainLocal: false)
        )
        let db3Id = try await createdOnServer(owner, title: "Logs").id
        let db3Blob = try await owner.db3.blobs(db3Id).upload(
            data: Data("not kept db3".utf8), options: BlobUploadSourceOptions(filename: "n.txt", contentType: "text/plain", retainLocal: false)
        )
        let (bucketContext, _) = bucketBlobs(owner, info.bucketId)
        let (db3Context, _) = db3Blobs(owner, db3Id)
        let lines = LockedBox([String]())
        owner.setLogLevel(.verbose)
        Logger.lineForTest = { _, scope, message in lines.withValue { $0.append("\(scope) \(message)") } }
        _ = try await bucketContext.getMetadataBatch(blobIds: [blob.blobId])
        _ = try await db3Context.getMetadataBatch(blobIds: [db3Blob.blobId])
        let urls = try await bucketContext.list(signedUrls: true).items.compactMap(\.signedUrl)
            + (try await db3Context.list(signedUrls: true)).items.compactMap(\.signedUrl)
        Logger.lineForTest = nil
        XCTAssertEqual(urls.count, 2)
        XCTAssertFalse(lines.value.isEmpty, "the recording logger heard the client at verbose")
        for url in urls {
            let token = try XCTUnwrap(URLComponents(string: url)?.queryItems?.first { $0.name == "token" }?.value)
            for line in lines.value {
                XCTAssertFalse(line.contains(token), "a logged line holds a token: \(line)")
                XCTAssertFalse(line.contains(url), "a logged line holds a URL: \(line)")
            }
        }
        for disposition in [BlobDisposition.inline, .attachment] {
            let bucketCopy = await owner.blobManager.localCopy(family: .bucket, documentId: info.bucketId, blobId: blob.blobId, disposition: disposition)
            let db3Copy = await owner.blobManager.localCopy(family: .db3, documentId: db3Id, blobId: db3Blob.blobId, disposition: disposition)
            XCTAssertNil(bucketCopy)
            XCTAssertNil(db3Copy)
        }
        let bucketQueued = await bucketContext.uploadsAsync()
        let db3Queued = await db3Context.uploadsAsync()
        XCTAssertTrue(bucketQueued.isEmpty)
        XCTAssertTrue(db3Queued.isEmpty)
    }
}

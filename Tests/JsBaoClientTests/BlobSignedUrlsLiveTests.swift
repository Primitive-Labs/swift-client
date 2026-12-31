import XCTest
@testable import JsBaoClient

/// #6250 (project `blob-api-unification` phase 5, criterion 9) —
/// `getSignedUrls(blobIds:expiresInSeconds:disposition:)` on the bucket and
/// db3 blob contexts, against the dev server.
///
/// Behaviors 13–19 and edge cases E1, E2, E3 and E7. Each context is built
/// as `client.blobBuckets.blobs(_:)` and `client.db3.blobs(_:)` build it,
/// over a `ForwardingRecordingTransport` wrapping the client's own gated
/// transport: every request reaches the server and every answer is the
/// server's, and the test reads what was sent. A signed URL is fetched by a
/// plain `URLSession` request with no token.
final class BlobSignedUrlsLiveTests: XCTestCase {
    private var ctx: TestContext!
    private var live: RecordLogLiveApp!

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        live = try RecordLogLiveApp(ctx: ctx, app: try await ctx.createTestApp(name: "swift-signed-urls-6250"))
    }

    override func tearDown() async throws {
        Logger.lineForTest = nil
        await live?.destroy()
        await ctx?.cleanup()
    }

    private static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=")!
    private static let html = Data("<html><script>alert(1)</script></html>".utf8)

    /// A bucket made through the admin API: no app user manages buckets (#6968).
    private func bucket(_ preset: BlobBucketPreset) async throws -> BlobBucketInfo {
        try await ctx.createBlobBucket(appId: live.app.appId, params: CreateBlobBucketParams(
            bucketKey: "swift6250-\(ULID.generate().lowercased())", name: "Swift 6250", ttlTier: .permanent, preset: preset
        ))
    }

    private func member() async throws -> (TestUser, JsBaoClient) {
        let user = try await ctx.createTestUser(appId: live.app.appId)
        return (user, try await live.client("member-\(user.userId.prefix(6))", models: [], token: user.jwt))
    }

    /// `client.blobBuckets.blobs(bucket)` over a recorder of `client`'s own transport.
    private func bucketBlobs(_ client: JsBaoClient, _ bucket: String) -> (BucketBlobContext, ForwardingRecordingTransport) {
        let transport = ForwardingRecordingTransport(client.gatedTransport)
        return (BucketBlobContext(bucket: bucket, transport: transport, blobManager: client.blobManager), transport)
    }

    /// `client.db3.blobs(db3Id)` over a recorder of `client`'s own transport.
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
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        let http = response as? HTTPURLResponse
        return (http?.statusCode ?? 0, data, http)
    }

    /// A refusal's status, server code and `details.field`.
    private func refusal(_ body: () async throws -> Void) async -> (Int?, String?, String?) {
        do {
            try await body()
            return (nil, nil, nil)
        } catch let error as HttpError {
            let envelope = error.body.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [String: Any]
            let field = (envelope?["details"] as? [String: Any])?["field"] as? String
            return (error.status, error.serverCode, field)
        } catch {
            return (-1, "\(error)", nil)
        }
    }

    private func isOffline(_ body: () async throws -> Void) async -> Bool {
        await db3BlobRefusal(body).1 == JsBaoErrorCode.offline.rawValue
    }

    // MARK: - Behaviors 13 and 16 (bucket)

    func testBucketMintAnswersInInputOrderAndEachUrlDownloadsWithNoToken() async throws {
        let owner = try await live.client("owner", models: [])
        let info = try await bucket(.authenticated)
        let stored = owner.blobBuckets.blobs(info.bucketId)
        let a = try await stored.upload(data: Data("swift bucket a".utf8), options: BucketBlobUploadOptions(contentType: "text/plain"))
        let b = try await stored.upload(data: Data("swift bucket b".utf8), options: BucketBlobUploadOptions(contentType: "text/plain"))
        let (_, client) = try await member()
        let (blobs, transport) = bucketBlobs(client, info.bucketId)
        let absent = ULID.generate()

        let before = Int(Date().timeIntervalSince1970)
        let result: BlobSignedUrlsResult = try await blobs.getSignedUrls(blobIds: [b.blobId, absent, a.blobId])
        XCTAssertEqual(result.items.map(\.blobId), [b.blobId, a.blobId])
        XCTAssertEqual(result.missing, [absent])
        XCTAssertEqual(result.expiresInSeconds, 300)
        XCTAssertGreaterThanOrEqual(result.expiresAt, before + 299)
        for item in result.items {
            XCTAssertFalse(item.token.isEmpty)
            XCTAssertTrue(item.url.contains(item.token))
            let (status, bytes, _) = try await fetchSigned(item.url)
            XCTAssertEqual(status, 200)
            XCTAssertEqual(String(data: bytes, encoding: .utf8), item.blobId == a.blobId ? "swift bucket a" : "swift bucket b")
        }

        // 16: one POST with only { blobIds }, answered 200.
        let sent = transport.calls
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.method, .post)
        XCTAssertEqual(sent.first?.path, "/blob-buckets/\(info.bucketId)/blobs/signed-urls")
        XCTAssertEqual(sent.first?.status, 200)
        let body = try XCTUnwrap(sent.first?.jsonBody)
        XCTAssertEqual(Set(body.keys), ["blobIds"])
        XCTAssertEqual(body["blobIds"] as? [String], [b.blobId, absent, a.blobId])
    }

    // MARK: - Behaviors 14 and 16 (db3)

    func testDb3MintAnswersInInputOrderAndEachUrlDownloadsWithNoToken() async throws {
        let owner = try await live.client("owner", models: [])
        let db3Id = try await createdOnServer(owner, title: "Signed").id
        let stored = owner.db3.blobs(db3Id)
        let one = try await stored.upload(data: Data("swift db3 one".utf8), options: BlobUploadSourceOptions(filename: "1.txt", contentType: "text/plain"))
        let two = try await stored.upload(data: Data("swift db3 two".utf8), options: BlobUploadSourceOptions(filename: "2.txt", contentType: "text/plain"))
        let (blobs, transport) = db3Blobs(owner, db3Id)
        let absent = ULID.generate()

        let result = try await blobs.getSignedUrls(blobIds: [absent, two.blobId, one.blobId])
        XCTAssertEqual(result.items.map(\.blobId), [two.blobId, one.blobId])
        XCTAssertEqual(result.missing, [absent])
        XCTAssertEqual(result.expiresInSeconds, 300)
        XCTAssertGreaterThan(result.expiresAt, Int(Date().timeIntervalSince1970))
        for item in result.items {
            let (status, bytes, _) = try await fetchSigned(item.url)
            XCTAssertEqual(status, 200)
            XCTAssertEqual(String(data: bytes, encoding: .utf8), item.blobId == one.blobId ? "swift db3 one" : "swift db3 two")
        }

        let sent = transport.calls
        XCTAssertEqual(sent.map(\.method), [.post])
        XCTAssertEqual(sent.first?.path, "/db3/\(db3Id)/blobs/signed-urls")
        XCTAssertEqual(sent.first?.status, 200)
        XCTAssertEqual(Set(try XCTUnwrap(sent.first?.jsonBody).keys), ["blobIds"])
    }

    // MARK: - Behaviors 15 and 16 (options)

    func testExpiryAndDispositionAreSentAndHonouredOnBothContexts() async throws {
        let owner = try await live.client("owner", models: [])
        let info = try await bucket(.authenticated)
        let bucketPng = try await owner.blobBuckets.blobs(info.bucketId).upload(data: Self.png, options: BucketBlobUploadOptions(contentType: "image/png"))
        let bucketHtml = try await owner.blobBuckets.blobs(info.bucketId).upload(data: Self.html, options: BucketBlobUploadOptions(contentType: "text/html"))
        let db3Id = try await createdOnServer(owner, title: "Signed options").id
        let db3Png = try await owner.db3.blobs(db3Id).upload(data: Self.png, options: BlobUploadSourceOptions(filename: "p.png", contentType: "image/png"))
        let db3Html = try await owner.db3.blobs(db3Id).upload(data: Self.html, options: BlobUploadSourceOptions(filename: "h.html", contentType: "text/html"))

        let (bucketContext, bucketTransport) = bucketBlobs(owner, info.bucketId)
        let (db3Context, db3Transport) = db3Blobs(owner, db3Id)
        typealias Mint = (_ ids: [String], _ seconds: Int?, _ disposition: BlobDisposition?) async throws -> BlobSignedUrlsResult
        let cases: [(String, Mint, ForwardingRecordingTransport, String, String)] = [
            ("bucket", { try await bucketContext.getSignedUrls(blobIds: $0, expiresInSeconds: $1, disposition: $2) }, bucketTransport, bucketPng.blobId, bucketHtml.blobId),
            ("db3", { try await db3Context.getSignedUrls(blobIds: $0, expiresInSeconds: $1, disposition: $2) }, db3Transport, db3Png.blobId, db3Html.blobId),
        ]
        for (kind, mint, transport, png, html) in cases {
            let long = try await mint([png], 3600, nil)
            XCTAssertEqual(long.expiresInSeconds, 3600, kind)

            let attachment = try await mint([png], nil, .attachment)
            let (aStatus, _, aResponse) = try await fetchSigned(attachment.items[0].url)
            XCTAssertEqual(aStatus, 200, kind)
            XCTAssertTrue((aResponse?.value(forHTTPHeaderField: "Content-Disposition") ?? "").hasPrefix("attachment"), kind)

            let inline = try await mint([png, html], 600, .inline)
            XCTAssertEqual(inline.expiresInSeconds, 600, kind)
            let (pStatus, pBytes, pResponse) = try await fetchSigned(inline.items[0].url)
            XCTAssertEqual(pStatus, 200, kind)
            XCTAssertEqual(pBytes, Self.png, kind)
            XCTAssertTrue((pResponse?.value(forHTTPHeaderField: "Content-Disposition") ?? "").hasPrefix("inline"), kind)
            let (hStatus, _, hResponse) = try await fetchSigned(inline.items[1].url)
            XCTAssertEqual(hStatus, 200, kind)
            XCTAssertTrue((hResponse?.value(forHTTPHeaderField: "Content-Disposition") ?? "").hasPrefix("attachment"), "\(kind): HTML asked inline still downloads")
            XCTAssertEqual(hResponse?.value(forHTTPHeaderField: "X-Content-Type-Options"), "nosniff", kind)

            // 16: each option is in the body only when given.
            let bodies = transport.calls.map { $0.jsonBody ?? [:] }
            XCTAssertEqual(bodies.map { Set($0.keys) }, [
                ["blobIds", "expiresInSeconds"], ["blobIds", "disposition"], ["blobIds", "expiresInSeconds", "disposition"],
            ], kind)
            XCTAssertEqual(bodies[0]["expiresInSeconds"] as? Int, 3600, kind)
            XCTAssertEqual(bodies[1]["disposition"] as? String, "attachment", kind)
            XCTAssertEqual(bodies[2]["disposition"] as? String, "inline", kind)
            XCTAssertEqual(transport.calls.map(\.status), [200, 200, 200], kind)
        }
    }

    // MARK: - Behavior 17

    func testARefusalThrowsTheServersStatusAndCode() async throws {
        let owner = try await live.client("owner", models: [])
        let personal = try await bucket(.personalUploads)
        let (_, first) = try await member()
        let theirs = try await first.blobBuckets.blobs(personal.bucketId).upload(data: Data("theirs".utf8))
        let (_, second) = try await member()
        let (secondBlobs, _) = bucketBlobs(second, personal.bucketId)
        let shared = await refusal { _ = try await secondBlobs.getSignedUrls(blobIds: [theirs.blobId]) }
        XCTAssertEqual(shared.0, 403)
        XCTAssertNotNil(shared.1, "the real envelope's code")

        let db3Id = try await createdOnServer(owner, title: "Refusals").id
        let (ownerBucket, _) = bucketBlobs(owner, personal.bucketId)
        let (ownerDb3, _) = db3Blobs(owner, db3Id)
        let tooMany = (0..<101).map { _ in ULID.generate() }
        for (kind, mint) in [
            ("bucket", { (ids: [String], seconds: Int?) in _ = try await ownerBucket.getSignedUrls(blobIds: ids, expiresInSeconds: seconds) }),
            ("db3", { (ids: [String], seconds: Int?) in _ = try await ownerDb3.getSignedUrls(blobIds: ids, expiresInSeconds: seconds) }),
        ] as [(String, ([String], Int?) async throws -> Void)] {
            let short = await refusal { try await mint([ULID.generate()], 10) }
            XCTAssertEqual(short.0, 400, kind)
            XCTAssertEqual(short.1, "SIGNED_URL_OPTIONS_INVALID", kind)
            XCTAssertEqual(short.2, "expiresInSeconds", kind)
            let many = await refusal { try await mint(tooMany, nil) }
            XCTAssertEqual(many.0, 400, kind)
            XCTAssertEqual(many.1, "SIGNED_URL_OPTIONS_INVALID", kind)
            XCTAssertEqual(many.2, "blobIds", kind)
        }
    }

    // MARK: - Behavior 18

    func testASignedFetchLeavesNoLocalCopyAndAReadStillUsesTheAuthenticatedDownload() async throws {
        let owner = try await live.client("owner", models: [])
        let info = try await bucket(.authenticated)
        let bucketBlob = try await owner.blobBuckets.blobs(info.bucketId).upload(
            data: Data("bucket signed read".utf8), options: BucketBlobUploadOptions(contentType: "text/plain", retainLocal: false)
        )
        let db3Id = try await createdOnServer(owner, title: "Signed reads").id
        let db3Blob = try await owner.db3.blobs(db3Id).upload(
            data: Data("db3 signed read".utf8), options: BlobUploadSourceOptions(filename: "r.txt", contentType: "text/plain", retainLocal: false)
        )
        let (reader, client) = try await member()
        _ = try await owner.db3.permissions(db3Id).set(.user(reader.userId, permission: "reader"))
        let (bucketContext, _) = bucketBlobs(client, info.bucketId)
        let (db3Context, _) = db3Blobs(client, db3Id)
        let cases: [(String, String, String, () async throws -> BlobSignedUrlsResult, (Bool) async throws -> Data)] = [
            ("bucket", bucketBlob.blobId, "bucket signed read",
             { try await bucketContext.getSignedUrls(blobIds: [bucketBlob.blobId]) },
             { try await bucketContext.read(blobId: bucketBlob.blobId, force: $0) }),
            ("db3", db3Blob.blobId, "db3 signed read",
             { try await db3Context.getSignedUrls(blobIds: [db3Blob.blobId]) },
             { try await db3Context.read(blobId: db3Blob.blobId, force: $0) }),
        ]
        for (kind, _, text, mint, read) in cases {
            let minted = try await mint()
            let (status, bytes, _) = try await fetchSigned(minted.items[0].url)
            XCTAssertEqual(status, 200, kind)
            XCTAssertEqual(String(data: bytes, encoding: .utf8), text, kind)

            client.setNetworkMode(.offline)
            let noCopy = await isOffline { _ = try await read(false) }
            XCTAssertTrue(noCopy, "\(kind): the manager holds no copy of a signed fetch")
            client.setNetworkMode(.online)

            // The read goes to the authenticated download (the bare URL is
            // refused), and keeps the copy a signed fetch never did.
            let read1 = try await read(false)
            XCTAssertEqual(String(data: read1, encoding: .utf8), text, kind)
            client.setNetworkMode(.offline)
            let copy = try await read(false)
            XCTAssertEqual(copy, read1, "\(kind): the authenticated read kept its copy")
            client.setNetworkMode(.online)
        }
    }

    // MARK: - Behavior 19

    func testOfflineTheMintThrowsAndQueuesNothing() async throws {
        let owner = try await live.client("owner", models: [])
        let info = try await bucket(.authenticated)
        let db3Id = try await createdOnServer(owner, title: "Offline").id
        let (bucketContext, bucketTransport) = bucketBlobs(owner, info.bucketId)
        let (db3Context, db3Transport) = db3Blobs(owner, db3Id)
        owner.setNetworkMode(.offline)
        let bucketOffline = await isOffline { _ = try await bucketContext.getSignedUrls(blobIds: [ULID.generate()]) }
        let db3Offline = await isOffline { _ = try await db3Context.getSignedUrls(blobIds: [ULID.generate()]) }
        XCTAssertTrue(bucketOffline)
        XCTAssertTrue(db3Offline)
        XCTAssertEqual(bucketTransport.calls.map(\.status), [nil], "no answer")
        XCTAssertEqual(db3Transport.calls.map(\.status), [nil], "no answer")
        let bucketQueued = await bucketContext.uploadsAsync()
        let db3Queued = await db3Context.uploadsAsync()
        XCTAssertTrue(bucketQueued.isEmpty)
        XCTAssertTrue(db3Queued.isEmpty)
        owner.setNetworkMode(.online)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(bucketTransport.calls.count + db3Transport.calls.count, 2, "nothing is sent again on its own")
    }

    // MARK: - E1, E2

    func testAnEmptyListAndARepeatedIdOnBothKinds() async throws {
        let owner = try await live.client("owner", models: [])
        let info = try await bucket(.authenticated)
        let a = try await owner.blobBuckets.blobs(info.bucketId).upload(data: Data("dup a".utf8))
        let b = try await owner.blobBuckets.blobs(info.bucketId).upload(data: Data("dup b".utf8))
        let db3Id = try await createdOnServer(owner, title: "Edges").id
        let d = try await owner.db3.blobs(db3Id).upload(data: Data("dup d".utf8))
        let (bucketContext, bucketTransport) = bucketBlobs(owner, info.bucketId)
        let (db3Context, db3Transport) = db3Blobs(owner, db3Id)

        for result in [try await bucketContext.getSignedUrls(blobIds: []), try await db3Context.getSignedUrls(blobIds: [])] {
            XCTAssertTrue(result.items.isEmpty)
            XCTAssertTrue(result.missing.isEmpty)
        }
        XCTAssertEqual(bucketTransport.calls.count, 1)
        XCTAssertEqual(db3Transport.calls.count, 1)

        let bucketDup = try await bucketContext.getSignedUrls(blobIds: [a.blobId, b.blobId, a.blobId])
        XCTAssertEqual(bucketDup.items.map(\.blobId), [a.blobId, b.blobId, a.blobId])
        let db3Dup = try await db3Context.getSignedUrls(blobIds: [d.blobId, d.blobId])
        XCTAssertEqual(db3Dup.items.map(\.blobId), [d.blobId, d.blobId])
    }

    // MARK: - E3

    func testABucketByKeyOrIdMintsAndAnOddStringIsSentEncoded() async throws {
        let owner = try await live.client("owner", models: [])
        let info = try await bucket(.authenticated)
        let blob = try await owner.blobBuckets.blobs(info.bucketId).upload(data: Data("by key or id".utf8))
        for name in [info.bucketKey, info.bucketId] {
            let (context, _) = bucketBlobs(owner, name)
            let result = try await context.getSignedUrls(blobIds: [blob.blobId])
            let (status, bytes, _) = try await fetchSigned(result.items[0].url)
            XCTAssertEqual(status, 200, name)
            XCTAssertEqual(String(data: bytes, encoding: .utf8), "by key or id", name)
        }
        let odd = "no such/bucket ?#"
        let (context, transport) = bucketBlobs(owner, odd)
        let refused = await refusal { _ = try await context.getSignedUrls(blobIds: [blob.blobId]) }
        XCTAssertEqual(refused.0, 404)
        XCTAssertEqual(transport.calls.first?.path, "/blob-buckets/no%20such%2Fbucket%20%3F%23/blobs/signed-urls")
        XCTAssertEqual(transport.calls.first?.status, 404)
    }

    // MARK: - E7

    func testNoLoggedLineHoldsAMintedUrlOrToken() async throws {
        let owner = try await live.client("owner", models: [])
        let info = try await bucket(.authenticated)
        let blob = try await owner.blobBuckets.blobs(info.bucketId).upload(data: Data("logged?".utf8))
        let db3Id = try await createdOnServer(owner, title: "Logs").id
        let db3Blob = try await owner.db3.blobs(db3Id).upload(data: Data("logged db3?".utf8))
        let lines = LockedBox([String]())
        owner.setLogLevel(.verbose)
        Logger.lineForTest = { _, scope, message in lines.withValue { $0.append("\(scope) \(message)") } }
        let (bucketContext, _) = bucketBlobs(owner, info.bucketId)
        let (db3Context, _) = db3Blobs(owner, db3Id)
        let minted = try await bucketContext.getSignedUrls(blobIds: [blob.blobId], disposition: .inline).items
            + (try await db3Context.getSignedUrls(blobIds: [db3Blob.blobId])).items
        Logger.lineForTest = nil
        XCTAssertEqual(minted.count, 2)
        XCTAssertFalse(lines.value.isEmpty, "the recording logger heard the client at verbose")
        for item in minted {
            for line in lines.value {
                XCTAssertFalse(line.contains(item.token), "a logged line holds a token: \(line)")
                XCTAssertFalse(line.contains(item.url), "a logged line holds a URL: \(line)")
            }
        }
    }
}

import XCTest
@testable import JsBaoClient

/// #6685 — a read that keeps no copy (`read(blobId:retainLocal: false)`) and
/// `evict(blobIds:)` on the Swift blob contexts (plan behaviors 26 to 32).
///
/// The Swift client keeps its copies in the blob manager's memory map only,
/// so that map is what these calls concern. Downloads go to
/// `BlobGateURLProtocol` on the manager's session (the session attachment
/// reads to `SessionUploadServer`), which counts every request.
final class BlobNoCopyEvict6685HermeticTests: XCTestCase {
    private typealias T = BucketBlobTest
    private typealias P = BlobGateURLProtocol

    override func setUp() {
        super.setUp()
        P.reset()
        P.respond { captured in .ok(Data("bytes of \(URL(string: captured.url)?.pathComponents.dropLast().last ?? "")".utf8), etag: "\"e\"") }
    }

    private func manager(
        online: LockedBox<Bool> = LockedBox(true),
        identity: LockedBox<UploadIdentity> = LockedBox(T.identity("u-a")),
        transport: RecordingTransport
    ) -> BlobManager {
        T.manager(transport, online: online, identity: identity, session: makeBlobGateSession())
    }

    /// One context of each family over one manager, as the client builds them.
    private struct Contexts {
        let db3: Db3BlobContext
        let bucket: BucketBlobContext
        let documents: DocumentBlobContext
    }

    private func contexts(_ transport: RecordingTransport, _ manager: BlobManager) -> Contexts {
        Contexts(
            db3: Db3API(lifecycle: Db3Lifecycle(deps: Db3LifecycleDeps()), transport: transport, blobManager: manager).blobs("D1"),
            bucket: T.blobs(transport, manager, "bkt"),
            documents: DocumentBlobContext(documentId: "DOC", transport: transport, blobManager: manager)
        )
    }

    private enum Family: CaseIterable { case db3, bucket, documents }

    private func target(_ family: Family) -> (BlobRouteFamily, String) {
        switch family {
        case .db3: return (.db3, "D1")
        case .bucket: return (.bucket, "bkt")
        case .documents: return (.documents, "DOC")
        }
    }

    @available(*, deprecated)
    private func read(_ c: Contexts, _ family: Family, _ blobId: String, force: Bool = false, retainLocal: Bool = true) async throws -> Data {
        switch family {
        case .db3: return try await c.db3.read(blobId: blobId, force: force, retainLocal: retainLocal)
        case .bucket: return try await c.bucket.read(blobId: blobId, force: force, retainLocal: retainLocal)
        case .documents: return try await c.documents.read(blobId: blobId, force: force, retainLocal: retainLocal)
        }
    }

    @available(*, deprecated)
    private func evict(_ c: Contexts, _ family: Family, _ blobIds: [String]) async throws -> BlobEvictResult {
        switch family {
        case .db3: return try await c.db3.evict(blobIds: blobIds)
        case .bucket: return try await c.bucket.evict(blobIds: blobIds)
        case .documents: return try await c.documents.evict(blobIds: blobIds)
        }
    }

    private func copy(_ manager: BlobManager, _ family: Family, _ blobId: String) async -> LocalBlobCopy? {
        let (routes, container) = target(family)
        return await manager.localCopy(family: routes, documentId: container, blobId: blobId, disposition: .inline)
    }

    private func gets(_ blobId: String) -> Int {
        P.requests.filter { $0.method == "GET" && $0.url.contains("/blobs/\(blobId)/download") }.count
    }

    // MARK: - Behaviors 26 and 27

    @available(*, deprecated)
    func testARetainLocalFalseReadReturnsTheBytesAndKeepsNoCopyOnEachContext() async throws {
        let transport = T.transport()
        let manager = manager(transport: transport)
        let c = contexts(transport, manager)
        for family in Family.allCases {
            let blobId = "NOCOPY-\(family)"
            let bytes = try await read(c, family, blobId, retainLocal: false)
            XCTAssertEqual(String(decoding: bytes, as: UTF8.self), "bytes of \(blobId)", "\(family)")
            XCTAssertEqual(gets(blobId), 1, "\(family)")
            let none = await copy(manager, family, blobId)
            XCTAssertNil(none, "\(family): no memory copy")
            _ = try await read(c, family, blobId)
            XCTAssertEqual(gets(blobId), 2, "\(family): the next default read downloads it")
        }
    }

    func testASessionAttachmentReadWithRetainLocalFalseKeepsNoCopy() async throws {
        let server = try SessionUploadServer { request in
            request.apiPathOnly == "/agent-sessions/s1/attachments/b-text/download"
                ? .json(#""hello""#)
                : SessionUploadServer.acceptAll(request)
        }
        defer { server.stop() }
        let client = makeSessionUploadClient(server)
        let attachments = client.blobManager.forAgentSession(sessionId: "s1", documentId: "d1")

        let first = try await attachments.read(blobId: "b-text", retainLocal: false)
        XCTAssertEqual(String(decoding: first, as: UTF8.self), #""hello""#)
        XCTAssertEqual(server.downloads.count, 1)
        let none = await client.blobManager.localCopy(family: .documents, documentId: "d1", blobId: "b-text", disposition: .inline)
        XCTAssertNil(none, "no memory copy")
        let text = try await attachments.read(blobId: "b-text", as: String.self, retainLocal: false)
        XCTAssertEqual(text, #""hello""#)
        XCTAssertEqual(server.downloads.count, 2)
        _ = try await attachments.read(blobId: "b-text")
        XCTAssertEqual(server.downloads.count, 3, "the next default read downloads it")
        _ = try await attachments.read(blobId: "b-text")
        XCTAssertEqual(server.downloads.count, 3, "and keeps its copy")
        await client.destroy()
    }

    // MARK: - Behavior 28 (pin)

    @available(*, deprecated)
    func testAFreshCopyServesARetainLocalFalseReadAndStays() async throws {
        let transport = T.transport()
        let manager = manager(transport: transport)
        let c = contexts(transport, manager)
        for family in Family.allCases {
            let blobId = "FRESH-\(family)"
            _ = try await read(c, family, blobId)
            let kept = await copy(manager, family, blobId)
            XCTAssertNotNil(kept, "\(family): a default read keeps its copy")
            _ = try await read(c, family, blobId, retainLocal: false)
            XCTAssertEqual(gets(blobId), 1, "\(family): served from the copy")
            let after = await copy(manager, family, blobId)
            XCTAssertEqual(after?.data, kept?.data, "\(family)")
            XCTAssertEqual(after?.confirmedAt, kept?.confirmedAt, "\(family)")
        }
    }

    @available(*, deprecated)
    func testAForcedRetainLocalFalseReadLeavesTheCopyAsItWas() async throws {
        let transport = T.transport()
        let manager = manager(transport: transport)
        let c = contexts(transport, manager)
        for family in Family.allCases {
            let blobId = "FORCED-\(family)"
            _ = try await read(c, family, blobId)
            let kept = await copy(manager, family, blobId)
            P.respond { _ in .ok(Data("newer".utf8), etag: "\"n\"") }
            let forced = try await read(c, family, blobId, force: true, retainLocal: false)
            XCTAssertEqual(String(decoding: forced, as: UTF8.self), "newer")
            XCTAssertEqual(gets(blobId), 2, "\(family)")
            let after = await copy(manager, family, blobId)
            XCTAssertEqual(after?.data, kept?.data, "\(family): the copy is as it was")
            XCTAssertEqual(after?.etag, kept?.etag, "\(family)")
            P.respond { captured in .ok(Data("bytes of \(URL(string: captured.url)?.pathComponents.dropLast().last ?? "")".utf8), etag: "\"e\"") }
        }
    }

    // MARK: - Behavior 29

    @available(*, deprecated)
    func testEvictRemovesTheCopyWithNoRequestOfflineTooOnEachContext() async throws {
        let transport = T.transport()
        let online = LockedBox(true)
        let manager = manager(online: online, transport: transport)
        let c = contexts(transport, manager)
        for family in Family.allCases {
            let blobId = "EVICT-\(family)"
            _ = try await read(c, family, blobId)
            online.value = false
            let before = P.requests.count
            let calls = transport.calls.count
            let result = try await evict(c, family, [blobId])
            XCTAssertEqual(result, BlobEvictResult(evicted: 1), "\(family)")
            XCTAssertEqual(P.requests.count, before, "\(family): no download")
            XCTAssertEqual(transport.calls.count, calls, "\(family): no request")
            let none = await copy(manager, family, blobId)
            XCTAssertNil(none, "\(family)")
            online.value = true
            _ = try await read(c, family, blobId)
            XCTAssertEqual(gets(blobId), 2, "\(family): the next read downloads it")
        }
    }

    // MARK: - Behavior 30

    @available(*, deprecated)
    func testEvictCountsTheNamedIdsWithACopyAndLeavesTheRest() async throws {
        let transport = T.transport()
        let identity = LockedBox(T.identity("u-a"))
        let manager = manager(identity: identity, transport: transport)
        let c = contexts(transport, manager)
        for family in Family.allCases {
            for id in ["A", "B", "C"] { _ = try await read(c, family, "\(id)-\(family)") }
            let result = try await evict(c, family, ["A-\(family)", "B-\(family)", "UNKNOWN-\(family)"])
            XCTAssertEqual(result.evicted, 2, "\(family)")
            let a = await copy(manager, family, "A-\(family)")
            let b = await copy(manager, family, "B-\(family)")
            let kept = await copy(manager, family, "C-\(family)")
            XCTAssertNil(a, "\(family)")
            XCTAssertNil(b, "\(family)")
            XCTAssertNotNil(kept, "\(family): C stays")
            let empty = try await evict(c, family, [])
            XCTAssertEqual(empty.evicted, 0, "\(family)")
            _ = try await read(c, family, "TWICE-\(family)")
            let twice = try await evict(c, family, ["TWICE-\(family)", "TWICE-\(family)"])
            XCTAssertEqual(twice.evicted, 1, "\(family): counted once")
        }

        for family in Family.allCases { _ = try await read(c, family, "OUT-\(family)") }
        identity.value = T.identity(nil, epoch: 0)
        for family in Family.allCases {
            let signedOut = try await evict(c, family, ["OUT-\(family)", "C-\(family)"])
            XCTAssertEqual(signedOut.evicted, 0, "\(family): signed out")
        }
    }

    // MARK: - Behavior 31

    func testEvictKeepsTheCopyOfAQueuedUploadAndTheUploadLands() async throws {
        let transport = T.transport()
        let online = LockedBox(false)
        let manager = manager(online: online, transport: transport)
        let c = contexts(transport, manager)
        let db3Upload = try await c.db3.upload(data: Data("queued db3".utf8), options: BlobUploadSourceOptions(contentType: "text/plain"))
        let bucketUpload = try await c.bucket.upload(data: Data("queued bucket".utf8), options: BucketBlobUploadOptions(contentType: "text/plain"))
        XCTAssertEqual(db3Upload.bytesTransferred, 0)
        XCTAssertEqual(bucketUpload.bytesTransferred, 0)

        let db3Result = try await c.db3.evict(blobIds: [db3Upload.blobId])
        let bucketResult = try await c.bucket.evict(blobIds: [bucketUpload.blobId])
        XCTAssertEqual(db3Result.evicted, 0)
        XCTAssertEqual(bucketResult.evicted, 0)
        let db3Bytes = try await c.db3.read(blobId: db3Upload.blobId)
        let bucketBytes = try await c.bucket.read(blobId: bucketUpload.blobId)
        XCTAssertEqual(String(decoding: db3Bytes, as: UTF8.self), "queued db3")
        XCTAssertEqual(String(decoding: bucketBytes, as: UTF8.self), "queued bucket")

        online.value = true
        await manager.networkingChanged()
        try await eventually(timeout: 5, description: "both uploads land") {
            let db3Left = await manager.listUploads(documentId: "D1", family: .db3)
            let bucketLeft = await manager.listUploads(documentId: "bkt", family: .bucket)
            return db3Left.isEmpty && bucketLeft.isEmpty
        }
        let sent = T.puts(transport).compactMap { $0.body.map { String(decoding: $0, as: UTF8.self) } }
        XCTAssertTrue(sent.contains("queued db3"), "\(sent)")
        XCTAssertTrue(sent.contains("queued bucket"), "\(sent)")
    }

    // MARK: - Behavior 32

    @available(*, deprecated)
    func testEvictOfADotSegmentThrowsInvalidArgumentAndRemovesNothing() async throws {
        let transport = T.transport()
        let manager = manager(transport: transport)
        let c = contexts(transport, manager)
        for family in Family.allCases {
            let blobId = "KEPT-\(family)"
            _ = try await read(c, family, blobId)
            for bad in ["..", "."] {
                let error = await T.thrown { _ = try await self.evict(c, family, [blobId, bad]) }
                XCTAssertEqual(T.code(error), .invalidArgument, "\(family) \(bad)")
            }
            let kept = await copy(manager, family, blobId)
            XCTAssertNotNil(kept, "\(family): nothing removed")
        }
    }
}

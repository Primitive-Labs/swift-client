import XCTest
@testable import JsBaoClient

/// #6247 (criterion 8) — the cache rules for db3 and bucket local copies.
///
/// Behaviors 17, 20 to 28 and 30 and edge cases E1, E2, E8 and E10 to E13:
/// a copy confirmed less than 30 minutes ago is served with no request; an
/// older one is revalidated by the read that finds it (304 keeps it and
/// restarts the clock, 403 or 404 removes every copy of the blob and
/// throws, 200 replaces it, anything else serves it unchanged); offline it is
/// served as it is; a copy is confirmed only against a tag that came with
/// its own bytes, and never by a HEAD; a copy whose upload is queued or in
/// flight is left alone; a copy is served only to its user; a blob over the
/// cap is not kept; a db3 that is gone or evicted loses its copies.
///
/// Downloads go to `BlobGateURLProtocol` on the manager's session; the 30
/// minutes are reached with `backdateLocalCopies(by:)`, never by waiting.
final class BlobCacheRulesHermeticTests: XCTestCase {
    private typealias T = BucketBlobTest
    private typealias P = BlobGateURLProtocol

    private struct Target: Sendable {
        let family: BlobRouteFamily
        let container: String
    }

    private static let db3 = Target(family: .db3, container: "D1")
    private static let bucket = Target(family: .bucket, container: "bkt")
    private static let both = [db3, bucket]
    private static let stale: TimeInterval = 31 * 60

    override func setUp() {
        super.setUp()
        P.reset()
    }

    private func manager(
        online: LockedBox<Bool> = LockedBox(true),
        identity: LockedBox<UploadIdentity> = LockedBox(T.identity("u-a")),
        transport: RecordingTransport = T.transport(),
        cap: Int? = nil
    ) -> BlobManager {
        T.manager(transport, online: online, identity: identity, session: makeBlobGateSession(), localCopyMaxBytes: cap)
    }

    private func read(
        _ manager: BlobManager, _ target: Target, _ blobId: String, force: Bool = false, disposition: BlobDisposition? = nil
    ) async throws -> Data {
        try await manager.read(family: target.family, documentId: target.container, blobId: blobId, force: force, disposition: disposition)
    }

    private func copy(_ manager: BlobManager, _ target: Target, _ blobId: String, _ disposition: BlobDisposition = .inline) async -> LocalBlobCopy? {
        await manager.localCopy(family: target.family, documentId: target.container, blobId: blobId, disposition: disposition)
    }

    private func upload(
        _ manager: BlobManager, _ target: Target, _ data: Data, transport: RecordingTransport, retainLocal: Bool? = nil
    ) async throws -> BlobUploadResult {
        if target.family == .bucket {
            return try await T.blobs(transport, manager, target.container).upload(data: data, options: BucketBlobUploadOptions(retainLocal: retainLocal))
        }
        return try await manager.uploadFromSource(
            documentId: target.container, source: data, options: BlobUploadSourceOptions(retainLocal: retainLocal), family: .db3
        )
    }

    private var gets: [P.Captured] { P.requests.filter { $0.method == "GET" } }
    private var heads: [P.Captured] { P.requests.filter { $0.method == "HEAD" } }

    // MARK: - Behavior 17

    func testOfflineWithNoCopyThrowsOfflineAndSendsNothing() async {
        let manager = manager(online: LockedBox(false))
        for target in Self.both {
            let error = await T.thrown { _ = try await self.read(manager, target, "B1") }
            XCTAssertEqual(T.code(error), .offline, "\(target.family)")
        }
        XCTAssertTrue(P.requests.isEmpty)
    }

    // MARK: - Behavior 20 and E11

    func testABlobOverTheCapIsReturnedAndNotKept() async throws {
        XCTAssertEqual(BlobManager.defaultLocalCopyMaxBytes, 10 * 1024 * 1024)
        XCTAssertEqual(T.manager(T.transport()).localCopyMaxBytes, 10 * 1024 * 1024)
        let big = Data(repeating: 7, count: 64)
        P.respond { _ in .ok(big, etag: "\"big\"") }
        let transport = T.transport()
        let online = LockedBox(true)
        let manager = manager(online: online, transport: transport, cap: 32)
        for target in Self.both {
            P.reset()
            P.respond { _ in .ok(big, etag: "\"big\"") }
            let first = try await read(manager, target, "BIG")
            XCTAssertEqual(first, big, "returned")
            let none = await copy(manager, target, "BIG")
            XCTAssertNil(none, "\(target.family): not kept")
            _ = try await read(manager, target, "BIG")
            XCTAssertEqual(gets.count, 2, "no copy, so the second read asks again")

            // prefetch: one GET, no HEAD, nothing kept (E11).
            P.reset()
            P.respond { _ in .ok(big, etag: "\"big\"") }
            await manager.prefetch(family: target.family, documentId: target.container, blobIds: ["BIG2"])
            XCTAssertEqual(gets.count, 1)
            XCTAssertTrue(heads.isEmpty)
            let prefetched = await copy(manager, target, "BIG2")
            XCTAssertNil(prefetched)

            // An upload over the cap keeps its bytes while queued and drops them once it lands.
            online.value = false
            let queued = try await upload(manager, target, big, transport: transport)
            let whileQueued = try await read(manager, target, queued.blobId)
            XCTAssertEqual(whileQueued, big, "a queued upload keeps its bytes at any size")
            online.value = true
            await manager.networkingChanged()
            try await eventually(timeout: 5, description: "the upload lands") {
                await manager.listUploads(documentId: target.container, family: target.family).isEmpty
            }
            let landed = await copy(manager, target, queued.blobId)
            XCTAssertNil(landed, "\(target.family): dropped once it lands")
            let small = try await upload(manager, target, Data("small".utf8), transport: transport)
            let kept = await copy(manager, target, small.blobId)
            XCTAssertNotNil(kept, "a blob under the cap is kept")
        }
    }

    // MARK: - Behavior 21

    func testACopyIsServedOnlyToTheUserItWasKeptUnder() async throws {
        P.respond { _ in .ok(Data("A's".utf8), etag: "\"a\"") }
        let identity = LockedBox(T.identity("u-a", epoch: 1))
        let online = LockedBox(true)
        let manager = manager(online: online, identity: identity)
        for target in Self.both {
            _ = try await read(manager, target, "B-\(target.family)")
        }
        XCTAssertEqual(gets.count, 2)
        identity.value = T.identity("u-b", epoch: 2)
        for target in Self.both {
            _ = try await read(manager, target, "B-\(target.family)")
        }
        XCTAssertEqual(gets.count, 4, "B's reads ask the server")
        identity.value = T.identity("u-c", epoch: 3)
        online.value = false
        for target in Self.both {
            let error = await T.thrown { _ = try await self.read(manager, target, "B-\(target.family)") }
            XCTAssertEqual(T.code(error), .offline, "C is not served B's copy")
        }
    }

    // MARK: - Behavior 22

    func testAStaleCopyIsRevalidatedWithItsTagAndA304KeepsIt() async throws {
        for target in Self.both {
            P.reset()
            P.respond { _ in .ok(Data("v1".utf8), etag: "\"e1\"") }
            let manager = manager()
            _ = try await read(manager, target, "B1")
            let fresh = try await read(manager, target, "B1")
            XCTAssertEqual(fresh, Data("v1".utf8))
            XCTAssertEqual(gets.count, 1, "a fresh copy is served with no request")

            await manager.backdateLocalCopies(by: Self.stale)
            P.respond { _ in .notModified }
            let revalidated = try await read(manager, target, "B1")
            XCTAssertEqual(revalidated, Data("v1".utf8))
            XCTAssertEqual(gets.count, 2, "\(target.family): one conditional GET")
            XCTAssertEqual(gets.last?.ifNoneMatch, "\"e1\"")
            let next = try await read(manager, target, "B1")
            XCTAssertEqual(next, Data("v1".utf8))
            XCTAssertEqual(gets.count, 2, "the 304 restarted the 30 minutes")
            XCTAssertTrue(heads.isEmpty)
        }
    }

    // MARK: - Behavior 23 and E2

    func testA403Or404RemovesEveryCopyOfTheBlobAndThrows() async throws {
        for target in Self.both {
            for status in [403, 404] {
                P.reset()
                P.respond { _ in .ok(Data("v1".utf8), etag: "\"e1\"") }
                let online = LockedBox(true)
                let manager = manager(online: online)
                _ = try await read(manager, target, "B1")
                _ = try await read(manager, target, "B1", disposition: .attachment)
                await manager.backdateLocalCopies(by: Self.stale)
                P.respond { _ in .refusal(status) }
                let error = await T.thrown { _ = try await self.read(manager, target, "B1") }
                XCTAssertEqual(T.status(error), status, "\(target.family) \(status)")
                let inline = await copy(manager, target, "B1")
                let attachment = await copy(manager, target, "B1", .attachment)
                XCTAssertNil(inline)
                XCTAssertNil(attachment, "the attachment variant goes too (E2)")
                online.value = false
                let offline = await T.thrown { _ = try await self.read(manager, target, "B1", disposition: .attachment) }
                XCTAssertEqual(T.code(offline), .offline)
            }
        }
    }

    // MARK: - Behavior 24

    func testA200ReplacesTheCopyUnderItsNewTag() async throws {
        for target in Self.both {
            P.reset()
            P.respond { _ in .ok(Data("v1".utf8), etag: "\"e1\"") }
            let manager = manager()
            _ = try await read(manager, target, "B1")
            await manager.backdateLocalCopies(by: Self.stale)
            P.respond { _ in .ok(Data("v2".utf8), etag: "\"e2\"") }
            let replaced = try await read(manager, target, "B1")
            XCTAssertEqual(replaced, Data("v2".utf8))
            let kept = await copy(manager, target, "B1")
            XCTAssertEqual(kept?.data, Data("v2".utf8))
            XCTAssertEqual(kept?.etag, "\"e2\"")
            _ = try await read(manager, target, "B1")
            XCTAssertEqual(gets.count, 2, "the new copy is fresh")
        }
    }

    // MARK: - Behavior 25

    func testAStaleCopyIsServedOfflineAndItsAgeIsKept() async throws {
        for target in Self.both {
            P.reset()
            P.respond { _ in .ok(Data("v1".utf8), etag: "\"e1\"") }
            let online = LockedBox(true)
            let manager = manager(online: online)
            _ = try await read(manager, target, "B1")
            await manager.backdateLocalCopies(by: Self.stale)
            online.value = false
            let offline = try await read(manager, target, "B1")
            XCTAssertEqual(offline, Data("v1".utf8))
            XCTAssertEqual(gets.count, 1, "nothing sent offline")
            online.value = true
            P.respond { _ in .notModified }
            _ = try await read(manager, target, "B1")
            XCTAssertEqual(gets.count, 2, "back online it is revalidated: the age was not restarted")
        }
    }

    // MARK: - Behavior 26

    func testARevalidationThatCannotDecideServesTheCopyAndKeepsItsAge() async throws {
        for target in Self.both {
            for answer in [P.Answer.networkError, .refusal(401), .refusal(429), .refusal(500)] {
                P.reset()
                P.respond { _ in .ok(Data("v1".utf8), etag: "\"e1\"") }
                let manager = manager()
                _ = try await read(manager, target, "B1")
                await manager.backdateLocalCopies(by: Self.stale)
                P.respond { _ in answer }
                let served = try await read(manager, target, "B1")
                XCTAssertEqual(served, Data("v1".utf8), "\(target.family) \(answer.status)")
                let kept = await copy(manager, target, "B1")
                XCTAssertEqual(kept?.data, Data("v1".utf8))
                _ = try await read(manager, target, "B1")
                XCTAssertEqual(gets.count, 3, "\(answer.status): the next read revalidates again")
            }
        }
    }

    // MARK: - Behavior 27, E10 and E12

    func testAnUploadsCopyRevalidatesWithTheTagOfItsOwnAnswerOrWithAPlainGet() async throws {
        // A bucket answer with a tag: the conditional GET.
        let tagged = T.transport()
        let manager = manager(transport: tagged)
        let withTag = try await upload(manager, Self.bucket, Data("mine".utf8), transport: tagged)
        let taggedCopy = await copy(manager, Self.bucket, withTag.blobId)
        XCTAssertEqual(taggedCopy?.etag, T.uploadEtag)
        await manager.backdateLocalCopies(by: Self.stale)
        P.respond { _ in .notModified }
        _ = try await read(manager, Self.bucket, withTag.blobId)
        XCTAssertEqual(gets.last?.ifNoneMatch, T.uploadEtag)

        // No tag in the answer (a db3 upload; a bucket repeat answered `etag: null`, E12): a plain GET.
        let untagged = T.transport(put: { T.putAnswer($0, status: 200, etag: nil, bytesTransferred: 0) })
        for target in Self.both {
            for refusal in [nil, 403, 404] as [Int?] {
                P.reset()
                let manager = self.manager(transport: untagged)
                let uploaded = try await upload(manager, target, Data("mine".utf8), transport: untagged)
                let kept = await copy(manager, target, uploaded.blobId)
                XCTAssertNotNil(kept)
                XCTAssertNil(kept?.etag, "\(target.family): no tag of its own")
                await manager.backdateLocalCopies(by: Self.stale)
                if let refusal {
                    P.respond { _ in .refusal(refusal) }
                    let error = await T.thrown { _ = try await self.read(manager, target, uploaded.blobId) }
                    XCTAssertEqual(T.status(error), refusal)
                    let gone = await copy(manager, target, uploaded.blobId)
                    XCTAssertNil(gone)
                } else {
                    P.respond { _ in .ok(Data("server".utf8), etag: "\"server\"") }
                    let replaced = try await read(manager, target, uploaded.blobId)
                    XCTAssertEqual(replaced, Data("server".utf8))
                    let now = await copy(manager, target, uploaded.blobId)
                    XCTAssertEqual(now?.etag, "\"server\"")
                    _ = try await read(manager, target, uploaded.blobId)
                    XCTAssertEqual(gets.count, 1, "the 200 restarted the 30 minutes")
                }
                XCTAssertNil(gets.first?.ifNoneMatch, "a plain GET")
                XCTAssertTrue(heads.isEmpty, "never a HEAD")
            }
        }
    }

    func testADownloadWithNoTagIsRevalidatedByAPlainGet() async throws {
        for target in Self.both {
            P.reset()
            P.respond { _ in .ok(Data("v1".utf8)) }
            let manager = manager()
            _ = try await read(manager, target, "B1")
            let kept = await copy(manager, target, "B1")
            XCTAssertNil(kept?.etag)
            await manager.backdateLocalCopies(by: Self.stale)
            _ = try await read(manager, target, "B1")
            XCTAssertEqual(gets.count, 2)
            XCTAssertNil(gets.last?.ifNoneMatch)
            XCTAssertTrue(heads.isEmpty)
        }
    }

    // MARK: - Behavior 28

    func testACopyWhoseUploadIsQueuedOrInFlightIsLeftAlone() async throws {
        for target in Self.both {
            P.reset()
            P.respond { _ in .refusal(404) }
            let online = LockedBox(false)
            let transport = T.transport()
            let manager = manager(online: online, transport: transport)
            let queued = try await upload(manager, target, Data("queued".utf8), transport: transport)
            _ = await manager.pauseUpload(queued.blobId, documentId: target.container, family: target.family)
            online.value = true
            await manager.backdateLocalCopies(by: Self.stale)
            let served = try await read(manager, target, queued.blobId)
            XCTAssertEqual(served, Data("queued".utf8))
            XCTAssertTrue(P.requests.isEmpty, "\(target.family): a queued upload's copy is not revalidated")
            let kept = await copy(manager, target, queued.blobId)
            XCTAssertNotNil(kept)
        }

        // In flight: the first PUT is held.
        P.reset()
        P.respond { _ in .refusal(404) }
        let release = LockedBox<CheckedContinuation<Void, Never>?>(nil)
        let transport = RecordingTransport { call in
            if call.method == .put {
                await withCheckedContinuation { release.value = $0 }
                return T.putAnswer(call)
            }
            return T.json([:])
        }
        let manager = manager(transport: transport)
        let blobs = T.blobs(transport, manager)
        let blobId = ULID.generate()
        let uploading = Task { try await blobs.upload(data: Data("in flight".utf8), options: BucketBlobUploadOptions(blobId: blobId)) }
        try await eventually(timeout: 5, description: "the PUT is in flight") { release.value != nil }
        await manager.backdateLocalCopies(by: Self.stale)
        let served = try await blobs.read(blobId: blobId)
        XCTAssertEqual(served, Data("in flight".utf8))
        XCTAssertTrue(P.requests.isEmpty)
        release.value?.resume()
        _ = try await uploading.value
    }

    // MARK: - Behavior 30 and E8

    func testDroppingADb3sCopiesLeavesOtherDb3sBucketsAndQueuedUploads() async throws {
        let online = LockedBox(true)
        let transport = T.transport()
        let manager = manager(online: online, transport: transport)
        P.respond { _ in .ok(Data("v".utf8), etag: "\"e\"") }
        _ = try await read(manager, Self.db3, "IN-D1")
        _ = try await read(manager, Target(family: .db3, container: "D2"), "IN-D2")
        _ = try await read(manager, Target(family: .bucket, container: "D1"), "IN-BUCKET")
        online.value = false
        let queued = try await upload(manager, Self.db3, Data("queued".utf8), transport: transport)
        await manager.dropLocalCopies(db3Id: "D1")
        let gone = await copy(manager, Self.db3, "IN-D1")
        let other = await copy(manager, Target(family: .db3, container: "D2"), "IN-D2")
        let bucket = await copy(manager, Target(family: .bucket, container: "D1"), "IN-BUCKET")
        let pending = await copy(manager, Self.db3, queued.blobId)
        XCTAssertNil(gone)
        XCTAssertNotNil(other)
        XCTAssertNotNil(bucket)
        XCTAssertNotNil(pending, "a still-queued upload's copy remains")
        // E8: again, and for a db3 with nothing cached.
        await manager.dropLocalCopies(db3Id: "D1")
        await manager.dropLocalCopies(db3Id: "NOTHING")
        let still = await copy(manager, Target(family: .db3, container: "D2"), "IN-D2")
        XCTAssertNotNil(still)
    }

    @available(*, deprecated)
    func testTheClientsLifecycleEmitDropsTheDb3sCopiesForEveryReason() async throws {
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: "http://127.0.0.1:9", wsUrl: "ws://127.0.0.1:1", appId: "app1", token: BlobUploadPersistence.token("u-a"),
            offline: false, logLevel: .none, storageConfig: .memory, autoNetwork: false
        ))
        defer { Task { await client.destroy() } }
        _ = await client.waitForStorageReady()
        let manager = client.blobManager
        let deps = client.makeDb3LifecycleDeps()
        client.setNetworkMode(.offline)
        let queued = try await manager.uploadFromSource(
            documentId: "D1", source: Data("queued".utf8), options: BlobUploadSourceOptions(), family: .db3
        )
        let events: [any JsBaoEventPayload] = [
            Db3GoneEvent(id: "D1", reason: .permission), Db3GoneEvent(id: "D1", reason: .clientOutdated),
            Db3GoneEvent(id: "D1", reason: .syncOff), Db3GoneEvent(id: "D1", reason: .deleted),
            Db3EvictedEvent(id: "D1", reason: .explicit), Db3EvictedEvent(id: "D1", reason: .retention),
        ]
        for event in events {
            await manager.storeLocalCopyForTest(family: .db3, documentId: "D1", blobId: "B1", data: Data("x".utf8))
            await manager.storeLocalCopyForTest(family: .db3, documentId: "D2", blobId: "B2", data: Data("y".utf8))
            await manager.storeLocalCopyForTest(family: .bucket, documentId: "D1", blobId: "B3", data: Data("z".utf8))
            deps.emit(event)
            try await eventually(timeout: 5, description: "\(event) drops D1's copies") {
                await manager.localCopy(family: .db3, documentId: "D1", blobId: "B1", disposition: .inline) == nil
            }
            let other = await manager.localCopy(family: .db3, documentId: "D2", blobId: "B2", disposition: .inline)
            let bucket = await manager.localCopy(family: .bucket, documentId: "D1", blobId: "B3", disposition: .inline)
            let pending = await manager.localCopy(family: .db3, documentId: "D1", blobId: queued.blobId, disposition: .inline)
            XCTAssertNotNil(other, "\(event)")
            XCTAssertNotNil(bucket, "\(event)")
            XCTAssertNotNil(pending, "\(event)")
        }
    }

    // MARK: - E1

    func testAForcedReadSendsAPlainGetAndReplaces() async throws {
        for target in Self.both {
            for stale in [false, true] {
                P.reset()
                P.respond { _ in .ok(Data("v1".utf8), etag: "\"e1\"") }
                let manager = manager()
                _ = try await read(manager, target, "B1")
                if stale { await manager.backdateLocalCopies(by: Self.stale) }
                P.respond { _ in .ok(Data("v2".utf8), etag: "\"e2\"") }
                let forced = try await read(manager, target, "B1", force: true)
                XCTAssertEqual(forced, Data("v2".utf8))
                XCTAssertNil(gets.last?.ifNoneMatch, "a plain GET")
                let kept = await copy(manager, target, "B1")
                XCTAssertEqual(kept?.etag, "\"e2\"")
                _ = try await read(manager, target, "B1")
                XCTAssertEqual(gets.count, 2, "the 30 minutes restarted")
            }
        }
    }

    // MARK: - E13

    func testA304ForAReplacedCopyChangesNothing() async throws {
        for target in Self.both {
            P.reset()
            P.respond { _ in .ok(Data("v1".utf8), etag: "\"e1\"") }
            let manager = manager()
            _ = try await read(manager, target, "B1")
            await manager.backdateLocalCopies(by: Self.stale)
            let gate = P.hold { $0.ifNoneMatch == "\"e1\"" }
            let revalidating = Task {
                try await manager.read(family: target.family, documentId: target.container, blobId: "B1")
            }
            try await gate.waitUntilHeld()
            P.respond { _ in .ok(Data("v2".utf8), etag: "\"e2\"") }
            _ = try await read(manager, target, "B1", force: true)
            gate.release(.notModified)
            let answered = try await revalidating.value
            XCTAssertEqual(answered, Data("v1".utf8), "the caller gets the copy it asked about")
            let kept = await copy(manager, target, "B1")
            XCTAssertEqual(kept?.etag, "\"e2\"", "\(target.family): the new entry is unchanged")
            XCTAssertEqual(kept?.data, Data("v2".utf8))
        }
    }

    // MARK: - No session token (one rule with the JS client)

    /// A bucket answers a request with no token 403, which would read as a
    /// revoke and remove the copy. With no token held, a stale copy is served
    /// with no request and kept, and its age is kept too.
    func testAStaleCopyIsServedWithNoRequestWhileNoTokenIsHeld() async throws {
        for target in Self.both {
            P.reset()
            P.respond { _ in .ok(Data("v1".utf8), etag: "\"e1\"") }
            let identity = LockedBox(T.identity("u-a"))
            let manager = manager(identity: identity)
            _ = try await read(manager, target, "B1")
            await manager.backdateLocalCopies(by: Self.stale)
            identity.value = UploadIdentity(token: nil, userId: "u-a", epoch: 0)
            P.respond { _ in .refusal(403) }
            let served = try await read(manager, target, "B1")
            XCTAssertEqual(served, Data("v1".utf8), "\(target.family)")
            XCTAssertEqual(gets.count, 1, "\(target.family): no revalidation without a token")
            let kept = await copy(manager, target, "B1")
            XCTAssertEqual(kept?.data, Data("v1".utf8), "\(target.family): the copy stays")

            identity.value = T.identity("u-a")
            P.respond { _ in .notModified }
            _ = try await read(manager, target, "B1")
            XCTAssertEqual(gets.count, 2, "\(target.family): with a token again it is revalidated, its age kept")
            XCTAssertEqual(gets.last?.ifNoneMatch, "\"e1\"")
        }
    }
}

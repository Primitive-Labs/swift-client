import XCTest
@testable import JsBaoClient

/// #6247 (intent row R4b) — a db3 or bucket read or prefetch belongs to the
/// identity that started it. Once the signed-in user has changed, a read
/// sends nothing and throws `BLOB_READ_IDENTITY_CHANGED` (the JS client's
/// code), and a running prefetch stops: none of its remaining blobs is
/// requested. A download already sent before the change returns its bytes
/// and keeps nothing (behavior 45).
final class BlobReadIdentityHermeticTests: XCTestCase {
    private typealias T = BucketBlobTest
    private typealias P = BlobGateURLProtocol
    private static let families: [(BlobRouteFamily, String)] = [(.db3, "D1"), (.bucket, "bkt")]

    override func setUp() {
        super.setUp()
        P.reset()
        P.respond { _ in .ok(Data("bytes".utf8), etag: "\"e\"") }
    }

    private func code(_ error: (any Error)?) -> String? {
        (error as? JsBaoError)?.code.rawValue
    }

    private func copy(_ manager: BlobManager, _ family: BlobRouteFamily, _ container: String, _ blobId: String) async -> LocalBlobCopy? {
        await manager.localCopy(family: family, documentId: container, blobId: blobId, disposition: .inline)
    }

    func testAReadWhoseUserChangesBeforeItsRequestLeavesSendsNothingAndThrows() async throws {
        for (family, container) in Self.families {
            P.reset()
            P.respond { _ in .ok(Data("bytes".utf8), etag: "\"e\"") }
            let identity = LockedBox(T.identity("u-a", epoch: 1))
            let signedInB = LockedBox(false)
            // User B finishes signing in while A's request is being built:
            // the token in force from then on is B's.
            let manager = T.manager(
                T.transport(), identity: identity,
                token: {
                    if !signedInB.value {
                        signedInB.value = true
                        identity.value = T.identity("u-b", epoch: 2)
                    }
                    return identity.value.token
                },
                session: makeBlobGateSession()
            )
            let error = await T.thrown { _ = try await manager.read(family: family, documentId: container, blobId: "B1") }
            XCTAssertEqual(code(error), "BLOB_READ_IDENTITY_CHANGED", "\(family): \(String(describing: error))")
            XCTAssertEqual((error as? JsBaoError)?.details?["blobId"], .string("B1"), "\(family)")
            XCTAssertTrue(P.requests.isEmpty, "\(family): nothing sent, with either user's token: \(P.requests.map(\.headers))")
            let kept = await copy(manager, family, container, "B1")
            XCTAssertNil(kept, "\(family): nothing kept")

            // B's own read is B's: sent with B's token.
            let bytes = try await manager.read(family: family, documentId: container, blobId: "B1")
            XCTAssertEqual(bytes, Data("bytes".utf8))
            XCTAssertEqual(P.requests.map { $0.headers["Authorization"] }, ["Bearer token-u-b"], "\(family)")
        }
    }

    func testAReadWhoseUserChangesRightAfterItIsCalledSendsNothingAndThrows() async throws {
        for (family, container) in Self.families {
            P.reset()
            P.respond { _ in .ok(Data("bytes".utf8), etag: "\"e\"") }
            let identity = LockedBox(T.identity("u-a", epoch: 1))
            let reads = LockedBox(0)
            // The first look at the signed-in user is A's; B is signed in
            // immediately after.
            let manager = T.manager(
                T.transport(), identity: identity, session: makeBlobGateSession(),
                currentIdentity: {
                    identity.withValue { current in
                        let seen = current
                        reads.withValue { $0 += 1 }
                        if reads.value == 1 { current = T.identity("u-b", epoch: 2) }
                        return seen
                    }
                }
            )
            let error = await T.thrown { _ = try await manager.read(family: family, documentId: container, blobId: "B1") }
            XCTAssertEqual(code(error), "BLOB_READ_IDENTITY_CHANGED", "\(family): \(String(describing: error))")
            XCTAssertTrue(P.requests.isEmpty, "\(family): nothing sent: \(P.requests.map(\.headers))")
            let kept = await copy(manager, family, container, "B1")
            XCTAssertNil(kept, "\(family): nothing kept")
        }
    }

    func testAPrefetchStopsOnceTheUserChanges() async throws {
        for (family, container) in Self.families {
            P.reset()
            P.respond { _ in .ok(Data("bytes".utf8), etag: "\"e\"") }
            let identity = LockedBox(T.identity("u-a", epoch: 1))
            let manager = T.manager(T.transport(), identity: identity, session: makeBlobGateSession())
            let gate = P.hold { $0.url.contains("/blobs/B1/") }
            let prefetching = Task {
                await manager.prefetch(family: family, documentId: container, blobIds: ["B1", "B2", "B3"], concurrency: 1)
            }
            try await gate.waitUntilHeld()
            identity.value = T.identity("u-b", epoch: 2)
            await manager.syncIdentity()
            gate.release(.ok(Data("A's bytes".utf8), etag: "\"e\""))
            await prefetching.value

            XCTAssertEqual(P.requests.count, 1, "\(family): only the download sent before the change: \(P.requests.map(\.url))")
            XCTAssertEqual(P.requests.first?.headers["Authorization"], "Bearer token-u-a", "\(family)")
            for blobId in ["B1", "B2", "B3"] {
                let kept = await copy(manager, family, container, blobId)
                XCTAssertNil(kept, "\(family) \(blobId): nothing kept")
            }
        }
    }
}

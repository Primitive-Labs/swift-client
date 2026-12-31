import Foundation
import XCTest
@testable import JsBaoClient

/// Wire-shape tests for the API-parity pass that filled in the
/// gaps catalogued in the (since-retired) parity docs — see PR #790.
///
/// Each test instantiates a sub-API with a stub `Transport` that records
/// the `(method, path, body)` triple, then invokes the public method
/// under test and asserts the HTTP shape matches the js-bao
/// counterpart's wire format.
///
/// These don't hit the network — they verify that every new method
/// (a) compiles, (b) routes to the right endpoint with the right HTTP
/// verb, and (c) shapes the body to match the JS client. Integration
/// tests that actually hit the dev server are covered by the existing
/// suites and don't need duplication here.
///
/// Reference: `src/client/api/{invitationsApi,blobBucketsApi,
/// cronTriggersApi,databaseTypeConfigsApi,
/// usersApi,databasesApi,documentsApi}.ts`.
final class ApiParityTests: XCTestCase {

    // MARK: - Recorder

    /// Captures the most recent HTTP request the stub transport was
    /// asked to make. `body` is nil for GET/DELETE and the decoded JSON
    /// graph for requests that carry one. Raw uploads aren't wired here —
    /// those paths are exercised at the integration level.
    ///
    /// The sub-APIs take a `Transport` (which speaks bytes), while these
    /// assertions are written against the `JSONSerialization` graph, so the
    /// recorder converts in both directions: it decodes the recorded request
    /// body and encodes `response` on each call.
    final class CallRecorder: Transport, @unchecked Sendable {
        private let lock = NSLock()
        private var lastMethod: HTTPMethod?
        private var lastPath: String?
        private var lastBody: Data?
        private var cannedResponse: Any = [String: Any]()

        var method: String? { lock.withLock { lastMethod?.rawValue } }
        var path: String? { lock.withLock { lastPath } }
        var body: Any? {
            guard let data = lock.withLock({ lastBody }) else { return nil }
            return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        }

        /// Optional canned response. Defaults to an empty JSON object so
        /// methods whose result type tolerates missing fields don't crash.
        var response: Any {
            get { lock.withLock { cannedResponse } }
            set { lock.withLock { cannedResponse = newValue } }
        }

        func execute(
            method: HTTPMethod,
            path: String,
            body: Data?,
            options: RequestOptions?
        ) async throws -> TransportResponse {
            lock.withLock {
                lastMethod = method
                lastPath = path
                lastBody = body
            }
            let data = try JSONSerialization.data(
                withJSONObject: response, options: [.fragmentsAllowed]
            )
            return TransportResponse(
                status: 200,
                headers: ["Content-Type": "application/json"],
                body: data
            )
        }
    }

    /// A fully-populated `DocumentAccessRequest` wire payload — used as the
    /// nested `request` in access-request responses so a strict decode of
    /// `DocumentAccessRequestResponse` / `AccessRequestResult` succeeds.
    static func accessRequestJSON() -> [String: Any] {
        [
            "requestId": "r1", "documentId": "d1", "requesterId": "u1",
            "status": "pending", "requestedPermission": "read-write",
            "createdAt": "2024-01-01T00:00:00Z",
        ]
    }

    // MARK: - DatabaseTypeConfigsAPI

    @available(*, deprecated)
    func test_databaseTypeConfigs_routes() async throws {
        let r = CallRecorder()
        let api = DatabaseTypeConfigsAPI(transport: r)
        let configJSON: [String: Any] = [
            "appId": "app1", "databaseType": "userDB",
            "createdAt": "2024-01-01T00:00:00Z", "modifiedAt": "2024-01-01T00:00:00Z",
            "createdBy": "u1",
        ]

        r.response = [[String: Any]]()
        _ = try await api.list()
        XCTAssertEqual(r.path, "/databases/types")

        r.response = configJSON
        _ = try await api.get(databaseType: "userDB")
        XCTAssertEqual(r.path, "/databases/types/userDB")

        _ = try await api.create(params: CreateDatabaseTypeConfigParams(databaseType: "x"))
        XCTAssertEqual(r.method, "POST")

        _ = try await api.update(databaseType: "x", params: UpdateDatabaseTypeConfigParams())
        XCTAssertEqual(r.method, "PATCH")
        XCTAssertEqual(r.path, "/databases/types/x")

        r.response = ["success": true]
        _ = try await api.delete(databaseType: "x")
        XCTAssertEqual(r.method, "DELETE")
    }

    // MARK: - InvitationsAPI

    func test_invitations_quota_GET() async throws {
        let r = CallRecorder()
        let api = InvitationsAPI(transport: r)
        r.response = ["used": 1, "limit": 10, "remaining": 9, "unlimited": false]
        _ = try await api.quota()
        XCTAssertEqual(r.method, "GET")
        XCTAssertEqual(r.path, "/invitations/quota")
    }

    func test_invitations_create_POSTsParams() async throws {
        let r = CallRecorder()
        let api = InvitationsAPI(transport: r)
        r.response = [
            "invitationId": "inv1", "email": "alice@example.com", "role": "member",
            "invitedBy": "owner", "invitedAt": "2024-01-01T00:00:00Z", "accepted": false,
        ]
        _ = try await api.create(params: CreateInvitationParams(email: "alice@example.com", role: "member"))
        XCTAssertEqual(r.method, "POST")
        XCTAssertEqual(r.path, "/invitations")
        let body = r.body as? [String: Any]
        XCTAssertEqual(body?["email"] as? String, "alice@example.com")
    }

    func test_invitations_list_buildsCursorQS() async throws {
        let r = CallRecorder()
        let api = InvitationsAPI(transport: r)
        // Foundation's `.urlQueryAllowed` doesn't encode `=` (it's a
        // valid sub-delim inside query values, just not as a separator).
        // We assert the actual encoded form rather than the "looks safer"
        // form to pin what Swift will send on the wire.
        _ = try await api.list(limit: 25, cursor: "abc def")
        XCTAssertEqual(r.method, "GET")
        XCTAssertEqual(r.path, "/invitations?limit=25&cursor=abc%20def")
    }

    func test_invitations_accept_POSTsToken() async throws {
        let r = CallRecorder()
        let api = InvitationsAPI(transport: r)
        r.response = [
            "status": "accepted", "invitationId": "inv1",
            "grantsResolved": ["groups": 0, "documents": 0],
        ]
        _ = try await api.accept(inviteToken: "tok-1")
        XCTAssertEqual(r.path, "/invitations/accept")
        let body = r.body as? [String: Any]
        XCTAssertEqual(body?["inviteToken"] as? String, "tok-1")
    }

    @available(*, deprecated)
    func test_invitations_listDeferredGrants_path() async throws {
        let r = CallRecorder()
        let api = InvitationsAPI(transport: r)

        _ = try await api.listDeferredGrants(type: .document, email: nil, limit: nil)
        XCTAssertEqual(r.path, "/deferred-grants?type=document")

        _ = try await api.listDeferredGrants(type: nil, email: nil, limit: nil)
        XCTAssertEqual(r.path, "/deferred-grants")
    }

    @available(*, deprecated)
    func test_invitations_revokeDeferredGrant_DELETE_withType() async throws {
        let r = CallRecorder()
        let api = InvitationsAPI(transport: r)
        r.response = ["status": "revoked", "deferredId": "abc"]
        _ = try await api.revokeDeferredGrant(deferredId: "abc", type: .group)
        XCTAssertEqual(r.method, "DELETE")
        XCTAssertEqual(r.path, "/deferred-grants/abc?type=group")
    }

    // MARK: - BlobBucketsAPI (JSON paths only — raw upload/download
    // require the raw closure which is tested at the integration level)

    @available(*, deprecated)
    func test_blobBuckets_createBucket_POST() async throws {
        let r = CallRecorder()
        let api = BlobBucketsAPI(transport: r)
        r.response = [
            "bucketId": "b1", "appId": "app1", "bucketKey": "k",
            "name": "n", "ttlTier": "permanent", "preset": "personal-uploads",
            "createdBy": "u1", "createdAt": "2024-01-01T00:00:00Z",
            "modifiedAt": "2024-01-01T00:00:00Z",
        ]
        let bucket = try await api.createBucket(params: CreateBlobBucketParams(
            bucketKey: "k", name: "n",
            ttlTier: .permanent, preset: .personalUploads
        ))
        XCTAssertEqual(r.method, "POST")
        XCTAssertEqual(r.path, "/blob-buckets")
        XCTAssertEqual(bucket.preset, .personalUploads)
        let body = r.body as? [String: Any]
        XCTAssertEqual(body?["preset"] as? String, "personal-uploads")
        XCTAssertNil(body?["accessPolicy"])
    }

    @available(*, deprecated)
    func test_blobBuckets_listBuckets_unwrapsItems() async throws {
        let r = CallRecorder()
        let api = BlobBucketsAPI(transport: r)
        func bucketJSON(_ id: String) -> [String: Any] {
            [
                "bucketId": id, "appId": "app1", "bucketKey": "k-\(id)",
                "name": "n", "ttlTier": "permanent", "preset": "authenticated",
                "createdBy": "u1", "createdAt": "2024-01-01T00:00:00Z",
                "modifiedAt": "2024-01-01T00:00:00Z",
            ]
        }
        r.response = ["items": [bucketJSON("b1"), bucketJSON("b2")]]
        let buckets = try await api.listBuckets()
        XCTAssertEqual(buckets.count, 2)
        XCTAssertEqual(buckets.first?.bucketId, "b1")
    }

    @available(*, deprecated)
    func test_blobBuckets_updateBucket_PATCH() async throws {
        let r = CallRecorder()
        let api = BlobBucketsAPI(transport: r)
        r.response = [
            "bucketId": "b1", "appId": "app1", "bucketKey": "k",
            "name": "Renamed", "description": NSNull(), "ttlTier": "permanent",
            "preset": "admin-only",
            "createdBy": "u1", "createdAt": "2024-01-01T00:00:00Z",
            "modifiedAt": "2024-01-02T00:00:00Z",
        ]
        let bucket = try await api.updateBucket(
            bucketIdOrKey: "k",
            params: UpdateBlobBucketParams(
                preset: .adminOnly,
                name: "Renamed",
                description: .clear
            )
        )
        XCTAssertEqual(r.method, "PATCH")
        XCTAssertEqual(r.path, "/blob-buckets/k")
        XCTAssertEqual(bucket.preset, .adminOnly)
        let body = r.body as? [String: Any]
        XCTAssertEqual(body?["preset"] as? String, "admin-only")
        XCTAssertEqual(body?["name"] as? String, "Renamed")
        // #6243 — a bucket takes no rule set: the body never carries one.
        XCTAssertNil(body?["ruleSetId"])
        XCTAssertTrue(body?["description"] is NSNull)
    }

    // #6254 — the flat bucket blob calls are gone; these paths are the bucket
    // object's (`blobs(_:)`), built over the same recording transport.

    func test_blobBuckets_list_buildsQS() async throws {
        let r = CallRecorder()
        let blobs = BlobBucketsAPI(transport: r).blobs("k")
        _ = try await blobs.list(limit: 10, cursor: "c")
        XCTAssertEqual(r.method, "GET")
        XCTAssertEqual(r.path, "/blob-buckets/k/blobs?limit=10&cursor=c")
    }

    func test_blobBuckets_get_path() async throws {
        let r = CallRecorder()
        let blobs = BlobBucketsAPI(transport: r).blobs("k")
        r.response = [
            "blobId": "b1", "bucketId": "k", "numBytes": 12, "tags": [String](),
        ]
        _ = try await blobs.get(blobId: "b1")
        // #6244 — the metadata is the bare blob path, as a db3 blob's is.
        XCTAssertEqual(r.method, "GET")
        XCTAssertEqual(r.path, "/blob-buckets/k/blobs/b1")
    }

    func test_blobBuckets_delete_DELETE() async throws {
        let r = CallRecorder()
        let blobs = BlobBucketsAPI(transport: r).blobs("k")
        r.response = ["deleted": true]
        let result = try await blobs.delete(blobId: "b1")
        XCTAssertEqual(r.method, "DELETE")
        XCTAssertEqual(r.path, "/blob-buckets/k/blobs/b1")
        XCTAssertTrue(result.deleted)
    }

    // Batch delete (#1494 / parity with #1455). POSTs to `.../blobs/delete`
    // with `{ blobIds }`, decodes `{ deleted, blobIds, bucketId }`.
    func test_blobBuckets_deleteBatch_POST() async throws {
        let r = CallRecorder()
        let blobs = BlobBucketsAPI(transport: r).blobs("k")
        r.response = [
            "deleted": 3,
            "blobIds": ["b1", "b2", "b3"],
            "bucketId": "k",
        ]
        let result = try await blobs.deleteBatch(blobIds: ["b1", "b2", "b3"])
        XCTAssertEqual(r.method, "POST")
        XCTAssertEqual(r.path, "/blob-buckets/k/blobs/delete")
        // Body carries the ids under `blobIds`, in order.
        let body = r.body as? [String: Any]
        XCTAssertEqual(body?["blobIds"] as? [String], ["b1", "b2", "b3"])
        // Response decodes into the batch result shape.
        XCTAssertEqual(result.deleted, 3)
        XCTAssertEqual(result.blobIds, ["b1", "b2", "b3"])
        XCTAssertEqual(result.bucketId, "k")
    }

    // The bucket segment is percent-encoded (a space must not leak into the
    // path), matching how the single-blob and other bucket paths escape it.
    func test_blobBuckets_deleteBatch_encodesBucket() async throws {
        let r = CallRecorder()
        let blobs = BlobBucketsAPI(transport: r).blobs("a b")
        r.response = ["deleted": 1, "blobIds": ["b1"], "bucketId": "a b"]
        _ = try await blobs.deleteBatch(blobIds: ["b1"])
        XCTAssertEqual(r.path, "/blob-buckets/a%20b/blobs/delete")
    }

    // Empty array is still a well-formed request (the server treats it as a
    // 200 no-op returning `{ deleted: 0, blobIds: [] }`).
    func test_blobBuckets_deleteBatch_emptyArray() async throws {
        let r = CallRecorder()
        let blobs = BlobBucketsAPI(transport: r).blobs("k")
        r.response = ["deleted": 0, "blobIds": [String](), "bucketId": "k"]
        let result = try await blobs.deleteBatch(blobIds: [])
        XCTAssertEqual(r.method, "POST")
        XCTAssertEqual(r.path, "/blob-buckets/k/blobs/delete")
        let body = r.body as? [String: Any]
        XCTAssertEqual(body?["blobIds"] as? [String], [])
        XCTAssertEqual(result.deleted, 0)
        XCTAssertEqual(result.blobIds, [])
    }

    func test_blobBuckets_signedUrls_POSTwithExpires() async throws {
        let r = CallRecorder()
        let blobs = BlobBucketsAPI(transport: r).blobs("k")
        r.response = [
            "items": [["blobId": "b1", "url": "https://example.com/signed", "token": "tok"]],
            "missing": [String](), "expiresAt": 1735689600, "expiresInSeconds": 60,
        ]
        _ = try await blobs.getSignedUrls(blobIds: ["b1"], expiresInSeconds: 60)
        XCTAssertEqual(r.method, "POST")
        XCTAssertEqual(r.path, "/blob-buckets/k/blobs/signed-urls")
        let body = r.body as? [String: Any]
        XCTAssertEqual(body?["blobIds"] as? [String], ["b1"])
        XCTAssertEqual(body?["expiresInSeconds"] as? Int, 60)
    }

    // MARK: - UsersAPI new methods

    func test_users_getProfiles_POSTsIdsArray() async throws {
        let r = CallRecorder()
        let api = UsersAPI(transport: r)
        r.response = ["profiles": [["userId": "u1", "email": "u1@example.com"]]]
        let profiles = try await api.getProfiles(userIds: ["u1", "u2"])
        XCTAssertEqual(r.method, "POST")
        XCTAssertEqual(r.path, "/users/profiles")
        XCTAssertEqual(profiles.count, 1)
        XCTAssertEqual(profiles.first?.userId, "u1")
    }

    func test_users_getProfiles_emptyArrayThrows() async {
        let r = CallRecorder()
        let api = UsersAPI(transport: r)
        do {
            _ = try await api.getProfiles(userIds: [])
            XCTFail("expected throw on empty array")
        } catch {
            // expected
        }
    }

    func test_users_lookup_buildsQS() async throws {
        let r = CallRecorder()
        let api = UsersAPI(transport: r)
        r.response = ["exists": false]
        _ = try await api.lookup(email: "alice@example.com")
        XCTAssertEqual(r.method, "GET")
        // #2076: `@` is now encoded to `%40` (encodeURIComponent / JS
        // `URLSearchParams` parity). The server decodes it back to the same
        // address; the old `.urlQueryAllowed` charset left `@` literal.
        XCTAssertEqual(r.path, "/users/lookup?email=alice%40example.com")
    }

    // MARK: - DocumentsAPI new methods

    @available(*, deprecated)
    func test_documents_revokeGroupPermission_DELETE() async throws {
        let r = CallRecorder()
        // documentManager isn't needed for the HTTP-only path; pass nil.
        // BlobManager has to be wired but we won't exercise it.
        let api = DocumentsAPI(
            transport: r,
            blobManager: BlobManager(
                logger: createLogger(level: .error, scope: "test"),
                uploadConcurrency: 1
            )
        )
        r.response = ["success": true]
        _ = try await api.revokeGroupPermission(documentId: "d1", groupType: "team", groupId: "g1")
        XCTAssertEqual(r.method, "DELETE")
        XCTAssertEqual(r.path, "/documents/d1/group-permissions/team/g1")
    }

    @available(*, deprecated)
    func test_documents_requestAccess_POSTsParams() async throws {
        let r = CallRecorder()
        let api = DocumentsAPI(
            transport: r,
            blobManager: BlobManager(
                logger: createLogger(level: .error, scope: "test"),
                uploadConcurrency: 1
            )
        )
        r.response = [
            "success": true, "message": "ok",
            "request": Self.accessRequestJSON(),
        ]
        _ = try await api.requestAccess(
            documentId: "d1",
            options: RequestAccessOptions(permission: .readWrite, message: "please")
        )
        XCTAssertEqual(r.method, "POST")
        XCTAssertEqual(r.path, "/documents/d1/access-requests")
    }

    @available(*, deprecated)
    func test_documents_approveAccessRequest_path() async throws {
        let r = CallRecorder()
        let api = DocumentsAPI(
            transport: r,
            blobManager: BlobManager(
                logger: createLogger(level: .error, scope: "test"),
                uploadConcurrency: 1
            )
        )
        r.response = [
            "success": true, "message": "ok",
            "request": Self.accessRequestJSON(),
        ]
        _ = try await api.approveAccessRequest(documentId: "d1", requestId: "r1")
        XCTAssertEqual(r.path, "/documents/d1/access-requests/r1/approve")

        _ = try await api.denyAccessRequest(documentId: "d1", requestId: "r1")
        XCTAssertEqual(r.path, "/documents/d1/access-requests/r1/deny")
    }
}

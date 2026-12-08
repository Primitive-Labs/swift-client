import XCTest
@testable import JsBaoClient

/// #6252 behaviors 16–19 — what `uploadSigned(url:data:contentType:)` decides
/// on the device, with no server. The sender's one network call is replaced
/// by a test-only intercept that records the `URLRequest` and answers it (or,
/// for the transport failure, forwards it to a closed local port).
final class SignedUploadHermeticTests: XCTestCase {
    private var clients: [JsBaoClient] = []

    override func tearDown() async throws {
        Logger.lineForTest = nil
        for client in clients { await client.destroy() }
        clients = []
    }

    private func client(logLevel: LogLevel = .none) -> JsBaoClient {
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: "http://127.0.0.1:1",
            wsUrl: "ws://127.0.0.1:1",
            appId: "signed-upload-hermetic",
            token: makeTestJwt(userId: "user-member"),
            globalAdminAppId: "partition-6252",
            logLevel: logLevel,
            storageConfig: .memory,
            autoNetwork: false
        ))
        clients.append(client)
        return client
    }

    private static func b64url(_ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object)
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func url(_ token: String) -> String { "https://api.example.com/blob-upload/\(token)" }

    private static func token(kind: String?, contentType: String = "text/plain", version: String = "v2") -> String {
        var payload: [String: Any] = ["targetId": "target", "blobId": "01JD6252BLOBXXXXXXXXXXXXXX", "contentType": contentType, "maxBytes": 64]
        if let kind { payload["kind"] = kind }
        return "\(version).\(b64url(payload)).c2lnbmF0dXJl"
    }

    private static let bucketAnswer = Data(#"{"blobId":"01JD6252BLOBXXXXXXXXXXXXXX","bucketId":"b1","tokenId":"t1","filename":"f.txt","contentType":"text/plain","numBytes":5,"createdAt":"2026-12-04T00:00:00.000Z"}"#.utf8)
    private static let db3Answer = Data(#"{"blobId":"01JD6252BLOBXXXXXXXXXXXXXX","tokenId":"t1","filename":"f.txt","contentType":"text/plain","numBytes":5,"createdAt":"2026-12-04T00:00:00.000Z"}"#.utf8)

    /// Answer every request with `status` and `body`, recording it.
    private func answer(_ client: JsBaoClient, status: Int, body: Data) -> LockedBox<[URLRequest]> {
        let sent = LockedBox<[URLRequest]>([])
        let intercept: SignedUploadSender.Intercept = { request, _ in
            sent.withValue { $0.append(request) }
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            return (body, response)
        }
        client.blobBuckets.signedUploads.interceptSendForTest(intercept)
        client.db3.signedUploads.interceptSendForTest(intercept)
        return sent
    }

    private func thrown(_ body: () async throws -> Void) async -> Error? {
        do {
            try await body()
            return nil
        } catch {
            return error
        }
    }

    // MARK: - Behavior 16

    func testTheContentTypeAndKindAreReadFromTheTokenAndAnExplicitTypeWins() async throws {
        let client = client()
        let sent = answer(client, status: 201, body: Self.bucketAnswer)
        let bucketUrl = Self.url(Self.token(kind: "bucket", contentType: "image/png"))
        _ = try await client.blobBuckets.uploadSigned(url: bucketUrl, data: Data("bytes".utf8))
        _ = try await client.blobBuckets.uploadSigned(url: bucketUrl, data: Data("bytes".utf8), contentType: "image/png; q=1")
        XCTAssertEqual(sent.value.map { $0.value(forHTTPHeaderField: "Content-Type") }, ["image/png", "image/png; q=1"])
        XCTAssertEqual(sent.value.first?.httpMethod, "PUT")
        XCTAssertEqual(sent.value.first?.httpBody, Data("bytes".utf8))
        XCTAssertEqual(sent.value.first?.value(forHTTPHeaderField: "X-Global-Admin-App-Id"), "partition-6252")
        XCTAssertNil(sent.value.first?.value(forHTTPHeaderField: "Authorization"))

        // A db3 token (v2 kind db3, or a shipped v1) is refused by the bucket method and sent by the db3 method.
        for token in [Self.token(kind: "db3"), Self.token(kind: nil, version: "v1")] {
            let before = sent.value.count
            let refused = await thrown { _ = try await client.blobBuckets.uploadSigned(url: Self.url(token), data: Data("x".utf8)) }
            XCTAssertEqual((refused as? JsBaoError)?.code, .invalidArgument, token)
            XCTAssertEqual(sent.value.count, before, token)
        }
        _ = answer(client, status: 201, body: Self.db3Answer)
        let db3: Db3SignedUploadResult = try await client.db3.uploadSigned(url: Self.url(Self.token(kind: "db3")), data: Data("x".utf8))
        XCTAssertEqual(db3.numBytes, 5)

        // A token whose payload cannot be read: no Content-Type, and not refused for its kind.
        let unreadable = answer(client, status: 201, body: Self.bucketAnswer)
        _ = try await client.blobBuckets.uploadSigned(url: Self.url("v2.not-a-payload.c2ln"), data: Data("x".utf8))
        XCTAssertEqual(unreadable.value.count, 1)
        XCTAssertNil(unreadable.value.first?.value(forHTTPHeaderField: "Content-Type"))
    }

    // MARK: - Behavior 17

    func testATransportFailureThrowsTheNetworkErrorOnceWithoutTheTokenAndKeepsNothing() async throws {
        let client = client()
        let token = Self.token(kind: "bucket")
        let attempts = LockedBox(0)
        let intercept: SignedUploadSender.Intercept = { request, send in
            attempts.add(1)
            return try await send(request)
        }
        client.blobBuckets.signedUploads.interceptSendForTest(intercept)
        client.db3.signedUploads.interceptSendForTest(intercept)
        let closed = "http://127.0.0.1:9/blob-upload/\(token)"
        let bucketError = await thrown { _ = try await client.blobBuckets.uploadSigned(url: closed, data: Data("lost".utf8)) }
        let networkError = try XCTUnwrap(bucketError as? JsBaoNetworkError, "\(String(describing: bucketError))")
        XCTAssertFalse(networkError.message.contains(token))
        XCTAssertFalse((networkError.errorDescription ?? "").contains(token))
        XCTAssertFalse(String(describing: networkError).contains(token))
        XCTAssertEqual(attempts.value, 1)

        let db3Token = Self.token(kind: "db3")
        let db3Error = await thrown {
            _ = try await client.db3.uploadSigned(url: "http://127.0.0.1:9/blob-upload/\(db3Token)", data: Data("lost".utf8))
        }
        let db3NetworkError = try XCTUnwrap(db3Error as? JsBaoNetworkError, "\(String(describing: db3Error))")
        XCTAssertFalse(String(describing: db3NetworkError).contains(db3Token))
        XCTAssertEqual(attempts.value, 2)

        let bucketQueued = await client.blobBuckets.blobs("target").uploadsAsync()
        XCTAssertTrue(bucketQueued.isEmpty)
        let db3Queued = await client.db3.blobs("target").uploadsAsync()
        XCTAssertTrue(db3Queued.isEmpty)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(attempts.value, 2, "nothing is retried")
    }

    // MARK: - Behavior 18

    func testAStringThatIsNotAnAbsoluteHttpUrlIsRefusedBeforeTheSendStep() async throws {
        let client = client()
        let sent = answer(client, status: 201, body: Self.bucketAnswer)
        for url in ["not a url", "/blob-upload/\(Self.token(kind: "bucket"))", "ftp://example.com/blob-upload/x", "", "file:///blob-upload/x"] {
            let bucket = await thrown { _ = try await client.blobBuckets.uploadSigned(url: url, data: Data("x".utf8)) }
            XCTAssertEqual((bucket as? JsBaoError)?.code, .invalidArgument, url)
            let db3 = await thrown { _ = try await client.db3.uploadSigned(url: url, data: Data("x".utf8)) }
            XCTAssertEqual((db3 as? JsBaoError)?.code, .invalidArgument, url)
        }
        XCTAssertTrue(sent.value.isEmpty)
    }

    // MARK: - Behavior 19

    func testNoLogLineCarriesTheTokenForAnUploadThatSucceedsOrIsRefused() async throws {
        let lines = LockedBox<[String]>([])
        Logger.lineForTest = { _, scope, message in lines.withValue { $0.append("\(scope) \(message)") } }
        let client = client(logLevel: .verbose)
        let token = Self.token(kind: "bucket")
        _ = answer(client, status: 201, body: Self.bucketAnswer)
        _ = try await client.blobBuckets.uploadSigned(url: Self.url(token), data: Data("ok".utf8))
        _ = answer(client, status: 409, body: Data(#"{"error":"used","code":"SIGNED_UPLOAD_ALREADY_USED"}"#.utf8))
        let refused = await thrown { _ = try await client.blobBuckets.uploadSigned(url: Self.url(token), data: Data("again".utf8)) }
        XCTAssertEqual((refused as? HttpError)?.serverCode, "SIGNED_UPLOAD_ALREADY_USED")
        XCTAssertEqual((refused as? HttpError)?.status, 409)
        XCTAssertFalse(String(describing: refused).contains(token))
        XCTAssertEqual(lines.value.filter { $0.contains(token) }, [])
    }
}

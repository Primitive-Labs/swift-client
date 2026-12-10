import XCTest
@testable import JsBaoClient

/// #6253 behavior 30 (hermetic half) — `uploadSigned(url:data:contentType:)`
/// on both namespaces declares the base64 SHA-256 of the bytes it sends in
/// `X-Blob-Sha256`, which the door requires of an upload over 10 MB. The
/// sender's one network call is replaced by a test-only intercept that
/// records the `URLRequest` and answers it.
final class SignedUploadHashHermeticTests: XCTestCase {
    private var clients: [JsBaoClient] = []

    override func tearDown() async throws {
        for client in clients { await client.destroy() }
        clients = []
    }

    private func client() -> JsBaoClient {
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: "http://127.0.0.1:1",
            wsUrl: "ws://127.0.0.1:1",
            appId: "signed-upload-hash-hermetic",
            token: makeTestJwt(userId: "user-member"),
            globalAdminAppId: "partition-6253",
            logLevel: .none,
            storageConfig: .memory,
            autoNetwork: false
        ))
        clients.append(client)
        return client
    }

    private static func url(kind: String) -> String {
        let payload = try! JSONEncoder().encode(["targetId": "target", "blobId": "01JD6253BLOBXXXXXXXXXXXXXX", "contentType": "application/octet-stream", "kind": kind])
        let b64 = payload.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "https://api.example.com/blob-upload/v2.\(b64).c2lnbmF0dXJl"
    }

    private static let bucketAnswer = Data(#"{"blobId":"01JD6253BLOBXXXXXXXXXXXXXX","bucketId":"b1","tokenId":"t1","filename":"f.bin","contentType":"application/octet-stream","numBytes":5,"createdAt":"2026-12-07T00:00:00.000Z"}"#.utf8)
    private static let db3Answer = Data(#"{"blobId":"01JD6253BLOBXXXXXXXXXXXXXX","tokenId":"t1","filename":"f.bin","contentType":"application/octet-stream","numBytes":5,"createdAt":"2026-12-07T00:00:00.000Z"}"#.utf8)

    func testBothNamespacesSendTheSha256OfTheBytesTheySend() async throws {
        let client = client()
        let sent = LockedBox<[URLRequest]>([])
        let intercept: (Data) -> SignedUploadSender.Intercept = { answer in
            { request, _ in
                sent.withValue { $0.append(request) }
                let response = HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
                return (answer, response)
            }
        }
        client.blobBuckets.signedUploads.interceptSendForTest(intercept(Self.bucketAnswer))
        client.db3.signedUploads.interceptSendForTest(intercept(Self.db3Answer))

        let bytes = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        _ = try await client.blobBuckets.uploadSigned(url: Self.url(kind: "bucket"), data: bytes)
        _ = try await client.db3.uploadSigned(url: Self.url(kind: "db3"), data: bytes)

        let requests = sent.withValue { $0 }
        XCTAssertEqual(requests.count, 2)
        for request in requests {
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Blob-Sha256"), hashSHA256Base64(bytes))
            XCTAssertEqual(request.httpBody, bytes)
        }
    }
}

import Foundation
import XCTest
@testable import JsBaoClient

/// What the hermetic bucket blob suites (#6247) share: a transport that
/// answers the bucket routes as the server does, a manager over it, and the
/// bucket object built the way `client.blobBuckets.blobs(_:)` builds it.
enum BucketBlobTest {
    /// The tag an upload's answer carries, quoted as the download's `ETag` is.
    static let uploadEtag = "\"etag-upload\""

    /// The bucket PUT's answer: 201 with the stored metadata, `etag` included
    /// unless `etag` is nil, and `bytesTransferred` the declared size.
    static func putAnswer(_ call: RecordedRequest, status: Int = 201, etag: String? = uploadEtag, bytesTransferred: Int? = nil) -> TransportResponse {
        let headers = call.options?.customHeaders ?? [:]
        let size = Int(headers["X-Blob-Size"] ?? "") ?? (call.body?.count ?? 0)
        let blobId = call.path.split(separator: "/").last.map(String.init) ?? ""
        var answer: [String: Any] = [
            "blobId": blobId, "bucketId": "bucket-id", "filename": headers["X-Blob-Filename"] ?? blobId,
            "contentType": headers["Content-Type"] ?? "application/octet-stream", "numBytes": size,
            "sha256": headers["X-Blob-Sha256"] ?? "", "tags": [String](), "createdBy": NSNull(),
            "createdAt": "2026-11-20T00:00:00.000Z", "bytesTransferred": bytesTransferred ?? size,
        ]
        answer["etag"] = etag ?? NSNull()
        return TransportResponse(
            status: status, headers: ["Content-Type": "application/json"],
            body: try! JSONSerialization.data(withJSONObject: answer)
        )
    }

    /// An error envelope with `status`.
    static func refusal(_ status: Int, code: String = "REFUSED") -> TransportResponse {
        TransportResponse(
            status: status, headers: ["Content-Type": "application/json"],
            body: Data(#"{"error":"refused","code":"\#(code)"}"#.utf8)
        )
    }

    static func json(_ object: Any, status: Int = 200) -> TransportResponse {
        TransportResponse(
            status: status, headers: ["Content-Type": "application/json"],
            body: try! JSONSerialization.data(withJSONObject: object)
        )
    }

    /// A transport answering every bucket PUT with `putAnswer` and anything
    /// else with `{}`.
    static func transport(
        put: @escaping @Sendable (RecordedRequest) -> TransportResponse = { putAnswer($0) }
    ) -> RecordingTransport {
        RecordingTransport { call in
            if call.method == .put { return put(call) }
            return json([:])
        }
    }

    static func identity(_ userId: String?, epoch: UInt64 = 0) -> UploadIdentity {
        UploadIdentity(token: userId.map { "token-\($0)" }, userId: userId, epoch: epoch)
    }

    static func manager(
        _ transport: any Transport,
        online: LockedBox<Bool> = LockedBox(true),
        identity: LockedBox<UploadIdentity>? = nil,
        store: OfflineStore? = nil,
        apiUrl: String? = "https://api.test",
        appId: String? = "app1",
        token: (@Sendable () -> String?)? = nil,
        session: URLSession = NetworkSession.uncached,
        localCopyMaxBytes: Int? = nil,
        emit: (@Sendable (any JsBaoEventPayload) -> Void)? = nil,
        currentIdentity identityOverride: (@Sendable () -> UploadIdentity)? = nil
    ) -> BlobManager {
        var getApiUrl: (@Sendable () -> String)?
        if let apiUrl { getApiUrl = { apiUrl } }
        var getAppId: (@Sendable () -> String)?
        if let appId { getAppId = { appId } }
        var currentIdentity: (@Sendable () -> UploadIdentity)?
        if let identity { currentIdentity = { identity.value } }
        if let identityOverride { currentIdentity = identityOverride }
        var getToken: (@Sendable () -> String?)? = token
        if getToken == nil, let identity { getToken = { identity.value.token } }
        return BlobManager(
            logger: createLogger(level: .error, scope: "test"),
            backoffBaseMs: 20,
            backoffMaxMs: 40,
            transport: transport,
            getApiUrl: getApiUrl,
            getAppId: getAppId,
            getToken: getToken,
            emit: emit,
            currentIdentity: currentIdentity,
            networkingAllowed: { online.value },
            offlineStore: store,
            networkSession: session,
            localCopyMaxBytes: localCopyMaxBytes
        )
    }

    /// `client.blobBuckets.blobs(bucket)` over `manager`.
    static func blobs(_ transport: any Transport, _ manager: BlobManager, _ bucket: String = "bkt") -> BucketBlobContext {
        BlobBucketsAPI(transport: transport, blobManager: manager).blobs(bucket)
    }

    /// The bytes the server holds for a bucket blob, read by one raw
    /// `GET …/download` on `client`'s transport: never a local copy, so a
    /// live test can look at the server beside the object it tests.
    static func serverBytes(_ client: JsBaoClient, bucket: String, blobId: String) async throws -> Data {
        let path = "/blob-buckets/\(URLEncoding.encodeComponent(bucket))/blobs/\(URLEncoding.encodeComponent(blobId))/download"
        let (body, status) = try await client.gatedTransport.requestData(method: .get, path: path)
        guard (200..<300).contains(status) else {
            throw HttpError.fromBytes(status: status, message: "Blob download failed", body: body)
        }
        return body
    }

    /// The bucket PUTs `transport` saw.
    static func puts(_ transport: RecordingTransport) -> [RecordedRequest] {
        transport.calls.filter { $0.method == .put }
    }

    /// The error `body` threw, or nil.
    static func thrown(_ body: () async throws -> Void) async -> (any Error)? {
        do {
            try await body()
            return nil
        } catch {
            return error
        }
    }

    static func code(_ error: (any Error)?) -> JsBaoErrorCode? {
        (error as? JsBaoError)?.code
    }

    static func status(_ error: (any Error)?) -> Int? {
        (error as? HttpError)?.status
    }

    /// Run `body` and answer its value, or nil when it has not returned
    /// within `seconds` (the task is left running).
    static func finishes<T: Sendable>(within seconds: Double, _ body: @escaping @Sendable () async throws -> T) async -> Result<T, any Error>? {
        let box = LockedBox<Result<T, any Error>?>(nil)
        let task = Task {
            do { box.value = .success(try await body()) } catch { box.value = .failure(error) }
        }
        let deadline = Date().addingTimeInterval(seconds)
        while box.value == nil, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        _ = task
        return box.value
    }

    /// A stored bucket upload row as another launch left it.
    static func storedRecord(
        blobId: String, bucket: String = "bkt", data: Data, tags: [String]? = ["kept"], nextAttemptAt: Double = 0
    ) -> PersistedUploadRecord {
        PersistedUploadRecord(
            queueId: blobId, documentId: bucket, blobId: blobId, filename: "stored.txt", contentType: "text/plain",
            sha256Base64: BlobManager.sha256Base64(data), disposition: nil, retainLocal: nil, numBytes: data.count,
            status: "pending", attempts: 1, nextAttemptAt: nextAttemptAt, createdAt: 1, updatedAt: 1,
            lastError: nil, lastErrorCode: nil, destination: .bucket(bucket), tags: tags
        )
    }
}

/// Every blob event a manager emits, kept in order.
final class BucketBlobEventSink: @unchecked Sendable {
    private let box = LockedBox([any JsBaoEventPayload]())

    var emit: @Sendable (any JsBaoEventPayload) -> Void {
        let box = self.box
        return { event in box.withValue { $0.append(event) } }
    }

    func failed(_ blobId: String) -> [BlobUploadFailedEvent] {
        box.value.compactMap { $0 as? BlobUploadFailedEvent }.filter { $0.blobId == blobId }
    }
}

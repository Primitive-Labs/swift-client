import Foundation

// MARK: - BlobBucketsAPI

/// Mirrors the JS `BlobBucketsAPI` — app-level blob storage namespaces
/// with configurable TTL tiers and access presets. Distinct from
/// per-document blobs on `client.document(id).blobs()`, which are tied
/// to a single Y-CRDT document.
///
/// Bucket administration (create, list, get, update, delete) goes through
/// the typed JSON request path. A bucket's blobs are uploaded, read,
/// listed, deleted and shared through the object `blobs(_:)` returns, and
/// `uploadSigned(url:data:contentType:)` sends a file to a signed upload URL.
public final class BlobBucketsAPI: @unchecked Sendable {
    private let transport: any Transport
    private let blobManager: BlobManager
    /// The sender behind `uploadSigned(url:data:contentType:)`.
    let signedUploads: SignedUploadSender

    /// Designated initializer — the typed transport spine. The blob objects
    /// it hands out (`blobs(_:)`) use an upload queue and local copies of
    /// their own; the client's `blobBuckets` shares the client's.
    public init(transport: any Transport) {
        self.transport = transport
        let blobManager = BlobManager(logger: createLogger(level: .error, scope: "blob-buckets"), transport: transport)
        self.blobManager = blobManager
        self.signedUploads = SignedUploadSender(transport: transport, blobManager: blobManager)
    }

    /// Over the client's blob manager, so a bucket's uploads join the
    /// client's one queue and its copies the client's local copies.
    init(transport: any Transport, blobManager: BlobManager) {
        self.transport = transport
        self.blobManager = blobManager
        self.signedUploads = SignedUploadSender(transport: transport, blobManager: blobManager)
    }

    // MARK: - Bucket blob object

    /// A bucket's blobs: upload (queued while offline), list, get, read
    /// (local copy first), prefetch, delete and the upload queue, with the
    /// methods of `client.db3.blobs(_:)`.
    ///
    /// ```swift
    /// let blobs = client.blobBuckets.blobs("avatars")
    /// let uploaded = try await blobs.upload(data: png, options: BucketBlobUploadOptions(contentType: "image/png"))
    /// ```
    /// - Parameter bucketIdOrKey: The bucket's id or key.
    /// - Stability: production
    public func blobs(_ bucketIdOrKey: String) -> BucketBlobContext {
        BucketBlobContext(bucket: bucketIdOrKey, transport: transport, blobManager: blobManager)
    }

    // MARK: - Signed upload

    /// Upload one file to a bucket's signed upload URL, which a server
    /// function minted with `ctx.api.blobBuckets.signedUploadUrl`. The URL is
    /// the only credential: the request carries no `Authorization` header, so
    /// a client with no session uploads the same way a signed-in one does. A
    /// URL accepts one upload, of its media type and size, before it expires,
    /// and stores it under the blob id the mint answered.
    ///
    /// Sent at once and never queued: with networking not allowed it throws
    /// `JsBaoError` `.offline` and sends nothing, so the URL can be used once
    /// the client is online. A db3's upload URL, or a string that is not an
    /// absolute http(s) URL, throws `.invalidArgument` before anything is
    /// sent; send a db3's URL with `client.db3.uploadSigned`. A refusal throws
    /// `HttpError` with the server's status and `serverCode`
    /// (`SIGNED_UPLOAD_ALREADY_USED`, `SIGNED_UPLOAD_EXPIRED`,
    /// `SIGNED_UPLOAD_TYPE_MISMATCH`, …); a request that never reaches the
    /// server throws `JsBaoNetworkError`.
    ///
    /// ```swift
    /// let result = try await client.blobBuckets.uploadSigned(url: minted.url, data: png)
    /// print(result.blobId, result.bucketId)
    /// ```
    /// - Parameters:
    ///   - url: The `url` the mint answered.
    ///   - data: The file's bytes.
    ///   - contentType: The `Content-Type` to send, if not the URL's own.
    /// - Stability: beta
    public func uploadSigned(url: String, data: Data, contentType: String? = nil) async throws -> BucketSignedUploadResult {
        try await signedUploads.upload(url: url, data: data, contentType: contentType, requireBucket: true)
    }

    // MARK: - Bucket CRUD

    /// Create a new blob bucket (console admins only).
    /// - Stability: production
    public func createBucket(params: CreateBlobBucketParams) async throws -> BlobBucketInfo {
        try await transport.request(method: .post, path: "/blob-buckets", body: params)
    }

    /// List all blob buckets for the current app (console admins only).
    /// The server returns `{ items: [...] }`; this method unwraps to the
    /// items array to match the JS surface (which also returns the
    /// list directly).
    /// - Stability: production
    public func listBuckets() async throws -> [BlobBucketInfo] {
        let response: ItemsEnvelope<BlobBucketInfo> = try await transport.request(
            method: .get,
            path: "/blob-buckets"
        )
        return response.items
    }

    /// Get a single bucket by its `bucketId` or `bucketKey`.
    /// - Stability: production
    public func getBucket(bucketIdOrKey: String) async throws -> BlobBucketInfo {
        let escaped = URLEncoding.encodeComponent(bucketIdOrKey)
        return try await transport.request(method: .get, path: "/blob-buckets/\(escaped)")
    }

    /// Update a bucket's preset/rule set or display metadata.
    /// - Stability: production
    public func updateBucket(
        bucketIdOrKey: String,
        params: UpdateBlobBucketParams
    ) async throws -> BlobBucketInfo {
        let escaped = URLEncoding.encodeComponent(bucketIdOrKey)
        return try await transport.request(
            method: .patch,
            path: "/blob-buckets/\(escaped)",
            body: params
        )
    }

    /// Delete a bucket and every blob inside it.
    /// - Stability: production
    public func deleteBucket(bucketIdOrKey: String) async throws -> BlobDeletedResult {
        let escaped = URLEncoding.encodeComponent(bucketIdOrKey)
        return try await transport.request(method: .delete, path: "/blob-buckets/\(escaped)")
    }
}

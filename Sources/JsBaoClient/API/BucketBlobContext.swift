import Foundation

/// A bucket's blobs, as `client.blobBuckets.blobs(_:)`: the same methods as
/// `client.db3.blobs(_:)`, over the bucket's `blob-buckets/:bucket/blobs/*`
/// routes, following the bucket's preset.
///
/// Uploads go through the client's upload queue. While the client is
/// offline, or when the server cannot be reached, `upload` stores the bytes,
/// queues them and answers with `bytesTransferred == 0`; the queue is kept
/// in the client's storage and sent after reconnecting, by this client or
/// the next one over the same storage. A refusal (400, 403, 404, 409, 413)
/// throws and queues nothing.
///
/// `read` serves the local copy first. A copy confirmed less than 30
/// minutes ago is served with no request; an older one is checked with the
/// server when the client is online (a 304 keeps it, a 403 or 404 removes it
/// and the read throws). Offline with no copy, `read` throws `JsBaoError`
/// `.offline`. A copy is served only to the user it was kept under, and a
/// blob over 10 MB is not kept.
///
/// ```swift
/// let blobs = client.blobBuckets.blobs("avatars")
/// let uploaded = try await blobs.upload(
///     data: png, options: BucketBlobUploadOptions(filename: "me.png", contentType: "image/png", tags: ["profile"])
/// )
/// let bytes = try await blobs.read(blobId: uploaded.blobId)
/// ```
///
/// To show a blob in SwiftUI, use `BlobImage` from the `JsBaoClientUI`
/// product. The download URL carries no credentials; an image library
/// (Kingfisher, Nuke) sends `downloadRequest(blobId:disposition:)`, which does.
public final class BucketBlobContext: Sendable {
    /// The bucket, its id or key as given to `blobs(_:)`.
    /// - Stability: production
    public let bucket: String
    private let transport: any Transport
    private let blobManager: BlobManager

    init(bucket: String, transport: any Transport, blobManager: BlobManager) {
        self.bucket = bucket
        self.transport = transport
        self.blobManager = blobManager
    }

    /// The client behind this context, for `BlobImage`'s load identity:
    /// `client.blobBuckets.blobs(_:)` builds a new context per call, but each
    /// holds its client's one blob manager.
    /// - Stability: beta
    @_spi(JsBaoClientUI) public var backingClientIdentity: ObjectIdentifier {
        ObjectIdentifier(blobManager)
    }

    private func path(_ rest: String = "") throws -> String {
        "/blob-buckets/\(try URLEncoding.pathSegment(bucket, name: "bucket"))/blobs\(rest)"
    }

    /// Throw `.invalidArgument` when the bucket or one of `blobIds` is
    /// exactly `.` or `..` (``URLEncoding/pathSegment(_:name:)``), before any
    /// queue, cache or network step: `blob-buckets/<bucket>/blobs/..` would
    /// reach the route that deletes the bucket.
    private func refuseDotSegments(_ blobIds: [String] = []) throws {
        _ = try URLEncoding.pathSegment(bucket, name: "bucket")
        for blobId in blobIds { _ = try URLEncoding.pathSegment(blobId, name: "blobId") }
    }

    /// Upload a blob to the bucket. Online, it answers once the server has it
    /// (`bytesTransferred` is what it stored: 0 when the same bytes were
    /// already stored under the id); offline or when the server cannot be
    /// reached, once it is queued (`bytesTransferred == 0`).
    ///
    /// An upload naming its own `blobId` waits until this user's queued
    /// uploads from an earlier launch are restored, and throws
    /// `.unavailable` when they cannot be read. It answers the queued
    /// result when the same upload (this bucket, these bytes, this user) is
    /// already queued here, and throws `.invalidArgument` when the id is
    /// not a ULID or is already held here for another target, with other
    /// bytes or by another user.
    /// - Parameters:
    ///   - data: The bytes.
    ///   - options: The filename, content type, tags, the blob's id and `retainLocal`.
    /// - Throws: `HttpError` for a refusal: 403 for a caller the preset does
    ///   not admit, 409 for other bytes already stored under the id.
    /// - Stability: production
    public func upload(data: Data, options: BucketBlobUploadOptions = BucketBlobUploadOptions()) async throws -> BlobUploadResult {
        try refuseDotSegments()
        return try await blobManager.uploadFromSource(
            documentId: bucket,
            source: data,
            options: BlobUploadSourceOptions(
                filename: options.filename, contentType: options.contentType, retainLocal: options.retainLocal
            ),
            family: .bucket,
            blobId: options.blobId,
            tags: options.tags
        )
    }

    /// `upload`, answering the narrowed `{ blobId, numBytes, bytesTransferred }` shape.
    /// - Parameters:
    ///   - data: The bytes.
    ///   - options: The filename, content type, tags, the blob's id and `retainLocal`.
    /// - Stability: production
    @discardableResult
    public func uploadFile(data: Data, options: BucketBlobUploadOptions = BucketBlobUploadOptions()) async throws -> BlobUploadFileResult {
        let result = try await upload(data: data, options: options)
        return BlobUploadFileResult(blobId: result.blobId, numBytes: result.numBytes, bytesTransferred: result.bytesTransferred)
    }

    /// One page of the bucket's blobs; pass `nextCursor` back as `cursor` for the next.
    /// - Parameters:
    ///   - limit: The page size.
    ///   - cursor: The `nextCursor` of the page before.
    /// - Stability: production
    public func list(limit: Int? = nil, cursor: String? = nil) async throws -> BucketBlobListResult {
        var query = URLQuery()
        if let limit { query.append("limit", limit) }
        if let cursor, !cursor.isEmpty { query.append("cursor", cursor) }
        return try await transport.request(method: .get, path: try path(query.queryString))
    }

    /// One page of the bucket's blobs, each with a signed read URL when
    /// `signedUrls` is `true`; pass `nextCursor` back as `cursor` for the next.
    /// Each option is sent only when given, and the server checks it.
    ///
    /// ```swift
    /// let page = try await client.blobBuckets.blobs("avatars")
    ///     .list(limit: 50, signedUrls: true, expiresInSeconds: 3600)
    /// let links = page.items.compactMap(\.signedUrl)
    /// ```
    /// - Parameters:
    ///   - limit: The page size; at most 100 with signed URLs.
    ///   - cursor: The `nextCursor` of the page before.
    ///   - signedUrls: Answer each item with `signedUrl` and `signedUrlExpiresAt`.
    ///   - expiresInSeconds: How long each URL works, 30 to 86,400 seconds; the server's default is 300.
    ///   - disposition: `.inline` is honoured only for non-SVG images, audio and video; anything else downloads.
    /// - Throws: `HttpError` for a refusal: 400 `SIGNED_URL_OPTIONS_INVALID`
    ///   (`details.field` names the field), 401 for a caller who is not
    ///   signed in, 403 when an item on the page fails the preset's `share`
    ///   rule, 404 for an unknown bucket.
    /// - Stability: production
    public func list(
        limit: Int? = nil, cursor: String? = nil, signedUrls: Bool,
        expiresInSeconds: Int? = nil, disposition: BlobDisposition? = nil
    ) async throws -> BucketBlobListResult {
        let query = signedListQuery(
            limit: limit, cursor: cursor, signedUrls: signedUrls, expiresInSeconds: expiresInSeconds, disposition: disposition
        )
        return try await transport.request(method: .get, path: try path(query))
    }

    /// A blob's metadata.
    /// - Parameter blobId: The blob.
    /// - Stability: production
    public func get(blobId: String) async throws -> BucketBlobInfo {
        try refuseDotSegments([blobId])
        return try await transport.request(method: .get, path: try path("/\(URLEncoding.pathSegment(blobId, name: "blobId"))"))
    }

    /// The metadata of up to 100 blobs in one request: each item is what
    /// `get(blobId:)` answers, in the order asked; an id with no stored blob
    /// comes back in `missing`. Every id must pass the preset's `read` rule,
    /// or the whole call is refused. Never answered from the device and never
    /// queued (offline it throws `.offline`).
    ///
    /// ```swift
    /// let batch = try await client.blobBuckets.blobs("avatars").getMetadataBatch(blobIds: ids)
    /// ```
    /// - Parameter blobIds: The blobs, 0 to 100 ids.
    /// - Throws: `HttpError` for a refusal: 400 `METADATA_BATCH_OPTIONS_INVALID`
    ///   for more than 100 ids, 403 for an id the preset's `read` rule
    ///   refuses, 404 for an unknown bucket.
    /// - Stability: beta
    public func getMetadataBatch(blobIds: [String]) async throws -> BlobMetadataBatchResult<BucketBlobInfo> {
        try refuseDotSegments()
        return try await transport.request(method: .post, path: try path("/metadata"), body: BlobMetadataBatchBody(blobIds: blobIds))
    }

    /// Mint a signed read URL for each blob named, in one request. Each URL
    /// downloads its blob with no credential until `expiresAt`: a link for a
    /// reader the bucket's preset does not admit, another service or a player
    /// that cannot send auth headers. To show a blob in the app, use `read`
    /// or `BlobImage` instead. An id with no stored blob comes back in
    /// `missing`. Every id must pass the
    /// preset's `share` rule, or the whole call is refused.
    ///
    /// Nothing is kept on the device: a blob loaded through a URL is not
    /// cached by the client, and the call is never queued (offline it throws
    /// `.offline`). Mint again after a blob is re-uploaded: a URL opens only
    /// the blob it was minted for.
    ///
    /// ```swift
    /// let signed = try await client.blobBuckets.blobs("avatars")
    ///     .getSignedUrls(blobIds: ids, expiresInSeconds: 3600, disposition: .inline)
    /// ```
    /// - Parameters:
    ///   - blobIds: The blobs, 0 to 100 ids.
    ///   - expiresInSeconds: How long every URL works, 30 to 86,400 seconds; the server's default is 300.
    ///   - disposition: `.inline` is honoured only for non-SVG images, audio and video; anything else downloads.
    /// - Throws: `HttpError` for a refusal: 400 `SIGNED_URL_OPTIONS_INVALID`
    ///   (`details.field` names the field) for more than 100 ids or an expiry
    ///   out of range, 403 for an id the preset's `share` rule refuses, 404
    ///   for an unknown bucket.
    /// - Stability: beta
    public func getSignedUrls(
        blobIds: [String], expiresInSeconds: Int? = nil, disposition: BlobDisposition? = nil
    ) async throws -> BlobSignedUrlsResult {
        try refuseDotSegments()
        return try await transport.request(
            method: .post, path: try path("/signed-urls"),
            body: BlobSignedUrlsBody(blobIds: blobIds, expiresInSeconds: expiresInSeconds, disposition: disposition)
        )
    }

    /// A blob's download URL, built without a request. It carries no
    /// credentials, so the route refuses a load that adds none (a bare
    /// `AsyncImage`) unless the bucket is `public`: show the blob with
    /// `BlobImage` (`JsBaoClientUI`), or send `downloadRequest(blobId:disposition:)`.
    /// Empty when the bucket or `blobId` is exactly `.` or `..`, which no
    /// blob route can name.
    /// - Parameters:
    ///   - blobId: The blob.
    ///   - disposition: Serve it `inline` (display) or as an `attachment` (download).
    /// - Stability: production
    public func downloadUrl(blobId: String, disposition: BlobDisposition? = nil) -> String {
        // The bucket family's route throws only for a dot segment, which has no URL.
        (try? blobManager.downloadUrl(family: .bucket, documentId: bucket, blobId: blobId, disposition: disposition)) ?? ""
    }

    /// The authenticated request for a blob's download: a GET of
    /// `downloadUrl(blobId:disposition:)` carrying the signed-in user's
    /// token as it is now, for an image library (Kingfisher, Nuke) to send.
    /// Synchronous, so a SwiftUI `body` can build it; build one per send.
    /// - Parameters:
    ///   - blobId: The blob.
    ///   - disposition: Serve it `inline` (display) or as an `attachment` (download).
    /// - Throws: `JsBaoError` `.invalidArgument` when the client has no API
    ///   URL or app id, or when the bucket or `blobId` is exactly `.` or `..`.
    /// - Stability: production
    public func downloadRequest(blobId: String, disposition: BlobDisposition? = nil) throws -> URLRequest {
        guard let request = try blobManager.downloadRequest(
            family: .bucket, documentId: bucket, blobId: blobId, disposition: disposition
        ) else {
            throw JsBaoError(code: .invalidArgument, message: "Blob \(blobId) has no download URL: the client has no API URL or app id")
        }
        return request
    }

    /// Delete a blob. Once the server accepts, an upload of the id queued for
    /// this bucket is cancelled and this bucket's local copy goes; a refused
    /// delete changes nothing on the device.
    /// - Parameter blobId: The blob.
    /// - Stability: production
    public func delete(blobId: String) async throws -> BlobDeleteResult {
        try refuseDotSegments([blobId])
        let requester = blobManager.requestingUserId()
        let result: BlobDeleteResult = try await transport.request(
            method: .delete, path: try path("/\(URLEncoding.pathSegment(blobId, name: "blobId"))")
        )
        await blobManager.cancelQueuedUploads(family: .bucket, container: bucket, blobIds: [blobId], requester: requester)
        return result
    }

    /// Delete up to 500 of the bucket's blobs in one request. Once the server
    /// accepts, a named upload queued for this bucket is cancelled and this
    /// bucket's local copy of each id goes; a refused batch changes nothing
    /// on the device.
    /// - Parameter blobIds: The blobs, 0 to 500 ids.
    /// - Throws: `HttpError` for a refusal: 400 for more than 500 ids, 403
    ///   when the preset refuses any of them.
    /// - Stability: production
    public func deleteBatch(blobIds: [String]) async throws -> BatchBlobDeleteResult {
        try refuseDotSegments(blobIds)
        let requester = blobManager.requestingUserId()
        let result: BatchBlobDeleteResult = try await transport.request(
            method: .post, path: try path("/delete"), body: ["blobIds": blobIds]
        )
        await blobManager.cancelQueuedUploads(family: .bucket, container: bucket, blobIds: blobIds, requester: requester)
        return result
    }

    /// A blob's bytes: the local copy, else the server's (kept locally).
    /// - Parameters:
    ///   - blobId: The blob.
    ///   - force: Fetch from the server even with a local copy.
    ///   - disposition: The variant to read and keep (`inline` by default).
    ///   - retainLocal: Keep the downloaded bytes for the next read. With
    ///     `false`, a download keeps no copy; a copy already kept is still
    ///     used and is not removed.
    /// - Throws: `JsBaoError` `.offline` with no local copy while the client
    ///   is offline; `HttpError` for a refusal (a 403 or 404 also removes the
    ///   blob's local copies).
    /// - Stability: production
    public func read(
        blobId: String, force: Bool = false, disposition: BlobDisposition? = nil, retainLocal: Bool = true
    ) async throws -> Data {
        try refuseDotSegments([blobId])
        return try await blobManager.read(
            family: .bucket, documentId: bucket, blobId: blobId, force: force, disposition: disposition, retainLocal: retainLocal
        )
    }

    /// A blob's bytes as UTF-8 text.
    /// - Parameters:
    ///   - blobId: The blob.
    ///   - type: `String.self`.
    ///   - force: Fetch from the server even with a local copy.
    ///   - disposition: The variant to read and keep (`inline` by default).
    ///   - retainLocal: Keep the downloaded bytes for the next read.
    /// - Stability: production
    public func read(
        blobId: String, as type: String.Type, force: Bool = false, disposition: BlobDisposition? = nil, retainLocal: Bool = true
    ) async throws -> String {
        let data = try await read(blobId: blobId, force: force, disposition: disposition, retainLocal: retainLocal)
        guard let string = String(data: data, encoding: .utf8) else {
            throw JsBaoError(code: .invalidArgument, message: "Blob \(blobId) is not valid UTF-8 text")
        }
        return string
    }

    /// A blob's bytes decoded as JSON into `type`.
    /// - Parameters:
    ///   - blobId: The blob.
    ///   - type: The `Decodable` type.
    ///   - force: Fetch from the server even with a local copy.
    ///   - disposition: The variant to read and keep (`inline` by default).
    ///   - retainLocal: Keep the downloaded bytes for the next read.
    /// - Stability: production
    public func read<T: Decodable>(
        blobId: String, as type: T.Type, force: Bool = false, disposition: BlobDisposition? = nil, retainLocal: Bool = true
    ) async throws -> T {
        let data = try await read(blobId: blobId, force: force, disposition: disposition, retainLocal: retainLocal)
        return try JSONCoding.decoder.decode(T.self, from: data)
    }

    /// Remove the device's copies of the named blobs (every disposition).
    /// Sends no request, works offline, and leaves the blobs on the server;
    /// the copy of a blob whose upload to this bucket is queued or in flight
    /// stays.
    /// - Parameter blobIds: The blobs whose copies go.
    /// - Returns: How many of the named ids had a copy removed.
    /// - Throws: `.invalidArgument` when the bucket or a blob id is exactly
    ///   `.` or `..`, before anything is removed.
    /// - Stability: beta
    @discardableResult
    public func evict(blobIds: [String]) async throws -> BlobEvictResult {
        try refuseDotSegments(blobIds)
        return BlobEvictResult(evicted: await blobManager.evict(family: .bucket, container: bucket, blobIds: blobIds))
    }

    /// Keep local copies of blobs ahead of use. A blob that cannot be fetched
    /// (offline, refused, an id of exactly `.` or `..`) or is over 10 MB is
    /// skipped.
    /// - Parameters:
    ///   - blobIds: The blobs.
    ///   - concurrency: How many downloads run at once.
    /// - Stability: production
    public func prefetch(blobIds: [String], concurrency: Int = 2) async {
        await blobManager.prefetch(family: .bucket, documentId: bucket, blobIds: blobIds, concurrency: concurrency)
    }

    // MARK: - Upload queue

    /// This bucket's queued uploads, most recently changed first.
    /// - Stability: production
    public func uploadsAsync() async -> [BlobUploadStatus] {
        await blobManager.listUploads(documentId: bucket, family: .bucket)
    }

    /// Pause one of this bucket's queued uploads; `false` when none is pausable.
    /// - Parameter blobId: The upload's blob.
    /// - Stability: production
    @discardableResult
    public func pauseUploadAsync(blobId: String) async -> Bool {
        await blobManager.pauseUpload(blobId, documentId: bucket, family: .bucket)
    }

    /// Resume one of this bucket's paused uploads; `false` when none is paused.
    /// - Parameter blobId: The upload's blob.
    /// - Stability: production
    @discardableResult
    public func resumeUploadAsync(blobId: String) async -> Bool {
        await blobManager.resumeUpload(blobId, documentId: bucket, family: .bucket)
    }

    /// Pause every queued upload of this bucket.
    /// - Stability: production
    public func pauseAllAsync() async {
        await blobManager.pauseAll(documentId: bucket, family: .bucket)
    }

    /// Resume every paused upload of this bucket.
    /// - Stability: production
    public func resumeAllAsync() async {
        await blobManager.resumeAll(documentId: bucket, family: .bucket)
    }
}

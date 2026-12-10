import Foundation

// MARK: - Per-document blob context: typed results
//
// These mirror the per-document blob interfaces published by the JS client
// (`internal/blobManager.d.ts` — `DocumentBlobContext`) so the two surfaces
// line up field-for-field. The blob *metadata* shape (`BlobInfo`) and the
// upload result (`BlobUploadResult`) are already defined in
// `Internal/BlobManager.swift` and are reused as-is; this file only adds the
// typed wrapper results that JS exposes but Swift had been returning as
// untyped dictionaries.

/// Result of `DocumentBlobContext.list` — a page of blobs plus an opaque
/// pagination cursor. Mirrors JS `BlobListResult<T>` (`{ items, hasMore,
/// nextCursor? }`). `nextCursor` is `nil` when there are no further pages.
public struct DocumentBlobListResult: Decodable, Sendable {
    public let items: [BlobInfo]
    /// Continuation token for the next page.
    public let nextCursor: String?
    /// True when a next page exists.
    public let hasMore: Bool

    private enum CodingKeys: String, CodingKey {
        case items, nextCursor, hasMore
    }

    public init(
        items: [BlobInfo],
        nextCursor: String? = nil,
        hasMore: Bool? = nil
    ) {
        self.items = items
        self.nextCursor = nextCursor
        self.hasMore = hasMore ?? (nextCursor != nil)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.decodeIfPresent([BlobInfo].self, forKey: .items) ?? []
        let next = try c.decodeIfPresent(String.self, forKey: .nextCursor)
        nextCursor = next
        hasMore = try c.decodeIfPresent(Bool.self, forKey: .hasMore) ?? (next != nil)
    }
}

/// Result of `Db3BlobContext.deleteBatch(blobIds:)`. Mirrors JS
/// `Db3BlobBatchDeleteResult` (`{ deleted, blobIds, db3Id }`).
/// - Stability: beta
public struct Db3BlobBatchDeleteResult: Decodable, Sendable, Equatable {
    /// The number of ids the request named, duplicates included.
    public let deleted: Int
    /// The ids the request named, in order.
    public let blobIds: [String]
    /// The db3.
    public let db3Id: String

    public init(deleted: Int, blobIds: [String], db3Id: String) {
        self.deleted = deleted
        self.blobIds = blobIds
        self.db3Id = db3Id
    }
}

/// Result of `evict(blobIds:)` on a blob context: how many of the named ids
/// had a copy removed from the device. Mirrors JS `BlobEvictResult`
/// (`{ evicted }`).
/// - Stability: beta
public struct BlobEvictResult: Sendable, Equatable {
    /// The number of distinct named ids for which a copy was removed.
    public let evicted: Int

    public init(evicted: Int) {
        self.evicted = evicted
    }
}

/// Result of `DocumentBlobContext.delete`. Mirrors JS `{ deleted: boolean }`.
public struct BlobDeleteResult: Decodable, Sendable, Equatable {
    public let deleted: Bool

    public init(deleted: Bool) {
        self.deleted = deleted
    }
}

/// Result of `DocumentBlobContext.uploadFile` — the narrowed queue shape JS
/// returns from `uploadFile` (`{ blobId, numBytes, bytesTransferred? }`),
/// distinct from the fuller `BlobUploadResult` returned by `upload`.
public struct BlobUploadFileResult: Sendable, Equatable {
    public let blobId: String
    public let numBytes: Int
    public let bytesTransferred: Int?

    public init(blobId: String, numBytes: Int, bytesTransferred: Int? = nil) {
        self.blobId = blobId
        self.numBytes = numBytes
        self.bytesTransferred = bytesTransferred
    }
}

// MARK: - Signed read URLs (bucket and db3 blob contexts)

/// One minted read URL: it downloads `blobId` with no credential until it
/// expires. Mirrors JS `BlobSignedUrl` (`{ blobId, url, token }`).
/// - Stability: beta
public struct BlobSignedUrl: Decodable, Sendable, Equatable {
    /// The blob the URL opens.
    public let blobId: String
    /// The URL, a link for a reader, service or player that holds no session.
    public let url: String
    /// The URL's token, its only credential.
    public let token: String
}

/// What `getSignedUrls(blobIds:expiresInSeconds:disposition:)` answers: a
/// URL for each id that has a blob, in the order asked (a repeated id once
/// per occurrence), the other ids in `missing`, and the expiry they share.
/// Mirrors JS `BlobSignedUrlsResult`.
/// - Stability: beta
public struct BlobSignedUrlsResult: Decodable, Sendable, Equatable {
    /// One URL per id that has a blob, in the order asked.
    public let items: [BlobSignedUrl]
    /// The ids with no blob, in the order asked; they get no URL.
    public let missing: [String]
    /// When every URL stops working, in unix seconds.
    public let expiresAt: Int
    /// How long each URL works, in seconds.
    public let expiresInSeconds: Int
}

/// What `client.blobBuckets.uploadSigned(url:data:contentType:)` answers:
/// the blob the upload stored in the bucket the URL was minted for.
/// Mirrors JS `BucketSignedUploadResult`.
/// - Stability: beta
public struct BucketSignedUploadResult: Decodable, Sendable, Equatable {
    /// The stored blob's id, the one the mint answered.
    public let blobId: String
    /// The bucket the blob is in.
    public let bucketId: String
    /// The upload URL's token id, as its mint answered it.
    public let tokenId: String
    public let filename: String
    public let contentType: String
    public let numBytes: Int
    public let createdAt: String
}

/// What `client.db3.uploadSigned(url:data:contentType:)` answers: the blob
/// the upload stored. Mirrors JS `Db3SignedUploadResult`.
/// - Stability: beta
public struct Db3SignedUploadResult: Decodable, Sendable, Equatable {
    /// The stored blob's id, the one the mint answered.
    public let blobId: String
    /// The upload URL's token id, as its mint answered it.
    public let tokenId: String
    public let filename: String
    public let contentType: String
    public let numBytes: Int
    public let createdAt: String
}

/// An upload slot a server function minted with
/// `ctx.api.db3.blobs.signedUploadUrl` naming the signed-in member as
/// `uploader`, for `Db3BlobContext.upload(data:options:signedUpload:)`.
/// Decode it straight from the mint's answer: `token` and `blobId` are
/// required, and `contentType` and `filename`, when present, are used in
/// place of the upload options'. Mirrors JS `Db3SignedUploadSlot`.
///
/// ```swift
/// let slot = try JSONDecoder().decode(Db3SignedUploadSlot.self, from: mintAnswer)
/// try await client.db3.blobs(db3Id).upload(data: photo, signedUpload: slot)
/// ```
/// - Stability: beta
public struct Db3SignedUploadSlot: Codable, Sendable, Equatable {
    /// The slot's upload token.
    public let token: String
    /// The id the blob is stored under, a ULID minted with the slot.
    public let blobId: String
    /// The media type the slot admits.
    public let contentType: String?
    /// The filename the blob is stored with.
    public let filename: String?

    /// A slot from its parts, as the mint answered them.
    /// - Parameters:
    ///   - token: The slot's upload token.
    ///   - blobId: The blob id the slot was minted for.
    ///   - contentType: The media type the slot admits.
    ///   - filename: The filename the blob is stored with.
    public init(token: String, blobId: String, contentType: String? = nil, filename: String? = nil) {
        self.token = token
        self.blobId = blobId
        self.contentType = contentType
        self.filename = filename
    }
}

// MARK: - Metadata batches (bucket and db3 blob contexts)

/// What `getMetadataBatch(blobIds:)` answers: the metadata of each id that
/// has a blob, in the order asked (a repeated id once per occurrence), and
/// the other ids in `missing`, in the order asked. Mirrors JS
/// `BlobMetadataBatchResult<T>`.
/// - Stability: beta
public struct BlobMetadataBatchResult<Item: Decodable & Sendable>: Decodable, Sendable {
    /// One item per id that has a blob, as `get(blobId:)` answers it, in the order asked.
    public let items: [Item]
    /// The ids with no blob, in the order asked.
    public let missing: [String]
}

extension BlobMetadataBatchResult: Equatable where Item: Equatable {}

/// The body of a metadata batch: `{ blobIds }` and nothing else.
struct BlobMetadataBatchBody: Encodable, Sendable {
    let blobIds: [String]
}

/// The query of a bucket's or a db3's `list`: `limit` and `cursor` as every
/// list sends them, then each signed-URL option exactly when the caller gave
/// it, with the value given.
func signedListQuery(
    limit: Int?, cursor: String?, signedUrls: Bool, expiresInSeconds: Int?, disposition: BlobDisposition?
) -> String {
    var query = URLQuery()
    if let limit { query.append("limit", limit) }
    if let cursor, !cursor.isEmpty { query.append("cursor", cursor) }
    query.append("signedUrls", signedUrls ? "true" : "false")
    if let expiresInSeconds { query.append("expiresInSeconds", expiresInSeconds) }
    if let disposition { query.append("disposition", disposition.rawValue) }
    return query.queryString
}

/// The body of a signed-urls mint: `blobIds`, plus each option only when
/// it was given (the db3 route refuses a key it does not know).
struct BlobSignedUrlsBody: Encodable, Sendable {
    let blobIds: [String]
    let expiresInSeconds: Int?
    let disposition: BlobDisposition?

    private enum CodingKeys: String, CodingKey {
        case blobIds, expiresInSeconds, disposition
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(blobIds, forKey: .blobIds)
        try c.encodeIfPresent(expiresInSeconds, forKey: .expiresInSeconds)
        try c.encodeIfPresent(disposition, forKey: .disposition)
    }
}

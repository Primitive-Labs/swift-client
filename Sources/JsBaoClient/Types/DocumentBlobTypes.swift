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
    /// The URL, for `AsyncImage`, a `URLSession` request or a reader who holds no grant.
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

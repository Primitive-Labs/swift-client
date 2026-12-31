import Foundation

// MARK: - Me: typed request & response models
//
// These mirror the interfaces published by the JS client (`api/meApi.d.ts`)
// so the two surfaces line up field-for-field (issue #954). Timestamps stay
// as ISO-8601 `String`s — exactly what JS exposes. Document rows reuse
// `DocumentInfo` (DocumentTypes.swift); `SharedDocument` layers the
// shared-only extras on top, matching JS's `extends DocumentInfo`.

// MARK: Profile

/// Cache metadata for the `me` profile entry. Mirrors js-bao's
/// `{ updatedAt?, ageMs? }` object.
public struct MeCacheInfo: Sendable, Equatable {
    public let updatedAt: String?
    public let ageMs: Double?
    public init(updatedAt: String?, ageMs: Double?) {
        self.updatedAt = updatedAt
        self.ageMs = ageMs
    }
}

/// The signed-in user's profile. Mirrors JS `UserProfile`.
public struct UserProfile: Decodable, Sendable, Equatable {
    public let userId: String
    public let email: String
    /// Optional: `User.name` isn't required in models.yaml and `me-controller.ts`
    /// omits the key when unset (JS types it `string` but never enforces it).
    public let name: String?
    public let avatarUrl: String?
    // DEPRECATED(#7034): held under another name so the decoder and the inits read no deprecated member.
    let appRoleSent: String
    /// The user's app role, always `"member"`.
    /// - Serves: GET /app/{appId}/api/me#appRole
    /// - Serves: PATCH /app/{appId}/api/me#appRole
    @available(*, deprecated, message: "Always \"member\": app users have no app roles. Removed by #7034.")
    public var appRole: String {
        appRoleSent
    }
    public let appId: String
    /// The user's own properties, as the app's `user-properties.toml` lets a
    /// client read its own row: every field whose `client` is not `none`,
    /// with the schema's defaults applied. `[:]` when the app declares none,
    /// and for a profile cached before the field existed.
    public let properties: [String: JSONValue]

    private enum CodingKeys: String, CodingKey {
        case userId, email, name, avatarUrl
        case appRoleSent = "appRole"
        case appId, properties
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        userId = try c.decode(String.self, forKey: .userId)
        email = try c.decode(String.self, forKey: .email)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        avatarUrl = try c.decodeIfPresent(String.self, forKey: .avatarUrl)
        appRoleSent = try c.decode(String.self, forKey: .appRoleSent)
        appId = try c.decode(String.self, forKey: .appId)
        properties = try c.decodeIfPresent([String: JSONValue].self, forKey: .properties) ?? [:]
    }
}

/// Parameters for `me.update(params:)`. Mirrors JS `UpdateMeParams`.
///
/// `avatarUrl` is clearable: pass `.value(url)` to set, `.clear` to remove the
/// current avatar (JS `avatarUrl: null`), or omit (`nil`) to leave it unchanged.
///
/// `properties` sets the caller's own property values by name; `.null`
/// clears a field so its default shows again, and a stringset is replaced
/// whole. Only fields whose `client` is `self-write` or `self-write-members`
/// can be written: any other throws `HttpError` with status 403 and
/// `serverCode` `USER_PROPERTY_NOT_CLIENT_WRITABLE`, and nothing in the
/// update is written.
public struct UpdateMeParams: Encodable, Sendable {
    public var name: String?
    public var avatarUrl: Updatable<String>?
    public var properties: [String: JSONValue]?

    public init(name: String? = nil, avatarUrl: Updatable<String>? = nil, properties: [String: JSONValue]? = nil) {
        self.name = name
        self.avatarUrl = avatarUrl
        self.properties = properties
    }
}

/// Result of `me.uploadAvatar(...)`. Mirrors JS `{ avatarUrl }`.
public struct AvatarUploadResult: Decodable, Sendable, Equatable {
    public let avatarUrl: String
}

/// MIME type accepted by `me.uploadAvatar(...)`. Mirrors JS's typed union
/// `"image/png" | "image/jpeg" | "image/gif" | "image/webp"` — the four
/// formats the avatar endpoint accepts. Modeling it as an enum (rawValue =
/// the MIME string sent in the `Content-Type` header) makes an invalid MIME
/// a compile error instead of a server-side 4xx, matching the JS surface.
public enum AvatarContentType: String, Sendable, Equatable, CaseIterable {
    case png = "image/png"
    case jpeg = "image/jpeg"
    case gif = "image/gif"
    case webp = "image/webp"
}

// MARK: Owned / shared document list options (issue #628)

/// Options for `me.ownedDocuments(...)`. Mirrors JS `OwnedDocumentsOptions`,
/// which itself mirrors the legacy `documents.list(...)` option set so the
/// owner-only reader has cache-aware / offline-first parity.
///
/// Field-for-field with JS:
/// - `includeRoot` — include the app's root document (excluded by default);
///   sent as `includeRoot=true` in the query.
/// - `refreshFromServer` — when `false`, skip the server and return only
///   cached metadata (defaults to `true`). `localOnly: true` forces this off.
/// - `localOnly` — return only docs with local data on this device, ignoring
///   the server entirely.
/// - `serverTimeout` — bound on a server fetch, a `TimeInterval` in
///   **seconds** (default `10`; renamed from `serverTimeoutMs: Int`,
///   which was 10000 milliseconds). Exceeding it throws
///   `JsBaoError(code: .listTimeout)`; `0` means unbounded, matching how the
///   client's cache reads the same option. The wire field is still `timeoutMs`.
/// - `waitForLoad` — when the call resolves:
///   - `.local` — local cache rows only; never touches the network.
///   - `.network` — blocking server fetch, merged with local rows; throws
///     `JsBaoError(code: .listUnavailableOffline)` while offline.
///   - `.localIfAvailableElseNetwork` (the default) — returns the local cache
///     rows immediately when it has any and refreshes from the server in the
///     background so the next call is fresh; falls through to a blocking fetch
///     when the local cache is empty.
/// - `forward` — chronological order (oldest first); sent as `forward=true`.
///
/// `limit` / `cursor` are ignored on any local path (the local cache isn't
/// paginated) and the returned `nextCursor` is `nil` there.
///
/// `cursor`/`limit`/`tag` stay as positional params on `ownedDocuments(...)`
/// (they already existed); this struct carries only the additive fields.
public struct MeOwnedDocumentsOptions: Sendable, Equatable {
    public var includeRoot: Bool?
    public var refreshFromServer: Bool?
    public var localOnly: Bool?
    public var serverTimeout: TimeInterval?
    public var waitForLoad: WaitForLoadMode?
    public var forward: Bool?

    /// `returnPage` was deprecated and removed — a runtime
    /// flag can't change a return type in Swift. Call
    /// `me.ownedDocumentsPage(...)` for the `{ items, hasMore, nextCursor? }`
    /// page.
    ///
    /// Note for anyone comparing option values: removing its private storage
    /// changed the synthesized `Equatable` — two options differing only in
    /// `returnPage` used to compare unequal and now compare equal.
    public init(
        includeRoot: Bool? = nil,
        refreshFromServer: Bool? = nil,
        localOnly: Bool? = nil,
        serverTimeout: TimeInterval? = nil,
        waitForLoad: WaitForLoadMode? = nil,
        forward: Bool? = nil
    ) {
        self.includeRoot = includeRoot
        self.refreshFromServer = refreshFromServer
        self.localOnly = localOnly
        self.serverTimeout = serverTimeout
        self.waitForLoad = waitForLoad
        self.forward = forward
    }
}

// MARK: Document lists

/// A document shared with the current user. Mirrors JS `SharedDocument`,
/// which `extends DocumentInfo`: the base document fields plus the
/// shared-only extras. Swift can't inherit a struct, so the base
/// `DocumentInfo` is decoded inline alongside the extras.
///
/// `permission` is the granted level (never `"owner"` — owned docs surface
/// via `ownedDocuments` instead).
public struct SharedDocument: Decodable, Sendable, Equatable {
    /// The base document fields (documentId, title, permission, …).
    public let document: DocumentInfo
    /// Who granted access (the actor) — always present on shared rows.
    public let grantedBy: String
    /// Always `"permission"`: the row is a direct, non-owner grant — the
    /// pending legacy invitation rows this list used to merge in were removed.
    public let source: String?

    private enum CodingKeys: String, CodingKey {
        case grantedBy, source
    }

    public init(from decoder: Decoder) throws {
        document = try DocumentInfo(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        grantedBy = try c.decodeIfPresent(String.self, forKey: .grantedBy) ?? ""
        source = try c.decodeIfPresent(String.self, forKey: .source)
    }
}

/// A page of shared documents. Mirrors JS `SharedDocumentListResult`
/// (`{ items, hasMore, nextCursor? }`, raw-JSON cursor).
public struct SharedDocumentListResult: Decodable, Sendable, Equatable {
    public let items: [SharedDocument]
    /// Continuation token for the next page.
    public let nextCursor: String?
    /// True when a next page exists.
    public let hasMore: Bool

    private enum CodingKeys: String, CodingKey {
        case items, nextCursor, hasMore
    }

    public init(
        items: [SharedDocument],
        nextCursor: String? = nil,
        hasMore: Bool? = nil
    ) {
        self.items = items
        self.nextCursor = nextCursor
        self.hasMore = hasMore ?? (nextCursor != nil)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.decodeIfPresent([SharedDocument].self, forKey: .items) ?? []
        let next = try c.decodeIfPresent(String.self, forKey: .nextCursor)
        nextCursor = next
        hasMore = try c.decodeIfPresent(Bool.self, forKey: .hasMore) ?? (next != nil)
    }
}


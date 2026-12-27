import Foundation

// MARK: - Invitations: typed request & response models
//
// These mirror the interfaces published by the JS client
// (`api/invitationsApi.d.ts`) field-for-field. Timestamps stay ISO-8601
// `String`s — exactly what JS exposes. Opaque, untouched-by-the-platform
// fields would be `JSONValue` (none here). The deferred-grant union is
// modeled as a discriminated enum on `type`, the same shape `PermissionGrant`
// uses in DocumentTypes.swift.

// MARK: App invitations

/// Lifecycle status of an invitation. Returned by `invitations.get()`; not
/// present on list responses. Mirrors JS `AppInvitationInfo.status`.
public enum InvitationStatus: String, Codable, Sendable {
    case pending
    case expired
    case accepted
}

/// A single app-level invitation. Mirrors JS `AppInvitationInfo`.
public struct AppInvitationInfo: Decodable, Sendable, Equatable {
    public let invitationId: String
    public let email: String
    public let role: String
    public let invitedBy: String
    public let invitedAt: String
    public let expiresAt: String?
    public let accepted: Bool
    public let acceptedAt: String?
    public let appId: String?
    public let source: String?
    public let note: String?
    /// Tokenized accept token — combine with your app's accept-page URL to
    /// build a working CTA (e.g. `${baseUrl}/invite/accept?inviteToken=…`).
    /// `null` only for legacy rows not yet upgraded; new invitations always
    /// have one.
    public let inviteToken: String?
    /// Lifecycle status. Returned by `get()`, absent on list responses.
    public let status: InvitationStatus?
}

/// The caller's invitation quota. Console admins always get `unlimited: true`.
/// Mirrors JS `InvitationQuota`.
public struct InvitationQuota: Decodable, Sendable, Equatable {
    public let used: Int
    public let limit: Int
    public let remaining: Int
    public let unlimited: Bool
}

/// Parameters for `invitations.create`. Only `email` is required. Mirrors JS
/// `CreateInvitationParams`.
public struct CreateInvitationParams: Encodable, Sendable {
    public var email: String
    public var role: String?
    public var expiresAt: String?
    public var source: String?
    public var note: String?
    public var sendEmail: Bool?

    public init(
        email: String,
        role: String? = nil,
        expiresAt: String? = nil,
        source: String? = nil,
        note: String? = nil,
        sendEmail: Bool? = nil
    ) {
        self.email = email
        self.role = role
        self.expiresAt = expiresAt
        self.source = source
        self.note = note
        self.sendEmail = sendEmail
    }
}

/// A page of app invitations with an optional pagination cursor. Mirrors JS
/// `InvitationListResult` (`{ items, hasMore, nextCursor? }`).
public struct InvitationListResult: Decodable, Sendable, Equatable {
    public let items: [AppInvitationInfo]
    /// Continuation token for the next page.
    public let nextCursor: String?
    /// True when a next page exists.
    public let hasMore: Bool

    private enum CodingKeys: String, CodingKey {
        case items, nextCursor, hasMore
    }

    public init(
        items: [AppInvitationInfo],
        nextCursor: String? = nil,
        hasMore: Bool? = nil
    ) {
        self.items = items
        self.nextCursor = nextCursor
        self.hasMore = hasMore ?? (nextCursor != nil)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.decodeIfPresent([AppInvitationInfo].self, forKey: .items) ?? []
        let next = try c.decodeIfPresent(String.self, forKey: .nextCursor)
        nextCursor = next
        hasMore = try c.decodeIfPresent(Bool.self, forKey: .hasMore) ?? (next != nil)
    }
}

/// Result of `invitations.delete` — `{ success, message }`.
public struct InvitationDeleteResult: Decodable, Sendable, Equatable {
    public let success: Bool
    public let message: String
}

/// Result of `invitations.accept`. The invitation is marked accepted
/// (write-once) and all linked deferred grants resolve to the authenticated
/// user. Mirrors JS `AcceptInviteResult`.
public struct AcceptInviteResult: Decodable, Sendable, Equatable {
    /// Always `"accepted"`.
    public let status: String
    public let invitationId: String
    public let grantsResolved: GrantsResolved

    /// How many deferred grants of each kind resolved on accept.
    public struct GrantsResolved: Decodable, Sendable, Equatable {
        public let groups: Int
        public let documents: Int
    }
}

// MARK: Deferred grants

/// Discriminant for a deferred grant — document- vs group-scoped. Mirrors the
/// JS `"document" | "group"` literal used both on the grant union and the
/// `revokeDeferredGrant` / `listDeferredGrants` `type` parameter.
public enum DeferredGrantType: String, Codable, Sendable {
    case document
    case group
}

/// A deferred document-permission grant (recipient not yet signed up).
/// Mirrors JS `DeferredDocumentGrant`.
public struct DeferredDocumentGrant: Decodable, Sendable, Equatable {
    public let deferredId: String
    /// Always `.document`.
    public let type: DeferredGrantType
    public let email: String
    public let documentId: String
    public let permission: DocumentGrantLevel
    public let grantedBy: String
    public let createdAt: String
    public let expiresAt: String
}

/// A deferred group-membership grant (recipient not yet signed up).
/// Mirrors JS `DeferredGroupGrant`.
public struct DeferredGroupGrant: Decodable, Sendable, Equatable {
    public let deferredId: String
    /// Always `.group`.
    public let type: DeferredGrantType
    public let email: String
    // DEPRECATED(#7034): the fallback goes when the server stops sending groupType.
    let groupTypeSent: String?
    /// The group's stored type; `""` when the server does not send it.
    public var groupType: String {
        groupTypeSent ?? ""
    }
    public let groupId: String
    // DEPRECATED(#7034): the fallback goes when the server stops sending addedBy.
    let addedBySent: String?
    /// Who made the grant; `""` when the server does not send it.
    public var addedBy: String {
        addedBySent ?? ""
    }
    public let createdAt: String
    public let expiresAt: String

    private enum CodingKeys: String, CodingKey {
        case deferredId, type, email
        case groupTypeSent = "groupType"
        case groupId
        case addedBySent = "addedBy"
        case createdAt, expiresAt
    }
}

/// One entry in `listDeferredGrants` — a document- or group-scoped grant,
/// discriminated on `type`. Mirrors the JS `DeferredGrant` union.
public enum DeferredGrant: Decodable, Sendable, Equatable {
    case document(DeferredDocumentGrant)
    case group(DeferredGroupGrant)

    private enum CodingKeys: String, CodingKey { case type }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(DeferredGrantType.self, forKey: .type)
        switch type {
        case .document: self = .document(try DeferredDocumentGrant(from: decoder))
        case .group: self = .group(try DeferredGroupGrant(from: decoder))
        }
    }

    /// The `deferredId`, regardless of variant — handy for the `revoke` call.
    public var deferredId: String {
        switch self {
        case let .document(g): return g.deferredId
        case let .group(g): return g.deferredId
        }
    }

    /// The grant's discriminant, regardless of variant.
    public var type: DeferredGrantType {
        switch self {
        case .document: return .document
        case .group: return .group
        }
    }
}

/// A page of deferred grants. Mirrors JS `DeferredGrantListResult`
/// (`{ items, hasMore, nextCursor? }`). The cursor is a real position token.
public struct DeferredGrantListResult: Decodable, Sendable, Equatable {
    /// The page's grants. Mirrors JS `DeferredGrantListResult.items`.
    public let items: [DeferredGrant]
    /// Continuation token for the next page.
    public let nextCursor: String?
    /// True when a next page exists.
    public let hasMore: Bool

    private enum CodingKeys: String, CodingKey {
        case items, nextCursor, hasMore
    }

    public init(items: [DeferredGrant], nextCursor: String? = nil, hasMore: Bool? = nil) {
        self.items = items
        self.nextCursor = nextCursor
        self.hasMore = hasMore ?? (nextCursor != nil)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.decodeIfPresent([DeferredGrant].self, forKey: .items) ?? []
        nextCursor = try c.decodeIfPresent(String.self, forKey: .nextCursor)
        hasMore = try c.decodeIfPresent(Bool.self, forKey: .hasMore) ?? (nextCursor != nil)
    }
}

/// Result of `revokeDeferredGrant` — `{ status, deferredId }`. Mirrors JS
/// `DeferredGrantRevokeResult`.
public struct DeferredGrantRevokeResult: Decodable, Sendable, Equatable {
    /// Always `"revoked"`.
    public let status: String
    public let deferredId: String
}

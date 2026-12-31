import Foundation
import YSwift

// MARK: - Documents: typed request & response models
//
// These mirror the interfaces published by the JS client
// (`api/documentsApi.d.ts`) so the two surfaces line up field-for-field.
// Timestamps stay as ISO-8601 `String`s — exactly what JS exposes — rather
// than `Date`, so a round-trip never loses precision or reformats. Opaque,
// platform-untouched blobs are typed as `JSONValue` (see JSONValue.swift).

// MARK: Aliases

/// Document alias scope. Only `.user` is supported — app-scoped aliases were
/// removed (they conferred no access and named a document every caller
/// had to already be permitted to open).
public enum DocumentAliasScope: String, Codable, Sendable {
    case user
}

/// A reference to an alias used when resolving, setting, or creating.
/// For `scope == .user`, `userId` defaults to the current user when omitted.
public struct AliasRef: Codable, Sendable, Equatable {
    public let scope: DocumentAliasScope
    public let aliasKey: String
    public let userId: String?

    public init(scope: DocumentAliasScope, aliasKey: String, userId: String? = nil) {
        self.scope = scope
        self.aliasKey = aliasKey
        self.userId = userId
    }
}

/// A resolved document alias.
public struct DocumentAliasInfo: Decodable, Sendable, Equatable {
    public let aliasKey: String
    public let scope: DocumentAliasScope
    public let documentId: String
    public let userId: String?
    public let createdAt: String?
    public let updatedAt: String?
}

/// Parameters for `aliases.set`.
public struct SetAliasParams: Encodable, Sendable {
    public let scope: DocumentAliasScope
    public let aliasKey: String
    public let documentId: String
    public let userId: String?
    public let mustNotExist: Bool?

    public init(
        scope: DocumentAliasScope,
        aliasKey: String,
        documentId: String,
        userId: String? = nil,
        mustNotExist: Bool? = nil
    ) {
        self.scope = scope
        self.aliasKey = aliasKey
        self.documentId = documentId
        self.userId = userId
        self.mustNotExist = mustNotExist
    }
}

// MARK: Document metadata

/// Metadata for a single document. Mirrors JS `DocumentInfo`.
public struct DocumentInfo: Decodable, Sendable, Equatable {
    public let documentId: String
    public let title: String
    public let createdBy: String
    public let createdAt: String
    /// ISO timestamp of the last modification. Decoded from the server's
    /// `modifiedAt` field when `lastModified` is absent, so the typed
    /// surface matches the JS client's `lastModified` either way.
    public let lastModified: String
    /// The caller's level. A level this client does not know is `.unknown`.
    public let permission: DocumentAccessLevel
    public let grantedAt: String?
    public let tags: [String]?
    /// Optional reference to a Blob owned by this document.
    public let thumbnailBlobId: String?
    /// Opaque, round-tripped metadata blob (≤ 4 KB). The platform does not
    /// introspect it; the shape is the caller's to define.
    public let metadata: JSONValue?
    /// How the caller's effective permission was obtained. Only the
    /// single-document GET populates this; `nil` on list entries.
    public let accessSource: DocumentAccessSource?
    /// The document's "anyone with the link" access level, or `nil` when link
    /// access is off. Visible to everyone who can open the document.
    public let linkAccess: DocumentLinkAccessLevel?
    /// `3` for a record-log document, `1` for an ordinary one, `nil` when the
    /// server did not say — which is every document described before formats
    /// existed, so absent decodes rather than throwing. `2` names a large
    /// document, which is no longer served: opening one throws
    /// `.documentFormatUnsupported`.
    public let documentFormat: Int?

    private enum CodingKeys: String, CodingKey {
        case documentId, title, createdBy, createdAt
        case lastModified, modifiedAt
        case permission
        case grantedAt, tags, thumbnailBlobId, metadata
        case accessSource, linkAccess
        case documentFormat
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        documentId = try c.decode(String.self, forKey: .documentId)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        createdBy = try c.decodeIfPresent(String.self, forKey: .createdBy) ?? ""
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        lastModified = try c.decodeIfPresent(String.self, forKey: .lastModified)
            ?? c.decodeIfPresent(String.self, forKey: .modifiedAt) ?? ""
        permission = try c.decodeIfPresent(DocumentAccessLevel.self, forKey: .permission) ?? .reader
        grantedAt = try c.decodeIfPresent(String.self, forKey: .grantedAt)
        tags = try c.decodeIfPresent([String].self, forKey: .tags)
        thumbnailBlobId = try c.decodeIfPresent(String.self, forKey: .thumbnailBlobId)
        metadata = try c.decodeIfPresent(JSONValue.self, forKey: .metadata)
        documentFormat = try c.decodeIfPresent(Int.self, forKey: .documentFormat)
        accessSource = DocumentAccessSource.lenient(c, forKey: .accessSource)
        linkAccess = try c.decodeIfPresent(DocumentLinkAccessLevel.self, forKey: .linkAccess)
    }
}

/// A page of documents: `{ items, hasMore, nextCursor? }`. Pass `nextCursor`
/// back as `cursor` to fetch the next page.
public struct DocumentListPage: Decodable, Sendable, Equatable {
    public let items: [DocumentInfo]
    /// Continuation token for the next page.
    public let nextCursor: String?
    /// True when a next page exists.
    public let hasMore: Bool

    private enum CodingKeys: String, CodingKey {
        case items, nextCursor, hasMore
    }

    public init(
        items: [DocumentInfo],
        nextCursor: String? = nil,
        hasMore: Bool? = nil
    ) {
        self.items = items
        self.nextCursor = nextCursor
        self.hasMore = hasMore ?? (nextCursor != nil)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.decodeIfPresent([DocumentInfo].self, forKey: .items) ?? []
        let next = try c.decodeIfPresent(String.self, forKey: .nextCursor)
        nextCursor = next
        hasMore = try c.decodeIfPresent(Bool.self, forKey: .hasMore) ?? (next != nil)
    }
}

// MARK: YDocument confinement

/// The one holder that carries a live `YDocument` across an isolation
/// boundary, and the one place the safety argument for doing so is written
/// down (Phase C).
///
/// `YDocument` (from the `YSwift` fork) is a reference type wrapping yrs FFI
/// state and is not `Sendable`. Rather than let each type that needs to hand a
/// document to another isolation domain grow its own `@unchecked Sendable`
/// conformance — which is how two holders with two different (and
/// unverifiable) arguments appear — every such type wraps the document in this
/// value and becomes plainly `Sendable` itself. `OpenDocumentResult` below is
/// the first adopter; `DocumentManager`'s document handoffs are the next
/// (Phase D).
///
/// ## `@unchecked Sendable` — safety argument
///
/// - `document` is a `let`; the holder itself has no mutable state, so
///   *transferring* it is a copy of one reference and nothing else.
/// - The document it points at is **lock-confined, not isolation-confined**:
///   every raw-FFI mutation and every read on `YDocument` runs inside
///   `withExclusiveAccess` / `transact` / `transactSync`, all of which
///   serialize on the document's single `ffiLock`
///   (`yswift-fork/Sources/YSwift/YDocument.swift:53,61`). That lock is an
///   `NSRecursiveLock` **by design** — the observer path re-enters it while a
///   transaction on the same thread is open — so the guarantee is mutual
///   exclusion between threads, not non-reentrancy on one thread.
/// - So two isolation domains holding the same document is safe in exactly the
///   way two threads holding it is safe: their operations interleave at
///   transaction granularity under `ffiLock`. What it does NOT give you is
///   ordering across the sync and async transaction paths, which serialize on
///   separate queues — never split one logical batch across `transact` and
///   `transactSync` (the same invariant `DynamicModel` records).
///
/// Unwrapping is deliberately explicit (`.document`) so a reviewer can grep
/// for the points where a confined document re-enters ordinary code.
public struct ConfinedYDocument: @unchecked Sendable {
    /// The live, editable document. Every access still goes through the
    /// document's own transaction API, which takes `ffiLock`.
    public let document: YDocument

    public init(_ document: YDocument) {
        self.document = document
    }
}

// MARK: Open results

/// Result of `documents.open` / `documents.openAlias` / `documents.openRoot`.
/// Mirrors js-bao's `{ doc, metadata }` return shape (`documentsApi.ts`'s
/// `open`/`openAlias`): the live `YDocument` plus the document's locally
/// cached metadata at open time (`nil` when no metadata is stored yet).
///
/// Plainly `Sendable`: the live document is carried in a
/// `ConfinedYDocument`, so this type owns no unchecked claim of its own and
/// the compiler checks the rest (`LocalMetadataEntry` is `Sendable`).
public struct OpenDocumentResult: Sendable {
    /// The live document, in the shared confinement holder. Prefer `doc` for
    /// ordinary use; reach for this when you need to pass the document on to
    /// another isolation domain without re-stating the safety argument.
    public let confinedDoc: ConfinedYDocument

    /// The live, editable document.
    public var doc: YDocument { confinedDoc.document }

    /// Locally cached metadata for the document at open time, or `nil` when
    /// none is stored.
    public let metadata: LocalMetadataEntry?

    public init(doc: YDocument, metadata: LocalMetadataEntry?) {
        self.confinedDoc = ConfinedYDocument(doc)
        self.metadata = metadata
    }
}

// MARK: Create / update inputs
//
// `CreateDocumentOptions` lives in Options.swift (it predates this file and
// is shared with `JsBaoClient.createDocument`); it gained a `metadata` field
// and `Encodable` conformance there.

/// Options for `createWithAlias` — title and alias are both required.
///
/// `tags`, `metadata` and `documentFormat` mean here exactly what they mean on
/// `CreateDocumentOptions`: applied when the call creates the document,
/// under the same limits, refused with the same codes. Each is `nil` by default
/// and encoded only when set, so an ordinary create's request body is exactly
/// what it was before they existed — which matters, because the route now
/// REFUSES a top-level key it does not read.
public struct CreateWithAliasOptions: Encodable, Sendable {
    public var title: String
    public var alias: AliasRef
    /// Tags to attach at creation: at most ten, each at most 48 characters.
    /// An empty array is not sent.
    public var tags: [String]?
    /// Opaque metadata blob to attach at creation (≤ 4 KB serialized UTF-8).
    /// The platform round-trips it verbatim.
    public var metadata: JSONValue?
    /// The document's format, `1` or `3`, with the same meaning it has on
    /// `CreateDocumentOptions.documentFormat`. `2` (a large document) is
    /// refused with `.documentFormatUnsupported` before any request; the
    /// server refuses any other value outside the set.
    public var documentFormat: Int?

    public init(
        title: String,
        alias: AliasRef,
        tags: [String]? = nil,
        metadata: JSONValue? = nil,
        documentFormat: Int? = nil
    ) {
        self.title = title
        self.alias = alias
        self.tags = tags
        self.metadata = metadata
        self.documentFormat = documentFormat
    }

    private enum CodingKeys: String, CodingKey {
        case title, alias, tags, metadata, documentFormat
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(title, forKey: .title)
        try container.encode(alias, forKey: .alias)
        // An EMPTY list is not "no tags stated" to a route that refuses an
        // unread key, and the JS client has always dropped it, so the two
        // clients must put the same body on the wire.
        if let tags, !tags.isEmpty {
            try container.encode(tags, forKey: .tags)
        }
        try container.encodeIfPresent(metadata, forKey: .metadata)
        try container.encodeIfPresent(documentFormat, forKey: .documentFormat)
    }
}

/// Options for `getOrCreateWithAlias`.
///
/// `tags`, `metadata` and `documentFormat` apply only when this call CREATES the
/// document; an existing binding is left untouched. `documentFormat` is read
/// twice over on this idempotent route — see its own documentation.
public struct GetOrCreateWithAliasOptions: Encodable, Sendable {
    public var alias: AliasRef
    public var title: String?
    public var tags: [String]?
    /// The document's format, `1` or `3`, as on
    /// `CreateDocumentOptions.documentFormat`. `2` (a large document) is
    /// refused with `.documentFormatUnsupported` before any request.
    ///
    /// Applied when this call creates the document, and otherwise taken as a
    /// statement about the document the alias already names: a stored format
    /// that differs makes the call fail with server code
    /// `DOCUMENT_FORMAT_MISMATCH`, because an app that asks for a record-log
    /// document and is handed an ordinary one has already made the mistake
    /// this route exists to prevent. A format that agrees is echoed back on
    /// the result.
    ///
    /// `nil` — the default — states nothing, so an existing binding is answered
    /// exactly as it was before this option existed.
    public var documentFormat: Int?
    /// Opaque metadata blob to attach if a new document is created (≤ 4 KB).
    public var metadata: JSONValue?

    public init(
        alias: AliasRef,
        title: String? = nil,
        tags: [String]? = nil,
        documentFormat: Int? = nil,
        metadata: JSONValue? = nil
    ) {
        self.alias = alias
        self.title = title
        self.tags = tags
        self.documentFormat = documentFormat
        self.metadata = metadata
    }
}

/// Metadata fields to change on `update`. All keys use replace semantics:
/// omit a property to leave it unchanged. `thumbnailBlobId` and `metadata`
/// are clearable — pass `.clear` / `.null` respectively to null them out.
public struct UpdateDocumentData: Encodable, Sendable {
    public var title: String?
    /// `.value("blob123")` to set, `.clear` to remove, omit to leave as-is.
    public var thumbnailBlobId: Updatable<String>?
    /// A concrete value to set, `.null` to clear, `nil` to leave unchanged.
    public var metadata: JSONValue?

    public init(
        title: String? = nil,
        thumbnailBlobId: Updatable<String>? = nil,
        metadata: JSONValue? = nil
    ) {
        self.title = title
        self.thumbnailBlobId = thumbnailBlobId
        self.metadata = metadata
    }
}

/// Options for `delete`.
public struct DeleteDocumentOptions: Encodable, Sendable {
    /// Close the document first if it's currently open (otherwise deleting
    /// an open doc throws).
    public var forceCloseIfOpen: Bool?

    public init(forceCloseIfOpen: Bool? = nil) {
        self.forceCloseIfOpen = forceCloseIfOpen
    }
}

// MARK: Create / alias results

/// Result of `create`. Mirrors JS `Promise<{ metadata }>` — note `create`
/// returns *only* the metadata blob, not the document id.
public struct CreateDocumentResult: Decodable, Sendable {
    public let metadata: JSONValue?
}

// MARK: - Local-data eviction options
//
// `EvictDocumentOptions` (`{ force }`) lives in `Options.swift`.

/// Options for `documents.evictAll(options:)`. Mirrors js-bao's
/// `EvictAllDocumentsOptions` (`{ onlySynced }`).
public struct EvictAllDocumentsOptions: Sendable {
    /// Only evict documents whose local state is fully synced with the
    /// server, preserving any with unsynced local changes.
    public var onlySynced: Bool

    public init(onlySynced: Bool = false) {
        self.onlySynced = onlySynced
    }
}

// MARK: - Pending-create options & results

/// A document created locally but not yet committed to the server.
/// Mirrors js-bao's `listPendingCreates()` entry shape
/// (`{ documentId, title?, createdAt }`).
public struct PendingCreateInfo: Sendable, Equatable {
    public let documentId: String
    public let title: String?
    public let createdAt: String

    public init(documentId: String, title: String? = nil, createdAt: String = "") {
        self.documentId = documentId
        self.title = title
        self.createdAt = createdAt
    }
}

/// Behavior when `commitOfflineCreate` finds the document already exists on
/// the server. Mirrors js-bao's `{ onExists: "link" | "fail" }`.
public enum DocumentExistsPolicy: String, Sendable {
    /// Treat the existing server doc as the destination and clear the
    /// pending-create flag (the local-first default in js-bao).
    case link
    /// Surface the conflict via `reason: "exists"` without linking.
    case fail
}

/// Options for `documents.commitOfflineCreate(documentId:options:)`.
public struct CommitOfflineCreateOptions: Sendable {
    public var onExists: DocumentExistsPolicy

    public init(onExists: DocumentExistsPolicy = .link) {
        self.onExists = onExists
    }
}

/// Result of `documents.commitOfflineCreate`. Mirrors js-bao's
/// `{ created, linked?, reason? }`.
public struct CommitOfflineCreateResult: Sendable, Equatable {
    /// `true` when the document was freshly created on the server.
    public let created: Bool
    /// `true` when the local doc was linked to a pre-existing server doc
    /// (`onExists: .link`).
    public let linked: Bool?
    /// `true` when the server refused a pending db3 create (`reason` holds
    /// its message, and `Db3CreateFailedEvent` fired); `nil` otherwise.
    public let refused: Bool?
    /// Failure / no-op reason: `"not_pending"`, `"exists"`, or a server
    /// error message. `nil` on success.
    public let reason: String?

    public init(created: Bool, linked: Bool? = nil, refused: Bool? = nil, reason: String? = nil) {
        self.created = created
        self.linked = linked
        self.refused = refused
        self.reason = reason
    }
}

/// Options for `documents.cancelPendingCreate(documentId:options:)`.
/// Mirrors js-bao's `{ evictLocal }`.
public struct CancelPendingCreateOptions: Sendable {
    /// Also evict the document's local data after cancelling the pending
    /// create.
    public var evictLocal: Bool

    public init(evictLocal: Bool = false) {
        self.evictLocal = evictLocal
    }
}

/// Result of `createWithAlias`.
///
/// The last three are echoed only when the call applied them, which is
/// the rule every document read follows: an absent `documentFormat` means an
/// ordinary document.
public struct CreateWithAliasResult: Decodable, Sendable {
    public let documentId: String
    public let title: String?
    public let createdBy: String?
    public let createdAt: String?
    public let modifiedAt: String?
    public let alias: DocumentAliasInfo
    /// `3` for a record-log document, absent for an ordinary one.
    public let documentFormat: Int?
    /// Echoed when the call applied tags.
    public let tags: [String]?
    /// Echoed when the call applied a metadata blob.
    public let metadata: JSONValue?
}

/// Result of `getOrCreateWithAlias`. `created` reports whether a new
/// document was made (vs. an existing alias being resolved).
public struct GetOrCreateWithAliasResult: Decodable, Sendable {
    public let documentId: String
    public let title: String?
    public let createdBy: String?
    public let createdAt: String?
    public let modifiedAt: String?
    public let alias: DocumentAliasInfo
    public let created: Bool
    /// `3` for a record-log document, absent for an ordinary one — echoed on a
    /// create, and on an existing binding when the caller stated a format that
    /// agreed with the stored one.
    public let documentFormat: Int?
    /// Echoed when this call created the document and applied tags.
    public let tags: [String]?
    /// Echoed when this call created the document and applied a metadata blob.
    public let metadata: JSONValue?
}

// MARK: Permissions

/// Target for `documents.removePermission` — mirrors js-bao's
/// `string | { userId } | { email }` union. A bare string literal is a user id
/// (`"u1"` → `.userId("u1")`), matching JS where a bare string targets a user.
public enum DocumentPermissionTarget: Sendable, ExpressibleByStringLiteral {
    case userId(String)
    case email(String)
    public init(stringLiteral value: String) { self = .userId(value) }
}

// MARK: Link access ("anyone with the link")

/// The level an "anyone with the link" share confers. Mirrors js-bao's
/// `"reader" | "read-write"` union on `documents.setLinkAccess` and
/// `LinkAccessResult.linkAccess`. Link access can never confer `owner`. A level
/// this client does not know decodes as `.unknown` carrying the string sent.
public enum DocumentLinkAccessLevel: RawRepresentable, CaseIterable, Codable, Sendable, Hashable {
    case reader
    case readWrite
    /// A level this client does not know, as the server sent it.
    case unknown(String)

    /// The known levels.
    public static var allCases: [DocumentLinkAccessLevel] { [.reader, .readWrite] }

    public init(rawValue: String) {
        switch rawValue {
        case "reader": self = .reader
        case "read-write": self = .readWrite
        default: self = .unknown(rawValue)
        }
    }

    /// The wire string: `"reader"`, `"read-write"`, or the unknown level.
    public var rawValue: String {
        switch self {
        case .reader: return "reader"
        case .readWrite: return "read-write"
        case .unknown(let value): return value
        }
    }

    public init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// How the caller's effective permission on a document was obtained. Mirrors
/// js-bao's `DocumentInfo.accessSource`. `.link` means the level came from the
/// document's "anyone with the link" access floor rather than an explicit
/// grant — a link-opened document does NOT appear in `me/shared-documents`, so
/// an app that wants a "get back to it" affordance must track it itself.
/// `.app` means the level came from the db3's app access, which grants every
/// member of the app (`client.db3.setAppAccess(_:level:)`); only the `db3/*`
/// routes answer it.
/// `.resource` means the caller is a member of the platform resource that
/// holds the db3, such as an agent session, and reads it as a `reader`; only
/// the `db3/*` routes answer it.
/// `.collection` means the caller is a member of a collection that holds the
/// db3; only the `db3/*` routes answer it. There, `.group` means a member of a
/// group that holds the db3, also when the group holds it because a collection
/// is shared with the group. `Db3Info.accessSourceId` names the collection or
/// the group.
///
/// A document or db3 answer whose `accessSource` names a value this client
/// does not know decodes with `accessSource == nil`, so a later value never
/// fails the rest of the decode:
///
/// ```swift
/// let info = try await client.db3.get(db3Id)
/// if info.accessSource == .app { print("every member of the app can read this") }
/// ```
public enum DocumentAccessSource: String, Codable, Sendable {
    case owner
    case grant
    case group
    case link
    case app
    case resource
    case collection

    /// The `accessSource` under `key`: `nil` when it is absent, null, or a
    /// value this client does not know, rather than a decode failure.
    static func lenient<Key: CodingKey>(_ container: KeyedDecodingContainer<Key>, forKey key: Key) -> DocumentAccessSource? {
        guard let raw = (try? container.decodeIfPresent(String.self, forKey: key)) ?? nil else { return nil }
        return DocumentAccessSource(rawValue: raw)
    }
}

/// Result of `documents.setLinkAccess` / `clearLinkAccess` / `getLinkAccess`.
/// Mirrors js-bao's `LinkAccessResult`. `linkAccess` is `nil` when link access
/// is off — which is what `clearLinkAccess` always returns.
///
/// `linkAccessUpdatedBy` / `linkAccessUpdatedAt` are absent for a document
/// whose link access has never been set, and the server's clear response omits
/// them too, so both stay optional.
public struct LinkAccessResult: Decodable, Sendable, Equatable {
    public let documentId: String
    public let linkAccess: DocumentLinkAccessLevel?
    public let linkAccessUpdatedBy: String?
    public let linkAccessUpdatedAt: String?
    /// The db3's share link, `<db3Id>.<key>`: answered by a db3's
    /// `setLinkAccess`, `getLinkAccess` and `rotateLink` to a caller who
    /// manages the link (the db3's owner, an explicit `read-write` editor,
    /// a console admin, a function under system authority), and only
    /// while the link is keyed. Hand it to the people you share with; they
    /// open the db3 with `client.db3.useLink(_:)`.
    /// - Stability: beta
    public let link: String?
    /// Whether the db3's link is keyed: `true` when only the link opens it,
    /// `false` for a link shared before keyed links, which the db3's id alone
    /// still opens until it is rotated. Absent on a document that is not a db3.
    /// - Stability: beta
    public let linkKeyed: Bool?
}

/// A user's permission entry on a document.
///
/// `name` is `nil` for a user who has none — the server omits the key rather
/// than sending an empty string, and a user provisioned through the
/// email-code flow gets no name — so display code should fall back
/// to `email`. Mirrors js-bao's `DocumentPermissionEntry.name?: string`.
public struct DocumentPermissionEntry: Decodable, Sendable, Equatable {
    public let userId: String
    public let email: String
    public let name: String?
    public let permission: DocumentAccessLevel
    public let grantedAt: String
}

/// A group's permission entry on a document.
public struct DocumentGroupPermissionEntry: Decodable, Sendable, Equatable {
    public let documentId: String
    // DEPRECATED(#7034): the fallback goes when the server stops sending groupType.
    let groupTypeSent: String?
    /// The group's stored type; `""` when the server does not send it.
    public var groupType: String {
        groupTypeSent ?? ""
    }
    public let groupId: String
    public let permission: DocumentGrantLevel
    public let grantedAt: String
    public let grantedBy: String

    private enum CodingKeys: String, CodingKey {
        case documentId
        case groupTypeSent = "groupType"
        case groupId, permission, grantedAt, grantedBy
    }
}

/// Parameters for `grantGroupPermission`: the group, by id, and the
/// permission it gets.
public struct GrantGroupPermissionParams: Encodable, Sendable {
    /// The group's stored type; sent only by the deprecated init.
    /// - Serves: POST /app/{appId}/api/documents/{documentId}/group-permissions
    @available(*, deprecated, message: "Groups are addressed by groupId alone; omit it. Removed by #7034.")
    public var groupType: String?
    public var groupId: String
    public var permission: String

    public init(groupId: String, permission: String) {
        self.groupId = groupId
        self.permission = permission
    }

    /// - Serves: POST /app/{appId}/api/documents/{documentId}/group-permissions
    @available(*, deprecated, message: "Groups are addressed by groupId alone: use init(groupId:permission:). Removed by #7034.")
    public init(groupType: String, groupId: String, permission: String) {
        self.groupType = groupType
        self.groupId = groupId
        self.permission = permission
    }
}

/// Update document permissions for one user, or a batch. Use the
/// `.user`, `.email`, or `.batch` factory for the common cases.
public struct UpdatePermissionsData: Encodable, Sendable {
    public var userId: String?
    public var email: String?
    public var permission: String?
    public var permissions: [PermissionAssignment]?
    public var sendEmail: Bool?
    public var documentUrl: String?
    public var note: String?

    public init(
        userId: String? = nil,
        email: String? = nil,
        permission: String? = nil,
        permissions: [PermissionAssignment]? = nil,
        sendEmail: Bool? = nil,
        documentUrl: String? = nil,
        note: String? = nil
    ) {
        self.userId = userId
        self.email = email
        self.permission = permission
        self.permissions = permissions
        self.sendEmail = sendEmail
        self.documentUrl = documentUrl
        self.note = note
    }

    /// Grant/change an existing app user's permission by id.
    public static func user(
        _ userId: String,
        permission: String,
        sendEmail: Bool? = nil,
        documentUrl: String? = nil,
        note: String? = nil
    ) -> UpdatePermissionsData {
        UpdatePermissionsData(userId: userId, permission: permission, sendEmail: sendEmail, documentUrl: documentUrl, note: note)
    }

    /// Share by email (routes through the deferred-grant flow for
    /// not-yet-registered recipients).
    public static func email(
        _ email: String,
        permission: String,
        sendEmail: Bool? = nil,
        documentUrl: String? = nil,
        note: String? = nil
    ) -> UpdatePermissionsData {
        UpdatePermissionsData(email: email, permission: permission, sendEmail: sendEmail, documentUrl: documentUrl, note: note)
    }

    /// Apply several assignments in one call.
    public static func batch(
        _ permissions: [PermissionAssignment],
        sendEmail: Bool? = nil,
        documentUrl: String? = nil,
        note: String? = nil
    ) -> UpdatePermissionsData {
        UpdatePermissionsData(permissions: permissions, sendEmail: sendEmail, documentUrl: documentUrl, note: note)
    }
}

/// A single user/permission pair for a batch permission update.
public struct PermissionAssignment: Encodable, Sendable {
    public var userId: String?
    public var email: String?
    public var permission: String

    public init(userId: String? = nil, email: String? = nil, permission: String) {
        self.userId = userId
        self.email = email
        self.permission = permission
    }
}

/// Result of a direct permission grant (recipient already in the app).
public struct DirectPermissionGrant: Decodable, Sendable {
    /// `"granted"` or `"updated"`.
    public let status: String
    public let userId: String
    public let permission: DocumentGrantLevel
}

/// Result of a deferred permission grant (recipient not yet in the app).
public struct DeferredPermissionGrant: Decodable, Sendable {
    public let email: String
    public let permission: DocumentGrantLevel
    /// Always `"pending_signup"`.
    public let status: String
    public let appInvitationCreated: Bool
    public let invitationId: String
    /// Tokenized accept token; combine with your accept-page URL to build a
    /// CTA for custom invitation emails. May be `null`.
    public let inviteToken: String?
}

/// One entry in a `PermissionUpdateResult.results` array — either a direct
/// or a deferred grant, distinguished by `status`.
public enum PermissionGrant: Decodable, Sendable {
    case direct(DirectPermissionGrant)
    case deferred(DeferredPermissionGrant)

    private enum CodingKeys: String, CodingKey { case status }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let status = try c.decodeIfPresent(String.self, forKey: .status)
        if status == "pending_signup" {
            self = .deferred(try DeferredPermissionGrant(from: decoder))
        } else {
            self = .direct(try DirectPermissionGrant(from: decoder))
        }
    }
}

/// Response from `updatePermissions`.
public struct PermissionUpdateResult: Decodable, Sendable {
    public let success: Bool
    public let message: String
    /// Present when the response includes deferred (email-based) grants.
    public let results: [PermissionGrant]?
}

// MARK: Access

/// The optional body of `validateAccess`: the user to resolve access for.
public struct ValidateAccessSubjectParams: Encodable, Sendable {
    public var userId: String

    public init(userId: String) {
        self.userId = userId
    }
}

/// Result of `validateAccess` — the caller's access, or the access of the
/// user named by `userId`.
public struct DocumentAccessResult: Decodable, Sendable {
    public let success: Bool
    public let hasAccess: Bool
    public let permission: DocumentAccessLevel?
    /// How the access was obtained: `"owner"`, `"grant"`, `"group"` or
    /// `"link"`, and from `client.db3.validateAccess(_:userId:)` also `"app"`,
    /// `"resource"`, or `"collection"` for a member of a collection that holds
    /// the db3. Present whenever `hasAccess` is true.
    public let accessSource: String?
    /// With `accessSource` `"collection"`, the collection's id; with
    /// `"group"`, the group's id; `nil` otherwise. Only
    /// `client.db3.validateAccess(_:userId:)` answers it.
    public let accessSourceId: String?
    /// The SUBJECT's role in the app, always `"member"`; present only when a
    /// `userId` was named, `nil` otherwise. Decide on `permission` alone.
    /// - Serves: POST /app/{appId}/api/documents/{documentId}/validate-access#appRole
    /// - Serves: POST /app/{appId}/api/db3/{db3Id}/validate-access#appRole
    @available(*, deprecated, message: "Always \"member\": app users have no app roles. Removed by #7034.")
    public let appRole: String?
    public let error: String?
}

/// A request from a user for access to a document they can't currently see.
public struct DocumentAccessRequest: Decodable, Sendable {
    public let requestId: String
    public let documentId: String
    public let requesterId: String
    /// `"pending"`, `"approved"`, or `"denied"`.
    public let status: String
    /// `"read-write"` or `"reader"`.
    public let requestedPermission: DocumentGrantLevel
    public let message: String?
    public let createdAt: String
    public let resolvedBy: String?
    public let resolvedAt: String?
    public let grantedPermission: DocumentGrantLevel?
}

/// A short document summary attached to an access-request response.
public struct AccessRequestDocumentSummary: Decodable, Sendable, Equatable {
    public let documentId: String?
    public let title: String?
    public let tags: [String]?
    public let createdAt: String?
    public let lastModified: String?
    public let createdBy: String?
}

/// Response from `requestAccess`.
public struct DocumentAccessRequestResponse: Decodable, Sendable {
    public let success: Bool
    public let message: String
    public let request: DocumentAccessRequest
    public let document: AccessRequestDocumentSummary?
}

/// Response from `approveAccessRequest` / `denyAccessRequest`.
public struct AccessRequestResult: Decodable, Sendable {
    public let success: Bool
    public let message: String
    public let request: DocumentAccessRequest
}

/// Options for `requestAccess`.
public struct RequestAccessOptions: Encodable, Sendable {
    /// `.readWrite` or `.reader`.
    public var permission: DocumentPermission
    public var message: String?
    public var documentUrl: String?
    public var reviewUrl: String?
    public var sendEmail: Bool?

    public init(
        permission: DocumentPermission,
        message: String? = nil,
        documentUrl: String? = nil,
        reviewUrl: String? = nil,
        sendEmail: Bool? = nil
    ) {
        self.permission = permission
        self.message = message
        self.documentUrl = documentUrl
        self.reviewUrl = reviewUrl
        self.sendEmail = sendEmail
    }
}

/// Options for `approveAccessRequest`.
public struct ApproveAccessRequestOptions: Encodable, Sendable {
    public var permission: DocumentPermission?
    public var documentUrl: String?

    public init(permission: DocumentPermission? = nil, documentUrl: String? = nil) {
        self.permission = permission
        self.documentUrl = documentUrl
    }
}

/// Options for `denyAccessRequest`.
public struct DenyAccessRequestOptions: Encodable, Sendable {
    public var documentUrl: String?

    public init(documentUrl: String? = nil) {
        self.documentUrl = documentUrl
    }
}

// MARK: Invitations

/// A pending (deferred) invitation scoped to a single document.
public struct PendingInvitationEntry: Decodable, Sendable {
    public let email: String
    public let permission: DocumentGrantLevel
    public let invitationId: String
    public let createdAt: String
    public let expiresAt: String
    public let grantedBy: String?
}

/// The answer of a resource's `revokePendingInvitation`: the invitation's
/// unaccepted grants on that resource were deleted. The invitation and its
/// grants on other resources stay.
public struct PendingInvitationRevokeResult: Decodable, Sendable, Equatable {
    public let success: Bool
    /// Always `"pending_cancelled"`.
    public let status: String
    /// The invitation whose grants on the resource were revoked.
    public let invitationId: String
    /// The invited address.
    public let email: String
    /// How many unaccepted grant rows were deleted.
    public let deferredCount: Int

    public init(success: Bool, status: String, invitationId: String, email: String, deferredCount: Int) {
        self.success = success
        self.status = status
        self.invitationId = invitationId
        self.email = email
        self.deferredCount = deferredCount
    }
}

// MARK: Small result wrappers

/// `{ success }` — returned by `revokeGroupPermission`.
public struct SuccessResult: Decodable, Sendable {
    public let success: Bool
}

/// `{ success, message }` — a bare success envelope.
public struct MessageResult: Decodable, Sendable {
    public let success: Bool
    public let message: String
}

/// `{ evicted }` — returned by `close`. `evicted` is `true` only when the
/// document's local data was actually evicted; it is skipped (and reported
/// `false`) when local writes were still outstanding at close time.
public struct CloseDocumentResult: Sendable {
    public let evicted: Bool
    public init(evicted: Bool) { self.evicted = evicted }
}

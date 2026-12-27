import Foundation

// The answers of `client.db3`'s lifecycle calls: a db3 as the `db3/*` routes
// answer it, and the sync, type, app-access and custody routes' own shapes.

/// Which listing a `client.db3.listMine(_:)` row came from: the db3s you
/// hold, those shared with you, those granted to every user of the app.
public enum Db3Via: String, Sendable, CaseIterable, Codable {
    case held
    case shared
    case app
}

/// The options of `client.db3.listMine(_:)`.
///
/// ```swift
/// let shared = try await client.db3.listMine(Db3ListMineOptions(via: [.shared]))
/// ```
public struct Db3ListMineOptions: Sendable {
    /// The listings to read, always in the order `held`, `shared`, `app`. All three by default.
    public var via: [Db3Via]
    /// Rows per page: 50 by default, at most 100.
    public var limit: Int?
    /// A previous page's `nextCursor`, with the same `via`.
    public var cursor: String?

    public init(via: [Db3Via] = Db3Via.allCases, limit: Int? = nil, cursor: String? = nil) {
        self.via = via
        self.limit = limit
        self.cursor = cursor
    }
}

/// The eight fields every db3 row answer carries, decoded by one set of
/// rules that `Db3Info`, `CollectionDb3Info` and `Db3AliasResolution` read: `id` is required;
/// a null or absent `title`, `createdBy`, `createdAt` or `modifiedAt` is
/// `""`; an absent `sync` is `true`; a null or absent `custodian` or `type`
/// is `nil`.
struct Db3RowFields: Decodable, Equatable {
    let id: String
    let title: String
    let createdBy: String
    let createdAt: String
    let modifiedAt: String
    let custodian: String?
    let sync: Bool
    let type: String?

    private enum CodingKeys: String, CodingKey {
        case id, title, createdBy, createdAt, modifiedAt, custodian, sync, type
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        createdBy = try c.decodeIfPresent(String.self, forKey: .createdBy) ?? ""
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        modifiedAt = try c.decodeIfPresent(String.self, forKey: .modifiedAt) ?? ""
        custodian = try c.decodeIfPresent(String.self, forKey: .custodian)
        sync = try c.decodeIfPresent(Bool.self, forKey: .sync) ?? true
        type = try c.decodeIfPresent(String.self, forKey: .type)
    }
}

/// A db3, as `client.db3.create`, `get`, `transfer` and `listMine` answer it.
///
/// One type for every route that answers a db3: a field a route does not send
/// decodes to its default (`tags` to `[]`; `metadata`, `permission`,
/// `accessSource`, `accessSourceId`, `grantedAt` and `grantedBy` to `nil`), and a null `title`
/// to `""`. `via` is set only on a `listMine(_:)` row.
///
/// ```swift
/// let info = try await client.db3.create(title: "Orders", type: "orders")
/// print(info.id, info.type ?? "untyped", info.sync, info.custodian ?? "")
/// ```
public struct Db3Info: Decodable, Sendable, Equatable {
    public let id: String
    /// The title, `""` when it has none.
    public let title: String
    /// Who created it: a user id, or `sys:<appId>` for one the app created.
    public let createdBy: String
    public let createdAt: String
    public let modifiedAt: String
    /// Who holds it: `user:<userId>`, `app`, or the platform resource that
    /// holds it, such as `agentSession:<sessionId>`.
    public let custodian: String?
    /// Whether clients sync it over a socket (`true`, the default); a sync-off
    /// db3 is reached only through its records routes.
    public let sync: Bool
    /// The db3 type it was created with or attached to, or `nil` for an untyped db3.
    public let type: String?
    public let tags: [String]
    /// The opaque metadata blob, when the route answers it.
    public let metadata: JSONValue?
    /// The caller's level, when the route answers it (`get` for a grant
    /// holder, each `listMine` row); `nil` otherwise. A level this client
    /// does not know is `.unknown`.
    public let permission: DocumentAccessLevel?
    /// How the caller holds it, when `get` answers it (`.collection` for a
    /// member of a collection that holds it, `.group` for a member of a group
    /// that holds it, `.app` for an app grant, `.resource` for a member of the
    /// resource that holds it); `nil` when absent or a value this client does
    /// not know.
    public let accessSource: DocumentAccessSource?
    /// With `accessSource` `.collection`, the collection's id; with `.group`,
    /// the group's id; `nil` otherwise.
    public internal(set) var accessSourceId: String? = nil
    public let grantedAt: String?
    /// Who made the grant, on a `listMine` row of the `shared` listing; `nil` otherwise.
    public let grantedBy: String?
    /// The listing a `listMine(_:)` row came from; `nil` on any other answer.
    public let via: Db3Via?
    /// `true` for a db3 that lives only on this device (`create(title:localOnly: true)`).
    public let localOnly: Bool
    /// `.reader` while the db3 is public, when `get` answers it: only to a
    /// caller who manages its sharing (a console admin, a function, its
    /// owner or a read-write grantee); `nil` otherwise.
    /// - Stability: beta
    public let publicAccess: Db3PublicAccessLevel?
    /// Who last changed its public access (a user id, or `sys:<appId>` for a
    /// function), beside `publicAccess`; `nil` otherwise.
    /// - Stability: beta
    public let publicAccessUpdatedBy: String?
    /// When its public access last changed, beside `publicAccess`; `nil` otherwise.
    /// - Stability: beta
    public let publicAccessUpdatedAt: String?
    /// `false` on a `client.db3.listMine` row whose type is not one the build
    /// was generated with (`--known-types-only`); `nil` otherwise.
    /// - Stability: beta
    public internal(set) var knownType: Bool? = nil

    public init(
        id: String, title: String, createdBy: String, createdAt: String, modifiedAt: String, custodian: String?,
        sync: Bool, type: String?, tags: [String], metadata: JSONValue?, permission: DocumentAccessLevel?,
        accessSource: DocumentAccessSource?, grantedAt: String?, grantedBy: String? = nil, via: Db3Via? = nil,
        localOnly: Bool = false, publicAccess: Db3PublicAccessLevel? = nil, publicAccessUpdatedBy: String? = nil,
        publicAccessUpdatedAt: String? = nil
    ) {
        self.id = id
        self.title = title
        self.createdBy = createdBy
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
        self.custodian = custodian
        self.sync = sync
        self.type = type
        self.tags = tags
        self.metadata = metadata
        self.permission = permission
        self.accessSource = accessSource
        self.grantedAt = grantedAt
        self.grantedBy = grantedBy
        self.via = via
        self.localOnly = localOnly
        self.publicAccess = publicAccess
        self.publicAccessUpdatedBy = publicAccessUpdatedBy
        self.publicAccessUpdatedAt = publicAccessUpdatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case tags, metadata, permission, accessSource, accessSourceId, grantedAt
        case grantedBy
        case publicAccess, publicAccessUpdatedBy, publicAccessUpdatedAt
    }

    public init(from decoder: Decoder) throws {
        let row = try Db3RowFields(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = row.id
        title = row.title
        createdBy = row.createdBy
        createdAt = row.createdAt
        modifiedAt = row.modifiedAt
        custodian = row.custodian
        sync = row.sync
        type = row.type
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        metadata = try c.decodeIfPresent(JSONValue.self, forKey: .metadata)
        permission = try c.decodeIfPresent(DocumentAccessLevel.self, forKey: .permission)
        accessSource = DocumentAccessSource.lenient(c, forKey: .accessSource)
        accessSourceId = (try? c.decodeIfPresent(String.self, forKey: .accessSourceId)) ?? nil
        grantedAt = try c.decodeIfPresent(String.self, forKey: .grantedAt)
        grantedBy = try c.decodeIfPresent(String.self, forKey: .grantedBy)
        via = nil
        localOnly = false
        publicAccess = try? c.decodeIfPresent(Db3PublicAccessLevel.self, forKey: .publicAccess)
        publicAccessUpdatedBy = try c.decodeIfPresent(String.self, forKey: .publicAccessUpdatedBy)
        publicAccessUpdatedAt = try c.decodeIfPresent(String.self, forKey: .publicAccessUpdatedAt)
    }

    /// This row as the `via` listing answered it.
    func listed(via: Db3Via) -> Db3Info {
        var row = Db3Info(
            id: id, title: title, createdBy: createdBy, createdAt: createdAt, modifiedAt: modifiedAt, custodian: custodian,
            sync: sync, type: type, tags: tags, metadata: metadata, permission: permission, accessSource: accessSource,
            grantedAt: grantedAt, grantedBy: grantedBy, via: via, publicAccess: publicAccess,
            publicAccessUpdatedBy: publicAccessUpdatedBy, publicAccessUpdatedAt: publicAccessUpdatedAt
        )
        row.accessSourceId = accessSourceId
        return row
    }
}

/// A `client.db3.listMine(_:)` cursor: the listing it is in, and that
/// listing's own cursor once past its first page. It travels as the JSON
/// object `{"via": …, "cursor": …}`, the JS client's form.
struct Db3ListMineCursor: Equatable {
    let via: Db3Via
    let cursor: String?

    /// A cursor `listMine(_:)` issued, read back; `nil` for any other string
    /// (a server listing's cursor carries no `via`).
    static func decode(_ text: String) -> Db3ListMineCursor? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONDecoder().decode([String: JSONValue].self, from: data),
              let name = object["via"]?.stringValue, let via = Db3Via(rawValue: name),
              object.keys.allSatisfy({ $0 == "via" || $0 == "cursor" })
        else { return nil }
        guard let raw = object["cursor"] else { return Db3ListMineCursor(via: via, cursor: nil) }
        guard let cursor = raw.stringValue else { return nil }
        return Db3ListMineCursor(via: via, cursor: cursor)
    }

    /// The cursor as `listMine(_:)` answers it.
    var encoded: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        func json(_ value: String) -> String {
            (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
        }
        let viaPart = "\"via\":\(json(via.rawValue))"
        return "{" + viaPart + (cursor.map { ",\"cursor\":\(json($0))" } ?? "") + "}"
    }
}

/// What `client.db3.getOrCreateWithAlias(_:)` sends: the alias, and what a db3
/// created for it starts with. A db3 the alias already names is answered, not
/// changed; a stated `type` it is not of throws 409 `DB3_TYPE_MISMATCH`.
///
/// ```swift
/// let result = try await client.db3.getOrCreateWithAlias(
///     Db3GetOrCreateWithAliasOptions(alias: AliasRef(scope: .user, aliasKey: "home"), title: "Home", type: "notes")
/// )
/// let db3Id = result.id
/// ```
public struct Db3GetOrCreateWithAliasOptions: Sendable {
    public var alias: AliasRef
    public var title: String?
    public var tags: [String]?
    public var metadata: JSONValue?
    public var type: String?
    /// The alias user's level on a db3 this call creates; `nil` means
    /// `.owner`. Ignored when the alias already names a db3.
    public var permission: Db3AliasPermission?
    /// In a build generated with `--known-types-only`, send the call even
    /// when `type` is not one the build was generated with. Never sent.
    /// - Stability: beta
    public var allowUnknownType: Bool = false

    public init(
        alias: AliasRef, title: String? = nil, tags: [String]? = nil, metadata: JSONValue? = nil, type: String? = nil,
        permission: Db3AliasPermission? = nil
    ) {
        self.alias = alias
        self.title = title
        self.tags = tags
        self.metadata = metadata
        self.type = type
        self.permission = permission
    }
}

/// The alias user's level on a db3 `client.db3.getOrCreateWithAlias(_:)`
/// creates. `.reader` and `.readWrite` give the alias user one grant at that
/// level and no owner row, so a `.reader` never holds write access. Its own
/// type, not `DocumentPermission`: `admin` is not a level a create takes.
public enum Db3AliasPermission: String, Sendable, CaseIterable, Codable {
    case owner
    case readWrite = "read-write"
    case reader
}

/// What `client.db3.getOrCreateWithAlias(_:)` answers: the db3's `id`, whether
/// this call `created` it, the alias, and the db3 itself when it was created
/// (an existing one is a reference: read it with `get(_:)`).
public struct Db3GetOrCreateWithAliasResult: Decodable, Sendable, Equatable {
    public let id: String
    public let created: Bool
    public let alias: DocumentAliasInfo?
    /// The db3 this call created; `nil` when the alias already named one.
    public let db3: Db3Info?

    private enum CodingKeys: String, CodingKey {
        case id, created, alias
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        created = try c.decode(Bool.self, forKey: .created)
        alias = try c.decodeIfPresent(DocumentAliasInfo.self, forKey: .alias)
        db3 = created ? try Db3Info(from: decoder) : nil
    }
}

/// What `client.db3.aliases.resolve(_:)` answers: the db3's row, as
/// `client.db3.get(_:)` reads it, and the alias that names it.
public struct Db3AliasResolution: Decodable, Sendable, Equatable {
    public let id: String
    /// The title, `""` when it has none.
    public let title: String
    /// Who created it: a user id, or `sys:<appId>` for one the app created.
    public let createdBy: String
    public let createdAt: String
    public let modifiedAt: String
    /// Who holds it: `user:<userId>`, `app`, or the platform resource that holds it.
    public let custodian: String?
    /// Whether clients sync it over a socket.
    public let sync: Bool
    /// Its type, or `nil` for an untyped db3.
    public let type: String?
    /// The alias that names it.
    public let alias: DocumentAliasInfo

    private enum CodingKeys: String, CodingKey {
        case alias
    }

    public init(from decoder: Decoder) throws {
        let row = try Db3RowFields(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = row.id
        title = row.title
        createdBy = row.createdBy
        createdAt = row.createdAt
        modifiedAt = row.modifiedAt
        custodian = row.custodian
        sync = row.sync
        type = row.type
        alias = try c.decode(DocumentAliasInfo.self, forKey: .alias)
    }
}

/// A db3's sync state, as `client.db3.getSync(_:)` answers it.
public struct Db3SyncState: Decodable, Sendable, Equatable {
    public let id: String
    public let sync: Bool

    public init(id: String, sync: Bool) {
        self.id = id
        self.sync = sync
    }
}

/// What `client.db3.setSync(_:sync:)` answers: the state now, and whether this call changed it.
public struct Db3SyncChange: Decodable, Sendable, Equatable {
    public let id: String
    public let sync: Bool
    public let changed: Bool

    public init(id: String, sync: Bool, changed: Bool) {
        self.id = id
        self.sync = sync
        self.changed = changed
    }
}

/// One revision of a db3 type: a later push is a greater `generation`.
public struct Db3TypeRevision: Decodable, Sendable, Equatable {
    /// The push's time, in epoch milliseconds.
    public let generation: Int64
    /// The hash of the type's declarations and hook rules.
    public let hash: String

    public init(generation: Int64, hash: String) {
        self.generation = generation
        self.hash = hash
    }
}

/// The revision of a type a db3's room holds, and when it was installed.
public struct Db3InstalledType: Decodable, Sendable, Equatable {
    public let name: String
    public let revision: Db3TypeRevision
    /// When it was installed, in epoch milliseconds.
    public let installedAt: Double?

    public init(name: String, revision: Db3TypeRevision, installedAt: Double?) {
        self.name = name
        self.revision = revision
        self.installedAt = installedAt
    }
}

/// A db3's type, as `client.db3.getType(_:)` answers it: the type its row
/// names with that type's current `revision`, and what its room holds
/// (`installed`). The two differ while a push is reaching the db3, or after the
/// db3 refused one.
public struct Db3TypeState: Decodable, Sendable, Equatable {
    public let id: String
    /// The type's name, or `nil` for an untyped db3.
    public let type: String?
    public let revision: Db3TypeRevision?
    public let installed: Db3InstalledType?

    public init(id: String, type: String?, revision: Db3TypeRevision?, installed: Db3InstalledType?) {
        self.id = id
        self.type = type
        self.revision = revision
        self.installed = installed
    }
}

/// What `client.db3.setType(_:type:)` answers: the revision installed, and
/// `outcome` `committed`, or `unchanged` when the room already held it.
public struct Db3TypeChange: Decodable, Sendable, Equatable {
    public let id: String
    public let type: String
    public let revision: Db3TypeRevision
    public let outcome: String

    public init(id: String, type: String, revision: Db3TypeRevision, outcome: String) {
        self.id = id
        self.type = type
        self.revision = revision
        self.outcome = outcome
    }
}

/// The level a db3's app access grants every member of the app. Its own type,
/// not `DocumentLinkAccessLevel`: the words are the same, the grants are not.
public enum Db3AppAccessLevel: String, Codable, Sendable {
    case reader
    case readWrite = "read-write"
}

/// One collection a db3 is in, as `client.db3.listCollections(_:options:)`
/// answers it.
public struct Db3CollectionInfo: Decodable, Sendable, Equatable {
    /// The collection's id.
    public let collectionId: String
    /// The collection's name.
    public let name: String
    /// When the db3 was added to the collection (ISO 8601).
    public let addedAt: String?
    /// The user who added it.
    public let addedBy: String?

    public init(collectionId: String, name: String, addedAt: String? = nil, addedBy: String? = nil) {
        self.collectionId = collectionId
        self.name = name
        self.addedAt = addedAt
        self.addedBy = addedBy
    }
}

/// A db3's app access, as `client.db3.getAppAccess(_:)` answers it: `level` is
/// `nil` while no app grant exists.
public struct Db3AppAccess: Decodable, Sendable, Equatable {
    public let id: String
    public let level: Db3AppAccessLevel?

    public init(id: String, level: Db3AppAccessLevel?) {
        self.id = id
        self.level = level
    }
}

/// What `client.db3.setAppAccess(_:level:)` answers: the level now, and whether this call changed it.
public struct Db3AppAccessChange: Decodable, Sendable, Equatable {
    public let id: String
    public let level: Db3AppAccessLevel?
    public let changed: Bool

    public init(id: String, level: Db3AppAccessLevel?, changed: Bool) {
        self.id = id
        self.level = level
        self.changed = changed
    }
}

/// The level a db3's public access carries: `.reader`, the only one. A
/// property of the db3, not a sharing level: it lets nobody open, sync, list
/// or read the db3 through a db3 route.
/// - Stability: beta
public enum Db3PublicAccessLevel: String, Codable, Sendable {
    case reader
}

/// What `client.db3.permissions(_:).setPublicAccess(_:)` answers: the level
/// now, whether this call changed it, and the app's `signedOutAccess`
/// setting, which decides whether public access is honoured yet.
/// - Stability: beta
public struct Db3PublicAccessChange: Decodable, Sendable, Equatable {
    public let id: String
    public let level: Db3PublicAccessLevel?
    public let changed: Bool
    public let signedOutAccess: Bool

    public init(id: String, level: Db3PublicAccessLevel?, changed: Bool, signedOutAccess: Bool) {
        self.id = id
        self.level = level
        self.changed = changed
        self.signedOutAccess = signedOutAccess
    }
}

/// What `client.db3.setOwnerRow(_:present:)` answers: the custodian, whether
/// its owner row now exists, and whether this call changed that.
public struct Db3OwnerRowChange: Decodable, Sendable, Equatable {
    public let id: String
    public let custodian: String?
    public let ownerRow: Bool
    public let changed: Bool

    public init(id: String, custodian: String?, ownerRow: Bool, changed: Bool) {
        self.id = id
        self.custodian = custodian
        self.ownerRow = ownerRow
        self.changed = changed
    }
}

// MARK: - client.db3.changes(_:)

/// A container `client.db3.changes(_:)` reports on: the app-wide grant, one
/// of your groups, or a collection you reach (as a member or through a group).
/// Pass a page's `Db3ChangeSource.container` back as `source` to list its
/// changed db3s.
public enum Db3ChangesContainer: Sendable, Hashable {
    case appWide
    case group(groupType: String, groupId: String)
    case collection(collectionId: String)

    /// The container as the `source` query parameter names it.
    var queryJSON: String {
        let fields: SourceQuery
        switch self {
        case .appWide: fields = SourceQuery(appWide: true)
        case let .group(groupType, groupId): fields = SourceQuery(groupType: groupType, groupId: groupId)
        case let .collection(collectionId): fields = SourceQuery(collectionId: collectionId)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(fields)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    /// The `source` query parameter's fields; a field left nil is omitted.
    private struct SourceQuery: Encodable {
        var appWide: Bool?
        var groupType: String?
        var groupId: String?
        var collectionId: String?
    }
}

/// Why a db3 is on a `client.db3.changes(_:)` page. `current` on a call
/// without `since`; `modified` and `accessGained` for a db3 you reach; the
/// removals `accessLost`, `deleted` and `removed` (taken out of the expanded
/// container) carry only the id. A reason this client does not know decodes
/// as `.unknown`. Mirrors JS `Db3ChangeReason`.
public enum Db3ChangeReason: RawRepresentable, Codable, Sendable, Hashable {
    case modified
    case accessGained
    case current
    case accessLost
    case deleted
    case removed
    /// A reason this client does not know, as the server sent it.
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "modified": self = .modified
        case "access-gained": self = .accessGained
        case "current": self = .current
        case "access-lost": self = .accessLost
        case "deleted": self = .deleted
        case "removed": self = .removed
        default: self = .unknown(rawValue)
        }
    }

    /// The wire string.
    public var rawValue: String {
        switch self {
        case .modified: return "modified"
        case .accessGained: return "access-gained"
        case .current: return "current"
        case .accessLost: return "access-lost"
        case .deleted: return "deleted"
        case .removed: return "removed"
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

/// Why a container is on a `client.db3.changes(_:)` page: `modified` (with a
/// count), `accessGained`, `accessLost` or `current`. A reason this client
/// does not know decodes as `.unknown`.
public enum Db3ChangeSourceReason: RawRepresentable, Codable, Sendable, Hashable {
    case modified
    case accessGained
    case accessLost
    case current
    /// A reason this client does not know, as the server sent it.
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "modified": self = .modified
        case "access-gained": self = .accessGained
        case "access-lost": self = .accessLost
        case "current": self = .current
        default: self = .unknown(rawValue)
        }
    }

    /// The wire string.
    public var rawValue: String {
        switch self {
        case .modified: return "modified"
        case .accessGained: return "access-gained"
        case .accessLost: return "access-lost"
        case .current: return "current"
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

/// Why a `client.db3.changes(_:)` page asks you to start over. `building`
/// and `lag` come with no list: wait `retryAfter` seconds and call again with
/// the same `since`. `generation` and `expired` page the full current state:
/// replace what you hold with it.
public enum Db3ChangesResyncReason: RawRepresentable, Codable, Sendable, Hashable {
    case building
    case lag
    case generation
    case expired
    /// A reason this client does not know, as the server sent it.
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "building": self = .building
        case "lag": self = .lag
        case "generation": self = .generation
        case "expired": self = .expired
        default: self = .unknown(rawValue)
        }
    }

    /// The wire string.
    public var rawValue: String {
        switch self {
        case .building: return "building"
        case .lag: return "lag"
        case .generation: return "generation"
        case .expired: return "expired"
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

/// One db3 on a `client.db3.changes(_:)` page. A db3 you reach carries its
/// title, tags, type, `modifiedAt`, custodian and your `permission`. A
/// removal (`isRemoval`) carries only the id and reason: it can name a db3
/// you never held, so drop an id you do not hold.
public struct Db3ChangeItem: Decodable, Sendable, Equatable {
    public let id: String
    public let reason: Db3ChangeReason
    /// The title, or `nil` on a removal.
    public let title: String?
    /// The tags, `[]` on a removal.
    public let tags: [String]
    public let type: String?
    public let modifiedAt: String?
    public let custodian: String?
    /// Your level through a direct, group or app-wide grant, or `nil` on a removal.
    public let permission: DocumentAccessLevel?

    /// Whether the item says to drop the db3 (`accessLost`, `deleted`, `removed`).
    public var isRemoval: Bool {
        switch reason {
        case .accessLost, .deleted, .removed: return true
        default: return false
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, reason, title, tags, type, modifiedAt, custodian, permission
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        reason = try c.decode(Db3ChangeReason.self, forKey: .reason)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        type = try c.decodeIfPresent(String.self, forKey: .type)
        modifiedAt = try c.decodeIfPresent(String.self, forKey: .modifiedAt)
        custodian = try c.decodeIfPresent(String.self, forKey: .custodian)
        permission = try c.decodeIfPresent(DocumentAccessLevel.self, forKey: .permission)
    }
}

/// One container on a `client.db3.changes(_:)` page. `modified` carries how
/// many of its db3s changed (exact up to 100, then `more`) and the latest
/// change; pass `container` back as `source` to list them.
public struct Db3ChangeSource: Decodable, Sendable, Equatable {
    public let container: Db3ChangesContainer
    public let reason: Db3ChangeSourceReason
    public let changed: Int?
    public let more: Bool?
    public let latestChangeAt: String?

    private enum CodingKeys: String, CodingKey {
        case appWide, groupType, groupId, collectionId, reason, changed, more, latestChangeAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if try c.decodeIfPresent(Bool.self, forKey: .appWide) == true {
            container = .appWide
        } else if let collectionId = try c.decodeIfPresent(String.self, forKey: .collectionId) {
            container = .collection(collectionId: collectionId)
        } else {
            container = .group(
                groupType: try c.decode(String.self, forKey: .groupType),
                groupId: try c.decode(String.self, forKey: .groupId)
            )
        }
        reason = try c.decode(Db3ChangeSourceReason.self, forKey: .reason)
        changed = try c.decodeIfPresent(Int.self, forKey: .changed)
        more = try c.decodeIfPresent(Bool.self, forKey: .more)
        latestChangeAt = try c.decodeIfPresent(String.self, forKey: .latestChangeAt)
    }
}

/// A `client.db3.changes(_:)` resync: why, and how long to wait.
public struct Db3ChangesResync: Decodable, Sendable, Equatable {
    public let reason: Db3ChangesResyncReason
    /// Seconds to wait before calling again (`building`, `lag`).
    public let retryAfter: Int?
}

/// One page of `client.db3.changes(_:)`.
public struct Db3ChangesPage: Decodable, Sendable, Equatable {
    public let items: [Db3ChangeItem]
    public let sources: [Db3ChangeSource]
    /// Set when you must wait or take the full current state; `nil` otherwise.
    public let resyncRequired: Db3ChangesResync?
    /// How current the answer is, or `nil` when the directory could not say.
    public let asOf: String?
    /// On the last page: the `since` to pass next time. `nil` before it.
    public let since: String?
    public let nextCursor: String?
    public let hasMore: Bool

    private enum CodingKeys: String, CodingKey {
        case items, sources, resyncRequired, asOf, since, nextCursor, hasMore
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.decodeIfPresent([Db3ChangeItem].self, forKey: .items) ?? []
        sources = try c.decodeIfPresent([Db3ChangeSource].self, forKey: .sources) ?? []
        resyncRequired = try c.decodeIfPresent(Db3ChangesResync.self, forKey: .resyncRequired)
        asOf = try c.decodeIfPresent(String.self, forKey: .asOf)
        since = try c.decodeIfPresent(String.self, forKey: .since)
        nextCursor = try c.decodeIfPresent(String.self, forKey: .nextCursor)
        hasMore = try c.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
    }
}

/// The options of `client.db3.changes(_:)`. All are optional.
///
/// ```swift
/// let page = try await client.db3.changes(Db3ChangesOptions(since: lastSince))
/// ```
public struct Db3ChangesOptions: Sendable {
    /// The last page's `since` from your previous walk; `nil` for the full current state.
    public var since: String?
    /// One container to list the changed db3s of (a page's `Db3ChangeSource.container`).
    public var source: Db3ChangesContainer?
    /// Every changed db3 as an item, with no sources. Not with `source`.
    public var expandAll: Bool
    /// A previous page's `nextCursor`, with the same `since`, `source` and `expandAll`.
    public var cursor: String?
    /// Entries per page: 100 by default, at most 100.
    public var limit: Int?

    public init(since: String? = nil, source: Db3ChangesContainer? = nil, expandAll: Bool = false, cursor: String? = nil, limit: Int? = nil) {
        self.since = since
        self.source = source
        self.expandAll = expandAll
        self.cursor = cursor
        self.limit = limit
    }
}

/// The order of a `client.db3.search(_:)` page: best `score` first, or newest
/// `modifiedAt` first (ties by id).
public enum Db3SearchOrder: String, Sendable, Hashable {
    case relevance
    case modifiedAt
}

/// The options of `client.db3.search(_:)`. All are optional; with none it
/// lists every db3 you reach, newest first.
///
/// ```swift
/// let page = try await client.db3.search(Db3SearchOptions(text: "quarterly report", tags: ["finance"]))
/// ```
public struct Db3SearchOptions: Sendable {
    /// Title text, matched as a db3 `$search` matches it: 1 to 256 characters with at least one word.
    public var text: String?
    /// With `text`: match any word instead of every word.
    public var matchAnyWord: Bool
    /// With `text`: match every word as a word prefix.
    public var prefix: Bool
    /// 1 to 10 tags; a db3 must carry every one.
    public var tags: [String]?
    /// A db3 type name: only db3s of that type.
    public var type: String?
    /// An ISO-8601 instant: only db3s whose `modifiedAt` is at or after the start of its minute. Access changes do not count.
    public var changedSince: String?
    /// `.relevance` (the default with `text`; needs `text`) or `.modifiedAt` (the default without it).
    public var orderBy: Db3SearchOrder?
    /// Items per page: 100 by default, at most 100.
    public var limit: Int?
    /// A previous page's `nextCursor`, with the same filters and order.
    public var cursor: String?

    public init(
        text: String? = nil, matchAnyWord: Bool = false, prefix: Bool = false, tags: [String]? = nil, type: String? = nil,
        changedSince: String? = nil, orderBy: Db3SearchOrder? = nil, limit: Int? = nil, cursor: String? = nil
    ) {
        self.text = text
        self.matchAnyWord = matchAnyWord
        self.prefix = prefix
        self.tags = tags
        self.type = type
        self.changedSince = changedSince
        self.orderBy = orderBy
        self.limit = limit
        self.cursor = cursor
    }
}

/// A db3 you reach, on a `client.db3.search(_:)` page.
public struct Db3SearchItem: Decodable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let tags: [String]
    /// The db3's type, or `nil`.
    public let type: String?
    public let modifiedAt: String?
    public let custodian: String?
    /// Your level, from the permission check.
    public let permission: DocumentAccessLevel
    /// With `text`: the title's relevance, higher is better. Approximate across the app's directory shards.
    public let score: Double?

    private enum CodingKeys: String, CodingKey {
        case id, title, tags, type, modifiedAt, custodian, permission, score
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        type = try c.decodeIfPresent(String.self, forKey: .type)
        modifiedAt = try c.decodeIfPresent(String.self, forKey: .modifiedAt)
        custodian = try c.decodeIfPresent(String.self, forKey: .custodian)
        permission = try c.decode(DocumentAccessLevel.self, forKey: .permission)
        score = try c.decodeIfPresent(Double.self, forKey: .score)
    }
}

/// One page of `client.db3.search(_:)`.
public struct Db3SearchPage: Decodable, Sendable, Equatable {
    /// May hold fewer than `limit` items, or none, while `hasMore` is true.
    public let items: [Db3SearchItem]
    /// How current the answer is: the send time of the newest heartbeat the app's directory applied. A liveness signal (the directory is moving), not a promise that every earlier change has been applied, since notices are not ordered.
    public let asOf: String
    public let nextCursor: String?
    public let hasMore: Bool

    private enum CodingKeys: String, CodingKey {
        case items, asOf, nextCursor, hasMore
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.decodeIfPresent([Db3SearchItem].self, forKey: .items) ?? []
        asOf = try c.decodeIfPresent(String.self, forKey: .asOf) ?? ""
        nextCursor = try c.decodeIfPresent(String.self, forKey: .nextCursor)
        hasMore = try c.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
    }
}

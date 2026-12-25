import Foundation

// MARK: - A db3's state on this device

/// Where a db3 is on this client: `idle` (no subscription, or never loaded),
/// `opening` (asking the room), `loading` (a first load, or a full reload of
/// its rows), `catchingUp` (changes since the last sync arriving), `live`
/// (subscribed and up to date), `reconnecting` (subscribed while the socket is
/// down), `gone` (the room refused this user access). The raw values are the
/// JS client's `Db3Phase`.
public enum Db3Phase: String, Sendable, Equatable {
    case idle
    case opening
    case loading
    case catchingUp = "catching-up"
    case live
    case reconnecting
    case gone
}

/// How far a `loading` or `catchingUp` phase is, when the room said how much is coming.
public struct Db3Progress: Sendable, Equatable {
    /// What `done` and `total` count.
    public enum Unit: String, Sendable, Equatable {
        /// Chunks of a load.
        case chunks
        /// Entries of a catch-up.
        case entries
    }

    public let done: Int
    public let total: Int
    public let unit: Unit

    public init(done: Int, total: Int, unit: Unit) {
        self.done = done
        self.total = total
        self.unit = unit
    }
}

/// The last permission a client learned for a db3, in the JS client's names;
/// `refused` once the room refused this user access.
public enum Db3Permission: String, Sendable, Equatable {
    case reader
    case readWrite = "read-write"
    case owner
    @available(*, deprecated, message: "No answer sends admin: a console administrator's access is owner.")
    case admin
    case refused
}

/// Why a db3's last open attempt failed, or why it is `gone`.
public struct Db3StateError: Sendable, Equatable {
    public let code: String
    public let message: String
    /// For `DB3_TYPE_REFUSED` on a db3 that lives only on this device, what
    /// kept the build's declarations from being installed, named as a
    /// synced db3's push refusal names it; `nil` otherwise.
    public let reasons: [Db3TypeRefusalReason]?

    public init(code: String, message: String) {
        self.code = code
        self.message = message
        self.reasons = nil
    }

    /// An error carrying the faults that refused a type's declarations.
    public init(code: String, message: String, reasons: [Db3TypeRefusalReason]) {
        self.code = code
        self.message = message
        self.reasons = reasons
    }
}

/// One fault that kept a type's declarations from being installed on a db3:
/// where (`models.<model>`, `models.<model>.fields.<field>` or
/// `models.<model>.constraints.<name>`), why, and what the copy holds that
/// breaks it.
///
/// ```swift
/// for reason in try await client.db3.state(db3Id).error?.reasons ?? [] { print(reason.path, reason.reason) }
/// ```
public struct Db3TypeRefusalReason: Sendable, Equatable {
    /// Where the fault is.
    public let path: String
    /// Why it refuses the declarations.
    public let reason: String
    /// Records of a model the declarations do not declare, or holding a value they do not take.
    public let rows: Int?
    /// Keys a unique constraint finds held by more than one record.
    public let duplicates: Int?
    /// Up to three of those keys, or `[id, value]` pairs of those values.
    public let samples: [[JSONValue]]?

    public init(path: String, reason: String, rows: Int? = nil, duplicates: Int? = nil, samples: [[JSONValue]]? = nil) {
        self.path = path
        self.reason = reason
        self.rows = rows
        self.duplicates = duplicates
        self.samples = samples
    }
}

/// How far a device's copy of one db3 is behind the server, as a device page
/// (`PagedQueryResult.drift`) or ``Db3State/drift`` reports it.
///
/// ```swift
/// if let drift = try await client.db3.state(db3Id).drift, drift.entriesBehind > 0 {
///     print("\(drift.entriesBehind) behind as of \(drift.asOf)")
/// }
/// ```
public struct Db3Drift: Sendable, Equatable {
    /// Entries the server had accepted that this copy has not applied, when
    /// it last heard the server's position: a lower bound, since the server
    /// may have accepted more since ``asOf``.
    public let entriesBehind: Int
    /// When this device last heard the server's position.
    public let asOf: Date
    /// Whether this client's session of the db3 is open now, so the bound is kept current.
    public let live: Bool
    /// Writes made on this device the server has not judged yet.
    public let pendingWrites: Int

    public init(entriesBehind: Int, asOf: Date, live: Bool, pendingWrites: Int) {
        self.entriesBehind = entriesBehind
        self.asOf = asOf
        self.live = live
        self.pendingWrites = pendingWrites
    }
}

/// When a device's copy of a db3 may start having its offline writes refused,
/// as ``Db3State/offlineWrites`` and ``Db3StoredEntry/offlineWrites`` report it.
///
/// ```swift
/// if let offline = try await client.db3.state(db3Id).offlineWrites {
///     print(offline.expired ? "reconnect to write again" : "writes accepted until \(offline.deadline)")
/// }
/// ```
public struct Db3OfflineWrites: Sendable, Equatable {
    /// The time, on this device's clock, after which the server may refuse
    /// the copy's offline writes. The server sets it, early by at least the
    /// round trip of the request it answered and ten minutes.
    public let deadline: Date
    /// Whether the deadline has passed. A new write to the copy then fails
    /// with `DOCUMENT_OFFLINE_WINDOW_EXPIRED` until it is live again, unless
    /// the client was created with `offlineWriteDeadline: .report`.
    public let expired: Bool

    public init(deadline: Date, expired: Bool) {
        self.deadline = deadline
        self.expired = expired
    }
}

/// The most drift a device read accepts (`QueryOptions.maxDrift`): a copy more
/// than `entries` behind, or whose position was last heard more than `age`
/// seconds ago, is refused `DB3_DRIFT_EXCEEDED`. `Db3MaxDrift()` refuses only a
/// db3 whose position was never heard. A db3 that lives only on this device
/// always passes; the read never waits.
///
/// ```swift
/// let page = try Note.queryPaged(nil, options: QueryOptions(db3: [db3Id], maxDrift: Db3MaxDrift(entries: 100, age: 60)))
/// ```
public struct Db3MaxDrift: Sendable, Equatable {
    /// The most entries behind the copy may be.
    public var entries: Int?
    /// The most seconds since the server's position was last heard.
    public var age: TimeInterval?

    public init(entries: Int? = nil, age: TimeInterval? = nil) {
        self.entries = entries
        self.age = age
    }
}

/// A db3's state on this device, as `client.db3.state(_:)`, a subscription's
/// `state` and `Db3StateEvent` answer it.
///
/// ```swift
/// let state = try await client.db3.state(db3Id)
/// if !state.resident { try await client.db3.subscribe(db3Id).available() }
/// ```
public struct Db3State: Sendable, Equatable {
    /// The db3.
    public let id: String
    /// Whether this device holds a readable copy: a load or catch-up completed
    /// here (an empty db3 that synced included), or it was created here and
    /// has not synced yet. A resident db3 answers queries and takes writes
    /// while unsubscribed.
    public let resident: Bool
    /// Whether this client holds at least one subscription to it.
    public let subscribed: Bool
    /// Where its load is.
    public let phase: Db3Phase
    /// How far a `loading` or `catchingUp` phase is, when the room said how much is coming.
    public let progress: Db3Progress?
    /// The room's log number this copy has caught up to (0 before any sync).
    public let cursor: Int
    /// How many records the local copy holds.
    public let rows: Int
    /// When a load or catch-up last completed on this device, or `nil` when none has.
    public let lastSyncAt: Date?
    /// Writes made on this device the room has not judged yet.
    public let pendingWrites: Int
    /// The last permission this client learned for the db3; `refused` once the room refused access.
    public let permission: Db3Permission?
    /// Why the last open attempt failed, why the db3 is `gone`, or why the
    /// server refused a create made on this device (`Db3CreateFailedEvent`).
    public let error: Db3StateError?
    /// Whether it was created on this device and the server does not have it
    /// yet: a `client.db3.create` of your own synced db3, until its commit
    /// lands (and while the server refuses it, `error` naming why).
    public let pendingCreate: Bool
    /// Whether it lives only on this device (`client.db3.create(title:localOnly:
    /// true)`): never sent to the server, so it is never `pendingCreate`, its
    /// `pendingWrites` and `lastSyncAt` stay `0` and `nil`, and its phase is
    /// `live` while subscribed and `idle` otherwise.
    public let localOnly: Bool
    /// How far this copy is behind the server: ``Db3Drift/entriesBehind`` (a
    /// lower bound, as of ``Db3Drift/asOf``), ``Db3Drift/live`` (whether the
    /// phase is `live`) and ``Db3Drift/pendingWrites``. Kept on the device,
    /// so it is reported offline and after a restart. `nil` until the
    /// server's position is first heard, and on a db3 that lives only on this
    /// device. A device page reports the same (`PagedQueryResult.drift`).
    public let drift: Db3Drift?
    /// Each index the db3's room places on this device, with how it stands
    /// here, as `client.db3.indexes.local(_:)` lists them. Present while the
    /// copy is bound to this client (empty when no index is placed on
    /// devices); `nil` on a copy not bound here and on a `gone` db3.
    /// `Db3StateEvent` fires when a status changes.
    public let indexes: [Db3LocalIndex]?
    /// When the copy's offline writes may start being refused, while it is
    /// not live: the deadline the server last gave this device, kept with the
    /// copy so it is reported offline and after a restart, and whether it has
    /// passed. `nil` while the db3 is `live`, on a db3 that lives only on this
    /// device or was created here and never synced, on a `gone` db3, and on a
    /// copy the server never gave a deadline. `Db3StateEvent` fires when
    /// `expired` turns; `Db3WriteDeadlineEvent` announces it.
    public let offlineWrites: Db3OfflineWrites?

    public init(
        id: String, resident: Bool, subscribed: Bool, phase: Db3Phase, progress: Db3Progress?, cursor: Int, rows: Int,
        lastSyncAt: Date?, pendingWrites: Int, permission: Db3Permission?, error: Db3StateError?, pendingCreate: Bool = false,
        localOnly: Bool = false, drift: Db3Drift? = nil, indexes: [Db3LocalIndex]? = nil, offlineWrites: Db3OfflineWrites? = nil
    ) {
        self.id = id
        self.resident = resident
        self.subscribed = subscribed
        self.phase = phase
        self.progress = progress
        self.cursor = cursor
        self.rows = rows
        self.lastSyncAt = lastSyncAt
        self.pendingWrites = pendingWrites
        self.permission = permission
        self.error = error
        self.pendingCreate = pendingCreate
        self.localOnly = localOnly
        self.drift = drift
        self.indexes = indexes
        self.offlineWrites = offlineWrites
    }
}

// MARK: - The db3:* events

/// Payload for `.db3State`: a db3's new state. Emitted only when it changed.
public struct Db3StateEvent: Sendable, Equatable {
    public let state: Db3State

    public init(state: Db3State) {
        self.state = state
    }
}

/// Payload for `.db3Ready`: a subscription reached `live`. Once per subscribe, not per reconnect.
public struct Db3ReadyEvent: Sendable, Equatable {
    public let id: String

    public init(id: String) {
        self.id = id
    }
}

/// One changed record of a `Db3RowsEvent`, with its row (`nil` once the record is gone).
public struct Db3RowChange: Sendable, Equatable {
    public let model: String
    public let id: String
    public let row: [String: JSONValue]?

    public init(model: String, id: String, row: [String: JSONValue]?) {
        self.model = model
        self.id = id
        self.row = row
    }
}

/// Payload for `.db3Rows`: records of a db3 changed in the local copy.
public struct Db3RowsEvent: Sendable, Equatable {
    /// Who changed them: `local` for this device's own optimistic write,
    /// applied before the room has seen it; `sibling` for another client on
    /// the same store (never on Apple platforms, where one process holds a
    /// store); `remote` for the room changing the local copy — a change
    /// relayed from elsewhere, but also the room correcting or reverting
    /// this client's own write (a server-stamped field, or a refusal that
    /// rolls the write back).
    public enum Origin: String, Sendable, Equatable, CaseIterable {
        case local
        case remote
        case sibling
    }

    public let id: String
    /// The changed records and their rows.
    public let changes: [Db3RowChange]
    public let origin: Origin
    /// For a change in bulk (a load), the models whose records changed;
    /// `changes` then lists only some of them.
    public let models: [String]?

    public init(id: String, changes: [Db3RowChange], origin: Origin, models: [String]?) {
        self.id = id
        self.changes = changes
        self.origin = origin
        self.models = models
    }
}

/// Payload for `.db3WriteRefused`: writes to a db3 were handed back. The same
/// fields as the `DocumentWriteRefusedEvent` emitted with it.
public struct Db3WriteRefusedEvent: Sendable {
    public let documentId: String
    public let model: String
    public let recordId: String
    /// Why, typed: `.writeAccessDenied`, `.documentStorePurged`, `.documentConstraintViolated`, ….
    public let error: JsBaoError
    /// Every handed-back write with its values, in the order they were made.
    public let writes: [RecordLogRefusedWrite]?
    /// The record already holding the key, for a constraint refusal.
    public let conflictingRecord: RecordLogRecordKey?
    /// For `DB3_CONDITION_NOT_MET`, the record whose guard failed and the
    /// room's row of it; for `DB3_RECORD_NOT_FOUND`, the record an increment
    /// named (`row == nil`).
    public let current: RecordLogCurrentRecord?

    /// The db3 form of a `DocumentWriteRefusedEvent`.
    /// - Parameter event: The refusal as `document:write-refused` carries it.
    public init(_ event: DocumentWriteRefusedEvent) {
        documentId = event.documentId
        model = event.model
        recordId = event.recordId
        error = event.error
        writes = event.writes
        conflictingRecord = event.conflictingRecord
        current = event.current
    }
}

/// Payload for `.db3WriteDeadline`: a db3 copy that is not live is near its
/// write deadline (`.approaching`, once the time left reaches the client's
/// lead, 24 hours by default) or past it (`.expired`). Each fires once per
/// deadline; a new deadline, set when the copy syncs again, arms both again.
public struct Db3WriteDeadlineEvent: Sendable, Equatable {
    /// How near the deadline is.
    public enum Phase: String, Sendable, Equatable, CaseIterable {
        case approaching
        case expired
    }

    public let id: String
    /// The time after which the server may refuse the copy's offline writes, on this device's clock.
    public let deadline: Date
    public let phase: Phase

    public init(id: String, deadline: Date, phase: Phase) {
        self.id = id
        self.deadline = deadline
        self.phase = phase
    }
}

/// Payload for `.db3AccessRequestCreated`: someone asked for access to a db3
/// this user owns. The same fields as the `DocumentAccessRequestCreatedEvent`
/// delivered just before it; `documentId` is the db3's id.
public struct Db3AccessRequestCreatedEvent: Sendable, Equatable {
    public let requestId: String
    public let documentId: String
    public let requesterId: String
    /// `"read-write"` or `"reader"`.
    public let requestedPermission: String
    /// Always `"pending"`.
    public let status: String
    public let requesterEmail: String?
    public let requesterName: String?
    /// The requester's note, when they wrote one.
    public let message: String?
    /// When the request was made, ISO 8601.
    public let createdAt: String?
    public let title: String?
    public let document: AccessRequestDocumentSummary?

    /// The db3 form of a `DocumentAccessRequestCreatedEvent`.
    /// - Parameter event: The request as `document:access-request-created` carries it.
    public init(_ event: DocumentAccessRequestCreatedEvent) {
        requestId = event.requestId
        documentId = event.documentId
        requesterId = event.requesterId
        requestedPermission = event.requestedPermission
        status = event.status
        requesterEmail = event.requesterEmail
        requesterName = event.requesterName
        message = event.message
        createdAt = event.createdAt
        title = event.title
        document = event.document
    }
}

/// Payload for `.db3AccessRequestResolved`: an access request on a db3 was
/// approved or denied. The same fields as the
/// `DocumentAccessRequestResolvedEvent` delivered just before it.
public struct Db3AccessRequestResolvedEvent: Sendable, Equatable {
    public let requestId: String
    public let documentId: String
    public let requesterId: String
    /// `"read-write"` or `"reader"`.
    public let requestedPermission: String
    /// `"approved"` or `"denied"`.
    public let status: String
    /// `"read-write"` or `"reader"`, when approved.
    public let grantedPermission: String?
    /// The user who approved or denied it.
    public let resolvedBy: String?
    /// When it was resolved, ISO 8601.
    public let resolvedAt: String?
    public let title: String?
    public let document: AccessRequestDocumentSummary?

    /// The db3 form of a `DocumentAccessRequestResolvedEvent`.
    /// - Parameter event: The outcome as `document:access-request-resolved` carries it.
    public init(_ event: DocumentAccessRequestResolvedEvent) {
        requestId = event.requestId
        documentId = event.documentId
        requesterId = event.requesterId
        requestedPermission = event.requestedPermission
        status = event.status
        grantedPermission = event.grantedPermission
        resolvedBy = event.resolvedBy
        resolvedAt = event.resolvedAt
        title = event.title
        document = event.document
    }
}

/// Payload for `.db3Evicted`: a db3's records left this device.
public struct Db3EvictedEvent: Sendable, Equatable {
    /// `explicit` for `client.db3.evict` (or another door's eviction),
    /// `retention` for the retention policy's sweep.
    public enum Reason: String, Sendable, Equatable, CaseIterable {
        case explicit
        case retention
    }

    public let id: String
    public let reason: Reason

    public init(id: String, reason: Reason) {
        self.id = id
        self.reason = reason
    }
}

/// Payload for `.db3Gone`: the room will not sync the db3 with this client.
/// `.permission` (`DB3_ACCESS_REFUSED`): it refused this user access (a
/// revoked grant). `.syncOff` (`DB3_SYNC_OFF`): the db3's sync was turned
/// off; new writes are refused until it is on again, and a subscribe then
/// opens it as before. `.clientOutdated` (`DB3_CLIENT_OUTDATED`): it needs a
/// newer client; update the client to sync the db3. `.deleted`
/// (`DB3_DELETED`): the db3 was deleted; evict it to remove the copy. Either
/// way its rows stay readable on the device, and writes made before are kept
/// until the room judges them.
///
/// ```swift
/// let watching = sub.observe { event in
///     if case .gone(let gone) = event, gone.reason == .syncOff { print("\(gone.id) is server-only now") }
/// }
/// ```
public struct Db3GoneEvent: Sendable, Equatable {
    /// Why the db3 is gone.
    public enum Reason: String, Sendable, Equatable {
        case permission
        case clientOutdated = "client-outdated"
        case syncOff = "sync-off"
        case deleted
    }

    public let id: String
    public let reason: Reason
    /// `DB3_ACCESS_REFUSED` for `.permission`, `DB3_SYNC_OFF` for `.syncOff`,
    /// `DB3_CLIENT_OUTDATED` for `.clientOutdated`, `DB3_DELETED` for `.deleted`.
    public let code: String

    public init(id: String) {
        self.init(id: id, reason: .permission)
    }

    public init(id: String, reason: Reason) {
        self.id = id
        self.reason = reason
        switch reason {
        case .permission: self.code = JsBaoErrorCode.db3AccessRefused.rawValue
        case .clientOutdated: self.code = JsBaoErrorCode.db3ClientOutdated.rawValue
        case .syncOff: self.code = JsBaoErrorCode.db3SyncOff.rawValue
        case .deleted: self.code = JsBaoErrorCode.db3Deleted.rawValue
        }
    }
}

/// Payload for `.db3Error`: an open attempt of a db3 failed (not for being
/// offline or refused). The client retries.
public struct Db3ErrorEvent: Sendable, Equatable {
    public let id: String
    public let code: String
    public let message: String

    public init(id: String, code: String, message: String) {
        self.id = id
        self.code = code
        self.message = message
    }
}

/// Payload for `.db3Created`: the server has the db3 `client.db3.create` (or
/// the alias call) created. A create of your own synced db3 fires it when its
/// commit lands.
public struct Db3CreatedEvent: Sendable, Equatable {
    public let id: String

    public init(id: String) {
        self.id = id
    }
}

/// Payload for `.db3CreateFailed`: the server refused a `client.db3.create`
/// (or the alias call). For a create of your own synced db3, `id` names it:
/// `create` had already returned, and the db3's rows stay readable, with
/// `state.pendingCreate` true, until `commitOfflineCreate(documentId:)`
/// succeeds or a forced evict removes them. A create the server mints the id
/// of (sync off, or naming a custodian) created nothing, and its call threw.
public struct Db3CreateFailedEvent: Sendable, Equatable {
    /// The refusal's code, as the thrown error carries it.
    public let code: String
    public let message: String
    /// The title asked for.
    public let title: String?
    /// The type asked for, or `nil`.
    public let type: String?
    /// The id this client minted for the db3; `nil` when the server mints it.
    public let id: String?

    public init(code: String, message: String, title: String?, type: String?, id: String? = nil) {
        self.code = code
        self.message = message
        self.title = title
        self.type = type
        self.id = id
    }
}

extension Db3StateEvent: JsBaoEventPayload {
    public static var eventKey: JsBaoEvent { .db3State }
}

extension Db3CreatedEvent: JsBaoEventPayload {
    public static var eventKey: JsBaoEvent { .db3Created }
}

extension Db3CreateFailedEvent: JsBaoEventPayload {
    public static var eventKey: JsBaoEvent { .db3CreateFailed }
}

extension Db3ReadyEvent: JsBaoEventPayload {
    public static var eventKey: JsBaoEvent { .db3Ready }
}

extension Db3RowsEvent: JsBaoEventPayload {
    public static var eventKey: JsBaoEvent { .db3Rows }
}

extension Db3WriteRefusedEvent: JsBaoEventPayload {
    public static var eventKey: JsBaoEvent { .db3WriteRefused }
}

extension Db3WriteDeadlineEvent: JsBaoEventPayload {
    public static var eventKey: JsBaoEvent { .db3WriteDeadline }
}

extension Db3AccessRequestCreatedEvent: JsBaoEventPayload {
    public static var eventKey: JsBaoEvent { .db3AccessRequestCreated }
}

extension Db3AccessRequestResolvedEvent: JsBaoEventPayload {
    public static var eventKey: JsBaoEvent { .db3AccessRequestResolved }
}

extension Db3EvictedEvent: JsBaoEventPayload {
    public static var eventKey: JsBaoEvent { .db3Evicted }
}

extension Db3GoneEvent: JsBaoEventPayload {
    public static var eventKey: JsBaoEvent { .db3Gone }
}

extension Db3ErrorEvent: JsBaoEventPayload {
    public static var eventKey: JsBaoEvent { .db3Error }
}

// MARK: - The change feed's events

/// One db3 in a `Db3ChangedEvent`. `modified` (content or metadata changed)
/// and `accessGained` carry `changedAt`; a removal (`isRemoval`: `accessLost`
/// or `deleted`) carries only the id and can name a db3 you never held, so
/// drop an id you do not hold. A reason this client does not know, sent by a
/// newer server, is `.unknown(raw)`: call `client.db3.changes(_:)`. Mirrors
/// JS `Db3LiveChange`.
public struct Db3LiveChange: Sendable, Equatable {
    public let id: String
    public let reason: Db3ChangeReason
    /// When the change was applied; `nil` on a removal.
    public let changedAt: String?

    public init(id: String, reason: Db3ChangeReason, changedAt: String?) {
        self.id = id
        self.reason = reason
        self.changedAt = changedAt
    }

    /// Whether the change says to drop the db3 (`accessLost`, `deleted`, `removed`).
    public var isRemoval: Bool {
        switch reason {
        case .accessLost, .deleted, .removed: return true
        default: return false
        }
    }

    /// The entry of a `db3:changed` frame, or `nil` when a required field is
    /// missing: a string `id` and `reason`, and a string `changedAt` on
    /// `modified` and `access-gained`.
    static func fromFrameEntry(_ entry: JSONValue) -> Db3LiveChange? {
        guard let fields = entry.objectValue,
              let id = fields["id"]?.stringValue,
              let raw = fields["reason"]?.stringValue else { return nil }
        let reason = Db3ChangeReason(rawValue: raw)
        let changedAt = fields["changedAt"]?.stringValue
        switch reason {
        case .modified, .accessGained:
            guard let changedAt else { return nil }
            return Db3LiveChange(id: id, reason: reason, changedAt: changedAt)
        case .accessLost, .deleted, .removed:
            return Db3LiveChange(id: id, reason: reason, changedAt: nil)
        default:
            return Db3LiveChange(id: id, reason: reason, changedAt: changedAt)
        }
    }
}

/// One container in a `SourceChangedEvent`: the app-wide grant, a group or a
/// collection, with why. `modified` means db3s in it changed; `accessGained`
/// and `accessLost` mean you gained or lost the container itself. Pass
/// `container` as `Db3ChangesOptions(source:)` to list its changed db3s.
/// Mirrors JS `Db3LiveSourceChange`.
public struct Db3LiveSourceChange: Sendable, Equatable {
    public let container: Db3ChangesContainer
    public let reason: Db3ChangeSourceReason

    public init(container: Db3ChangesContainer, reason: Db3ChangeSourceReason) {
        self.container = container
        self.reason = reason
    }

    /// The entry of a `source:changed` frame, or `nil` when it has no string
    /// `reason` or none of the three container forms.
    static func fromFrameEntry(_ entry: JSONValue) -> Db3LiveSourceChange? {
        guard let fields = entry.objectValue, let raw = fields["reason"]?.stringValue else { return nil }
        let container: Db3ChangesContainer
        if fields["appWide"]?.boolValue == true {
            container = .appWide
        } else if let groupType = fields["groupType"]?.stringValue, let groupId = fields["groupId"]?.stringValue {
            container = .group(groupType: groupType, groupId: groupId)
        } else if let collectionId = fields["collectionId"]?.stringValue {
            container = .collection(collectionId: collectionId)
        } else {
            return nil
        }
        return Db3LiveSourceChange(container: container, reason: Db3ChangeSourceReason(rawValue: raw))
    }
}

/// Payload for `.db3Changed`: db3s you reach directly changed, or you gained
/// or lost one. A hint to call `client.db3.changes(_:)`, which is the truth;
/// `more` means there was more than this event carries.
///
/// ```swift
/// // Keep the subscription: dropping it cancels it.
/// subscription = client.observeOnMainActor(Db3ChangedEvent.self) { event in
///     Task { await refresh() }
/// }
/// ```
public struct Db3ChangedEvent: Sendable, Equatable {
    public let changes: [Db3LiveChange]
    public let more: Bool

    public init(changes: [Db3LiveChange], more: Bool) {
        self.changes = changes
        self.more = more
    }
}

/// Payload for `.sourceChanged`: activity inside containers you reach
/// through (at most one entry per container per batch, never one per db3),
/// or a container gained or lost. A hint to call `client.db3.changes(_:)`;
/// `more` means there was more than this event carries.
public struct SourceChangedEvent: Sendable, Equatable {
    public let sources: [Db3LiveSourceChange]
    public let more: Bool

    public init(sources: [Db3LiveSourceChange], more: Bool) {
        self.sources = sources
        self.more = more
    }
}

extension Db3ChangedEvent: JsBaoEventPayload {
    public static var eventKey: JsBaoEvent { .db3Changed }
}

extension SourceChangedEvent: JsBaoEventPayload {
    public static var eventKey: JsBaoEvent { .sourceChanged }
}

/// What a change-feed frame raises: its event, or nothing.
enum Db3FeedFrameRead<Event> {
    case event(Event)
    /// The frame's list is missing or not an array.
    case noList
    /// An empty list and no `more`.
    case empty

    /// Read a frame's `list` with `read`; an entry `read` refuses (or that is
    /// not JSON) is left out and sets `more`. Each entry is lowered to a
    /// `JSONValue` first, so no untyped dictionary is read here.
    static func read<Entry>(
        _ list: Any?, more: Any?, entry read: (JSONValue) -> Entry?, build: ([Entry], Bool) -> Event
    ) -> Db3FeedFrameRead<Event> {
        guard let list = list as? [Any] else { return .noList }
        var incomplete = (more.flatMap { try? JSONValue(jsonAny: $0) })?.boolValue == true
        var entries: [Entry] = []
        for item in list {
            if let value = try? JSONValue(jsonAny: item, subject: "Change feed entries"), let entry = read(value) {
                entries.append(entry)
            } else {
                incomplete = true
            }
        }
        if entries.isEmpty && !incomplete { return .empty }
        return .event(build(entries, incomplete))
    }
}

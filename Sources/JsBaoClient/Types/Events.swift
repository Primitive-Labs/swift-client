import Foundation

// MARK: - Event delivery metadata

/// When an event was emitted, and where it sits in the emitter's emit order.
///
/// Delivered alongside the payload by
/// ``JsBaoClient/observeOnMainActor(_:withDelivery:)``. Both fields are captured
/// inside the emit itself, before any handler or stream sees the payload, so a
/// handler that runs a hop later — or several hops later, on a busy main
/// thread — still reports the instant the client emitted rather than the instant
/// it got around to handling. That difference is the whole point: a tool
/// measuring client latency from the handler's own clock measures scheduler
/// latency along with it.
///
/// ```swift
/// subscription = client.observeOnMainActor(DocumentLoadedEvent.self, withDelivery: { event, delivery in
///     let hop = Date().timeIntervalSince(delivery.emittedAt)
///     timeline.append(row(event, at: delivery.emittedAt, order: delivery.sequence, hop: hop))
/// })
/// ```
public struct EventDelivery: Sendable {
    /// The wall-clock instant the event was emitted.
    ///
    /// Wall clock, so it can be compared against timestamps from outside the
    /// process — which also means it can move backwards when the system clock
    /// is adjusted between two emits. Sort on ``sequence`` when order has to
    /// hold regardless.
    public let emittedAt: Date

    /// Position in this emitter's **emit** order, starting at 1 and increasing
    /// by one per emit across all event keys.
    ///
    /// Emit order, never delivery order. A handler that emits a second event
    /// synchronously gives that nested event a *higher* sequence even though
    /// the nested delivery finishes first — the number records when the emit
    /// was entered, not when any handler completed.
    ///
    /// Per emitter, so per client: two `JsBaoClient` instances in one process
    /// count independently and their sequences must not be compared.
    public let sequence: UInt64

    public init(emittedAt: Date, sequence: UInt64) {
        self.emittedAt = emittedAt
        self.sequence = sequence
    }
}

// MARK: - Connection Status

public enum ConnectionStatus: String, Sendable {
    case connecting
    case connected
    case disconnected
}

// MARK: - Network Mode

public enum NetworkMode: String, Sendable, Codable {
    case auto
    case online
    case offline
}

// MARK: - Document Permission

public enum DocumentPermission: String, Sendable, Codable {
    case owner
    case readWrite = "read-write"
    case reader
    @available(*, deprecated, message: "No answer sends admin: a console administrator's access is owner.")
    case admin
}

// MARK: - Wait For Load Mode

public enum WaitForLoadMode: String, Sendable {
    case local
    case network
    case localIfAvailableElseNetwork
}

// MARK: - Start Network Mode

public enum StartNetworkMode: String, Sendable {
    case immediate
    case afterLocalPersistence = "afterIndexedDb"
    case manual
}

// MARK: - Event Types

/// Every event key the client can deliver.
///
/// Each key has exactly one `JsBaoEventPayload` type, which is what
/// `client.stream(for:)` resolves a subscription from. There are no
/// exceptions: the three never-emitted or Swift-only cases (`auth`,
/// `blobsUploadQueued`, `remoteUpdate`) were removed with the rest of the
/// deprecated surface.
///
/// Not `CaseIterable`: the compiler declines to synthesize it for an enum with
/// `@available` cases. `JsBaoEventPayloadTests` reads the case list out of this
/// file instead, so a newly added event still has to come with a payload type.
public enum JsBaoEvent: String, Sendable {
    case status
    case networkMode

    case authSuccess = "auth-success"
    case authFailed = "auth-failed"
    case authState = "auth:state"
    case offlineAuthEnabled = "offlineAuth:enabled"
    case offlineAuthUnlocked = "offlineAuth:unlocked"
    case offlineAuthFailed = "offlineAuth:failed"
    case offlineAuthRenewed = "offlineAuth:renewed"
    case offlineAuthRevoked = "offlineAuth:revoked"
    case documentLoaded
    case documentClosed
    case sync
    case awareness
    case blobsUploadProgress = "blobs:upload-progress"
    case blobsUploadCompleted = "blobs:upload-completed"
    case blobsUploadFailed = "blobs:upload-failed"
    case blobsUploadPaused = "blobs:upload-paused"
    case blobsUploadResumed = "blobs:upload-resumed"
    case blobsQueueDrained = "blobs:queue-drained"
    case permission
    case meUpdated
    /// Live mirror of a durable in-app notification. Payload:
    /// `NotificationEvent`. Emitted when the signed-in user receives an in-app
    /// notification while connected. Mirrors the JS client's `notification`
    /// event; fetch older rows via `client.notifications.list()`.
    case notification
    /// A message a server function published to a channel this client joined.
    /// Payload: `ChannelMessageEvent`. Mirrors JS `channelMessage`.
    case channelMessage
    /// A channel subscribe the server refused when nothing was waiting on it
    /// — the reconnect re-issue of an expired grant. Payload:
    /// `ChannelSubscribeFailedEvent`. Mirrors JS `channelSubscribeFailed`.
    case channelSubscribeFailed
    /// A message a server function sent straight to this user or connection
    /// with `ctx.users.send` / `ctx.connections.send`. Payload:
    /// `DirectMessageEvent`. Mirrors JS `directMessage`.
    case directMessage
    case documentMetadataChanged
    case pendingCreateFailed
    case authRefreshDeferred = "auth-refresh-deferred"

    // ── JS events not previously surfaced on Swift ────────────────
    // Added in the parity pass so cross-platform code can subscribe
    // by name without a quiet no-op. Each emission site is in the
    // file that owns the underlying signal; see corresponding payload
    // structs below for the data shape.
    case authLogout = "auth:logout"
    /// Fires when logout teardown finishes. Mirrors JS `auth:logout:complete`
    /// (`src/client/JsBaoClient.ts` `logout()`): JS emits `auth:logout`
    /// immediately on entry, then `auth:logout:complete` after the
    /// best-effort server logout, networking shutdown, and auth-state
    /// teardown have all run. Payload is `{}` on JS;
    /// `AuthLogoutCompleteEvent` is the (empty) Swift analog.
    case authLogoutComplete = "auth:logout:complete"
    case authOnlineRequired = "auth:onlineAuthRequired"
    case connectionClose = "connection-close"
    case connectionError = "connection-error"
    case documentOpened
    case documentCreateCommitFailed
    case error
    case meUpdateFailed
    case offlineAuthExpiringSoon = "offlineAuth:expiringSoon"
    case pendingCreateCommitted
    case schemaDiscovered = "schema-discovered"
    case syncPerf
    case documentSyncStateChanged
    /// Every write a record-log document's room refused, handed back with what
    /// it wrote. Raised for EVERY door — `create`, `update`, `save`, `upsert`,
    /// the string-set verbs, `delete(id:)` and the record field setters — and
    /// the doors that can throw throw the same error as well. The JS client's
    /// `document:write-refused`, by that name.
    case documentWriteRefused = "document:write-refused"
    // Appended for the reason `JsBaoErrorCode.documentFormatMismatch` is: a case
    // inserted into an enum shifts every later ordinal, and a stale incremental
    // test build then reads each one as its neighbour (#3436's hazard).
    /// The platform refused a document because the format this client believed
    /// it had is not the format the platform resolved. The document is
    /// closed when this arrives, with its store intact; an open that was waiting
    /// on the network throws the same error as well. The JS client's
    /// `document:format-mismatch`, by that name.
    case documentFormatMismatch = "document:format-mismatch"

    // ── Cache lifecycle (parity with JS KvCache) ──────────────────
    /// Fires after a successful network refresh of a cached entry.
    /// Mirrors JS `KvCache`'s `cacheUpdated` (`src/client/kv-cache.ts`),
    /// emitted from the network path in `KvCache.fetchCached`. Payload:
    /// `CacheUpdatedEvent` (`key` / `updatedAt` / `source` / `value`).
    case cacheUpdated
    /// Fires when a network refresh of a cached entry throws. Mirrors
    /// JS `KvCache`'s `cacheUpdateFailed` (`src/client/kv-cache.ts`).
    /// Payload: `CacheUpdateFailedEvent` (`key` / `error`).
    case cacheUpdateFailed
    // Appended, as `documentFormatMismatch` was, so no earlier case's ordinal moves.
    /// A session you own or belong to changed for you: activity, a read mark,
    /// a status change, a rename, a member change, a removal or a delete.
    /// Payload: `AgentSessionChangedEvent`. Mirrors JS `agentSessionChanged`;
    /// `agents.sessions.watch` and an open session view apply it for you.
    case agentSessionChanged
    // The `client.db3` events, appended for the same reason; each is the JS
    // client's key verbatim. A `Db3Subscription` delivers its own db3's.
    /// A db3's state on this device changed. Payload: `Db3StateEvent`.
    case db3State = "db3:state"
    /// A subscription reached `live`, once per subscribe. Payload: `Db3ReadyEvent`.
    case db3Ready = "db3:ready"
    /// Records of a db3 changed in the local copy. Payload: `Db3RowsEvent`.
    case db3Rows = "db3:rows"
    /// Writes to a db3 were handed back. Payload: `Db3WriteRefusedEvent`.
    case db3WriteRefused = "db3:write-refused"
    /// A db3's records left this device. Payload: `Db3EvictedEvent`.
    case db3Evicted = "db3:evicted"
    /// The room refused this user access to a db3. Payload: `Db3GoneEvent`.
    case db3Gone = "db3:gone"
    /// An open attempt of a db3 failed; the client retries. Payload: `Db3ErrorEvent`.
    case db3Error = "db3:error"
    // Appended (#4921), so no earlier case's ordinal moves.
    /// The server has a db3 `client.db3.create` made. Payload: `Db3CreatedEvent`.
    case db3Created = "db3:created"
    /// The server refused a `client.db3.create`. Payload: `Db3CreateFailedEvent`.
    case db3CreateFailed = "db3:create-failed"
    // The access-request events, appended for the same reason; each is the JS
    // client's key verbatim. The `document:` pair follows the deprecated
    // documents family; a db3 request also sends the `db3:` pair.
    /// Someone asked for access to a document this user owns. Payload:
    /// `DocumentAccessRequestCreatedEvent`.
    case documentAccessRequestCreated = "document:access-request-created"
    /// An access request on a document was approved or denied. Payload:
    /// `DocumentAccessRequestResolvedEvent`.
    case documentAccessRequestResolved = "document:access-request-resolved"
    /// Someone asked for access to a db3 this user owns. Payload:
    /// `Db3AccessRequestCreatedEvent`.
    case db3AccessRequestCreated = "db3:access-request-created"
    /// An access request on a db3 was approved or denied. Payload:
    /// `Db3AccessRequestResolvedEvent`.
    case db3AccessRequestResolved = "db3:access-request-resolved"
    // Appended (#6679), so no earlier case's ordinal moves.
    /// A db3 copy that is not live is near its write deadline, or past it.
    /// Payload: `Db3WriteDeadlineEvent`.
    case db3WriteDeadline = "db3:write-deadline"
    // Appended (#7028), so no earlier case's ordinal moves.
    /// One app-API request or request-shaped socket operation finished, with
    /// how long it took. Payload: `RequestTimingEvent`.
    case requestTiming
    // The change feed's events (#6886), appended so no earlier case's ordinal
    // moves; each is the JS client's key verbatim.
    /// db3s this user reaches directly changed, or access to one was gained
    /// or lost; a hint to call `client.db3.changes(_:)`. Payload: `Db3ChangedEvent`.
    case db3Changed
    /// Activity inside containers this user reaches through, or a container
    /// gained or lost; a hint to call `client.db3.changes(_:)`. Payload:
    /// `SourceChangedEvent`.
    case sourceChanged
}

// MARK: - Event Payloads

/// How a timed request travelled (``RequestTimingEvent/transport``).
public enum RequestTimingTransport: String, Sendable, Equatable {
    /// An HTTP call to the app API.
    case http
    /// A request-shaped WebSocket operation.
    case ws
}

/// Payload for `.requestTiming`: one timed app-API call or request-shaped
/// socket operation. Field for field the JS client's `RequestTimingEvent`.
///
/// The client emits one for every HTTP call to the app API (one per attempt,
/// so a 401 that is refreshed and retried emits two) and for the socket
/// operations `channel.subscribe`, `document.uploadUrl` and
/// `document.stateVectorCheck`, whether or not `performanceReporting` is on.
public struct RequestTimingEvent: Sendable, Equatable {
    /// `.http` for an app-API call, `.ws` for a socket operation.
    public let transport: RequestTimingTransport
    /// The HTTP method, or `WS`.
    public let method: String
    /// The path after `/app/{appId}/api`, without its query; the operation name for `.ws`.
    public let path: String
    /// The path with id-shaped segments replaced by `:id`; the operation name for `.ws`.
    public let route: String
    /// Milliseconds from sending until the response's status and headers were
    /// handed to the client (`.ws`: until the answering frame arrived).
    public let durationMs: Double
    /// The HTTP status; `nil` when no answer arrived, and for `.ws`.
    public let status: Int?
    /// True for a 2xx answer, or a socket operation that was answered.
    public let ok: Bool
    /// The `total` entry of the response's `Server-Timing`; `nil` when absent, and for `.ws`.
    public let serverMs: Double?
    /// `durationMs - serverMs`, floored at 0: the network-and-device share; `nil` when `serverMs` is.
    public let networkMs: Double?
    /// Each `Server-Timing` entry's `dur` by name; `nil` when the header is absent or does not parse.
    public let serverTiming: [String: Double]?
    /// The `CF-Ray` id without its `-<colo>` suffix (16 lowercase hex characters); `nil` otherwise.
    public let requestId: String?
    /// `durationMs` over the slow threshold: 500 ms unless `performanceReporting` sets another.
    public let slow: Bool

    public init(
        transport: RequestTimingTransport,
        method: String,
        path: String,
        route: String,
        durationMs: Double,
        status: Int?,
        ok: Bool,
        serverMs: Double?,
        networkMs: Double?,
        serverTiming: [String: Double]?,
        requestId: String?,
        slow: Bool
    ) {
        self.transport = transport
        self.method = method
        self.path = path
        self.route = route
        self.durationMs = durationMs
        self.status = status
        self.ok = ok
        self.serverMs = serverMs
        self.networkMs = networkMs
        self.serverTiming = serverTiming
        self.requestId = requestId
        self.slow = slow
    }
}

public struct StatusChangedEvent: Sendable {
    public let status: ConnectionStatus
}

public struct NetworkModeEvent: Sendable {
    public let mode: NetworkMode
    public let isOnline: Bool
    public let reason: String?
}

public struct AuthSuccessEvent: Sendable {
    public let token: String
    public let previousToken: String?
    public let cause: String?
}

public struct AuthFailedEvent: Sendable {
    public let message: String?
    public let reason: String?
}

public struct AuthStateEvent: Sendable {
    /// A user is known: signed in with a token, or known offline.
    public let authenticated: Bool
    public let mode: NetworkMode
    public let userId: String?
    /// The user is known but no token is held: an offline identity, from an
    /// unlocked grant or a launch that resumed the last signed-in user.
    public let offline: Bool

    init(authenticated: Bool, mode: NetworkMode, userId: String?, offline: Bool = false) {
        self.authenticated = authenticated
        self.mode = mode
        self.userId = userId
        self.offline = offline
    }
}

public struct DocumentLoadedEvent: Sendable {
    public let documentId: String
    /// Where the doc was loaded from. Matches js-bao's value vocabulary:
    /// - `"local"`   — offline-store hydration (SQLite on Apple,
    ///                  IndexedDB on the browser, in-memory in tests)
    /// - `"server"` — fresh sync from the WebSocket
    /// - `"indexeddb"` — browser-only, never emitted on Swift
    public let source: String
    public let hadData: Bool
    public let bytes: Int?
    public let elapsedMs: Double
}

public struct DocumentClosedEvent: Sendable {
    public let documentId: String
}

public struct SyncEvent: Sendable {
    public let documentId: String
    public let synced: Bool
}

/// Payload for `.awareness`. Mirrors the JS client's `AwarenessEvent`
/// (`src/client/JsBaoClient.ts`) field-for-field: a **delta** of client
/// IDs whose presence state changed — `added` (new clients), `updated`
/// (existing clients with new state), `removed` (clients whose state was
/// cleared). To read the actual states, call
/// `client.getAwarenessStates(documentId:)` with the delivered IDs —
/// same pattern as JS.
///
/// (this replaced the previous Swift-only full-snapshot `states`
/// payload, which JS never delivered.)
public struct AwarenessEvent: Sendable {
    public let documentId: String
    public let added: [String]
    public let updated: [String]
    public let removed: [String]

    public init(documentId: String, added: [String], updated: [String], removed: [String]) {
        self.documentId = documentId
        self.added = added
        self.updated = updated
        self.removed = removed
    }
}

/// Payload for `.permission`. JS delivers `permission` as a plain string
/// (`"owner" | "read-write" | "reader" | "admin"`); Swift keeps a typed
/// enum whose `rawValue`s are exactly those wire strings (decision:
/// typed accessor with matching observable value). Read
/// `event.permission.rawValue` for the JS-identical string — also exposed
/// directly as `permissionRaw`.
public struct PermissionEvent: Sendable {
    public let documentId: String
    public let permission: DocumentPermission

    /// The JS wire string for `permission` (e.g. `"read-write"`).
    public var permissionRaw: String { permission.rawValue }
}

/// Typed payload for `.documentMetadataChanged`. Mirrors the JS
/// client's `documentMetadataChanged` event and the server-side
/// `docMetadata` frame. `metadata` is nil when `action == "deleted"`
/// (the server clears the metadata as part of the delete/revoke).
public struct DocumentMetadataChangedEvent: Sendable {
    public let documentId: String
    /// `"created" | "updated" | "deleted" | "evicted"`. See the JS
    /// client's `documentMetadataChanged` docs for the full vocabulary.
    public let action: String
    public let metadata: [String: JSONValue]?
    public let changedFields: [String]?
    /// Where the change originated. Always present. Matches js-bao's
    /// `documentMetadataChanged.source` vocabulary field-for-field:
    /// - `"local"`  — write originated on this device
    /// - `"server"` — the server pushed it over the WebSocket
    /// - `"idb"`    — replayed from local persistence. JS uses this value
    ///   for IndexedDB-originated changes; Swift maps its SQLite
    ///   offline-store hydration to the **same wire value** so
    ///   cross-platform subscribers see one vocabulary. (Neither client
    ///   currently emits a hydration-sourced change — the value is
    ///   declared in both type surfaces and reserved for that path.)
    public let source: String

    public init(
        documentId: String,
        action: String,
        metadata: [String: JSONValue]? = nil,
        changedFields: [String]? = nil,
        source: String
    ) {
        self.documentId = documentId
        self.action = action
        self.metadata = metadata
        self.changedFields = changedFields
        self.source = source
    }
}

/// Payload for `blobs:upload-progress`. Mirrors the JS client's
/// `BlobUploadProgressEvent` (`src/client/JsBaoClient.ts`) field-for-field:
/// it carries the full upload-queue record, not a byte-transfer delta. The
/// Swift `BlobManager` emits this from its queue, so every field is sourced
/// from the tracked `UploadTask`.
public struct BlobUploadProgressEvent: Sendable {
    public let documentId: String
    public let blobId: String
    public let queueId: String
    public let filename: String
    public let contentType: String
    public let numBytes: Int
    /// `"queued" | "uploading" | "pending" | "paused"`.
    public let status: String
    public let attempts: Int
    /// Epoch seconds of the next scheduled attempt (JS uses ms; Swift's
    /// `UploadTask.nextAttemptAt` is a `TimeInterval`/epoch-seconds).
    public let nextAttemptAt: TimeInterval
    public let retainLocal: Bool?
    public let lastError: String?
    /// Epoch seconds of the last update to the queue record.
    public let updatedAt: TimeInterval

    public init(
        documentId: String,
        blobId: String,
        queueId: String,
        filename: String,
        contentType: String,
        numBytes: Int,
        status: String,
        attempts: Int,
        nextAttemptAt: TimeInterval,
        retainLocal: Bool? = nil,
        lastError: String? = nil,
        updatedAt: TimeInterval
    ) {
        self.documentId = documentId
        self.blobId = blobId
        self.queueId = queueId
        self.filename = filename
        self.contentType = contentType
        self.numBytes = numBytes
        self.status = status
        self.attempts = attempts
        self.nextAttemptAt = nextAttemptAt
        self.retainLocal = retainLocal
        self.lastError = lastError
        self.updatedAt = updatedAt
    }
}

/// Payload for `blobs:upload-completed`. Mirrors the JS client's
/// `BlobUploadCompletedEvent` field-for-field.
public struct BlobUploadCompletedEvent: Sendable {
    public let documentId: String
    public let blobId: String
    public let queueId: String
    public let filename: String
    public let contentType: String
    public let numBytes: Int
    public let attempts: Int
    public let retainLocal: Bool?
    public let updatedAt: TimeInterval

    public init(
        documentId: String,
        blobId: String,
        queueId: String,
        filename: String,
        contentType: String,
        numBytes: Int,
        attempts: Int,
        retainLocal: Bool? = nil,
        updatedAt: TimeInterval
    ) {
        self.documentId = documentId
        self.blobId = blobId
        self.queueId = queueId
        self.filename = filename
        self.contentType = contentType
        self.numBytes = numBytes
        self.attempts = attempts
        self.retainLocal = retainLocal
        self.updatedAt = updatedAt
    }
}

/// Payload for `blobs:upload-paused`. Mirrors the JS client's
/// `emitUploadPaused` payload (`src/client/internal/blobManager.ts`)
/// field-for-field: the full queue record at pause time.
public struct BlobUploadPausedEvent: Sendable {
    public let documentId: String
    public let blobId: String
    public let queueId: String
    public let filename: String
    public let contentType: String
    public let numBytes: Int
    public let attempts: Int
    public let retainLocal: Bool?
    public let updatedAt: TimeInterval

    public init(
        documentId: String,
        blobId: String,
        queueId: String,
        filename: String,
        contentType: String,
        numBytes: Int,
        attempts: Int,
        retainLocal: Bool? = nil,
        updatedAt: TimeInterval
    ) {
        self.documentId = documentId
        self.blobId = blobId
        self.queueId = queueId
        self.filename = filename
        self.contentType = contentType
        self.numBytes = numBytes
        self.attempts = attempts
        self.retainLocal = retainLocal
        self.updatedAt = updatedAt
    }
}

/// Payload for `blobs:upload-resumed`. Mirrors the JS client's
/// `emitUploadResumed` payload field-for-field (same record shape as
/// `BlobUploadPausedEvent`).
public struct BlobUploadResumedEvent: Sendable {
    public let documentId: String
    public let blobId: String
    public let queueId: String
    public let filename: String
    public let contentType: String
    public let numBytes: Int
    public let attempts: Int
    public let retainLocal: Bool?
    public let updatedAt: TimeInterval

    public init(
        documentId: String,
        blobId: String,
        queueId: String,
        filename: String,
        contentType: String,
        numBytes: Int,
        attempts: Int,
        retainLocal: Bool? = nil,
        updatedAt: TimeInterval
    ) {
        self.documentId = documentId
        self.blobId = blobId
        self.queueId = queueId
        self.filename = filename
        self.contentType = contentType
        self.numBytes = numBytes
        self.attempts = attempts
        self.retainLocal = retainLocal
        self.updatedAt = updatedAt
    }
}

/// Payload for `blobs:upload-failed`. Mirrors the JS client's
/// `BlobUploadFailedEvent` field-for-field. `lastError` is optional to
/// match JS (`lastError?: string`).
public struct BlobUploadFailedEvent: Sendable {
    public let documentId: String
    public let blobId: String
    public let queueId: String
    public let filename: String
    public let contentType: String
    public let numBytes: Int
    public let attempts: Int
    public let retainLocal: Bool?
    public let lastError: String?
    /// The server's error `code` for the failure (for example
    /// `SIGNED_UPLOAD_EXPIRED`), when it sent one; `nil` for a network failure.
    public let lastErrorCode: String?
    public let willRetry: Bool
    public let nextAttemptAt: TimeInterval
    public let updatedAt: TimeInterval

    public init(
        documentId: String,
        blobId: String,
        queueId: String,
        filename: String,
        contentType: String,
        numBytes: Int,
        attempts: Int,
        retainLocal: Bool? = nil,
        lastError: String? = nil,
        lastErrorCode: String? = nil,
        willRetry: Bool,
        nextAttemptAt: TimeInterval,
        updatedAt: TimeInterval
    ) {
        self.documentId = documentId
        self.blobId = blobId
        self.queueId = queueId
        self.filename = filename
        self.contentType = contentType
        self.numBytes = numBytes
        self.attempts = attempts
        self.retainLocal = retainLocal
        self.lastError = lastError
        self.lastErrorCode = lastErrorCode
        self.willRetry = willRetry
        self.nextAttemptAt = nextAttemptAt
        self.updatedAt = updatedAt
    }
}

/// Payload for `.notification`
/// (`for await e in client.stream(for: NotificationEvent.self)`).
///
/// Real-time mirror of a durable in-app notification. Mirrors
/// the JS client's `NotificationEvent` (`src/client/JsBaoClient.ts`)
/// field-for-field, including optionality. Emitted over the `notification`
/// channel when the signed-in user receives an in-app notification while
/// connected. The durable inbox row is the source of truth — fetch it (and
/// older rows) via `client.notifications.list()`.
public struct NotificationEvent: Sendable, Equatable {
    public let notificationId: String
    public let title: String
    public let body: String
    public let iconUrl: String?
    public let deepLink: String?
    /// Where the send came from, e.g. `workflowKey:runKey` or `api:<userId>`.
    public let sourceRef: String?
    public let createdAt: String

    public init(
        notificationId: String,
        title: String,
        body: String,
        iconUrl: String? = nil,
        deepLink: String? = nil,
        sourceRef: String? = nil,
        createdAt: String
    ) {
        self.notificationId = notificationId
        self.title = title
        self.body = body
        self.iconUrl = iconUrl
        self.deepLink = deepLink
        self.sourceRef = sourceRef
        self.createdAt = createdAt
    }
}

/// Payload for `.documentAccessRequestCreated`
/// (`for await e in client.stream(for: DocumentAccessRequestCreatedEvent.self)`).
///
/// Someone asked for access to a document this user owns. Sent to every
/// connected owner when a request is made or a pending one is re-submitted;
/// a db3 request is also delivered as `Db3AccessRequestCreatedEvent`. Nothing
/// is replayed after a reconnect: list the requests then and apply the events
/// from there. Mirrors the JS client's `AccessRequestCreatedEvent`.
public struct DocumentAccessRequestCreatedEvent: Decodable, Sendable, Equatable {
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

    public init(
        requestId: String,
        documentId: String,
        requesterId: String,
        requestedPermission: String,
        status: String,
        requesterEmail: String? = nil,
        requesterName: String? = nil,
        message: String? = nil,
        createdAt: String? = nil,
        title: String? = nil,
        document: AccessRequestDocumentSummary? = nil
    ) {
        self.requestId = requestId
        self.documentId = documentId
        self.requesterId = requesterId
        self.requestedPermission = requestedPermission
        self.status = status
        self.requesterEmail = requesterEmail
        self.requesterName = requesterName
        self.message = message
        self.createdAt = createdAt
        self.title = title
        self.document = document
    }
}

/// Payload for `.documentAccessRequestResolved`
/// (`for await e in client.stream(for: DocumentAccessRequestResolvedEvent.self)`).
///
/// An access request was approved or denied. Sent to the requester and to
/// every connected owner, whoever resolved it; a db3 request is also delivered
/// as `Db3AccessRequestResolvedEvent`. `grantedPermission` is set only when
/// `status` is `"approved"`. Mirrors the JS client's `AccessRequestResolvedEvent`.
public struct DocumentAccessRequestResolvedEvent: Decodable, Sendable, Equatable {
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

    public init(
        requestId: String,
        documentId: String,
        requesterId: String,
        requestedPermission: String,
        status: String,
        grantedPermission: String? = nil,
        resolvedBy: String? = nil,
        resolvedAt: String? = nil,
        title: String? = nil,
        document: AccessRequestDocumentSummary? = nil
    ) {
        self.requestId = requestId
        self.documentId = documentId
        self.requesterId = requesterId
        self.requestedPermission = requestedPermission
        self.status = status
        self.grantedPermission = grantedPermission
        self.resolvedBy = resolvedBy
        self.resolvedAt = resolvedAt
        self.title = title
        self.document = document
    }
}

/// Payload of `.directMessage`: a frame a server function sent straight to
/// this user or this connection (`ctx.users.send` / `ctx.connections.send`).
/// Mirrors the JS `DirectMessageEvent` (`src/client/JsBaoClient.ts`).
///
/// A LIVE frame with no durable record behind it: a client that was offline
/// when the function ran does not receive it later. `functionKey` is the
/// frame's only attribution — a function running in system mode acts for
/// nobody, so there is no user to name. No subscription is involved: the
/// frame arrives on the app socket and needs no grant. `payload` is the
/// function's own value, passed through unread; `nil` when absent or JSON
/// `null`.
public struct DirectMessageEvent: Sendable, Equatable {
    public let payload: JSONValue?
    public let functionKey: String
    /// When the platform sent it, ISO 8601.
    public let sentAt: String

    public init(payload: JSONValue?, functionKey: String, sentAt: String) {
        self.payload = payload
        self.functionKey = functionKey
        self.sentAt = sentAt
    }
}

/// Payload of `.channelMessage`: a message a server function published to a
/// channel this client holds a live membership in — `channel` says which.
/// Mirrors the JS `ChannelMessageEvent`. Like `DirectMessageEvent` it is a
/// live frame with no durable record behind it, and `functionKey` is its
/// only attribution.
public struct ChannelMessageEvent: Sendable, Equatable {
    public let channel: String
    public let payload: JSONValue?
    public let functionKey: String
    /// When the platform sent it, ISO 8601.
    public let sentAt: String

    public init(channel: String, payload: JSONValue?, functionKey: String, sentAt: String) {
        self.channel = channel
        self.payload = payload
        self.functionKey = functionKey
        self.sentAt = sentAt
    }
}

/// Payload of `.channelSubscribeFailed`: a channel subscribe the server
/// refused when nothing was waiting on it. Mirrors the JS
/// `ChannelSubscribeFailedEvent`.
///
/// The case this exists for is RECONNECT: after the socket comes back the
/// client presents each held grant again, and a grant that expired while the
/// connection was down is refused with no pending call to reject. The
/// registration for that channel — and only that channel — is dropped, and
/// this is how an app hears about it, so it can ask its authorizing function
/// for a fresh grant and subscribe again. A refusal that answers a
/// `subscribeToChannel` call throws from that call instead, so a failure is
/// never announced twice. `message` is the server's uniform refusal.
public struct ChannelSubscribeFailedEvent: Sendable, Equatable {
    public let channel: String
    public let message: String

    public init(channel: String, message: String) {
        self.channel = channel
        self.message = message
    }
}

// MARK: - Newly-added event payloads (parity gap 5)
// Each struct mirrors the JS counterpart's payload field-for-field.
// Where the JS payload is `{}`, the struct is empty.

public struct AuthLogoutEvent: Sendable {
    public let reason: String?
    public init(reason: String? = nil) { self.reason = reason }
}

/// Payload for `.authLogoutComplete`. JS emits `{}`; the struct is empty
/// to match (mirrors the `AuthLogoutEvent` / JS `auth:logout` pairing).
public struct AuthLogoutCompleteEvent: Sendable {
    public init() {}
}

public struct AuthOnlineRequiredEvent: Sendable {
    public let reason: String?
    public init(reason: String? = nil) { self.reason = reason }
}

public struct ConnectionCloseEvent: Sendable {
    public let code: Int?
    public let reason: String?
    public init(code: Int? = nil, reason: String? = nil) {
        self.code = code
        self.reason = reason
    }
}

public struct ConnectionErrorEvent: Sendable {
    public let message: String?
    /// Document the failed message was about, when the server's `error` frame
    /// names one. Nil for transport-level failures, which are not per-document.
    public let documentId: String?
    /// The client message type the server rejected (e.g. `syncStep1`).
    public let messageType: String?
    /// Free-form server-supplied context for the failure.
    public let detail: JSONValue?

    public init(
        message: String? = nil,
        documentId: String? = nil,
        messageType: String? = nil,
        detail: JSONValue? = nil
    ) {
        self.message = message
        self.documentId = documentId
        self.messageType = messageType
        self.detail = detail
    }
}

public struct DocumentOpenedEvent: Sendable {
    public let documentId: String
    public init(documentId: String) { self.documentId = documentId }
}

/// A local mutation on a record-log document that was refused, reported
/// through the one channel a non-throwing verb has.
///
/// Raised for EVERY refused write, not only for the verbs that cannot throw.
/// `DynamicModel.delete(id:)` is declared without `throws`, as are a
/// `PrimitiveRecord` field assignment and an explicit clear, so for those the
/// event is the only channel there is; `create`, `update`, `save`, `upsert`,
/// `addMember` and `removeMember` throw the same error AND raise this, so an
/// app handles the refusal once instead of at each call site. It is one rule
/// with the JS client, where the same event fires under the same name.
///
/// Delivered after the document's operation lock has been released, so a
/// handler may read any document — including the refusing one — without
/// deadlocking against the write it is being told about.
///
/// Only ever emitted for a record-log document: an ordinary document has no
/// room that refuses a write.
public struct DocumentWriteRefusedEvent: Sendable {
    public let documentId: String
    public let model: String
    public let recordId: String
    /// Why, typed — the refusal's own code (`.documentConstraintViolated`,
    /// `.documentEpochFrozen`, …). Branch on `error.code`.
    public let error: JsBaoError
    /// Every handed-back write with its values, in the order they were made:
    /// what an app needs to redo them. `nil` when the event was built with
    /// the four-argument initialiser.
    public let writes: [RecordLogRefusedWrite]?
    /// The record already holding the key, for a format-3 constraint refusal.
    public let conflictingRecord: RecordLogRecordKey?
    /// For `DB3_CONDITION_NOT_MET`, the record whose guard failed and the
    /// room's row of it; for `DB3_RECORD_NOT_FOUND`, the record an increment
    /// named (`row == nil`). `nil` for any other refusal.
    public let current: RecordLogCurrentRecord?

    public init(
        documentId: String, model: String, recordId: String, error: JsBaoError
    ) {
        self.documentId = documentId
        self.model = model
        self.recordId = recordId
        self.error = error
        self.writes = nil
        self.conflictingRecord = nil
        self.current = nil
    }

    public init(
        documentId: String, model: String, recordId: String, error: JsBaoError,
        writes: [RecordLogRefusedWrite]?, conflictingRecord: RecordLogRecordKey?
    ) {
        self.init(
            documentId: documentId, model: model, recordId: recordId, error: error,
            writes: writes, conflictingRecord: conflictingRecord, current: nil
        )
    }

    public init(
        documentId: String, model: String, recordId: String, error: JsBaoError,
        writes: [RecordLogRefusedWrite]?, conflictingRecord: RecordLogRecordKey?, current: RecordLogCurrentRecord?
    ) {
        self.documentId = documentId
        self.model = model
        self.recordId = recordId
        self.error = error
        self.writes = writes
        self.conflictingRecord = conflictingRecord
        self.current = current
    }
}

/// The platform and this client disagree about a document's format.
///
/// Fired when the room refuses a document because the format this client
/// declared is not the one the platform resolved. The document is CLOSED when
/// this arrives — its rows and its unacknowledged writes are kept, nothing is
/// evicted — because a refusal has to stop the document whether or not an open
/// was waiting on it (decision D7). An open that WAS waiting throws the same
/// error as well.
///
/// Diagnose from `declared` and `actual` before acting: the server also logs
/// `Document format disagreement` naming its own pinned format. Evicting the
/// document clears this client's belief, which repairs a stale row and HIDES a
/// mis-pinned document.
///
/// Field for field the JS client's `document:format-mismatch` payload.
public struct DocumentFormatMismatchEvent: Sendable {
    public let documentId: String
    /// What this client believed, from its own local metadata row.
    public let declared: Int
    /// What the platform resolved for the document.
    public let actual: Int
    /// The very error a waiting `openDocument` throws.
    public let error: JsBaoError

    public init(documentId: String, declared: Int, actual: Int, error: JsBaoError) {
        self.documentId = documentId
        self.declared = declared
        self.actual = actual
        self.error = error
    }
}

public struct DocumentCreateCommitFailedEvent: Sendable {
    public let documentId: String
    public let reason: String?
    public init(documentId: String, reason: String? = nil) {
        self.documentId = documentId
        self.reason = reason
    }
}

/// Generic error bus. Subscribed by app-level error reporters that
/// want a single hose to listen on; specific errors still emit their
/// own typed events.
public struct GenericErrorEvent: Sendable {
    public let scope: String?
    public let message: String
    public init(scope: String? = nil, message: String) {
        self.scope = scope
        self.message = message
    }
}

public struct MeUpdateFailedEvent: Sendable {
    public let reason: String?
    public init(reason: String? = nil) { self.reason = reason }
}

public struct OfflineAuthExpiringSoonEvent: Sendable {
    public let expiresAtMs: Double?
    public let remainingMs: Double?
    public init(expiresAtMs: Double? = nil, remainingMs: Double? = nil) {
        self.expiresAtMs = expiresAtMs
        self.remainingMs = remainingMs
    }
}

public struct PendingCreateCommittedEvent: Sendable {
    public let documentId: String
    public init(documentId: String) { self.documentId = documentId }
}

public struct SchemaDiscoveredEvent: Sendable {
    public let documentId: String
    public let modelNames: [String]
    public init(documentId: String, modelNames: [String]) {
        self.documentId = documentId
        self.modelNames = modelNames
    }
}

/// Payload for `.syncPerf`. Mirrors the JS client's `syncPerf` event
/// (`src/client/JsBaoClient.ts`): `{ documentId, timings, clientTimings? }`.
///
/// `timings` is the server-provided per-phase timing map carried on the
/// `syncPerf` WS frame (`totalMs`, `reconstructMs`, `docHashMs`, … — see
/// `src/yjs-room-v2.ts`). The server only sends the frame when the client
/// set `requestPerf: true` on its `syncStep1` — request it via
/// `OpenDocumentOptions(requestSyncPerf: true)`, same as JS
/// `openDocument(..., { requestSyncPerf: true })`.
///
/// `clientTimings` is the client-side derived map (JS `clientTimings?`,
/// e.g. `clientTotalMs`/`clientRoundTripMs`). The Swift client does not
/// yet instrument per-phase sync timings (no `getSyncTimings` analog), so
/// it is `nil` today; the field exists for cross-platform payload parity.
///
/// (the previous Swift-only `phase`/`elapsedMs` pair was removed —
/// JS never carried those fields.)
public struct SyncPerfEvent: Sendable {
    public let documentId: String
    /// Server-provided per-phase timing map (mirrors JS `timings`).
    public let timings: [String: JSONValue]
    /// Client-side derived timings (mirrors JS `clientTimings?`). `nil`
    /// until Swift grows sync-timing instrumentation.
    public let clientTimings: [String: JSONValue]?

    public init(
        documentId: String,
        timings: [String: JSONValue] = [:],
        clientTimings: [String: JSONValue]? = nil
    ) {
        self.documentId = documentId
        self.timings = timings
        self.clientTimings = clientTimings
    }
}

/// Payload for `.documentSyncStateChanged`. `state` is one of
/// `"syncing" | "synced" | "stale" | "error"`.
///
/// This is the supported in-client replacement for the deprecated
/// `.remoteUpdate` event: a `"synced"` change is emitted each time a
/// remote Yjs update lands for an open document, so reload-on-remote-write
/// loaders can subscribe here instead of `.remoteUpdate`.
///
/// `"error"` is emitted when an open document misses the sync handshake budget
/// (`SyncConfig.handshakeTimeout`) — the client keeps retrying at a capped
/// backoff, but what the app is rendering has stopped converging, so it can
/// tell the user instead of showing stale state as if it were current.
/// A document that recovers reports `"synced"` once, so the app can clear the
/// warning it surfaced.
public struct DocumentSyncStateChangedEvent: Sendable {
    public let documentId: String
    public let state: String // "syncing" | "synced" | "stale" | "error"
    public init(documentId: String, state: String) {
        self.documentId = documentId
        self.state = state
    }
}

// MARK: - Cache lifecycle payloads (parity with JS KvCache)

/// Payload for `.cacheUpdated`. Mirrors the JS `KvCache` `cacheUpdated`
/// payload field-for-field (`src/client/kv-cache.ts`): `{ key, updatedAt,
/// source, value }`. `source` is always `"server"` (the event only fires
/// after a successful network refresh). `value` is the decoded server
/// response, so it's untyped `Any` — `@unchecked Sendable` like the other
/// `Any`-carrying payloads in this file.
public struct CacheUpdatedEvent: @unchecked Sendable {
    public let key: String
    /// ISO-8601 timestamp of the refresh.
    public let updatedAt: String
    /// Always `"server"` — matches the JS emit site.
    public let source: String
    public let value: Any?

    public init(key: String, updatedAt: String, source: String = "server", value: Any?) {
        self.key = key
        self.updatedAt = updatedAt
        self.source = source
        self.value = value
    }
}

/// Payload for `.cacheUpdateFailed`. Mirrors the JS `KvCache`
/// `cacheUpdateFailed` payload (`src/client/kv-cache.ts`): `{ key, error }`.
public struct CacheUpdateFailedEvent: Sendable {
    public let key: String
    public let error: String

    public init(key: String, error: String) {
        self.key = key
        self.error = error
    }
}

// MARK: - Analytics context (P2)

/// A logger handle an app builds and hands its own feature code, so that code
/// can log structured analytics events without holding a direct reference to
/// the client — `logEvent(event)` plus an `isEnabled` guard for callers that
/// want to skip work when analytics is off.
public final class AnalyticsContext: Sendable {
    private let logger: @Sendable ([String: JSONValue]) -> Void
    private let asyncLogger: (@Sendable ([String: JSONValue]) async -> Void)?
    private let enabledCheck: @Sendable (String?) -> Bool

    /// - Parameters:
    ///   - logEvent: The synchronous logger. Still required, and still what a
    ///     context built without an async logger falls back to.
    ///   - logEventAsync: The logger `logEventAsync(_:)` awaits. Defaulted, so
    ///     a context constructed before this parameter existed keeps compiling
    ///     and keeps its old behavior.
    ///   - isEnabled: Phase gate — see ``isEnabled(_:)``.
    public init(
        logEvent: @escaping @Sendable ([String: JSONValue]) -> Void,
        logEventAsync: (@Sendable ([String: JSONValue]) async -> Void)? = nil,
        isEnabled: @escaping @Sendable (String?) -> Bool = { _ in true }
    ) {
        self.logger = logEvent
        self.asyncLogger = logEventAsync
        self.enabledCheck = isEnabled
    }

    /// Log an event and return once it has reached the analytics buffer.
    ///
    /// The twin of `logEvent(_:)`, in the same shape as
    /// `client.analytics.logEventAsync(_:)`. Use it when the event has to be
    /// ordered against something that follows — a flush, a sign-out, a
    /// teardown.
    ///
    /// A context constructed without a `logEventAsync:` closure falls back to
    /// the synchronous one, calling it exactly once. That keeps a
    /// hand-constructed context working; it just cannot promise the event has
    /// landed, because its only logger does not report that either.
    public func logEventAsync(_ event: [String: JSONValue]) async {
        if let asyncLogger {
            await asyncLogger(event)
            return
        }
        logger(event)
    }

    /// Optional `phase` argument — `"start"`, `"success"`, `"failure"`,
    /// or `nil` for "any phase". Matches js-bao's signature so the call
    /// sites are identical across languages.
    public func isEnabled(_ phase: String? = nil) -> Bool {
        enabledCheck(phase)
    }
}

// MARK: - Auth State

public struct AuthState: Sendable {
    /// A user is known: signed in with a token, or known offline (see
    /// `offline`).
    public let authenticated: Bool
    public let mode: NetworkMode
    public let userId: String?
    /// The user is known but no token is held: an offline identity, from an
    /// unlocked grant or a launch that resumed the last signed-in user. The
    /// client refreshes when the server is reachable again.
    public let offline: Bool

    init(authenticated: Bool, mode: NetworkMode, userId: String?, offline: Bool = false) {
        self.authenticated = authenticated
        self.mode = mode
        self.userId = userId
        self.offline = offline
    }
}

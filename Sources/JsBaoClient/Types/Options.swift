import Foundation

// MARK: - Client Options

public struct JsBaoClientOptions: Sendable {
    public let apiUrl: String
    public let wsUrl: String
    public let appId: String
    /// Initial token. Immutable after construction so the value-type
    /// `JsBaoClientOptions` is safely `Sendable`. To change tokens at runtime,
    /// use the auth controller (e.g., `client.auth.updateToken(...)`).
    public let token: String?
    public let offline: Bool
    /// Ceiling on the WebSocket reconnect backoff, in seconds. Defaults to 300
    /// (5 minutes), the same ceiling js-bao uses (`src/client/JsBaoClient.ts`,
    /// `maxReconnectDelay` → `300_000` ms). Both clients compute the same
    /// backoff, so a lower ceiling here just means retrying more often forever
    /// against a server that is down. Pass a smaller value if your app
    /// wants to reconnect sooner.
    public let maxReconnectDelay: TimeInterval
    public let globalAdminAppId: String
    public let wsHeaders: [String: String]
    public let blobUploadConcurrency: Int
    public let logLevel: LogLevel
    public let storageConfig: StorageConfig
    public let auth: AuthConfig
    public let sync: SyncConfig
    public let commitRetryBackoff: CommitRetryBackoff
    /// Whether the client connects by itself: once a user is signed in, and
    /// again when the device's network returns. `true` by default. With
    /// `false` it follows no network changes and connects when the app calls
    /// `connect()` or `setShouldConnect(true)`; the latter, called while no
    /// token is held, connects when a sign-in or a refresh brings one.
    public let autoNetwork: Bool
    /// Per-feature gating for the analytics auto-events the client emits
    /// without explicit app calls. Mirrors js-bao's
    /// `analyticsAutoEvents` option.
    public let analyticsAutoEvents: AnalyticsAutoEventsConfig
    /// Which of the indexes a synced db3's room places on this device the
    /// client builds when it has not built them yet: `.all` (the default),
    /// `.none`, or the kinds to build. An index already built stays built, one
    /// left out reads `declined` in `client.db3.indexes.local(_:)`, and
    /// `accept`/`decline` decide one index whatever this says. A db3 that
    /// lives only on this device builds all of its indexes.
    public let deviceIndexes: Db3DeviceIndexes
    /// The version this copy of the app reports, in place of the bundle's
    /// `CFBundleShortVersionString`: one to three dot-separated numbers of one
    /// to six digits, such as `"1.4"` or `"2.0.1"`. `nil` (the default) reads
    /// the bundle. An illegal value stops construction.
    public let appVersion: String?
    /// The platform this copy of the app reports, in place of the OS default
    /// (`ios` on iOS, `macos` on macOS): a lowercase letter followed by up to
    /// 31 lowercase letters, digits or hyphens. An illegal value stops
    /// construction.
    public let platform: String?
    /// What a write to a db3 copy that is not live does once the copy's
    /// write deadline (``Db3State/offlineWrites``) has passed: `.enforce`
    /// (the default) fails it with `DOCUMENT_OFFLINE_WINDOW_EXPIRED` before
    /// anything changes on the device; `.report` applies it as before, for
    /// the server to judge at reconnect. The state and event report either way.
    public let offlineWriteDeadline: Db3OfflineWriteDeadline
    /// How long before a copy's write deadline `Db3WriteDeadlineEvent`
    /// announces it `approaching`, in seconds: 24 hours by default.
    public let offlineWriteDeadlineLead: TimeInterval
    /// What a db3 does with saves the room refuses for coming back after the
    /// offline window: `.resend` (the default) re-sends each, guarded on the
    /// rows it was written over, and lists one another client's change
    /// reaches in `staleWriteConflicts(documentId:)`; `.refuse` hands them
    /// back through `db3:write-refused`, as clients before re-sending did.
    public let staleWrites: Db3StaleWrites
    /// Whether a launch that cannot reach the server unlocks the last
    /// signed-in user's stored offline grant by itself. `true` (the default)
    /// unlocks a `signed` grant, and asks for Face ID / Touch ID for a
    /// biometric one. With `false` a launch resumes from the last-user record
    /// alone, within 7 days of the user's last time online.
    public let autoUnlockOfflineOnInit: Bool
    /// Whether the client reports its request timings to the app's
    /// performance records: `.off` (the default) sends nothing; `.on` or
    /// `true` sends calls over 500 ms and a 1% sample of the rest to
    /// `POST analytics/client-timings`; `.on(slowThresholdMs:sampleRate:)`
    /// sets either. The `requestTiming` event is emitted either way. An
    /// illegal value stops construction.
    public let performanceReporting: PerformanceReporting

    public init(
        apiUrl: String,
        wsUrl: String,
        appId: String,
        token: String? = nil,
        offline: Bool = true,
        maxReconnectDelay: TimeInterval = 300,
        globalAdminAppId: String = "global-admin-app",
        wsHeaders: [String: String] = [:],
        blobUploadConcurrency: Int = 2,
        logLevel: LogLevel = .warn,
        storageConfig: StorageConfig = .sqlite(),
        auth: AuthConfig = AuthConfig(),
        sync: SyncConfig = SyncConfig(),
        commitRetryBackoff: CommitRetryBackoff = CommitRetryBackoff(),
        autoNetwork: Bool = true,
        analyticsAutoEvents: AnalyticsAutoEventsConfig = AnalyticsAutoEventsConfig(),
        deviceIndexes: Db3DeviceIndexes = .all,
        appVersion: String? = nil,
        platform: String? = nil,
        offlineWriteDeadline: Db3OfflineWriteDeadline = .enforce,
        offlineWriteDeadlineLead: TimeInterval = 24 * 60 * 60,
        staleWrites: Db3StaleWrites = .resend,
        autoUnlockOfflineOnInit: Bool = true,
        performanceReporting: PerformanceReporting = .off
    ) {
        self.apiUrl = apiUrl
        self.wsUrl = wsUrl
        self.appId = appId
        self.token = token
        self.offline = offline
        self.maxReconnectDelay = maxReconnectDelay
        self.globalAdminAppId = globalAdminAppId
        self.wsHeaders = wsHeaders
        self.blobUploadConcurrency = blobUploadConcurrency
        self.logLevel = logLevel
        self.storageConfig = storageConfig
        self.auth = auth
        self.sync = sync
        self.commitRetryBackoff = commitRetryBackoff
        self.autoNetwork = autoNetwork
        self.analyticsAutoEvents = analyticsAutoEvents
        self.deviceIndexes = deviceIndexes
        self.appVersion = appVersion
        self.platform = platform
        self.offlineWriteDeadline = offlineWriteDeadline
        self.offlineWriteDeadlineLead = offlineWriteDeadlineLead
        self.staleWrites = staleWrites
        self.autoUnlockOfflineOnInit = autoUnlockOfflineOnInit
        self.performanceReporting = performanceReporting
    }
}

/// What a write to a db3 copy that is not live does once its write deadline
/// has passed (``JsBaoClientOptions/offlineWriteDeadline``).
public enum Db3OfflineWriteDeadline: String, Sendable, Equatable {
    /// Fail the write with `DOCUMENT_OFFLINE_WINDOW_EXPIRED` before anything changes on the device.
    case enforce
    /// Apply the write as before; the server judges it at reconnect.
    case report
}

// MARK: - Analytics Auto-Events Config (#963)

/// Per-feature gating for the auto-events the client emits without explicit
/// app calls. Mirrors js-bao's `AnalyticsAutoEventsOptions` /
/// `AnalyticsAutoEventsInternalConfig` (`src/client/JsBaoClient.ts`) flag for
/// flag, including the same defaults (every event on; the `minIntervalMs`
/// rate-limit windows match the JS `DEFAULT_*` constants).
///
/// Parity note: several flags exist for option-surface parity but never emit,
/// because the corresponding JS emitters are currently no-ops (`boot`,
/// `firstDocOpen`, `firstDocEdit`, `offlineRecovery` were removed in JS as
/// low-value / pre-auth; `serviceWorker` is browser-only). They are kept here
/// so app config written against the JS option shape compiles unchanged, and
/// so the Swift client can light them up the moment JS does.
public struct AnalyticsAutoEventsConfig: Sendable {
    /// `user_active_daily` on the first successful auth of each calendar day.
    public var dailyAuth: Bool
    /// `user_returned` when the app returns to the foreground after at least
    /// `minResume` of inactivity.
    public var returnActive: Bool
    /// Minimum gap between consecutive `returnActive` events.
    /// JS default: 5 minutes.
    public var minResume: TimeInterval
    /// No-op in both JS and Swift today (fires before auth → no user). Kept
    /// for option-surface parity.
    public var boot: Bool
    /// No-op in both JS and Swift today (removed as low-value). Kept for
    /// option-surface parity.
    public var firstDocOpen: Bool
    /// No-op in both JS and Swift today (removed as low-value). Kept for
    /// option-surface parity.
    public var firstDocEdit: Bool
    /// `offlineRecovery`: no-op in both JS and Swift today (removed as a rare,
    /// non-actionable edge case). Kept for option-surface parity.
    public var offlineRecoveryEnabled: Bool
    public var offlineRecoveryMinInterval: TimeInterval
    /// `sync_error` (feature `sync`) when a sync/commit fails. Rate-limited to
    /// one event per `syncErrorsMinInterval`. JS default: 30s.
    public var syncErrorsEnabled: Bool
    public var syncErrorsMinInterval: TimeInterval
    /// Blob upload lifecycle events (feature `blobs`): start / success /
    /// failure, each one-shot per upload.
    public var blobUploadsStart: Bool
    public var blobUploadsSuccess: Bool
    public var blobUploadsFailure: Bool
    /// `serviceWorker`: browser-only; no Swift equivalent (N/A). Kept for
    /// option-surface parity.
    public var serviceWorkerControl: Bool
    public var serviceWorkerTokenUpdate: Bool
    /// `session_end` (feature `session`) on background / terminate / destroy.
    /// Already wired via the session-lifecycle observers.
    public var sessionEnd: Bool

    public init(
        dailyAuth: Bool = true,
        returnActive: Bool = true,
        minResume: TimeInterval = 5 * 60,
        boot: Bool = true,
        firstDocOpen: Bool = true,
        firstDocEdit: Bool = true,
        offlineRecoveryEnabled: Bool = true,
        offlineRecoveryMinInterval: TimeInterval = 60,
        syncErrorsEnabled: Bool = true,
        syncErrorsMinInterval: TimeInterval = 30,
        blobUploadsStart: Bool = true,
        blobUploadsSuccess: Bool = true,
        blobUploadsFailure: Bool = true,
        serviceWorkerControl: Bool = true,
        serviceWorkerTokenUpdate: Bool = true,
        sessionEnd: Bool = true
    ) {
        self.dailyAuth = dailyAuth
        self.returnActive = returnActive
        self.minResume = minResume
        self.boot = boot
        self.firstDocOpen = firstDocOpen
        self.firstDocEdit = firstDocEdit
        self.offlineRecoveryEnabled = offlineRecoveryEnabled
        self.offlineRecoveryMinInterval = offlineRecoveryMinInterval
        self.syncErrorsEnabled = syncErrorsEnabled
        self.syncErrorsMinInterval = syncErrorsMinInterval
        self.blobUploadsStart = blobUploadsStart
        self.blobUploadsSuccess = blobUploadsSuccess
        self.blobUploadsFailure = blobUploadsFailure
        self.serviceWorkerControl = serviceWorkerControl
        self.serviceWorkerTokenUpdate = serviceWorkerTokenUpdate
        self.sessionEnd = sessionEnd
    }
}

// MARK: - Auth Config

public struct AuthConfig: Sendable {
    public let persistJwtInStorage: Bool
    public let storageKeyPrefix: String?
    public let refreshProxy: RefreshProxyConfig?
    /// The relying party every passkey ceremony runs against, unless a call
    /// names another one.
    ///
    /// Set it to the host in the app's `webcredentials:` associated-domains
    /// entitlement. A native request carries no `Origin` header, so without
    /// this the server has to guess which of the app's configured relying
    /// parties was meant, and on a multi-RP app it can guess the dev host —
    /// the Apple sheet then fails with "not associated with domain". The
    /// value must be one of the app's configured passkey relying parties;
    /// the server rejects an unconfigured one with
    /// `PASSKEY_RP_NOT_CONFIGURED` rather than substituting another.
    public let passkeyRpId: String?
    /// Where an emailed sign-in link lands when a request names no target,
    /// ahead of `links.appBaseURL`'s origin + `/oauth/callback`. Mirrors the
    /// JS client's `oauthRedirectUri`.
    ///
    /// Set it to `<scheme>://oauth/callback` for links that open the app
    /// through its registered URL scheme; `client.auth.handleSignInCallback`
    /// then accepts that scheme. An http(s) value sets the callback path only:
    /// web callbacks are accepted on `links.appBaseURL`'s origin alone. The
    /// value must be in the app's `emailRedirectUris`.
    public let oauthRedirectUri: String?

    public init(
        persistJwtInStorage: Bool = false,
        storageKeyPrefix: String? = nil,
        refreshProxy: RefreshProxyConfig? = nil,
        passkeyRpId: String? = nil,
        oauthRedirectUri: String? = nil
    ) {
        self.persistJwtInStorage = persistJwtInStorage
        self.storageKeyPrefix = storageKeyPrefix
        self.refreshProxy = refreshProxy
        self.passkeyRpId = passkeyRpId
        self.oauthRedirectUri = oauthRedirectUri
    }
}

public struct RefreshProxyConfig: Sendable {
    public let baseUrl: String
    public let cookieMaxAgeSeconds: Int?
    public let enabled: Bool

    public init(baseUrl: String, cookieMaxAgeSeconds: Int? = nil, enabled: Bool = true) {
        self.baseUrl = baseUrl
        self.cookieMaxAgeSeconds = cookieMaxAgeSeconds
        self.enabled = enabled
    }
}

// MARK: - Sync Config

public struct SyncConfig: Sendable {
    /// How long local edits are coalesced before the outbound update is sent.
    public var outboundDebounce: TimeInterval
    /// How long to wait for the sync handshake before giving up.
    public var handshakeTimeout: TimeInterval

    public init(outboundDebounce: TimeInterval = 0.05, handshakeTimeout: TimeInterval = 10) {
        self.outboundDebounce = outboundDebounce
        self.handshakeTimeout = handshakeTimeout
    }
}

// MARK: - Commit Retry Backoff

public struct CommitRetryBackoff: Sendable {
    /// Delay before the first retry.
    public var base: TimeInterval
    public var factor: Double
    /// Ceiling on the backed-off delay.
    public var max: TimeInterval
    public var jitter: Bool
    public var maxAttempts: Int

    public init(
        base: TimeInterval = 1,
        factor: Double = 2.0,
        max: TimeInterval = 60,
        jitter: Bool = true,
        maxAttempts: Int = 10
    ) {
        self.base = base
        self.factor = factor
        self.max = max
        self.jitter = jitter
        self.maxAttempts = maxAttempts
    }
}

// MARK: - Storage Config

public enum StorageConfig: Sendable {
    case sqlite(directory: String? = nil)
    case memory
}

// MARK: - Document Options

public struct OpenDocumentOptions: Sendable {
    public var waitForLoad: WaitForLoadMode
    public var enableNetworkSync: Bool
    public var retainLocal: Bool
    /// Maximum time to wait for the document to become available from the
    /// network. A large document's open waits this long without any of the
    /// document arriving, however long the whole download takes. When the
    /// open needs server state — `waitForLoad: .network`,
    /// or `.localIfAvailableElseNetwork` with no local copy — and the budget
    /// runs out, `openDocument` throws `JsBaoError(.networkTimeout)` rather
    /// than returning a possibly-empty document; `0` means "don't wait for
    /// the network", so it fails immediately. The same opens fast-fail with
    /// `.documentUnavailableOffline`, `.noLocalAndNoNetwork`,
    /// `.networkRequiresAutostart` or `.connectionDisabled` when the network
    /// path cannot be satisfied at all. Mirrors JS
    /// `open`/`openDocument`'s `availabilityWaitMs` (default 30s). Clamped to
    /// `>= 0`.
    public var availabilityWait: TimeInterval
    /// When `true`, open the document locally without starting server
    /// sync — sync begins only on an explicit `startNetworkSync(documentId:)`
    /// call. Mirrors JS `open`/`openDocument`'s `deferNetworkSync`.
    public var deferNetworkSync: Bool
    /// When `true`, syncStep1 messages for this document carry
    /// `requestPerf: true`, asking the server for a `syncPerf` telemetry
    /// frame after each sync round-trip (delivered via the `.syncPerf`
    /// event). Mirrors JS `openDocument`'s `requestSyncPerf` option.
    public var requestSyncPerf: Bool

    public init(
        waitForLoad: WaitForLoadMode = .localIfAvailableElseNetwork,
        enableNetworkSync: Bool = true,
        retainLocal: Bool = true,
        availabilityWait: TimeInterval = 30,
        deferNetworkSync: Bool = false,
        requestSyncPerf: Bool = false
    ) {
        self.waitForLoad = waitForLoad
        self.enableNetworkSync = enableNetworkSync
        self.retainLocal = retainLocal
        self.availabilityWait = max(0, availabilityWait)
        self.deferNetworkSync = deferNetworkSync
        self.requestSyncPerf = requestSyncPerf
    }
}

public struct CreateDocumentOptions: Encodable, Sendable {
    public var title: String?
    public var tags: [String]?
    /// If true, the document stays entirely on-device: it is never sent to
    /// the server, in the creating session or any later one. Open it with
    /// `OpenDocumentOptions(waitForLoad: .local, enableNetworkSync: false)`.
    public var localOnly: Bool
    /// Opaque metadata blob to attach at creation (≤ 4 KB). The platform
    /// round-trips it verbatim — it does not introspect the value.
    public var metadata: JSONValue?
    /// The document's format: `1` (an ordinary document) or `3` (a
    /// record-log document, which keeps its records in a persisted local store
    /// and needs `.sqlite` storage). Named after the REST field, and after the
    /// JS client's `documents.create({ documentFormat: 3 })`.
    ///
    /// `2` (a large document) is no longer served: a create asking for it
    /// throws `.documentFormatUnsupported` before anything is created or sent.
    ///
    /// `nil` — the default — sends nothing, so an ordinary create's request
    /// body is exactly what it was before this option existed.
    public var documentFormat: Int?

    public init(
        title: String? = nil,
        tags: [String]? = nil,
        localOnly: Bool = false,
        metadata: JSONValue? = nil,
        documentFormat: Int? = nil
    ) {
        self.title = title
        self.tags = tags
        self.localOnly = localOnly
        self.metadata = metadata
        self.documentFormat = documentFormat
    }

    // `localOnly` is a CLIENT-side flag and is deliberately NOT encoded (#3757).
    //
    // The server has never read it. The wired create path
    // (`JsBaoClient.createDocument` → `DocumentManager.commitOfflineCreate`)
    // builds its own body and never sent it; only the isolated
    // `DocumentsAPI.create` fallback — used when no client is wired — posts these
    // options as the body, and because `localOnly` is a non-optional `Bool` it
    // always put `"localOnly": false` on the wire. Under the stray-key refusal
    // the three create routes now answer 400 `VALIDATION_FAILED` for a key they
    // do not read, so that body would be refused for a flag that never meant
    // anything to the server. The property itself is untouched: `documents.open`'s
    // local-only rules read it exactly as before.
    private enum CodingKeys: String, CodingKey {
        case title, tags, metadata, documentFormat
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encodeIfPresent(tags, forKey: .tags)
        try container.encodeIfPresent(metadata, forKey: .metadata)
        try container.encodeIfPresent(documentFormat, forKey: .documentFormat)
    }
}

public struct CloseDocumentOptions: Sendable {
    public var evictLocal: Bool

    public init(evictLocal: Bool = false) {
        self.evictLocal = evictLocal
    }
}

/// Options for `client.evictAllLocal(options:)`.
public struct EvictAllLocalOptions: Sendable, Equatable {
    /// Keep what the server does not have yet: a db3 copy with unsent writes
    /// or still being created, and a document with unsynced local changes.
    /// `false` removes them, their unsent writes discarded.
    public var onlySynced: Bool

    public init(onlySynced: Bool = false) {
        self.onlySynced = onlySynced
    }
}

public struct EvictDocumentOptions: Sendable {
    public var force: Bool

    public init(force: Bool = false) {
        self.force = force
    }
}

// MARK: - Blob Options

public enum BlobDisposition: String, Sendable, Codable {
    case attachment
    case inline
}

public struct BlobUploadSourceOptions: Sendable {
    public var filename: String?
    public var contentType: String?
    public var sha256Base64: String?
    public var disposition: BlobDisposition?
    /// Whether to keep the uploaded bytes in the local cache after a successful
    /// upload. Mirrors JS `BlobUploadSourceOptions.retainLocal` (defaults to
    /// `true` when unset, matching the JS queue record default).
    public var retainLocal: Bool?

    public init(
        filename: String? = nil,
        contentType: String? = nil,
        sha256Base64: String? = nil,
        disposition: BlobDisposition? = nil,
        retainLocal: Bool? = nil
    ) {
        self.filename = filename
        self.contentType = contentType
        self.sha256Base64 = sha256Base64
        self.disposition = disposition
        self.retainLocal = retainLocal
    }
}

// MARK: - Document Info
//
// `DocumentInfo` and the other typed document request/response models live
// in `DocumentTypes.swift`, where they mirror the JS client's published
// interfaces field-for-field (issue #954).

// MARK: - Pagination

public struct PaginationOptions: Sendable {
    public var limit: Int?
    public var cursor: String?

    public init(limit: Int? = nil, cursor: String? = nil) {
        self.limit = limit
        self.cursor = cursor
    }
}

public struct PaginatedResult<T: Sendable>: Sendable {
    public let items: [T]
    /// Continuation token for the next page.
    public let nextCursor: String?
    /// True when a next page exists.
    public let hasMore: Bool

    public init(
        items: [T],
        nextCursor: String? = nil,
        hasMore: Bool? = nil
    ) {
        self.items = items
        self.nextCursor = nextCursor
        self.hasMore = hasMore ?? (nextCursor != nil)
    }
}

// MARK: - Network Status

public struct NetworkStatus: Sendable {
    public let mode: NetworkMode
    /// The WebSocket transport state, reusing the existing `ConnectionStatus`
    /// enum (`.connected`/`.connecting`/`.disconnected`). Mirrors the JS
    /// client's `getNetworkStatus().transport`.
    public let transport: ConnectionStatus
    public let isOnline: Bool
    public let lastOnlineAt: Date?
    public let reason: String?

    public init(
        mode: NetworkMode,
        transport: ConnectionStatus,
        isOnline: Bool,
        lastOnlineAt: Date?,
        reason: String?
    ) {
        self.mode = mode
        self.transport = transport
        self.isOnline = isOnline
        self.lastOnlineAt = lastOnlineAt
        self.reason = reason
    }
}

// MARK: - Client Options

/// Options for `client.setNetworkMode(_:options:)`. Matches the JS
/// client's options bag passed as the second argument.
public struct SetNetworkModeOptions: Sendable {
    /// Reason string surfaced on the emitted `networkMode` event so
    /// subscribers can distinguish user-initiated from
    /// system-initiated transitions.
    public var reason: String?
    public init(reason: String? = nil) {
        self.reason = reason
    }
}

/// Retention budget for the local document store. Mirrors js-bao's
/// `setRetentionPolicy(opts)` shape field-for-field.
public struct RetentionPolicy: Sendable {
    public enum DefaultMode: String, Sendable {
        case persist
        case session
    }
    /// Default persistence mode for newly-opened docs. Stored for
    /// shape parity with js-bao; not yet consumed by enforcement
    /// (matches JS — same field is set but unused in enforcement).
    public var `default`: DefaultMode
    /// Evict docs whose `lastOpenedAt` age exceeds this, in seconds. A
    /// positive number, a fraction included; `nil` is no TTL. `0`, a
    /// negative or a non-finite number is refused `.invalidArgument`, and the
    /// policy stays as it was.
    public var ttl: TimeInterval?
    /// Cap on local-doc count; oldest-first eviction when exceeded. A
    /// positive integer; `nil` is no cap. `0` or a negative is refused
    /// `.invalidArgument`, and the policy stays as it was.
    public var maxDocs: Int?
    /// Cap on total `localBytes`; oldest-first eviction when exceeded.
    public var maxBytes: Int?
    /// Stored for parity with js-bao; not yet consumed.
    public var preserveOnSignOut: Bool?

    public init(
        default: DefaultMode = .persist,
        ttl: TimeInterval? = nil,
        maxDocs: Int? = nil,
        maxBytes: Int? = nil,
        preserveOnSignOut: Bool? = nil
    ) {
        self.default = `default`
        self.ttl = ttl
        self.maxDocs = maxDocs
        self.maxBytes = maxBytes
        self.preserveOnSignOut = preserveOnSignOut
    }
}

extension RetentionPolicy {
    /// The one `maxDocs` rule: `nil` is no cap, `1` or more is a cap,
    /// and `0` or a negative is refused. Answers the `.invalidArgument` error
    /// `call` refuses with, or `nil` when the value is accepted.
    func maxDocsRefusal(call: String) -> JsBaoError? {
        guard let maxDocs, maxDocs < 1 else { return nil }
        return JsBaoError(
            code: .invalidArgument,
            message: "\(call): maxDocs must be a positive integer (got \(maxDocs)); pass nil for no cap",
            details: ["maxDocs": .number(Double(maxDocs))]
        )
    }

    /// The one `ttl` rule, beside the `maxDocs` one: `nil` is no TTL,
    /// a finite number of seconds above `0` (a fraction included) is a TTL,
    /// and `0`, a negative, `nan` or an infinity is refused. Answers the
    /// `.invalidArgument` error `call` refuses with, or `nil` when the value
    /// is accepted.
    func ttlRefusal(call: String) -> JsBaoError? {
        guard let ttl, !(ttl.isFinite && ttl > 0) else { return nil }
        return JsBaoError(
            code: .invalidArgument,
            message: "\(call): ttl must be a positive number of seconds (got \(ttl)); pass nil for no TTL",
            details: ["ttl": .number(ttl)]
        )
    }

    /// The policy's validator, which both doors (`client.retentionPolicy` and
    /// `client.db3.setRetentionPolicy(_:)`) call before applying anything:
    /// the `maxDocs` refusal, else the `ttl` one, else `nil`.
    func refusal(call: String) -> JsBaoError? {
        maxDocsRefusal(call: call) ?? ttlRefusal(call: call)
    }
}

/// Options for `client.syncMetadata(options:)`. Matches the JS
/// client's options bag.
public struct SyncMetadataOptions: Sendable {
    /// Restrict the sync to a single document. `nil` syncs the user's whole
    /// document scope, owned and shared (default).
    public var documentId: String?
    /// `"full"` (default) syncs every doc's full metadata blob; `"ids"` syncs
    /// only the doc ID list. js-bao name parity.
    public var payloadType: String?
    /// When true, the sync runs without blocking the caller.
    public var background: Bool?
    /// Whether the server's answer replaces the local index rather than merely
    /// merging into it: local documents the server no longer has are evicted
    /// and a `deleted` metadata event is emitted for each (pending creates and
    /// local-only documents are exempt). This is how a document whose access
    /// was revoked while this client was offline leaves the device.
    ///
    /// Mirrors js-bao's `SyncMetadataOptions.authoritative`, **including its
    /// default**: every sync evicts unless you set this to `false`.
    ///
    /// What counts as "the server no longer has it" depends on the scope. A
    /// whole-scope listing evicts the documents it does not mention. A
    /// single-document sync (`documentId`) is authoritative for its target row
    /// alone — it says nothing about the other documents — and evicts it when
    /// the server answers the fetch with 404 or 403. An ids-only payload
    /// (`payloadType: "ids"`) carries too little to prove a document is gone,
    /// so it *defers* its evictions rather than skipping them: each row the
    /// listing did not mention is checked against the server, and only a 404 /
    /// 403 removes it.
    public var authoritative: Bool?
    public init(
        documentId: String? = nil,
        payloadType: String? = nil,
        background: Bool? = nil,
        authoritative: Bool? = nil
    ) {
        self.documentId = documentId
        self.payloadType = payloadType
        self.background = background
        self.authoritative = authoritative
    }
}

// MARK: - Offline Access Options

/// Retention policy for a stored offline grant. Mirrors the JS
/// `EnableOfflineAccessOptions.retention` bag (`{ preserveOnSignOut? }`).
public struct OfflineRetentionOptions: Sendable {
    /// `false`: every `logout()` removes the grant. `true` or `nil`: a plain
    /// `logout()` keeps it, so the user can unlock offline without
    /// re-authenticating online first. `logout()` with `revokeOffline`
    /// removes it either way.
    public var preserveOnSignOut: Bool?

    public init(preserveOnSignOut: Bool? = nil) {
        self.preserveOnSignOut = preserveOnSignOut
    }
}

/// Options for `enableOfflineAccess` / `renewOfflineGrant`. Mirrors JS
/// `EnableOfflineAccessOptions`
/// (`{ preferBiometric, allowPinFallback, ttlDays, retention, pinProvider }`).
///
/// Grant-method selection matches the JS controller: the default grant is the
/// non-biometric `"signed"` method (biometric is strictly opt-in via
/// `preferBiometric`). `allowPinFallback` + `pinProvider` store a grant
/// protected by the user's PIN, which `unlockOffline(pinProvider:)` unlocks.
public struct EnableOfflineAccessOptions: Sendable {
    /// Opt in to a biometric-protected (Face ID / Touch ID) grant. Defaults to
    /// `false` — matching JS, where the default grant is `"signed"`. With no
    /// usable biometrics on the device, the grant is protected by the PIN when
    /// `allowPinFallback` is `true`; otherwise nothing is stored and the result
    /// is `enabled: false` with reason `"biometric_unavailable"`.
    public var preferBiometric: Bool
    /// Protect the grant with the user's PIN when `preferBiometric` is `false`
    /// or the device has no usable biometrics: `pinProvider` is asked once,
    /// before the grant is requested, and the grant is stored sealed under a
    /// key derived from the PIN. When the PIN is needed and there is no
    /// `pinProvider`, or it answers an empty PIN, nothing is stored and the
    /// result is `enabled: false` with reason `"pin_required"`.
    public var allowPinFallback: Bool
    /// Grant time-to-live in days (server-enforced). Defaults to 14.
    public var ttlDays: Int
    /// Whether the grant survives a sign-out. Stored with the grant; a renewal
    /// that states none keeps the stored grant's.
    public var retention: OfflineRetentionOptions?
    /// Async provider that supplies the user's PIN when `allowPinFallback` is
    /// set and a PIN will protect the grant, asked once per call. Mirrors JS `pinProvider: () => Promise<string>`.
    public var pinProvider: (@Sendable () async -> String)?

    public init(
        preferBiometric: Bool = false,
        allowPinFallback: Bool = false,
        ttlDays: Int = 14,
        retention: OfflineRetentionOptions? = nil,
        pinProvider: (@Sendable () async -> String)? = nil
    ) {
        self.preferBiometric = preferBiometric
        self.allowPinFallback = allowPinFallback
        self.ttlDays = ttlDays
        self.retention = retention
        self.pinProvider = pinProvider
    }
}

// MARK: - OAuth code exchange

/// Parameters for the static `JsBaoClient.exchangeOAuthCode(_:)`. Mirrors the
/// single-object form of JS `exchangeOAuthCode({ apiUrl, appId, code, state,
/// refreshProxyBaseUrl?, refreshProxyCookieMaxAgeSeconds? })`. The two
/// `refreshProxy*` fields route the callback through a refresh proxy (which
/// sets the httpOnly refresh cookie) instead of calling the API directly.
public struct ExchangeOAuthCodeParams: Sendable {
    public var apiUrl: String
    public var appId: String
    public var code: String
    public var state: String
    /// Base URL of the refresh proxy; when set, the callback is exchanged
    /// through `"<base>/oauth/callback"` rather than the API directly.
    public var refreshProxyBaseUrl: String?
    /// Max-age (seconds) for the proxy's refresh cookie, forwarded via the
    /// `X-Refresh-Cookie-Max-Age` header when positive.
    public var refreshProxyCookieMaxAgeSeconds: Int?

    public init(
        apiUrl: String,
        appId: String,
        code: String,
        state: String,
        refreshProxyBaseUrl: String? = nil,
        refreshProxyCookieMaxAgeSeconds: Int? = nil
    ) {
        self.apiUrl = apiUrl
        self.appId = appId
        self.code = code
        self.state = state
        self.refreshProxyBaseUrl = refreshProxyBaseUrl
        self.refreshProxyCookieMaxAgeSeconds = refreshProxyCookieMaxAgeSeconds
    }
}

public struct RevokeOfflineGrantOptions: Sendable {
    /// Also delete everything the signed-in user stored on this device, their
    /// local-only db3s included; with nobody signed in, the grant's owner.
    public var wipeLocal: Bool

    public init(wipeLocal: Bool = false) {
        self.wipeLocal = wipeLocal
    }
}

/// The user a client knows without holding a token: the one an offline grant
/// unlocked, or the last signed-in user resumed at a launch that could not
/// reach the server.
public struct OfflineIdentity: Sendable {
    public let userId: String
    public let appId: String
    public let rootDocId: String?
    public let email: String?
    public let name: String?
    public let expiresAt: String?
    /// `"signed"`, `"largeBlob"` or `"pin"` for an unlocked grant, or
    /// `"lastUser"` for a launch resumed from the last-user record.
    public let method: String
}

public struct OfflineGrantStatus: Sendable {
    public let available: Bool
    public let expiresAt: String?
    public let daysLeft: Int?
    public let method: String?
}

// MARK: - Cache Options

/// Options for a cache-backed fetch.
///
/// A cached value is never held back waiting on the network: with
/// `waitForLoad` at its default, a cache hit returns right away and any
/// refresh the other options ask for runs in the background. Use
/// `waitForLoad: .network` when the call must wait for fresh server data.
///
/// The one entry with nothing to serve is a cached "no such record" (an empty
/// server response, stored as JSON `null`): when a refresh is due on such an
/// entry the call awaits the fetch, exactly as a cache miss does.
public struct FetchCachedOptions: Sendable {
    /// Where the read comes from: `.local` (cache only), `.network` (always
    /// fetch and wait for the server), or `.localIfAvailableElseNetwork` — the
    /// default — which returns the cached value when there is one and fetches
    /// only on a miss.
    public var waitForLoad: WaitForLoadMode?
    /// Refresh from the server even when the cached value is fresh. The
    /// refresh happens **behind** the returned cached value, so this makes the
    /// *next* read current, not this one. To wait for fresh data, use
    /// `waitForLoad: .network`.
    public var refreshNetwork: Bool?
    /// Refresh in the background when the cached entry is at least this many
    /// seconds old. The cached value is still returned immediately.
    public var refreshIfOlderThan: TimeInterval?
    /// How long an awaited network fetch may take before it falls back to a
    /// cached value or fails, in seconds. Defaults to 10; `0` disables the
    /// bound.
    public var serverTimeout: TimeInterval?

    public init(
        waitForLoad: WaitForLoadMode? = nil,
        refreshNetwork: Bool? = nil,
        refreshIfOlderThan: TimeInterval? = nil,
        serverTimeout: TimeInterval? = nil
    ) {
        self.waitForLoad = waitForLoad
        self.refreshNetwork = refreshNetwork
        self.refreshIfOlderThan = refreshIfOlderThan
        self.serverTimeout = serverTimeout
    }
}

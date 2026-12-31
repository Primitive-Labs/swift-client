import Foundation
// `@preconcurrency` downgrades Sendable-related diagnostics that originate
// from YSwift's own (non-Sendable) types — YSwift predates strict
// concurrency and isn't annotated. It only suppresses warnings sourced
// from that module; genuine Sendable issues in our own types still surface.
// The upstream YSwift fork (#1911) will annotate these properly.
@preconcurrency import YSwift
import Yniffi
#if canImport(UIKit)
import UIKit
#endif

/// Main client for the JsBao platform. Manages WebSocket connections,
/// document collaboration via y-crdt, authentication, offline storage, and REST APIs.
public final class JsBaoClient: @unchecked Sendable {

    // MARK: - Public Properties

    /// The client's event registry.
    ///
    /// Internal since #2367 removed the untyped public `events` surface.
    /// Subscribe through the typed client members instead:
    /// ``stream(for:buffering:replayingLatest:)``,
    /// ``observeOnMainActor(_:handler:)`` and ``nextEvent(_:timeout:where:)``.
    let eventEmitter: EventEmitter

    // MARK: - Sub-APIs
    //
    // None of these is an implicitly-unwrapped optional any more (#2367). A
    // `DocumentsAPI!` in the public surface was a crash-typed declaration
    // leaking a two-phase-init workaround: every one of them is assigned
    // during `init` and none is ever nil for a caller.
    //
    // The ones whose collaborators are all available as locals during phase 1
    // are plain `let`s, built in `init` before `setupDependencies()`. The
    // remaining six — `documents`, `me`, `auth`, `users`, `cache`, `codegen` —
    // reach client-level logic that has no collaborator behind it
    // (`networkingAllowed()`, `networkMode`, `rootDocId`, `logout(...)`, or
    // `self` itself), so Swift's two-phase rule makes a `let` impossible for
    // them. They keep private implicitly-unwrapped storage assigned in
    // `setupSubApis()`, behind a non-optional public computed property.

    /// - Stability: production
    public let collections: CollectionsAPI
    /// - Stability: production
    public let session: SessionAPI
    /// - Stability: production
    public let groups: GroupsAPI
    /// - Stability: production
    /// - Serves: GET /app/{appId}/api/rule-sets
    /// - Serves: POST /app/{appId}/api/rule-sets
    @available(*, deprecated, message: "Rule sets are not evaluated: no stored rule set decides any access. Use roles on groups and collections, a database type's `create` setting, and a server function's `authorize` instead.")
    public var ruleSets: RuleSetsAPI { _ruleSets }
    private let _ruleSets: RuleSetsAPI
    /// Server functions (invoke / start / getStatus / waitFor / terminate).
    /// A request function answers its result; a task function answers a run
    /// id polled on the function run routes. Mirrors JS `client.functions.*`.
    /// - Stability: production
    public let functions: FunctionsAPI
    /// - Stability: production
    public let invitations: InvitationsAPI
    /// The signed-in member's MCP connections: the outside assistants that may
    /// use the app's agents as them. List them and revoke one. See ``McpAPI``.
    /// - Stability: beta
    public let mcp: McpAPI
    #if PRIMITIVE_EXPERIMENTAL_APIS
    /// Sub-API for the notification inbox and push-device registration
    /// (list / unreadCount / markRead / markAllRead / send / registerDevice /
    /// listDevices / unregisterDevice). Live in-app notifications arrive as
    /// the `.notification` event. Mirrors JS `client.notifications.*`.
    /// - Stability: experimental
    public let notifications: NotificationsAPI
    /// Sub-API for typed resource metadata values (get / set / getBatch /
    /// list / delete). Category definitions are admin-scoped and are not
    /// exposed here. Mirrors JS `client.resourceMetadata.*`.
    /// - Stability: experimental
    /// - Serves: GET /app/{appId}/api/resources/database/{resourceId}/metadata
    @available(*, deprecated, message: "Resource metadata is deprecated. Use user properties for per-user data, and a db3 database keyed by the group or collection id for group or collection data, instead. (api-surface-stability)")
    public var resourceMetadata: ResourceMetadataAPI { _resourceMetadata }
    private let _resourceMetadata: ResourceMetadataAPI
    #endif
    /// - Stability: production
    public let blobBuckets: BlobBucketsAPI
    /// - Stability: production
    /// - Serves: GET /app/{appId}/api/databases/types
    /// - Serves: POST /app/{appId}/api/databases/types
    @available(*, deprecated, message: "The databases family is deprecated: build on db3 and its types (client.db3). It keeps answering until a later removal project. (api-surface-stability)")
    public var databaseTypeConfigs: DatabaseTypeConfigsAPI { _databaseTypeConfigs }
    private let _databaseTypeConfigs: DatabaseTypeConfigsAPI
    /// - Stability: production
    public let analytics: AnalyticsAPI
    /// This copy of the app's version and platform, and its status against the
    /// app's version policy. See ``AppVersionAPI``.
    /// - Stability: beta
    public let appVersion: AppVersionAPI
    /// Deep-link / universal-link routing. Set
    /// `links.appBaseURL` to your app's public web base URL to enable
    /// the `shareURL(...)` builders.
    /// - Stability: production
    public let links: LinksAPI

    // The five that cannot be `let`: private storage, non-optional accessor.

    /// `internal` rather than `private` so a hermetic test can put the sub-API
    /// on a stand-in transport and exercise the client paths that drive it —
    /// the connect-time scope reconciliation among them.
    var _documents: DocumentsAPI!
    private var _me: MeAPI!
    private var _auth: AuthAPI!
    private var _users: UsersAPI!
    private var _cache: CacheFacade!
    private var _codegen: CodegenAPI!
    private var _agents: AgentsAPI!
    /// The db3 lifecycle `client.db3` fronts; `internal` so the client's own
    /// record-log paths tell it what changed.
    var _db3Lifecycle: Db3Lifecycle!
    private var _db3: Db3API!

    /// Document sub-API. Wired during `init`; never nil for callers.
    /// - Stability: production
    /// - Serves: inbound subscribe
    /// - Serves: POST /app/{appId}/api/documents
    @available(*, deprecated, message: "The documents family is deprecated: build on db3 (client.db3). It keeps answering until a later removal project. (api-surface-stability)")
    public var documents: DocumentsAPI { _documents }
    /// Current-user sub-API. Wired during `init`; never nil for callers.
    /// - Stability: production
    public var me: MeAPI { _me }
    /// Authentication sub-API. Wired during `init`; never nil for callers.
    /// - Stability: production
    public var auth: AuthAPI { _auth }
    /// User-directory sub-API. Wired during `init`; never nil for callers.
    /// - Stability: production
    public var users: UsersAPI { _users }
    /// Cache facade for general-purpose caching. Wired during `init`; never
    /// nil for callers.
    public var cache: CacheFacade { _cache }
    /// The surface generated models call into. **App code should use the
    /// generated `Model.*` facade instead** — see ``CodegenAPI``. Wired during
    /// `init`; never nil for callers.
    /// - Stability: production
    public var codegen: CodegenAPI { _codegen }
    /// Agents: `agents.sessions` lists, gets, opens and drives agent sessions.
    /// Mirrors JS `client.agents`. Wired during `init`; never nil for
    /// callers.
    /// - Stability: beta
    public var agents: AgentsAPI { _agents }
    /// db3s on this device: subscribe to one (`subscribe`), read its state
    /// (`state`), and the copies this device holds (`stored`). Mirrors JS
    /// `client.db3`. Wired during `init`; never nil for callers.
    /// - Stability: beta
    public var db3: Db3API { _db3 }

    // MARK: - Internal Components

    private let options: JsBaoClientOptions

    /// The client's default for the device indexes its db3s' rooms place on it.
    var deviceIndexDefault: Db3DeviceIndexes { options.deviceIndexes }
    /// What a write past a db3 copy's write deadline does (#6679).
    var offlineWriteDeadlineMode: Db3OfflineWriteDeadline { options.offlineWriteDeadline }
    /// What a db3 does with saves the room refuses as stale (``JsBaoClientOptions/staleWrites``).
    var staleWritesMode: Db3StaleWrites { options.staleWrites }
    /// How long before a copy's write deadline it is announced `approaching` (#6679).
    var offlineWriteDeadlineLead: TimeInterval { options.offlineWriteDeadlineLead }

    /// `internal` (not `private`) so the client's own extensions in other
    /// files of this module can log — the record-log front door in
    /// `RecordLog/RecordLogClient.swift` is one. Not public.
    let logger: Logger
    private let httpClient: HttpClient
    /// The `performanceReporting` option resolved at construction (#7028).
    let performanceSettings: PerformanceReportingSettings
    /// Times each app-API request and request-shaped socket operation, and
    /// emits its `requestTiming` event (#7028).
    let requestTimer: RequestTimer
    /// The reporting session the socket's credentials belong to; socket
    /// operations are timed in it (#7028).
    let socketReportingMark = SocketReportingMark()
    /// Posts timings to `analytics/client-timings`; built only when
    /// `performanceReporting` is on (#7028).
    let performanceReporter: PerformanceReporter?
    private let performanceReporterRelay: PerformanceReporterRelay
    /// `httpClient` behind the offline gate: every HTTP call the app makes
    /// through the client goes through it, so a call made while networking is
    /// not allowed throws `.offline` instead of going out. Authentication and
    /// the blob manager keep the ungated `httpClient`, as in the JS client.
    let gatedTransport: NetworkGatedTransport
    /// The API transport, for a test's pass-through observer (``observeTrafficForTest(requests:frames:)``).
    var gatedTransportForTest: NetworkGatedTransport { gatedTransport }
    /// `internal` for the same reason as `logger`: the open path raises the
    /// socket's receive limit before the handshake, and the record-log
    /// session sends its frames on it.
    let wsManager: WebSocketManager
    /// `internal` (not `private`) so `@testable import JsBaoClient`
    /// tests can drive auth flows directly (e.g., concurrent-refresh
    /// coalescing tests). Not part of the public surface.
    internal let authController: AuthController
    /// The socket work the most recent token application started, so the
    /// sign-in entry points can await it. See `handleTokenApplied`.
    private let pendingTokenConnect = PendingTokenConnectBox()
    /// The `openDocument` network waits in flight, so a refusal the router
    /// handles can fail one instead of leaving it to time out.
    let awaitingOpens = AwaitingOpenRegistry()
    /// The db3 types this build was generated with (`registerDb3Types`), and
    /// the db3s let in through `allowUnknownType` (#6024).
    let db3KnownTypes = Db3KnownTypeRegistry()
    let documentManager: DocumentManager
    /// `internal` so an agent session view reaches its attachments and
    /// artifacts through it rather than the public `documents`. Not public.
    let blobManager: BlobManager
    /// The db3 share-link keys this client presents (`client.db3.useLink`),
    /// in memory, one per db3, each answered only while the credential names
    /// the user it was remembered for.
    let db3LinkKeys: Db3LinkKeys
    /// `internal` so the record-log open path can ask the provider whether it
    /// can host one at all. Not public.
    let offlineStore: OfflineStore
    /// The record-log (format-3) documents this client has open, built on
    /// first use. A client that never opens one never mints a writer or
    /// creates a single record-log table.
    let recordLogState = RecordLogClientState()
    /// Each user's record-log store on this device, a file of the user's own
    /// beside the app file (#7212).
    let recordLogStores = RecordLogStores()
    /// Internal (not `private`) so `@testable` integration tests can observe
    /// logged events via `AnalyticsQueue.onEventLogged` — the Swift analog of
    /// the JS tests poking `client.analyticsQueue` (#963 coverage).
    let analyticsQueue: AnalyticsQueue
    private let kvCache: KvCache
    /// Refreshes the access token when the WebSocket fails to authenticate and
    /// reconnects with the new one. Driven from the transport delegate
    /// methods below; `JsBaoClient` is its `WsAuthRecoveryHost`.
    private let wsAuthRecovery: WsAuthRecovery
    /// The version policy state behind `appVersion`. `internal` so the socket
    /// delegate reads the refusal hold and tests can observe it.
    let appVersionController: AppVersionController
    /// The version and platform every request and socket connect reports.
    let versionHeaders: ClientVersionHeaders

    private let lock = NSLock()
    /// A refresh triggered by an `auth_required` / `auth_failed` frame is
    /// running, so a second challenge for the same expiry must not start
    /// another one. Guarded by `lock`.
    private var wsAuthRefreshInFlight = false
    /// Challenge-driven refreshes spent on the current connection.
    /// Guarded by `lock`; reset when the socket opens.
    private var wsAuthChallengeRefreshes = 0
    /// Why the connection was last turned off, named in a
    /// `CONNECTION_DISABLED` error rather than guessed (#6953). Guarded by
    /// `lock`; nil while the client wants a connection.
    private var connectionOffReason: ConnectionOffReason?
    /// The app's last word on the connection was `setShouldConnect(true)`.
    /// With `autoNetwork` off this is what lets an applied token open the
    /// socket (`connectForAppliedToken`). Only the app ends it
    /// (`setShouldConnect(false)`, `disconnect()`, `logout()`); a connection
    /// the client turns off on its own account leaves it. Guarded by `lock`.
    private var appAskedForConnection = false
    /// The `auth-failed` reason the WebSocket auth recovery emitted last, so
    /// the stop that follows it can name it. Guarded by `lock`.
    private var lastWsAuthFailureReason: String?
    private var networkModeStorage: NetworkMode = .auto
    /// The mode an explicit `unlockOffline()` replaced when it set `.offline`,
    /// put back when reachability returns. `nil` when no unlock set the mode,
    /// and cleared by the app's own `setNetworkMode`, so an app's pin is never
    /// undone. Guarded by `lock`.
    private var modeBeforeUnlock: NetworkMode?
    /// System reachability, driven by the optional `ConnectivityMonitor`
    /// (Phase 2). Separate from `networkMode` (user intent): the monitor
    /// updates this bit and never mutates the mode. Defaults `true`, so with
    /// monitoring off `networkingAllowed()` equals the old `mode != .offline`
    /// and gating behavior is unchanged. Guarded by `lock`.
    private var reachable = true
    /// Latest network-transition reason, surfaced via
    /// `networkStatus.reason` (was always `nil`). Set by
    /// `applyNetworkMode` and `applyReachability`. Guarded by `lock`.
    private var lastReason: String?
    private var lastOnlineAt: Date?

    // MARK: Connectivity monitoring (#1987, Phase 2)

    /// Optional path monitor. Present (and started in `setupStorage`) only when
    /// `autoNetwork` is true. Injected for tests via the internal designated
    /// init; otherwise the real `NWPathConnectivityMonitor`. Never mutates
    /// `networkMode` — it drives the `reachable` bit only.
    private let connectivityMonitor: ConnectivityMonitor?
    /// Serial queue for the reachability debounce.
    private let reachabilityQueue = DispatchQueue(label: "jsbao.reachability")
    /// Pending debounced reachability apply; replaced (and the prior one
    /// cancelled) per transition, cancelled on `destroy()`. Guarded by `lock`.
    private var reachabilityDebounce: DispatchWorkItem?
    /// Latched once the monitor delivers (and applies) its first reachability
    /// snapshot, so the startup auto-connect gate can await it. Guarded by
    /// `lock`.
    private var initialReachabilityReceived = false
    /// Claimed by the first `handleReachabilityChange` callback, which takes
    /// the undebounced path. Separate from `initialReachabilityReceived`
    /// because the latch must be set only AFTER the snapshot is applied,
    /// while the claim has to happen before. Guarded by `lock`.
    private var initialReachabilityClaimed = false

    /// Reason strings for monitor-driven transitions. camelCase, matching the
    /// existing `onlineAuthRequired` vocabulary.
    private enum ConnectivityReason {
        static let lost = "connectivityLost"
        static let restored = "connectivityRestored"
    }
    private var subscribedDocuments: Set<String> = []

    /// Documents the platform has REFUSED on this connection because the format
    /// this client declared is not the one it resolved.
    ///
    /// Guarded by `lock`, beside the other per-document session state. A refused
    /// document is torn down once — a second frame for it is not a second
    /// teardown — and sends no further handshake while the mark stands; closing
    /// it drops the mark, so a corrected open declares afresh.
    ///
    /// The error is kept with the id, as the JS client's map keeps it, so a
    /// reopen can be answered with the disagreement it was refused for rather
    /// than with a fresh one nobody asked the platform about.
    private var formatRefusedDocuments: [String: JsBaoError] = [:]

    /// Documents that have already reported a syncStep1 skipped for a
    /// disconnected transport, so the report is one line per document per
    /// disconnected->connected transition instead of one per 350ms retry tick.
    /// Cleared on every connect; a document's entry is dropped when it
    /// closes. Guarded by `lock`.
    private var disconnectedSyncSkipReported: Set<String> = []

    private var outboundDebounceTimers: [String: Task<Void, Never>] = [:]
    private var pendingUpdates: [String: [[UInt8]]] = [:]
    private var isDestroyed = false
    /// Whether `destroy()` began, for the db3 lifecycle.
    var isDestroyedForDb3: Bool { lock.withLock { isDestroyed } }

    // MARK: Sync watchdog (#2664, C7)

    /// Per-document timer armed when a `syncStep1` reaches the socket and
    /// cancelled by the matching `syncComplete`. On expiry the cycle is treated
    /// as lost: the claim is released, the document is marked unsynced, and
    /// `syncStep1` is re-sent after `syncRetryBackoff`. Mirrors JS
    /// `syncWatchdogTimers` / `handleSyncWatchdogTimeout`. Guarded by `lock`.
    private var syncWatchdogTimers: [String: Task<Void, Never>] = [:]
    /// Pending re-send scheduled by an expired watchdog. Guarded by `lock`.
    private var syncRetryTimers: [String: Task<Void, Never>] = [:]
    /// Current retry delay per document, doubling on each consecutive timeout
    /// and cleared when a cycle completes. Guarded by `lock`.
    private var syncRetryBackoff: [String: TimeInterval] = [:]

    /// First retry delay after a watchdog timeout, and its ceiling. JS uses a
    /// fixed 2s → 15s (`syncRetryInitialMs` / `syncRetryMaxMs`); these are
    /// `internal var`s only so tests can run the same mechanism on a shorter
    /// cadence.
    var syncRetryInitial: TimeInterval = 2
    var syncRetryMax: TimeInterval = 15

    /// Documents whose failing sync has been reported to the app as a
    /// `.documentSyncStateChanged` "error". Kept so the matching
    /// "synced" recovery is emitted only for a document the app was actually
    /// warned about. Guarded by `lock`.
    private var syncErrorReported: Set<String> = []
    /// Documents whose current cycle's `syncStep2` carried an `updateUrl` that
    /// could not be downloaded. The frame still counts as received
    /// for the stale-state check, but no server state reached the document,
    /// so the `syncComplete` that ends the cycle is not reported to the app as
    /// the recovery. Cleared when the next cycle's `syncStep1` goes out.
    /// Guarded by `lock`.
    private var syncStep2PayloadFailedFor: Set<String> = []

    /// Consecutive handshake-budget timeouts per document, cleared when a cycle
    /// completes or the document closes. Guarded by `lock`.
    private var syncTimeoutStreak: [String: Int] = [:]
    /// Documents whose stall has already asked for a fresh socket. It outlives
    /// the reconnect it triggers — only a completed sync or a close clears it —
    /// so one stalled document rebuilds the connection once rather than every
    /// few budgets. Guarded by `lock`.
    private var syncStallReconnectRequested: Set<String> = []
    /// Whether the current connection has already been rebuilt for a stalled
    /// document. Reset on connect, so a burst of stalled documents costs one
    /// reconnect between them. Guarded by `lock`.
    private var syncStallReconnectOnThisConnection = false
    /// The close now being delivered is one this client asked the transport to
    /// make. Set from `webSocketManagerWillDeliverDeliberateClose()`,
    /// which the manager calls synchronously immediately before the close, and
    /// read-and-cleared by the close handler — the same sample-it-here
    /// discipline `handshakeCompletedAtClose` uses, and for the same reason: by
    /// the time the recovery task runs, the next connect attempt has started.
    /// Guarded by `lock`.
    private var deliberateCloseInFlight = false
    /// Consecutive handshake-budget timeouts on a live socket before the client
    /// stops trusting the connection and rebuilds it.
    private static let syncStallReconnectAfterTimeouts = 3

    // MARK: Stale local state recovery (#2664, C14)

    /// Documents that have received a `syncStep2` / `update` frame since their
    /// last `syncStep1` went out. Mirrors JS `syncStep2ReceivedFor`. Guarded by
    /// `lock`.
    private var syncStep2ReceivedFor: Set<String> = []
    /// Documents whose metadata claimed a local copy at open while their ydoc
    /// was empty. A `syncComplete` with no `syncStep2` for one of these means
    /// the server was fooled into thinking the client was in sync by stale
    /// local clocks. Mirrors JS `suspectedStaleIdbDocs`. Guarded by `lock`.
    private var suspectedStaleDocs: Set<String> = []
    /// Documents whose stale-state reset is already running, so a second
    /// `syncComplete` cannot start a parallel one. Mirrors JS
    /// `yjsIdbResetInProgress`. Guarded by `lock`.
    private var staleResetInProgress: Set<String> = []

    // MARK: Outbound unsynced-flag ordering (#2004)

    /// Number of `queueOutboundUpdate` calls that have already marked the
    /// document unsynced but have not yet inserted their update into
    /// `pendingUpdates`. Guarded by `lock`.
    ///
    /// `flushOutboundUpdates` refuses to clear the flag while this is non-zero:
    /// during that window `pendingUpdates` looks empty even though a local edit
    /// is on its way in, so an "everything drained" clear would leave the flag
    /// false with an unsent edit behind it (a Codex review finding).
    private var outboundEnqueuesInProgress: [String: Int] = [:]

    /// Ownership token of the flush currently draining each document's outbound
    /// queue. Guarded by `lock`. Absent means no flush owns the document.
    ///
    /// One flush owns a document's drain at a time: the first to claim the id
    /// owns it, a concurrent flush returns immediately, and the owner re-checks
    /// the queue before it releases ownership, so anything queued meanwhile is
    /// drained by that owner. Without this, two flushes could each hold an
    /// unconfirmed batch and neither could see the other's.
    ///
    /// The value is a token rather than a bare `Set` membership because
    /// ownership can be revoked underneath a running flush: `closeDocument` and
    /// `destroy` drop the entry while a flush may be awaiting `sendLocalUpdate`.
    /// If the document is then reopened and edited, a *new* flush legitimately
    /// takes ownership — and when the old send finally returns, the old flush
    /// must not touch the new owner's queue, remove its head, release its
    /// ownership, or decide the flag. Comparing the token it acquired against
    /// the current one tells it whether it is still the owner; if not, it exits
    /// without touching any shared state (another Codex review finding).
    private var outboundFlushOwner: [String: UInt64] = [:]

    /// Monotonic source of `outboundFlushOwner` tokens. Guarded by `lock`.
    /// Never reused, so a revoked owner can never match a later one.
    private var outboundFlushTokenSeq: UInt64 = 0

    /// Documents whose drain was requested while another flush owned it.
    /// Guarded by `lock`.
    ///
    /// A flush that finds the document already owned returns immediately, which
    /// is only safe if the owner is guaranteed to carry the work the caller
    /// wanted done. It isn't: the owner may be parked in a send that is about to
    /// fail, and a failed send releases ownership without retrying. The request
    /// would then be lost with the batch still queued, no owner, no debounce
    /// timer armed — nothing left to flush it until the next local edit
    /// (PR #2396 review). So a flush that can't claim the document records the
    /// request here instead of dropping it, and the owner consumes the bit at
    /// both of its release points and loops rather than releasing. Membership,
    /// not a count: several requests collapse into one more drain pass, which is
    /// all any of them wanted.
    private var outboundReflushRequested: Set<String> = []

    /// Monotonic sequence handed out under `lock` to each unsynced-flag
    /// decision, so the decisions are *applied* in the order they were made.
    /// Guarded by `lock`.
    private var unsyncedFlagSeq: UInt64 = 0

    /// Serializes applying an unsynced-flag decision to `DocumentManager` and
    /// guards `unsyncedFlagAppliedSeq`. Never taken while `lock` is held (and
    /// `lock` is never taken while this is held), so it adds no cycle: the only
    /// edge is `unsyncedFlagApplyLock` → `DocumentManager.lock`. That edge is
    /// real — this lock is held *across* the `markUnsyncedLocalChanges` call —
    /// so the client does hold a lock when calling into `DocumentManager`, just
    /// a much narrower one than `lock`.
    private let unsyncedFlagApplyLock = NSLock()
    /// Highest decision sequence already applied, per document. Guarded by
    /// `unsyncedFlagApplyLock`. Pruned in `closeDocument`; a stale entry would
    /// be harmless anyway (the sequence is global and monotonic, so a re-opened
    /// document's decisions always outrank it).
    private var unsyncedFlagAppliedSeq: [String: UInt64] = [:]

    /// Test-observability hook: invoked at the end of `queueOutboundUpdate`,
    /// right after the debounce task has been scheduled and the lock released.
    /// Internal (visible only via `@testable import`) — the #2004 ordering test
    /// uses it to hold the tail of the call while a zero-debounce flush runs to
    /// completion. Never set in production code.
    var onOutboundQueuedForTest: ((String) -> Void)?

    /// Test-observability hook: invoked at the very end of
    /// `flushOutboundUpdates`, after the flag decision has been applied.
    /// Internal — the PR #2104 race test uses it to know the flush's clear
    /// check has run. Fires only for the flush that *owns* the drain — on
    /// every one of its exits: queue drained, send failed, or its ownership
    /// revoked mid-send by `closeDocument`/`destroy`. It never fires for a
    /// concurrent flush that returned without draining. Never set in
    /// production code.
    var onOutboundFlushedForTest: ((String) -> Void)?

    /// Test seam inside `flushOutboundUpdates`' local-only classification
    /// hold: awaited between the pending read and the release of ownership,
    /// which is the window a classification resolving concurrently has to
    /// survive. Internal; never set in production code.
    var onOutboundClassificationHoldForTest: (@Sendable (String) async -> Void)?

    /// Test seam inside `startNetworkSync`: awaited after the claim is taken
    /// and before the `syncStep1` goes to the socket, which is where a test
    /// holds a handshake send in flight. Internal; never set in production
    /// code.
    var onSyncStep1SendForTest: (@Sendable (String) async -> Void)?

    /// Test seam inside a format-3 receipt's artifact fetch: awaited with the
    /// grant path before the request goes out, where a test holds a fetch in
    /// flight or fails it by throwing. Internal; never set in production code.
    var recordLogArtifactFetchForTest: (@Sendable (String) async throws -> Void)?
    /// Test seam after a format-3 artifact read: its grant path and the status
    /// it was answered (`nil` when no HTTP answer came). Internal; never set in
    /// production code.
    var recordLogArtifactStatusForTest: (@Sendable (String, Int?) -> Void)?

    /// Test seam for the documents API's answer to "what format is this
    /// document?", asked before a handshake. Answers in place of the request
    /// when set. Internal; never set in production code.
    var documentFormatLookupForTest: (@Sendable (String) async throws -> Int?)?

    /// Test seams on the format-3 frames: each frame routed to a session as it
    /// arrives, and each frame a session hands the socket (its JSON text).
    /// Internal; never set in production code.
    var recordLogFrameForTest: (@Sendable ([String: JSONValue]) -> Void)?
    var recordLogFrameSentForTest: (@Sendable (String) -> Void)?
    /// Test seam before a format-3 frame reaches its session: awaited with the
    /// frame, which is dropped when it answers `false` (a test slows a stream
    /// by sleeping in it). Internal; never set in production code.
    var recordLogFrameGateForTest: (@Sendable ([String: JSONValue]) async -> Bool)?
    /// Test seam inside the binding of a stored db3, awaited with its id before
    /// the store is bound: a test holds a start-up binding while a logout
    /// races it. Internal; never set in production code.
    var db3BindHoldForTest: (@Sendable (String) async -> Void)?
    /// Test seam at the top of the db3 lifecycle's close of a db3 on the
    /// socket, awaited with its id: a test holds an identity release while a
    /// subscribe or a sign-out races it. Internal; never set in production code.
    var db3CloseHoldForTest: (@Sendable (String) async -> Void)?
    /// Test seam inside a rebind of the user-scoped storage, awaited with the
    /// user it is binding once it has read them and before it applies
    /// anything: a test holds one rebind while the user changes again.
    /// Internal; never set in production code.
    var userScopeRebindHoldForTest: (@Sendable (String) async -> Void)?

    /// Test seam: awaited as `wipeLocalData(of:)` begins (#7212), so a test
    /// can land a sign-in inside the wipe. Never set in production code.
    var logoutRecordLogWipeHoldForTest: (@Sendable () async -> Void)?
    /// The identity changes in progress, and the db3s each is releasing.
    let db3IdentityRelease = Db3IdentityRelease()
    /// Test seam told each time the client reads a db3's index list, with its
    /// id. Internal; never set in production code.
    var db3IndexReadForTest: (@Sendable (String) -> Void)?
    /// Test seam awaited before each index-list read leaves, with the db3's
    /// id, so a test can hold a read in flight. Internal; never set in production code.
    var db3IndexReadHoldForTest: (@Sendable (String) async -> Void)?
    /// Each db3's index-list reads; `ready()` waits for the open's.
    var db3IndexRefresher: RecordLogIndexRefresher!
    /// The client's work on its db3s' shared ANN models.
    var db3VectorModels: Db3VectorModels!
    /// What trains a db3 vector index's ANN model off the store's queue.
    let vec1Trainer = RecordLogVec1Trainer()
    /// Test seam: how long each request of the model loop may take.
    /// Internal; never set in production code.
    nonisolated(unsafe) var db3ModelRequestTimeoutForTest: TimeInterval?
    /// The document doors this client has logged a db3 deprecation line for.
    let db3DoorWarnings = Db3DoorWarnings()

    // MARK: Outbound work handed off the receive loop (#3559)

    /// The tail of each document's outbound lane: the last job handed over,
    /// and the token that identifies it. Guarded by `lock`.
    ///
    /// See ``runOffReceiveLoop(_:_:)``. One entry per document rather than one
    /// queue for the connection, because the jobs are per-document and two
    /// documents' outbound work has never had to be ordered against each
    /// other.
    private var outboundLane: [String: (token: UInt64, task: Task<Void, Never>)] = [:]

    /// Monotonic source of `outboundLane` tokens. Guarded by `lock`.
    private var outboundLaneTokenSeq: UInt64 = 0

    // MARK: Metadata session fence

    /// Bumped whenever the signed-in user changes, logout included. A
    /// `syncMetadata` answer fetched under one generation lists that user's
    /// documents: once the generation has moved on, it is dropped rather than
    /// written into the cache the next user reads. Mirrors js-bao's
    /// `metadataSessionGeneration`. Guarded by `metadataSessionLock`, not
    /// `lock`: `handleTokenApplied` bumps it inline on whatever thread applied
    /// the token, where taking `lock` is a deadlock risk.
    private var metadataSessionGeneration: UInt64 = 0
    private let metadataSessionLock = NSLock()

    private var currentMetadataSession: UInt64 {
        metadataSessionLock.withLock { metadataSessionGeneration }
    }

    /// The metadata session now, for a caller in another file that fences its
    /// own writes on it (`client.db3`'s create).
    var metadataSessionToken: UInt64 { currentMetadataSession }

    private func endMetadataSession() {
        metadataSessionLock.withLock { metadataSessionGeneration &+= 1 }
    }

    // MARK: Storage-init completion signal (#1780)

    /// Guards `storageReady` + `storageReadyWaiters`.
    private let storageReadyLock = NSLock()
    /// Latched `true` once `setupStorage()`'s init task has run to completion —
    /// token restored (or none), the user-scoped managers bound, and local
    /// metadata loaded — whether it succeeded or failed. Never resets.
    private var storageReady = false
    /// Continuations parked in `awaitStorageReady()` before the signal fired,
    /// keyed so a cancelled waiter can remove only its own.
    private var storageReadyWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    /// Guards `storedLocalOnly`.
    let storedLocalOnlyLock = NSLock()
    /// The local-only db3s the signed-in user's store held when a request
    /// first asked this session, read once per user.
    var storedLocalOnly: (userId: String, ids: Task<Set<String>?, Never>)?

    // MARK: Analytics session lifecycle (#963)

    /// Timestamp the current analytics session started. Stamped at init;
    /// the `session_end` event's `duration_ms` is measured against it.
    /// Mirrors js-bao's `sessionStartAt`.
    private var sessionStartAt: Date = Date()
    /// Guards against logging `session_end` more than once (e.g. both a
    /// background notification and `destroy()` firing). Mirrors js-bao's
    /// `sessionEndLogged`.
    private var sessionEndLogged = false
    /// `NotificationCenter` observer tokens for app-lifecycle flush, only
    /// populated on UIKit platforms. Removed in `destroy()` / `deinit`.
    private var lifecycleObservers: [NSObjectProtocol] = []

    // MARK: Per-feature analytics auto-events (#963)

    /// In-memory mirror of the persisted analytics auto-events metadata
    /// (`OfflineStore.AnalyticsMetadataRecord`). Drives the dailyAuth/
    /// returnActive guards. Mirrors js-bao's `analyticsMetadataState`.
    /// Guarded by `lock`.
    private var lastDailyAuthDate: String?
    private var lastReturnActiveAt: Date?
    /// True once the persisted metadata has been hydrated into the in-memory
    /// mirror for the current user. Reset when the user changes.
    private var analyticsMetadataHydrated = false
    /// The user the in-memory metadata mirror was hydrated for. Mirrors
    /// js-bao's `analyticsMetadataUserId`.
    private var analyticsMetadataUserId: String?
    /// Monotonic guard for the `sync_error` rate limit. Mirrors js-bao's
    /// `lastSyncErrorEventAt`. Guarded by `lock`.
    private var lastSyncErrorEventAt: Date?
    /// One-shot guards so each blob upload only logs start/success/failure
    /// once. Keyed by blobId. Mirror js-bao's `blobUpload*Logged` Sets.
    private var blobUploadStartLogged: Set<String> = []
    private var blobUploadSuccessLogged: Set<String> = []
    private var blobUploadFailureLogged: Set<String> = []
    /// Subscriptions for the emitter-driven auto-events (blob lifecycle,
    /// commit failures, auth success). Cancelled on `destroy()` / `deinit`.
    private var analyticsEventSubscriptions: [EventSubscription] = []
    /// Carries each upload attempt's start from the blob manager to the
    /// `blob_upload_started` auto-event. Its handler is cleared with the
    /// subscriptions above.
    private let blobUploadAttempts: BlobUploadAttemptRelay

    /// Subscription that fires the WebSocket auth recovery's pending reconnect
    /// when a token lands from any path. Cancelled on `destroy()` /
    /// `deinit`.
    private var wsAuthRecoverySubscription: EventSubscription?

    /// One shared cross-document store per registered model, keyed by
    /// `modelName`. Mirrors js-bao's static `BaseModel.dbInstance` +
    /// `connectedDocuments` registry: every open document is connected to
    /// each store, so `Model.query()` spans all open docs by default.
    /// Guarded by `lock`.
    private var sharedModels: [String: MultiDocModel] = [:]

    // MARK: Channel memberships (#3278)

    /// The grants this client holds, the joins waiting for an answer, and the
    /// per-channel generation and chain. Its own lock; see the type. Internal
    /// so a hermetic test can read the bookkeeping nothing else observes.
    let channelRegistry = ChannelMembershipRegistry()

    /// The last channel control frame handed to the socket; the next one
    /// waits for it, so `channel.subscribe` / `channel.unsubscribe` reach the
    /// server in the order the app issued them. Guarded by `lock`.
    private var channelControlSendChain: Task<Void, Never>?

    /// How long a `subscribeToChannel` waits for its channel's ack — the JS
    /// client's 20 s.
    static let channelSubscribeAckTimeout: TimeInterval = 20

    /// Test seam for the ack timeout. Never set in production code.
    var channelSubscribeAckTimeoutForTest: TimeInterval?

    /// Test seam: awaited at the top of `setupStorage()`'s task, so a test can
    /// hold the client in its "storage not bound yet" window for as long as it
    /// needs. Set only through the internal init. Never set in production code.
    private let storageSetupHoldForTest: (@Sendable () async -> Void)?

    /// Test seam: awaited in `setupStorage()`'s task right after the provider
    /// is attached and before the signed-in user is bound, so a test can hold
    /// the client in its "provider attached, no user yet" window. Set only
    /// through the internal init. Never set in production code.
    private let storageBindHoldForTest: (@Sendable () async -> Void)?

    /// Test seam: awaited in `setupStorage()`'s task once the restored user is
    /// bound and their stored db3s are bound, just before storage is marked
    /// ready, so a test can hold the client in its "bound to the restored
    /// user, not ready yet" window. Set only through the internal init. Never
    /// set in production code.
    private let storageReadyHoldForTest: (@Sendable () async -> Void)?

    /// The rebinds of the user-scoped storage in progress, one per change of
    /// signed-in user (`signedInUserChanged`), by id. Guarded by `lock`.
    private var userScopeRebinds: [UUID: Task<Void, Never>] = [:]
    /// The rebinds that finished before they were recorded in
    /// `userScopeRebinds`. Guarded by `lock`.
    private var userScopeRebindsFinishedEarly: Set<UUID> = []
    /// How many times the user-scoped storage was bound to a user (start-up or
    /// a rebind to another user). Guarded by `lock`.
    private var userScopeBinds = 0
    /// How many changes of signed-in user started a rebind. A rebind whose
    /// change is no longer the latest leaves the work to the later one.
    /// Guarded by `lock`.
    private var userScopeChanges = 0
    /// The latest rebind's storage step. Each one runs after the one before
    /// it, so an older rebind never applies its user over a newer one's.
    /// Guarded by `lock`.
    private var userScopeRebindTail: Task<Bool, Never>?
    /// Start-up began binding the user-scoped storage: a change of user from
    /// now on is one the rebind applies, even to storage bound to nobody.
    /// Guarded by `lock`.
    private var userScopeStartupBindBegun = false

    // MARK: - Initialization

    /// Public entry point. Delegates to the internal designated init with no
    /// injected monitor (the real `NWPathConnectivityMonitor` is used when
    /// `autoNetwork` is true).
    public convenience init(options: JsBaoClientOptions) {
        self.init(options: options, connectivityMonitor: nil)
    }

    /// Internal designated init. `connectivityMonitor` injects a fake
    /// `ConnectivityMonitor` for tests; when `nil` and `autoNetwork` is true,
    /// the real `NWPathConnectivityMonitor` is created. When `autoNetwork` is
    /// false no monitor is started (parity with the bundled consumer).
    /// `storageSetupHoldForTest` holds the storage setup task before it binds
    /// anything, and `storageBindHoldForTest` holds it after the provider is
    /// attached and before the user is bound, and `storageReadyHoldForTest`
    /// holds it after the user is bound and before storage is ready; tests only.
    internal init(
        options: JsBaoClientOptions,
        connectivityMonitor injectedMonitor: ConnectivityMonitor?,
        storageSetupHoldForTest: (@Sendable () async -> Void)? = nil,
        storageBindHoldForTest: (@Sendable () async -> Void)? = nil,
        storageReadyHoldForTest: (@Sendable () async -> Void)? = nil,
        bundleVersionForTest: (@Sendable () -> Any?)? = nil
    ) {
        // The version and platform this client reports, from its options, the
        // bundle and the OS. An illegal one stops construction here, naming the
        // value, where it came from and the fix. The bundle is read only when
        // no `appVersion` option is given.
        let readBundleVersion = bundleVersionForTest ?? { Bundle.main.infoDictionary?["CFBundleShortVersionString"] }
        let resolvedIdentity = ClientVersionRules.resolveClientIdentity(
            optionVersion: options.appVersion,
            optionPlatform: options.platform,
            bundleVersion: readBundleVersion(),
            osPlatform: ClientVersionRules.osPlatform
        )
        precondition(resolvedIdentity.refusal == nil, resolvedIdentity.refusal ?? "")
        let identity = resolvedIdentity.identity
        // An illegal `performanceReporting` stops construction the same way,
        // naming the value (#7028).
        let performanceSettings: PerformanceReportingSettings
        do {
            performanceSettings = try options.performanceReporting.resolved()
        } catch {
            preconditionFailure("JsBaoClient: \((error as? JsBaoError)?.message ?? String(describing: error))")
        }
        self.performanceSettings = performanceSettings
        let versionHeaders = ClientVersionHeaders(version: identity.version, platform: identity.platform)
        self.versionHeaders = versionHeaders
        // A refusal can arrive on any request, before the controller below
        // exists; the relay hands it on once it does.
        let refusalRelay = UpdateRequiredRelay()
        self.options = options
        self.storageSetupHoldForTest = storageSetupHoldForTest
        self.storageBindHoldForTest = storageBindHoldForTest
        self.storageReadyHoldForTest = storageReadyHoldForTest
        // The root every component's logger is scoped from, so a runtime
        // `setLogLevel(_:)` reaches all of them.
        let logger = createLogger(level: options.logLevel, scope: "JsBaoClient")
        self.logger = logger
        // Wired with its own logger so a stalled `stream(for:)` consumer's
        // high-water warning reaches the app's log. Held in a local as well as
        // the stored property so `KvCache`'s emitter closure can capture it
        // below — an escaping closure cannot capture `self` from an initializer
        // before the instance is fully initialized.
        let eventEmitter = EventEmitter(logger: logger.forScope(scope: "EventEmitter"))
        self.eventEmitter = eventEmitter

        // Resolve the monitor: an injected fake wins; otherwise the real
        // NWPathMonitor-backed monitor, but only when autoNetwork is on.
        if let injectedMonitor {
            self.connectivityMonitor = injectedMonitor
        } else if options.autoNetwork {
            self.connectivityMonitor = NWPathConnectivityMonitor()
        } else {
            self.connectivityMonitor = nil
        }

        // Offline store
        self.offlineStore = OfflineStore()

        // Auth controller
        self.authController = AuthController(
            appId: options.appId,
            apiUrl: options.apiUrl,
            logger: logger,
            offlineStore: offlineStore,
            emitter: eventEmitter,
            refreshProxy: options.auth.refreshProxy,
            persistConfig: options.auth,
            autoUnlockOfflineOnInit: options.autoUnlockOfflineOnInit
        )
        // With no constructor token the storage setup runs the launch
        // restore, which first checks for a signed-out record. Until it has,
        // a refresh asked for by a request answered 401 waits.
        if options.token == nil {
            authController.armLaunchCheck()
        }

        // Request timing (#7028). Every timed call's event goes to the app's
        // listeners, then to the reporter, which exists only while reporting
        // is on: with it off the client starts no timer for it and posts
        // nothing. The reporter reaches the client through a weak relay,
        // filled in once construction is done.
        let reporterRelay = PerformanceReporterRelay()
        self.performanceReporterRelay = reporterRelay
        let timingAuth = self.authController
        let reporter: PerformanceReporter? = performanceSettings.enabled
            ? PerformanceReporter(
                settings: performanceSettings,
                platform: identity.platform,
                currentCredentials: { [weak timingAuth] in RequestCredentials.current(timingAuth) },
                networkingAllowed: { reporterRelay.client?.networkingAllowed() ?? false },
                post: { body, token in
                    guard let client = reporterRelay.client else { throw CancellationError() }
                    return try await client.postClientTimings(body, token: token)
                },
                log: { [weak logger] line in logger?.warn(line) }
            )
            : nil
        self.performanceReporter = reporter
        let requestTimer = RequestTimer(
            apiUrl: options.apiUrl,
            appId: options.appId,
            slowThresholdMs: performanceSettings.slowThresholdMs
        ) { [weak eventEmitter] event, mark in
            eventEmitter?.emit(event)
            reporter?.record(event, mark)
        }
        self.requestTimer = requestTimer

        // The db3 share-link keys, bound to the user the token names (#6686).
        let linkKeyAuth = self.authController
        let linkKeys = Db3LinkKeys(identity: { [weak linkKeyAuth] in linkKeyAuth?.identity().userId })
        self.db3LinkKeys = linkKeys

        // WebSocket manager — created BEFORE the HTTP client so the HTTP
        // layer can forward the live connection id as `X-JB-Connection-Id`.
        // (`HttpClientConfig` is immutable; the previous `{ nil }` placeholder
        // could never be "set after wsManager init", so Swift HTTP writes were
        // silently unattributed — JS forwards the id on every request, so the
        // server can tell the writer's own connection apart, #737.)
        let wsManager = WebSocketManager(
            logger: logger,
            maxReconnectDelayMs: Int(options.maxReconnectDelay * 1000),
            // An open socket waits for the server's `ready` within the sync
            // handshake budget, as JS bounds it with `handshakeTimeoutMs` (#5578).
            readyTimeoutMs: Int(max(0, options.sync.handshakeTimeout) * 1000)
        )
        self.wsManager = wsManager
        self.wsAuthRecovery = WsAuthRecovery(logger: logger)

        // HTTP client. Held in a local as well as the stored property so the
        // blob manager below can be constructed with it — an actor has no
        // synchronous setter, so its transport has to arrive at construction.
        let httpClient = HttpClient(config: HttpClientConfig(
            apiUrl: options.apiUrl,
            appId: options.appId,
            getToken: { [weak authController] in authController?.getToken() },
            getConnectionId: { [weak wsManager] in wsManager?.connectionId },
            getGlobalAdminAppId: { options.globalAdminAppId },
            logger: logger,
            // Route the 401 (and pre-expiry) refresh through AuthController's
            // single-flight refresh so N concurrent 401s coalesce into one
            // POST /auth/refresh, and the logout race guard applies. The
            // refresh implementation, JWT parsing, and proxy handling all live
            // in AuthController now (which owns `options.auth.refreshProxy`).
            refreshAccessToken: { [weak authController] in
                await authController?.refreshAccessToken(
                    cause: AuthController.httpRequestCause
                ) ?? .network(nil)
            },
            versionHeaders: versionHeaders,
            onUpdateRequired: { refusalRelay.fire() },
            // A request for a db3 carries the share-link key remembered for it,
            // read at each send beside the token it goes with.
            requestHeadersFor: { path in linkKeys.headers(forPath: path) },
            // Each attempt is timed under the session read with its token (#7028).
            requestTimer: requestTimer,
            credentials: { [weak authController] in RequestCredentials.current(authController) }
        ))
        self.httpClient = httpClient
        let gatedTransport = NetworkGatedTransport(base: httpClient)
        self.gatedTransport = gatedTransport

        // Document manager
        self.documentManager = DocumentManager(logger: logger)

        // Blob manager. Its collaborators are supplied here rather than
        // assigned by `setupDependencies()` afterwards (#2172): the manager is
        // an actor, so there is no synchronous way to attach them later — the
        // same construction move D2 made for `KvCache` and D3 for
        // `AnalyticsQueue`. They capture the locals `weak` (or capture the
        // `Sendable` `options` value directly) because an escaping closure
        // cannot capture `self` from an initializer before the instance is
        // fully initialized. The seventh setter, `getCurrentUserId`, is gone —
        // it was assigned and never read.
        //
        // Uploads read the signed-in identity (one token read, its user
        // parsed from that token); session uploads also read the networking
        // gate the API namespaces' transport applies. The queue is kept in
        // the offline store's database so it survives the process (#4592).
        let authController = self.authController
        let documentManager = self.documentManager
        let uploadAttempts = BlobUploadAttemptRelay()
        self.blobUploadAttempts = uploadAttempts
        self.blobManager = BlobManager(
            logger: logger,
            uploadConcurrency: options.blobUploadConcurrency,
            transport: httpClient,
            getApiUrl: { options.apiUrl },
            getAppId: { options.appId },
            getToken: { [weak authController] in authController?.getToken() },
            getGlobalAdminAppId: { options.globalAdminAppId },
            emit: { [weak eventEmitter] payload in eventEmitter?.emitErased(payload) },
            attemptStarted: { start in uploadAttempts.handler?(start) },
            currentIdentity: { [weak authController] in
                guard let identity = authController?.identity() else { return UploadIdentity(token: nil, userId: nil) }
                return UploadIdentity(token: identity.token, userId: identity.userId, epoch: identity.epoch)
            },
            networkingAllowed: { [weak gatedTransport] in gatedTransport?.networkingAllowed ?? true },
            pendingDb3Create: { [weak documentManager] db3Id in documentManager?.isPendingCreate(db3Id) ?? false },
            offlineStore: offlineStore,
            versionHeaders: versionHeaders,
            onUpdateRequired: { refusalRelay.fire() },
            db3LinkHeaders: { db3Id in linkKeys.headers(for: db3Id) },
            requestTiming: { [weak authController] in
                RequestTiming(timer: requestTimer, mark: RequestCredentials.current(authController).mark)
            }
        )

        // Analytics queue. Its collaborators are supplied here rather than
        // assigned by `setupDependencies()` afterwards (#1993, Phase D3): the
        // queue is an actor, so there is no synchronous way to attach them
        // later. They are captured `weak` from the locals for the same reason
        // `KvCache`'s emitter is — an escaping closure cannot capture `self`
        // from an initializer before the instance is fully initialized.
        let analyticsQueue = AnalyticsQueue(
            logger: logger,
            appId: options.appId,
            offlineStore: offlineStore,
            sendMessage: { [weak wsManager] message in try await wsManager?.send(message) },
            getConnectionId: { [weak wsManager] in wsManager?.connectionId },
            getUserId: { [weak authController] in authController?.getUserId() },
            appVersion: identity.version
        )
        self.analyticsQueue = analyticsQueue

        // KV cache. The emitter is supplied here rather than injected by
        // `CacheFacade` later (#1993, Phase D2): `KvCache` is an actor, so
        // there is no synchronous way to attach it after construction.
        // Forwards `cacheUpdated`/`cacheUpdateFailed` to subscribers (#1042),
        // matching the JS client. `weak` so the cache never keeps the emitter
        // (and through it the client's subscribers) alive, which is the
        // lifetime the previous `[weak self]` closure had.
        self.kvCache = KvCache(emit: { [weak eventEmitter] payload in
            // (The JS me-record re-emit is intentionally not wired here:
            // `.meUpdated` is already emitted from the WS path — a second
            // emit with the cache value would be a shape mismatch. Tracked
            // as a follow-up.)
            eventEmitter?.emitErased(payload)
        })

        // Sub-APIs whose collaborators are all available as locals here. Built
        // in phase 1 as `let`s (#2367) so the public surface carries no
        // implicitly-unwrapped optional. Every closure captures a local
        // weakly — never `self`, which is not usable yet.
        self.collections = CollectionsAPI(transport: gatedTransport)
        self.session = SessionAPI(transport: gatedTransport)
        self.links = LinksAPI()
        self.groups = GroupsAPI(transport: gatedTransport)
        self._ruleSets = RuleSetsAPI(transport: gatedTransport)
        self.invitations = InvitationsAPI(transport: gatedTransport)
        self.mcp = McpAPI(transport: gatedTransport)
        #if PRIMITIVE_EXPERIMENTAL_APIS
        self.notifications = NotificationsAPI(transport: gatedTransport)
        self._resourceMetadata = ResourceMetadataAPI(transport: gatedTransport)
        #endif
        // Blob upload/download go through `Transport.requestData`, which
        // returns the untouched response bytes. The bucket blob objects
        // (`blobBuckets.blobs(_:)`) share the client's one blob manager: its
        // queue, its stored uploads and its local copies.
        self.blobBuckets = BlobBucketsAPI(transport: gatedTransport, blobManager: blobManager)
        self._databaseTypeConfigs = DatabaseTypeConfigsAPI(transport: gatedTransport)
        // Server functions ride the same transport, and post their own
        // control routes.
        self.functions = FunctionsAPI(transport: gatedTransport, logger: logger)
        // Analytics namespace — a thin facade over the shared
        // `analyticsQueue`. All five methods fan out to the same queue.
        self.analytics = AnalyticsAPI(
            queue: analyticsQueue,
            resolveUserUlid: { [weak authController] in authController?.getUserId() }
        )
        // The version policy. Its fetch is a public read through the gated
        // transport; the first ask waits for storage so the stored policy is
        // read before the status is reported.
        let storageReady = StorageReadyWaiter()
        let appVersionController = AppVersionController(
            identity: identity,
            appId: options.appId,
            transport: gatedTransport,
            offlineStore: offlineStore,
            logger: logger,
            waitForStorage: { await storageReady.wait() }
        )
        self.appVersionController = appVersionController
        self.appVersion = AppVersionAPI(controller: appVersionController)
        refusalRelay.attach(appVersionController)
        // Wire up dependencies
        setupDependencies()
        setupSubApis()
        storageReady.attach(self)
        appVersionController.setReleaseHandler { [weak self] in self?.reconnectAfterVersionRelease() }

        // Bootstrap token synchronously so it's available for connect().
        // The async setupStorage() Task would set it too late.
        if let token = options.token {
            authController.bootstrapToken(token)
        }

        setupStorage()

        // Analytics session starts now (#963). Reset point would be an
        // auth-success handler, but the Swift client has none today, so
        // the init stamp is the session origin.
        sessionStartAt = Date()
        registerLifecycleObservers()
        reporterRelay.client = self
        registerAnalyticsAutoEventObservers()
        registerWsAuthRecoveryObserver()
        // Connectivity follows the token: every token the controller applies
        // re-authenticates an open socket in band (#2660), and one arriving
        // where there was none opens the socket (#2657, audit item A3).
        authController.setTokenAppliedHandler { [weak self] token, previous in
            self?.handleTokenApplied(token: token, previous: previous)
        }
        // Session uploads stay with the user who queued them. The queue
        // already reads the new user's epoch with every token it takes; this
        // ends the previous user's waits and transfers without waiting for
        // the queue's next step, whichever path changed the user.
        //
        // The user-scoped storage follows the signed-in user the same way,
        // whichever path changed it (a sign-in, `updateToken`, a sign-out):
        // without the rebind every db3 stays the previous user's and none
        // opens until a relaunch. Every interactive sign-in waits for it
        // before it returns.
        let blobManager = self.blobManager
        let identityLinkKeys = self.db3LinkKeys
        let identityAuth = self.authController
        authController.setIdentityChangedHandler { [weak self, weak identityAuth] _, byLogout in
            // #6686 — share links are one identity's: another user's are
            // forgotten at the change, a token cleared included, and one
            // remembered while no user was known becomes this user's.
            identityLinkKeys.settle(identityAuth?.identity().userId)
            Task { await blobManager.syncIdentity() }
            self?.signedInUserChanged(byLogout: byLogout)
        }
        authController.setSignedInHandler { [weak self] in
            await self?.userScopeRebindsSettled()
        }
    }

    deinit {
        // Safety net for clients dropped without an explicit destroy():
        // the NotificationCenter tokens must be removed so the closures
        // (which capture self weakly) aren't left registered. destroy()
        // already removes them on the normal teardown path.
        removeLifecycleObservers()
        removeAnalyticsAutoEventObservers()
        removeWsAuthRecoveryObserver()
    }

    // MARK: - Static Methods

    /// Exchange an OAuth authorization code for an access token.
    /// This is a static method that doesn't require a client instance.
    /// - Stability: production
    public static func exchangeOAuthCode(
        apiUrl: String,
        appId: String,
        code: String,
        state: String
    ) async throws -> String {
        var components = URLComponents(string: "\(apiUrl)/app/\(appId)/api/oauth/callback")!
        components.queryItems = [
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "state", value: state),
        ]
        let url = components.url!
        let (data, response) = try await NetworkSession.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw AuthError(code: .unauthorized, message: "OAuth exchange failed: \(body)")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = json["token"] as? String else {
            throw AuthError(code: .unauthorized, message: "No token in OAuth response")
        }
        return token
    }

    // MARK: - Auth / OAuth config

    // The untyped `getAuthConfig()` / `getAppConfig()` readers were removed in
    // #2367: `client.auth.getAuthConfig()` and `client.auth.getAppConfig()`
    // return the typed `AuthConfigInfo` / `AppConfigInfo` for the same
    // endpoint.

    /// Boolean predicate: can THIS (native) client start Google sign-in?
    ///
    /// Mirrors js-bao's `client.checkOAuthAvailable()`, against the client map:
    /// the provider enabled AND the `ios` entry usable. Google
    /// registers a client per platform, so a web-only app answers `false` here
    /// — the PKCE exchange this client runs would fail at Google.
    /// - Stability: production
    public func checkOAuthAvailable() async -> Bool {
        guard let cfg = try? await auth.getAuthConfig() else { return false }
        return cfg.googleSignInAvailable
    }

    // MARK: - Connection

    /// Connect to the WebSocket server
    /// - Stability: production
    public func connect() async throws {
        // The stored off-reason is left alone: `connect()` does not turn a
        // connection that is off back on (the manager aborts while
        // `shouldConnect` is false), so the reason still describes the state.
        try await connect(origin: .caller)
    }

    /// `connect()` for any origin: the client's own connects pass
    /// `.automatic`, which a refusal of this client holds.
    private func connect(origin: ConnectOrigin) async throws {
        guard !isDestroyed else { return }
        // A caller-initiated connect is a fresh incident: it must not inherit
        // the auth-recovery attempt budget an earlier session spent, or the
        // first 4401 after a re-login reports exhaustion immediately (#2637).
        // Safe from the recovery's own reconnect, which goes through
        // `wsManager.forceReconnect()` and never reaches here.
        wsAuthRecovery.reset()
        // The receive limit has to be settled before the task is
        // built: Foundation ignores it on a task that is already running, so
        // deciding it afterwards would cost a rebuilt socket.
        await ensureReceiveLimitForKnownDocuments()
        try await wsManager.connect(origin: origin)
    }

    /// Disconnect from the WebSocket server
    /// - Stability: production
    public func disconnect() async {
        // #7028 — what the reporter has queued is posted beside the socket's
        // close; a post that does not answer in 2 s is left to finish alone.
        guard let reporter = performanceReporter else {
            await disconnect(reason: .turnedOffByApp)
            return
        }
        async let closed: Void = disconnect(reason: .turnedOffByApp)
        await reporter.flush(reason: .disconnect, within: 2)
        await closed
    }

    /// The app entered the background: post what the reporter holds (#7028).
    func performanceReporterEnteredBackground() async {
        await performanceReporter?.flush(reason: .background)
    }

    /// The reporter's post: the one app-API call that is never timed, never
    /// retried on a 401 and never refreshes a token (#7028).
    func postClientTimings(_ body: String, token: String) async throws -> (status: Int, retryAfter: String?) {
        guard var components = URLComponents(string: options.apiUrl) else {
            throw JsBaoError(code: .invalidArgument, message: "Invalid API URL: \(options.apiUrl)")
        }
        components.percentEncodedPath = "/app/\(options.appId)/api/analytics/client-timings"
        components.percentEncodedQuery = nil
        guard let url = components.url else {
            throw JsBaoError(code: .invalidArgument, message: "Invalid API URL: \(options.apiUrl)")
        }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(options.globalAdminAppId, forHTTPHeaderField: "X-Global-Admin-App-Id")
        versionHeaders.apply(to: &request)
        request.httpBody = Data(body.utf8)
        let (_, response) = try await NetworkSession.data(for: request)
        let http = response as? HTTPURLResponse
        return (http?.statusCode ?? 0, http?.value(forHTTPHeaderField: "Retry-After"))
    }

    /// Disconnect and record why, so a later `CONNECTION_DISABLED` names it.
    private func disconnect(reason: ConnectionOffReason) async {
        lock.withLock {
            connectionOffReason = reason
            switch reason {
            case .turnedOffByApp, .signedOut: appAskedForConnection = false
            case .offline, .authFailed: break
            }
        }
        await wsManager.disconnect()
    }

    /// Set whether the client should maintain a WebSocket connection.
    ///
    /// `true` connects now, or, while no token is held (signed out, or after
    /// an offline launch), as soon as a sign-in or a refresh brings one, also
    /// with `autoNetwork: false`. It stands until `setShouldConnect(false)`,
    /// `disconnect()` or `logout()`.
    /// - Stability: production
    public func setShouldConnect(_ shouldConnect: Bool) async {
        lock.withLock {
            connectionOffReason = shouldConnect ? nil : .turnedOffByApp
            appAskedForConnection = shouldConnect
        }
        await wsManager.setDesiredConnection(shouldConnect: shouldConnect, origin: .caller)
    }

    /// Turn the connection off on the client's own account (not the app's),
    /// recording why so a later `CONNECTION_DISABLED` names it (#6953).
    private func turnConnectionOff(_ reason: ConnectionOffReason) async {
        lock.withLock { connectionOffReason = reason }
        await wsManager.setDesiredConnection(shouldConnect: false)
    }

    /// Force reconnect the WebSocket, returning once the reconnect has been
    /// initiated.
    /// - Stability: production
    public func forceReconnectAsync() async {
        await wsManager.forceReconnect(origin: .caller)
    }

    /// Check if WebSocket is connected: open, and receiving the user's events.
    public var isConnected: Bool {
        wsManager.isConnected
    }

    /// Get the current connection ID
    public var connectionId: String {
        wsManager.connectionId
    }

    // MARK: - Channels (#3278)

    /// Join a channel a server function authorized.
    ///
    /// `grant` is the token `ctx.channels.authorize` handed back: a signed,
    /// short-lived credential naming this app, this channel and this user.
    /// Resolves on the server's ack FOR THIS CHANNEL, so concurrent
    /// subscribes cannot resolve each other, and throws
    /// `JsBaoError(.channelSubscribeFailed)` on the server's uniform refusal
    /// (an expired, tampered, cross-app or cross-user grant are deliberately
    /// indistinguishable), on a 20 s ack timeout, when the channel is left
    /// while joining, or when the socket closes while joining.
    ///
    /// Calling it again with a fresh grant RENEWS the membership: expiry is
    /// the only revocation a channel has, so an app that wants a long-lived
    /// channel re-invokes its authorizing function before `expiresAt` and
    /// subscribes again. Two calls for the SAME channel run one after the
    /// other, so a renewal issued while an earlier subscribe is still in flight
    /// is answered on its own merits rather than by whichever frame arrives
    /// first. A call made while the socket is down registers the grant, asks
    /// for a connection, and is sent when the socket opens. Frames arrive as
    /// the `.channelMessage` event; held grants are presented again after a
    /// reconnect, and a re-presented grant the server refuses is announced as
    /// `.channelSubscribeFailed`. Mirrors JS `subscribeToChannel`.
    /// - Stability: beta
    public func subscribeToChannel(_ channel: String, grant: String) async throws -> ChannelSubscription {
        guard !channel.isEmpty else {
            throw JsBaoError(code: .invalidArgument, message: "subscribeToChannel: channel is required")
        }
        guard !grant.isEmpty else {
            throw JsBaoError(code: .invalidArgument, message: "subscribeToChannel: a channel grant is required")
        }
        return try await chainedChannelSubscribe(channel, grant: grant).value
    }

    /// Leave a channel. Idempotent, and safe on a closed socket: the
    /// registration goes either way, so a reconnect does not bring it back.
    ///
    /// A subscribe still in flight, or queued behind one, is cancelled with
    /// it: leaving means leaving, so a queued renewal cannot put the
    /// membership back afterwards, and a `subscribeToChannel` call still
    /// waiting for its ack throws rather than resolving with a subscription
    /// to a channel this client has already left. Mirrors JS
    /// `unsubscribeFromChannel`.
    /// - Stability: beta
    public func unsubscribeFromChannel(_ channel: String) {
        // Grant, chain and generation go together, and the generation is
        // bumped BEFORE the pending calls are settled: a caller that
        // subscribes again from its error path starts a new generation rather
        // than racing this one.
        let waiting = channelRegistry.leave(channel)
        // #7028 — a sent attempt cancelled by the leave ends unanswered; an
        // unsent one has no probe and emits nothing.
        for probe in channelRegistry.takeProbes(waiting) { probe.finish(ok: false) }
        // Nothing waiting means nothing to reject and no `channelSubscribeFailed`
        // to announce: leaving is what the app asked for.
        for join in waiting {
            join.continuation.resume(throwing: JsBaoError(
                code: .channelSubscribeFailed,
                message: "subscribeToChannel: '\(channel)' was left while joining",
                details: ["channel": .string(channel)]
            ))
        }
        if wsManager.isSocketOpen {
            sendControlFrame(ChannelUnsubscribeFrame(channel: channel))
        }
    }

    /// Queue one subscribe attempt behind whatever this channel is already
    /// waiting on, however that one ends — the previous call's outcome is its
    /// caller's; this one only needs the wire to itself. And only while the
    /// app still wants this channel: an `unsubscribeFromChannel` between
    /// queueing and running means this attempt must not resurrect the
    /// membership it just left, and a `destroy()` means nothing may run at
    /// all. The generation is read and the chain replaced in one step, so
    /// two calls for the same channel made at the same moment queue behind
    /// each other rather than both taking the wire.
    private func chainedChannelSubscribe(_ channel: String, grant: String) -> Task<ChannelSubscription, Error> {
        channelRegistry.reserveChain(channel) { epoch, previous in
            Task<ChannelSubscription, Error> { [weak self] in
                if let previous { await previous.value }
                guard let self else { throw JsBaoError(code: .unavailable) }
                guard self.channelRegistry.isCurrent(channel, epoch: epoch) else {
                    let reason = self.channelRegistry.isDestroyed
                        ? "the client was destroyed before this subscribe to '\(channel)' ran"
                        : "'\(channel)' was left before this subscribe ran"
                    throw JsBaoError(
                        code: .channelSubscribeFailed,
                        message: "subscribeToChannel: \(reason)",
                        details: ["channel": .string(channel)]
                    )
                }
                return try await self.startChannelSubscribe(channel, grant: grant)
            }
        }
    }

    /// One attempt: register the grant, park the caller, put the frame on the
    /// wire — or, with the socket down, ask for a connection and let the open
    /// flush send it.
    private func startChannelSubscribe(_ channel: String, grant: String) async throws -> ChannelSubscription {
        // Registered BEFORE the send, so a socket that drops between the two
        // re-issues this subscribe on reconnect rather than losing it.
        channelRegistry.setGrant(channel, grant: grant)
        return try await withCheckedThrowingContinuation { continuation in
            let join = ChannelMembershipRegistry.PendingJoin(grant: grant, continuation: continuation, sent: false)
            // A registry that was destroyed between the generation check and
            // here has already resumed everything it will ever resume; this
            // caller is resumed here, by the only party that still holds it.
            guard channelRegistry.addPending(channel, join) else {
                continuation.resume(throwing: JsBaoError(
                    code: .channelSubscribeFailed,
                    message: "subscribeToChannel: the client was destroyed while joining '\(channel)'",
                    details: ["channel": .string(channel)]
                ))
                return
            }
            let ackTimeout = channelSubscribeAckTimeoutForTest ?? Self.channelSubscribeAckTimeout
            channelRegistry.setTimeoutTask(channel, id: join.id, Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(ackTimeout * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                self.settleChannelSubscribe(channel, .failure(JsBaoError(
                    code: .channelSubscribeFailed,
                    message: "subscribeToChannel: no answer for '\(channel)' within \(Int(ackTimeout))s",
                    details: ["channel": .string(channel)]
                )))
            })
            // The send is CLAIMED, so this and the open flush cannot both put
            // the frame on the wire: whichever sees the socket open first
            // sends, the other finds the attempt already sent.
            if wsManager.isSocketOpen {
                // Timed from the frame's dispatch, behind any control frame
                // still queued ahead of it (#7028).
                let probe = pendingSocketProbe(ClientSocketOperation.channelSubscribe)
                if channelRegistry.claimSend(channel, id: join.id, probe: probe) {
                    sendControlFrame(ChannelSubscribeFrame(channel: channel, grant: grant), probe: probe)
                }
            } else {
                // The receive limit is settled before the socket is built, as
                // `connect()` does. A raise that lands after the open — storage
                // setup's, when this join beat it — rebuilds the socket, and
                // that close rejects this join before its ack can arrive.
                Task { [weak self] in
                    guard let self else { return }
                    await self.ensureReceiveLimitForKnownDocuments()
                    try? await self.wsManager.connect()
                }
            }
        }
    }

    /// Re-present a stored grant after a reconnect — through the SAME chain an
    /// explicit subscribe uses, so every answer stays attributable to the
    /// request that asked for it. Nobody is waiting on this one, so its
    /// refusal is announced as `.channelSubscribeFailed` rather than thrown.
    private func reissueChannelSubscribe(_ channel: String, grant: String) {
        let epoch = channelRegistry.epoch(channel)
        let attempt = chainedChannelSubscribe(channel, grant: grant)
        Task { [weak self] in
            do {
                _ = try await attempt.value
            } catch {
                guard let self else { return }
                // A re-issue the app cancelled is not a failure to announce.
                guard self.channelRegistry.epoch(channel) == epoch else { return }
                // A re-issue the socket carried away is not a refusal: keep the
                // registration so the next reconnect presents the grant again,
                // and say nothing. Only the SERVER's answer removes a membership.
                guard self.wsManager.isSocketOpen else {
                    self.channelRegistry.setGrantIfAbsent(channel, grant: grant)
                    return
                }
                self.eventEmitter.emit(ChannelSubscribeFailedEvent(
                    channel: channel,
                    message: (error as? JsBaoError)?.message ?? String(describing: error)
                ))
            }
        }
    }

    /// Settle every call waiting on one channel — with the ack, or with the
    /// refusal. Only that channel's waiters and only that channel's
    /// registration: a client with several subscriptions must not lose the
    /// ones that worked. A refusal nobody asked for — the reconnect re-issue,
    /// where the client presented a stored grant on its own initiative — is
    /// announced as `.channelSubscribeFailed`, since a thrown error cannot
    /// report it and silently dropping the registration would leave the app
    /// believing it was still in a channel it had just been removed from.
    private func settleChannelSubscribe(_ channel: String, _ outcome: Result<Int, Error>) {
        let waiting = channelRegistry.takePending(channel)
        // #7028 — a sent attempt is answered by the ack, or ends unanswered
        // with a refusal or its timeout.
        let answered: Bool
        if case .success = outcome { answered = true } else { answered = false }
        for probe in channelRegistry.takeProbes(waiting) { probe.finish(ok: answered) }
        switch outcome {
        case .failure(let error):
            channelRegistry.removeGrant(channel)
            if waiting.isEmpty {
                eventEmitter.emit(ChannelSubscribeFailedEvent(
                    channel: channel,
                    message: (error as? JsBaoError)?.message ?? String(describing: error)
                ))
            }
            for join in waiting { join.continuation.resume(throwing: error) }
        case .success(let expiresAt):
            for join in waiting {
                join.continuation.resume(returning: ChannelSubscription(
                    channel: channel,
                    expiresAt: expiresAt,
                    unsubscribe: { [weak self] in self?.unsubscribeFromChannel(channel) }
                ))
            }
        }
    }

    /// Give up on every subscribe waiting for an answer, because the socket
    /// that would have carried it is gone. The GRANTS stay: the socket failed,
    /// not the credential, and the reconnect pass presents each one again.
    /// What must not stay is a pending attempt — its answer can never arrive,
    /// and leaving it in the per-channel chain would hold the re-issue behind
    /// it for the full ack timeout.
    private func abortPendingChannelSubscribes(reason: String) {
        rejectChannelJoins(channelRegistry.takeAllPending(), reason: reason)
    }

    /// `destroy()`'s version: the registry is marked destroyed and drained
    /// in one step, and only then are the callers resumed. A renewal queued
    /// behind one of them wakes when its predecessor is rejected here, finds
    /// the registry destroyed, and rejects itself — it cannot register a
    /// grant or park a continuation on a client that is gone, and nothing
    /// registered before the drain is left unresumed.
    private func destroyChannelSubscriptions() {
        rejectChannelJoins(channelRegistry.destroy(), reason: "the client was destroyed")
    }

    private func rejectChannelJoins(
        _ taken: [(channel: String, joins: [ChannelMembershipRegistry.PendingJoin])],
        reason: String
    ) {
        // #7028 — a sent attempt whose socket went ends unanswered.
        for probe in channelRegistry.takeProbes(taken.flatMap(\.joins)) { probe.finish(ok: false) }
        for (channel, joins) in taken {
            for join in joins {
                join.continuation.resume(throwing: JsBaoError(
                    code: .channelSubscribeFailed,
                    message: "subscribeToChannel: \(reason) while joining '\(channel)'",
                    details: ["channel": .string(channel)]
                ))
            }
        }
    }

    /// The reconnect pass. A channel membership is a server-side row keyed by
    /// the connection that is now gone, so every held grant has to be
    /// presented again. First the subscribes made while the socket was down —
    /// they are already waiting for an ack and have sent nothing, so their
    /// frame goes now and the re-issue pass skips them (a second attempt
    /// would queue behind the first, which could then only end in its
    /// timeout). Then every other held grant, through the ordinary re-issue.
    private func resubscribeChannelsOnConnect() {
        guard wsManager.isSocketOpen else { return }
        var flushed: Set<String> = []
        let makeProbe = { [self] in pendingSocketProbe(ClientSocketOperation.channelSubscribe) }
        for (channel, grant, probe) in channelRegistry.claimUnsentSends(makeProbe: makeProbe) {
            flushed.insert(channel)
            sendControlFrame(ChannelSubscribeFrame(channel: channel, grant: grant), probe: probe)
            logger.debug("[channel] sent a subscribe held back by a closed socket", channel)
        }
        for (channel, held) in channelRegistry.heldGrants() where !flushed.contains(channel) {
            reissueChannelSubscribe(channel, grant: held.grant)
            logger.debug("[channel] re-subscribed on reconnect", channel)
        }
    }

    /// Encode one outbound control frame and hand it to the socket. Fire and
    /// forget: the frames this carries are answered by frames of their own,
    /// and a send that fails on a closing socket is covered by the close
    /// handler's abort.
    ///
    /// Sent in INVOCATION order. `WebSocketManager.send` is concurrent, and a
    /// detached task per frame would let a leave-and-rejoin reach the server
    /// as subscribe-then-unsubscribe: the new call would resolve on its ack
    /// and the server would then remove the membership it had just granted
    /// (CSO-002). JS gets the order from `ws.send` for free; here
    /// every send waits for the one before it.
    ///
    /// `probe` times the frame from its dispatch, after the frames ahead of
    /// it, and is abandoned when the frame is never dispatched (#7028).
    private func sendControlFrame<Frame: Encodable & Sendable>(_ frame: Frame, probe: SocketOperationProbe? = nil) {
        guard let data = try? JSONCoding.encodeData(frame),
              let text = String(data: data, encoding: .utf8) else {
            logger.debug("[channel] failed to encode control frame")
            probe?.abandon()
            return
        }
        lock.withLock {
            let previous = channelControlSendChain
            channelControlSendChain = Task { [weak self] in
                await previous?.value
                guard let self else {
                    probe?.abandon()
                    return
                }
                if let probe { self.markSocketProbeSent(probe) }
                do {
                    try await self.wsManager.send(text)
                } catch {
                    probe?.abandon()
                }
            }
        }
    }

    #if DEBUG
    /// Test-only: put `task` at the end of the control-frame send chain, so
    /// the next control frame waits for it.
    func enqueueControlSendForTest(_ task: Task<Void, Never>) {
        lock.withLock {
            let previous = channelControlSendChain
            channelControlSendChain = Task {
                await previous?.value
                await task.value
            }
        }
    }
    #endif

    /// A frame's `payload`: the function's own value, as `JSONValue`; `nil`
    /// when absent or JSON `null`.
    private static func framePayload(_ raw: Any?) -> JSONValue? {
        guard let raw, !(raw is NSNull) else { return nil }
        return try? JSONCoding.decode(JSONValue.self, from: raw)
    }

    /// `expiresAt` as the server sends it — epoch milliseconds — or 0.
    private static func epochMilliseconds(_ raw: Any?) -> Int {
        if let int = raw as? Int { return int }
        if let double = raw as? Double, double.isFinite { return Int(double) }
        if let number = raw as? NSNumber { return number.intValue }
        return 0
    }

    // MARK: - Authentication

    /// Wait until somebody is signed in, then report who and in which mode.
    ///
    /// Mirrors js-bao's `client.waitForAuthReady()` (audit item A12): it
    /// resolves with a **non-optional** userId, and it THROWS when no user
    /// arrives — on `authFailed`, or when the timeout expires. It used to
    /// resolve at `markAuthReady()`, which made "nobody is signed in" a success
    /// with a nil userId, so callers had to re-check the state themselves and
    /// the ones that did not carried on as an anonymous client.
    ///
    /// To wait for session restore to settle WITHOUT requiring a signed-in user
    /// — the cold-start "is there a session?" question — use
    /// `waitForStorageReady(timeout:)`, which reports a Bool.
    /// - Stability: production
    @discardableResult
    public func waitForAuthReady(
        timeout: TimeInterval = 10
    ) async throws -> (userId: String, mode: NetworkMode) {
        let userId = try await awaitUserId(timeout: timeout, failOnAuthFailed: true)
        return (userId: userId, mode: authController.getNetworkMode())
    }

    /// Wait for a user id, including one from a sign-in that starts AFTER this
    /// call — the JS semantics (audit item A12). It used to throw the
    /// moment auth-readiness landed, so awaiting it across an interactive
    /// sign-in could never succeed.
    /// - Stability: production
    public func waitForUserId(timeout: TimeInterval = 10) async throws -> String {
        // JS's `waitForUserId` waits out its timeout regardless of auth-failed;
        // only `waitForAuthReady` races the failure event.
        try await awaitUserId(timeout: timeout, failOnAuthFailed: false)
    }

    /// Poll for a derivable user id until `timeout`, optionally failing early
    /// on an `authFailed` event.
    ///
    /// Polling rather than continuation plumbing: a userId can land from an
    /// `.authSuccess`, an `.authState`, an offline unlock or a session restore
    /// that finishes mid-wait, and every one of those already updates the
    /// controller. Reading the controller covers them all without a
    /// per-source subscription that could resume a continuation twice. It is
    /// also what `AuthAPI.waitForUserId` has always done.
    private func awaitUserId(
        timeout: TimeInterval,
        failOnAuthFailed: Bool
    ) async throws -> String {
        // Subscribe BEFORE reading the state, not after: an `authFailed`
        // emitted in between would otherwise land on nobody, and the wait would
        // run to its timeout instead of rejecting on the failure it exists to
        // catch. The fast path (somebody is already signed in) pays one
        // subscribe/cancel for it.
        let failure = AuthFailureBox()
        var subscription: EventSubscription?
        if failOnAuthFailed {
            subscription = eventEmitter.subscribe(AuthFailedEvent.self) { [authController] event in
                // Order the failure against the sign-in the way JS's
                // `Promise.race` does — whichever lands FIRST settles the wait
                // for good. A poll reads state, not arrival order, so a failure
                // followed within one poll interval by a token would otherwise
                // resolve successfully, carrying the caller straight through
                // the failure this wait exists to reject on. The controller's
                // userId at the instant the failure arrives is the ordering
                // witness: nil means the failure got here first, so record it;
                // non-nil means somebody signed in first, so let them win.
                guard authController.getUserId() == nil else { return }
                failure.record(event)
            }
        }
        defer { subscription?.cancel() }

        if let userId = authController.getUserId() { return userId }

        // Failure before userId at every check, for the same first-settlement
        // reason: a recorded failure is one that arrived while nobody was
        // signed in, so it precedes any userId this poll can see.
        let deadline = Date().addingTimeInterval(max(0, timeout))
        while true {
            if let event = failure.value {
                throw AuthError(
                    code: .unauthorized,
                    message: event.message ?? event.reason ?? "auth failed"
                )
            }
            if let userId = authController.getUserId() { return userId }
            if Date() >= deadline { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        if let event = failure.value {
            throw AuthError(
                code: .unauthorized,
                message: event.message ?? event.reason ?? "auth failed"
            )
        }
        if let userId = authController.getUserId() { return userId }
        throw JsBaoError(code: .unavailable, message: "waitForUserId timeout")
    }

    // MARK: - Predicates + getters (P2)

    /// `true` iff `documentId` is the app's root doc. Mirrors js-bao's
    /// `client.isRootDocument(documentId)`. Local-only — reads
    /// `rootDocId` straight from the JWT payload (no network, no
    /// async).
    /// - Stability: production
    /// - Serves: inbound subscribe
    @available(*, deprecated, message: "Root documents are a documents feature with no db3 counterpart: build on db3 (client.db3). It keeps answering until a later removal project. (api-surface-stability)")
    public func isRootDocument(_ documentId: String) -> Bool {
        guard let root = rootDocIdFromJwt() else { return false }
        return root == documentId
    }

    /// Sync read of `rootDocId` from the parsed JWT payload, matching
    /// js-bao's `payload.user.rootDocId || payload.rootDocId` lookup.
    /// `nil` if no token is loaded or neither field is set. Internal
    /// helper used by `rootDocId` and `isRootDocument`.
    private func rootDocIdFromJwt() -> String? {
        guard let payload = authController.getJwtPayload() else { return nil }
        if let user = payload["user"] as? [String: Any],
           let root = user["rootDocId"] as? String, !root.isEmpty {
            return root
        }
        if let root = payload["rootDocId"] as? String, !root.isEmpty {
            return root
        }
        return nil
    }

    /// Y.Doc state hash for an open document. Used for cache-validity
    /// checks (the WebSocket sync protocol echoes this hash). Throws
    /// `notFound` if the doc isn't open. Matches js-bao's
    /// `client.getDocHash(documentId)`.
    /// - Stability: production
    /// - Serves: inbound subscribe
    @available(*, deprecated, message: "A Yjs document hash has no db3 counterpart; client.db3.state reports a db3's state: build on db3 (client.db3). It keeps answering until a later removal project. (api-surface-stability)")
    public func getDocHash(documentId: String) throws -> String {
        guard let hash = documentManager.getDocHash(documentId: documentId) else {
            throw JsBaoError(
                code: .notFound,
                message: "Document `\(documentId)` is not open"
            )
        }
        return hash
    }

    /// Top-level convenience wrapper around
    /// `documents.getDocumentPermission(documentId:)`. js-bao exposes
    /// this on the client root, which is the call site cross-platform
    /// code tends to use.
    /// - Stability: production
    /// - Serves: GET /app/{appId}/api/documents/{documentId}/permissions
    @available(*, deprecated, message: "Documents are deprecated: for a db3 use client.db3.state(_:) and its permission. It keeps answering until a later removal project. (api-surface-stability)")
    public func getDocumentPermission(_ documentId: String) -> DocumentPermission? {
        documentManager.getPermission(documentId)
    }

    /// Discover the `PrimitiveSchema`s present in an open doc, keyed
    /// by model name. Walks the `_meta_*` Y.Maps the SchemaSync layer
    /// reads.
    ///
    /// **Swift-specific shape**: js-bao calls this with just a doc id
    /// and enumerates every top-level shared type. The current Yrs FFI
    /// on Swift doesn't expose `Doc.root_refs()`, so callers have to
    /// supply the candidate `modelNames` list. Names without `_meta_*`
    /// data simply don't appear in the result.
    ///
    /// Returns `nil` if the doc isn't open.
    /// - Stability: production
    /// - Serves: GET /app/{appId}/api/documents/{documentId}/schema
    @available(*, deprecated, message: "Documents are deprecated: for a db3 use client.db3.schema(_:). It keeps answering until a later removal project. (api-surface-stability)")
    public func getDocumentSchema(
        documentId: String,
        modelNames: [String]
    ) -> [String: PrimitiveSchema]? {
        guard let doc = documentManager.getDocument(documentId) else { return nil }
        return SchemaDiscovery.discoverSchema(
            doc: doc, modelNames: modelNames
        ).models
    }

    // MARK: - Model mappings + default doc (P2)
    //
    // Swift's `BaoModel<T>` and `DynamicModel` take the YDocument
    // explicitly, so the JS-style "default doc + model registry" isn't
    // strictly needed — but cross-platform code that calls
    // `setDefaultDocumentId` / `addDocumentModelMapping` should still
    // work. We store the mappings on the client and expose them to
    // callers that want to consult the registry; nothing else in Swift
    // reads them automatically.

    private var modelToDocumentId: [String: String] = [:]
    private var defaultDocumentIdStorage: String?

    /// Register `modelName → documentId` so a later
    /// `getDocumentModelMapping(modelName)` returns this doc. Throws
    /// `notFound` if the doc isn't open. Mirrors js-bao's
    /// `client.addDocumentModelMapping(modelName, documentId)`.
    /// - Stability: production
    /// - Serves: inbound subscribe
    @available(*, deprecated, message: "Documents are deprecated: for a db3 use client.setModelDefaultDb3(_:_:). It keeps answering until a later removal project. (api-surface-stability)")
    public func addDocumentModelMapping(
        modelName: String, documentId: String
    ) throws {
        guard documentManager.isOpen(documentId) else {
            throw JsBaoError(
                code: .notFound,
                message: "Document `\(documentId)` is not open. " +
                         "Open the document before mapping a model to it."
            )
        }
        lock.withLock {
            modelToDocumentId[modelName] = documentId
        }
    }

    /// Bind `modelName` to the db3 `db3Id`: an untyped db3's open declares
    /// the models bound to it, so their indexes and unique constraints are
    /// in force before the first save. Bind before you subscribe; a binding
    /// made while the db3 is open applies at its next open. Unlike
    /// ``addDocumentModelMapping(modelName:documentId:)`` it checks nothing:
    /// the db3 need not be open, bound or held on this device. Read back by
    /// ``getDocumentModelMapping(modelName:)``, removed by
    /// ``clearDocumentModelMapping(modelName:)``. No save reads it: every
    /// save names its db3. The Swift form of js-bao's
    /// `BaseModel.setModelDefaultDb3`.
    /// - Stability: production
    public func setModelDefaultDb3(_ modelName: String, _ db3Id: String) {
        lock.withLock {
            modelToDocumentId[modelName] = db3Id
        }
    }

    /// The per-model bindings as set (no fallback to the default), and the
    /// default document: what decides the models a db3's open declares.
    func modelDefaultDb3s() -> (perModel: [String: String], global: String?) {
        lock.withLock { (modelToDocumentId, defaultDocumentIdStorage) }
    }

    /// Remove a `modelName → documentId` mapping. No-op if none exists.
    /// - Stability: production
    public func clearDocumentModelMapping(modelName: String) {
        lock.withLock {
            _ = modelToDocumentId.removeValue(forKey: modelName)
        }
    }

    /// Resolve a `modelName` to its registered doc, or the default
    /// doc if no per-model mapping exists. Returns `nil` if neither
    /// is set. Matches js-bao's `getDocumentIdForModel` /
    /// `getDocumentModelMapping`.
    /// - Stability: production
    public func getDocumentModelMapping(modelName: String) -> String? {
        return lock.withLock {
            modelToDocumentId[modelName] ?? defaultDocumentIdStorage
        }
    }

    /// Set the doc used as a fallback when no per-model mapping
    /// applies. Throws `notFound` if the doc isn't open, unless it is a db3
    /// whose store is bound here: a resident one is accepted, one whose rows
    /// have not loaded is refused `DB3_NOT_RESIDENT`.
    /// - Stability: production
    /// - Serves: inbound subscribe
    @available(*, deprecated, message: "Documents are deprecated: for a db3 use client.setDefaultDb3(_:). It keeps answering until a later removal project. (api-surface-stability)")
    public func setDefaultDocumentId(_ documentId: String) throws {
        try applyDefaultDocumentId(documentId)
    }

    /// `setDefaultDocumentId`'s body, for `setDefaultDb3` (#5365): the public
    /// member is deprecated in favour of `setDefaultDb3` and delegates here.
    func applyDefaultDocumentId(_ documentId: String) throws {
        if !documentManager.isOpen(documentId), let binding = recordLogBinding(documentId), !binding.isClosed {
            guard binding.isResident else { throw db3NotResidentError([documentId], source: "setDefaultDb3") }
        } else if !documentManager.isOpen(documentId) {
            throw JsBaoError(
                code: .notFound,
                message: "Document `\(documentId)` is not open. " +
                         "Open the document before setting it as the default."
            )
        }
        lock.withLock {
            defaultDocumentIdStorage = documentId
        }
    }

    /// The `db3`-named form of ``setDefaultDocumentId(_:)``: the document used
    /// as a fallback when no per-model mapping applies. As there, nothing in
    /// Swift reads it automatically; every save names its document
    /// (`save(in:)`).
    /// - Throws: `DB3_NOT_RESIDENT` for a db3 whose rows have not loaded here;
    ///   `notFound` for a document neither open nor a bound db3.
    /// - Stability: production
    public func setDefaultDb3(_ db3Id: String) throws {
        if let binding = recordLogBinding(db3Id), !binding.isClosed, !binding.isResident {
            throw db3NotResidentError([db3Id], source: "setDefaultDb3")
        }
        try applyDefaultDocumentId(db3Id)
    }

    /// - Stability: production
    public func clearDefaultDocumentId() {
        lock.withLock {
            defaultDocumentIdStorage = nil
        }
    }

    /// The fallback document id used when a model does not name one.
    public var defaultDocumentId: String? {
        lock.withLock { defaultDocumentIdStorage }
    }

    // MARK: - Cross-document model store (parity with js-bao `initJsBao({ models })`)
    //
    // js-bao keeps one process-wide SQLite mirror (`BaseModel.dbInstance`)
    // + a registry of every open `Y.Doc`, so `TodoItem.query()` spans all
    // open documents transparently. Swift's equivalent is one shared store
    // per model, owned here on the client, with every open document
    // auto-connected on `openDocument`/`createDocument` and disconnected on
    // `closeDocument`.
    //
    // App code never touches the store directly — it goes through the
    // codegen'd static facade on the model type:
    //   • reads (cross-doc):  `TodoItem.query()` / `.count()` / `.find(id)`
    //   • reads (one doc):    `TodoItem.query(options: .init(documents:[id]))`
    //   • writes (one doc):   `try TodoItem.create(value, in: docId)` etc.
    // The facade forwards to the `*Shared` methods below on the configured
    // default client (see `configureDefault`). The store type
    // (`MultiDocModel`) is internal plumbing.

    /// Get-or-create the shared cross-document store for `schema`, lazily
    /// registering the model (and connecting every already-open document)
    /// on first use. Internal — app code uses the codegen'd `Model.*` facade.
    @discardableResult
    func sharedModel(for schema: PrimitiveSchema) -> MultiDocModel {
        // Fast path returns an already-registered store without the connect
        // sweep; only a freshly-created store connects the open documents.
        var newlyCreated = false
        let created: MultiDocModel = lock.withLock {
            if let existing = sharedModels[schema.name] {
                return existing
            }
            let model = MultiDocModel(schema: schema)
            sharedModels[schema.name] = model
            newlyCreated = true
            return model
        }
        guard newlyCreated else { return created }
        // A model saved into a format-1 document is deprecated: records
        // belong in a db3. One warning per model per document, in the JS
        // client's words.
        created.setFormat1SaveWarning { [logger] model, documentId in
            logger.warn("saving `\(model)` into format-1 document \(documentId) is deprecated: records belong in a db3")
        }
        // #3719 — registration stays non-throwing, but a schema declaring a
        // unique constraint on a stringset field will have every write
        // refused; say so once, when the model is first registered.
        if let violation = schema.uniqueStringsetViolation {
            logger.warn(
                "Model \(schema.name): writes will be refused —", violation.message
            )
        }
        // Connect docs opened before this model was registered. Done
        // outside `lock` because `connect` takes the document manager's
        // lock; holding both risks a lock-ordering inversion.
        for entry in documentManager.openDocumentsSnapshot() {
            created.connect(docId: entry.documentId, doc: entry.doc)
        }
        bindRecordLogDocumentsTo(created)
        return created
    }

    /// The shared store for an already-registered model, or `nil`. Internal.
    func sharedModel(_ modelName: String) -> MultiDocModel? {
        return lock.withLock { sharedModels[modelName] }
    }

    /// Every model registered with this client's shared cross-document stores.
    /// A record-log document declares and projects this set at bind.
    func registeredModelNames() -> [String] {
        lock.withLock { Array(sharedModels.keys) }.sorted()
    }

    /// Every connected `(model, document)` member of the shared store, for
    /// the debug inspector. Each entry is the per-doc writer for one model in
    /// one open document — so the inspector can surface cross-document data
    /// without apps binding per-doc models by hand.
    /// - Stability: production
    public func inspectableSharedMembers() -> [(modelName: String, documentId: String, model: DynamicModel)] {
        let models = lock.withLock { sharedModels }
        var out: [(modelName: String, documentId: String, model: DynamicModel)] = []
        for (name, shared) in models {
            for docId in shared.connectedDocIds {
                if let member = shared.member(docId: docId) {
                    out.append((modelName: name, documentId: docId, model: member))
                }
            }
        }
        return out
    }

    /// Resolve the per-doc writer for a model. The member only exists while
    /// the document is open (connected to the shared store), so a closed
    /// doc throws — opening is always an explicit step (matches js-bao).
    /// `source` is the verb a not-resident db3's refusal names.
    func requireMember(_ schema: PrimitiveSchema, in docId: String, source: String = "save") throws -> DynamicModel {
        guard let member = sharedModel(for: schema).member(docId: docId) else {
            throw JsBaoError(
                code: .notFound,
                message: "Document `\(docId)` is not open. Open it " +
                         "(client.openDocument) before writing `\(schema.name)` records."
            )
        }
        // A bound db3 is a destination once its rows are here.
        if let local = member.local as? RecordLogModelDelegate, !local.binding.isResident {
            throw db3NotResidentError([docId], source: source)
        }
        return member
    }

    /// Pre-register models so the client maintains a shared cross-document
    /// store for each and connects documents opened *after* this call.
    /// Mirrors js-bao's `initJsBao({ models })`. Idempotent. Optional — the
    /// generated `Model.query()` facade lazily registers on first use — but
    /// recommended at startup so a document opened before any query is
    /// already mirrored.
    /// - Stability: production
    public func registerModels(_ schemas: [PrimitiveSchema]) {
        for schema in schemas { _ = sharedModel(for: schema) }
    }

    /// `PrimitiveModel.Type` overload: `client.registerModels([TodoRecord.self, …])`.
    /// - Stability: production
    public func registerModels(_ types: [any PrimitiveModel.Type]) {
        registerModels(types.map { $0.primitiveSchema })
    }

    /// Connect a freshly-opened document to every registered shared store.
    /// Called from the open/create paths; safe to call repeatedly (a
    /// re-connect re-seeds the doc's rows).
    func connectToSharedModels(documentId: String, doc: YDocument) {
        let models = lock.withLock { Array(sharedModels.values) }
        // A record-log document's records are not in the Y.Doc at all, so
        // each member is pointed at the document's record store instead of at
        // nested maps. `nil` is an ordinary document and nothing below changes
        // for it.
        let recordLog = recordLogState.binding(documentId)
        for model in models {
            let member = model.connect(docId: documentId, doc: doc)
            if let recordLog {
                do {
                    try member.bindRecordLog(recordLog)
                } catch {
                    logger.warn("[record-log] could not bind", model.schema.name, "to", documentId, ":", error.localizedDescription)
                }
            }
        }
        // The models read the db3's store from here: it answers queries.
        recordLog?.attached = true
    }

    /// Drop a closing document's rows from every shared store so later
    /// cross-document reads don't return stale state.
    private func disconnectFromSharedModels(documentId: String) {
        let models = lock.withLock { Array(sharedModels.values) }
        for model in models { model.disconnect(docId: documentId) }
        recordLogState.binding(documentId)?.attached = false
    }

    // MARK: - Default client (backs the codegen'd `Model.query()` facade)

    private static let defaultClientLock = NSLock()
    // Every access to `_defaultClient` goes through `defaultClientLock`
    // (see the accessors below), so the mutable static is safe despite not
    // being concurrency-checked — hence `nonisolated(unsafe)`.
    nonisolated(unsafe) private static var _defaultClient: JsBaoClient?

    /// Configure the process-wide default client that the codegen'd static
    /// query facade (`TodoRecord.query()`, `.count()`, `.findAll()`,
    /// `.subscribe(_:)`) reads. Call once after constructing your client —
    /// the template's `AppState` wires it for you. Replacing it (e.g.
    /// across a sign-out/sign-in) is allowed.
    /// - Stability: production
    public static func configureDefault(_ client: JsBaoClient) {
        defaultClientLock.withLock {
            _defaultClient = client
        }
    }

    /// The configured default client, or `nil` if `configureDefault` was
    /// never called.
    public static var `default`: JsBaoClient? {
        defaultClientLock.withLock { _defaultClient }
    }

    /// Clear the default client. Mainly for test teardown.
    /// - Stability: production
    public static func clearDefault() {
        defaultClientLock.withLock {
            _defaultClient = nil
        }
    }

    /// The default client or a precondition failure with remediation. Used
    /// by the codegen'd facade — a missing default is a setup bug, so we
    /// fail loudly rather than silently returning no rows (which reads as
    /// "no data" and hides the cause).
    /// - Stability: production
    public static func requireDefault(
        file: StaticString = #fileID, line: UInt = #line
    ) -> JsBaoClient {
        guard let client = `default` else {
            preconditionFailure(
                "No default JsBaoClient configured. Call " +
                "JsBaoClient.configureDefault(client) at startup before " +
                "using a generated Model.query()/count()/findAll(). The " +
                "template's AppState wires this during initialize().",
                file: file, line: line
            )
        }
        return client
    }

    // MARK: - Stale offline writes

    /// The saves of a db3 the room refused for coming back after the offline
    /// window that wait for an answer: each in conflict with another client's
    /// change, in the order they were made, with every record it writes and
    /// the later saves waiting behind it. Read from this device's copy,
    /// whether or not the db3 is open; empty when there is none.
    ///
    /// ```swift
    /// for conflict in try await client.staleWriteConflicts(documentId: db3Id) {
    ///     print(conflict.saveId, conflict.records.compactMap(\.reason))
    /// }
    /// ```
    /// - Stability: beta
    public func staleWriteConflicts(documentId: String) async throws -> [StaleWriteConflict] {
        try await db3StaleConflicts(documentId)
    }

    /// Register the resolver that saves in conflict go to: each judging pass
    /// in a db3 that finds conflicts calls it once, with every save in
    /// conflict, and applies the answers it returns. Until it returns, the
    /// rows show this client's values and each save's call stays suspended.
    /// A save it leaves out, or every save when it throws, enters the
    /// conflict list. The client holds one resolver: ``setStaleWriteResolver(_:)``
    /// fills the same slot, and the later registration replaces the earlier.
    ///
    /// ```swift
    /// let stop = client.onStaleWriteConflict { event in
    ///     event.conflicts.map { .mine($0.saveId) }
    /// }
    /// ```
    ///
    /// - Parameter resolver: The function that answers conflicts.
    /// - Returns: A closure that empties the slot, if it still holds `resolver`.
    /// - Stability: beta
    @discardableResult
    public func onStaleWriteConflict(_ resolver: @escaping StaleWriteResolver) -> @Sendable () -> Void {
        let state = recordLogState
        let token = state.setStaleWriteResolver(resolver)
        return { state.clearStaleWriteResolver(ifStill: token) }
    }

    /// Fill the resolver slot ``onStaleWriteConflict(_:)`` fills, or empty it
    /// with `nil`: then saves in conflict go straight to the conflict list.
    ///
    /// ```swift
    /// client.setStaleWriteResolver { event in event.conflicts.map { .theirs($0.saveId) } }
    /// client.setStaleWriteResolver(nil)
    /// ```
    /// - Stability: beta
    public func setStaleWriteResolver(_ resolver: StaleWriteResolver?) {
        recordLogState.setStaleWriteResolver(resolver)
    }

    /// Answer saves in a db3's conflict list (``staleWriteConflicts(documentId:)``),
    /// each by its `saveId`, as the resolver would. Returns once the answers
    /// are stored: a re-sent save leaves when the db3 is next live, and the
    /// saves waiting behind an answered one are judged again. Answers given
    /// while the db3 is not open are kept on this device and applied when it
    /// next opens.
    ///
    /// ```swift
    /// let conflicts = try await client.staleWriteConflicts(documentId: db3Id)
    /// try await client.resolveStaleWriteConflicts(documentId: db3Id, conflicts.map { .theirs($0.saveId) })
    /// ```
    ///
    /// - Throws: `JsBaoError(.invalidArgument)` naming each `saveId` that is
    ///   not in the list; nothing is answered.
    /// - Stability: beta
    public func resolveStaleWriteConflicts(documentId: String, _ resolutions: [StaleWriteResolution]) async throws {
        try await db3ResolveStaleConflicts(documentId, resolutions)
    }

    // MARK: - Top-level offline-metadata browsing (gap 14)

    /// List metadata for all docs the local store has persisted.
    /// Returns one entry per documentId. Matches js-bao's
    /// `client.listLocalDocuments()`.
    /// - Stability: production
    /// - Serves: inbound subscribe
    @available(*, deprecated, message: "Documents are deprecated: for a db3 use client.db3.stored(). It keeps answering until a later removal project. (api-surface-stability)")
    public func listLocalDocuments() -> [String: LocalMetadataEntry] {
        documentManager.getMetadataIndex()
    }

    /// Evict a single doc's local data from this device. Background;
    /// the call returns once the eviction task is scheduled. A db3 that lives
    /// only on this device is kept (its only copy is here): remove it with
    /// `client.db3.delete`.
    /// - Stability: production
    /// - Serves: inbound subscribe
    @available(*, deprecated, message: "Documents are deprecated: for a db3 use client.db3.evict(_:options:). It keeps answering until a later removal project. (api-surface-stability)")
    public func evictLocalDocument(_ documentId: String) async {
        if await isLocalOnlyDb3(documentId) || isOtherUsersLocalOnlyDb3Row(documentId) {
            logger.warn("[evict]", documentId, "— kept: it lives only on this device; remove it with client.db3.delete")
            return
        }
        await forgetLocalDocument(documentId)
    }

    /// `evictLocalDocument` with no local-only guard: the lifecycle's own
    /// removal of a db3 whose store it has already purged.
    func forgetLocalDocument(_ documentId: String) async {
        // A record-log document's purge is not here but inside
        // `evictLocalData`, which is the one path every eviction passes
        // through: an evicting `closeDocument`, a retention sweep and a
        // document the server reports gone all reach it without coming through
        // this method. See `DocumentManager.purgeLocalStoreData`.
        await documentManager.evictLocalData(documentId: documentId)
        // #3764 — the eviction took the row the refused belief was read from,
        // which is the recovery the docs prescribe for a client whose row is
        // confirmed stale. Left standing, the mark would answer that reopen with
        // the old disagreement and never ask the platform at all.
        clearFormatRefusal(documentId, reason: "evicted")
    }

    /// Storage for the active retention policy. Applied immediately
    /// when set; subsequent doc opens / persists update the
    /// `lastOpenedAt` and `localBytes` fields that enforcement reads.
    private var retentionPolicyStorage: RetentionPolicy = .init()

    /// Every retention run the `retentionPolicy` setter started, the last
    /// one waiting for the ones before it: settles once all have.
    var retentionEnforcement: Task<Void, Never>? { lock.withLock { retentionEnforcementStorage } }
    private var retentionEnforcementStorage: Task<Void, Never>?

    /// Apply a retention policy that bounds the local document store.
    ///
    /// - `ttl`: docs whose `lastOpenedAt` is older than this are
    ///   evicted on the next enforcement pass; a db3 copy stored here
    ///   whose last use is older. A positive number of seconds, a fraction
    ///   included; `nil` is no TTL. A policy with a `ttl` of `0`, a negative
    ///   or a non-finite number is refused the same way as a refused
    ///   `maxDocs` below.
    /// - `maxDocs`: only the most-recently-opened N docs are kept, N a
    ///   positive integer; `nil` is no cap. A policy with `maxDocs` of `0`
    ///   or a negative is refused: the policy stays as it was, no
    ///   enforcement runs, and one error line is logged
    ///   (`client.db3.setRetentionPolicy(_:)` throws instead). For
    ///   db3s, the most copies stored on this device (`db3.stored()`), the
    ///   least recently used evicted first: a copy's last use is the later
    ///   of its last open and the end of its last subscription. A
    ///   subscribed copy, one with unsent writes and a pending create are
    ///   never evicted and still count.
    /// - `maxBytes`: oldest docs are evicted until total `localBytes`
    ///   fits the budget. Never removes a db3 copy.
    /// - `default`/`preserveOnSignOut`: stored for parity with js-bao's
    ///   shape; not yet enforced (matches JS — those fields are set
    ///   but not consumed by `enforceRetentionPolicy` either).
    ///
    /// Enforcement runs immediately and again as docs open/close
    /// (which is when `lastOpenedAt` / `localBytes` shift).
    public var retentionPolicy: RetentionPolicy {
        get { lock.withLock { retentionPolicyStorage } }
        set {
            // A setter cannot throw: a refused cap or TTL leaves everything as it was.
            if let refusal = newValue.refusal(call: "client.retentionPolicy") {
                logger.error(refusal.message)
                return
            }
            // Each call's format-1 pass applies its own policy, as before;
            // its db3 sweep follows it, after every earlier call's (#5085).
            lock.withLock {
                retentionPolicyStorage = newValue
                let previous = retentionEnforcementStorage
                retentionEnforcementStorage = Task { [newValue, weak self] in
                    guard let self else { return }
                    // The db3 rows its `ttl` pass would hand the lifecycle go
                    // first, so its `maxDocs` count is the one it took before.
                    if let ttlMs = newValue.ttl.map(\.wholeMilliseconds) {
                        await self._db3Lifecycle.retentionExpire(self.db3RowsPastTtl(ttlMs))
                    }
                    await self.documentManager.enforceRetentionPolicy(
                        ttlMs: newValue.ttl.map(\.wholeMilliseconds),
                        maxDocs: newValue.maxDocs,
                        maxBytes: newValue.maxBytes
                    )
                    await previous?.value
                    await self._db3Lifecycle.enforceRetention(
                        ttlMs: newValue.ttl.map { Int64($0.wholeMilliseconds) },
                        maxDocs: newValue.maxDocs
                    )
                }
            }
        }
    }

    /// Mark a doc as deleted locally — wipes the in-memory metadata
    /// entry and removes the persisted offline-store record.
    ///
    /// **Note on JS parity:** js-bao's `client.markMetadataDeleted`
    /// only records a dedup-tombstone timestamp and does NOT wipe
    /// local data (that's done separately via `evictLocalDocument`).
    /// Swift intentionally diverges here: callers want data actually
    /// gone, not just marked. If you only need the dedup signal in
    /// cross-platform code, call this method conditionally on the
    /// platform.
    /// - Stability: production
    /// - Serves: DELETE /app/{appId}/api/documents/{documentId}
    @available(*, deprecated, message: "Document metadata sync has no db3 counterpart: build on db3 (client.db3). It keeps answering until a later removal project. (api-surface-stability)")
    public func markMetadataDeleted(_ documentId: String) async {
        await documentManager.evictLocalData(documentId: documentId)
    }

    // MARK: - waitFor* family (gap 12)
    //
    // Mirrors the JS client's UX waiters. Implementations poll the
    // underlying state on a short interval rather than installing
    // dedicated subscribers — the JS counterparts use the same
    // pattern internally, just with a Promise/observable wrapper.
    // Polling cap defaults to 200ms; callers that need finer granularity
    // can drop the interval.

    /// Wait until `isSynced(documentId)` reports true (initial sync
    /// completed for the doc). Throws `unavailable` on timeout.
    /// - Stability: production
    /// - Serves: inbound subscribe
    @available(*, deprecated, message: "Documents are deprecated: for a db3 use client.db3.subscribe(_:options:) and its ready(). It keeps answering until a later removal project. (api-surface-stability)")
    public func waitForInitialSync(
        documentId: String,
        timeout: TimeInterval = 10,
        pollInterval: TimeInterval = 0.2
    ) async throws {
        try await pollUntil(timeout: timeout, pollInterval: pollInterval) {
            self.documentManager.isSynced(documentId)
        }
    }

    /// Wait until the client and server hold identical document state.
    /// Polls the live `checkStateVector` round trip until it reports
    /// `inSync`, throwing on timeout. Mirrors js-bao's `waitForInSync`.
    /// Because it depends on a real server round trip, it correctly does
    /// NOT confirm while the socket is down or a local edit is still in the
    /// outbound debounce — `checkStateVector` reports `(false, false)` then.
    /// - Stability: production
    @available(*, deprecated, message: "The stateVectorCheck frame is deprecated with the documents family: build on db3 (client.db3). It keeps answering until a later removal project. (api-surface-stability)")
    public func waitForInSync(
        documentId: String,
        timeout: TimeInterval = 10,
        pollInterval: TimeInterval = 0.2
    ) async throws {
        try await awaitStateVector(
            documentId: documentId,
            timeout: timeout,
            pollInterval: pollInterval,
            operation: "waitForInSync"
        ) { $0.inSync }
    }

    /// Wait until the server confirms it holds all of this client's writes.
    /// Polls the live `checkStateVector` round trip until it reports
    /// `includesWrites`, throwing on timeout. Mirrors js-bao's
    /// `waitForWriteConfirmation`. Because it depends on a real server round
    /// trip, it correctly does NOT confirm a write that's still in the 50ms
    /// outbound debounce or unsendable because the socket is down —
    /// `checkStateVector` reports `(false, false)` then.
    /// - Stability: production
    @available(*, deprecated, message: "The stateVectorCheck frame is deprecated with the documents family: build on db3 (client.db3). It keeps answering until a later removal project. (api-surface-stability)")
    public func waitForWriteConfirmation(
        documentId: String,
        timeout: TimeInterval = 10,
        pollInterval: TimeInterval = 0.2
    ) async throws {
        try await awaitStateVector(
            documentId: documentId,
            timeout: timeout,
            pollInterval: pollInterval,
            operation: "waitForWriteConfirmation"
        ) { $0.includesWrites }
    }

    /// Poll the live `checkStateVector` round trip until `satisfied` reports
    /// true or the caller's `timeout` elapses, throwing `.unavailable` on
    /// timeout. Each inner round trip is bounded by the caller's *remaining*
    /// time, not `checkStateVector`'s default 5s: when the socket is open but
    /// the server never answers a `stateVectorCheck`, an unbounded inner call
    /// would block for the full 5s before the outer deadline was re-checked,
    /// so a short-timeout waiter (e.g. `waitForInSync(timeout: 0.3)`) could
    /// block for ~5s instead of the requested 300ms.
    private func awaitStateVector(
        documentId: String,
        timeout: TimeInterval,
        pollInterval: TimeInterval,
        operation: String,
        satisfied: (_ verdict: (includesWrites: Bool, inSync: Bool)) -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            // Bound the round trip by the time the caller still has, so a
            // silent server can't stretch the wait past `timeout`.
            if satisfied(await stateVectorCheck(documentId: documentId, timeout: remaining)) {
                return
            }
            // Sleep the poll interval, but never past the deadline.
            let left = deadline.timeIntervalSinceNow
            if left <= 0 { break }
            let sleep = min(max(0, pollInterval), left)
            if sleep > 0 {
                try await Task.sleep(nanoseconds: UInt64(sleep * 1_000_000_000))
            }
        }
        throw JsBaoError(
            code: .unavailable,
            message: "\(operation) timeout for \(documentId)"
        )
    }

    // MARK: - State-vector check (inSync / includesWrites)
    //
    // A live round-trip against the server: send the doc's Yjs state
    // vector and await the `stateVectorCheckResponse` carrying
    // `includesWrites` / `inSync`. Mirrors js-bao's `checkStateVector`.
    // Disconnected → (false, false); no local doc → (true, true);
    // timeout → (false, false). Continuations are parked in a
    // lock-guarded array keyed by documentId, the same pattern
    // `WebSocketManager` uses for its connect/disconnect waiters.

    private struct StateVectorWaiter {
        let id: UUID
        let continuation: CheckedContinuation<(includesWrites: Bool, inSync: Bool), Never>
        /// Times the check from its frame's send (#7028); nil until then.
        var probe: SocketOperationProbe?
    }

    /// How a socket waiter was resolved, for its timing (#7028).
    private enum SocketWaiterOutcome {
        /// The answering frame arrived.
        case answered
        /// No answer in time.
        case timedOut
        /// The frame was never sent.
        case unsent

        func settle(_ probe: SocketOperationProbe?) {
            switch self {
            case .answered: probe?.finish(ok: true)
            case .timedOut: probe?.finish(ok: false)
            case .unsent: probe?.abandon()
            }
        }
    }

    private let stateVectorLock = NSLock()
    private var stateVectorWaiters: [String: [StateVectorWaiter]] = [:]

    /// Send the local state vector to the server and await its verdict on
    /// whether the server holds all of this client's writes
    /// (`includesWrites`) and whether both sides are identical (`inSync`).
    /// Mirrors js-bao's `checkStateVector(documentId, timeoutMs)`.
    /// - Stability: production
    @available(*, deprecated, message: "The stateVectorCheck frame is deprecated with the documents family: build on db3 (client.db3). It keeps answering until a later removal project. (api-surface-stability)")
    public func checkStateVector(
        documentId: String,
        timeout: TimeInterval = 5
    ) async -> (includesWrites: Bool, inSync: Bool) {
        await stateVectorCheck(documentId: documentId, timeout: timeout)
    }

    /// `checkStateVector`'s round trip, for the client's own callers: the
    /// public member is deprecated, and the waiters built on it are not all.
    func stateVectorCheck(
        documentId: String,
        timeout: TimeInterval = 5
    ) async -> (includesWrites: Bool, inSync: Bool) {
        guard wsManager.isSocketOpen else { return (false, false) }
        guard let stateVector = documentManager.encodeStateVectorBase64(documentId) else {
            // No local doc — nothing of ours to lose.
            return (true, true)
        }

        let message: [String: Any] = [
            "type": "stateVectorCheck",
            "documentId": documentId,
            "stateVector": stateVector,
        ]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: message),
              let jsonString = String(data: jsonData, encoding: .utf8) else {
            return (false, false)
        }

        let waiterId = UUID()
        return await withCheckedContinuation { (continuation: CheckedContinuation<(includesWrites: Bool, inSync: Bool), Never>) in
            stateVectorLock.withLock {
                stateVectorWaiters[documentId, default: []].append(
                    StateVectorWaiter(id: waiterId, continuation: continuation)
                )
            }

            // Resolve to a failure verdict if no response lands in time.
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.resolveStateVectorWaiter(id: waiterId, documentId: documentId, result: (false, false), outcome: .timedOut)
            }

            // Fire the request; a send failure also resolves to failure.
            Task { [weak self] in
                guard let self else { return }
                // #7028 — timed from the frame's send; a waiter already
                // resolved by its timeout sends a frame nobody times.
                let probe = self.startSocketProbe(ClientSocketOperation.stateVectorCheck)
                let attached: Bool = self.stateVectorLock.withLock {
                    guard let index = self.stateVectorWaiters[documentId]?.firstIndex(where: { $0.id == waiterId }) else { return false }
                    self.stateVectorWaiters[documentId]?[index].probe = probe
                    return true
                }
                if !attached { probe.abandon() }
                do {
                    try await self.wsManager.send(jsonString)
                } catch {
                    self.resolveStateVectorWaiter(id: waiterId, documentId: documentId, result: (false, false), outcome: .unsent)
                }
            }
        }
    }

    /// Resume a single pending waiter (by id) exactly once. The atomic
    /// remove-under-lock guarantees the timeout and the server response
    /// can't both resume the same continuation.
    private func resolveStateVectorWaiter(
        id: UUID,
        documentId: String,
        result: (includesWrites: Bool, inSync: Bool),
        outcome: SocketWaiterOutcome
    ) {
        let resolved: StateVectorWaiter? = stateVectorLock.withLock {
            guard var waiters = stateVectorWaiters[documentId],
                  let idx = waiters.firstIndex(where: { $0.id == id }) else {
                return nil
            }
            let waiter = waiters.remove(at: idx)
            if waiters.isEmpty {
                stateVectorWaiters.removeValue(forKey: documentId)
            } else {
                stateVectorWaiters[documentId] = waiters
            }
            return waiter
        }
        outcome.settle(resolved?.probe)
        resolved?.continuation.resume(returning: result)
    }

    // MARK: - Oversize outbound payloads (#3559)
    //
    // A payload too large for one inline frame is uploaded to R2 and named by
    // `uploadId`, exactly as the JS client does (`transmitLocalUpdate`). Two
    // steps, in this order: ask the room for an upload URL over the socket,
    // then PUT the bytes at it. The room mints the key, so the URL cannot be
    // composed here.
    //
    // The waiter pattern is `checkStateVector`'s, keyed on the request id the
    // room echoes rather than on a document: several documents can have an
    // upload in flight at once, and two uploads for the SAME document must not
    // resolve each other's continuation.

    private struct UploadUrlWaiter {
        let id: String
        let continuation: CheckedContinuation<(uploadId: String, url: String)?, Never>
        /// Times the request from its frame's send (#7028); nil until then.
        var probe: SocketOperationProbe?
    }

    private let uploadUrlLock = NSLock()
    private var uploadUrlWaiters: [String: UploadUrlWaiter] = [:]

    /// Ask the room for an upload URL, `nil` if the socket is shut, the send
    /// fails, or no answer lands in time.
    private func requestUploadUrl(
        documentId: String,
        timeout: TimeInterval = 10
    ) async -> (uploadId: String, url: String)? {
        guard wsManager.isSocketOpen else { return nil }
        let requestId = ULID.generate()
        // `[String: String]`, not `[String: Any]`: every field of this frame is
        // a string, so it needs no untyped lowering (`TransportSpineTests`'
        // budget).
        let message: [String: String] = [
            "type": "getUploadUrl",
            "documentId": documentId,
            "requestId": requestId,
        ]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: message),
              let jsonString = String(data: jsonData, encoding: .utf8) else {
            return nil
        }

        return await withCheckedContinuation {
            (continuation: CheckedContinuation<(uploadId: String, url: String)?, Never>) in
            uploadUrlLock.withLock {
                uploadUrlWaiters[requestId] = UploadUrlWaiter(
                    id: requestId, continuation: continuation
                )
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.resolveUploadUrlWaiter(requestId: requestId, result: nil, outcome: .timedOut)
            }
            Task { [weak self] in
                guard let self else { return }
                // #7028 — timed from the frame's send.
                let probe = self.startSocketProbe(ClientSocketOperation.uploadUrl)
                let attached: Bool = self.uploadUrlLock.withLock {
                    guard self.uploadUrlWaiters[requestId] != nil else { return false }
                    self.uploadUrlWaiters[requestId]?.probe = probe
                    return true
                }
                if !attached { probe.abandon() }
                do {
                    try await self.wsManager.send(jsonString)
                } catch {
                    self.resolveUploadUrlWaiter(requestId: requestId, result: nil, outcome: .unsent)
                }
            }
        }
    }

    /// Resume a pending upload-URL waiter exactly once. The atomic
    /// remove-under-lock is what keeps the timeout and the server's answer
    /// from both resuming the same continuation.
    private func resolveUploadUrlWaiter(
        requestId: String,
        result: (uploadId: String, url: String)?,
        outcome: SocketWaiterOutcome
    ) {
        let waiter: UploadUrlWaiter? = uploadUrlLock.withLock {
            uploadUrlWaiters.removeValue(forKey: requestId)
        }
        outcome.settle(waiter?.probe)
        waiter?.continuation.resume(returning: result)
    }

    /// Upload one outbound payload and answer the `uploadId` the frame names
    /// it by. Returns `nil` when the payload could not be uploaded, which is
    /// the caller's cue to leave the update queued rather than send a frame
    /// the server cannot resolve — JS `transmitLocalUpdate` returns `false` on
    /// the same failures.
    ///
    /// The round trip runs DETACHED, and that is not incidental. A flush runs
    /// on the document's outbound debounce task, and the next local edit
    /// cancels that task (`queueOutboundUpdate`) — which, once the flush
    /// contains a `URLSession` PUT, cancels the upload mid-flight. The send
    /// then fails, and the flush owner RETAINS the batch without retrying, so
    /// a burst of writes strands everything after the first frame with nothing
    /// scheduled to carry it. The cancellation means "a newer edit arrived",
    /// never "abandon the frame already going out", so the network work runs
    /// on a task of its own; awaiting a non-throwing task's value is not
    /// itself a cancellation point.
    func uploadOutboundUpdate(documentId: String, payload: [UInt8]) async -> String? {
        let work = Task.detached { [weak self] () -> String? in
            guard let self else { return nil }
            return await self.performOutboundUpload(
                documentId: documentId, payload: payload
            )
        }
        return await work.value
    }

    private func performOutboundUpload(
        documentId: String,
        payload: [UInt8]
    ) async -> String? {
        guard let minted = await requestUploadUrl(documentId: documentId) else {
            logger.warn("Could not get an upload URL for doc:", documentId)
            return nil
        }
        guard let url = URL(string: minted.url) else {
            logger.warn("Invalid upload URL for doc:", documentId, minted.url)
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(payload)
        do {
            let (_, response) = try await NetworkSession.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                logger.warn("Non-HTTP response uploading update for doc:", documentId)
                return nil
            }
            guard (200..<300).contains(http.statusCode) else {
                logger.warn(
                    "Failed to upload update for doc:", documentId,
                    "status:", http.statusCode
                )
                return nil
            }
            logger.debug(
                "Uploaded oversize update for doc:", documentId,
                "bytes:", payload.count, "uploadId:", minted.uploadId
            )
            return minted.uploadId
        } catch {
            logger.warn(
                "Failed to upload update for doc:", documentId,
                error.localizedDescription
            )
            return nil
        }
    }

    /// Route an incoming `stateVectorCheckResponse` to every waiter parked
    /// on this document.
    private func handleStateVectorCheckResponse(
        documentId: String,
        includesWrites: Bool,
        inSync: Bool
    ) {
        let waiters = stateVectorLock.withLock {
            stateVectorWaiters.removeValue(forKey: documentId) ?? []
        }
        for waiter in waiters {
            waiter.probe?.finish(ok: true)
            waiter.continuation.resume(returning: (includesWrites, inSync))
        }
    }

    /// Initial-auth-flow handoff. Returns once the auth controller's
    /// bootstrap settles (either authenticated or the offline grace
    /// window confirms the user can keep going). Differs from
    /// `waitForAuthReady` in that `waitForAuthReady` returns on
    /// *online* readiness; `waitForAuthBootstrap` returns on either
    /// online OR offline-with-grant.
    /// - Stability: production
    public func waitForAuthBootstrap(timeout: TimeInterval = 10) async throws {
        try await pollUntil(
            timeout: timeout, pollInterval: 0.1
        ) {
            let state = self.authController.getAuthState()
            return state.authenticated || state.mode == .offline
        }
    }

    /// Common polling loop used by every `waitFor*` above. Returns when
    /// `predicate()` first returns true. Throws `unavailable` if the
    /// timeout elapses first.
    private func pollUntil(
        timeout: TimeInterval,
        pollInterval: TimeInterval,
        // The predicate is invoked synchronously on this method's own
        // executor, once per poll iteration, and is never stored or sent
        // to another task — so it doesn't need to be `@Sendable`. Dropping
        // `@Sendable` lets a caller's predicate mutate captured state without
        // a false concurrent-mutation diagnostic (the closure never escapes
        // to concurrent execution).
        predicate: @escaping () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return }
            try await Task.sleep(nanoseconds: UInt64(max(0, pollInterval) * 1_000_000_000))
        }
        throw JsBaoError(
            code: .unavailable,
            message: "waitFor* timeout after \(timeout)s"
        )
    }

    /// The current auth state.
    public var authState: AuthState {
        authController.getAuthState()
    }

    /// The current user's id, or `nil` when unauthenticated.
    public var userId: String? {
        authController.getUserId()
    }

    /// Check if user is authenticated
    /// - Stability: production
    public func isAuthenticated() -> Bool {
        authController.isAuthenticated()
    }

    /// How the access token is persisted: `mode` is `"persisted"` or
    /// `"memory"`, and a persisted token also reports its storage-key
    /// `prefix`.
    public var authPersistenceInfo: [String: JSONValue] {
        var info: [String: JSONValue] = [:]
        if options.auth.persistJwtInStorage {
            info["mode"] = .string("persisted")
            info["prefix"] = .string(options.auth.storageKeyPrefix ?? "default")
        } else {
            info["mode"] = .string("memory")
        }
        return info
    }

    /// Logout.
    ///
    /// Convenience overload mirroring the original `wipeLocal`-only signature.
    /// Forwards to `logout(options:)`.
    /// - Stability: production
    public func logout(wipeLocal: Bool = false) async throws {
        try await logout(options: LogoutOptions(wipeLocal: wipeLocal))
    }

    /// Logout with the full JS option surface.
    ///
    /// Mirrors JS `logout(options)` (src/client/JsBaoClient.ts):
    ///  * `revokeOffline` — also revoke the stored offline access grant.
    ///  * `wipeLocal` — delete everything the user signing out stored on this
    ///    device, their local-only db3s included, and the read cache. With
    ///    nobody signed in (a launch whose session was refused) it is the last
    ///    user who was signed in here, and nobody's data when the device has
    ///    no record of one. Someone who signs in while the call runs keeps
    ///    what they stored.
    ///  * `clearOfflineIdentity` — drop the in-memory offline identity
    ///    (defaults to `true`, matching JS).
    ///  * `waitForDisconnect` — await WebSocket teardown before returning;
    ///    when `false` (the default) the socket is still torn down here, just
    ///    not awaited inside the auth controller.
    ///
    /// (`redirectTo` is web-only `window.location` navigation and has no
    /// native analog — apps drive their own navigation after logout, so it is
    /// intentionally not modeled on `LogoutOptions`.)
    /// - Stability: production
    public func logout(options: LogoutOptions) async throws {
        // The local teardown (close sweep, user-scoped reset, and the
        // `wipeLocal` purge) lives in `runLogoutCleanup`, which the auth
        // controller awaits inside `logout` — before `AuthLogoutCompleteEvent`
        // and before any `waitForDisconnect` teardown (#2874).
        try await authController.logout(options: options)
        await disconnect(reason: .signedOut)
    }

    /// Every document the logout has to close: the ones the document
    /// manager still holds (open, or open-then-evicted with their update
    /// observer intact) plus every document still connected to a shared
    /// cross-document store.
    ///
    /// The second set is not redundant. `evictAllLocalData()` clears
    /// `openDocs` while closing nothing, and a document created but never
    /// reopened has no update observer at all — so after an app-level
    /// `evictAllLocal()` the shared stores are the only remaining record that
    /// the signed-out user's rows are still there to read.
    private func logoutSweepDocumentIds() -> [String] {
        let models = lock.withLock { Array(sharedModels.values) }
        var ids = Set(documentManager.retainedDocumentIdsForLogout())
        for model in models { ids.formUnion(model.connectedDocIds) }
        return Array(ids)
    }

    /// The sweep's documents still to close: `logoutSweepDocumentIds()` less
    /// each db3 the document manager no longer holds whose store is still
    /// bound. Closing such a db3 again changes nothing (its close keeps the
    /// binding); the logout's `releaseAll(unbind: true)` unbinds it.
    private func logoutSweepDocumentIdsToClose() -> [String] {
        let held = Set(documentManager.retainedDocumentIdsForLogout())
        return logoutSweepDocumentIds().filter { held.contains($0) || recordLogBinding($0) == nil }
    }

    /// Everything the client tears down for a logout, awaited by
    /// `AuthController.logout` through `onLogoutCleanup`. Mirrors the
    /// JS client's `handleLogoutCleanup`.
    ///
    /// `signingOutUser` is the user the logout signs out, fixed by the auth
    /// controller before the logout first suspended; a wipe deletes that
    /// user's data and no other's (#7212).
    private func runLogoutCleanup(options: LogoutOptions, signingOutUser: String?) async {
        // The signed-out user's db3s are released from here: nothing is sent
        // for them, and a db3 open or bind waits until the cleanup settled.
        let db3Release = beginDb3IdentityRelease()
        defer { db3IdentityRelease.end(db3Release) }
        // A `me.ownedDocuments` refresh still in flight answers with the
        // signed-out user's documents. Stop it before the cleanup below, or
        // its rows land in the local cache after the wipe and the next user's
        // local-first list returns them.
        await _me.cancelBackgroundRefresh()
        // A `syncMetadata` in flight has nothing to cancel it, so it is fenced
        // instead: whatever it fetched for the signed-out user is dropped.
        endMetadataSession()

        // Close every document the app may still be holding. `closeDocument`
        // is the client-level close, so each document also leaves every shared
        // cross-document store (`disconnectFromSharedModels`), loses its
        // update observer, clears its sync watchdog and outbound queue state,
        // and sends a best-effort `unsubscribe` while the socket is still up.
        //
        // The sweep runs over `logoutSweepDocumentIds()`, not over the
        // open-document map alone: an app-level `evictAllLocal()` before the
        // logout clears `openDocs` without closing anything, leaving those
        // documents connected to the shared stores (and, once opened, still
        // observed) — which is precisely the state whose rows would otherwise
        // stay readable afterwards.
        //
        // Drained in a loop rather than from one snapshot: an `openDocument`
        // racing this sweep can commit after the snapshot was taken. JS takes
        // a single pass (`listOpenDocIds()`), so the loop is a Swift addition
        // and must fail loudly rather than silently — a non-empty snapshot
        // after the last pass means documents are still open and the
        // signed-out user's rows are still readable.
        //
        // A db3 the close kept bound stays connected to the shared stores
        // until the release below unbinds it (#6597). The passes leave it to
        // that release, and the warning is decided after it, so it names only
        // documents that stay readable.
        for _ in 0..<3 {
            let documentIds = logoutSweepDocumentIdsToClose()
            if documentIds.isEmpty { break }
            for documentId in documentIds {
                _ = await closeDocument(
                    documentId,
                    options: CloseDocumentOptions(evictLocal: false),
                    door: nil
                )
            }
        }

        // Every db3 subscription ends (`DB3_DISPOSED`) and every db3 is closed
        // on the socket and unbound, wipe or not: the sweep's close keeps a
        // db3's store bound, so this is what takes the signed-out user's db3s
        // out of reads and writes. A start-up binding still running for them
        // is discarded when it finishes.
        forgetDb3Identity()
        await _db3Lifecycle.releaseAll(unbind: true)

        let stillOpen = logoutSweepDocumentIds()
        if !stillOpen.isEmpty {
            logger.warn(
                "[logout] close sweep did not drain:", stillOpen.count,
                "document(s) still open after 3 passes and the db3 release",
                "(\(stillOpen.sorted().joined(separator: ", ")));",
                "the signed-out user's rows may remain readable (#2874)"
            )
        }

        // Anything logged since the drain at the start of the logout is
        // dropped: the next user to sign in sends and persists only their own.
        // A wiping logout leaves none of the signed-out user's events stored.
        await analyticsQueue.discardForLogout(wipeLocal: options.wipeLocal)

        // On every logout, wipe or not: a signed-out user's failed create may
        // not retry under the next session's transport.
        documentManager.resetUserScopedStateForLogout()
        // The signed-out user's session uploads go inert, kept in memory for
        // their user's next sign-in in this process; waits on them end.
        await blobManager.identityChanged()
        // A signed-out user's share links are forgotten.
        db3LinkKeys.clear()

        // The wipe runs AFTER the sweep, and the order is required — this is
        // the one deliberate departure from JS, which wipes first.
        // `evictAllLocalData()` clears `openDocs` and `docPersistence`, so
        // wiping first would leave the sweep nothing to iterate: no document
        // closed, no update observer cancelled, nothing disconnected from the
        // shared stores — the whole fix a no-op for `logout(wipeLocal: true)`.
        // (JS gets away with its order because `evictLocalDocument` drops the
        // persistence handle, not the open-doc entry.)
        if options.wipeLocal { await wipeLocalData(of: signingOutUser) }
    }

    /// Delete everything `user` stored on this device, for a wipe with nobody
    /// signed in as them any more: a wiping `logout`, and a wiping
    /// `revokeOfflineGrant` outside their session. `user` is who the wipe was
    /// for when it was asked (#7212), so someone who signs in while it runs
    /// keeps what they stored. The read cache, which every user of the device
    /// shares, is emptied. With `nil` no user's data is deleted.
    private func wipeLocalData(of user: String?) async {
        if let hold = logoutRecordLogWipeHoldForTest { await hold() }
        await documentManager.wipeLocalData(of: user)
        await clearSharedCaches()
        await clearStoredAnalytics(of: user)
        // And every document's own tables, including the ones this session
        // never opened — the record-log stores, and whatever large documents a
        // pre-removal build left on the device.
        await purgeLegacyLargeDocumentTables()
        await purgeAllRecordLogDocuments(for: user)
    }

    /// The read cache and the local copies of blobs, which no user's name is on.
    private func clearSharedCaches() async {
        await kvCache.clearAll()
        await blobManager.clearCache()
    }

    /// The events `user`'s earlier sessions stored and did not send.
    private func clearStoredAnalytics(of user: String?) async {
        guard let user else { return }
        do {
            try await offlineStore.clearAnalyticsQueue(appId: options.appId, userId: user)
        } catch {
            logger.warn("[wipe] the user's stored analytics events were not removed:", error.localizedDescription)
        }
    }

    /// Delete everything the signed-in `user` stored on this device while
    /// their session goes on, for a wiping `revokeOfflineGrant`: every db3
    /// copy, subscribed or local-only ones too, then what `wipeLocalData(of:)`
    /// deletes. A db3 taken up again meanwhile is kept. Answers `false` when
    /// another user signed in while it ran.
    private func wipeSession(of user: String) async -> Bool {
        // Right after a change of user the storage is the previous user's
        // until it is rebound.
        await userScopeRebindsSettled()
        let identity = _db3Lifecycle.currentIdentity
        let ended: @Sendable () -> Bool = { [weak self] in
            guard let self else { return true }
            return self._db3Lifecycle.currentIdentity != identity || self.recordLogUser() != user
        }
        guard await _db3Lifecycle.wipeStored(of: user), !ended() else { return false }
        guard await documentManager.evictAllLocalData(keeping: [], keepingOpenDb3s: true, of: user, sessionEnded: ended),
              !ended() else { return false }
        await clearSharedCaches()
        await clearStoredAnalytics(of: user)
        await purgeLegacyLargeDocumentTables()
        if ended() { return false }
        for documentId in lock.withLock({ Array(formatRefusedDocuments.keys) }) {
            clearFormatRefusal(documentId, reason: "evicted (all)")
        }
        return true
    }

    // MARK: - OAuth

    /// Start an OAuth flow. Returns the authorization URL to open in a browser.
    ///
    /// This is the raw building block for apps that drive their own auth UI.
    /// For the one-call native experience (system browser sheet + callback +
    /// code exchange), use `signInWithGoogle(presentationAnchor:)` instead
    /// (see GoogleSignIn.swift).
    ///
    /// - Parameters:
    ///   - redirectUri: The OAuth redirect URI (must be allow-listed for the app).
    ///   - continueUrl: Optional URL threaded through the state bag to return to
    ///     after the flow completes.
    ///   - waitlist: Optional waitlist enrollment carried through the state bag.
    ///     Mirrors JS `startOAuthFlow(continueUrl, { waitlist })` — the callback
    ///     enrolls the user in the app's waitlist.
    ///   - inviteToken: Optional invite token threaded through the state bag.
    ///     Mirrors JS `startOAuthFlow(continueUrl, { inviteToken })` — the
    ///     callback accepts the named invitation server-side and resolves
    ///     deferred grants to the new user even when the OAuth email differs
    ///     from the invited email.
    /// - Stability: production
    public func startOAuthFlow(
        redirectUri: String,
        continueUrl: String? = nil,
        waitlist: OAuthWaitlist? = nil,
        inviteToken: String? = nil
    ) async throws -> URL {
        try await authController.startOAuthFlow(
            redirectUri: redirectUri,
            continueUrl: continueUrl,
            waitlist: waitlist,
            inviteToken: inviteToken
        )
    }

    /// Handle the OAuth callback after the user authorizes. Exchanges the code
    /// for a token and applies it (emitting `.authSuccess` / `.authState`).
    ///
    /// Mirrors JS `handleOAuthCallback` sequencing (src/client/JsBaoClient.ts):
    /// after the exchange, the WebSocket is connected if it isn't already open.
    /// That decision is no longer made here — it belongs to
    /// `handleTokenApplied`, which applies the same sequencing to EVERY sign-in
    /// flow rather than to the two OAuth callbacks alone. This still awaits it,
    /// so the call returns with the connection attempt finished, as before.
    /// An open socket is re-authenticated instead of rebuilt: the same
    /// user's new token goes out in band, and only a switch to a different user
    /// rebuilds the connection, so signing in again as yourself does not
    /// re-sync every open document.
    ///
    /// Returns the typed server response (`{token, isNewUser}`) so callers
    /// can read `isNewUser`.
    /// - Stability: production
    @discardableResult
    public func handleOAuthCallback(code: String, state: String) async throws -> OAuthCallbackResult {
        let result = try await authController.handleOAuthCallback(code: code, state: state)
        await awaitPendingTokenConnect()
        return result
    }

    // MARK: - Sign in with Apple

    /// Exchange a native Sign in with Apple credential for a session token
    /// (`POST /auth/apple/callback`) and apply it (cause `"apple"`, emitting
    /// `.authSuccess` / `.authState`), then connect or re-authenticate the
    /// WebSocket through `handleTokenApplied` — the same post-exchange
    /// sequencing as `handleOAuthCallback`.
    ///
    /// Internal: the public entry point is the one-call
    /// `signInWithApple(presentationAnchor:)` (AppleSignIn.swift); unlike
    /// Google's raw OAuth building blocks there is no JS-client counterpart
    /// to mirror, so the wire method stays internal.
    @discardableResult
    func handleAppleCallback(
        identityToken: String,
        rawNonce: String,
        user: String,
        email: String? = nil,
        firstName: String? = nil,
        lastName: String? = nil,
        inviteToken: String? = nil
    ) async throws -> OAuthCallbackResult {
        let result = try await authController.handleAppleCallback(
            identityToken: identityToken,
            rawNonce: rawNonce,
            user: user,
            email: email,
            firstName: firstName,
            lastName: lastName,
            inviteToken: inviteToken
        )
        await awaitPendingTokenConnect()
        return result
    }

    // MARK: - Magic Link

    /// Verify a magic link token received from the email callback.
    ///
    /// `inviteToken` mirrors JS `magicLinkVerify(token, { inviteToken })`:
    /// when present, the named invitation is accepted server-side
    /// during verify and deferred grants resolve to the signing-in user, even
    /// when the magic-link email differs from the invited email.
    /// - Stability: production
    public func magicLinkVerify(
        token: String,
        inviteToken: String? = nil
    ) async throws -> MagicLinkVerifyResult {
        try await authController.magicLinkVerify(token: token, inviteToken: inviteToken)
    }

    // MARK: - OTP

    /// Verify a one-time password code.
    ///
    /// `inviteToken` mirrors JS `otpVerify(email, code, { inviteToken })`:
    /// when present, the named invitation is accepted
    /// server-side during verify and deferred grants resolve to the
    /// signing-in user, even when the signup email differs from the
    /// invited email.
    /// - Stability: production
    public func otpVerify(
        email: String,
        code: String,
        inviteToken: String? = nil
    ) async throws -> OtpVerifyResult {
        try await authController.otpVerify(email: email, code: code, inviteToken: inviteToken)
    }

    // MARK: - Token Management

    /// Update the auth token externally (e.g. after a custom auth flow).
    /// - Stability: production
    public func updateToken(_ token: String?, cause: String? = nil) {
        authController.updateToken(token, cause: cause)
    }

    /// The decoded claims of the current JWT, or `nil` when there is no
    /// token (or it cannot be decoded).
    public var jwtPayload: [String: JSONValue]? {
        guard let claims = authController.getJwtPayload() else { return nil }
        // The claims come straight out of `JSONSerialization` on the token's
        // payload segment, so every value is already JSON-representable and
        // the lowering cannot fail in practice. `try?` keeps the property
        // non-throwing rather than promising something the type can't.
        return try? JSONValue.typedRow(from: claims, subject: "JWT payload")
    }

    // MARK: - Network Mode

    /// Reporting-only connectivity check. In `.auto` mode this now reflects
    /// real socket connectivity (`true` only when the transport is connected),
    /// matching the JS client's `isOnline()`; explicit `.online`/`.offline`
    /// stay unconditionally `true`/`false`. This does NOT gate networking —
    /// reconnect/sync/request gating goes through the internal
    /// `networkingAllowed()` (mode-based), so a reporting change here never
    /// suppresses the reconnect loop.
    /// - Stability: production
    public func isOnline() -> Bool {
        networkStatus.isOnline
    }

    /// Internal networking gate — "may networking be attempted right now?".
    /// Mode-based so an unexpected socket close in `.auto` (reachable still
    /// `true`) keeps returning `true` and the reconnect loop survives. With
    /// monitoring off `reachable` stays `true`, so this equals the old
    /// `mode != .offline` and no gating behavior changes.
    internal func networkingAllowed() -> Bool {
        lock.withLock { (networkModeStorage == .online) || (networkModeStorage == .auto && reachable) }
    }

    /// The error an HTTP call throws instead of going out when networking is
    /// not allowed — the app pinned `.offline`, or the network is unreachable
    /// in `.auto`. `nil` while networking is allowed. Mirrors the JS client's
    /// `offlineRequestError`, message and `details` included.
    internal func offlineRequestError(method: HTTPMethod, path: String) -> JsBaoError? {
        guard !networkingAllowed() else { return nil }
        let (mode, reachable) = lock.withLock { (networkModeStorage, self.reachable) }
        return JsBaoError(
            code: .offline,
            message: "Client is offline (networkMode=\(mode.rawValue)\(reachable ? "" : ", no network reachable"))",
            details: ["method": .string(method.rawValue), "path": .string(path)]
        )
    }

    /// The single reporting formula shared by `networkStatus.isOnline`
    /// and the emitted `NetworkModeEvent.isOnline`, so the two always agree
    /// (JS-identical blend of mode + transport).
    internal func reportedOnline(mode: NetworkMode, transport: ConnectionStatus) -> Bool {
        (mode == .online) || (mode == .auto && transport == .connected)
    }

    /// Snapshot the reported-online value from the current mode + live
    /// transport. Reads the client `lock` and the WS manager's own lock
    /// separately (never nested) — snapshot-only, so a value emitted here may
    /// briefly precede an async transport change.
    private func computeReportedOnline() -> Bool {
        let mode = lock.withLock { networkModeStorage }
        return reportedOnline(mode: mode, transport: wsManager.connectionStatus)
    }

    // MARK: - Events

    /// Observe every occurrence of one event as an async sequence.
    ///
    /// The payload type names the event, so there is no separate event argument
    /// to get wrong:
    ///
    /// ```swift
    /// .task {
    ///     for await status in client.stream(for: StatusChangedEvent.self) {
    ///         isConnected = status.status == .connected
    ///     }
    /// }
    /// ```
    ///
    /// **Isolation is the consuming task's own.** An `AsyncStream`'s elements are
    /// always delivered where they are awaited, so inside a SwiftUI `.task` the
    /// loop body already runs on the main actor with no hop. For a callback that
    /// cannot hold a `for await` loop, use ``observeOnMainActor(_:handler:)``.
    ///
    /// **Ordering** is per-stream FIFO: one stream sees its own event in emit
    /// order. Two streams give no order *relative to each other* — if you need
    /// one event ordered against another, await them in a single task or use one
    /// `observeOnMainActor` callback per event.
    ///
    /// **Lifetime.** The subscription lives as long as the stream does, which is
    /// `AsyncStream`'s own rule: it ends once both the stream value and every
    /// iterator taken from it are released. In the normal form —
    /// `for await event in client.stream(for: …)` — the stream value is a
    /// temporary the loop owns, so ending the loop, cancelling the enclosing
    /// task, or leaving the scope all unsubscribe.
    ///
    /// Storing the stream in a variable changes that, exactly as it does for a
    /// plain `AsyncStream`: with `let events = client.stream(for: …)`, breaking
    /// out of `for await … in events` leaves `events` holding the subscription,
    /// and events keep filling its buffer until that variable is released. If you
    /// need to hold a stream and stop early, cancel the task doing the iterating
    /// and release the variable. Under the default `.unbounded` policy a stream
    /// left in this state logs a debug warning naming the event once it passes
    /// 1,000 undrained elements.
    ///
    /// The stream finishes when the client is deinitialized, so a `for await`
    /// loop exits rather than hanging.
    ///
    /// A one-shot event that already fired is not redelivered — a stream opened
    /// after `documentLoaded` waits for the next document. Pair the stream with
    /// the matching getter (or `replayingLatest:` below) when the current value
    /// matters.
    ///
    /// - Parameters:
    ///   - type: The payload type to observe.
    ///   - buffering: What to do with elements a slow consumer has not drained.
    ///     The default `.unbounded` never drops an event, which is what
    ///     connection and document-lifecycle events need. Pass
    ///     `.bufferingNewest(1)` for the high-frequency events where only the
    ///     latest value matters — `AwarenessEvent`, `BlobUploadProgressEvent`,
    ///     `SyncPerfEvent`, `DocumentSyncStateChangedEvent`. Under `.unbounded` a
    ///     consumer that stops draining grows the buffer; the client logs a
    ///     debug warning naming the event once a stream passes 1,000 undrained
    ///     elements.
    ///   - replayingLatest: Deliver the event's most recent value immediately, if
    ///     one is retained. Off by default. Retained only for the client-global
    ///     state-like events whose payload type reports
    ///     ``JsBaoEventPayload/isReplayable`` — `StatusChangedEvent`,
    ///     `NetworkModeEvent`, `AuthStateEvent`. Because a `.task` starts after
    ///     the view appears, a status stream without replay commonly misses the
    ///     connection that already happened. Asking for replay on any other
    ///     event is harmless — there is simply nothing retained to deliver.
    /// - Stability: production
    public func stream<E: JsBaoEventPayload>(
        for type: E.Type,
        buffering: AsyncStream<E>.Continuation.BufferingPolicy = .unbounded,
        replayingLatest: Bool = false
    ) -> AsyncStream<E> {
        eventEmitter.makeStream(
            for: type,
            buffering: buffering,
            replayingLatest: replayingLatest
        )
    }

    /// Observe one event with a handler that runs on the main actor.
    ///
    /// For callers that cannot hold a `for await` loop — an `ObservableObject`
    /// that wires its subscriptions in `init`, for example. The handler's
    /// isolation is in the name: it always runs on the main actor, so no
    /// `Task { @MainActor in … }` wrapper is needed at the call site.
    ///
    /// ```swift
    /// statusSubscription = client.observeOnMainActor(StatusChangedEvent.self) { [weak self] event in
    ///     self?.isConnected = event.status == .connected
    /// }
    /// ```
    ///
    /// Hold the returned ``EventSubscription`` for as long as you want the
    /// handler live — dropping it cancels the subscription. Delivery is one hop
    /// onto the main actor per event, so events observed this way are not ordered
    /// against events observed through ``stream(for:buffering:replayingLatest:)``.
    /// Use `stream(for:)` for anything off the main actor.
    ///
    /// **Ordering.** Two `observeOnMainActor` handlers on the *same* client —
    /// including handlers for different event types — run in emit order. The hop
    /// is enqueued synchronously inside the emit, onto the main queue, which
    /// delivers in enqueue order.
    ///
    /// **Cancellation.** `cancel()` (or dropping the subscription) called *on the
    /// main actor* is immediate: no handler runs after it returns, including for
    /// an event that was already emitted and is waiting for its hop. Cancelling
    /// from another thread also stops any hop that has not started running yet;
    /// the only call it cannot stop is one already executing on the main actor.
    ///
    /// The result is deliberately not `@discardableResult`: dropping it cancels
    /// the subscription immediately, so the unused-result warning is the only
    /// mechanical protection against a handler that silently never fires.
    ///
    /// **Timing.** The handler runs one hop after the emit, so a `Date()` taken
    /// inside it includes that hop. When the timestamp has to be the emit's own,
    /// use ``observeOnMainActor(_:withDelivery:)`` and read
    /// ``EventDelivery/emittedAt``.
    /// - Stability: production
    public func observeOnMainActor<E: JsBaoEventPayload>(
        _ type: E.Type,
        handler: @escaping @Sendable @MainActor (E) -> Void
    ) -> EventSubscription {
        // Wraps the metadata form and discards the metadata, so isolation,
        // ordering and cancellation cannot drift apart between the two.
        observeOnMainActor(type, withDelivery: { event, _ in handler(event) })
    }

    /// Observe one event on the main actor, with the emit's delivery metadata.
    ///
    /// Same subscription as ``observeOnMainActor(_:handler:)`` — same main-actor
    /// isolation, same emit ordering, same cancellation — with an
    /// ``EventDelivery`` describing *when the client emitted* rather than when
    /// the handler got to run:
    ///
    /// ```swift
    /// subscription = client.observeOnMainActor(DocumentLoadedEvent.self, withDelivery: { event, delivery in
    ///     rows.append(Row(at: delivery.emittedAt, order: delivery.sequence, id: event.documentId))
    /// })
    /// ```
    ///
    /// Delivery is one hop onto the main actor, so a handler that stamps its own
    /// `Date()` measures that hop as well as the client's work. Anything
    /// building a timeline — a debug inspector, a latency report — should take
    /// its timestamp from ``EventDelivery/emittedAt`` and sort on
    /// ``EventDelivery/sequence``. Comparing the two is itself useful: the gap
    /// is the cost of the hop, which is largest exactly when the main thread is
    /// the thing being investigated.
    ///
    /// A distinct argument label rather than an overload of the same name:
    /// two same-arity `observeOnMainActor` overloads would make a call site
    /// whose closure takes anonymous parameters ambiguous.
    ///
    /// As with the no-metadata form, the result is deliberately not
    /// `@discardableResult` — dropping it cancels the subscription.
    /// - Stability: production
    public func observeOnMainActor<E: JsBaoEventPayload>(
        _ type: E.Type,
        withDelivery handler: @escaping @Sendable @MainActor (E, EventDelivery) -> Void
    ) -> EventSubscription {
        // The gate is what makes cancellation reach a hop that is already
        // enqueued: cancelling only removes the emitter callback, so without it
        // a handler could still mutate its owner's UI after that owner cancelled
        // or re-keyed the subscription.
        let gate = MainActorDeliveryGate()
        let inner = eventEmitter.subscribe(type) { event, delivery in
            // `DispatchQueue.main.async`, not `Task { @MainActor in … }`. The
            // main queue is FIFO, so hops enqueued from inside successive emits
            // run in emit order. Separate unstructured `Task`s only get serial
            // *execution* on the main actor — the runtime does not promise FIFO
            // *scheduling* of independent tasks, and two enqueued at different
            // priorities can run out of emit order.
            DispatchQueue.main.async {
                guard !gate.isCancelled else { return }
                MainActor.assumeIsolated { handler(event, delivery) }
            }
        }
        // Captured strongly: `inner` is the only reference to the emitter-side
        // subscription, and `EventSubscription.deinit` cancels.
        return EventSubscription {
            gate.cancel()
            inner.cancel()
        }
    }

    /// Wait for the next occurrence of one event.
    ///
    /// ```swift
    /// let loaded = try await client.nextEvent(DocumentLoadedEvent.self) { $0.documentId == docId }
    /// ```
    ///
    /// - Parameters:
    ///   - type: The payload type to wait for.
    ///   - timeout: Seconds to wait before throwing.
    ///   - predicate: Optional filter; the first event it accepts is returned.
    ///     Events it rejects are ignored and the wait continues.
    /// - Returns: The first matching event.
    /// - Throws: `JsBaoError` with code `.unavailable` if `timeout` elapses
    ///   first. An event that already fired is not redelivered, so start the
    ///   wait before triggering the work you are waiting on.
    /// - Stability: production
    public func nextEvent<E: JsBaoEventPayload>(
        _ type: E.Type,
        timeout: TimeInterval = 10,
        where predicate: (@Sendable (E) -> Bool)? = nil
    ) async throws -> E {
        try await eventEmitter.waitForNextEvent(
            type,
            timeout: timeout,
            predicate: predicate
        )
    }

    // MARK: - Network

    /// The current network mode. Setting it is equivalent to calling
    /// ``setNetworkMode(_:options:)`` with default options.
    public var networkMode: NetworkMode {
        get { lock.withLock { networkModeStorage } }
        set { setNetworkMode(newValue) }
    }

    /// Detailed network status — mode, transport, reachability and the
    /// reason for the last transition.
    public var networkStatus: NetworkStatus {
        // Reads the STORAGE, not the `networkMode` property: that property's
        // getter takes `lock` itself, and `lock` is a non-recursive `NSLock`,
        // so going through it here would deadlock. Before #2367 renamed it,
        // `networkMode` *was* the storage and this read was direct.
        let (mode, lastOnline, reason) = lock.withLock {
            (networkModeStorage, lastOnlineAt, lastReason)
        }
        let transport = wsManager.connectionStatus
        return NetworkStatus(
            mode: mode,
            transport: transport,
            isOnline: reportedOnline(mode: mode, transport: transport),
            lastOnlineAt: lastOnline,
            reason: reason
        )
    }

    /// Switch to online mode.
    ///
    /// Awaited form of the `setNetworkMode(.online)` auth handoff —
    /// exactly like JS, where `goOnline()` is just
    /// `setNetworkMode("online")`. Use this when the caller wants to
    /// observe the full handoff (refresh attempt → connect, or
    /// `.authOnlineRequired` + offline revert) before continuing.
    /// - Stability: production
    public func goOnline() async {
        applyNetworkMode(.online, options: SetNetworkModeOptions())
        await runOnlineAuthHandoff(cause: OnlineHandoffCause.explicitOnline)
    }

    /// Switch to offline mode
    /// - Stability: production
    public func goOffline() async {
        setNetworkMode(.offline)
        await disconnect(reason: .offline)
    }

    /// Set network mode. The optional `reason` is included in the
    /// emitted `networkMode` event so subscribers can distinguish
    /// user-initiated from system-initiated mode changes. Matches
    /// js-bao's `setNetworkMode(mode, opts)` shape.
    ///
    /// Setting `.online` kicks the same auth handoff JS's
    /// `setNetworkMode("online")` runs: the mode flips
    /// to `.online` first (emitting `networkMode`, same as JS), then —
    /// asynchronously, since this method is synchronous — if there is
    /// no valid token a refresh is attempted before connecting. When
    /// re-authentication fails, `.authOnlineRequired` fires (JS
    /// `auth:onlineAuthRequired`, payload `{}`) and the mode reverts to
    /// `.offline` (emitting a second `networkMode`), never connecting
    /// without a token. `goOnline()` runs the identical handoff,
    /// awaited.
    /// - Stability: production
    public func setNetworkMode(
        _ mode: NetworkMode,
        options: SetNetworkModeOptions = SetNetworkModeOptions()
    ) {
        lock.withLock { modeBeforeUnlock = nil }
        applyNetworkMode(mode, options: options)
        if mode == .online {
            Task { [weak self] in
                await self?.runOnlineAuthHandoff(
                    cause: OnlineHandoffCause.explicitOnline
                )
            }
        }
    }

    /// Flip the stored mode and emit `networkMode` — the synchronous
    /// core shared by `setNetworkMode` and `goOnline` (which must not
    /// double-kick the online auth handoff).
    private func applyNetworkMode(
        _ mode: NetworkMode,
        options: SetNetworkModeOptions = SetNetworkModeOptions()
    ) {
        let reason = options.reason ?? "user_set"
        let enteredAuto: Bool = lock.withLock {
            let wasAuto = networkModeStorage == .auto
            networkModeStorage = mode
            lastReason = reason
            return mode == .auto && !wasAuto
        }
        authController.setNetworkMode(mode)
        // The socket may have stayed open while networking was not allowed:
        // record-log entries queued meanwhile leave once it is allowed again.
        if mode != .offline {
            recordLogKick()
            // No socket-open event follows on a socket that stayed open: an
            // index list owed by a read that failed meanwhile is read again (#5101).
            db3IndexRefresher?.socketOpened()
            // A model upload kept while offline goes out, and wants heard meanwhile are met (#5230).
            runDb3VectorModels()
        }
        _db3Lifecycle.connectionChanged()
        // Session uploads wait for networking: arm the queue for them again.
        let blobManager = self.blobManager
        Task { await blobManager.networkingChanged() }
        eventEmitter.emit(NetworkModeEvent(
            mode: mode,
            isOnline: computeReportedOnline(),
            reason: reason
        ))
        // Transitioning INTO `.auto` must reconcile the socket to the current
        // reachability bit: `applyReachability` only reacts to reachability
        // *changes*, so a pin→`.auto` switch would otherwise leave the socket
        // out of step with a bit that changed while pinned.
        if enteredAuto {
            reconcileAutoSocket()
        }
    }

    /// Drive the socket to match the current `reachable` bit right after the
    /// client enters `.auto`. Without this, an offline client that became
    /// reachable while pinned never reconnects (no fresh monitor event follows
    /// the mode switch), and a connected client that became unreachable while
    /// pinned is never paused.
    ///
    /// This is mode→socket reconciliation only — it NEVER writes `networkMode`
    /// (the monitor never mutates mode, Fork A). It mirrors `applyReachability`'s
    /// decide-under-lock / act-outside discipline and reuses the SAME restore
    /// (`runOnlineAuthHandoff`) and pause (`pauseSocketForReachabilityLoss`) paths the
    /// monitor uses, so both routes stay consistent.
    private func reconcileAutoSocket() {
        enum Action { case restore, pause }
        let action: Action? = lock.withLock {
            if isDestroyed { return nil }
            guard networkModeStorage == .auto else { return nil }
            return reachable ? .restore : .pause
        }
        guard let action else { return }
        switch action {
        case .restore:
            // Token refresh → connect, via the desired-connection path (see
            // `runOnlineAuthHandoffImpl`). In `.auto` its failure branch pauses
            // without mutating mode (Fork A).
            Task { [weak self] in
                await self?.runOnlineAuthHandoff(
                    cause: OnlineHandoffCause.reachabilityRestore
                )
            }
        case .pause:
            // Stop the reconnect loop + close the socket, matching the monitor's
            // `.pause` branch.
            Task { [weak self] in await self?.pauseSocketForReachabilityLoss() }
        }
    }

    /// The deferred pause action shared by `applyReachability` and
    /// `reconcileAutoSocket` — the body of the unstructured `Task` both queue.
    ///
    /// Revalidates before acting. Both callers decide under `lock` and
    /// act outside it, so by the time this task is scheduled the client may
    /// have transitioned again: the app pinned `.online`, or reachability came
    /// back and the restore handoff already reconnected. Pausing on that stale
    /// decision would close the socket and leave `shouldConnect == false` after
    /// the NEWER transition, stranding the client offline with reconnect
    /// disabled. The guard is `networkingAllowed()` — the exact mirror of the
    /// restore path's `guard networkingAllowed() else { return }` — so the
    /// latest state wins on both sides: pause only while networking is still
    /// disallowed (`.offline`, or `.auto` and still unreachable).
    internal func pauseSocketForReachabilityLoss() async {
        guard !networkingAllowed() else { return }
        await turnConnectionOff(.offline)
    }

    // MARK: - Connectivity monitoring (#1987, Phase 2)

    /// Wire the injected/real monitor to `handleReachabilityChange`. Called
    /// from `setupStorage` only when `autoNetwork` is true.
    private func startConnectivityMonitor() {
        connectivityMonitor?.start { [weak self] reachable in
            self?.handleReachabilityChange(reachable)
        }
    }

    /// Debounce a raw reachability callback (which may arrive on any queue)
    /// before applying it. Each transition replaces the pending work item, so
    /// flapping within the window coalesces to a single reaction. Intervals
    /// mirror the JS listeners: 100 ms for a loss, 300 ms for a restore.
    ///
    /// The FIRST snapshot skips the debounce entirely. `NWPathMonitor` emits
    /// the current path almost immediately after `start(queue:)`, and the
    /// startup gate (`awaitInitialReachability`) blocks the first connect
    /// attempt until that snapshot is applied — so debouncing it would cost
    /// every cold start on a working network the full 300 ms restore window
    /// for nothing. The debounce exists to coalesce flapping, and the first
    /// snapshot has no predecessor to flap against. It still runs through
    /// `applyReachability` before latching, so the gate reads the real path
    /// state rather than the `reachable = true` default.
    private func handleReachabilityChange(_ reachable: Bool) {
        let isFirst: Bool = lock.withLock {
            if isDestroyed { return false }
            if initialReachabilityClaimed { return false }
            initialReachabilityClaimed = true
            return true
        }
        if isFirst {
            applyReachability(
                reachable,
                reason: reachable ? ConnectivityReason.restored : ConnectivityReason.lost
            )
            signalInitialReachability()
            return
        }

        let delayMs = reachable ? 300 : 100
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.applyReachability(
                reachable,
                reason: reachable ? ConnectivityReason.restored : ConnectivityReason.lost
            )
            self.signalInitialReachability()
        }
        let scheduled: DispatchWorkItem? = lock.withLock {
            if isDestroyed { return nil }
            reachabilityDebounce?.cancel()
            reachabilityDebounce = work
            return work
        }
        guard let scheduled else { return }
        reachabilityQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: scheduled)
    }

    /// Apply a settled reachability value. Decides under `lock`, acts outside
    /// it (the #1910 discipline). `networkMode` is NEVER written here — the
    /// socket is driven only in `.auto`; explicit `.online`/`.offline` record
    /// the bit but stay user-pinned.
    internal func applyReachability(_ reachable: Bool, reason: String) {
        enum Action { case noop, pause, restore }
        var unpin: NetworkMode?
        let decision: (action: Action, mode: NetworkMode)? = lock.withLock {
            if isDestroyed { return nil }
            if self.reachable == reachable { return nil } // dedup
            self.reachable = reachable
            self.lastReason = reason
            // The `.offline` an explicit `unlockOffline()` set lasts only
            // until the network is back: the mode it replaced is put back.
            if reachable, networkModeStorage == .offline, let before = modeBeforeUnlock {
                modeBeforeUnlock = nil
                unpin = before
                return nil
            }
            let act: Action = (networkModeStorage == .auto)
                ? (reachable ? .restore : .pause)
                : .noop
            return (act, networkModeStorage)
        }
        if let unpin {
            // Entering `.auto` reconciles the socket to the reachability bit
            // (refresh, then connect); an `.online` mode runs the handoff.
            applyNetworkMode(unpin, options: SetNetworkModeOptions(reason: reason))
            if unpin == .online {
                Task { [weak self] in
                    await self?.runOnlineAuthHandoff(cause: OnlineHandoffCause.reachabilityRestore)
                }
            }
            return
        }
        guard let decision else { return }
        let blobManager = self.blobManager
        Task { await blobManager.networkingChanged() }

        // Reporting/observability event — mode UNCHANGED, isOnline recomputed
        // (reads the WS manager outside the client lock).
        eventEmitter.emit(NetworkModeEvent(
            mode: decision.mode,
            isOnline: computeReportedOnline(),
            reason: reason
        ))

        switch decision.action {
        case .noop:
            break
        case .pause:
            // Stop the reconnect loop + close the socket. `networkingAllowed()`
            // is now false (reachable false in `.auto`), so the reconnect
            // delegate also returns false.
            Task { [weak self] in await self?.pauseSocketForReachabilityLoss() }
        case .restore:
            // Reuse the online-auth handoff (token refresh → connect). In
            // `.auto` its failure branch pauses without mutating mode (Fork A).
            Task { [weak self] in
                await self?.runOnlineAuthHandoff(
                    cause: OnlineHandoffCause.reachabilityRestore
                )
            }
        }
    }

    /// Latch the first-snapshot flag so the startup gate stops awaiting.
    private func signalInitialReachability() {
        lock.withLock { initialReachabilityReceived = true }
    }

    /// Test seam: whether the startup gate's first-snapshot latch is set. Lets
    /// a test assert the first snapshot is applied without waiting out a
    /// debounce interval.
    internal var initialReachabilityLatched: Bool {
        lock.withLock { initialReachabilityReceived }
    }

    /// Await the monitor's first applied reachability snapshot (or a timeout),
    /// so a down path at startup means no auto-connect. Polls rather than
    /// parking a continuation to avoid a leaked continuation if the monitor
    /// never fires.
    private func awaitInitialReachability(timeoutMs: Int) async {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while true {
            let received = lock.withLock { initialReachabilityReceived }
            if received || Date() >= deadline { return }
            try? await Task.sleep(nanoseconds: 20_000_000) // 20 ms
        }
    }

    /// In-flight online-auth handoff, for coalescing. Concurrent
    /// `.online` entries (two quick `setNetworkMode(.online)` calls, or
    /// `setNetworkMode(.online)` racing `goOnline()`) await the same
    /// task instead of running two handoffs — the refresh is already
    /// single-flight in `AuthController` and `connect()` tolerates
    /// concurrent entry, but a doubled *failed* handoff would emit
    /// `.authOnlineRequired` twice. JS can't race here (its handoff
    /// runs inline in `setNetworkMode`).
    private var pendingOnlineHandoff: Task<Void, Never>?

    /// The refresh cause the online-auth handoff carries. One handoff serves
    /// two entry points here; JS has a method per entry point and gives each
    /// its own cause, and since #2723 the cause is what a rejected refresh
    /// reports to the app as the `authFailed` reason — so the two must not be
    /// collapsed into one string.
    internal enum OnlineHandoffCause {
        /// `goOnline()` / `setNetworkMode(.online)` — the user pinning online.
        /// JS: `setNetworkMode("online")`.
        static let explicitOnline = "networkMode:online"
        /// Reachability returning, or re-entering `.auto` while reachable —
        /// nobody asked, the network came back. JS: `runReachabilityRestore`.
        static let reachabilityRestore = "auto-network:online"
    }

    /// The `setNetworkMode("online")` auth handoff,
    /// mirroring JS: with no token, attempt a refresh before connecting;
    /// on failure emit `.authOnlineRequired`, revert to offline
    /// (`networkMode` fires again with reason "onlineAuthRequired"),
    /// and disconnect — never connect without a token. With a usable
    /// token, just connect.
    ///
    /// `cause` names the entry point for the refresh (`OnlineHandoffCause`). A
    /// caller that coalesces onto an in-flight handoff adopts that handoff's
    /// cause, which is the same thing that happens in `AuthController`'s
    /// refresh coalescing.
    internal func runOnlineAuthHandoff(cause: String) async {
        // Single-flight: check the in-flight handoff and register a new one in
        // ONE lock hold (matching AuthController's refresh coalescing), then
        // await outside the lock. Only the caller that started the task clears
        // `pendingOnlineHandoff` — a coalesced caller just awaits and returns,
        // exactly as the raw-lock version did.
        enum HandoffStart {
            case existing(Task<Void, Never>)
            case started(Task<Void, Never>)
        }
        let start: HandoffStart = lock.withLock {
            if let inFlight = pendingOnlineHandoff {
                return .existing(inFlight)
            }
            let task = Task<Void, Never> { [weak self] in
                await self?.runOnlineAuthHandoffImpl(cause: cause)
            }
            pendingOnlineHandoff = task
            return .started(task)
        }

        switch start {
        case .existing(let inFlight):
            await inFlight.value
        case .started(let task):
            await task.value
            lock.withLock { pendingOnlineHandoff = nil }
        }
    }

    private func runOnlineAuthHandoffImpl(cause: String) async {
        // The mode may have been flipped away (e.g. an immediate
        // `setNetworkMode(.offline)`) before this fire-and-forget task
        // ran — JS runs the handoff inline so it can't race like this.
        // The guard is `networkingAllowed()` (mode-based) rather than
        // `mode == .online` so the same handoff also serves the Phase 2
        // reachability-restore path (`.auto` + reachable), not only explicit
        // `.online`.
        guard networkingAllowed() else { return }
        if authController.getToken() == nil {
            let outcome = await authController.refreshAccessToken(cause: cause)
            if outcome != .success {
                eventEmitter.emit(AuthOnlineRequiredEvent())
                // Fork A = A — mode-at-decision-point (not a coalescing-unsafe
                // flag): revert to `.offline` ONLY when the current mode is the
                // explicit `.online`. A reachability-driven restore runs in
                // `.auto`, where we pause the socket (`turnConnectionOff(.offline)`)
                // WITHOUT mutating the mode — the monitor never writes mode.
                if networkMode == .online {
                    applyNetworkMode(
                        .offline,
                        options: SetNetworkModeOptions(reason: "onlineAuthRequired")
                    )
                    await disconnect(reason: .offline)
                } else {
                    await turnConnectionOff(.offline)
                }
                return
            }
        }
        // Re-check right before connecting: the `await` above is a suspension
        // point, so a `goOffline()` could have landed while we were refreshing.
        //
        // Connect through the desired-connection path (`setShouldConnect(true)`)
        // rather than `connect()` directly. `connect()` only sets
        // `shouldConnect = true` on the path where it actually starts a new
        // socket — on the already-connected early-return it does NOT touch
        // `shouldConnect`. So if a still-in-flight reachability-loss disconnect
        // has left `shouldConnect == false`, a bare `connect()` would early-out
        // and the pending disconnect would then close the socket with reconnect
        // still disabled, stranding an `.auto`+reachable client offline.
        // `setShouldConnect(true)` instead waits for any in-flight disconnect to
        // finish, then sets `shouldConnect = true` under the manager's lock
        // before connecting — so the restore's intent is recorded atomically and
        // serialized after the loss disconnect, and always wins. (JS runs the
        // handoff inline, so it can't hit this window.)
        guard networkingAllowed() else { return }
        await wsManager.setDesiredConnection(shouldConnect: true)

        // Re-drive any documents created while offline. `createDocument` only
        // schedules the background server commit when already online, and
        // nothing else re-triggers it on the online transition — so offline
        // creates would otherwise sit in `pendingCreate` indefinitely. Mirrors
        // js-bao's `autoCommitPendingCreates("online", …)`.
        for documentId in documentManager.listPendingCreates() {
            documentManager.scheduleCommitRetry(documentId: documentId)
        }
    }

    // MARK: - Offline Access

    /// Enable offline access by requesting a grant from the server and storing it securely.
    /// Requires online connectivity.
    ///
    /// The result's `method` names the protection stored. With `enabled`
    /// `false`, nothing was requested or stored and any earlier grant stays.
    /// Throws `.unavailable` and stores nothing when the signed-in user
    /// changes or signs out before the grant is stored.
    /// - Stability: production
    public func enableOfflineAccess(options: EnableOfflineAccessOptions = EnableOfflineAccessOptions()) async throws -> EnableOfflineAccessResult {
        try await authController.enableOfflineAccess(options: options)
    }

    /// Unlock offline access by reading the stored grant.
    /// If biometric-protected, this triggers Face ID / Touch ID.
    ///
    /// On success the grant's user is signed in without a token
    /// (`isAuthenticated()` is true, `authState.offline` is true), their
    /// storage and stored db3s are bound before the call returns, and the
    /// mode is `.offline` until the network is back, when the mode it
    /// replaced is put back and the client refreshes. A PIN-protected grant
    /// is refused (`OfflineAuthFailedEvent` reason `"pin_required"`): unlock
    /// it with `unlockOffline(pinProvider:)`. Also refused: a `pin` grant an
    /// earlier build stored without PIN protection (`"pin_unverified"`),
    /// another user's grant while a token is held (`"user_mismatch"`), and a
    /// biometric unlock that a sign-out or a sign-in overtook during the
    /// prompt (`"interrupted"`).
    /// - Stability: production
    public func unlockOffline() async throws -> Bool {
        try await finishUnlock(authController.unlockOffline(pinProvider: nil))
    }

    /// Unlock offline access, asking `pinProvider` for the user's PIN when
    /// the stored grant is PIN-protected (enabled with `allowPinFallback`).
    /// Any other grant unlocks as `unlockOffline()` unlocks it, without
    /// asking.
    ///
    /// ```swift
    /// let unlocked = try await client.unlockOffline(pinProvider: { await pinPrompt.ask() })
    /// ```
    ///
    /// The provider is asked once, after every check that needs no PIN. A
    /// wrong or empty PIN returns `false` with an `OfflineAuthFailedEvent`
    /// of reason `"pin_incorrect"` and leaves the grant stored, so the app
    /// can ask again. Success is the same as `unlockOffline()`'s, with the
    /// identity's `method` `"pin"`.
    /// - Stability: production
    public func unlockOffline(pinProvider: @escaping @Sendable () async -> String) async throws -> Bool {
        try await finishUnlock(authController.unlockOffline(pinProvider: pinProvider))
    }

    /// After a successful explicit unlock: wait for the user's storage to
    /// bind and pin the mode `.offline`, remembering the mode it replaced.
    private func finishUnlock(_ result: Bool) async -> Bool {
        if result {
            await userScopeRebindsSettled()
            let replaced: NetworkMode? = lock.withLock {
                // A repeated unlock keeps the mode the first one replaced.
                if networkModeStorage == .offline { return modeBeforeUnlock }
                return networkModeStorage
            }
            applyNetworkMode(.offline)
            lock.withLock { modeBeforeUnlock = replaced }
        }
        return result
    }

    /// Put back the mode an explicit `unlockOffline()` pinned `.offline`
    /// over, if that pin is still in force. Entering `.auto` reconciles the
    /// socket; an `.online` mode connects through the applied token.
    private func restoreModeBeforeUnlock(reason: String) {
        let mode: NetworkMode? = lock.withLock {
            guard networkModeStorage == .offline, let before = modeBeforeUnlock else { return nil }
            modeBeforeUnlock = nil
            return before
        }
        guard let mode else { return }
        applyNetworkMode(mode, options: SetNetworkModeOptions(reason: reason))
    }

    /// Whether the signed-in user has an offline grant they can use:
    /// `offlineGrantStatus.available`. `auth.hasOfflineGrantStored()` says
    /// whether any grant is stored on this device.
    /// - Stability: production
    public func isOfflineGrantAvailable() -> Bool {
        authController.isOfflineGrantAvailable()
    }

    /// The status of the offline grant stored for the signed-in user, online
    /// or offline, with no Face ID / Touch ID or PIN prompt: when it expires,
    /// the whole days left and its method. Known once `waitForStorageReady()`
    /// returns. `available` is `false`, and the rest `nil`, when no user is
    /// signed in or their grant is missing or past its expiry.
    public var offlineGrantStatus: OfflineGrantStatus {
        authController.getOfflineGrantStatus()
    }

    /// Renew the offline access grant while online, never with less protection
    /// than the stored grant has, and with its retention unless `options` state
    /// one. A biometric grant stays biometric with no options passed and no
    /// prompt; a PIN grant needs `allowPinFallback` and a `pinProvider`.
    /// Returns `false`, leaving the stored grant as it was, when the
    /// protection cannot be kept, or when the signed-in user or the stored
    /// grant changed meanwhile.
    /// - Stability: production
    public func renewOfflineGrantOnline(options: EnableOfflineAccessOptions = EnableOfflineAccessOptions()) async throws -> Bool {
        try await authController.renewOfflineGrantOnline(options: options)
    }

    /// Revoke the offline access grant stored on this device.
    ///
    /// `wipeLocal` also deletes everything the signed-in user stored here,
    /// their local-only db3s included; subscriptions to their db3s end as
    /// evicted. With nobody signed in (a launch whose session was refused) it
    /// is the data of the grant's owner, and nobody's when no grant is
    /// stored. Someone who signs in while the call runs keeps what they stored.
    ///
    /// - Throws: when the Keychain does not remove the grant; with
    ///   `wipeLocal`, also when another user's grant was stored since the
    ///   call, or, with nobody signed in, when the device does not say whose
    ///   grant it is without a prompt (a biometric grant an earlier version
    ///   stored, a damaged one). Nothing is removed then: call it again,
    ///   without `wipeLocal` to remove a grant that names no owner.
    /// - Stability: production
    public func revokeOfflineGrant(options: RevokeOfflineGrantOptions = RevokeOfflineGrantOptions()) async throws {
        guard options.wipeLocal else { return try await authController.revokeOfflineGrant(options: options) }
        // Whom it is for is fixed now: someone may sign in from here on.
        var target = authController.wipeTarget()
        if !storageReadyLock.withLock({ storageReady }) {
            // The stores a wipe deletes from are bound by then.
            await awaitStorageReady()
            target = authController.afterLaunch(target)
        }
        guard let user = try await authController.revokeOfflineGrantForWipe(target, options: options) else {
            logger.log("[wipe] nobody is signed in and no offline grant was stored: no local data was deleted")
            return
        }
        if recordLogUser() == user, await wipeSession(of: user) { return }
        if recordLogUser() == nil {
            // A session unlocked offline stood on the grant: its db3s are
            // released as at a sign-out.
            let release = beginDb3IdentityRelease()
            forgetDb3Identity()
            await _db3Lifecycle.releaseAll(unbind: true)
            db3IdentityRelease.end(release)
        }
        await wipeLocalData(of: user)
    }

    /// The offline identity, available after `unlockOffline` succeeds.
    public var offlineIdentity: OfflineIdentity? {
        authController.getOfflineIdentity()
    }

    // MARK: - Document Operations

    /// Open a document. On a db3 the open works as before and logs once per
    /// client that `client.db3.subscribe` is the db3 form.
    /// - Stability: production
    @available(*, deprecated, message: "Documents are deprecated: for a db3 use client.db3.subscribe(_:options:). It keeps answering until a later removal project. (api-surface-stability)")
    public func openDocument(
        _ documentId: String,
        options: OpenDocumentOptions = OpenDocumentOptions()
    ) async throws -> YDocument {
        try await openDocument(documentId, options: options, door: .openDocument)
    }

    /// The open, naming the document door it came through: `nil` for the db3
    /// lifecycle's own open, which warns nothing and does not hold the db3
    /// open for a door.
    func openDocument(
        _ documentId: String,
        options: OpenDocumentOptions,
        door: Db3Door?
    ) async throws -> YDocument {
        // An `evictAllLocal` removing the document's copy ends first, and none
        // starts removing it while a door opens it.
        if door != nil { await _db3Lifecycle.beginDoorOpen(documentId) }
        defer { if door != nil { _db3Lifecycle.endDoorOpen(documentId) } }
        // The `[open]` lines are the trace an app follows a waiting open by
        // (#4191): start, the network wait, the handshake's download and apply,
        // and the event that settles it. All `debug`, so they cost nothing
        // until `setLogLevel(.debug)` turns them on.
        let openStartedAt = Date()
        logger.debug(
            "[open] start", documentId, "waitForLoad:", options.waitForLoad,
            "availabilityWait:", options.availabilityWait, "s"
        )

        // #3764 — the platform refused this document on this connection because
        // of the format this client opened it as, and nothing will handshake for
        // it until the mark is cleared by a close or an eviction. Answering the
        // refusal here is the honest answer AND the documented one: an open that
        // proceeded would wait out its availability budget and report a network
        // timeout instead of the disagreement. JS rejects at the same point.
        if let refusal = formatRefusal(documentId) {
            logger.debug("[open] threw", documentId, refusal.code.rawValue, "— refused before the open")
            throw refusal
        }

        // What kind of document is this, and can this client hold it?
        // Deliberately the FIRST thing the open does: the socket's receive
        // limit has to be raised while there is still time, and a large
        // document (format 2), which is no longer served, is refused before a
        // single frame goes out and before anything is opened.
        try await prepareDocumentFormat(documentId)
        // A record-log (format-3) document is resolved the same way, and must
        // be, before any frame: the room answers a Yjs frame for one with
        // DOCUMENT_FORMAT_MISMATCH. A device that never saw the document asks
        // the documents API when it may use the network — and is refused if
        // the answer is 2.
        try await prepareRecordLogFormat(documentId)

        let (doc, origin) = try await documentManager.openDocumentReportingOrigin(
            documentId: documentId,
            options: options
        )

        // Sample "does this doc already hold data?" here — before anything
        // else in this method can write into the ydoc. The sync decision
        // below consumes it.
        //
        // `connectToSharedModels` no longer writes anything: since #2587
        // `_meta_<model>` is written on the save path, matching js-bao's
        // `BaseModel.save`, so registering models before opening leaves the
        // ydoc byte-empty. Keep the sample here anyway — the ordering is the
        // invariant (JS decides `hasLocal` first and connects the local query
        // engine after), and sampling after a connect that regains a write
        // would report a brand-new empty doc as "has local data" and make
        // `.localIfAvailableElseNetwork` return an empty document instead of
        // waiting for server state (#2475).
        // A document the server cannot hold yet (its create has not committed)
        // or will never hold (`localOnly`) counts as locally available even
        // with an empty ydoc: the network has no answer for it, so waiting on
        // one burns the availability budget and — because Swift throws
        // `networkTimeout` where JS resolves with the empty document (#2667,
        // C8) — would make the create → open → write flow fail offline. JS
        // counts its pending creates the same way (`hasLocalCopy`).
        var effectiveHasLocal = documentManager.ydocHasData(documentId)
            || documentManager.isPendingCreate(documentId)
            || documentManager.isLocalOnly(documentId)

        // A document whose metadata claimed a local copy but whose ydoc came up
        // empty is the stale-local-state candidate: if the server then answers
        // its syncStep1 with a bare syncComplete, the local clocks were stale
        // and the local state has to be discarded (#2664, C14).
        noteSuspectedStaleLocalState(documentId)

        // A record-log document is bound before its models connect, so each
        // member reads the document's store. Its Y.Doc stays empty, so whether
        // it holds data locally is the store's answer.
        // The store's view indexes come from the room's list, read without
        // holding the open, by an open that syncs the db3 (a subscription's or
        // a door's); a db3 bound at its create or at start-up reads none. The
        // list is on its way from the bind, and `ready()` waits for it (#5101).
        let readsIndexes = options.enableNetworkSync && !options.deferNetworkSync
            && (documentManager.documentFormat(documentId) ?? recordLogState.resolvedFormat(documentId)) == RecordLogTransport.documentFormat
        if readsIndexes { db3IndexRefresher.opening(documentId) }
        do {
            try await bindRecordLogDocumentIfResolved(documentId)
        } catch {
            if readsIndexes { db3IndexRefresher.openFailed(documentId) }
            throw error
        }
        if isRecordLogDocument(documentId) {
            effectiveHasLocal = effectiveHasLocal || recordLogHasLocalData(documentId)
            if readsIndexes { db3IndexRefresher.opened(documentId) }
        } else if readsIndexes {
            db3IndexRefresher.openFailed(documentId)
        }

        // Mirror the doc into every registered cross-document store so
        // `Model.query()` sees it. Covers `openDocumentByAlias` too (it
        // funnels through here).
        connectToSharedModels(documentId: documentId, doc: doc)

        // Mirror JS `openDocument`'s `requestSyncPerf` option: flag the doc
        // so subsequent syncStep1 messages carry `requestPerf: true` and
        // the server replies with `syncPerf` telemetry frames (#996).
        if options.requestSyncPerf {
            documentManager.setSyncPerfRequested(documentId, true)
        }

        // Decide whether this open has to block on the sync handshake before
        // returning (JS parity — JsBaoClient.ts `canResolveEarly`/
        // `needsNetworkWait`):
        //   .network                                   → always wait
        //   .localIfAvailableElseNetwork + ydoc HAS data → resolve now, sync in background
        //   .localIfAvailableElseNetwork + ydoc EMPTY    → wait for network
        //   .local                                       → never wait
        // The else-network half was previously unimplemented: only
        // `.network` ever waited, so a doc with no local copy (first
        // open on a second device, fresh install) returned an EMPTY
        // YDocument immediately and callers raced the `.sync` event —
        // surfacing as "Story not found" flashes in StoryLens.
        //
        // `effectiveHasLocal` was read at the top of this method, before
        // any write into the ydoc — matching the JS evaluation order
        // (`canResolveEarly` decides `hasLocal` first). It must not be
        // re-read below: `startNetworkSync` is an await suspension, and a
        // fast server `syncComplete` landing in that window would flip
        // the answer to "has data" and skip the wait.
        let needsNetworkWait =
            options.waitForLoad == .network
            || (options.waitForLoad == .localIfAvailableElseNetwork && !effectiveHasLocal)
        logger.debug(
            "[open] opened locally", documentId, "origin:", origin,
            "hasLocal:", effectiveHasLocal, "recordLog:", isRecordLogDocument(documentId),
            "needsNetworkWait:", needsNetworkWait
        )

        // An open that needs the network answers with a typed, catchable
        // error when the network path cannot be satisfied, instead of
        // returning a possibly-empty document the caller cannot tell apart
        // from a genuinely empty one (#2667, parity C8).
        //
        // An open that ends anywhere but the `return` below — a thrown error
        // or a cancellation — drops the half-initialized document first: the
        // document manager registered it before this gate ran, so leaving it
        // behind would make the caller's retry take the already-open fast path
        // and get a document that never finished opening. JS cleans up on the
        // same path (`docManager.removeOpenDoc`).
        //
        // Only for an open this call actually ran. The document manager also
        // hands back documents this call did not open: one that was already
        // open (`.existing`), and one whose open another caller was already
        // running and this call awaited (`.coalesced`). Dropping either would
        // pull a live document out from under the caller using it — cancelling
        // its update observer and removing its sync, permission and
        // persistence state — and the ydoc that caller keeps writing into
        // would then be neither synced nor persisted. The `.coalesced` case's
        // owner runs this same cleanup for the document it created.
        let ownsOpen = origin == .created
        var openCompleted = false
        defer {
            if !openCompleted && ownsOpen {
                logger.warn(
                    "openDocument did not complete; dropping the stale open-document entry for",
                    documentId
                )
                abortOpenedDocument(documentId)
            }
        }

        // The fast-fail checks answer "can this open ever reach the server?",
        // which is only a question for a document this call is opening. A
        // document that is ALREADY open has been through them (or was created
        // locally), and failing a live document's re-open would report an
        // unreachable server for a document the caller is already holding.
        // `.coalesced` is a genuine new open — the checks run for it, only the
        // teardown above does not.
        //
        // The WAIT itself is not skipped here, and never was: an `.existing`
        // document with an empty ydoc still blocks on the network below. That
        // is the whole of #3023 on the JS side, where the already-open path
        // used to return before `waitForAvailability` ran; JS now waits on
        // both paths, and only the fast-fail differs between the two clients.
        if needsNetworkWait && !options.deferNetworkSync && origin != .existing {
            try await checkAvailabilityPreconditions(documentId: documentId, options: options)
        }

        // Start network sync if requested. `deferNetworkSync` opens the
        // document locally without kicking off sync — the caller drives it
        // later via `startNetworkSync(documentId:)`. Mirrors JS `open`'s
        // `deferNetworkSync` short-circuit.
        //
        // The same condition was recorded per document by
        // `DocumentManager.openDocument` (JS `startNetworkModeByDoc`), so
        // later client-driven sync triggers — the post-commit re-sync for a
        // pending create — honor the caller's choice too.
        if options.enableNetworkSync && !options.deferNetworkSync && networkingAllowed() {
            // #3764, D9 — the refusal callback is registered BEFORE anything can
            // put a handshake on the wire. `startNetworkSync` suspends inside
            // `wsManager.send`, and `AwaitingOpenRegistry.fail` notifies only
            // what is already registered and retains nothing — so a refusal
            // answered in that window used to reach nobody, and the caller was
            // told `NETWORK_TIMEOUT` about a room that had answered at once.
            // `EarlyRefusal` holds the answer until the wait below attaches to
            // it, and hands it over immediately when it does.
            let early = EarlyRefusal()
            let earlyToken = awaitingOpens.register(documentId: documentId) { error in
                early.fail(error)
            }
            defer { awaitingOpens.withdraw(earlyToken) }
            if needsNetworkWait {
                try await waitForAvailability(
                    documentId, options: options, early: early, earlyToken: earlyToken,
                    openStartedAt: openStartedAt
                )
            } else {
                await startNetworkSync(documentId: documentId, explicit: true)
                logger.debug(
                    "[open] resolved", documentId,
                    "from local state; sync continues in the background"
                )
            }
        } else {
            logger.debug("[open] resolved", documentId, "without the network")
        }

        openCompleted = true
        if let door, isRecordLogDocument(documentId) {
            warnDb3Door(door, documentId)
            _db3Lifecycle.openedByDoor(documentId)
        }
        return doc
    }

    /// Wait for the server's answer to an open that needs it, bounded by
    /// `availabilityWait` from the moment the open decides to wait.
    ///
    /// Everything the wait settles on is armed BEFORE the handshake goes out:
    /// the `.sync` subscription, the refusal, and the timeout. The handshake
    /// itself — the first `syncStep1`, then the 350ms retry tick — runs off
    /// this wait, so nothing it suspends on (a send that does not return, a
    /// socket being rebuilt) can hold the caller past its budget, and a
    /// `syncComplete` that lands while the send is still in flight settles
    /// the wait instead of being missed. Before #4191 the timeout was armed
    /// only after the first send returned, so an open whose send never did
    /// neither resolved nor threw.
    private func waitForAvailability(
        _ documentId: String,
        options: OpenDocumentOptions,
        early: EarlyRefusal,
        earlyToken: UUID,
        openStartedAt: Date
    ) async throws {
        let budget = options.availabilityWait
        logger.debug(
            "[open] network wait", documentId, "— bounded by", budget, "s from here"
        )
        let elapsedMs = { Int(Date().timeIntervalSince(openStartedAt) * 1000) }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            // One `SubscriptionHolder` owns everything this wait has to
            // settle: the `.sync` subscription, the availability-timeout
            // task, and the resume-once claim. It cannot be a captured
            // `var` — the handler can fire on the WebSocket's thread
            // before `subscribe` has returned here, so reading a plain
            // local would race the assignment. That race is the second
            // `EventSubscription` entry in #1910's ThreadSanitizer
            // baseline.
            let wait = SubscriptionHolder()

            // A refusal the router handles fails this wait directly.
            // `DOCUMENT_FORMAT_UNSUPPORTED` is the platform's last word
            // for the document, so nothing will ever arrive to settle
            // the wait the ordinary way and the caller would be told
            // `NETWORK_TIMEOUT` half a minute later about a server that
            // answered at once.
            // #3764, D9 — attached rather than registered here: the
            // registration happened before the open got this far, so a
            // refusal answered in between is delivered the moment this
            // wait exists.
            early.attach { error in
                if wait.claim() {
                    self.logger.debug(
                        "[open] threw", documentId, error.code.rawValue,
                        "— refused by the room after", elapsedMs(), "ms"
                    )
                    cont.resume(throwing: error)
                }
            }
            wait.set(onSettled: { [weak self] in
                self?.awaitingOpens.withdraw(earlyToken)
            })

            wait.set(self.eventEmitter.subscribe(SyncEvent.self) { event in
                guard event.documentId == documentId, event.synced else { return }
                // A sync that ended in a stale-state reset has not
                // delivered anything yet: the reset is discarding the
                // local state and re-syncing from an empty state
                // vector. Resuming now would hand the caller the empty
                // document the reset exists to repair, so wait for the
                // resync's own sync event (still bounded by the
                // availability timeout below). JS waits on the same
                // condition (#2664, C14).
                if self.isStaleResetInProgress(documentId),
                   !self.documentManager.ydocHasData(documentId) {
                    self.logger.debug(
                        "[open] still waiting", documentId,
                        "— the sync ended in a stale-state reset"
                    )
                    return
                }
                if wait.claim() {
                    self.logger.debug(
                        "[open] resolved by sync event", documentId,
                        "after", elapsedMs(), "ms"
                    )
                    cont.resume()
                }
            })

            // Already synced — a document another open has already brought
            // in, or an answer that landed before the subscription above
            // existed — is answered now rather than by a sync event that has
            // already been emitted. Settled BEFORE the timeout is armed: a
            // zero budget's timer would otherwise race this claim and fail an
            // open that already holds the state it is waiting for. The
            // handshake still goes out, as it did before the wait existed.
            if self.documentManager.isSynced(documentId), wait.claim() {
                self.logger.debug(
                    "[open] resolved", documentId, "— already synced, after",
                    elapsedMs(), "ms"
                )
                cont.resume()
                Task { [weak self] in
                    await self?.startNetworkSync(documentId: documentId, explicit: true)
                }
                return
            }

            // Bound the wait by `availabilityWait` (JS parity): once
            // the network-availability budget is exhausted the open
            // FAILS with `NETWORK_TIMEOUT` rather than handing back
            // whatever local state exists. Before #2667 it resumed
            // with the document, so a caller could not tell an
            // unreachable server from a genuinely empty document —
            // the whole point of parity item C8. A value of 0 means
            // "don't wait for the network", so it fails at once.
            //
            // The budget bounds a wait WITHOUT progress (#4609): a format-3
            // open's first catch-up reports each `building` answer, page and
            // chunk, and each starts the budget again.
            let deadline = AvailabilityDeadline(budget: budget)
            self.awaitingOpens.attach(deadline, to: earlyToken)
            wait.set(timeoutTask: Task {
                while true {
                    let remaining = deadline.remaining
                    if remaining <= 0 { break }
                    try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                    if Task.isCancelled { return }
                }
                if wait.claim() {
                    self.logger.warn(
                        "[availability] timeout", documentId, "after", budget, "s —",
                        self.handshakeProgress(documentId)
                    )
                    cont.resume(throwing: JsBaoError(
                        code: .networkTimeout,
                        message: "Network timeout",
                        details: ["documentId": .string(documentId)]
                    ))
                }
            })

            // The handshake, off this wait. `startNetworkSync` suspends in
            // the socket's send, and the wait above is already bounded, so
            // the open no longer waits on that send to arm anything.
            Task { [weak self] in
                await self?.startNetworkSync(documentId: documentId, explicit: true)
            }
            // Nothing else will bring the socket up for this wait:
            // `startNetworkSync` only sends on a live transport, so an
            // open that needs the network while the socket is down would
            // otherwise burn the whole budget without a single frame
            // going out and report `NETWORK_TIMEOUT` against a perfectly
            // healthy server. JS starts the connection on the same path
            // (`connect()` before `waitForAvailability`, and
            // `ctx.connectWebSocket()` from its retry tick).
            self.connectForAvailabilityIfNeeded(documentId)

            // Retry tick — mirrors js-bao's `waitForAvailability`
            // (350ms `setInterval` → re-`sendSyncStep1`). A freshly
            // `documents.create`'d doc is `pendingCreate` (committed to
            // the server in the background), so the initial `syncStep1`
            // above reaches the server before the doc exists there — no
            // `syncComplete` comes back. Re-send `syncStep1` every 350ms
            // until the background commit lands and the server can
            // answer (or the timeout above fires). Without this, a
            // `.network` open of a just-created doc always burned the
            // full `availabilityWaitMs` (~30s) regardless of how fast
            // the commit actually completed.
            Task { [weak self] in
                while !wait.isSettled {
                    try? await Task.sleep(nanoseconds: 350 * 1_000_000)
                    if wait.isSettled { break }
                    guard let self else { break }
                    if self.networkingAllowed() {
                        await self.startNetworkSync(documentId: documentId, explicit: false)
                    }
                }
            }
        }
    }

    /// Where a waiting open's handshake had got to, for the line that reports
    /// its timeout: whether a `syncStep1` went out, and whether any server
    /// state came back for it.
    private func handshakeProgress(_ documentId: String) -> String {
        let sent = documentManager.getSyncTimings(documentId)?["syncStep1SentAt"] != nil
        let received = lock.withLock { syncStep2ReceivedFor.contains(documentId) }
        let synced = documentManager.isSynced(documentId)
        return "syncStep1 sent: \(sent), syncStep2 received: \(received), synced: \(synced)"
    }

    /// Bring the socket up for an open that is about to wait on it. JS does
    /// the same before `waitForAvailability` (`connect()` when neither
    /// connected nor connecting), so a client whose transport is merely down
    /// — rather than disabled — still gets its syncStep1 out inside the
    /// availability budget instead of reporting `NETWORK_TIMEOUT` against a
    /// healthy server. Without it an `autoNetwork: false` client that has not
    /// connected yet could never satisfy a `.network` open.
    ///
    /// Fire-and-forget, like JS's un-awaited `connect()`: the open's wait is
    /// already bounded by `availabilityWait`, and awaiting a handshake against
    /// an unreachable host here would stall the open past that budget.
    ///
    /// Once per open, not once per retry tick (JS re-connects from
    /// `attemptSend`): `WebSocketManager` owns reconnection, and a tick that
    /// called `connect()` every 350ms would walk straight over its backoff —
    /// the unbounded churn against a dead session that #2621 exists to
    /// prevent. A socket that drops mid-wait is the manager's job to restore;
    /// the retry loop only re-sends.
    private func connectForAvailabilityIfNeeded(_ documentId: String) {
        guard networkingAllowed(),
              documentManager.startNetworkMode(documentId) != .manual,
              !wsManager.isConnected,
              !wsManager.isConnecting else { return }
        Task { [weak self] in
            try? await self?.connect(origin: .automatic)
        }
    }

    /// Undo an open that threw, on the client side of the split as well as the
    /// document manager's. `removeOpenDoc` alone leaves the document wired
    /// into every registered shared model, so `Model.query()` would keep
    /// returning its rows — and hand out a writer backed by a YDocument whose
    /// update observer has just been cancelled, silently dropping writes.
    /// This mirrors the per-document state `closeDocument` clears,
    /// minus the flush/evict/announce work: nothing was handed to a caller,
    /// so there is nothing to persist and no `close` to report.
    private func abortOpenedDocument(_ documentId: String) {
        Task { [weak self] in await self?.closeRecordLogDocument(documentId) }
        disconnectFromSharedModels(documentId: documentId)
        clearSyncWatchdog(documentId)
        lock.withLock {
            subscribedDocuments.remove(documentId)
            disconnectedSyncSkipReported.remove(documentId)
            outboundDebounceTimers[documentId]?.cancel()
            outboundDebounceTimers.removeValue(forKey: documentId)
            pendingUpdates.removeValue(forKey: documentId)
            outboundFlushOwner.removeValue(forKey: documentId)
            outboundReflushRequested.remove(documentId)
            syncStep2ReceivedFor.remove(documentId)
            syncStep2PayloadFailedFor.remove(documentId)
            suspectedStaleDocs.remove(documentId)
            // A document nobody holds has no sync error left to clear (#3390).
            syncErrorReported.remove(documentId)
        }
        documentManager.removeOpenDoc(documentId)
    }

    /// The fast-fail half of JS's `documentManager.waitForAvailability`
    /// (`src/client/internal/documentManager.ts`): an open that needs server
    /// state and cannot get it throws a typed `JsBaoError` rather than
    /// returning whatever local state exists.
    ///
    /// Called only when the open actually needs the network
    /// (`needsNetworkWait`), and never for a `deferNetworkSync` open — that
    /// caller drives sync itself, so there is no network wait to bound and
    /// nothing to fail fast about.
    ///
    /// The checks run in JS's order, because the codes overlap: an offline
    /// `.network` open with `enableNetworkSync: false` reports
    /// `DOCUMENT_UNAVAILABLE_OFFLINE`, not `NETWORK_REQUIRES_AUTOSTART`.
    private func checkAvailabilityPreconditions(
        documentId: String,
        options: OpenDocumentOptions
    ) async throws {
        // Offline means a `.network` open cannot be satisfied at all.
        // `.localIfAvailableElseNetwork` is deliberately not covered here —
        // JS lets that mode fall through to the wait, which resolves with
        // local state instead of failing.
        //
        // `networkingAllowed()` rather than `networkMode == .offline`: it is
        // the Swift analogue of JS's `getNetworkMode() === "offline"` (with
        // connectivity monitoring off the two are the same test), and it also
        // covers `.auto` while the path monitor reports the network down —
        // the state JS reaches by flipping its mode to "offline".
        if options.waitForLoad == .network && !networkingAllowed() {
            logger.warn("[availability] fast-fail DOCUMENT_UNAVAILABLE_OFFLINE", documentId)
            throw JsBaoError(
                code: .documentUnavailableOffline,
                message: "Document unavailable offline",
                details: ["documentId": .string(documentId)]
            )
        }

        // `.localIfAvailableElseNetwork` only reaches this gate with no local
        // copy (that is what makes it need the network), so a document whose
        // sync the caller owns has no remaining source of data.
        // `startNetworkMode` rather than `options.enableNetworkSync`, matching
        // JS's read of `startNetworkModeByDoc`: it is the same intent recorded
        // by this open.
        if options.waitForLoad == .localIfAvailableElseNetwork
            && documentManager.startNetworkMode(documentId) == .manual {
            logger.warn("[availability] fast-fail NO_LOCAL_AND_NO_NETWORK", documentId)
            throw JsBaoError(
                code: .noLocalAndNoNetwork,
                message: "No local data and network sync is disabled (manual start).",
                details: ["documentId": .string(documentId)]
            )
        }

        // `.network` with autostart off asks for a server round-trip that
        // nothing will ever begin — the open would burn the whole
        // availability budget and hand back local state regardless.
        if options.waitForLoad == .network && !options.enableNetworkSync {
            logger.warn("[availability] fast-fail NETWORK_REQUIRES_AUTOSTART", documentId)
            throw JsBaoError(
                code: .networkRequiresAutostart,
                message: "Network path requires enableNetworkSync=true",
                details: ["documentId": .string(documentId)]
            )
        }

        // Nothing is holding the socket up and nothing may bring it up: no
        // token, or `setShouldConnect(false)` — the state a dead session or a
        // logout leaves behind. A connection that is merely still coming up
        // (`isConnecting`) is fine; that is what the wait below is for.
        let wantsConnection = await wsManager.desiredConnection
        let hasToken = authController.getToken() != nil
        let canAttemptConnect = hasToken && wantsConnection
        if !wsManager.isConnected && !wsManager.isConnecting && !canAttemptConnect {
            logger.warn("[availability] fast-fail CONNECTION_DISABLED", documentId)
            // Name the real reason (#6953): only a client with no token is
            // signed out; one an auth failure stopped still holds its token.
            let reason: ConnectionOffReason = hasToken
                ? (lock.withLock { connectionOffReason } ?? .turnedOffByApp)
                : .signedOut
            throw JsBaoError(
                code: .connectionDisabled,
                message: reason.disabledMessage,
                details: reason.errorDetails(documentId: documentId)
            )
        }
    }

    /// The `unsubscribe` frame `closeDocument` sends, matching the inbound
    /// message the server accepts (`src/ws/message-catalog.ts`). Typed rather
    /// than a dictionary so the document id is escaped by the encoder and the
    /// untyped-JSON budget in `TransportSpineTests` stays where it is.
    private struct UnsubscribeFrame: Encodable {
        let type = "unsubscribe"
        let documentId: String
    }

    /// Drop the outbound updates queued for a document the platform has
    /// refused on this connection. Every one of them was built for a document
    /// the room will not serve this client; what they wrote stays in the
    /// document's local persistence.
    func discardQueuedOutboundUpdates(documentId: String) {
        let dropped: Int = lock.withLock {
            outboundDebounceTimers[documentId]?.cancel()
            outboundDebounceTimers.removeValue(forKey: documentId)
            return pendingUpdates.removeValue(forKey: documentId)?.count ?? 0
        }
        guard dropped > 0 else { return }
        logger.debug(
            "dropped", dropped, "queued update(s) for", documentId,
            "— the platform refused the document on this connection"
        )
    }

    /// Close a document.
    ///
    /// Mirrors js-bao's `closeDocument` (`src/client/JsBaoClient.ts`):
    ///
    /// 1. Queued outbound updates are flushed first. Earlier they were
    ///    dropped with their debounce timer, so an edit made just before close
    ///    only reached the server via the next open's diff — and was lost for
    ///    good when the document was evicted in the same call.
    /// 2. `options.evictLocal` is honoured only once the server confirms it has
    ///    the writes (a short `checkStateVector` poll). An unconfirmed document
    ///    keeps its local data instead.
    /// 3. An `unsubscribe` frame goes out, so the server stops streaming
    ///    updates for a document this client no longer holds open.
    ///
    /// Returns `{ evicted }` — `true` only when the local data was actually
    /// evicted, matching js-bao's return shape. `documents.close` forwards it.
    ///
    /// The attribute below belongs to THIS declaration: most callers close a
    /// document without reading the flag back. Anything inserted between the
    /// two would take the attribute with it.
    /// - Stability: production
    @discardableResult
    @available(*, deprecated, message: "Documents are deprecated: for a db3 use client.db3.unsubscribe(_:). It keeps answering until a later removal project. (api-surface-stability)")
    public func closeDocument(
        _ documentId: String,
        options: CloseDocumentOptions = CloseDocumentOptions()
    ) async -> CloseDocumentResult {
        await closeDocument(documentId, options: options, door: .closeDocument)
    }

    /// The close, naming the document door it came through (`nil` for the
    /// client's own closes: the db3 lifecycle's, the logout sweep's). A db3's
    /// close releases its session and keeps its store bound, so it still
    /// answers reads and takes writes, unless the close evicts it; a door's
    /// close also ends this client's subscriptions to it and logs once per
    /// client that `client.db3.unsubscribe` / `client.db3.evict` are the db3 forms.
    @discardableResult
    func closeDocument(
        _ documentId: String,
        options: CloseDocumentOptions,
        door: Db3Door?
    ) async -> CloseDocumentResult {
        let db3 = isRecordLogDocument(documentId)
        if db3, let door {
            warnDb3Door(door, documentId)
            _db3Lifecycle.closedByDoor(documentId)
        }
        // Flush before any teardown: the queue and its debounce timer are torn
        // down below, so anything still pending would otherwise be discarded.
        await flushOutboundUpdates(documentId: documentId)

        // Guard against data loss when evicting local persistence. js-bao polls
        // `checkStateVector` for up to 500ms and downgrades to a plain close
        // when the server does not report the writes; a socket that is down
        // throws here, which is the same verdict — unconfirmed.
        // The guard covers both routes to an eviction: the explicit option and a
        // document opened with `retainLocal: false`, which evicts at close too.
        var effectiveOptions = options
        let retainLocalEvicts = documentManager.retainLocalSetting(documentId) == false
        // #5155 — a db3 that lives only on this device is its only copy: no
        // close removes it (its delete does). An evicting close, or one its
        // open's retention would make evicting, keeps the copy. Asked only of
        // a close that would remove local data: any other close touches no store.
        var localOnly = false
        if options.evictLocal || retainLocalEvicts { localOnly = await isLocalOnlyDb3(documentId) }
        if localOnly {
            logger.warn(
                "[closeDocument]", documentId,
                "— local data kept: it lives only on this device; remove it with client.db3.delete"
            )
            effectiveOptions.evictLocal = false
            documentManager.preserveLocalOnClose(documentId)
        } else if options.evictLocal || retainLocalEvicts {
            let confirmed: Bool
            if db3, let binding = recordLogBinding(documentId) {
                // A db3's writes are confirmed when none is left unjudged.
                confirmed = (try? binding.store.storedState().writers.isEmpty) ?? false
            } else {
                do {
                    try await awaitStateVector(
                        documentId: documentId, timeout: 0.5, pollInterval: 0.1,
                        operation: "waitForWriteConfirmation"
                    ) { $0.includesWrites }
                    confirmed = true
                } catch {
                    confirmed = false
                }
            }
            if !confirmed {
                logger.warn(
                    "[closeDocument] Server does not have all writes for", documentId,
                    "; keeping local data to prevent data loss"
                )
                effectiveOptions.evictLocal = false
                if retainLocalEvicts {
                    documentManager.preserveLocalOnClose(documentId)
                }
            }
        }

        // A db3 the close does not evict keeps its store bound.
        let keepBinding = db3
            && !(effectiveOptions.evictLocal || documentManager.retainLocalSetting(documentId) == false)

        // Tell the server we are done with this document before the local state
        // goes away. Best-effort: a closed socket simply has nothing to tell.
        // Nothing names a db3 that lives only on this device (#5155).
        if isConnected, !localOnly, !isLocalOnlyDb3Known(documentId) {
            do {
                let payload = try JSONCoding.encodeData(
                    UnsubscribeFrame(documentId: documentId)
                )
                try await wsManager.send(String(decoding: payload, as: UTF8.self))
            } catch {
                logger.debug(
                    "closeDocument: unsubscribe send failed for", documentId,
                    error.localizedDescription
                )
            }
        }

        lock.withLock {
            subscribedDocuments.remove(documentId)
            // A closed document reports again if it is reopened while the
            // transport is still down, and leaves no entry behind otherwise.
            disconnectedSyncSkipReported.remove(documentId)
            outboundDebounceTimers[documentId]?.cancel()
            outboundDebounceTimers.removeValue(forKey: documentId)
            pendingUpdates.removeValue(forKey: documentId)
            // Drop the flush-ownership entry with the queue it guards (#2105).
            // A retained entry would silently stop every future flush for this
            // document if it were reopened. An owner still mid-send has had its
            // token revoked, so it exits without touching the (possibly
            // reopened) document's state when its send returns.
            outboundFlushOwner.removeValue(forKey: documentId)
            // Nothing is left to re-flush for a closed document, and a stale bit
            // would make the first flush after a reopen take a pointless extra
            // drain pass.
            outboundReflushRequested.remove(documentId)
            syncStep2ReceivedFor.remove(documentId)
            syncStep2PayloadFailedFor.remove(documentId)
            suspectedStaleDocs.remove(documentId)
            // A closed document has no sync error left to clear (#3390).
            syncErrorReported.remove(documentId)
        }

        // A record-log document's session stops and its binding closes; its
        // store keeps everything, and the next open catches up from the cursor.
        // The db3 lifecycle's close only releases the session.
        if keepBinding {
            await releaseRecordLogSession(documentId)
        } else {
            await closeRecordLogDocument(documentId)
        }

        // Nothing may keep re-syncing a document the caller closed (#2664, C7).
        clearSyncWatchdog(documentId)

        // Drop this document's flag-decision watermark alongside its queue state
        // so the map doesn't grow one entry per document for the client's
        // lifetime. Guarded by its own lock, so it can't go in the block above.
        // A decision still in flight may re-add the entry; that's harmless — the
        // sequence is global and monotonic, so no later decision is ever dropped.
        unsyncedFlagApplyLock.withLock {
            _ = unsyncedFlagAppliedSeq.removeValue(forKey: documentId)
        }

        // Drop this doc's rows from every cross-document store before the
        // YDocument is torn down, so later `Model.query()` reads don't
        // surface stale state. A db3 whose binding stays keeps its members:
        // they read its store, not the Y.Doc.
        if !keepBinding {
            disconnectFromSharedModels(documentId: documentId)
        }

        // Read the (possibly downgraded) retainLocal decision before the manager
        // drops it, so the caller learns whether local data actually went away.
        let evicted = effectiveOptions.evictLocal
            || documentManager.retainLocalSetting(documentId) == false

        await documentManager.closeDocument(documentId: documentId, options: effectiveOptions)
        // #3764 — a document this app has closed no longer holds the belief the
        // platform refused, so its next open declares afresh and the platform
        // answers it. The refusal's own teardown closes through the MANAGER, so
        // the mark it has just set is not cleared by its own close.
        clearFormatRefusal(documentId, reason: evicted ? "evicted" : "closed")
        return CloseDocumentResult(evicted: evicted)
    }

    /// Create a document. **Metadata-only and local-first**, mirroring
    /// js-bao's `createDocument`: the local metadata row is
    /// written immediately and, when `options.localOnly` is false (the
    /// default), a server commit is scheduled in the background and the
    /// `pendingCreate` metadata flag is cleared on success. On failure the
    /// `pendingCreateFailed` event fires and the metadata's `commitError`
    /// carries the reason.
    ///
    /// The new document is **not open**: open it with
    /// `openDocument(_:)` / `documents.open` before reading it through the
    /// model facade or writing to it. A write before that throws
    /// `JsBaoError(code: .notFound, "Document <id> is not open…")`, exactly
    /// as in the JS client — an unopened document has no update observer, so
    /// an accepted write could never reach the server. A `localOnly`
    /// document is opened the same way (`waitForLoad: .local,
    /// enableNetworkSync: false` is the recommended shape); a pending-create
    /// or local-only document counts as locally available, so a default-option
    /// open resolves without waiting on the network, offline included.
    ///
    /// Returns `{ metadata }` — the freshly-written local metadata for
    /// the new document — matching js-bao's
    /// `createDocument(options): Promise<{ metadata }>` exactly.
    /// The document id rides inside `metadata.documentId`. Previously
    /// this returned a Swift-only `(documentId, doc)` tuple.
    /// - Stability: beta
    /// - Serves: POST /app/{appId}/api/documents
    @discardableResult
    @available(*, deprecated, message: "Documents are deprecated: for a db3 use client.db3.create(title:). It keeps answering until a later removal project. (api-surface-stability)")
    public func createDocument(options: CreateDocumentOptions = CreateDocumentOptions()) async throws -> CreateDocumentResult {
        // The server's `POST /documents` route validates documentId
        // against `^[0-9A-HJKMNP-TV-Z]{26}$` (Crockford ULID). Pre-#852
        // this method generated a UUID, which the server quietly
        // rejected on the legacy blocking path — switch to the
        // existing in-tree `ULID` helper so the background commit
        // succeeds.
        let documentId = ULID.generate()

        try await documentManager.createLocalDocument(
            documentId: documentId,
            title: options.title,
            localOnly: options.localOnly,
            tags: options.tags,
            docMetadata: options.metadata,
            documentFormat: options.documentFormat
        )

        // Deliberately no `connectToSharedModels` here: the document is not
        // open, so it has no `YDocument` to connect and no update observer to
        // forward what a caller writes into one. Connecting it anyway is what
        // made a write before `openDocument` readable through `Model.query()`
        // and invisible to sync (#3200). `openDocument` connects it.
        //
        // A db3 is the exception: its records are in its store, which a
        // subscription later sends from, so it is bound at once — resident,
        // taking writes and answering reads before it ever syncs (#4701).
        if options.documentFormat == RecordLogTransport.documentFormat {
            do {
                try await bindStoredDb3(documentId)
            } catch {
                logger.warn("[db3] \(documentId): binding the new db3's store failed:", error.localizedDescription)
            }
        }

        // Schedule the server commit in the background. `localOnly`
        // docs stay local forever; everything else races up to the
        // server while the caller is already writing into `doc`.
        // `scheduleCommitRetry` mirrors js-bao: it retries with
        // exponential backoff on a transient failure (persisting
        // `commitError` / `commitRetryCount` / `nextCommitAttemptAt`
        // and emitting `documentCreateCommitFailed` each round) rather
        // than stranding the doc in `pendingCreate` after a single blip.
        if !options.localOnly && networkingAllowed() {
            documentManager.scheduleCommitRetry(documentId: documentId)
        }

        // Return the freshly-written local metadata as `{ metadata }`,
        // matching js-bao's return shape (#1108). The document id rides inside
        // it; `getDoc(documentId)` answers nil until the caller opens the
        // document, exactly like JS.
        let entry = documentManager.getLocalMetadata(documentId)
        let metadataValue = try entry.map { entry -> JSONValue in
            let any = try JSONCoding.jsonObject(from: entry)
            return try JSONCoding.decode(JSONValue.self, from: any)
        }
        return CreateDocumentResult(metadata: metadataValue)
    }

    /// Get a Y.Doc for an open document
    /// - Stability: production
    /// - Serves: inbound subscribe
    @available(*, deprecated, message: "A YDocument has no db3 counterpart; a db3 is read through its models: build on db3 (client.db3). It keeps answering until a later removal project. (api-surface-stability)")
    public func getDoc(_ documentId: String) -> YDocument? {
        documentManager.getDocument(documentId)
    }

    /// Perform a transaction on a document. Changes reach the server the same
    /// way every other local write does.
    ///
    /// The per-document update observer that `openDocument` installs is the
    /// single owner of outbound forwarding, so this method does **not** compute
    /// its own diff and enqueue it — that forwarded every wrapped transaction
    /// twice. It survives as the ergonomic write entry point and as the
    /// open-document guard; `doc.transactSync` directly is equally well
    /// forwarded.
    ///
    /// Throws `JsBaoError(code: .notFound)` if the document isn't open — a
    /// recoverable, caller-inducible condition (e.g. a lifecycle race between
    /// close/evict and a write, or a `documents.create` whose document has not
    /// been opened yet). This mirrors the JS client, whose write path
    /// (`runLocalTransaction`) throws rather than crashing; this method used
    /// to call `fatalError`, taking the host app down.
    /// - Stability: production
    @discardableResult
    @available(*, deprecated, message: "A Yjs transaction has no db3 counterpart; a db3 is written through its models: build on db3 (client.db3). It keeps answering until a later removal project. (api-surface-stability)")
    public func transactAndSync<T>(_ documentId: String, _ changes: @escaping (YrsTransaction) -> T) throws -> T {
        guard let doc = documentManager.getDocument(documentId) else {
            throw JsBaoError(
                code: .notFound,
                message: "Document `\(documentId)` is not open"
            )
        }

        return doc.transactSync(changes)
    }

    /// Async version of `transactAndSync` — bypasses syncQueue entirely using the raw YrsDoc
    /// to avoid deadlocking with the WebSocket message handler. Safe to call from `@MainActor`.
    ///
    /// Throws `JsBaoError(code: .notFound)` if the document isn't open — see
    /// `transactAndSync` for the rationale (JS-parity, no more `fatalError`).
    /// - Stability: production
    @discardableResult
    @available(*, deprecated, message: "A Yjs transaction has no db3 counterpart; a db3 is written through its models: build on db3 (client.db3). It keeps answering until a later removal project. (api-surface-stability)")
    public func transactAndSyncAsync<T: Sendable>(_ documentId: String, _ changes: @escaping @Sendable (YrsTransaction) -> T) async throws -> T {
        guard let doc = documentManager.getDocument(documentId) else {
            throw JsBaoError(
                code: .notFound,
                message: "Document `\(documentId)` is not open"
            )
        }

        // `YDocument` is `Sendable` since the Swift 6 strict-concurrency
        // repair (#2847), so the capture below needs no `nonisolated(unsafe)`
        // escape hatch — but raw access still must run under the doc's
        // exclusive FFI lock (`withExclusiveAccess`), which serializes it
        // against observer registration on other threads (#1126).
        let unsafeDoc = doc
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                // Use raw YrsDoc to bypass syncQueue entirely. Raw access
                // still must hold the doc's FFI lock — an observer
                // registration (model connect, doc open) on another thread
                // while one of these transactions is live panics in yrs and
                // aborts the process (#1126).
                //
                // The write is forwarded by the document's update observer, as
                // any other local write is: a raw transaction fires
                // `observeUpdate` too, so computing a diff here and enqueueing
                // it sent the same edit twice (#3200).
                let payload: T = unsafeDoc.withExclusiveAccess {
                    let writeTxn = unsafeDoc.document.transact(origin: nil)
                    let result = changes(writeTxn)
                    writeTxn.free()
                    return result
                }

                continuation.resume(returning: payload)
            }
        }
    }

    /// Check if a document is synced
    /// - Stability: production
    /// - Serves: inbound subscribe
    @available(*, deprecated, message: "Documents are deprecated: for a db3 use client.db3.state(_:) and its phase. It keeps answering until a later removal project. (api-surface-stability)")
    public func isSynced(_ documentId: String) -> Bool {
        documentManager.isSynced(documentId)
    }

    /// Check if a document is open
    /// - Stability: production
    /// - Serves: inbound subscribe
    @available(*, deprecated, message: "Documents are deprecated: for a db3 use client.db3.state(_:) and its subscribed. It keeps answering until a later removal project. (api-surface-stability)")
    public func isDocumentOpen(_ documentId: String) -> Bool {
        documentManager.isOpen(documentId)
    }

    /// List open document IDs
    /// - Stability: production
    /// - Serves: inbound subscribe
    @available(*, deprecated, message: "Documents are deprecated: for a db3 use client.db3.stored(). It keeps answering until a later removal project. (api-surface-stability)")
    public func listOpenDocuments() -> [String] {
        documentManager.listOpenDocuments()
    }

    /// Check if document is read-only
    /// - Stability: production
    /// - Serves: GET /app/{appId}/api/documents/{documentId}/permissions
    @available(*, deprecated, message: "Documents are deprecated: for a db3 use client.db3.state(_:) and its permission. It keeps answering until a later removal project. (api-surface-stability)")
    public func isDocumentReadOnly(_ documentId: String) -> Bool {
        documentManager.isReadOnly(documentId)
    }

    /// Get root document ID from the parsed JWT payload. Matches
    /// js-bao's `rootDocId: string | null` — a pure synchronous
    /// cached read of `payload.user.rootDocId || payload.rootDocId`,
    /// with the offline identity as a final fallback (exactly the JS
    /// `authController.getRootDocId()` lookup). No HTTP call — the
    /// value is available immediately after sign-in in any auth flow
    /// (OTP / OAuth / magic link / offline grant). The former
    /// `async throws` + `refresh:` surface is gone: there is nothing
    /// to refetch.
    /// - Serves: inbound subscribe
    @available(*, deprecated, message: "Root documents are a documents feature with no db3 counterpart: build on db3 (client.db3). It keeps answering until a later removal project. (api-surface-stability)")
    public var rootDocId: String? { currentRootDocId }

    /// `rootDocId`'s value, for the client's own callers (#5365): the public
    /// member is deprecated with the documents family and delegates here.
    var currentRootDocId: String? {
        if let root = rootDocIdFromJwt() { return root }
        return authController.getOfflineIdentity()?.rootDocId
    }

    /// Build the alias-resolve request path, percent-encoding the alias as a
    /// single path segment through the shared escaper so a `/` (or any
    /// reserved character) in the alias can't split it into extra path
    /// segments. `internal` for unit testing.
    static func aliasResolvePath(alias: String) -> String {
        "/document-aliases/\(URLEncoding.encodeComponent(alias))/resolve"
    }

    /// Open a document by URL alias. Resolves the alias to a
    /// documentId via the server, then opens it via the standard
    /// `openDocument` path. Mirrors js-bao's
    /// `client.openDocumentByAlias(alias)`.
    /// - Stability: production
    @available(*, deprecated, message: "Documents are deprecated: for a db3 use client.db3.aliases to resolve the alias, then client.db3.subscribe(_:options:). It keeps answering until a later removal project. (api-surface-stability)")
    public func openDocumentByAlias(
        _ alias: String,
        options: OpenDocumentOptions = OpenDocumentOptions()
    ) async throws -> YDocument {
        // `documentId` is optional in the response type so that a 2xx body
        // without it still surfaces as `aliasNotFound` (what the old
        // dictionary cast did) rather than a decoding error.
        struct AliasResolution: Decodable, Sendable { let documentId: String? }
        let result: AliasResolution? = try await gatedTransport.requestOptional(
            method: .get, path: Self.aliasResolvePath(alias: alias)
        )
        guard let documentId = result?.documentId else {
            throw JsBaoError(
                code: .aliasNotFound,
                message: "Alias `\(alias)` did not resolve to a document"
            )
        }
        return try await openDocument(documentId, options: options)
    }

    /// Check if a document is a pending create
    /// - Stability: production
    /// - Serves: POST /app/{appId}/api/documents
    @available(*, deprecated, message: "Documents are deprecated: for a db3 use client.db3.state(_:) and its pendingCreate. It keeps answering until a later removal project. (api-surface-stability)")
    public func isPendingCreate(_ documentId: String) -> Bool {
        documentManager.isPendingCreate(documentId)
    }

    /// Wait until the pending create of `documentId` has committed.
    /// Throws `JsBaoError(.pendingCreate)` when the network mode is or becomes
    /// `.offline`, or when `timeout` elapses; `CancellationError` when the
    /// calling task is cancelled. See `EventEmitter.waitForPendingCreateCommit`.
    func awaitPendingCreateCommit(documentId: String, timeout: TimeInterval) async throws {
        let documentManager = self.documentManager
        try await eventEmitter.waitForPendingCreateCommit(
            documentId: documentId,
            timeout: timeout,
            stillPending: { documentManager.isPendingCreate(documentId) },
            isOffline: { [weak self] in self?.networkMode == .offline }
        )
    }

    /// Wait, before a request naming `db3Id`, for a db3 created here whose
    /// create the server does not have yet, as
    /// `awaitPendingCreateCommit` waits for a document's. The wait joins the
    /// commit in flight, or starts one, and returns once the server has the
    /// db3. It throws the create's refusal (an `HttpError` with the server's
    /// status and code, `details.db3Id` in its body) once the server refused
    /// it, and `JsBaoError(.pendingCreate)` (`details["db3Id"]`) when the
    /// network mode is or becomes `.offline` or the commit has not landed
    /// within `DocumentsAPI.pendingCreateWaitSeconds`. A transient failure does
    /// not end it: the backoff tries again.
    func awaitPendingDb3Create(_ db3Id: String) async throws {
        // #5155 — a db3 that lives only on this device has no server record to ask about.
        try await assertNotLocalOnlyDb3(
            db3Id, call: "client.db3",
            instead: "read and write it with the model APIs, see it with client.db3.state or client.db3.stored, "
                + "and remove it with client.db3.delete"
        )
        let documentManager = self.documentManager
        guard documentManager.isPendingCreate(db3Id) else { return }
        try await eventEmitter.waitForPendingDb3Create(
            db3Id: db3Id,
            timeout: DocumentsAPI.pendingCreateWaitSeconds,
            stillPending: { documentManager.isPendingCreate(db3Id) },
            isOffline: { [weak self] in self?.networkMode == .offline },
            refusal: { Self.db3CreateRefusalError(db3Id, documentManager.getLocalMetadata(db3Id)) },
            commit: {
                Task {
                    _ = try? await documentManager.joinDb3Commit(documentId: db3Id, metadata: documentManager.getLocalMetadata(db3Id))
                    // A transient failure: make sure the backoff tries again.
                    if documentManager.isPendingCreate(db3Id) { documentManager.scheduleCommitRetry(documentId: db3Id) }
                }
            }
        )
    }

    /// The refusal a db3 create met at its last commit, as a call waiting
    /// for the create throws it, or `nil` while it was not refused.
    static func db3CreateRefusalError(_ db3Id: String, _ meta: LocalMetadataEntry?) -> HttpError? {
        guard let meta, meta.commitRefused == true, let refusal = meta.commitError else { return nil }
        let code = refusal.code ?? "DB3_CREATE_FAILED"
        let status = refusal.status ?? 409
        let body: JSONValue = .object([
            "error": .string(refusal.message), "code": .string(code), "details": .object(["db3Id": .string(db3Id)]),
        ])
        let text = (try? JSONEncoder().encode(body)).flatMap { String(data: $0, encoding: .utf8) }
        return HttpError(status: status, message: "HTTP \(status)", body: text, serverCode: code, serverMessage: refusal.message)
    }

    /// Check if a document is local-only (never syncs to server)
    /// - Stability: production
    /// - Serves: POST /app/{appId}/api/documents
    @available(*, deprecated, message: "Documents are deprecated: for a db3 use client.db3.state(_:) and its localOnly. It keeps answering until a later removal project. (api-surface-stability)")
    public func isLocalOnly(_ documentId: String) -> Bool {
        documentManager.isLocalOnly(documentId)
    }

    /// Check if document has local copy
    /// - Stability: production
    /// - Serves: inbound subscribe
    @available(*, deprecated, message: "Documents are deprecated: for a db3 use client.db3.state(_:) and its resident. It keeps answering until a later removal project. (api-surface-stability)")
    public func hasLocalCopy(_ documentId: String) -> Bool {
        documentManager.hasLocalCopy(documentId)
    }

    /// Commit a pending offline create to the server.
    ///
    /// - Parameters:
    ///   - documentId: The document to commit.
    ///   - onExists: Behavior when document already exists on server: "fail" (default) or "link".
    ///
    /// A db3 `client.db3.create` made on this device commits through
    /// `POST db3`, and the call waits for the server's answer: an attempt
    /// already in flight is joined, a refusal is cleared and tried again. It
    /// answers `["created": true]` when the server has it now,
    /// `["refused": true, "reason": …]` when the server refused it (also
    /// `Db3CreateFailedEvent`), and `["created": false, "reason":
    /// "not_pending"]` when its create had already landed. A transient
    /// failure throws, and the client keeps retrying it with backoff.
    /// - Stability: beta
    /// - Serves: POST /app/{appId}/api/documents
    @available(*, deprecated, message: "Documents are deprecated: for a db3 use client.db3.commitCreate(_:). It keeps answering until a later removal project. (api-surface-stability)")
    public func commitOfflineCreate(documentId: String, onExists: String = "fail") async throws -> [String: Any] {
        try await commitPendingCreateNow(documentId, onExists: onExists)
    }

    /// The one implementation of `commitOfflineCreate(documentId:onExists:)`
    /// and `client.db3.commitCreate(_:)` (#5365): a db3 created on this device
    /// commits through `POST db3` now (a refusal cleared first, an attempt in
    /// flight joined) and answers its outcome; a db3 with no pending create
    /// answers `not_pending` with nothing sent. With `db3Only`, an id that is
    /// not a db3 create answers `not_pending` too; without it, a document's
    /// pending create commits through `POST documents`.
    func commitPendingCreateNow(_ documentId: String, onExists: String = "fail", db3Only: Bool = false) async throws -> [String: Any] {
        if documentManager.getLocalMetadata(documentId)?.db3Create == true {
            guard documentManager.isPendingCreate(documentId) else { return ["created": false, "reason": "not_pending"] }
            return try await documentManager.commitDb3CreateNow(documentId: documentId)
        }
        if db3Only { return ["created": false, "reason": "not_pending"] }
        return try await documentManager.commitOfflineCreate(documentId: documentId, onExists: onExists)
    }

    /// List all documents pending server creation.
    /// - Stability: production
    /// - Serves: POST /app/{appId}/api/documents
    @available(*, deprecated, message: "Documents are deprecated: for a db3 use client.db3.stored() and each db3's pendingCreate. It keeps answering until a later removal project. (api-surface-stability)")
    public func listPendingCreates() -> [String] {
        documentManager.listPendingCreates()
    }

    /// Cancel a pending offline create.
    ///
    /// - Parameters:
    ///   - documentId: The document to cancel.
    ///   - evictLocal: If true, also removes the local copy.
    /// - Stability: production
    /// - Serves: POST /app/{appId}/api/documents
    @available(*, deprecated, message: "Documents are deprecated: for a db3 use client.db3.cancelPendingCreate(_:evictLocal:). It keeps answering until a later removal project. (api-surface-stability)")
    public func cancelPendingCreate(_ documentId: String, evictLocal: Bool = false) async {
        await cancelPendingCreateLocally(documentId, evictLocal: evictLocal)
    }

    /// The one implementation of `cancelPendingCreate(_:evictLocal:)` and
    /// `client.db3.cancelPendingCreate(_:evictLocal:)` (#5365). It is local:
    /// it sends nothing, drops the pending create and its retry timer, and
    /// with `evictLocal` removes the local copy too. A db3's subscriptions
    /// hear its new state, as JS's do.
    func cancelPendingCreateLocally(_ documentId: String, evictLocal: Bool = false) async {
        let db3Create = documentManager.getLocalMetadata(documentId)?.db3Create == true
        await documentManager.cancelPendingCreate(documentId)
        if db3Create { _db3Lifecycle.createChanged(documentId) }
        if evictLocal {
            await documentManager.evictLocalData(documentId: documentId)
        }
    }

    /// Start network sync for a document
    /// - Stability: production
    @available(*, deprecated, message: "Documents are deprecated: for a db3 use client.db3.subscribe(_:options:), which keeps a db3 in sync. It keeps answering until a later removal project. (api-surface-stability)")
    public func startNetworkSync(documentId: String) async {
        // A caller asking for sync explicitly hands the timing back to the
        // client: a document opened with `deferNetworkSync` becomes
        // `immediate` from here on, so its post-commit re-sync runs like any
        // other document's. JS `startNetworkSync` sets the same mode on the
        // same path. Client-driven callers below pass `explicit: false` —
        // re-subscribing after a reconnect must not silently retag a document
        // whose sync the caller still owns.
        await startNetworkSync(documentId: documentId, explicit: true)
    }

    func startNetworkSync(documentId: String, explicit: Bool) async {
        // #3764 — the platform refused this document on this connection because
        // of the format this client opened it as, and the mark stands until the
        // document is closed or evicted. Declining HERE is what makes the mark
        // mean anything: this is the one place a `syncStep1` leaves, so the
        // refusal reaches the watchdog's retries, the availability loop and the
        // connect sweep without each of them having to know about it. JS gates
        // its own `sendSyncStep1` the same way.
        if isFormatRefused(documentId) {
            logger.debug(
                "[#3764] not handshaking a refused document on this connection:", documentId
            )
            return
        }
        // #5155 — a db3 that lives only on this device has no room to open.
        if isLocalOnlyDb3Known(documentId) {
            logger.debug("[db3] not syncing", documentId, "— it lives only on this device")
            return
        }
        // A db3 of the previous user, being released (or not yet released
        // under the new user's token): nothing is sent for it but its close.
        if isDb3Releasing(documentId) {
            logger.debug("[db3] not syncing", documentId, "— it is being released for the previous user")
            return
        }
        if explicit {
            documentManager.setStartNetworkMode(documentId, .immediate)
            // An explicit call is the caller taking over the timing, so it
            // outranks a cycle the client itself started: release any
            // outstanding claim before taking one below. JS does the same —
            // `requestManualSync`'s `triggerSync` deletes the
            // `pendingSyncOperations` entry immediately before sending
            // (`documentManager.ts:2083`). Without this, a claim the client
            // took (a connect sweep, or a syncStep1 whose answer was lost)
            // silently swallows the caller's request for up to the 10s
            // staleness window.
            documentManager.completePendingSyncOperation(documentId)
        }
        // #5000 — a db3 `client.db3.create` made here whose create the server
        // does not have yet has no room to open: a `record.open` now would be
        // refused. Its commit starts the sync (`onPendingCreateCommitted`).
        if documentManager.isPendingCreate(documentId), documentManager.getLocalMetadata(documentId)?.db3Create == true {
            logger.debug("startNetworkSync: db3 create not committed yet, holding its open:", documentId)
            return
        }
        // A syncStep1 can only go out on a live transport. JS gates the same
        // way — `sendSyncStep1` returns early unless
        // `ws && wsconnected && isWebSocketOpen()`, and `waitForAvailability`'s
        // retry tick only sends while connected. Without this gate every 350ms
        // availability-retry tick took the claim below, built a message (which
        // stamps the `syncStep1SentAt` anchor as if a frame had gone out), then
        // failed inside `wsManager.send` and logged a warning — unbounded churn
        // on a session whose auth is dead and whose socket never comes back
        // (#2621). `isSocketOpen` is `connected && task.state == .running` read
        // under one lock hold: the Swift analogue of the JS pair, and stricter
        // than what `send` itself needs.
        //
        // Skipping here is safe for recovery: the availability-retry loop keeps
        // ticking (each tick is now one boolean read) and the connect sweep in
        // `webSocketManagerOnConnected` re-syncs open documents, so sync resumes
        // on its own once the transport is back.
        guard wsManager.isSocketOpen else {
            if noteDisconnectedSyncSkip(documentId) {
                logger.warn(
                    "startNetworkSync: transport not connected; skipping syncStep1 for",
                    documentId,
                    "(further skips for this document are silent until the next connect)"
                )
            }
            return
        }
        // A document whose format nothing local knows is asked about now that
        // the socket is up, before a handshake that could be the wrong one: a
        // format-3 document must open with `record.open` (its open could not
        // ask if it began before the socket connected).
        guard await resolveRecordLogBeforeHandshake(documentId) else { return }
        // A db3 bound for residency but not open here is not subscribed: its
        // room hears from it when a subscription (or a door) opens it.
        if recordLogSession(documentId) != nil, !documentManager.isOpen(documentId) { return }
        // One syncStep1->syncComplete cycle in flight per document (JS
        // parity: `sendSyncStep1` skips while `hasPendingSyncOperation`).
        // Without this, the 350ms availability-retry loop floods the
        // document DO with duplicate syncStep1 frames that starve the
        // in-flight sync cycle (#2584). The claim is released by
        // syncComplete, transport close, document close, a failed send
        // below - or by aging out (the `staleAfter` watchdog stand-in).
        guard documentManager.beginPendingSyncOperation(documentId) else {
            logger.debug("startNetworkSync: sync already in progress for", documentId)
            return
        }
        // A record-log (format-3) document opens with `record.open`, never a
        // `syncStep1`: its session holds the conversation. The claim and the
        // watchdog are the same; the session reports synced when its catch-up
        // completes.
        if let session = recordLogSession(documentId) {
            lock.withLock { _ = subscribedDocuments.insert(documentId) }
            scheduleSyncWatchdog(documentId)
            await session.start()
            return
        }
        guard let message = documentManager.buildSyncStep1Message(documentId: documentId) else {
            documentManager.completePendingSyncOperation(documentId)
            return
        }

        lock.withLock {
            _ = subscribedDocuments.insert(documentId)
        }

        // A new cycle: whatever the previous one delivered no longer counts
        // towards this one's "did the server send anything?" question
        // (#2664, C14 — JS clears `syncStep2ReceivedFor` on the same path).
        lock.withLock {
            _ = syncStep2ReceivedFor.remove(documentId)
            _ = syncStep2PayloadFailedFor.remove(documentId)
        }

        // Arm the watchdog BEFORE the send, not after it returns: `send` is a
        // suspension point, and a fast server can answer while it is suspended.
        // Arming afterwards would let that `syncComplete`'s `clearSyncWatchdog`
        // find nothing to cancel and then arm a timer for a cycle that had
        // already finished — which would later mark the document unsynced and
        // re-sync it for no reason. JS schedules it before `ws.send` for the
        // same reason (#2664, C7).
        scheduleSyncWatchdog(documentId)

        do {
            if let hook = onSyncStep1SendForTest { await hook(documentId) }
            try await wsManager.send(message)
        } catch {
            logger.warn("Failed to send syncStep1 for", documentId, error.localizedDescription)
            // No frame went out, so no syncComplete will release the claim.
            documentManager.completePendingSyncOperation(documentId)
            // Drop the timer this cycle armed — there is nothing for it to time
            // out against — but keep the backoff and re-drive the document
            // (#3390). Clearing the whole watchdog here left an open document
            // unsynced with no timer, no retry and nothing else scheduled to
            // try again: the stall the issue reports.
            lock.withLock { syncWatchdogTimers.removeValue(forKey: documentId)?.cancel() }
            scheduleSyncRetry(documentId)
        }
    }

    /// A record-log document's session completed its open as this client's
    /// writer: the same completion `syncComplete` gives an ordinary document.
    func recordLogSessionSynced(_ documentId: String) async {
        // A room that refused this client's writes (WRITE_ACCESS_DENIED) left
        // the store read-only; an open the document's permission allows to
        // write lifts it.
        if let binding = recordLogBinding(documentId), binding.isReadOnly,
           !documentManager.isReadOnly(documentId) {
            await recordLogSession(documentId)?.adoptWriteAccess()
        }
        clearSyncWatchdog(documentId)
        documentManager.handleSyncComplete(documentId: documentId, synced: true)
        reconcileUnsyncedAfterSync(documentId: documentId, synced: true)
        reportSyncRecovered(documentId)
    }

    /// A record-log document's open made progress without completing (a
    /// `building` answer, a chunk of a receipt, a catch-up page): a watchdog
    /// armed for it starts its handshake budget again, so a receipt longer
    /// than the budget neither reports a sync error nor rebuilds the socket,
    /// and an open waiting on it starts its `availabilityWait` again.
    func recordLogSyncProgress(_ documentId: String) {
        let armed = lock.withLock { syncWatchdogTimers[documentId] != nil }
        if armed { scheduleSyncWatchdog(documentId) }
        awaitingOpens.progress(documentId: documentId)
    }

    // MARK: - Sync watchdog (#2664, C7)

    /// Arm the watchdog for a document whose `syncStep1` just went out. Mirrors
    /// JS `scheduleSyncWatchdog`: the timeout is the configured sync handshake
    /// budget (`SyncConfig.handshakeTimeout`, JS `syncWatchdogTimeoutMs`), and
    /// the retry backoff is seeded only if this document does not already carry
    /// one — consecutive timeouts must keep backing off rather than reset.
    private func scheduleSyncWatchdog(_ documentId: String) {
        let timeout = max(0, options.sync.handshakeTimeout)
        // Clear the previous timer without touching the backoff: this is a new
        // cycle for the same document, not a completed one.
        //
        // The timer is created inside the same lock hold that records it, so a
        // timeout can never fire (and try to remove its entry) before the entry
        // exists — which would leave a finished timer recorded as live.
        lock.withLock {
            syncWatchdogTimers.removeValue(forKey: documentId)?.cancel()
            if syncRetryBackoff[documentId] == nil {
                syncRetryBackoff[documentId] = syncRetryInitial
            }
            syncWatchdogTimers[documentId] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                if Task.isCancelled { return }
                await self?.handleSyncWatchdogTimeout(documentId)
            }
        }
    }

    /// Cancel a document's watchdog and any retry it scheduled, and forget its
    /// backoff — the next cycle starts fresh. Mirrors JS `clearSyncWatchdog`.
    private func clearSyncWatchdog(_ documentId: String) {
        lock.withLock {
            syncWatchdogTimers.removeValue(forKey: documentId)?.cancel()
            syncRetryTimers.removeValue(forKey: documentId)?.cancel()
            syncRetryBackoff.removeValue(forKey: documentId)
            // The stall is over (the cycle completed, or the document closed),
            // so both stall claims start fresh for the next one (#3390).
            syncTimeoutStreak.removeValue(forKey: documentId)
            syncStallReconnectRequested.remove(documentId)
        }
    }

    /// Drop every watchdog and retry. Used when the transport dies (no
    /// `syncComplete` is coming for any cycle, and the connect sweep re-syncs
    /// on the way back up) and on destroy. Mirrors JS `clearAllSyncWatchdogs`.
    private func clearAllSyncWatchdogs() {
        lock.withLock {
            syncWatchdogTimers.values.forEach { $0.cancel() }
            syncWatchdogTimers.removeAll()
            syncRetryTimers.values.forEach { $0.cancel() }
            syncRetryTimers.removeAll()
            syncRetryBackoff.removeAll()
            // No cycle is in flight to time out, so no document is carrying a
            // streak. `syncStallReconnectRequested` is deliberately kept: a
            // document that asked for this reconnect must not ask for another
            // one as soon as it has counted up again on the new socket (#3390).
            syncTimeoutStreak.removeAll()
        }
    }

    /// A `syncStep1` went unanswered for the whole handshake budget. Release the
    /// claim it holds, report the document as unsynced, tell the app, and
    /// re-send after the current backoff. Follows JS `handleSyncWatchdogTimeout`,
    /// which #3390 gave the same three additions — a retry chain that re-arms,
    /// a sync-state error for the app, and a rebuilt socket after repeated
    /// timeouts — each documented on the three methods below.
    private func handleSyncWatchdogTimeout(_ documentId: String) async {
        let streak: Int? = lock.withLock {
            syncWatchdogTimers.removeValue(forKey: documentId)
            guard !isDestroyed else { return nil }
            // The timeout owns the next re-send, so a retry an earlier round
            // armed gives way to the one scheduled below.
            syncRetryTimers.removeValue(forKey: documentId)?.cancel()
            let next = (syncTimeoutStreak[documentId] ?? 0) + 1
            syncTimeoutStreak[documentId] = next
            return next
        }
        guard let streak else { return }

        logger.warn(
            "No syncComplete within the handshake budget; re-syncing", documentId
        )
        documentManager.completePendingSyncOperation(documentId)
        documentManager.markUnsynced(documentId)
        reportSyncError(documentId)

        scheduleSyncRetry(documentId)

        if streak >= Self.syncStallReconnectAfterTimeouts {
            await rebuildConnectionForStalledSync(documentId)
        }
    }

    /// Rebuild the socket for a document that has missed the handshake budget
    /// several times in a row while the transport still reads as open.
    ///
    /// Retrying is only recovery while the connection still carries answers.
    /// A half-open socket reads as open from here — every `syncStep1` goes
    /// out, nothing comes back — and no amount of re-sending converges on it.
    /// So the client builds a new socket itself; the reconnect's document
    /// sweep re-syncs everything open.
    ///
    /// This is NOT what recovered the field report, and could not have been:
    /// the client keeps one `connectionId` for the life of the process, and
    /// the stall there was a server-side sync-in-progress marker keyed on
    /// that id, which a new socket carries along — only a process restart
    /// (a new id) ended it. That marker, and the broadcast mapping a
    /// reconnect lost, are fixed on the server. The rebuild stays for
    /// the transport failure it does address.
    ///
    /// Bounded on purpose. One document rebuilds the connection once — the
    /// claim outlives the reconnect and is only dropped when the document
    /// finally syncs or closes — and one connection is rebuilt once however
    /// many documents are stalled on it. A document that still cannot sync on
    /// the fresh socket is left to the retry chain rather than reconnected in a
    /// loop.
    func rebuildConnectionForStalledSync(_ documentId: String) async {
        // Nothing to rebuild on a transport that is already down: the reconnect
        // path owns that case and its sweep re-syncs on the way back up.
        guard wsManager.isSocketOpen else { return }
        // A refused client keeps the socket it has: the rebuild's reconnect
        // would be held, so it would only lose a working connection.
        guard !appVersionController.isRefused else { return }
        let shouldRebuild: Bool = lock.withLock {
            guard !isDestroyed, !syncStallReconnectOnThisConnection else { return false }
            guard syncStallReconnectRequested.insert(documentId).inserted else { return false }
            syncStallReconnectOnThisConnection = true
            return true
        }
        guard shouldRebuild else { return }

        logger.warn(
            "Repeated handshake-budget timeouts on a live socket; rebuilding the connection for",
            documentId
        )
        await wsManager.forceReconnect()
    }

    /// Tell the app that a document's sync is failing.
    ///
    /// Before this the timeout only logged, so an app had no way to know that
    /// what it was rendering had stopped converging — the session just looked
    /// like a hung peer. The client keeps retrying underneath; this is what
    /// lets the app say so meanwhile. Emitted on every timeout: the retry
    /// cadence backs off to `syncRetryMax`, so it is a slow repeat of "still
    /// not synced" rather than a flood.
    private func reportSyncError(_ documentId: String) {
        lock.withLock { _ = syncErrorReported.insert(documentId) }
        eventEmitter.emit(DocumentSyncStateChangedEvent(documentId: documentId, state: "error"))
    }

    /// A document the app was warned about has synced. Report the recovery once
    /// so the app can clear the error it surfaced.
    private func reportSyncRecovered(_ documentId: String) {
        let wasReported = lock.withLock { syncErrorReported.remove(documentId) != nil }
        guard wasReported else { return }
        eventEmitter.emit(DocumentSyncStateChangedEvent(documentId: documentId, state: "synced"))
    }

    /// Arm the next `syncStep1` for a document whose cycle did not complete,
    /// after the current backoff — then double it, capped.
    ///
    /// The retry keeps the chain alive. `startNetworkSync` returns
    /// without arming anything whenever it cannot start a cycle: the transport
    /// is down, a claim from an earlier cycle is still held, the document has
    /// no state vector to send, or the send itself throws. Before this both
    /// clients scheduled exactly one retry, so an attempt that hit any of those
    /// left the document unsynced with no timer and no pending retry — nothing
    /// to re-drive it short of a reconnect, a remote update, an explicit
    /// `startNetworkSync` or a process restart. Here the
    /// retry checks whether its attempt actually put a cycle in flight and
    /// re-arms itself when it did not, so an open document keeps trying at the
    /// capped backoff until it syncs.
    ///
    /// Idempotent: a retry already armed for the document wins, so the
    /// re-arm and a concurrent watchdog timeout cannot stack two chains.
    private func scheduleSyncRetry(_ documentId: String) {
        // The timer is created inside the same lock hold that records it, so
        // the retry cannot remove its own entry before that entry exists.
        lock.withLock {
            guard !isDestroyed, syncRetryTimers[documentId] == nil else { return }
            let delay = syncRetryBackoff[documentId] ?? syncRetryInitial
            syncRetryBackoff[documentId] = min(delay * 2, syncRetryMax)
            syncRetryTimers[documentId] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
                if Task.isCancelled { return }
                guard let self else { return }
                self.lock.withLock { _ = self.syncRetryTimers.removeValue(forKey: documentId) }
                // A closed document has nothing to re-sync; JS aborts the retry
                // on the same condition.
                guard self.documentManager.isOpen(documentId) else {
                    self.lock.withLock { _ = self.syncRetryBackoff.removeValue(forKey: documentId) }
                    return
                }
                // `explicit: false` — this is the client re-driving its own
                // cycle, not the caller taking over a `manual` document's
                // timing.
                await self.startNetworkSync(documentId: documentId, explicit: false)
                // A watchdog armed for this document is the evidence that a
                // cycle did go out; its own timeout then owns the next round.
                // Without one, and with the document still open and unsynced,
                // this attempt produced nothing and the chain has to re-arm.
                let armed = self.lock.withLock { self.syncWatchdogTimers[documentId] != nil }
                guard !armed,
                      self.documentManager.isOpen(documentId),
                      !self.documentManager.isSynced(documentId) else { return }
                self.scheduleSyncRetry(documentId)
            }
        }
    }

    /// Whether a stale-state reset is still running for this document.
    /// Mirrors JS's `yjsIdbResetInProgress` check in the open wait.
    func isStaleResetInProgress(_ documentId: String) -> Bool {
        lock.withLock { staleResetInProgress.contains(documentId) }
    }

    /// Record that server state reached a document in the current sync cycle.
    /// Mirrors JS `handleUpdate`'s `syncStep2ReceivedFor.add`.
    private func noteSyncStep2Received(_ documentId: String) {
        lock.withLock { _ = syncStep2ReceivedFor.insert(documentId) }
    }

    /// The current retry delay for a document, or `nil` when no cycle is armed.
    /// Internal — the #2664 tests assert the backoff doubles and is capped.
    func syncRetryBackoffForTest(_ documentId: String) -> TimeInterval? {
        lock.withLock { syncRetryBackoff[documentId] }
    }

    // MARK: - Stale local state recovery (#2664, C14)

    /// Record that a document arrived at open claiming a local copy it does not
    /// actually hold. Mirrors JS `openDocument`'s `suspectedStaleIdbDocs.add`.
    /// A pending create legitimately claims a local copy with an empty ydoc —
    /// nothing has been written yet — so it is never flagged.
    private func noteSuspectedStaleLocalState(_ documentId: String) {
        guard documentManager.claimedLocalCopyAtOpen(documentId),
              !documentManager.ydocHasData(documentId),
              !documentManager.isPendingCreate(documentId) else { return }
        logger.warn(
            "Local copy claimed but the document is empty; will re-sync from the server",
            documentId
        )
        lock.withLock { _ = suspectedStaleDocs.insert(documentId) }
    }

    /// A `syncComplete` arrived. Decide whether the cycle it ended delivered any
    /// server state, and recover when it did not for a document that claimed to
    /// hold local data. Mirrors the `receivedSyncStep2` branch of JS's
    /// `syncComplete` handler.
    ///
    /// Returns whether a reset was scheduled — a completion that needs another
    /// sync has not left the document with server state, and the caller must
    /// not report it to the app as a recovery.
    @discardableResult
    private func handleSyncCompleteStaleCheck(_ documentId: String) -> Bool {
        let shouldReset: Bool = lock.withLock {
            let receivedSyncStep2 = syncStep2ReceivedFor.remove(documentId) != nil
            if receivedSyncStep2 {
                // The server sent data, so the local state was not stale.
                suspectedStaleDocs.remove(documentId)
                return false
            }
            guard suspectedStaleDocs.remove(documentId) != nil else { return false }
            return staleResetInProgress.insert(documentId).inserted
        }
        guard shouldReset else { return false }

        logger.warn(
            "syncComplete carried no server state for a document claiming local data; "
            + "resetting local persistence and re-syncing",
            documentId
        )
        Task { [weak self] in
            guard let self else { return }
            defer { self.lock.withLock { _ = self.staleResetInProgress.remove(documentId) } }
            await self.documentManager.resetLocalPersistence(documentId: documentId)
            // The cycle that just ended may not have released its claim yet —
            // this runs ahead of `handleSyncComplete`. Releasing it here makes
            // the re-send independent of that ordering; the call is idempotent.
            self.documentManager.completePendingSyncOperation(documentId)
            // The ydoc is empty and its persistence is gone, so this syncStep1
            // carries an empty state vector and the server replies with the
            // full document.
            await self.startNetworkSync(documentId: documentId, explicit: false)
        }
        return true
    }

    /// Record a syncStep1 skipped because the transport is down, and answer
    /// whether this is the first skip for the document since the last connect —
    /// the caller logs only when it is.
    ///
    /// A session whose refresh the server rejects never reconnects, so the
    /// 350ms availability-retry loop would otherwise report the same skip about
    /// three times a second for as long as the document stays open.
    /// Bounding it to one line per document per connectivity transition keeps
    /// the first, diagnostic occurrence and drops the churn.
    @discardableResult
    internal func noteDisconnectedSyncSkip(_ documentId: String) -> Bool {
        lock.withLock { disconnectedSyncSkipReported.insert(documentId).inserted }
    }

    /// Re-arm the disconnected-skip report for every document. Called when the
    /// transport connects, so a later disconnection reports once more.
    internal func clearDisconnectedSyncSkipReports() {
        lock.withLock { disconnectedSyncSkipReported.removeAll() }
    }

    // MARK: - Awareness

    /// Set awareness state for a document (e.g. cursor position, selection, user info).
    ///
    /// Broadcasts the state to the server keyed by this client's
    /// `connectionId` (the wire key remote peers store the local state
    /// under — JS `sendAwarenessState` does the same) and emits a local
    /// `.awareness` delta event (`added` on the first set, `updated`
    /// after), mirroring JS `setLocalAwarenessState`.
    /// - Stability: production
    @available(*, deprecated, message: "The awareness frame is deprecated with the documents family: build on db3 (client.db3). It keeps answering until a later removal project. (api-surface-stability)")
    public func setAwareness(_ documentId: String, state: [String: JSONValue]) {
        let result = documentManager.setLocalAwarenessState(documentId, state: state)
        guard result.exists else { return }

        let localKey = connectionId
        if let frame = localAwarenessFrame(documentId: documentId, state: state) {
            Task {
                try? await wsManager.send(frame)
            }
        }

        eventEmitter.emit(AwarenessEvent(
            documentId: documentId,
            added: result.previousState == nil ? [localKey] : [],
            updated: result.previousState != nil ? [localKey] : [],
            removed: []
        ))
    }

    /// Build the outbound awareness frame for this client's local state.
    ///
    /// Wire format is `[clientId, state]` tuples, keyed by connectionId.
    /// (Previously Swift sent a bare `[state]`, which JS peers could not
    /// destructure.) `state` is the typed `[String: JSONValue]` shape;
    /// lower it back to the `Any` graph `JSONSerialization` needs.
    /// Encoding only fails on a value `JSONEncoder` rejects (a non-finite
    /// `.number`) — but publishing an empty state to every peer is a visible
    /// behavior change, not a no-op, so it is logged rather than swallowed.
    private func localAwarenessFrame(
        documentId: String,
        state: [String: JSONValue]
    ) -> String? {
        var stateAny: [String: Any] = [:]
        do {
            stateAny = try JSONCoding.jsonObject(from: state) as? [String: Any] ?? [:]
        } catch {
            logger.warn(
                "[awareness] \(documentId) state could not be encoded (\(error)); "
                    + "publishing an empty state to peers"
            )
        }
        let message: [String: Any] = [
            "type": "awareness",
            "documentId": documentId,
            "states": [[connectionId, stateAny]],
        ]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: message),
              let jsonString = String(data: jsonData, encoding: .utf8) else { return nil }
        return jsonString
    }

    /// Republish the local awareness state in response to the server's
    /// `refreshAwareness` request. Mirrors JS `handleAwarenessRefresh`: nothing
    /// to publish means nothing goes on the wire.
    private func rebroadcastLocalAwareness(documentId: String) async {
        guard let snapshot = documentManager.getAwarenessSnapshot(documentId),
              let localState = snapshot.localState else {
            logger.debug("[awareness] no local state to refresh for", documentId)
            return
        }
        guard let frame = localAwarenessFrame(documentId: documentId, state: localState) else { return }
        try? await wsManager.send(frame)
    }

    /// Remove awareness states for specific clients.
    ///
    /// Broadcasts `[clientId, null]` removal tuples to the server and emits
    /// a local `.awareness` delta event with the requested IDs in
    /// `removed`, mirroring JS `removeAwarenessStates`.
    /// - Stability: production
    @available(*, deprecated, message: "The awareness frame is deprecated with the documents family: build on db3 (client.db3). It keeps answering until a later removal project. (api-surface-stability)")
    public func removeAwareness(documentId: String, clientIds: [String]) {
        // Clearing our own wire key also clears the local state (JS parity).
        let removeLocal = clientIds.contains(connectionId)
        documentManager.removeAwarenessClients(
            documentId,
            clientIds: clientIds,
            removeLocal: removeLocal
        )

        // Send removal as [clientId, null] tuples
        let states: [[Any]] = clientIds.map { [$0, NSNull()] }
        let message: [String: Any] = [
            "type": "awareness",
            "documentId": documentId,
            "states": states,
        ]

        if let jsonData = try? JSONSerialization.data(withJSONObject: message),
           let jsonString = String(data: jsonData, encoding: .utf8) {
            Task {
                try? await wsManager.send(jsonString)
            }
        }

        // JS emits the full requested list in `removed` (not just the IDs
        // that were actually present) — mirror that.
        eventEmitter.emit(AwarenessEvent(
            documentId: documentId,
            added: [],
            updated: [],
            removed: clientIds
        ))
    }

    /// Get all awareness states for a document (local + remote).
    /// Returns a dictionary keyed by client ID.
    /// - Stability: production
    /// - Serves: inbound awareness
    @available(*, deprecated, message: "Awareness is a Yjs document feature with no db3 counterpart: build on db3 (client.db3). It keeps answering until a later removal project. (api-surface-stability)")
    public func getAwarenessStates(documentId: String) -> [String: [String: JSONValue]] {
        guard let snapshot = documentManager.getAwarenessSnapshot(documentId) else { return [:] }
        var states = snapshot.remoteStates
        if let localState = snapshot.localState {
            states[connectionId] = localState
        }
        return states
    }

    // MARK: - HTTP API (typed escape hatches)

    /// Call an endpoint the client does not wrap, decoding the response into
    /// your own `Decodable` type.
    ///
    /// Same authentication, token refresh, 401 retry, and error mapping the
    /// wrapped endpoints get, with the response decoded into a real Swift type.
    ///
    /// ```swift
    /// struct Health: Decodable { let ok: Bool }
    /// let health: Health = try await client.request(method: .get, path: "/health")
    /// ```
    ///
    /// Throws `HttpError` on a non-2xx status (with the server's `code` /
    /// `message` extracted), and on a 2xx response whose body is empty or
    /// does not decode as `Response`. Use ``requestJSON(method:path:body:options:)``
    /// when the shape is genuinely dynamic, and
    /// ``requestData(method:path:body:options:)`` for bytes.
    /// - Stability: production
    public func request<Body: Encodable & Sendable, Response: Decodable & Sendable>(
        method: HTTPMethod,
        path: String,
        body: Body,
        options: RequestOptions? = nil
    ) async throws -> Response {
        try await gatedTransport.request(method: method, path: path, body: body, options: options)
    }

    /// No request body. (A `Body?` of `nil` cannot infer `Body`, so the
    /// no-body form is its own overload — same as on `Transport`.)
    /// - Stability: production
    public func request<Response: Decodable & Sendable>(
        method: HTTPMethod,
        path: String,
        options: RequestOptions? = nil
    ) async throws -> Response {
        try await gatedTransport.request(method: method, path: path, options: options)
    }

    /// Call an endpoint whose response shape you do not want to model, and
    /// get a `JSONValue` back rather than an `Any` graph.
    ///
    /// Use this when the response really is dynamic: `JSONValue` carries the
    /// same information an `Any` graph would but is `Codable`,
    /// `Sendable`, and `Equatable`, so it crosses concurrency boundaries and
    /// re-encodes losslessly. Returns `nil` for a 2xx response with an empty
    /// body or a JSON `null`; a malformed body throws.
    ///
    /// ```swift
    /// let me = try await client.requestJSON(method: .get, path: "/me")
    /// let userId = me?["userId"]?.stringValue
    /// ```
    ///
    /// Note the number rule described on ``JSONValue``: every JSON number
    /// decodes as `Double`, so integers beyond 2^53 lose precision. Model
    /// those fields with a typed struct and ``request(method:path:options:)``.
    /// - Stability: production
    public func requestJSON<Body: Encodable & Sendable>(
        method: HTTPMethod,
        path: String,
        body: Body,
        options: RequestOptions? = nil
    ) async throws -> JSONValue? {
        try await gatedTransport.requestOptional(method: method, path: path, body: body, options: options)
    }

    /// No request body.
    /// - Stability: production
    public func requestJSON(
        method: HTTPMethod,
        path: String,
        options: RequestOptions? = nil
    ) async throws -> JSONValue? {
        try await gatedTransport.requestOptional(method: method, path: path, options: options)
    }

    /// Send and receive raw bytes — file uploads and downloads.
    ///
    /// Returns the response bytes **untouched** with the status, and does not throw on a non-2xx
    /// status (inspect the returned status). Takes `RequestOptions`, so a
    /// timeout and custom headers are both available.
    /// - Stability: production
    public func requestData(
        method: HTTPMethod,
        path: String,
        body: Data? = nil,
        options: RequestOptions? = nil
    ) async throws -> (Data, Int) {
        try await gatedTransport.requestData(method: method, path: path, body: body, options: options)
    }

    // MARK: - Configuration

    /// The API base URL this client was configured with.
    public var apiUrl: String { options.apiUrl }

    /// The app id this client was configured with.
    public var appId: String { options.appId }

    /// The global-admin app id this client was configured with.
    public var globalAdminAppId: String { options.globalAdminAppId }

    /// Set log level
    /// - Stability: production
    public func setLogLevel(_ level: LogLevel) {
        logger.setLevel(level)
    }

    // `BlobManager` is an actor (#2172), so reading and writing its upload
    // concurrency are both effectful. The read is an `async` property rather
    // than a synchronous one: a synchronous snapshot would answer from a
    // stale image.

    /// Set blob upload concurrency, returning once the setting is in effect.
    /// - Stability: production
    public func setBlobUploadConcurrencyAsync(_ value: Int) async {
        await blobManager.setUploadConcurrency(value)
    }

    /// The app-wide maximum number of concurrent blob uploads.
    public var blobUploadConcurrency: Int {
        get async { await blobManager.getUploadConcurrency() }
    }

    // MARK: - Offline Data

    /// Remove all locally stored document data. Every db3 copy
    /// `client.db3.stored()` lists goes too, except one this client is
    /// subscribed to (or holds open) and, with `onlySynced`, one with unsent
    /// writes or still being created; each removed copy fires
    /// `Db3EvictedEvent` with `reason: .explicit`. A db3 that lives only on
    /// this device is kept, in either form: only `client.db3.delete`,
    /// `logout(wipeLocal: true)` and a `revokeOfflineGrant` with `wipeLocal`
    /// remove it. The read cache and the local
    /// copies of blobs are cleared; queued uploads are not.
    /// - Stability: production
    public func evictAllLocal(options: EvictAllLocalOptions = EvictAllLocalOptions()) async {
        // Everything removed is the user's who asked: it stops once another is signed in.
        let (user, identity) = (recordLogUser(), _db3Lifecycle.currentIdentity)
        let ended: @Sendable () -> Bool = { [weak self] in
            guard let self else { return true }
            return self._db3Lifecycle.currentIdentity != identity || self.recordLogUser() != user
        }
        let db3Rows = documentManager.getMetadataIndex().values.filter {
            $0.documentFormat == RecordLogTransport.documentFormat
        }
        // #5155 — the sweep evicts what can be re-synced, never what exists only here.
        var keep = Set(db3Rows.filter { $0.localOnly == true }.map(\.documentId))
        // The db3 copies go through the db3 lifecycle, which unbinds each
        // before its purge; those it keeps keep their rows too.
        do {
            guard let kept = try await _db3Lifecycle.evictAllStored(force: !options.onlySynced) else {
                logger.log("[evict] evictAllLocal stopped: the signed-in user changed while it ran")
                return
            }
            keep.formUnion(kept)
        } catch {
            logger.warn("[evict] every db3 is kept: the stored db3s could not be listed:", error.localizedDescription)
            keep.formUnion(db3Rows.map(\.documentId))
        }
        if options.onlySynced {
            // One document at a time: clearing the store whole would take
            // pending creates this session has not loaded.
            for documentId in documentManager.getMetadataIndex().keys where !keep.contains(documentId) {
                let openDb3 = documentManager.isOpen(documentId)
                    && documentManager.documentFormat(documentId) == RecordLogTransport.documentFormat
                if ended() { break }
                if openDb3 || _db3Lifecycle.isSubscribed(documentId) || documentManager.hasUnsyncedLocalChanges(documentId) {
                    logger.debug("[evict]", documentId, "— kept by the sweep")
                    keep.insert(documentId)
                    continue
                }
                // A db3 the pass above did not keep has no copy left to purge.
                await documentManager.evictLocalData(
                    documentId: documentId, ifUnconfirmedSince: nil, sessionEnded: ended, purgingStore: false
                )
            }
        } else {
            await documentManager.evictAllLocalData(keeping: keep, keepingOpenDb3s: true, sessionEnded: ended)
        }
        if ended() {
            logger.log("[evict] evictAllLocal stopped: the signed-in user changed while it ran")
            return
        }
        await clearSharedCaches()
        // #3764 — the same rule one level up: a wipe takes the rows every
        // refused belief was read from.
        for documentId in lock.withLock({ Array(formatRefusedDocuments.keys) }) where !keep.contains(documentId) {
            clearFormatRefusal(documentId, reason: "evicted (all)")
        }
    }

    /// The same as `evictAllLocal()`: `force` is ignored.
    /// - Stability: production
    @available(*, deprecated, message: "`force` is ignored. Use evictAllLocal(), or evictAllLocal(options:) with onlySynced to keep unsent writes.")
    public func evictAllLocal(force: Bool) async {
        await evictAllLocal()
    }

    /// Get offline info for a document
    /// - Stability: production
    /// - Serves: inbound subscribe
    @available(*, deprecated, message: "Documents are deprecated: for a db3 use client.db3.state(_:). It keeps answering until a later removal project. (api-surface-stability)")
    public func getOfflineInfo(_ documentId: String) -> [String: Any] {
        return [
            "hasLocalCopy": hasLocalCopy(documentId),
            "isSynced": isSynced(documentId),
        ]
    }

    /// Documents per page of the whole-scope `syncMetadata` walk. The server
    /// caps `limit` at 100 (`parseListLimitParam`), so asking for more buys
    /// nothing.
    static let syncMetadataPageSize = 100

    /// One page of the whole-scope `syncMetadata` walk: `GET
    /// /me/owned-documents` or `GET /me/shared-documents`, the pair that
    /// replaced the legacy `GET /documents` union list. An ids sync asks the
    /// owned list for `fields=ids`, as js-bao does; the shared list takes no
    /// such option. A scoped sync does not come through here — it asks about
    /// its document by path (`documentMetadataPath`). `internal` for unit
    /// testing.
    static func syncMetadataPagePath(owned: Bool, payloadType: String?, cursor: String?) -> String {
        var query = URLQuery()
        if owned, payloadType == "ids" { query.append("fields", "ids") }
        query.append("limit", syncMetadataPageSize)
        if let cursor, !cursor.isEmpty { query.append("cursor", cursor) }
        return "/me/\(owned ? "owned" : "shared")-documents\(query.queryString)"
    }

    /// The single-document fetch a scoped sync answers from, mirroring
    /// js-bao's `GET /documents/${documentId}`. `internal` for unit testing.
    static func documentMetadataPath(documentId: String) -> String {
        "/documents/\(URLEncoding.encodeComponent(documentId))"
    }

    /// Lower one server document row to the `[String: Any]` shape
    /// `DocumentManager.handleServerDocuments` reads. `nil` for anything that
    /// is not a JSON object, which the caller ignores. This is the one seam
    /// left between the typed transport and the manager's untyped rows; a
    /// later change removes it when it retypes them. `internal` for unit testing.
    static func documentRow(_ value: JSONValue?) -> [String: Any]? {
        guard case .object(let fields)? = value else { return nil }
        return fields.mapValues { $0.toAny() }
    }

    /// A listing: every element must be an object, else the whole answer is
    /// ignored. `internal` for unit testing.
    static func documentRows(_ value: JSONValue?) -> [[String: Any]]? {
        guard case .array(let items)? = value else { return nil }
        var rows: [[String: Any]] = []
        rows.reserveCapacity(items.count)
        for item in items {
            guard let row = documentRow(item) else { return nil }
            rows.append(row)
        }
        return rows
    }

    /// Sync metadata. With no options, refreshes the user's whole document
    /// scope — the documents they own plus the ones shared with them, each
    /// list read to the end. A failed request throws and changes nothing.
    /// `options.documentId` restricts to one doc;
    /// `options.payloadType` (`"ids"` | `"full"`) controls the wire
    /// shape; `options.background` runs without blocking. Matches
    /// js-bao's `syncMetadata(opts)` shape.
    ///
    /// Both scopes evict by default (`options.authoritative`): a whole-scope
    /// listing removes the cached documents it does not mention, and a
    /// single-document sync removes its target when the server answers that
    /// the document is gone. That is how a document deleted — or revoked —
    /// while this client was offline leaves the device.
    /// - Stability: production
    /// - Serves: inbound subscribe
    @available(*, deprecated, message: "Document metadata sync has no db3 counterpart; client.db3.listMine and client.db3.stored list db3s: build on db3 (client.db3). It keeps answering until a later removal project. (api-surface-stability)")
    public func syncMetadata(
        options: SyncMetadataOptions = SyncMetadataOptions()
    ) async throws {
        if options.background == true {
            // Fire-and-forget; caller wants the sync to run but doesn't
            // want to await its completion.
            Task { [weak self] in
                guard let self = self else { return }
                try? await self.runSyncMetadata(options)
            }
            return
        }
        try await runSyncMetadata(options)
    }

    /// The body of `syncMetadata`, shared by the awaited and the background
    /// call.
    ///
    /// The answer is about the user signed in when the sync started. Every
    /// write after a fetch first checks that user is still signed in, so a
    /// sync that outlives a logout or a user switch writes nothing. The check
    /// travels into the merge too, which suspends between rows: the document
    /// manager asks it again for every row it writes and every document it
    /// evicts.
    private func runSyncMetadata(_ options: SyncMetadataOptions) async throws {
        let session = currentMetadataSession
        let sessionEnded = { [weak self] in self?.currentMetadataSession != session }

        if let documentId = options.documentId, !documentId.isEmpty {
            try await syncOneDocumentMetadata(
                documentId: documentId, options: options, sessionEnded: sessionEnded
            )
            return
        }

        // The app root is not part of the owned list unless asked for, so its
        // absence from the scope is not news. Only the documents cached before
        // the walk starts may be evicted, each still carrying the stamp it had
        // then: the walk spans several round trips, and a document confirmed
        // while it runs can be absent from a page that had already gone by.
        var retainIds: Set<String> = []
        if let rootDocId = currentRootDocId { retainIds.insert(rootDocId) }
        let candidates = documentManager.evictionCandidateSnapshot(
            seenIds: [], retainIds: retainIds
        )
        let levelsSince = documentManager.startLevelRead()
        let listing = try await fetchWholeScopeListing(
            payloadType: options.payloadType, sessionEnded: sessionEnded
        )
        guard let listing, let docs = Self.documentRows(.array(listing)), !sessionEnded() else {
            return
        }
        let lowered = await documentManager.handleServerDocuments(
            docs,
            authoritative: Self.listingIsAuthoritative(options),
            retainIds: retainIds,
            evictOnly: candidates,
            levelsSince: levelsSince,
            directGrantsOnly: true,
            sessionEnded: sessionEnded
        )
        await documentManager.confirmLowerLevels(lowered, sessionEnded: sessionEnded)

        // An ids listing does not authorize an eviction by itself (see
        // `listingIsAuthoritative`), so it defers to a per-document check
        // rather than skipping eviction altogether — js-bao's ids branch
        // (`src/client/JsBaoClient.ts`).
        guard options.payloadType == "ids", options.authoritative != false else { return }
        var seenIds: Set<String> = []
        for doc in docs {
            if let documentId = doc["documentId"] as? String { seenIds.insert(documentId) }
        }
        await verifyThenEvictUnlistedDocuments(seenIds: seenIds, sessionEnded: sessionEnded)
    }

    /// The caller's whole document scope: `GET /me/owned-documents` and `GET
    /// /me/shared-documents`, each followed to exhaustion, concatenated and
    /// deduplicated by id (the owned row wins). Mirrors js-bao's whole-scope
    /// `syncMetadata`.
    ///
    /// A failed request throws. Anything else short of reaching the end of
    /// both lists returns `nil`, which syncs nothing: a page that is not the
    /// `{ items, hasMore, nextCursor }` envelope, a page that says more rows
    /// remain but gives no cursor, a cursor already followed (a list that
    /// cycles never ends), or a session that ended mid-walk. There is no page
    /// budget: a valid list is followed however long it is. A listing that saw
    /// only the owned half would read every shared document as evictable.
    private func fetchWholeScopeListing(
        payloadType: String?,
        sessionEnded: () -> Bool
    ) async throws -> [JSONValue]? {
        var union: [JSONValue] = []
        var unionIds: Set<String> = []

        for owned in [true, false] {
            var cursor: String? = nil
            var followedCursors: Set<String> = []

            while true {
                guard !sessionEnded() else { return nil }
                let page: JSONValue = try await gatedTransport.request(
                    method: .get,
                    path: Self.syncMetadataPagePath(
                        owned: owned, payloadType: payloadType, cursor: cursor
                    )
                )
                guard let items = page["items"]?.arrayValue else { return nil }
                for item in items {
                    if let documentId = item["documentId"]?.stringValue,
                       !unionIds.insert(documentId).inserted {
                        continue
                    }
                    union.append(item)
                }

                guard let next = page["nextCursor"]?.stringValue, !next.isEmpty else {
                    guard page["hasMore"]?.boolValue != true else { return nil }
                    break
                }
                guard followedCursors.insert(next).inserted else { return nil }
                cursor = next
            }
        }
        return union
    }

    /// Sync one document's metadata, which is the call an app makes to ask
    /// whether a document it has cached is still theirs.
    ///
    /// Authoritative for that one row unless `options.authoritative == false`:
    /// a 404 (deleted) or 403 (access revoked) is the server saying the
    /// document is gone, and the row leaves the local index with a `deleted`
    /// metadata event. Any other failure is a failed sync and propagates —
    /// only an answer evicts. The `payloadType` does not change this: the
    /// client verifies the target against the server either way, so an ids
    /// payload defers the eviction rather than disabling it. Mirrors js-bao's
    /// `syncMetadata({ scope: "single", documentId })`.
    ///
    /// The eviction carries the metadata stamp the row had before the request
    /// went out, as the ids branch does: a `docMetadata` frame or a listing
    /// confirming this document while the GET is in flight is newer news than
    /// the denial coming back, so the eviction is abandoned rather than
    /// deleting the row — and the CRDT snapshot — the confirmation just wrote.
    private func syncOneDocumentMetadata(
        documentId: String,
        options: SyncMetadataOptions,
        sessionEnded: () -> Bool
    ) async throws {
        let candidate = documentManager.evictionCandidate(for: documentId)
        let levelsSince = documentManager.startLevelRead()
        var row: [String: Any]?
        do {
            let answer: JSONValue? = try await gatedTransport.requestOptional(
                method: .get, path: Self.documentMetadataPath(documentId: documentId)
            )
            // An answer that is not a document row says nothing either way,
            // and nothing is what it is allowed to do.
            guard let fetched = Self.documentRow(answer) else { return }
            row = fetched
        } catch {
            guard Self.isAccessLostError(error) else { throw error }
            row = nil
        }

        guard !sessionEnded() else { return }
        if let row {
            await documentManager.handleServerDocuments([row], levelsSince: levelsSince, sessionEnded: sessionEnded)
            return
        }
        guard options.authoritative != false else { return }
        await documentManager.handleServerDocumentAbsent(
            documentId, ifUnconfirmedSince: candidate, sessionEnded: sessionEnded
        )
    }

    /// Ask the server about each cached document an ids listing did not
    /// mention, and evict the ones it no longer has.
    ///
    /// The listing itself proves nothing — an id list can be partial, and
    /// deleting on the strength of one would take out documents the server
    /// still has. So the eviction is deferred to a per-document `GET
    /// /documents/{id}`, and only a 404 / 403 removes a row. Mirrors js-bao's
    /// ids branch (`src/client/JsBaoClient.ts`).
    ///
    /// The candidates carry the metadata stamp they had before the checks
    /// started, so a document confirmed by some other path while this runs is
    /// not evicted on the strength of a stale decision.
    private func verifyThenEvictUnlistedDocuments(
        seenIds: Set<String>,
        sessionEnded: () -> Bool
    ) async {
        guard !sessionEnded() else { return }
        var retainIds: Set<String> = []
        // The app root is not part of the user's document listing, so its
        // absence from one is not news.
        if let rootDocId = currentRootDocId { retainIds.insert(rootDocId) }

        let candidates = documentManager.evictionCandidateSnapshot(
            seenIds: seenIds, retainIds: retainIds
        )
        for candidate in candidates {
            let documentId = candidate.documentId
            let levelsSince = documentManager.startLevelRead()
            do {
                let answer: JSONValue? = try await gatedTransport.requestOptional(
                    method: .get, path: Self.documentMetadataPath(documentId: documentId)
                )
                guard !sessionEnded() else { return }
                guard let row = Self.documentRow(answer) else { continue }
                await documentManager.handleServerDocuments([row], levelsSince: levelsSince, sessionEnded: sessionEnded)
            } catch {
                guard !sessionEnded() else { return }
                guard Self.isAccessLostError(error) else { continue }
                await documentManager.handleServerDocumentAbsent(
                    documentId, ifUnconfirmedSince: candidate, sessionEnded: sessionEnded
                )
            }
        }
    }

    /// Whether an error is the server saying "this document is not yours any
    /// more" — a 404 (deleted) or a 403 (access revoked). Those are the only
    /// answers a sync may delete a local row on; anything else (a 500, an
    /// unreachable network) is a failed request that proves nothing. Mirrors
    /// js-bao's 404/403 check. `internal` for unit testing.
    static func isAccessLostError(_ error: Error) -> Bool {
        if let httpError = error as? HttpError {
            return httpError.status == 404 || httpError.status == 403
        }
        if let jsBaoError = error as? JsBaoError {
            return jsBaoError.code == .notFound || jsBaoError.code == .accessDenied
        }
        let message = String(describing: error)
        return message.contains("HTTP 404") || message.contains("HTTP 403")
            || message.contains("status: 404") || message.contains("status: 403")
    }

    /// Whether a whole-scope `syncMetadata` listing may evict local documents
    /// it does not mention on its own. Mirrors js-bao's upsert rule
    /// (`authoritative && payloadType !== "ids"`, `src/client/JsBaoClient.ts`):
    /// authoritative by default, but never for an ids-only payload — which
    /// *defers* its evictions to a per-document check
    /// (`verifyThenEvictUnlistedDocuments`) rather than skipping them. A
    /// single-document sync never reaches here: it has its own scope
    /// (`syncOneDocumentMetadata`), authoritative for its target row alone.
    /// `internal` for unit testing.
    static func listingIsAuthoritative(_ options: SyncMetadataOptions) -> Bool {
        if options.authoritative == false { return false }
        if options.documentId != nil { return false }
        if options.payloadType == "ids" { return false }
        return true
    }

    // MARK: - Analytics

    // The analytics queue became an `actor` in #1993 Phase D3, so its work is
    // `async` and each member below does it on the caller's task. They carry
    // the `Async` suffix because they arrived as twins of synchronous members
    // that #2367 then removed; see `AnalyticsAPI` for why the twins took a
    // distinct name instead of being same-name `async` overloads.

    /// Log an analytics event, returning once it is buffered.
    /// - Stability: production
    public func logAnalyticsEventAsync(_ event: [String: Any]) async {
        guard let prepared = analyticsQueue.prepared(event) else { return }
        await analyticsQueue.logEvent(prepared)
    }

    /// Flush pending analytics events, returning once the batch has reached the
    /// socket (or, on a send failure, once it has been re-buffered and
    /// persisted).
    /// - Stability: production
    public func flushAnalyticsAsync() async {
        await analyticsQueue.flushAndWait()
    }

    /// Override the plan field on all subsequent analytics events, returning
    /// once the override is in effect.
    /// - Stability: production
    public func setAnalyticsPlanOverrideAsync(_ plan: String?) async {
        await analyticsQueue.setPlanOverride(plan)
    }

    /// Override the app version field on all subsequent analytics events,
    /// returning once the override is in effect.
    /// - Stability: production
    public func setAnalyticsAppVersionOverrideAsync(_ version: String?) async {
        await analyticsQueue.setAppVersionOverride(version)
    }

    // MARK: - Analytics session lifecycle (#963)

    /// Log a `session_end` event carrying the session duration. Idempotent
    /// via `sessionEndLogged` so overlapping triggers (background
    /// notification + `destroy()`) only emit once. Mirrors js-bao's
    /// `logSessionEndEvent`.
    ///
    /// `async` since #1993 Phase D3 so the callers that must not lose the event
    /// — `destroy()` above all — can await it landing in the buffer before the
    /// final flush drains it.
    private func logSessionEndEvent(reason: String) async {
        guard options.analyticsAutoEvents.sessionEnd else { return }
        let start: Date? = lock.withLock {
            if sessionEndLogged { return nil }
            sessionEndLogged = true
            return sessionStartAt
        }
        guard let start else { return }

        let durationMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
        await analyticsQueue.logEvent(
            AnalyticsEventInput(
                action: "session_end",
                feature: "session",
                context_json: .object([
                    "reason": .string(reason),
                    "duration_ms": .number(Double(durationMs)),
                ])
            )
        )
    }

    /// Register app-lifecycle observers so analytics flush + `session_end`
    /// fire when iOS backgrounds or terminates the app. UIKit-only; a
    /// no-op on Linux / macOS-CLI builds where the import is unavailable.
    private func registerLifecycleObservers() {
        #if canImport(UIKit)
        let center = NotificationCenter.default
        let background = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            // One task for both steps, so the `session_end` event is in the
            // buffer before the flush drains it.
            Task {
                await self.logSessionEndEvent(reason: "background")
                await self.analyticsQueue.flushAndWait()
            }
            // #7028 — what the reporter holds is posted on its own.
            Task { await self.performanceReporterEnteredBackground() }
        }
        let terminate = center.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task {
                await self.logSessionEndEvent(reason: "destroy")
                await self.analyticsQueue.flushAndWait()
            }
        }
        // returnActive (#963): app foregrounded after inactivity. Mirrors
        // js-bao's `triggerReturnActiveEvent("visibility")` on the page
        // becoming `visible` — `didBecomeActive` is the UIKit analog.
        let foreground = center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.triggerReturnActiveEvent(trigger: "didBecomeActive")
        }
        lock.withLock {
            lifecycleObservers = [background, terminate, foreground]
        }
        #endif
    }

    /// Remove any registered lifecycle observers. Safe to call multiple
    /// times; clears the stored tokens.
    private func removeLifecycleObservers() {
        let observers = lock.withLock { () -> [NSObjectProtocol] in
            let current = lifecycleObservers
            lifecycleObservers = []
            return current
        }
        #if canImport(UIKit)
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
        #else
        _ = observers
        #endif
    }

    // MARK: - WebSocket auth recovery (#2637)

    /// Watch for a token landing from *any* path. When a handshake refresh
    /// failed for connectivity reasons the recovery leaves the transport's
    /// backoff running, and that backoff is capped around five minutes — so a
    /// refresh that succeeds elsewhere (typically an HTTP request's reactive
    /// refresh once connectivity returns) is the signal to reconnect now
    /// instead of sitting out the remainder. `AuthSuccessEvent` is emitted from
    /// `AuthController.applyToken`, which every successful refresh goes
    /// through. JS parity: the client's `auth-success` handler calls
    /// `handleAuthRefreshRecovered`.
    private func registerWsAuthRecoveryObserver() {
        let sub = eventEmitter.subscribe(AuthSuccessEvent.self) { [weak self] _ in
            guard let self else { return }
            Task { await self.wsAuthRecovery.handleAuthRefreshRecovered(host: self) }
        }
        lock.withLock { wsAuthRecoverySubscription = sub }
    }

    /// Cancel the auth-recovery observer. Safe to call multiple times.
    private func removeWsAuthRecoveryObserver() {
        let sub = lock.withLock { () -> EventSubscription? in
            let current = wsAuthRecoverySubscription
            wsAuthRecoverySubscription = nil
            return current
        }
        sub?.cancel()
    }

    // MARK: - Per-feature analytics auto-events (#963)

    /// Subscribe to the emitter events that drive the per-feature auto-events:
    /// auth success → `dailyAuth`, blob lifecycle → `blobUploads`, and
    /// commit-failure → `syncErrors`. Mirrors how js-bao hooks
    /// `triggerDailyAuthAutoEvent` from `emitAuthSuccess` and the blob/sync
    /// emitters. `returnActive` is wired separately via the UIKit
    /// `didBecomeActive` notification in `registerLifecycleObservers`.
    private func registerAnalyticsAutoEventObservers() {
        let auto = options.analyticsAutoEvents
        var subs: [EventSubscription] = []

        // dailyAuth — first successful auth of the calendar day. js-bao fires
        // `triggerDailyAuthAutoEvent()` from `emitAuthSuccess`; the Swift
        // analog is the `authSuccess` emitter event from AuthController.
        if auto.dailyAuth {
            subs.append(eventEmitter.subscribe(AuthSuccessEvent.self) { [weak self] _ in
                self?.triggerDailyAuthAutoEvent()
            })
        }

        // syncErrors — a pending-create commit failed. js-bao calls
        // `maybeLogSyncErrorEvent(documentId, reason)` from its outbound-sync
        // failure paths; the Swift analog with a stable surface is the
        // `documentCreateCommitFailed` emitter event.
        if auto.syncErrorsEnabled {
            subs.append(eventEmitter.subscribe(DocumentCreateCommitFailedEvent.self) { [weak self] event in
                self?.maybeLogSyncErrorEvent(documentId: event.documentId, reason: event.reason ?? "commit_failed")
            })
        }

        // blobUploads — start/success/failure, each one-shot per upload.
        // js-bao gates on `blobUploads.{start,success,failure}` and dedupes
        // by queueId/blobId. Success and failure follow the blob emitter
        // events; start follows the blob manager's attempts, because a document
        // upload's first attempt emits no progress event.
        if auto.blobUploadsStart {
            blobUploadAttempts.handler = { [weak self] start in
                self?.handleBlobUploadStarted(start)
            }
        }
        if auto.blobUploadsSuccess {
            subs.append(eventEmitter.subscribe(BlobUploadCompletedEvent.self) { [weak self] event in
                self?.handleBlobUploadComplete(event)
            })
        }
        if auto.blobUploadsFailure {
            subs.append(eventEmitter.subscribe(BlobUploadFailedEvent.self) { [weak self] event in
                self?.handleBlobUploadFailed(event)
            })
        }

        lock.withLock {
            analyticsEventSubscriptions = subs
        }
    }

    /// Bring the connection in line with a token that was just applied — the
    /// Swift equivalent of the JS client's `applyTokenEffects` tail.
    ///
    /// Three cases, split on the socket there is:
    ///
    ///  - **Another user's**, open or still connecting. End it and connect as
    ///    this user (`WebSocketManager.applyToken`), whatever
    ///    `autoNetwork` says: it is a connection the app already has under way.
    ///  - **Open.** Re-authenticate it with the new token rather than tearing
    ///    it down (`reauthenticate`).
    ///  - **Closed.** Connect. Every no-token→token transition connects in JS,
    ///    whatever produced the token — magic link, OTP, passkey, OAuth, a
    ///    manual `setToken`, a successful HTTP refresh. Before #2657 only the
    ///    causes Swift classified as interactive sign-ins reconnected, so an
    ///    app driving its own auth sat signed-in and offline.
    ///
    /// `bootstrapToken` deliberately does not come through here: the
    /// constructor token is not a sign-in, and init runs its own auto-connect
    /// behind the reachability gate.
    private func handleTokenApplied(token: String, previous: String?) {
        // A different user is signing in. The whole-scope reconciliation's
        // staleness window was spent walking the previous user's documents and
        // says nothing about this one's, so the next connect must walk again
        // rather than skip (#2852). Mirrors js-bao's `applyTokenEffects`, which
        // re-arms it on the same user change.
        //
        // A missing previous user counts as a change: signing out and back in
        // as somebody else arrives here as `previous == nil`, because the token
        // was cleared in between, and that pair is the ordinary account switch.
        // `DocumentsAPI` also checks the signed-in user against the one its
        // schedule was set for, which covers the sign-out this handler is not
        // told about at all.
        if previous.flatMap(Self.userId(ofToken:)) != Self.userId(ofToken: token) {
            _documents?.resetScopeReconcileSchedule()
            endMetadataSession()
        }
        // The destroyed check lives inside the Task, not here: this runs inline
        // on whatever thread applied the token, and taking the client's
        // non-recursive lock on that thread is what the #2657 review flagged as
        // a deadlock risk. The Task has no such constraint.
        let task = Task { [weak self] in
            guard let self, !self.lock.withLock({ self.isDestroyed }) else { return }
            // A token ends the `.offline` an explicit `unlockOffline()` set,
            // as a reachability restore does: the mode it replaced is put
            // back before connecting. An app's own pin is not touched.
            self.restoreModeBeforeUnlock(reason: "token_applied")
            // Open counts from the socket's open, not from the server's
            // `ready` (#5578): the server holds a token pushed before it.
            switch await self.wsManager.applyToken(token) {
            case .settled:
                break
            case .authenticate(let socket):
                await self.reauthenticate(socket, with: token)
            case .notOpen:
                await self.connectForAppliedToken(token: token, previous: previous)
            }
        }
        pendingTokenConnect.store(task)
    }

    /// Wait for the socket work the last applied token started, if any.
    ///
    /// The hook itself is synchronous — it runs inside `applyToken` — so the
    /// socket work is a `Task`. The sign-in entry points that used to
    /// `await connect()` inline (`handleOAuthCallback`, `handleAppleCallback`)
    /// await that Task instead, so they still return with the connection
    /// attempt finished rather than merely scheduled; a caller that sends
    /// immediately after signing in would otherwise race it.
    private func awaitPendingTokenConnect() async {
        await pendingTokenConnect.value?.value
    }

    /// Open the socket for a token that just landed on a disconnected client.
    ///
    /// Gated on a live client — a token arriving after `destroy()` (a late
    /// refresh, or an app that kept the reference) must not reopen a socket
    /// over closed storage — and the automatic connect is gated the same way
    /// the init auto-connect is (`autoNetwork` + `networkingAllowed()`), except
    /// that an app that opted out of automatic networking and called
    /// `setShouldConnect(true)` has asked for this connect: its own attempt
    /// stopped for want of a token, and nothing else would make another.
    ///
    /// A token where there was none also re-arms `shouldConnect`, which a
    /// `logout()` (or an explicit `disconnect()`) left false; since
    /// `connect()` does not override that flag, so without the re-arm a
    /// re-login would sign the user in and never reconnect. A token REPLACING
    /// another does not re-arm — a refresh must not revive a connection the
    /// app deliberately took down, which is also where JS stops (its
    /// `shouldConnect = true` is likewise gated on `!hadToken`).
    ///
    /// The re-arm runs BEFORE the `autoNetwork` / `networkingAllowed()` gates,
    /// as JS does (`applyTokenEffects` sets `shouldConnect = true`, then
    /// computes `canConnect`). The flag is the app's standing intent, not this
    /// connect attempt: gating the re-arm on automatic networking left an
    /// `autoNetwork: false` client permanently down after a re-login, because
    /// its own explicit `connect()` then aborts on `shouldConnect == false`.
    /// The offline mode is the same story — the mode gates connecting, and
    /// going back online restores the socket from the flag.
    ///
    /// The re-arm is bracketed by "is this still the current token?": this runs
    /// on a detached task, so a `logout()` can land in between, and re-arming
    /// then would turn auto-reconnect back on against an explicit logout. The
    /// check is repeated after the flag is set, because the logout can also
    /// land during that hop; losing that race costs one flag write, which is
    /// then put back.
    private func connectForAppliedToken(token: String, previous: String?) async {
        guard !lock.withLock({ isDestroyed }) else { return }
        guard authController.getToken() == token else { return }

        if previous == nil {
            await wsManager.setShouldConnectFlag(true)
            guard authController.getToken() == token else {
                await wsManager.setShouldConnectFlag(false)
                return
            }
        }

        // Read after the token was applied: a `setShouldConnect(true)` that is
        // not seen here finds the token and connects itself.
        guard options.autoNetwork || lock.withLock({ appAskedForConnection }),
              networkingAllowed() else { return }
        guard !wsManager.isConnected else { return }

        // A connect already in flight lands on its own — stacking a second one
        // on it only races the first — but the callers that await this hook
        // (`handleOAuthCallback`, `handleAppleCallback`) promise to return with
        // the attempt FINISHED. `wsManager.connect()` resolves as a secondary
        // waiter on the running attempt rather than opening a second socket, so
        // calling it unconditionally keeps that promise without stacking
        // anything.
        try? await wsManager.connect()
    }

    private func removeAnalyticsAutoEventObservers() {
        blobUploadAttempts.handler = nil
        let subs = lock.withLock { () -> [EventSubscription] in
            let current = analyticsEventSubscriptions
            analyticsEventSubscriptions = []
            return current
        }
        for sub in subs { sub.cancel() }
    }

    /// Resolve the current user's ULID for analytics, or `nil` when
    /// unauthenticated. Mirrors js-bao's `resolveAnalyticsUserUlid`.
    private func resolveAnalyticsUserUlid() -> String? {
        authController.getUserId()
    }

    /// Hydrate the in-memory analytics-metadata mirror from the offline store
    /// for the current user, if not already hydrated. Mirrors js-bao's
    /// `ensureAnalyticsMetadataHydrated`. Resets the mirror when the user
    /// changes.
    private func ensureAnalyticsMetadataHydrated(userId: String) async {
        let alreadyHydrated = lock.withLock { () -> Bool in
            if analyticsMetadataHydrated && analyticsMetadataUserId == userId {
                return true
            }
            // User changed (or first hydrate) — clear and reload.
            if analyticsMetadataUserId != userId {
                lastDailyAuthDate = nil
                lastReturnActiveAt = nil
            }
            return false
        }
        guard !alreadyHydrated else { return }

        let record = try? await offlineStore.loadAnalyticsMetadata(appId: options.appId, userId: userId)
        lock.withLock {
            lastDailyAuthDate = record?.lastDailyAuthDate
            if let raw = record?.lastReturnActiveAt, let ms = Double(raw) {
                lastReturnActiveAt = Date(timeIntervalSince1970: ms / 1000.0)
            } else {
                lastReturnActiveAt = nil
            }
            analyticsMetadataHydrated = true
            analyticsMetadataUserId = userId
        }
    }

    /// Persist the in-memory analytics-metadata mirror. Mirrors js-bao's
    /// `persistAnalyticsMetadata` — writes `nil` (delete) when empty.
    private func persistAnalyticsMetadata(userId: String) async {
        let (date, returnAt) = lock.withLock { (lastDailyAuthDate, lastReturnActiveAt) }

        var record = AnalyticsMetadataRecord()
        if let date { record.lastDailyAuthDate = date }
        if let returnAt {
            record.lastReturnActiveAt = String(Int(returnAt.timeIntervalSince1970 * 1000))
        }
        let hasValues = record.lastDailyAuthDate != nil || record.lastReturnActiveAt != nil
        do {
            try await offlineStore.persistAnalyticsMetadata(
                appId: options.appId,
                userId: userId,
                metadata: hasValues ? record : nil
            )
        } catch {
            logger.warn("[analytics] failed to persist auto-events metadata", error.localizedDescription)
        }
    }

    /// dailyAuth: emit `user_active_daily` (feature `session`) once per
    /// calendar day per user. Mirrors js-bao's `triggerDailyAuthAutoEvent`.
    private func triggerDailyAuthAutoEvent() {
        guard options.analyticsAutoEvents.dailyAuth else { return }
        guard let userId = resolveAnalyticsUserUlid() else { return }
        Task { [weak self] in
            guard let self else { return }
            await self.ensureAnalyticsMetadataHydrated(userId: userId)
            let today = Self.analyticsDayString(Date())
            let alreadyLogged = self.lock.withLock { () -> Bool in
                if self.lastDailyAuthDate == today { return true }
                self.lastDailyAuthDate = today
                self.analyticsMetadataHydrated = true
                self.analyticsMetadataUserId = userId
                return false
            }
            guard !alreadyLogged else { return }

            await self.analyticsQueue.logEvent(
                AnalyticsEventInput(action: "user_active_daily", feature: "session")
            )
            await self.persistAnalyticsMetadata(userId: userId)
        }
    }

    /// returnActive: emit `user_returned` (feature `session`) when the app
    /// foregrounds after at least `minResume` of inactivity. Mirrors
    /// js-bao's `triggerReturnActiveEvent`.
    private func triggerReturnActiveEvent(trigger: String) {
        guard options.analyticsAutoEvents.returnActive else { return }
        guard let userId = resolveAnalyticsUserUlid() else { return }
        let minResumeMs = options.analyticsAutoEvents.minResume.wholeMilliseconds
        Task { [weak self] in
            guard let self else { return }
            await self.ensureAnalyticsMetadataHydrated(userId: userId)
            let now = Date()
            let withinCooldown = self.lock.withLock { () -> Bool in
                if let last = self.lastReturnActiveAt {
                    let elapsedMs = now.timeIntervalSince(last) * 1000
                    if elapsedMs < Double(minResumeMs) {
                        return true
                    }
                }
                self.lastReturnActiveAt = now
                self.analyticsMetadataHydrated = true
                self.analyticsMetadataUserId = userId
                return false
            }
            guard !withinCooldown else { return }

            await self.analyticsQueue.logEvent(
                AnalyticsEventInput(
                    action: "user_returned",
                    feature: "session",
                    context_json: .object(["trigger": .string(trigger)])
                )
            )
            await self.persistAnalyticsMetadata(userId: userId)
        }
    }

    /// Log an auto-event of the user signed in now. They are read before the
    /// task is made: when another user has signed in by the time it runs, the
    /// event is dropped, never logged as theirs.
    private func logForSignedInUser(_ event: AnalyticsEventInput) {
        let origin = authController.getUserId()
        let queue = analyticsQueue
        Task { await queue.logEvent(event, origin: origin) }
    }

    /// syncErrors: emit `sync_error` (feature `sync`), rate-limited to one
    /// event per `syncErrorsMinInterval`. Mirrors js-bao's
    /// `maybeLogSyncErrorEvent`.
    private func maybeLogSyncErrorEvent(documentId: String, reason: String) {
        guard options.analyticsAutoEvents.syncErrorsEnabled else { return }
        let minIntervalMs = options.analyticsAutoEvents.syncErrorsMinInterval.wholeMilliseconds
        let now = Date()
        let withinCooldown = lock.withLock { () -> Bool in
            if let last = lastSyncErrorEventAt {
                let elapsedMs = now.timeIntervalSince(last) * 1000
                if elapsedMs < Double(minIntervalMs) {
                    return true
                }
            }
            lastSyncErrorEventAt = now
            return false
        }
        guard !withinCooldown else { return }

        let logged = AnalyticsEventInput(
            action: "sync_error",
            feature: "sync",
            context_json: .object([
                "documentId": .string(documentId),
                "reason": .string(reason),
            ])
        )
        logForSignedInUser(logged)
    }

    /// blobUploads.start: emit `blob_upload_started` (feature `blobs`) once
    /// per upload, at its first attempt. Mirrors js-bao's
    /// `handleBlobUploadProgress`.
    private func handleBlobUploadStarted(_ start: BlobUploadAttemptStart) {
        let firstAttempt = lock.withLock { blobUploadStartLogged.insert(start.blobId).inserted }
        guard firstAttempt else { return }

        let logged = AnalyticsEventInput(
            action: "blob_upload_started",
            feature: "blobs",
            context_json: .object([
                "documentId": .string(start.documentId),
                "blobId": .string(start.blobId),
                "attempts": .number(Double(start.attempt)),
                "numBytes": .number(Double(start.numBytes)),
            ])
        )
        let queue = analyticsQueue
        // The user may change before the task runs: the event stays its uploader's.
        Task { await queue.logEvent(logged, origin: start.userId) }
    }

    /// blobUploads.success: emit `blob_upload_succeeded` (feature `blobs`)
    /// once per upload. Mirrors js-bao's `handleBlobUploadComplete`.
    private func handleBlobUploadComplete(_ event: BlobUploadCompletedEvent) {
        guard options.analyticsAutoEvents.blobUploadsSuccess else { return }
        let key = event.blobId
        let alreadyLogged = lock.withLock { () -> Bool in
            if key.isEmpty || blobUploadSuccessLogged.contains(key) { return true }
            blobUploadSuccessLogged.insert(key)
            return false
        }
        guard !alreadyLogged else { return }

        let logged = AnalyticsEventInput(
            action: "blob_upload_succeeded",
            feature: "blobs",
            context_json: .object([
                "documentId": .string(event.documentId),
                "blobId": .string(event.blobId),
                "attempts": .number(Double(event.attempts)),
                "numBytes": .number(Double(event.numBytes)),
            ])
        )
        logForSignedInUser(logged)
    }

    /// blobUploads.failure: emit `blob_upload_failed` (feature `blobs`) once
    /// per upload. Mirrors js-bao's `handleBlobUploadFailed`.
    private func handleBlobUploadFailed(_ event: BlobUploadFailedEvent) {
        guard options.analyticsAutoEvents.blobUploadsFailure else { return }
        let key = event.blobId
        let alreadyLogged = lock.withLock { () -> Bool in
            if key.isEmpty || blobUploadFailureLogged.contains(key) { return true }
            blobUploadFailureLogged.insert(key)
            return false
        }
        guard !alreadyLogged else { return }

        let logged = AnalyticsEventInput(
            action: "blob_upload_failed",
            feature: "blobs",
            context_json: .object([
                "documentId": .string(event.documentId),
                "blobId": .string(event.blobId),
                "attempts": .number(Double(event.attempts)),
                "willRetry": .bool(event.willRetry),
                "lastError": .string(String((event.lastError ?? "").prefix(256))),
            ])
        )
        logForSignedInUser(logged)
    }

    /// UTC `YYYY-MM-DD` day key, matching js-bao's
    /// `new Date().toISOString().slice(0, 10)`.
    private static func analyticsDayString(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    // MARK: - Blob Management

    // MARK: - Document Context

    /// Get a scoped document context
    /// - Stability: production
    /// - Serves: inbound subscribe
    @available(*, deprecated, message: "The documents family is deprecated, its document-scoped handle with it; db3 calls take the db3 id: build on db3 (client.db3). It keeps answering until a later removal project. (api-surface-stability)")
    public func document(_ documentId: String) -> DocumentContext {
        DocumentContext(
            documentId: documentId,
            client: self,
            blobManager: blobManager,
            transport: gatedTransport
        )
    }

    // MARK: - Lifecycle

    /// Destroy the client and clean up resources
    /// - Stability: production
    public func destroy() async {
        let alreadyDestroyed = lock.withLock { () -> Bool in
            if isDestroyed { return true }
            isDestroyed = true
            outboundDebounceTimers.values.forEach { $0.cancel() }
            outboundDebounceTimers.removeAll()
            // No watchdog or retry may outlive the client (#2664, C7).
            syncWatchdogTimers.values.forEach { $0.cancel() }
            syncWatchdogTimers.removeAll()
            syncRetryTimers.values.forEach { $0.cancel() }
            syncRetryTimers.removeAll()
            syncRetryBackoff.removeAll()
            syncStep2ReceivedFor.removeAll()
            syncStep2PayloadFailedFor.removeAll()
            suspectedStaleDocs.removeAll()
            syncErrorReported.removeAll()
            syncTimeoutStreak.removeAll()
            syncStallReconnectRequested.removeAll()
            // Release every flush-ownership entry (#2105) so teardown can't
            // leave a document wedged for a client that outlives it. Running
            // flushes see their token revoked and exit on their next check.
            outboundFlushOwner.removeAll()
            outboundReflushRequested.removeAll()
            // Cancel any pending reachability apply so no reaction fires after
            // teardown (an already-enqueued one no-ops via the isDestroyed
            // guard in applyReachability).
            reachabilityDebounce?.cancel()
            reachabilityDebounce = nil
            return false
        }
        guard !alreadyDestroyed else { return }

        // Every db3 subscription ends (its `ready()` throws `DB3_DISPOSED`) and
        // each db3 is closed on the socket while the socket is still up.
        await _db3Lifecycle.destroy()
        db3IndexRefresher?.destroy()
        db3VectorModels?.destroy()

        // Idempotent; the monitor's own deinit also cancels as a safety net.
        connectivityMonitor?.cancel()
        // No version policy fetch, timer or handler outlives the client.
        appVersionController.destroy()
        // Unhook the applied-token handler and cancel whatever socket work it
        // has in flight: a token landing during or after teardown must not
        // re-authenticate or reopen the connection behind `disconnect()` below.
        authController.clearTokenAppliedHandler()
        pendingTokenConnect.cancel()
        // Cancel a pending refresh-retry (#2022) first, so no background
        // refresh starts while the rest of the teardown runs.
        authController.destroy()
        // No upload attempt is selected and no upload outcome is recorded
        // from here on; rows stay as written, so an upload in flight
        // restores next launch (#4592).
        await blobManager.shutdown()
        // Every join still waiting is rejected and every membership forgotten:
        // nothing may be re-presented by a client that is gone, and nothing
        // queued may register on the way down (#3278).
        destroyChannelSubscriptions()
        await disconnect()
        // #7028 — the reporter goes with the client: its timer is cancelled,
        // what is left queued is discarded, and a call that finishes after
        // this queues nothing.
        performanceReporter?.dispose()
        await documentManager.destroy()
        // Stop listening for app-lifecycle notifications and emit a final
        // `session_end` before the queue drains (#963). The event lands in
        // the buffer that `analyticsQueue.destroy()` flushes below.
        removeLifecycleObservers()
        removeAnalyticsAutoEventObservers()
        removeWsAuthRecoveryObserver()
        await logSessionEndEvent(reason: "destroy")
        // Cancel the periodic flush timer and trigger a final flush
        // before closing storage. The flush is async (fires a Task),
        // so we then await any pending persistence to drain — without
        // this, the SQLite close races the in-flight write and a
        // subsequent client opening the same DB hits SQLITE_BUSY.
        await analyticsQueue.destroy()
        await analyticsQueue.awaitPendingPersistence()
        // JWT persistence (AuthController.applyToken) also runs in a
        // detached Task — wait for any outstanding write before the
        // storage layer pulls the connection out from under it.
        await authController.awaitPendingPersistence()
        // The upload writes issued before the shutdown above, likewise.
        await blobManager.awaitPendingPersistence()
        // And the version policy's load or write (its fetch was cancelled above).
        await appVersionController.awaitPendingPersistence()
        // The open record-log store of the user known last (#7212), with the app file.
        await recordLogStores.closeAll()
        await offlineStore.closeStorage()
        eventEmitter.removeAll()
        // End every open `stream(for:)` so a `for await` loop exits instead of
        // waiting on a client that is gone.
        eventEmitter.finishAllStreams()
    }

    // MARK: - Private Setup

    private func setupDependencies() {
        // Wire the auth controller's typed transport (one-shot).
        authController.setTransport(httpClient)
        // Sign-out deletes the refresh cookie from the storage this session
        // sends it from.
        authController.setRefreshCookieStorage(httpClient.session.configuration.httpCookieStorage)

        // Note: HTTP client's getConnectionId is set via config closure at init time

        // Wire document manager dependencies
        documentManager.offlineStore = offlineStore
        documentManager.appId = options.appId
        documentManager.emitter = eventEmitter
        documentManager.sendWebSocketMessage = { [weak self] message in
            try await self?.wsManager.send(message)
        }
        // #3559 — the outbound R2 path both clients take above
        // `MAX_UPDATE_SIZE`: the room mints the key and the URL, and the bytes
        // go over HTTP, so the manager asks for the offload and this owns how
        // it happens.
        documentManager.uploadLargeUpdate = { [weak self] documentId, payload in
            guard let self = self else { return nil }
            return await self.uploadOutboundUpdate(
                documentId: documentId, payload: payload
            )
        }
        // The open-time permission refresh (#2667, parity C19). Declared since
        // the document manager was written but never assigned, so the refresh
        // JS runs at every open never happened here. `documents.get` is the
        // same source JS uses (`fetchDocumentInfo: () => this.documents.get(id)`).
        documentManager.fetchDocumentInfo = { [weak self] documentId in
            guard let self = self else { throw JsBaoError(code: .unavailable) }
            // A db3 this client holds a share link for is read through
            // `GET db3/:id`, which carries the key; a `documents/*` read does not (#6686).
            if self.db3LinkKeys.key(for: documentId) != nil { return try await self.linkHeldDb3Info(documentId) }
            return try await self._documents.fetchDocumentInfo(documentId: documentId)
        }
        documentManager.createRemoteDocument = { [weak self] body in
            guard let self = self else { throw JsBaoError(code: .unavailable) }
            let typedBody = try JSONValue.typedRow(from: body, subject: "Document create body")
            let created: JSONValue? = try await self.gatedTransport.requestOptional(
                method: .post, path: "/documents", body: typedBody
            )
            return Self.documentRow(created) ?? [:]
        }
        // #4921 — a db3 `client.db3.create` made here commits through `POST db3`.
        documentManager.createRemoteDb3 = { [weak self] body in
            guard let self = self else { throw JsBaoError(code: .unavailable) }
            return try await self.gatedTransport.request(method: .post, path: "/db3", body: body)
        }
        documentManager.onDb3CreateCommitted = { [weak self] db3Id, info in
            await self?.db3CreateCommitted(db3Id, info: info)
        }
        documentManager.onDb3CreateRefused = { [weak self] db3Id, event in
            guard let self else { return }
            self._db3Lifecycle.createChanged(db3Id)
            self.eventEmitter.emit(event)
        }
        // Wire up document update observer — fires for ALL local writes to any open doc.
        // This is the equivalent of JS `doc.on("update", handler)`.
        documentManager.onLocalUpdate = { [weak self] documentId, update in
            self?.queueOutboundUpdate(documentId: documentId, update: update)
        }
        // Every eviction, whichever door it came through, takes a record-log
        // document's rows, entries and projections with it, its unsent writes
        // handed back as DOCUMENT_STORE_PURGED.
        documentManager.purgeLocalStoreData = { [weak self] documentId in
            await self?.purgeRecordLogDocument(documentId)
        }
        // The format-1 retention pass asks a db3 row the lifecycle's keep
        // verdict and removes nothing: the db3 sweep that follows removes
        // stored copies only (#5085).
        documentManager.evictDb3ForRetention = { [weak self] documentId in
            await self?._db3Lifecycle.retentionWouldRemove(documentId) ?? false
        }
        // A `pendingCreate` doc doesn't exist server-side yet, so the
        // syncStep1 sent at open time never gets a `syncComplete` back and its
        // in-flight claim would refuse every retry until it aged out. The
        // commit is the moment the server can answer: re-send then, exactly as
        // js-bao's `applyPostCommitPolicy` does (#2587, keeping #852's
        // availability-retry loop effective).
        // Only fires for documents whose sync this client drives — the
        // `deferNetworkSync` / `enableNetworkSync: false` opens are filtered
        // out by `DocumentManager.applyPostCommitPolicy`.
        // A permission heard for a bound db3 reaches its store before the
        // event: `reader` refuses saves here, a write-capable one takes them
        // again, with no reopen (#5020); then its state is read again (#5070).
        documentManager.permissionApplied = { [weak self] documentId, permission in
            guard let self, let binding = self.recordLogBinding(documentId), !binding.isClosed else { return }
            do {
                try binding.applyPermissionChange(permission)
            } catch {
                self.logger.warn("[record-log]", documentId, "— applying the permission", permission.rawValue, "failed:", error.localizedDescription)
            }
            // Its state is read again, so `db3:state` carries the level (#5070).
            self._db3Lifecycle?.permissionChanged(documentId)
        }
        // A listing brings the levels that changed while this device was away
        // to the db3s it holds, subscribed to or not (#7757).
        documentManager.isBoundDb3 = { [weak self] documentId in self?.isRecordLogDocument(documentId) ?? false }
        documentManager.permissionListed = { [weak self] documentId in self?.applyListedPermission(documentId) }
        // A level the server sent just now is a grant the lifecycle hears: a
        // refused db3 asks its room again (#5101). The store takes it first,
        // as above; a level it already took changes nothing.
        documentManager.permissionHeard = { [weak self] documentId, permission in
            guard let self, let binding = self.recordLogBinding(documentId), !binding.isClosed else { return }
            // #5888 — recorded as a grant before the store takes it: a refusal
            // of an ask made before it does not end the db3's subscriptions.
            // Frames are handled one at a time, so it is recorded before a
            // refusal heard after it is.
            if let level = Db3Permission(rawValue: permission.rawValue) { self._db3Lifecycle?.grantHeard(documentId, level) }
            do {
                try binding.applyPermissionChange(permission)
            } catch {
                self.logger.warn("[record-log]", documentId, "— applying the permission", permission.rawValue, "failed:", error.localizedDescription)
            }
            self._db3Lifecycle?.permissionChanged(documentId, heard: Db3Permission(rawValue: permission.rawValue))
        }
        documentManager.onPendingCreateCommitted = { [weak self] documentId in
            Task { [weak self] in
                guard let self, self.networkingAllowed() else { return }
                await self.startNetworkSync(documentId: documentId, explicit: false)
            }
        }
        // An open holds its document's outbound edits while it cannot say
        // whether the document is local-only; this is the release for the one
        // document, once the open has read the stored row (#2691/#3200).
        documentManager.onLocalOnlyClassificationResolved = { [weak self] documentId in
            self?.releaseHeldOutboundClassification(documentId)
        }
        documentManager.commitRetryBackoff = options.commitRetryBackoff
        documentManager.isOnlineProvider = { [weak self] in self?.networkingAllowed() ?? false }
        // #5155 — a db3 that lives only on this device is never named to the server.
        gatedTransport.setRequestCheck { [weak self] method, path, body in
            guard let self, let db3Id = await self.localOnlyDb3Requested(path: path, body: body) else { return nil }
            return Self.db3LocalOnlyError(
                db3Id, call: "\(method.rawValue) \(path.split(separator: "?").first.map(String.init) ?? path)",
                instead: "nothing naming it is sent"
            )
        }
        gatedTransport.setOfflineCheck { [weak self] method, path in
            self?.offlineRequestError(method: method, path: path)
        }

        // (The blob manager and the analytics queue are wired in `init` — both
        // are actors, so their collaborators are supplied at construction,
        // #2172 and #1993 Phase D3.)

        // Wire WebSocket manager delegate
        wsManager.delegate = self
    }

    /// Builds the six sub-APIs that cannot be `let`s.
    ///
    /// Each one either takes `self` directly (`codegen`) or has closures that
    /// reach client-level logic with no collaborator behind it —
    /// `networkMode`, `networkingAllowed()`,
    /// `rootDocId`, `logout(...)` — so they can only be built once
    /// `self` is usable. They are assigned to private implicitly-unwrapped
    /// storage read through non-optional public properties.
    private func setupSubApis() {
        self._codegen = CodegenAPI(client: self)
        self.db3IndexRefresher = RecordLogIndexRefresher(deps: makeDb3IndexRefresherDeps())
        self.db3VectorModels = Db3VectorModels(deps: makeDb3VectorModelsDeps())
        self._db3Lifecycle = Db3Lifecycle(deps: makeDb3LifecycleDeps())
        self._db3 = Db3API(lifecycle: _db3Lifecycle, transport: gatedTransport, client: self, blobManager: blobManager, linkKeys: db3LinkKeys)
        self._agents = AgentsAPI(transport: gatedTransport, client: self)

        let cacheFacade = CacheFacade(
            kvCache: kvCache,
            getNetworkMode: { [weak self] in self?.networkMode ?? .auto },
            transport: gatedTransport
        )
        self._cache = cacheFacade

        self._documents = DocumentsAPI(
            transport: gatedTransport,
            blobManager: blobManager,
            documentManager: documentManager,
            client: self
        )
        // The listing reconciliation reads the local metadata index to decide
        // what a server-side deletion would evict, and `setupStorage()` fills
        // that index asynchronously — a `documents.list()` issued at launch can
        // otherwise run against an empty one and evict nothing (#2827).
        self._documents.setStorageReadyGate { [weak self] in
            guard let self else { return false }
            return await self.waitForStorageReady()
        }
        self._documents.setLogger(logger)
        // Avatar upload sends raw bytes with a custom Content-Type; it goes
        // through `Transport.requestData` like every other raw-bytes call
        // site now that `MeAPI` holds the transport.
        self._me = MeAPI(
            transport: gatedTransport,
            cache: cacheFacade,
            localMetadata: { [weak self] in self?.documentManager.getMetadataIndex() ?? [:] },
            isOnline: { [weak self] in self?.networkingAllowed() ?? false },
            // Background refresh behind a local-first `ownedDocuments` writes
            // the server rows into the same local metadata cache the
            // local-first path reads, so the next call is fresh (#2360).
            beginServerSync: { [weak self] in
                // The rows are this user's: nothing of them lands once another
                // signs in, by whatever door (#7757).
                let session = self?.currentMetadataSession
                let levelsSince = self?.documentManager.startLevelRead()
                return { [weak self] docs in
                    guard let self = self else { return }
                    await self.documentManager.handleServerDocuments(
                        docs.map { LocalFirstListing.serverDocumentPayload($0) }, levelsSince: levelsSince,
                        sessionEnded: { [weak self] in self?.currentMetadataSession != session }
                    )
                }
            },
            // Lets the local-first paths apply the same root filter the
            // server applies to `/me/owned-documents` (#848 / #2360).
            rootDocId: { [weak self] in self?.currentRootDocId },
            logger: logger
        )
        self._users = UsersAPI(transport: gatedTransport, cache: cacheFacade)
        self._auth = AuthAPI(
            getUserId: { [weak self] in self?.authController.getUserId() },
            getToken: { [weak self] in self?.authController.getToken() },
            isAuthenticated: { [weak self] in self?.authController.isAuthenticated() ?? false },
            emailSignInRequest: { [weak self] email, redirectUri in
                guard let self = self else { throw JsBaoError(code: .unavailable) }
                return try await self.authController.emailSignInRequest(
                    email: email,
                    redirectUri: redirectUri
                )
            },
            magicLinkVerify: { [weak self] token in
                guard let self = self else { throw JsBaoError(code: .unavailable) }
                return try await self.authController.magicLinkVerify(token: token)
            },
            magicLinkVerifyWithInvite: { [weak self] token, inviteToken in
                guard let self = self else { throw JsBaoError(code: .unavailable) }
                return try await self.authController.magicLinkVerify(token: token, inviteToken: inviteToken)
            },
            otpVerify: { [weak self] email, code in
                guard let self = self else { throw JsBaoError(code: .unavailable) }
                return try await self.authController.otpVerify(email: email, code: code)
            },
            otpVerifyWithInvite: { [weak self] email, code, inviteToken in
                guard let self = self else { throw JsBaoError(code: .unavailable) }
                return try await self.authController.otpVerify(email: email, code: code, inviteToken: inviteToken)
            },
            getAuthConfig: { [httpClient] in
                try await httpClient.request(method: .get, path: "/settings/sign-in")
            },
            getAppConfig: { [httpClient] in
                try await httpClient.request(method: .get, path: "/settings/sign-in")
            },
            logout: { [weak self] wipeLocal in
                guard let self = self else { throw JsBaoError(code: .unavailable) }
                try await self.logout(wipeLocal: wipeLocal)
            },
            logoutWithOptions: { [weak self] options in
                guard let self = self else { throw JsBaoError(code: .unavailable) }
                try await self.logout(options: options)
            },
            enableOfflineAccess: { [weak self] options in
                guard let self = self else { throw JsBaoError(code: .unavailable) }
                return try await self.authController.enableOfflineAccess(options: options)
            },
            unlockOffline: { [weak self] in
                guard let self = self else { throw JsBaoError(code: .unavailable) }
                return try await self.authController.unlockOffline()
            },
            getOfflineGrantStatus: { [weak self] in
                self?.authController.getOfflineGrantStatus()
                    ?? OfflineGrantStatus(available: false, expiresAt: nil, daysLeft: nil, method: nil)
            },
            renewOfflineGrant: { [weak self] options in
                guard let self = self else { throw JsBaoError(code: .unavailable) }
                return try await self.authController.renewOfflineGrantOnline(options: options)
            },
            revokeOfflineGrant: { [weak self] options in
                guard let self = self else { throw JsBaoError(code: .unavailable) }
                try await self.revokeOfflineGrant(options: options)
            },
            hasOfflineGrantStored: { [weak self] in
                self?.authController.hasOfflineGrantStored() ?? false
            },
            passkeyAuthStartWithRpId: { [weak self] rpId in
                guard let self = self else { throw JsBaoError(code: .unavailable) }
                return try await self.authController.passkeyAuthStart(rpId: rpId)
            },
            passkeyRegisterStartWithRpId: { [weak self] rpId in
                guard let self = self else { throw JsBaoError(code: .unavailable) }
                return try await self.authController.passkeyRegisterStart(rpId: rpId)
            },
            passkeyAuthStart: { [weak self] in
                guard let self = self else { throw JsBaoError(code: .unavailable) }
                return try await self.authController.passkeyAuthStart()
            },
            passkeyAuthFinish: { [weak self] credential, challengeToken in
                guard let self = self else { throw JsBaoError(code: .unavailable) }
                return try await self.authController.passkeyAuthFinish(
                    credential: credential, challengeToken: challengeToken
                )
            },
            passkeyRegisterStart: { [weak self] in
                guard let self = self else { throw JsBaoError(code: .unavailable) }
                return try await self.authController.passkeyRegisterStart()
            },
            passkeyRegisterFinish: { [weak self] credential, challengeToken, deviceName, inviteToken in
                guard let self = self else { throw JsBaoError(code: .unavailable) }
                return try await self.authController.passkeyRegisterFinish(
                    credential: credential,
                    challengeToken: challengeToken,
                    deviceName: deviceName,
                    inviteToken: inviteToken
                )
            },
            passkeyList: { [weak self] in
                guard let self = self else { throw JsBaoError(code: .unavailable) }
                return try await self.authController.passkeyList()
            },
            passkeyDelete: { [weak self] passkeyId in
                guard let self = self else { throw JsBaoError(code: .unavailable) }
                return try await self.authController.passkeyDelete(passkeyId: passkeyId)
            },
            passkeyUpdate: { [weak self] passkeyId, deviceName in
                guard let self = self else { throw JsBaoError(code: .unavailable) }
                return try await self.authController.passkeyUpdate(
                    passkeyId: passkeyId, deviceName: deviceName
                )
            },
            emailSignInRequestWithTarget: { [weak self] email, target in
                guard let self = self else { throw JsBaoError(code: .unavailable) }
                return try await self.authController.emailSignInRequest(email: email, target: target)
            },
            emailSignInLinkTarget: { [weak self] target in
                self?.authController.emailSignInLinkTarget(target)
            },
            handleSignInCallback: { [weak self] url, inviteToken in
                guard let self = self else { throw JsBaoError(code: .unavailable) }
                let result = try await self.authController.handleSignInCallback(url, inviteToken: inviteToken)
                // As `handleOAuthCallback` does: return with the connection
                // attempt the new token started finished.
                if result.method == .oauth { await self.awaitPendingTokenConnect() }
                return result
            },
            unlockOfflineWithPin: { [weak self] pinProvider in
                guard let self = self else { throw JsBaoError(code: .unavailable) }
                return try await self.authController.unlockOffline(pinProvider: pinProvider)
            }
        )
        // The sign-in rules read `links.appBaseURL` at call time.
        authController.appBaseURLProvider = { [weak self] in self?.links.appBaseURL }
        // logout(waitForDisconnect:) tears down networking via this hook.
        authController.onLogoutDisconnect = { [weak self] in await self?.disconnect(reason: .signedOut) }
        // The signed-out user's buffered analytics are sent under their
        // session, or persisted under their key (dropped on a wiping logout),
        // before the token goes (#6597). Bounded: a stalled send cannot hang
        // the logout.
        authController.onLogoutBegin = { [weak self] options in
            await self?.analyticsQueue.drainForLogout(wipeLocal: options.wipeLocal)
        }
        // Every logout — wipe or not — closes the signed-out user's documents
        // before the controller signals completion (#2874, JS parity with
        // `deps.onLogoutCleanup`). Without it the shared cross-document store
        // kept the previous user's members connected, and the next user's
        // unscoped `Model.query()` read their rows.
        authController.onLogoutCleanup = { [weak self] options, signingOutUser in
            guard let self else { return }
            await self.runLogoutCleanup(options: options, signingOutUser: signingOutUser)
        }
        // The refresh-retry backoff hitting its cap gives up on reconnecting
        // and takes the whole client offline (#2022), the same way the JS
        // client's auth controller calls `deps.setNetworkMode("offline")`.
        authController.setClientNetworkMode = { [weak self] mode in
            self?.setNetworkMode(mode)
        }
    }

    private func setupStorage() {
        Task {
            if let hold = storageSetupHoldForTest { await hold() }
            let provider: StorageProvider
            let authProvider: StorageProvider
            switch options.storageConfig {
            case .sqlite(let directory):
                // One provider, shared across general + auth namespaces.
                //
                // Two providers pointing at the same file would each open
                // their own SQLite handle. WAL mode allows concurrent
                // reads, but a JWT write running on the auth provider
                // while the general provider writes (analytics queue
                // restore, doc metadata, etc.) hits the file lock and
                // returns SQLITE_BUSY ("database is locked"). The
                // historical motivation for two providers was that
                // `initialize(namespace:)` used to silently re-bind the
                // open DB when namespaces differed — that was fixed in
                // the same commit (initialize is now idempotent for the
                // same path, throws on re-bind), and with `databasePath`
                // explicitly set, every initialize call resolves to the
                // same file and the second is a no-op. The kv_store
                // `store` column already namespaces auth records vs
                // everything else, so they don't collide on rows either.
                //
                // #853: when the app passes `.sqlite()` (no
                // directory), resolve a stable per-appId path here
                // rather than letting `SQLiteStorageProvider` fall
                // back to namespace-derived directories. Without
                // this, the auth namespace (`auth:<appId>:…`) and
                // the user namespace (`<appId>:<userId>`) resolved
                // to different files and the second `initialize`
                // tripped the re-bind guard mid-`createDocument`.
                let resolvedPath = directory
                    ?? SQLiteStorageProvider.defaultDatabasePath(appId: options.appId)
                // `SQLiteStorageProvider.init(path:)` only stores the path;
                // the connection binds lazily at `initialize()` first-use
                // time, which is where an open failure surfaces. Nothing
                // here throws, so there is no error path to catch.
                let sqlite = SQLiteStorageProvider(path: resolvedPath)
                provider = sqlite
                authProvider = sqlite
            case .memory:
                provider = MemoryStorageProvider()
                authProvider = MemoryStorageProvider()
            }

            await offlineStore.setStorageProvider(provider)
            await offlineStore.setAuthStorageProvider(authProvider)
            // A sign-out (or sign-in) made before the providers were bound
            // reaches the store now, ahead of the launch restore's check.
            authController.storageDidBind()
            await kvCache.setStorageProvider(provider)
            if let hold = storageBindHoldForTest { await hold() }

            // Bootstrap auth
            if options.token != nil {
                // The constructor token was applied synchronously in `init`;
                // this is the first moment it can reach storage, so persist
                // whatever the controller holds NOW. Re-applying `options.token`
                // here would race the app: a `logout()` or a sign-in landing
                // between `init` and this line would be silently rolled back to
                // the constructor token (and re-persisted), with no event and no
                // applied-token hook to bring the socket back in line.
                authController.persistCurrentToken()
            } else {
                // Restore from persisted JWT — and, if it's aged out,
                // attempt a cookie-based refresh before declaring the
                // session dead. Access tokens live 30 minutes; the refresh
                // cookie persisted by URLSession lives 7d. A launch that cannot
                // reach the server resumes the last signed-in user offline.
                await authController.tryRestoreSession()
            }

            // Snapshot the restored user into the user-scoped managers and
            // load that user's local metadata.
            await bindCurrentUserScopedStorage()

            // Every db3 the signed-in user's store holds is bound before
            // storage is ready: resident ones answer reads at once.
            await bindStoredDb3s()

            // Restore analytics queue
            await analyticsQueue.restoreBuffer()

            // Write the uploads queued before the provider bound and restore
            // the signed-in user's stored ones, before readiness is signalled:
            // `waitForStorageReady()` returning implies the queue is restored.
            await blobManager.storageDidBecomeReady()

            // The local rows are loaded, so the question "is every document
            // this client knows ordinary?" can be answered. Answered
            // HERE, before the auto-connect below, so the answer reaches the
            // first task rather than the second.
            await ensureReceiveLimitForKnownDocuments()
            if let hold = storageReadyHoldForTest { await hold() }

            // Storage init is fully settled — token restored (or none) and
            // the user-scoped state (documentManager.userId + metadata)
            // snapshotted. Signal now, BEFORE the optional network
            // auto-connect, so waiters unblock on local readiness without
            // waiting on the network (#1780).
            markStorageReady()

            // Everything that happened before the provider bound — a
            // metadata-only `documents.create`, a debounced persist — was
            // skipped for the lack of one. Replay it now: after the
            // user-scoped bind, so the rows land under the right namespace,
            // and before the auto-connect, so nothing waits on the network
            // (#3200).
            await documentManager.storageDidBecomeReady()

            // Start connectivity monitoring (Phase 2) and await the initial
            // reachability snapshot BEFORE the auto-connect gate, so a down
            // path at startup means no auto-connect.
            if options.autoNetwork {
                startConnectivityMonitor()
                await awaitInitialReachability(timeoutMs: 1500)
            }

            // Auto-connect if networking is allowed.
            if options.autoNetwork && networkingAllowed() {
                try? await connect(origin: .automatic)
            }
        }
    }

    /// Snapshot the current auth user into the user-scoped managers and load
    /// that user's local metadata, at start-up (`setupStorage()`).
    private func bindCurrentUserScopedStorage() async {
        lock.withLock { userScopeStartupBindBegun = true }
        await kvCache.setUserId(authController.getUserId())
        if let userId = authController.getUserId() {
            documentManager.userId = userId
            lock.withLock { userScopeBinds += 1 }
            try? await offlineStore.ensureMetadataDb(appId: options.appId, userId: userId)
            await documentManager.loadLocalMetadata()
        }
        await authController.readStoredGrant()
        // The record-log store is one per user: bind the signed-in user's.
        await checkRecordLogOwnerAtSignIn()
        releaseHeldOutboundClassifications()
    }

    /// Release the outbound batches held while a document's local-only
    /// classification was unknown.
    ///
    /// A document opened before the storage provider was bound has no answer to
    /// `isLocalOnly` worth sending on, so its flush holds. This is the other
    /// end: the stored metadata has now been read (or the bind has finished
    /// without any to read), so every held document is classified — and the
    /// flush either sends its batch or drops it as local-only.
    func releaseHeldOutboundClassifications() {
        let waiting = documentManager.resolveLocalOnlyClassifications()
        for documentId in waiting {
            releaseHeldOutboundClassification(documentId)
        }
    }

    /// Release one document's held batch, for the hold an `openDocument` takes
    /// while it cannot yet say whether the document is local-only — a write
    /// made during the open (from a `DocumentOpenedEvent` handler, or by a
    /// caller the already-open fast path handed the document to) is forwarded
    /// the instant the observer exists, which is before the stored row has been
    /// read. The open calls this once it has the answer.
    func releaseHeldOutboundClassification(_ documentId: String) {
        let hasQueued = lock.withLock { !(pendingUpdates[documentId]?.isEmpty ?? true) }
        guard hasQueued else { return }
        Task { [weak self] in await self?.flushOutboundUpdates(documentId: documentId) }
    }

    /// Wait until the user-scoped storage is the signed-in user's.
    ///
    /// The client rebinds its document and metadata storage itself every time
    /// the signed-in user changes, whichever way the token changed: an
    /// interactive sign-in (which waits for the rebind before it returns),
    /// `updateToken(_:cause:)`, or a sign-out. Calling this is never required
    /// and is harmless: it returns once the rebinds in progress finished, and
    /// does nothing more.
    ///
    /// ```swift
    /// client.updateToken(jwt, cause: "external")
    /// await client.rebindUserScopedStorage()   // optional: the storage is the new user's
    /// ```
    /// - Stability: production
    public func rebindUserScopedStorage() async {
        await userScopeRebindsSettled()
    }

    /// Wait for every rebind of the user-scoped storage started so far.
    func userScopeRebindsSettled() async {
        let running = lock.withLock { Array(userScopeRebinds.values) }
        for rebind in running { await rebind.value }
    }

    /// The signed-in user changed: another user's token was applied, or the
    /// token was cleared. Starts the rebind of the user-scoped storage, as the
    /// JS client does from `applyTokenEffects`.
    ///
    /// When the rebind will move the storage to another user — it is bound to
    /// a user other than the one signed in now, or bound to nobody once
    /// start-up's bind began — the db3 identity moves on before the token's
    /// application returns: the db3 states are forgotten, so a db3
    /// subscription made after it is the new user's, and the subscriptions
    /// made before end (`identity-changed`) when the rebind releases them.
    /// While storage is still starting, opens are not held at the release gate
    /// here: the start-up bind of the stored db3s waits on it, and the rebind
    /// runs only once storage is ready. A `logout()` releases the user's db3s
    /// itself, awaited by the logout, so the token it clears starts nothing;
    /// `byLogout` is the auth controller's word for that, never the cause.
    ///
    /// The rebinds' storage steps run one after the other, in the order of the
    /// changes: an older one never applies its user over a newer one's.
    private func signedInUserChanged(byLogout: Bool) {
        guard !lock.withLock({ isDestroyed }) else { return }
        // #7028 — nothing queued under the previous user is posted with this
        // one's token. The epoch checks hold the rule before this runs.
        performanceReporter?.sessionChanged()
        let userId = authController.getUserId() ?? ""
        if userId.isEmpty && byLogout { return }
        let scoped = documentManager.userId
        let ready = storageReadyLock.withLock { storageReady }
        let startupBound = lock.withLock { userScopeStartupBindBegun }
        let switching = scoped != userId && (!scoped.isEmpty || ready || startupBound)
        let release: Int? = switching && ready ? beginDb3IdentityRelease() : nil
        if switching { forgetDb3Identity() }
        let id = UUID()
        let storageStep: Task<Bool, Never> = lock.withLock {
            userScopeChanges += 1
            let change = userScopeChanges
            let bindsAtChange = userScopeBinds
            let before = userScopeRebindTail
            let step = Task<Bool, Never> { [weak self] in
                _ = await before?.value
                guard let self else { return false }
                return await self.rebindUserScope(
                    change: change, heldRelease: release, forgot: switching, bindsAtChange: bindsAtChange
                )
            }
            userScopeRebindTail = step
            return step
        }
        let rebind = Task { [weak self] in
            // The stored db3s are bound outside the serialized step: a bind
            // waits at the release gate, which a later change may hold until
            // its own step, queued behind this one, ran.
            if await storageStep.value, let self { await self.bindStoredDb3s() }
            guard let self else { return }
            self.lock.withLock {
                if self.userScopeRebinds.removeValue(forKey: id) == nil { self.userScopeRebindsFinishedEarly.insert(id) }
            }
        }
        lock.withLock {
            // One that already finished is not waited for.
            if userScopeRebindsFinishedEarly.remove(id) == nil { userScopeRebinds[id] = rebind }
        }
    }

    /// Rebind the user-scoped storage to the user signed in now, once storage
    /// is ready and every earlier rebind's step ran. `change` is the change
    /// of user that started it, `heldRelease` the release
    /// `signedInUserChanged` began, `forgot` whether it forgot the db3 states,
    /// and `bindsAtChange` the count of binds then: a bind since (start-up's)
    /// already bound this user. Answers whether the signed-in user's stored
    /// db3s are to be bound now.
    ///
    /// A later change of user started its own rebind, which runs after this
    /// one and reads the user signed in then: this one leaves it the work.
    /// Another user than the storage is bound for: the previous user's db3s
    /// are released and unbound (the subscriptions made before the change
    /// end), the record-log store is the new user's own (the previous user's
    /// is kept for their next sign-in), and the in-memory metadata is the new
    /// user's. Signed out (not by
    /// `logout()`): the previous user's db3s are released and their pending
    /// creates stop retrying; the storage stays theirs, so their next sign-in
    /// reloads it. The same user (a sign-in after a logout): the metadata a
    /// logout dropped is reloaded.
    private func rebindUserScope(change: Int, heldRelease: Int?, forgot: Bool, bindsAtChange: Int) async -> Bool {
        await awaitStorageReady()
        let superseded = { [self] in lock.withLock { userScopeChanges != change } }
        guard !lock.withLock({ isDestroyed }), !superseded() else {
            if let heldRelease { db3IdentityRelease.end(heldRelease) }
            return false
        }
        // Another user's token, or none, retires the previous user's buffered
        // analytics before anything is sent or persisted for the next (#6597).
        await analyticsQueue.signedInUserChanged()
        let userId = authController.getUserId() ?? ""
        let scoped = documentManager.userId
        guard scoped != userId else {
            if let heldRelease { db3IdentityRelease.end(heldRelease) }
            guard !userId.isEmpty, lock.withLock({ userScopeBinds }) == bindsAtChange else { return false }
            // The same user keeps the record-log store, with its unsent writes.
            await checkRecordLogOwnerAtSignIn()
            // A logout in this process dropped in-memory user-scoped state the
            // store still holds (#2874): reload it here, or their pending
            // creates would stay uncommitted until the app relaunched.
            // `loadLocalMetadata()` is additive and idempotent.
            if documentManager.needsLocalMetadataReload {
                await documentManager.loadLocalMetadata()
                releaseHeldOutboundClassifications()
            }
            // The analytics events a logout kept for this user go out in this
            // session (#6597); a no-op when no logout ran in between.
            await analyticsQueue.restoreBuffer()
            // A logout unbound this user's db3s: bind them again.
            return true
        }
        // The previous user's db3s are unbound before anything of the new
        // identity is applied, and a db3 open or bind waits until the new
        // user's storage is in place.
        let release = heldRelease ?? beginDb3IdentityRelease()
        if !forgot { forgetDb3Identity() }
        await _db3Lifecycle.releaseAll(unbind: true, keepingFrom: _db3Lifecycle.currentIdentity)
        // Read again: a further change may have landed during the release.
        let newUserId = authController.getUserId() ?? ""
        if let hold = userScopeRebindHoldForTest { await hold(newUserId) }
        // A further change during the release: its own rebind, queued behind
        // this one, binds the user signed in then.
        if superseded() {
            db3IdentityRelease.end(release)
            return false
        }
        guard !newUserId.isEmpty else {
            // A signed-out user's failed create may not retry under the next
            // session's transport.
            documentManager.resetUserScopedStateForLogout()
            db3IdentityRelease.end(release)
            return false
        }
        // The new user's own record-log store; the previous user's is kept.
        await checkRecordLogOwnerAtSignIn()
        await documentManager.resetInMemoryUserState(userId: newUserId)
        lock.withLock { userScopeBinds += 1 }
        await kvCache.setUserId(newUserId)
        try? await offlineStore.ensureMetadataDb(appId: options.appId, userId: newUserId)
        await authController.readStoredGrant()
        await documentManager.loadLocalMetadata()
        releaseHeldOutboundClassifications()
        // The new user's stored analytics events, kept at their last logout
        // or from an earlier launch, go out in this session (#6597).
        await analyticsQueue.restoreBuffer()
        db3IdentityRelease.end(release)
        return true
    }

    /// Wait until storage initialization has fully completed — token restored
    /// (or none), the user-scoped managers bound, and local metadata loaded —
    /// or until `timeout` elapses. Returns `true` if init completed within the
    /// bound, `false` on timeout.
    ///
    /// Unlike `waitForAuthReady`, this covers the whole `setupStorage()` task,
    /// not just token auth-ready (`markAuthReady()` fires mid-task, before the
    /// user-scoped bind). It is also genuinely bounded: the wait is
    /// cancellation-aware, so a slow or stuck startup refresh cannot stall the
    /// caller past `timeout`.
    /// - Stability: production
    @discardableResult
    public func waitForStorageReady(timeout: TimeInterval = 10) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await self.awaitStorageReady()
                return true
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }

    /// Resume all parked waiters and latch the ready flag. Idempotent.
    private func markStorageReady() {
        let waiters: [CheckedContinuation<Void, Never>]? = storageReadyLock.withLock {
            if storageReady { return nil }
            storageReady = true
            let pending = Array(storageReadyWaiters.values)
            storageReadyWaiters.removeAll()
            return pending
        }
        guard let waiters else { return }
        for waiter in waiters { waiter.resume() }
    }

    /// Suspend until `setupStorage()` signals completion. Cancellation-aware:
    /// if the surrounding task is cancelled (e.g. the timeout child in
    /// `waitForStorageReady`), the parked continuation resumes promptly rather
    /// than stranding the caller until storage finishes.
    func awaitStorageReady() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                // `Task.isCancelled` closes the race where cancellation fires
                // before this continuation is parked: the `onCancel` handler
                // would find nothing to resume, so resume here instead.
                let resumeNow = storageReadyLock.withLock { () -> Bool in
                    if storageReady || Task.isCancelled { return true }
                    storageReadyWaiters[id] = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            let waiter = storageReadyLock.withLock { storageReadyWaiters.removeValue(forKey: id) }
            waiter?.resume()
        }
    }

    // MARK: - WebSocket Message Handling


    /// Download an oversized `syncStep2`/`update` payload the server parked in
    /// R2 (`{type, updateUrl}` instead of inline `update` — sent whenever the
    /// encoded diff exceeds `MAX_UPDATE_SIZE`). Mirrors the JS client's
    /// `handleUpdate` updateUrl branch. Returns nil on any failure; callers
    /// treat that like a dropped frame (a later syncStep1 retry or reconnect
    /// re-requests the state).
    ///
    /// Traced at `debug` on both ends with the byte count: a handshake's
    /// `syncStep2` under the `[open]` tag, because it is what a waiting open is
    /// waiting for, and a broadcast `update` under `[sync]`.
    private func downloadRemoteUpdate(
        from urlString: String, documentId: String, frame: String
    ) async -> Data? {
        let tag = frame == "syncStep2" ? "[open]" : "[sync]"
        guard let url = URL(string: urlString) else {
            logger.warn("Invalid updateUrl for doc:", documentId, urlString)
            return nil
        }
        let startedAt = Date()
        let elapsedMs = { Int(Date().timeIntervalSince(startedAt) * 1000) }
        logger.debug(tag, "download start", documentId, "for", frame)
        do {
            let (data, response) = try await NetworkSession.data(from: url, timing: currentRequestTiming())
            guard let http = response as? HTTPURLResponse else {
                logger.warn("Non-HTTP response downloading update for doc:", documentId)
                return nil
            }
            guard http.statusCode == 200 else {
                logger.warn("Failed to download update for doc:", documentId, "status:", http.statusCode)
                return nil
            }
            // The server stamps X-Compressed on /r2/ responses. It is
            // hardcoded "false" today (compressData is an identity placeholder
            // server-side), but a body that says it is gzipped is gunzipped
            // here, matching JS's `decompressGzip` branch. A body that does not
            // decode is dropped rather than applied as garbage bytes (#2661).
            if (http.value(forHTTPHeaderField: "X-Compressed") ?? "false") == "true" {
                guard let inflated = Gzip.gunzip(data) else {
                    logger.warn("Failed to gunzip compressed update for doc:", documentId,
                                "bytes:", data.count)
                    return nil
                }
                logger.debug(tag, "download end", documentId, "for", frame,
                             "bytes:", inflated.count, "compressed:", data.count,
                             "ms:", elapsedMs())
                return inflated
            }
            logger.debug(tag, "download end", documentId, "for", frame,
                         "bytes:", data.count, "ms:", elapsedMs())
            return data
        } catch {
            logger.warn("Failed to download update for doc:", documentId, error.localizedDescription)
            return nil
        }
    }

    /// Apply a frame's server state, traced at `debug` with its size and how
    /// long the apply took.
    private func applyRemoteUpdate(_ documentId: String, data: Data, frame: String) {
        let startedAt = Date()
        documentManager.handleRemoteUpdate(documentId: documentId, updateData: data)
        logger.debug(
            frame == "syncStep2" ? "[open]" : "[sync]", "apply", documentId, "for", frame,
            "bytes:", data.count,
            "ms:", Int(Date().timeIntervalSince(startedAt) * 1000)
        )
    }

    /// What a server `error` frame's `detail` reaches the caller as.
    ///
    /// The room sends `code` at the TOP LEVEL (`{type, code, documentId,
    /// messageType, message}`) and, on some paths, a `detail` object as well.
    /// A caller that cannot see `code` cannot tell an upgrade refusal from a
    /// permission failure, so it is folded into the detail object — without
    /// displacing a `code` the server put there itself (#2661's shape).
    ///
    /// Takes the two fields it needs rather than the frame, so it adds no
    /// untyped-dictionary site of its own (`TransportSpineTests`' budget).
    private func errorFrameDetail(detail: Any?, code: String?) -> JSONValue? {
        let supplied = detail.flatMap {
            try? JSONCoding.decode(JSONValue.self, from: $0)
        }
        guard let code else { return supplied }
        guard case .object(var fields)? = supplied else {
            return .object(["code": .string(code)])
        }
        if fields["code"] == nil { fields["code"] = .string(code) }
        return .object(fields)
    }

    /// One format named on a refusal frame's typed detail.
    ///
    /// Read strictly, the way the room reads a declaration: only the number 2 is
    /// the large format, and anything else — an absent field, a string, a
    /// fraction — is the legacy one. The frame is the room's own and always
    /// carries both, so this is the boundary being a boundary rather than a case
    /// anybody expects to hit.
    private func declaredFormatIn(_ detail: JSONValue?, field: String) -> Int {
        guard case .object(let fields)? = detail,
              case .number(let value)? = fields[field]
        else { return 1 }
        return value == 2 ? 2 : 1
    }

    /// Fail every `openDocument` still waiting on `documentId`.
    func failAwaitingOpen(_ documentId: String, error: JsBaoError) {
        awaitingOpens.fail(documentId: documentId, error: error)
    }

    /// Whether the platform has refused this document on this connection.
    func isFormatRefused(_ documentId: String) -> Bool {
        lock.withLock { formatRefusedDocuments[documentId] != nil }
    }

    /// The refusal standing against this document on this connection, if any.
    func formatRefusal(_ documentId: String) -> JsBaoError? {
        lock.withLock { formatRefusedDocuments[documentId] }
    }

    /// Drop a format refusal, naming why it no longer applies.
    ///
    /// The mark is per open cycle, not per client: a document this app has
    /// closed no longer holds the belief that was refused, and an eviction has
    /// taken the row that carried it — which is the recovery the docs prescribe
    /// for a client whose row is confirmed stale. Kept for the life of the
    /// client instead, the mark would refuse every later handshake for the
    /// document and turn a second genuine refusal into a silent no-op, leaving
    /// the reopened document bound with no event and nothing told.
    ///
    /// Not cleared by a change to the recorded format, as the JS client's is:
    /// `DocumentManager.noteDocumentFormat` only ever fills a `nil`, so nothing
    /// on this client rewrites a format a row already names.
    func clearFormatRefusal(_ documentId: String, reason: String) {
        let removed = lock.withLock {
            formatRefusedDocuments.removeValue(forKey: documentId) != nil
        }
        guard removed else { return }
        logger.log("[#3764] format refusal cleared for", documentId, "—", reason)
    }

    /// Refuse ONE document because the platform and this client disagree about
    /// its format — decision D7.
    ///
    /// A document-scoped teardown, not a waiter failer: an open waiting on the
    /// network is failed, and a document already open with nothing waiting is
    /// closed under the app anyway. Leaving it bound would leave it reading and
    /// writing a layout the platform refuses to serve this client.
    ///
    /// What it does NOT do: close the connection (D1 — the socket's other
    /// documents are none of this document's business, and no close code is
    /// involved, so neither reconnect policy changes) or take any local data.
    /// The store, the rows and the unacknowledged writes are kept, so a
    /// corrected open publishes what this client wrote.
    func refuseDocumentFormat(
        _ documentId: String, declared: Int, actual: Int, message: String
    ) async {
        let error = JsBaoError(
            code: .documentFormatMismatch,
            message: message,
            details: [
                "documentId": .string(documentId),
                "declared": .number(Double(declared)),
                "actual": .number(Double(actual)),
            ]
        )

        let tornDown = await tearDownRefusedDocument(
            documentId, error: error,
            reason: "the platform serves it as format \(actual) and this client opened it as \(declared)"
        )
        guard tornDown else { return }

        eventEmitter.emit(ConnectionErrorEvent(
            message: message,
            documentId: documentId,
            messageType: "syncStep1",
            detail: .object([
                "code": .string(JsBaoErrorCode.documentFormatMismatch.rawValue),
                "declared": .number(Double(declared)),
                "actual": .number(Double(actual)),
            ])
        ))
        eventEmitter.emit(DocumentFormatMismatchEvent(
            documentId: documentId,
            declared: declared,
            actual: actual,
            error: error
        ))
    }

    /// Refuse ONE document because the platform no longer serves its format:
    /// a large document (`documentFormat: 2`). The same document-scoped
    /// teardown as a format disagreement — an open waiting on it fails, a
    /// document already open is closed under the app, nothing more is sent
    /// for it on this connection, and its local store is left as it was.
    func refuseUnsupportedDocumentFormat(
        _ documentId: String,
        error: JsBaoError,
        messageType: String? = nil,
        detail: JSONValue? = nil
    ) async {
        let tornDown = await tearDownRefusedDocument(
            documentId, error: error, reason: "its format is no longer served"
        )
        guard tornDown else { return }
        eventEmitter.emit(ConnectionErrorEvent(
            message: error.message,
            documentId: documentId,
            messageType: messageType,
            detail: detail ?? .object([
                "code": .string(JsBaoErrorCode.documentFormatUnsupported.rawValue),
            ])
        ))
    }

    /// The teardown both refusals share. Answers whether this call tore the
    /// document down; `false` — the document was not held, or was already
    /// refused — means only a waiting open was failed.
    private func tearDownRefusedDocument(
        _ documentId: String, error: JsBaoError, reason: String
    ) async -> Bool {
        // The refusal is CLAIMED before any waiting open is released. Failing the
        // wait resumes the open's task, and its abort path removes the document
        // it had registered — concurrently, since nothing here is actor-isolated.
        // Checked after that, "is it held?" could read the open's own abort and
        // skip the mark and the event, and the next open would retry a
        // disagreement this client had already been told about.
        let firstRefusal: Bool = lock.withLock {
            guard documentManager.getDocument(documentId) != nil else { return false }
            guard formatRefusedDocuments[documentId] == nil else { return false }
            formatRefusedDocuments[documentId] = error
            return true
        }
        guard firstRefusal else {
            // An open WAITING on this document is failed whether or not the
            // document is still held: the wait is the caller's, and it has to
            // be told.
            failAwaitingOpen(documentId, error: error)
            // E6 — a document this client does not hold has nothing to tear
            // down; E12 — a second frame for the same document is not a second
            // teardown.
            logger.debug(
                "[#3764] format refusal not acted on (not held, or already refused):",
                documentId
            )
            return false
        }

        logger.error("[#3764] Document refused:", documentId, "—", reason)

        // Nothing may keep re-syncing a document the room refuses.
        clearSyncWatchdog(documentId)
        // The queued frames are DROPPED rather than flushed: every one of them
        // was built against the overlay of a document the room will not serve
        // this client, and the durable pending log is what carries those writes
        // to the open that agrees.
        discardQueuedOutboundUpdates(documentId: documentId)
        disconnectFromSharedModels(documentId: documentId)
        // A document opened with `retainLocal: false` evicts at close, and
        // `CloseDocumentOptions()` does not stop it: that setting says "do not
        // keep this on the device", which is a statement about a document the
        // platform serves, not about one it has just refused. Downgraded here —
        // the same lever the client's own close uses when the server has not
        // confirmed the writes — so the store, the rows and the unacknowledged
        // writes survive, which is what this teardown promises.
        documentManager.preserveLocalOnClose(documentId)
        // Through the MANAGER rather than this client's own `closeDocument`:
        // that one flushes the outbound queue first, which is exactly what must
        // not happen, and evicts nothing either way.
        await documentManager.closeDocument(
            documentId: documentId, options: CloseDocumentOptions()
        )
        // Only now is the waiting open released: the preserving close above has
        // already run, so the open's own abort finds nothing left to remove and
        // cannot race it.
        failAwaitingOpen(documentId, error: error)
        return true
    }

    func handleWebSocketMessage(_ text: String) async {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            logger.warn("Invalid WebSocket message")
            return
        }

        // The server uses `type` as the message category (what we're
        // switching on) and `action` as a sub-action within that
        // category (e.g. `{type: "invitation", action: "created"}`).
        // This reads as `action` in the local var for historical
        // naming reasons, but it's a message *type* dispatch. Preferring
        // `action` over `type` (the previous implementation) meant
        // every message carrying both fields matched on its sub-action
        // string ("created", "updated", "accepted", …) and silently
        // fell through the switch — so `invitation` events, `docMetadata`
        // events, etc. never reached their subscribers. The JS client at
        // `src/client/JsBaoClient.ts` routes on `data.type` for exactly
        // this reason.
        let action = json["type"] as? String ?? json["action"] as? String ?? ""
        let roomId = json["roomId"] as? String ?? json["documentId"] as? String

        switch action {
        case "error" where json["context"] as? String == "channel.subscribe":
            // #3278 (JS #3184) — a refused channel subscribe is a scoped
            // answer to one request, not a fault on the connection, so it
            // settles that channel's pending join instead of being emitted as
            // a connection error. The frame echoes the channel precisely so
            // this can find the right one.
            let channel = json["channel"] as? String ?? ""
            logger.warn("Channel subscribe refused", "channel:", channel)
            if !channel.isEmpty {
                settleChannelSubscribe(channel, .failure(JsBaoError(
                    code: .channelSubscribeFailed,
                    message: "subscribeToChannel: \(json["message"] as? String ?? "the grant was not accepted")",
                    details: ["channel": .string(channel)]
                )))
            }

        case "error" where json["code"] as? String
                == JsBaoErrorCode.documentFormatMismatch.rawValue && roomId != nil:
            // #3764 — the platform and this client disagree about ONE document's
            // format. A document-scoped teardown (D7), and no close: the
            // connection's other documents are untouched (D1). Routed AHEAD of
            // the generic arm below, because the teardown owns this frame's
            // notification: it emits the one `ConnectionErrorEvent` for a
            // document it tore down, and none for a document this client no
            // longer holds (E6), as the JS client does.
            let documentId = roomId ?? ""
            // Read off the TYPED detail `errorFrameDetail` builds, rather than
            // casting the frame again: one decoding of one field, not two.
            let detail = errorFrameDetail(
                detail: json["detail"], code: json["code"] as? String
            )
            let declared = declaredFormatIn(detail, field: "declared")
            let actual = declaredFormatIn(detail, field: "actual")
            await refuseDocumentFormat(
                documentId,
                declared: declared,
                actual: actual,
                message: json["message"] as? String
                    ?? "Document \(documentId) is format \(actual); this client "
                        + "opened it as format \(declared)."
            )

        case "error" where json["code"] as? String
                == JsBaoErrorCode.documentFormatUnsupported.rawValue && roomId != nil:
            // The platform no longer serves this document's format (a large
            // document). A document-scoped teardown, as for a mismatch: an open
            // waiting on it fails with the typed error instead of timing out,
            // nothing more is sent for it, and its local store is kept.
            let documentId = roomId ?? ""
            logger.warn("Document format unsupported:", documentId, json["message"] as? String ?? "")
            await refuseUnsupportedDocumentFormat(
                documentId,
                error: documentFormatUnsupported(
                    documentId: documentId, message: json["message"] as? String
                ),
                messageType: json["messageType"] as? String,
                detail: errorFrameDetail(detail: json["detail"], code: json["code"] as? String)
            )

        case _ where Self.isRecordLogFrame(
            type: action, messageType: json["messageType"] as? String, code: json["code"] as? String
        ):
            // A record-log (format-3) document's conversation: every `record.*`
            // frame, and every error answering one, goes to its session.
            if let frame = try? JSONValue.typedRow(from: json, subject: "A record frame") {
                await routeRecordLogFrame(frame)
            }

        case "error":
            // Server-side rejection of something this client sent (bad frame,
            // permission failure, invalid message). JS surfaces it as
            // `connection-error` with the server's context attached; dropping
            // it here made every rejected operation fail silently (#2661).
            let detail = errorFrameDetail(
                detail: json["detail"], code: json["code"] as? String
            )
            logger.warn("Server error:", json["message"] as? String ?? "",
                        "doc:", roomId ?? "", "messageType:", json["messageType"] as? String ?? "")
            eventEmitter.emit(ConnectionErrorEvent(
                message: json["message"] as? String,
                documentId: roomId,
                messageType: json["messageType"] as? String,
                detail: detail
            ))

        case "availability":
            // Document-availability push: carries the server's view of whether
            // the document is synced and, optionally, its metadata. JS applies
            // both and wakes any open waiting on the network; Swift used to
            // rely on the 350ms retry loop alone.
            guard let roomId = roomId else { return }
            if let synced = json["synced"] as? Bool {
                documentManager.applyAvailabilitySyncState(roomId, synced: synced)
            }
            if let metadataAny = json["metadata"],
               let metadata = (try? JSONCoding.decode(JSONValue.self, from: metadataAny))?.objectValue {
                documentManager.applyServerMetadata(
                    roomId,
                    metadata: metadata,
                    action: json["action"] as? String,
                    changedFields: json["changedFields"] as? [String]
                )
            }

        case "pendingCreateCommitted":
            guard let roomId = roomId else { return }
            documentManager.handlePendingCreateCommitted(roomId)

        case "pendingCreateFailed":
            guard let roomId = roomId else { return }
            documentManager.handlePendingCreateFailed(roomId, reason: json["reason"] as? String)

        case "refreshAwareness":
            // A peer joined the document and asked everyone already present to
            // republish. Without this the client's presence stays invisible to
            // the newcomer until the app happens to call `setAwareness` again.
            guard let roomId = roomId else { return }
            await rebroadcastLocalAwareness(documentId: roomId)

        case "syncStep1":
            // Server sends its state vector; respond with our diff (syncStep2)
            // when we owe it one. This enables bidirectional sync — the server
            // gets any data we have that it doesn't (e.g. offline edits). The
            // decision of whether we owe a diff at all (docHash comparison and
            // write permission, #2665) lives in the document manager.
            guard let roomId = roomId,
                  let stateVectorB64 = json["stateVector"] as? String else { return }
            let serverDocHash = json["docHash"] as? String
            // Whether a diff is owed at all is decided HERE, on the loop: it is
            // pure local state, and the two answers that owe nothing mark the
            // document synced, which an application parked on `.sync` is
            // waiting for.
            guard documentManager.owesSyncStep2Diff(
                documentId: roomId, serverDocHash: serverDocHash
            ) else { return }
            // Building it is another matter. An oversize diff is UPLOADED
            // before it is answered, and the `getUploadUrl` reply that upload
            // waits for arrives as a frame on this very loop — awaited here it
            // deadlocks until the waiter times out and the answer is never
            // sent. So the build goes to the document's outbound lane (#3559).
            runOffReceiveLoop(roomId) { client in
                guard let responseMsg = await client.documentManager
                    .buildSyncStep2Response(
                        documentId: roomId,
                        serverStateVectorBase64: stateVectorB64
                    ) else { return }
                try? await client.wsManager.send(responseMsg)
            }

        case "syncStep2":
            guard let roomId = roomId else { return }
            // The server sent state for this document, so this cycle is not the
            // "server thinks we're already in sync" case (#2664, C14). Recorded
            // for the frame itself, before the payload is resolved — JS records
            // it at the top of `handleUpdate` for the same reason.
            noteSyncStep2Received(roomId)
            if let update = json["update"] as? String {
                if let data = Data(base64Encoded: update) {
                    applyRemoteUpdate(roomId, data: data, frame: "syncStep2")
                } else {
                    documentManager.handleRemoteUpdate(documentId: roomId, updateBase64: update)
                }
            } else if let updateUrl = json["updateUrl"] as? String {
                // Payloads over the server's MAX_UPDATE_SIZE arrive as an R2
                // URL instead of an inline update (JS parity: handleUpdate's
                // updateUrl branch). Await the download here — the message
                // pump processes frames sequentially, so the trailing
                // syncComplete isn't handled until the full state is applied.
                if let data = await downloadRemoteUpdate(
                    from: updateUrl, documentId: roomId, frame: "syncStep2"
                ) {
                    applyRemoteUpdate(roomId, data: data, frame: "syncStep2")
                } else {
                    // The frame was received but its state never reached the
                    // document, so the syncComplete that ends this cycle must
                    // not be reported to the app as the recovery (#3390).
                    lock.withLock { _ = syncStep2PayloadFailedFor.insert(roomId) }
                }
            } else {
                // JS parity: "No update and no updateUrl — nothing reached
                // the Y.Doc". Never drop this silently (#2474).
                logger.warn("syncStep2 carried neither update nor updateUrl for doc:", roomId)
            }

        case "syncComplete":
            guard let roomId = roomId else { return }
            // The cycle finished, so nothing is owed — cancel the watchdog
            // before anything else can re-arm it (#2664, C7).
            clearSyncWatchdog(roomId)
            // Decide the stale-state question BEFORE `handleSyncComplete`
            // reports the document as synced: an open parked on the `.sync`
            // event has to be able to see that a reset is in flight and keep
            // waiting rather than return the still-empty document. JS orders
            // the two the same way.
            let staleResetScheduled = handleSyncCompleteStaleCheck(roomId)
            // The frame's `synced` field is optional and absent on the happy
            // path, so only an explicit `false` means the round-trip did not
            // leave the document in sync. JS resolves it identically
            // (`data.synced === false ? false : true`) — #2666.
            let syncedVerdict = (json["synced"] as? Bool) != false
            // A Yjs handshake that completed is the room's answer "this is an
            // ordinary document". Recording it is what lets this client keep
            // Foundation's receive limit for this document in every later
            // session.
            if syncedVerdict, !isRecordLogDocument(roomId) {
                documentManager.noteDocumentFormat(roomId, 1)
            }
            documentManager.handleSyncComplete(documentId: roomId, synced: syncedVerdict)
            reconcileUnsyncedAfterSync(documentId: roomId, synced: syncedVerdict)
            // The document converged after the app was told its sync was
            // failing, so the app hears that it can drop the warning (#3390).
            // Not when this completion is the stale-state case: the document
            // is about to be reset and re-synced and still has no server
            // state, so the error it was warned about stands until the re-sync
            // completes for real. Nor when the cycle's syncStep2 carried an
            // `updateUrl` whose download failed: the frame counted as received
            // above, but no server state reached the document, so the app
            // would be told to clear its warning over a document still stale.
            // The error stands and a later cycle that applies reports it. The
            // flag is read, not consumed: the server closes one cycle with
            // more than one syncComplete (another follows the client's answer
            // to the server's own syncStep1), and every one of them belongs to
            // the cycle whose payload failed. The next syncStep1 clears it.
            let payloadFailed = lock.withLock { syncStep2PayloadFailedFor.contains(roomId) }
            if payloadFailed {
                logger.warn(
                    "syncComplete after a syncStep2 payload that did not apply; not reporting recovery",
                    roomId
                )
            } else if syncedVerdict, !staleResetScheduled {
                reportSyncRecovered(roomId)
            }

        case "getUploadUrlResponse":
            // The room's answer to `requestUploadUrl`. Routed by `requestId`,
            // which the room echoes, so two uploads in flight on the same
            // document cannot resolve each other (#3559).
            guard let requestId = json["requestId"] as? String,
                  let uploadId = json["uploadId"] as? String,
                  let url = json["url"] as? String else { return }
            resolveUploadUrlWaiter(requestId: requestId, result: (uploadId, url), outcome: .answered)

        case "stateVectorCheckResponse":
            // Server's verdict for a `checkStateVector` round-trip. The
            // response is stamped with the originating documentId/roomId
            // by the relay (same as syncComplete), so route it back to the
            // waiter parked on that doc.
            guard let roomId = roomId else { return }
            handleStateVectorCheckResponse(
                documentId: roomId,
                includesWrites: json["includesWrites"] as? Bool ?? false,
                inSync: json["inSync"] as? Bool ?? false
            )

        case "update":
            guard let roomId = roomId else { return }
            noteSyncStep2Received(roomId)
            if let update = json["update"] as? String {
                documentManager.handleRemoteUpdate(documentId: roomId, updateBase64: update)
            } else if let updateUrl = json["updateUrl"] as? String {
                // Large broadcast updates (a peer's >MAX_UPDATE_SIZE upload)
                // are relayed as an R2 URL, same as oversized syncStep2.
                if let data = await downloadRemoteUpdate(
                    from: updateUrl, documentId: roomId, frame: "update"
                ) {
                    applyRemoteUpdate(roomId, data: data, frame: "update")
                } else {
                    return
                }
            } else {
                logger.warn("update frame carried neither update nor updateUrl for doc:", roomId)
                return
            }
            // `.documentSyncStateChanged` (state "synced") is what a
            // reload-on-remote-write loader subscribes to. It replaced the
            // Swift-only `.remoteUpdate` event, removed in #2367.
            eventEmitter.emit(DocumentSyncStateChangedEvent(documentId: roomId, state: "synced"))

        case "awareness":
            // Wire format: `states` is an array of `[clientId, state]`
            // tuples (see `src/doc-worker/awareness.ts` and the JS client's
            // `sendAwarenessState`); `state == null` means removal. Apply
            // the frame and emit a JS-shaped **delta** event
            // (added/updated/removed client IDs) — #996.
            guard let roomId = roomId,
                  let states = json["states"] as? [[Any]] else { return }
            let delta = documentManager.applyRemoteAwarenessStates(roomId, states: states)
            if !delta.isEmpty {
                eventEmitter.emit(AwarenessEvent(
                    documentId: roomId,
                    added: delta.added,
                    updated: delta.updated,
                    removed: delta.removed
                ))
            }

        case "syncPerf":
            // Server sync-timing telemetry, sent only when our syncStep1
            // carried `requestPerf: true` (see
            // `OpenDocumentOptions.requestSyncPerf`). Same payload shape as
            // JS: `{ documentId, timings, clientTimings? }`. `clientTimings`
            // is derived from the per-phase capture in DocumentManager
            // (`getSyncTimings`), mirroring JS's syncPerf handler.
            guard let roomId = roomId else { return }
            let timingsAny = json["timings"] as? [String: Any] ?? [:]
            let timings = (try? JSONValue.typedRow(from: timingsAny, subject: "syncPerf timings")) ?? [:]

            // Assemble clientTimings exactly like JS: if syncComplete
            // hasn't yet stamped clientTotalMs (the already-in-sync case
            // where syncPerf can arrive first), compute it now from the
            // syncStep1 anchor, then strip the internal `syncStep1SentAt`
            // before emitting.
            var clientTimings: [String: JSONValue]? = nil
            if var raw = documentManager.getSyncTimings(roomId) {
                if let sentAt = raw["syncStep1SentAt"], raw["clientTotalMs"] == nil {
                    raw["clientTotalMs"] = Date().timeIntervalSince1970 * 1000.0 - sentAt
                }
                raw.removeValue(forKey: "syncStep1SentAt")
                // `raw` is `[String: Double]`, so this is a direct wrap —
                // no `JSONValue.typedRow` dynamic-cast chain needed.
                clientTimings = raw.mapValues { JSONValue.number($0) }
            }

            eventEmitter.emit(SyncPerfEvent(
                documentId: roomId,
                timings: timings,
                clientTimings: clientTimings
            ))

        case "serverDocuments":
            if let docs = json["documents"] as? [[String: Any]] {
                await documentManager.handleServerDocuments(docs)
            }

        case "permission":
            guard let roomId = roomId,
                  let permStr = json["permission"] as? String,
                  let perm = DocumentPermission(rawValue: permStr) else { return }
            documentManager.setPermission(roomId, permission: perm)

        case "notification":
            // Server-pushed live mirror of a durable in-app notification
            // (#779 / #1601). JS emits a fully-typed `NotificationEvent`
            // (`handleNotificationMessage` in `src/client/JsBaoClient.ts`);
            // mirror that by decoding the frame into the typed struct. Required
            // fields fall back to "" when the frame omits them (it shouldn't);
            // optional fields stay nil. The durable inbox row is the source of
            // truth — fetch it via `client.notifications.list()`.
            let notificationEvent = NotificationEvent(
                notificationId: json["notificationId"] as? String ?? "",
                title: json["title"] as? String ?? "",
                body: json["body"] as? String ?? "",
                iconUrl: json["iconUrl"] as? String,
                deepLink: json["deepLink"] as? String,
                sourceRef: json["sourceRef"] as? String,
                createdAt: json["createdAt"] as? String ?? ""
            )
            eventEmitter.emit(notificationEvent)

        case "document:access-request-created", "db3:access-request-created":
            // An access request on a document this user owns (#5519); a db3
            // request also sends the `db3:` frame, with the same fields. JS
            // emits the frame under its own name; the typed struct mirrors it.
            // A frame missing a required field is dropped, not half-emitted.
            guard let event = try? JSONCoding.decode(DocumentAccessRequestCreatedEvent.self, from: json) else {
                logger.warn("Dropping \(action) frame: a required field is missing")
                break
            }
            if action == "db3:access-request-created" {
                eventEmitter.emit(Db3AccessRequestCreatedEvent(event))
            } else {
                eventEmitter.emit(event)
            }

        case "db3:changed":
            // The change feed (#6886): one event per frame. An entry missing a
            // required field is left out and sets `more`; a frame without its
            // list is dropped. Nothing else happens: `db3.changes` is the truth.
            switch Db3FeedFrameRead.read(json["changes"], more: json["more"], entry: Db3LiveChange.fromFrameEntry, build: Db3ChangedEvent.init) {
            case .event(let event): eventEmitter.emit(event)
            case .noList: logger.warn("Dropping a db3:changed frame: its changes are not a list")
            case .empty: break
            }

        case "source:changed":
            switch Db3FeedFrameRead.read(json["sources"], more: json["more"], entry: Db3LiveSourceChange.fromFrameEntry, build: SourceChangedEvent.init) {
            case .event(let event): eventEmitter.emit(event)
            case .noList: logger.warn("Dropping a source:changed frame: its sources are not a list")
            case .empty: break
            }

        case "document:access-request-resolved", "db3:access-request-resolved":
            // An access request was approved or denied (#5519): sent to the
            // requester and to every owner. Decoded and dropped as above.
            guard let event = try? JSONCoding.decode(DocumentAccessRequestResolvedEvent.self, from: json) else {
                logger.warn("Dropping \(action) frame: a required field is missing")
                break
            }
            if action == "db3:access-request-resolved" {
                eventEmitter.emit(Db3AccessRequestResolvedEvent(event))
            } else {
                eventEmitter.emit(event)
            }

        case "meUpdated":
            // The me record carries app-defined custom fields, so the payload is
            // wrapped as a `JSONValue` rather than typed field by field. The
            // whole frame goes in: the event reads `value` out of it for the
            // typed field and keeps the frame for the legacy callback bridge,
            // which must reproduce what subscribers received before. A frame
            // that somehow isn't representable as JSON is dropped rather than
            // emitted half-decoded.
            if let frame = try? JSONCoding.decode(JSONValue.self, from: json) {
                eventEmitter.emit(MeUpdatedEvent(serverFrame: frame))
            } else {
                logger.warn("Dropping meUpdated frame: payload is not representable as JSON")
            }

        case "docMetadata":
            // Server-pushed metadata change. Carries `action` ∈ {created,
            // updated, deleted, evicted}, plus the new metadata blob (nil
            // on delete/revoke).
            //
            // The frame is *applied*, not just announced (#2662): it merges
            // into the local metadata cache and persistence, stamps the sync
            // timestamps, deletes the local entry when `metadata` is null, and
            // applies any permission it carries so `isDocumentReadOnly` flips
            // mid-session. `DocumentManager.applyDocumentMetadataUpdate` emits
            // the `DocumentMetadataChangedEvent` at the end of that work,
            // which is the same event subscribers saw before. Mirrors
            // `handleDocumentMetadataUpdate` in `src/client/JsBaoClient.ts`.
            guard let docId = roomId else { return }
            let actionStr = json["action"] as? String ?? "updated"
            var metadata: [String: JSONValue]?
            if let rawMetadata = json["metadata"] as? [String: Any] {
                // A blob we can't decode must not be mistaken for `null` —
                // that would delete the document's local state on a parse bug.
                guard let typed = try? JSONValue.typedRow(from: rawMetadata, subject: "docMetadata metadata") else {
                    logger.warn("Dropping docMetadata frame: metadata is not representable as JSON")
                    return
                }
                metadata = typed
            }
            let changedFields = json["changedFields"] as? [String]
            // #5888 — the user lost their access to it: the last frame heard
            // wins, so a grant heard before no longer stands.
            if actionStr == "deleted" { _db3Lifecycle?.accessRevoked(docId) }
            // #6748 — a db3 this user may no longer reach: its session would
            // hear the room's refusal only at its next write or reconnect, so
            // it re-handshakes now. A refusal turns its subscriptions `gone`
            // at once; a user who still has access is simply re-opened.
            // Mirrors `handleDocumentMetadataUpdate` in `src/client/JsBaoClient.ts`.
            if actionStr == "deleted" { await restartRecordLogSession(docId) }
            await documentManager.applyDocumentMetadataUpdate(
                documentId: docId,
                metadata: metadata,
                changedFields: changedFields,
                action: actionStr,
                source: "server"
            )

        case "auth_required", "auth_failed":
            // The server is telling us this connection's token is expiring or
            // no longer valid. It holds the socket open for a grace period
            // first (`src/connection-worker.ts`), so a refresh landing inside
            // that window keeps the connection rather than costing a close, a
            // reconnect and a re-sync of every open document. The refreshed
            // token reaches the server through `pushAuthTokenToSocket`, which
            // every applied token goes through. #2660.
            await handleWsAuthChallenge(
                reason: json["reason"] as? String ?? json["message"] as? String
            )

        case "auth_success":
            // The server accepted the token we pushed. Surfaced so an app can
            // observe that the live connection re-authenticated; the token
            // itself is already applied.
            if let token = authController.getToken() {
                eventEmitter.emit(AuthSuccessEvent(
                    token: token, previousToken: nil, cause: "websocket"
                ))
            }

        case "token_refresh":
            // A token the server pushed at us. Ignored when it carries nothing
            // usable — applying an empty token would sign the user out over a
            // malformed frame.
            guard let pushed = json["token"] as? String, !pushed.isEmpty else {
                logger.warn("Ignoring token_refresh frame with no token")
                break
            }
            // Not `updateToken`: that entry point is the app signing itself in
            // (and lifts the logout guard). A token the server pushed is the
            // background rotation the guard exists to catch.
            authController.applyServerPushedToken(pushed)

        case "channel.subscribed":
            // The server's ack for one channel: it carries the membership's
            // expiry, so store it on the held grant, then settle only that
            // channel's waiting joins (#3278). An ack nothing waits on — a
            // duplicate, or a channel this client never joined — updates the
            // expiry it can and settles nothing.
            guard let channel = json["channel"] as? String, !channel.isEmpty else { break }
            let expiresAt = Self.epochMilliseconds(json["expiresAt"])
            channelRegistry.updateExpiresAt(channel, expiresAt: expiresAt)
            settleChannelSubscribe(channel, .success(expiresAt))

        case "channel.unsubscribed":
            // Nothing to settle: `unsubscribeFromChannel` has already dropped
            // the registration, and the ack exists so a client CAN wait for it.
            logger.debug("[channel] unsubscribed", json["channel"] as? String ?? "")

        case "channel.message":
            // A function published to a channel this client holds. Delivered to
            // whoever listens, as JS does — the server is the membership
            // authority, so a frame for a channel nobody holds here is inert
            // rather than an error (#3278).
            guard let channel = json["channel"] as? String,
                  let functionKey = json["functionKey"] as? String else {
                logger.debug("[channel] dropping malformed channel.message frame")
                break
            }
            eventEmitter.emit(ChannelMessageEvent(
                channel: channel,
                payload: Self.framePayload(json["payload"]),
                functionKey: functionKey,
                sentAt: json["sentAt"] as? String ?? ""
            ))

        case "agentSession":
            // A session the user owns or belongs to changed for them (JS
            // `handleAgentSessionMessage`). Decoded whole; a frame that does
            // not decode is logged and dropped, never emitted half-read.
            guard let event = try? JSONCoding.decodeData(AgentSessionChangedEvent.self, from: Data(text.utf8)) else {
                logger.warn("Dropping agentSession frame: it does not decode")
                break
            }
            eventEmitter.emit(event)

        case "direct.message":
            // A function sent straight to this user or connection
            // (`ctx.users.send` / `ctx.connections.send`). Decode and emit,
            // nothing else: no registry, no grant, no reconnect step (#3278;
            // JS `handleDirectMessage`). A frame nobody is listening for is not
            // an error, and a malformed one is logged and dropped rather than
            // allowed to disturb the socket.
            guard let functionKey = json["functionKey"] as? String else {
                logger.debug("[directMessage] dropping malformed direct.message frame")
                break
            }
            eventEmitter.emit(DirectMessageEvent(
                payload: Self.framePayload(json["payload"]),
                functionKey: functionKey,
                sentAt: json["sentAt"] as? String ?? ""
            ))

        default:
            logger.debug("Unhandled WS message:", action)
        }
    }

    // MARK: - Mid-connection auth (#2660)

    /// Challenge-driven refreshes allowed on one connection.
    ///
    /// A bound is needed because the server does **not** close the socket when
    /// it refuses a pushed token — `ConnectionWorker.handleTokenRefresh` sends
    /// `auth_failed` and returns. So a token the server keeps refusing (signing
    /// in as a different user on a socket authenticated as the previous one)
    /// would otherwise cycle push → `auth_failed` → refresh → push at HTTP
    /// speed, with no backoff to slow it down, since a successful refresh
    /// resets the backoff. Three leaves room for a genuine expiry plus a retry.
    static let maxWsAuthChallengeRefreshes = 3

    /// Refresh the access token in answer to an `auth_required` /
    /// `auth_failed` frame. Only one refresh runs at a time: the server can
    /// send both frames for the same expiry, and a burst must not spend two
    /// round trips. Port of the JS client's `wsAuthRefreshInFlight` guard.
    ///
    /// Nothing is sent from here. A successful refresh applies the token, and
    /// applying a token is what pushes it to the socket — the same path a
    /// background refresh or an interactive sign-in takes.
    private func handleWsAuthChallenge(reason: String?) async {
        enum Claim { case granted, inFlight, exhausted }
        // One critical section, so two challenges cannot both read a budget of
        // one and both claim it.
        let claim = lock.withLock { () -> Claim in
            if wsAuthRefreshInFlight { return .inFlight }
            guard wsAuthChallengeRefreshes < Self.maxWsAuthChallengeRefreshes else {
                return .exhausted
            }
            wsAuthChallengeRefreshes += 1
            wsAuthRefreshInFlight = true
            return .granted
        }
        switch claim {
        case .inFlight:
            logger.debug("WS auth challenge ignored — a refresh is already in flight")
            return
        case .exhausted:
            logger.warn(
                "WS auth challenge ignored — this connection has spent its refresh budget"
            )
            return
        case .granted:
            break
        }
        logger.warn("WS authentication challenged:", reason ?? "unspecified")
        let refreshed = await authController.handleAuthChallenge(reason: reason)
        lock.withLock { wsAuthRefreshInFlight = false }
        if refreshed {
            logger.log("Access token refreshed; awaiting auth_success")
        } else {
            logger.warn("Access token refresh after WS challenge did not succeed")
        }
    }

    /// Re-authenticate the open socket with a token that has just been applied
    /// for the user it was opened as (a rotation). The token goes out in band
    /// as `{type:"auth", token}`; the server re-validates it on the existing
    /// connection and answers `auth_success` or `auth_failed`
    /// (`ConnectionWorker.handleTokenRefresh`). Nothing is torn down, so no
    /// document re-syncs.
    ///
    /// The server refuses another user's token *without* closing the
    /// connection, so an account switch never comes here: `handleTokenApplied`
    /// replaces the socket first. A user that cannot be read, on either side,
    /// is not a known change, and the server decides on the push.
    ///
    /// Only `socket`, the one judged to be this token's user's, is sent it. If
    /// it is gone the next connect carries the current token in its handshake.
    private func reauthenticate(_ socket: URLSessionWebSocketTask, with token: String) async {
        let frame = ["type": "auth", "token": token]
        guard let data = try? JSONSerialization.data(withJSONObject: frame),
              let text = String(data: data, encoding: .utf8) else { return }
        do {
            try await wsManager.send(text, onOpenSocket: socket)
            // #7028 — the socket now carries `token`: its operations belong
            // to that token's session when it is still the one in force, and
            // are never reported otherwise.
            let credentials = RequestCredentials.current(authController)
            socketReportingMark.set(credentials.token == token ? credentials.mark : credentials.mark.unreportable)
            logger.debug("Pushed refreshed token to the server")
        } catch {
            // The socket died between the check and the send. The reconnect
            // carries the new token in its handshake, so there is nothing
            // to retry here.
            logger.warn("Failed to push refreshed token:", error.localizedDescription)
        }
    }

    /// The user a token identifies, or nil when it carries no usable claim.
    /// The derivation is `AuthController`'s, so "same user?" here answers the
    /// same way `getUserId()` does — including the canonical nested
    /// `payload.user.userId` claim the server issues (audit item A11).
    static func userId(ofToken token: String) -> String? {
        AuthController.extractUserId(from: AuthController.parseJwtPayload(token: token))
    }

    // MARK: - Outbound unsynced flag

    // The flag lives in `DocumentManager` but every transition is decided from
    // state this class guards with `lock` (`pendingUpdates` +
    // `outboundEnqueuesInProgress`). Deciding and applying can't happen in one
    // critical section without nesting `lock` inside `DocumentManager`'s lock,
    // so instead each decision is stamped with a sequence taken under `lock`
    // and applied newest-decision-wins. That keeps a mark and a concurrent
    // clear applied in the order they were decided, in both interleaving
    // directions, without adding a `lock` → `DocumentManager.lock` ordering
    // edge a future DocumentManager callback could deadlock against.
    //
    // The invariant both decision sites enforce (#2105): the flag is cleared
    // for a document only at a moment when that document has no local update
    // that is queued, mid-enqueue, or drained-but-unconfirmed. The third case
    // used to be invisible — the flush removed the batch from `pendingUpdates`
    // before awaiting the sends — so an overlapping flush could clear the flag
    // over an unsent edit. `flushOutboundUpdates` now keeps each update in
    // `pendingUpdates` until the socket has accepted it, and takes per-document
    // ownership of the drain, so "drained" and "confirmed sent" are the same
    // instant. Anything that later actorizes this path must carry that
    // invariant rather than assume actor isolation subsumes it.
    //
    // Note the `lock` → `DocumentManager.lock` edge is avoided, not the
    // deadlock hazard in general: `unsyncedFlagApplyLock` *is* held across the
    // `markUnsyncedLocalChanges` call, so a future DocumentManager callback
    // fired under DM's own lock that reached `queueOutboundUpdate` would
    // deadlock against `unsyncedFlagApplyLock` much as it would have against
    // `lock` under the nesting alternative. What this buys is a narrower
    // exposure — `unsyncedFlagApplyLock` guards one map and one DM call,
    // whereas `lock` guards every outbound-queue mutation in this class.

    /// Apply an unsynced-flag decision made at `seq`, dropping it if a newer
    /// decision for the same document has already been applied.
    private func applyUnsyncedFlag(_ documentId: String, _ value: Bool, seq: UInt64) {
        unsyncedFlagApplyLock.withLock {
            guard seq > (unsyncedFlagAppliedSeq[documentId] ?? 0) else { return }
            unsyncedFlagAppliedSeq[documentId] = seq
            documentManager.markUnsyncedLocalChanges(documentId, value)
        }
    }

    /// Take the next flag-decision sequence. Caller must hold `lock`.
    private func nextUnsyncedFlagSeqLocked() -> UInt64 {
        unsyncedFlagSeq += 1
        return unsyncedFlagSeq
    }

    /// Outcome of the shared clear guard: either a decision sequence to clear
    /// the flag with, or the reason the clear was refused (logged by the
    /// caller, outside `lock`).
    private enum UnsyncedClearDecision {
        case clear(seq: UInt64)
        case blocked(reason: String)
    }

    // #3559 — the merge budget is gone.
    //
    // A flush used to merge only the longest prefix of the queue that fit
    // 102400 bytes, and the reason was spelled out where it stood: Swift's
    // outbound path had no R2 upload flow, so a merged frame past that size
    // could only go out inline. It does have one now, and it switches at the
    // same size the JS client does, on both outbound paths — so a flush merges
    // the WHOLE queue into one frame, as `flushLocalUpdates` does, and the
    // outbound path decides how that frame travels.
    //
    // The partial-claim machinery it shared a reason with stays: a write can
    // still commit between the batch being chosen and the frame being stamped,
    // so a claim is still over exactly the updates the frame carries.

    /// What a flush owner's peek at its document's queue found.
    private enum OutboundFlushPeek {
        /// The queued updates to send - merged into ONE wire frame (JS
        /// parity: `flushLocalUpdates` sends `Y.mergeUpdates(queued)`),
        /// the whole queue whatever it weighs.
        case next([[UInt8]])
        /// Nothing queued — try to release ownership and clear the flag.
        case drained
        /// This flush's ownership token was revoked (`closeDocument` /
        /// `destroy`), so it must exit without touching any shared state.
        case revoked
    }

    /// The one place that decides whether the outbound unsynced flag may be
    /// cleared for a document. Both decision sites (`flushOutboundUpdates` and
    /// `reconcileUnsyncedAfterSync`) route through it so their conditions
    /// cannot drift apart. Caller must hold `lock`.
    ///
    /// The flag may clear only when the document has no local update that is
    /// mid-enqueue (marked but not yet appended), queued (which now includes a
    /// batch whose send hasn't been confirmed), or being drained by another
    /// flush.
    private func unsyncedClearDecisionLocked(_ documentId: String) -> UnsyncedClearDecision {
        guard (outboundEnqueuesInProgress[documentId] ?? 0) == 0 else {
            return .blocked(reason: "enqueueInProgress")
        }
        guard pendingUpdates[documentId]?.isEmpty ?? true else {
            return .blocked(reason: "pendingQueued")
        }
        guard outboundFlushOwner[documentId] == nil else {
            return .blocked(reason: "flushInProgress")
        }
        return .clear(seq: nextUnsyncedFlagSeqLocked())
    }

    /// Apply a clear decision taken under `lock`, logging a refusal at debug.
    /// Called outside `lock` (the apply path takes `unsyncedFlagApplyLock`).
    private func applyUnsyncedClearDecision(_ documentId: String, _ decision: UnsyncedClearDecision) {
        switch decision {
        case .clear(let seq):
            applyUnsyncedFlag(documentId, false, seq: seq)
        case .blocked(let reason):
            // The line to grep when "evict says unsynced forever" is reported.
            logger.debug("[outbound] unsynced flag clear suppressed", documentId, reason)
        }
    }

    /// Queue and debounce local document updates for sending
    func queueOutboundUpdate(documentId: String, update: [UInt8]) {
        // Four classes of local update never go on the wire (JS parity:
        // `updateHandler`, `src/client/JsBaoClient.ts:6373-6414`; #2665,
        // #2691). This is the one funnel every local update reaches, and since
        // #3200 it has one caller: the per-document update observer, which sees
        // every write — a plain `doc.transactSync`, a `transactAndSync`, or a
        // `transactAndSyncAsync` raw transaction alike. The filter sits here,
        // exactly as JS's single update handler does.
        //
        // JS's fifth case, holding updates while IndexedDB replays into the
        // Y.Doc, is handled a step earlier here: `_openDocumentImpl` wraps its
        // hydration apply in `applyingRemoteUpdate`, so a replay is not
        // forwarded and never reaches this method.
        guard !update.isEmpty else {
            logger.debug("[outbound] ignoring zero-length update", documentId)
            return
        }
        // A record-log (format-3) document carries no Yjs traffic: the room
        // answers a Yjs frame for one with DOCUMENT_FORMAT_MISMATCH, which tears
        // the document down. Its records travel as entries; a write into its
        // Y.Doc is not one, and is dropped here.
        if isRecordLogDocument(documentId) {
            logger.debug("[outbound] not sending a Yjs update for record-log document", documentId)
            return
        }
        if documentManager.isReadOnly(documentId) {
            // The server would reject it, so don't spend a frame on it. The
            // edit stays in the local Y.Doc; JS marks nothing here either —
            // marking would set an unsynced flag that nothing can ever clear
            // for a document that never queues a send (#2004).
            logger.debug("[outbound] dropping update for read-only document", documentId)
            return
        }
        if documentManager.isLocalOnly(documentId) {
            // A local-only document is never committed to the server, so its
            // content must never go on the wire (#2691). The pending-create
            // hold below can't stand in for this: `createLocalDocument` leaves
            // a local-only document out of `pendingCreates`, because there is
            // no create to commit. Nothing is marked here, for the same reason
            // as the read-only drop — no send means nothing could ever clear
            // the flag.
            logger.debug("[outbound] dropping update for local-only document", documentId)
            return
        }
        if documentManager.isPendingCreate(documentId) {
            // The document does not exist server-side yet, so an `update`
            // frame for it has nowhere to land. Hold the edit: the create's
            // commit re-runs syncStep1, and the syncStep2 diff that answers it
            // carries this state up.
            let holdSeq: UInt64 = lock.withLock { nextUnsyncedFlagSeqLocked() }
            applyUnsyncedFlag(documentId, true, seq: holdSeq)
            logger.debug("[outbound] holding update for pending-create document", documentId)
            return
        }

        // Mark the doc unsynced the moment an edit is queued — it holds local
        // state the server doesn't have yet. Cleared only once the send actually
        // reaches the socket (in `flushOutboundUpdates`).
        //
        // This must happen BEFORE the debounce task is scheduled below. With
        // `SyncConfig(outboundDebounceMs: 0)` the flush can run to completion
        // the moment the lock is released — removing the pending update, sending
        // it, and clearing the flag — so a mark made after the critical section
        // would set the flag back with nothing pending left to ever clear it,
        // leaving `documents.evict` rejecting the doc indefinitely (#2004). It
        // also keeps the flag in place for this edit's own send: nothing between
        // the mark and that send's completion clears it — a concurrent flush of
        // an earlier batch can't clear it mid-send either, because that batch
        // stays in `pendingUpdates` until the socket confirms it (#2105).
        //
        // Marking first opens the opposite window — the update isn't in
        // `pendingUpdates` yet, so an already-running flush's "everything
        // drained" check could clear the mark we just made and leave the flag
        // false with an unsent edit queued behind it. `outboundEnqueuesInProgress`
        // closes it: the flush refuses to clear while an enqueue is mid-flight,
        // and the sequence stamp keeps the two decisions applied in the order
        // they were made if the flush's check ran before this one registered.
        let markSeq: UInt64 = lock.withLock {
            outboundEnqueuesInProgress[documentId, default: 0] += 1
            return nextUnsyncedFlagSeqLocked()
        }
        applyUnsyncedFlag(documentId, true, seq: markSeq)

        lock.withLock {
            var updates = pendingUpdates[documentId] ?? []
            updates.append(update)
            pendingUpdates[documentId] = updates

            // The enqueue stops being "in flight" exactly when its update
            // becomes visible in `pendingUpdates` — the same critical section,
            // so a flush never sees both counters low at once.
            let remaining = (outboundEnqueuesInProgress[documentId] ?? 1) - 1
            if remaining > 0 {
                outboundEnqueuesInProgress[documentId] = remaining
            } else {
                outboundEnqueuesInProgress.removeValue(forKey: documentId)
            }

            // Cancel existing timer
            outboundDebounceTimers[documentId]?.cancel()

            let debounce = options.sync.outboundDebounce
            outboundDebounceTimers[documentId] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(0, debounce) * 1_000_000_000))
                await self?.flushOutboundUpdates(documentId: documentId)
            }
        }

        onOutboundQueuedForTest?(documentId)
    }

    /// Drain every document's queued updates to the socket.
    ///
    /// Everything queued while the transport was down goes out before any
    /// syncStep1 — including for `manual` documents, which the connect sweep
    /// deliberately skips and whose queue would otherwise drain only after a
    /// `syncComplete` that may never come (C21; JS
    /// `flushAllLocalUpdates("ws-open")`).
    ///
    /// It runs before any handshake frame exists, so it is the earliest door
    /// local state can leave by. The per-document drain refuses a document the
    /// platform has refused; the batch is dropped there.
    func flushAllLocalUpdates(_ reason: String) async {
        let queuedDocIds = lock.withLock { Array(pendingUpdates.keys) }
        guard !queuedDocIds.isEmpty else { return }
        logger.debug("[outbound] flushing", queuedDocIds.count, "document(s) —", reason)
        for docId in queuedDocIds {
            await flushOutboundUpdates(documentId: docId)
        }
    }

    /// Run outbound work for one document OFF the socket's receive loop, in
    /// the order it was handed over.
    ///
    /// `handleWebSocketMessage` is awaited by that loop, which takes one
    /// complete frame before it asks for the next — the same rule
    /// `startColdStartLoad` is written against. Since #3559 an outbound frame
    /// is no longer built from local state alone: a payload over
    /// `MAX_UPDATE_SIZE` is uploaded first, and the `getUploadUrl` reply that
    /// upload waits for ARRIVES AS A FRAME, on the loop the wait would be
    /// blocking. Awaiting any of it from a frame handler therefore cannot
    /// succeed: the reply is never read, the waiter times out ten seconds
    /// later, and the frame that was owed is never sent — with every inbound
    /// frame for every document on the connection stopped meanwhile.
    ///
    /// So the handler hands the work over and returns. The lane is per
    /// document and strictly ordered: a handshake's released frames, the queue
    /// behind them and the claim that follows still go out in that order, and
    /// a resync handed over later still goes out after them. What it gives up
    /// is only the guarantee that they precede the NEXT INBOUND frame — which
    /// was never a guarantee worth having, since every one of these paths
    /// already ran concurrently with the cold-start loads that use the same
    /// hand-off.
    func runOffReceiveLoop(
        _ documentId: String,
        _ work: @escaping @Sendable (JsBaoClient) async -> Void
    ) {
        lock.withLock {
            outboundLaneTokenSeq += 1
            let token = outboundLaneTokenSeq
            let previous = outboundLane[documentId]?.task
            let task = Task { [weak self] in
                // The lane, in one line: this job starts where the one handed
                // over before it finished. A cancelled predecessor still
                // returns (the task is non-throwing), so the lane cannot stall.
                await previous?.value
                guard let self else { return }
                await work(self)
                self.lock.withLock {
                    // Only the tail clears the entry. A job that has already
                    // been followed leaves the successor's task in place, which
                    // is what the next hand-off has to chain onto.
                    if self.outboundLane[documentId]?.token == token {
                        self.outboundLane.removeValue(forKey: documentId)
                    }
                }
            }
            outboundLane[documentId] = (token: token, task: task)
        }
    }

    /// Drain a document's queued updates to the socket.
    ///
    /// Two rules make the clear guard correct by construction:
    ///
    /// 1. **One owner per document.** The first flush to claim the id in
    ///    `outboundFlushOwner` owns the drain; a concurrent flush records its
    ///    request in `outboundReflushRequested` and returns. The owner re-checks
    ///    the queue each iteration and consumes that request at every one of
    ///    its release points, so an edit queued mid-drain — or a drain
    ///    requested while the owner sat in a send that then failed, or while it
    ///    was deciding to hold an unclassified document — is carried by the
    ///    owner rather than lost. Ownership is a token, and `closeDocument` /
    ///    `destroy` can revoke it while this flush is awaiting a send — so
    ///    every step after an `await` re-checks the token and exits on a
    ///    mismatch, rather than draining a reopened document's queue behind
    ///    its rightful new owner.
    /// 2. **Drain on confirmation, not on dequeue.** An update stays in
    ///    `pendingUpdates` until `sendLocalUpdate` confirms the socket took it,
    ///    so a batch in flight is visible to every clear guard as exactly what
    ///    it is — an unsent local edit. On a failed send the batch stays queued
    ///    and the flag stays set; the next flush (or the post-resync flush in
    ///    `reconcileUnsyncedAfterSync`) carries it.
    ///
    /// Ownership is released in the *same* critical section that decides the
    /// clear. Releasing first would let a new flush take ownership and start a
    /// send while this one evaluated its guard — the original bug in a new form.
    func flushOutboundUpdates(documentId: String) async {
        let token: UInt64? = lock.withLock {
            guard outboundFlushOwner[documentId] == nil else {
                // Someone else owns the drain. Don't just return — record that a
                // drain was asked for, so the owner makes another pass instead of
                // releasing over the request. Without this, an owner whose send
                // is about to fail drops the request along with its ownership and
                // the queue is left with nothing to flush it.
                outboundReflushRequested.insert(documentId)
                return nil
            }
            outboundFlushTokenSeq += 1
            outboundFlushOwner[documentId] = outboundFlushTokenSeq
            return outboundFlushTokenSeq
        }
        guard let token else { return }

        while true {
            // Peek only while still the owner. If `closeDocument`/`destroy`
            // revoked the token (and a reopen may already have handed it to a
            // new flush), stop here: the queue this reads is no longer ours,
            // and nothing is left to release — the revoker took the entry.
            let peek: OutboundFlushPeek = lock.withLock {
                guard outboundFlushOwner[documentId] == token else { return .revoked }
                guard let queued = pendingUpdates[documentId], !queued.isEmpty else { return .drained }
                return .next(queued)
            }
            switch peek {
            case .revoked:
                onOutboundFlushedForTest?(documentId)
                return

            case .drained:
                // The queue looks drained. Release ownership and decide the
                // clear in the SAME critical section — releasing first would
                // let a new flush take ownership and start a send while this
                // one evaluated its guard, which is the original bug.
                //
                // Release only if the queue is still empty under that lock: an
                // edit appended since the peek above has no flush of its own to
                // fall back on (its flush task ran while we owned the drain and
                // returned immediately), so the owner keeps ownership and
                // drains it rather than leaving it queued with nothing pending.
                //
                // And release only our OWN token: it may have been revoked and
                // re-handed to a new owner since the peek, in which case
                // releasing would drop *their* ownership and let a third flush
                // run alongside them.
                let release = lock.withLock { () -> (revoked: Bool, decision: UnsyncedClearDecision?) in
                    guard outboundFlushOwner[documentId] == token else { return (true, nil) }
                    // Any drain requested while we owned the document is
                    // satisfied by this pass: we are deciding under the same lock
                    // whether anything is queued, and either drain it (below) or
                    // establish there is nothing to drain.
                    outboundReflushRequested.remove(documentId)
                    guard pendingUpdates[documentId]?.isEmpty ?? true else { return (false, nil) }
                    outboundFlushOwner.removeValue(forKey: documentId)
                    return (false, unsyncedClearDecisionLocked(documentId))
                }
                if release.revoked {
                    onOutboundFlushedForTest?(documentId)
                    return
                }
                guard let decision = release.decision else { continue }
                // Everything queued has reached the socket. The clear can still
                // be refused — an enqueue mid-flight between its mark and its
                // insert (#2004) has a flush of its own still to come.
                applyUnsyncedClearDecision(documentId, decision)
                onOutboundFlushedForTest?(documentId)
                return

            case .next(let batch):
                // #3764 — a document the platform has REFUSED on this
                // connection sends nothing at all. Dropped rather than held,
                // like the local-only arm below: every batch is a delta against
                // a layout the room will not serve this client, and the durable
                // pending log is what carries those writes to the open that
                // agrees. The teardown drops the queue before it awaits
                // anything, so this is for a write made while that close was
                // still in flight — the last point before the bytes reach the
                // socket, which is where the rule has to hold whatever the order
                // of the teardown's own steps.
                if isFormatRefused(documentId) {
                    logger.debug(
                        "[#3764] dropping queued updates for a refused document", documentId
                    )
                    discardQueuedOutboundUpdates(documentId: documentId)
                    continue
                }

                if documentManager.isLocalOnly(documentId) {
                    // The classification can arrive after the enqueue: on a
                    // cold start `openDocument` can run before the storage
                    // provider is bound, read no metadata row, and only learn
                    // the document is local-only when `loadLocalMetadata`
                    // lands. The guard in `queueOutboundUpdate` cannot see
                    // that, so the drop is repeated here — the last point
                    // before the bytes reach the socket (#2691). Dropping the
                    // queue leads the next pass to `.drained`, which releases
                    // ownership and decides the unsynced clear.
                    logger.debug("[outbound] dropping queued updates for local-only document", documentId)
                    lock.withLock { _ = pendingUpdates.removeValue(forKey: documentId) }
                    continue
                }

                if documentManager.isLocalOnlyClassificationPending(documentId) {
                    // Nothing has been able to say what this document is yet —
                    // it was opened before its stored metadata could be read.
                    // `isLocalOnly` answers false for it out of ignorance, and
                    // sending on that answer is exactly the leak this guard
                    // exists to prevent, so hold the batch instead (#2691).
                    //
                    // Held, not dropped: an ordinary document's edit must still
                    // reach the socket. The batch stays queued and the unsynced
                    // flag stays set, as after a failed send, and
                    // `resolveLocalOnlyClassifications` flushes it once the
                    // classification lands — dropping it there if the answer is
                    // local-only after all.
                    logger.debug("[outbound] holding updates while local-only classification is unknown", documentId)
                    // Test seam for the interleaving this branch has to
                    // survive: the classification landing between the read
                    // above and the release below. Never set in production
                    // code.
                    if let hook = onOutboundClassificationHoldForTest { await hook(documentId) }
                    let retryAfterRequest: Bool = lock.withLock {
                        guard outboundFlushOwner[documentId] == token else { return false }
                        // A drain requested while this pass was deciding to
                        // hold can be the classification itself arriving:
                        // `releaseHeldOutboundClassification` flushes through
                        // the same door, finds the document owned, and does
                        // nothing but set the bit. Releasing over that bit
                        // strands the batch — the release was the last thing
                        // that would have carried it, and nothing else is
                        // scheduled to (#3200). Consume it and take another
                        // pass, which re-reads the classification. The same
                        // rule the failed-send exit applies, and bounded the
                        // same way: one retry per request actually made.
                        if outboundReflushRequested.remove(documentId) != nil { return true }
                        outboundFlushOwner.removeValue(forKey: documentId)
                        return false
                    }
                    if retryAfterRequest {
                        logger.debug("[outbound] re-flush requested while holding, retrying", documentId)
                        continue
                    }
                    onOutboundFlushedForTest?(documentId)
                    return
                }

                // One wire frame per flush pass, however many edits queued up
                // (JS parity: `Y.mergeUpdates`; see `mergeUpdates` for why this
                // matters to a cold server room - #2584).
                let merged = documentManager.mergeUpdates(batch)
                let sent = await documentManager.sendLocalUpdate(
                    documentId: documentId, update: merged,
                    mergedUpdateCount: batch.count
                )
                guard sent else {
                    // Leave the batch queued: `pendingUpdates` stays non-empty,
                    // so the clear guard (here and in
                    // `reconcileUnsyncedAfterSync`) keeps the document flagged
                    // unsynced and `evict` keeps refusing it. The owner stops
                    // rather than retrying on its own — there is no backoff
                    // policy here, so the retained batch waits for the next local
                    // edit's flush or for the post-resync flush in
                    // `reconcileUnsyncedAfterSync`.
                    //
                    // Unless a drain was requested while this send was in flight:
                    // that request arrived on a healthy socket (a resync had just
                    // completed) and found the document owned, so it did nothing
                    // but set the bit. Dropping ownership over it would strand
                    // the batch with no owner, no timer, and no pending request —
                    // the liveness hole this bit closes. Take another pass
                    // instead. The bit is consumed here, so the retry count is
                    // bounded by the number of requests actually made.
                    let outcome = lock.withLock { () -> (retry: Bool, retained: Int) in
                        let retained = pendingUpdates[documentId]?.count ?? 0
                        // Only act on our own token — the send we just awaited is
                        // exactly the window in which it can be revoked.
                        guard outboundFlushOwner[documentId] == token else {
                            return (false, retained)
                        }
                        if outboundReflushRequested.remove(documentId) != nil, retained > 0 {
                            return (true, retained)
                        }
                        outboundFlushOwner.removeValue(forKey: documentId)
                        return (false, retained)
                    }
                    if outcome.retry {
                        logger.debug("[outbound] send failed, re-flush requested, retrying",
                                     documentId, "\(outcome.retained)")
                        continue
                    }
                    logger.debug("[outbound] send failed, retaining batch", documentId, "\(outcome.retained)")
                    onOutboundFlushedForTest?(documentId)
                    return
                }

                let stillOwner = lock.withLock { () -> Bool in
                    // `closeDocument`/`destroy` can revoke ownership while the
                    // send above is in flight, and a reopen can hand it to a new
                    // flush. Removing the head then would consume an update that
                    // belongs to the new owner's queue, so leave it alone.
                    guard outboundFlushOwner[documentId] == token else { return false }
                    // Only the owner removes from the head, but `closeDocument`
                    // can drop the whole key mid-send and a later edit can append
                    // a new head behind it. Remove exactly the prefix we just
                    // confirmed (the merged batch), so a close-then-edit race
                    // can't discard an update that never reached the socket.
                    guard var queue = pendingUpdates[documentId],
                          queue.count >= batch.count,
                          queue.prefix(batch.count).elementsEqual(batch, by: ==) else { return true }
                    queue.removeFirst(batch.count)
                    if queue.isEmpty {
                        pendingUpdates.removeValue(forKey: documentId)
                    } else {
                        pendingUpdates[documentId] = queue
                    }
                    return true
                }
                guard stillOwner else {
                    onOutboundFlushedForTest?(documentId)
                    return
                }
            }
        }
    }

    /// Reconcile the outbound-unsynced flag after a (re)sync completes.
    ///
    /// The flush above leaves the flag set when a send fails (socket dropped
    /// mid-flush): the batch stays queued, so the clear guard refuses and
    /// `markUnsyncedLocalChanges(_, false)` never runs. A later reconnect
    /// re-syncs the document through the normal `syncStep1`/`syncStep2`
    /// exchange — which re-delivers the local diff to the server — but that
    /// path never cleared the flag, so `documents.evict`/`evictAll` kept
    /// rejecting the doc without `force` even after the server had caught up
    /// (a Codex review finding).
    ///
    /// So once a sync completes, clear the flag — but only when no fresh edit
    /// is still queued for send. A non-empty `pendingUpdates` means a real
    /// local edit hasn't drained yet; clearing then would reintroduce the
    /// original lost-edit-on-evict bug, so we leave it set and let
    /// `flushOutboundUpdates` clear it once that edit reaches the socket.
    ///
    /// Uses the same decide-under-`lock` / apply-by-sequence discipline as the
    /// flush — literally the same guard, `unsyncedClearDecisionLocked` — so the
    /// two decision sites can't drift apart.
    ///
    /// Then flushes anything still queued. Updates whose send failed
    /// now stay in `pendingUpdates` instead of being dropped, so without this
    /// trigger the queue would stay non-empty forever, the guard above would
    /// never clear, and the flag would stick after a resync — the #1979 bug in
    /// reverse. A resync completing is exactly the moment the socket is known
    /// good, so retry there. One shot, no backoff; re-sending an update the
    /// resync already carried is harmless (Yjs updates are idempotent).
    ///
    /// If a flush already owns the document, that spawned flush doesn't drain
    /// itself — it records the request in `outboundReflushRequested` and the
    /// owner makes another pass. The owner may be parked in the very send whose
    /// failure this retry exists to repair, and a failed send releases ownership
    /// without retrying, so a dropped request would strand the batch (a
    /// review finding).
    func reconcileUnsyncedAfterSync(documentId: String, synced: Bool = true) {
        // Only a SUCCESSFUL round-trip may clear the unsynced-local-writes
        // flag. `documents.evict` consults that flag before dropping a
        // document's local copy, so clearing it after a completion the server
        // reported as `synced:false` would mark locally sent but
        // server-unconfirmed edits as safe to discard (#2666). Queued updates
        // are still retried below either way — a failed sync is exactly when a
        // retry is wanted.
        if synced {
            let decision: UnsyncedClearDecision = lock.withLock {
                unsyncedClearDecisionLocked(documentId)
            }
            applyUnsyncedClearDecision(documentId, decision)
        }

        let hasQueuedUpdates = lock.withLock { !(pendingUpdates[documentId]?.isEmpty ?? true) }
        guard hasQueuedUpdates else { return }
        Task { [weak self] in
            await self?.flushOutboundUpdates(documentId: documentId)
        }
    }

    // MARK: - Test observability (outbound queue state)

    /// Number of updates still queued for send. Internal (visible only via
    /// `@testable import`) — the #2105 tests assert that a failed send retains
    /// its batch rather than dropping it. Never called from production code.
    func pendingOutboundUpdateCountForTest(_ documentId: String) -> Int {
        lock.withLock { pendingUpdates[documentId]?.count ?? 0 }
    }

    /// Whether a flush currently owns this document's drain. Internal — the
    /// #2105 tests assert the ownership entry is always released, since a
    /// leaked one would silently disable every future flush for the document.
    func isOutboundFlushInProgressForTest(_ documentId: String) -> Bool {
        lock.withLock { outboundFlushOwner[documentId] != nil }
    }
}

// MARK: - WebSocketManagerDelegate

extension JsBaoClient: WebSocketManagerDelegate {
    func webSocketManagerHasAccessToken() -> Bool {
        authController.getToken() != nil
    }

    func webSocketManagerBuildConnectionRequest(connectionId: String) -> (url: URL, headers: [String: String]) {
        // The server expects the token as a query parameter, not an Authorization header.
        // This matches the JS client's buildWebSocketRequest() behavior.
        //
        // SECURITY NOTE: Tokens in URL query parameters can leak into server access
        // logs, proxy/CDN logs, and (in WKWebView contexts) browser history. The
        // browser-based JS client has no choice — the WebSocket spec forbids custom
        // headers on the upgrade request from JS — but native clients (Swift) can
        // use Authorization headers. Migrating away from query-param auth requires
        // a coordinated server + JS client change (the server must accept either
        // form during the rollout); tracked as a follow-up rather than fixed here
        // so the Swift client stays protocol-compatible with the existing server.
        var components = URLComponents(string: "\(options.wsUrl)/app/\(options.appId)/ws")!
        var queryItems = [
            URLQueryItem(name: "connectionId", value: connectionId),
        ]
        // #7028 — the token and its reporting session from one snapshot, so
        // the socket's operations are reported only in the session whose
        // credentials authenticated it.
        let credentials = RequestCredentials.current(authController)
        socketReportingMark.set(credentials.mark)
        if let token = credentials.token {
            queryItems.append(URLQueryItem(name: "token", value: token))
        }

        var headers = options.wsHeaders
        headers["X-Global-Admin-App-Id"] = options.globalAdminAppId
        // The socket reports the version and platform as URL parameters, as a
        // browser socket must.
        queryItems.append(contentsOf: versionHeaders.queryItems)
        components.queryItems = queryItems

        let url = components.url ?? URL(string: options.wsUrl)!
        return (url, headers)
    }

    func webSocketManagerOnStatusChange(_ status: ConnectionStatus) {
        eventEmitter.emit(StatusChangedEvent(status: status))
        _db3Lifecycle.connectionChanged()
        if status == .connected {
            lock.withLock {
                lastOnlineAt = Date()
            }
        }
    }

    func webSocketManagerOnConnecting() {
        logger.debug("WebSocket connecting...")
        // Until the socket opens, any failure is a handshake failure — which is
        // the token being rejected until proven otherwise (#2637).
        wsAuthRecovery.noteConnecting()
        // A connect attempt means the previous transport is gone: nothing open
        // is synced until its round-trip completes again (JS parity:
        // `handleWebSocketConnecting`, #2663).
        documentManager.markAllOpenDocumentsUnsynced()
    }

    /// The socket opened: the handshake's token was accepted, so a close from
    /// here on is not a refusal of it. The client is still connecting
    /// until the server's `ready`.
    func webSocketManagerOnSocketOpened() {
        wsAuthRecovery.noteConnected()
    }

    /// The server's `ready` arrived: the user's events reach this
    /// client from now on, so the open-time work runs now.
    func webSocketManagerOnConnected() {
        logger.log("WebSocket connected")
        // A fresh socket gets a fresh claim: whatever a stalled document spent
        // on the previous connection says nothing about this one (#3390).
        lock.withLock { syncStallReconnectOnThisConnection = false }
        // A new connection gets a fresh mid-connection auth budget (#2660):
        // this socket's token was accepted in the handshake, so whatever the
        // previous one spent says nothing about this one.
        lock.withLock { wsAuthChallengeRefreshes = 0 }
        // The transport is back, so the next disconnection is a new event worth
        // reporting once per document (#2621).
        clearDisconnectedSyncSkipReports()
        // Every held channel grant is presented again (#3278): the server-side
        // membership was keyed by the connection that is gone. Before the
        // document sweep, as in JS, so a listener is back on its channels as
        // early as the socket allows; the sends are dispatched, not awaited.
        resubscribeChannelsOnConnect()
        // An index list owed by a failed read is read again (#5101).
        db3IndexRefresher?.socketOpened()
        // Once the app has asked, each reconnect refetches the version policy
        // after a random wait.
        appVersionController.socketReconnected()
        // The bound db3s' vector models are fetched, trained or uploaded as they want (#5230).
        runDb3VectorModels()
        // Re-subscribe to all open documents — except the ones JS's connect
        // sweep skips too (`JsBaoClient.ts` `[CONNECT] Evaluating sync`):
        //
        //   - `.manual` documents. The caller took over this document's sync
        //     timing (`deferNetworkSync` / `enableNetworkSync: false`), and a
        //     connect it did not ask for must not put a syncStep1 on the wire
        //     — that pulls server state into the ydoc at a moment the caller
        //     did not choose (#2475). `explicit: false` only stops the mode
        //     from being re-tagged; the send has to be skipped here.
        //   - `pendingCreate` documents. The server does not have the document
        //     yet, so a syncStep1 for it can never be answered — it would just
        //     hold the pending-sync claim until it ages out. The open-time
        //     availability retry loop and the post-commit hook drive those.
        let docIds = documentManager.listOpenDocuments().filter { docId in
            if documentManager.startNetworkMode(docId) == .manual {
                logger.debug("Connect sweep: manual start mode, not syncing", docId)
                return false
            }
            if documentManager.isPendingCreate(docId) {
                logger.debug("Connect sweep: pending create, not syncing", docId)
                return false
            }
            return true
        }
        // A create made offline commits on the next socket open, whatever the
        // reachability monitor did or did not see, and however many times its
        // earlier retry chain gave up (#2664, C27; JS
        // `autoCommitPendingCreates("reconnect")`).
        for docId in documentManager.listPendingCreates() {
            documentManager.scheduleCommitRetry(documentId: docId)
        }

        Task {
            await flushAllLocalUpdates("ws-open")
            for docId in docIds {
                await startNetworkSync(documentId: docId, explicit: false)
            }
            // Reconcile the whole document scope against the server, so a
            // document deleted (or revoked) while this client was away leaves
            // the device even for an app that only ever calls the subset
            // listings (#2852). Rate-limited inside `DocumentsAPI`.
            await _documents.reconcileScopeAtConnect()
            // Flush analytics
            await analyticsQueue.flush()
        }
    }

    func webSocketManagerOnMessage(_ data: Data) async {
        if let text = String(data: data, encoding: .utf8) {
            await handleWebSocketMessage(text)
        }
    }

    func webSocketManagerOnMessage(_ text: String) async {
        await handleWebSocketMessage(text)
    }

    func webSocketManagerOnClose(code: Int?, reason: String?) {
        logger.log("WebSocket closed:", code ?? 0, reason ?? "")
        // The server refused this client as outdated. Recorded before the
        // transport asks whether to reconnect, which it does right after this.
        if code == WsAuthRecovery.updateRequiredCloseCode {
            appVersionController.noteRefusal()
        }
        // No syncComplete is coming for any in-flight cycle on a dead
        // transport; release every claim so the reconnect path's
        // `startNetworkSync` sweep isn't refused (JS parity: ws-close calls
        // `clearPendingSyncOperations`).
        documentManager.clearPendingSyncOperations()
        // Same reasoning for the watchdogs: with no transport there is nothing
        // to time out against, and the connect sweep re-syncs on the way back
        // up (#2664, C7 — JS `clearAllSyncWatchdogs` on ws-close).
        clearAllSyncWatchdogs()
        // No channel ack is coming either: every join waiting for one is
        // rejected, while its grant stays for the reconnect pass (#3278).
        abortPendingChannelSubscribes(reason: "the connection closed")

        // Nothing open is synced across a dead transport, and none of the
        // remote peers are still there. Both mirror JS `handleWebSocketClose`
        // (#2663) — before it, sync state stuck at true and peer cursors
        // stayed on screen until the document was closed.
        documentManager.markAllOpenDocumentsUnsynced()
        clearRemoteAwarenessForAllDocuments()

        // No status here: the transport manager emits exactly one
        // `.disconnected` per close before calling this, and a deliberate
        // disconnect emits its own at initiation. Emitting again delivered two
        // per close (#2663).
        eventEmitter.emit(ConnectionCloseEvent(code: code, reason: reason))
        // Every record-log session drops what was in flight on this socket.
        recordLogDisconnected()
        // A 4401 close, or any close before the socket ever opened, means the
        // access token was rejected: refresh it and reconnect, rather than
        // retrying the same expired token until the app is relaunched (#2637).
        //
        // Sample the handshake flag HERE, synchronously: a `forceReconnect()`
        // close is followed immediately by a new `connect()`, whose
        // `noteConnecting()` clears the flag before the detached task below
        // runs. Deciding on the live flag misread that deliberate close as a
        // handshake failure and, when the refresh was rejected (fixed-token
        // clients), tore the connection down.
        //
        // The same applies to a close this client asked for: the transport says
        // so just before it delivers one, and the flag is spent here rather
        // than in the task below, where the reconnect it belongs to has already
        // set the next one going (#3437).
        let handshakeCompletedAtClose = wsAuthRecovery.handshakeCompletedAtClose()
        let deliberateClose = lock.withLock { () -> Bool in
            defer { deliberateCloseInFlight = false }
            return deliberateCloseInFlight
        }
        Task { [weak self] in
            guard let self else { return }
            await self.wsAuthRecovery.handleClose(
                code: code,
                reason: reason,
                handshakeCompletedAtClose: handshakeCompletedAtClose,
                deliberateClose: deliberateClose,
                host: self
            )
        }
    }

    /// The transport is about to deliver a close it made itself — see the
    /// protocol's own note. Recorded, not acted on: `webSocketManagerOnClose`
    /// runs next and spends it.
    func webSocketManagerWillDeliverDeliberateClose() {
        lock.withLock { deliberateCloseInFlight = true }
    }

    func webSocketManagerOnError(_ error: Error) {
        logger.warn("WebSocket error:", error.localizedDescription)
        eventEmitter.emit(ConnectionErrorEvent(message: error.localizedDescription))
        eventEmitter.emit(GenericErrorEvent(
            scope: "websocket", message: error.localizedDescription
        ))
        // Auth recovery is NOT driven from here. A rejected upgrade surfaces as
        // a transport error ("bad response from the server"), but
        // `handleConnectionClosed` always follows it with
        // `webSocketManagerOnClose` carrying the same failure — so the close is
        // the single driver, and a second trigger here could spend a second
        // refresh attempt on the same failure.
    }

    func webSocketManagerOnReconnectScheduled(delayMs: Int) {
        logger.debug("WebSocket reconnect in \(delayMs)ms")
    }

    func webSocketManagerOnDisconnectInitiated() {
        logger.debug("WebSocket disconnect initiated")
        // Every record-log session drops what was in flight on the socket that
        // is going away, here and not only on the close callback: a disconnect
        // that resolves on its timeout never delivers that callback.
        recordLogDisconnected()
        // Report the disconnect as it starts rather than up to the 500ms close
        // timeout later, and stop claiming the open documents are synced
        // (JS parity: `handleDisconnectInitiated`, #2663).
        documentManager.markAllOpenDocumentsUnsynced()
        eventEmitter.emit(StatusChangedEvent(status: .disconnected))
    }

    func webSocketManagerOnDisconnectResolved() {
        logger.debug("WebSocket disconnect resolved")
        // Normally the close handler above has already done this. It has not
        // when the disconnect resolved on its 500ms timeout instead of on a
        // close callback: the manager drops the late close as stale, so this
        // is the only terminal point that runs. Peer presence would otherwise
        // stay on screen for good (#2663). The call is idempotent: on the
        // ordinary path the awareness map is already empty, so it emits
        // nothing. The documents are unsynced by the disconnect-initiated
        // handler, which always runs first when there was a socket.
        clearRemoteAwarenessForAllDocuments()
    }

    /// Drop every document's remote awareness and report each removal. Peer
    /// presence does not survive a transport that is gone.
    private func clearRemoteAwarenessForAllDocuments() {
        for documentId in documentManager.listAwarenessDocIds() {
            let removed = documentManager.clearRemoteAwareness(documentId)
            if !removed.isEmpty {
                eventEmitter.emit(AwarenessEvent(
                    documentId: documentId, added: [], updated: [], removed: removed
                ))
            }
        }
    }

    func webSocketManagerShouldReconnect(code: Int?, reason: String?) -> Bool {
        // No close-code allowlist, matching the JS client's `shouldReconnect`
        // (#2660). The codes this used to suppress on were the wrong ones: the
        // server sends 4401 for an expired token, sends 4001 only alongside
        // "Session expired. Please reconnect.", and never sends 4003 at all
        // (`src/connection-worker.ts`). So the rule stopped reconnects that
        // should happen while doing nothing about the 4401 loop it looked like
        // it was there to prevent. A token that is genuinely dead is refreshed
        // by the auth paths — the `auth_required` / `auth_failed` handling
        // above, and the handshake recovery — not by giving up on the socket.
        // The one exception is a refusal of this client as outdated, which
        // holds every automatic connect until a policy fetch releases it.
        return networkingAllowed() && !appVersionController.isRefused
    }

    func webSocketManagerAutomaticConnectHeld() -> Bool {
        appVersionController.isRefused
    }

    func webSocketManagerIsCurrentToken(_ token: String) -> Bool {
        authController.getToken() == token
    }

    func webSocketManagerIsForAnotherUser(requestURL: URL, token: String) -> Bool {
        let socketToken = URLComponents(url: requestURL, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "token" }?.value
        guard let socketUser = socketToken.flatMap(Self.userId(ofToken:)),
              let tokenUser = Self.userId(ofToken: token) else { return false }
        return socketUser != tokenUser
    }
}

// MARK: - Version policy release

extension JsBaoClient {
    /// A policy fetch released a refusal: reconnect when the app still wants
    /// a connection, networking is allowed and the socket is down.
    func reconnectAfterVersionRelease() {
        Task { [weak self] in
            guard let self, !self.lock.withLock({ self.isDestroyed }) else { return }
            guard await self.wsManager.desiredConnection, self.networkingAllowed(),
                  !self.wsManager.isConnected, !self.wsManager.isConnecting else { return }
            try? await self.wsManager.connect()
        }
    }
}

// MARK: - WsAuthRecoveryHost

/// What the WebSocket auth recovery acts on. The policy itself holds
/// the attempt budget and the decision; this is the part that touches the
/// client's auth, transport and event surfaces.
extension JsBaoClient: WsAuthRecoveryHost {

    func wsAuthRecoveryHasToken() -> Bool {
        authController.getToken() != nil
    }

    func wsAuthRecoveryShouldConnect() async -> Bool {
        await wsManager.desiredConnection && networkingAllowed()
    }

    func wsAuthRecoveryIsConnectedOrConnecting() async -> Bool {
        await wsManager.connectionStatusAsync != .disconnected
    }

    func wsAuthRecoveryRefresh(cause: String) async -> RefreshOutcome {
        // Goes through `AuthController`'s single-flight refresh, so a refresh
        // the HTTP layer already has in flight is joined rather than duplicated.
        await authController.refreshAccessToken(cause: cause)
    }

    func wsAuthRecoveryReconnect() async {
        // Not just "let the backoff fire with the new token": the backoff is
        // capped at minutes by then, and the whole point of the refresh is to
        // come back now.
        await wsManager.forceReconnect()
    }

    func wsAuthRecoveryStopConnecting() async {
        // The policy reports the failure before it stops, so the reason it
        // emitted is the reason the connection is off; the token is kept.
        await turnConnectionOff(.authFailed(lastWsAuthFailureReason ?? "ws_auth_failed"))
    }

    func wsAuthRecoveryEmitAuthFailed(reason: String, code: Int?, statusText: String?) {
        lock.withLock { lastWsAuthFailureReason = reason }
        let detail = [code.map { "code \($0)" }, statusText]
            .compactMap { $0 }
            .joined(separator: ": ")
        eventEmitter.emit(AuthFailedEvent(
            message: detail.isEmpty
                ? "WebSocket authentication failed"
                : "WebSocket authentication failed (\(detail))",
            reason: reason
        ))
    }
}

// MARK: - DocumentContext

/// Scoped helper for operations on a single document.
public final class DocumentContext: @unchecked Sendable {
    /// - Stability: production
    /// - Serves: inbound subscribe
    @available(*, deprecated, message: "The documents family is deprecated: build on db3 (client.db3). It keeps answering until a later removal project. (api-surface-stability)")
    public var documentId: String { _documentId }
    private let _documentId: String
    private weak var client: JsBaoClient?
    private let blobManager: BlobManager
    private let transport: any Transport

    /// Designated initializer — the typed transport spine.
    public init(
        documentId: String,
        client: JsBaoClient,
        blobManager: BlobManager,
        transport: any Transport
    ) {
        self._documentId = documentId
        self.client = client
        self.blobManager = blobManager
        self.transport = transport
    }

    /// - Stability: production
    @available(*, deprecated, message: "The documents family is deprecated: build on db3 (client.db3). It keeps answering until a later removal project. (api-surface-stability)")
    public func open(options: OpenDocumentOptions = OpenDocumentOptions()) async throws -> YDocument {
        guard let client = client else { throw JsBaoError(code: .unavailable) }
        return try await client.openDocument(documentId, options: options)
    }

    /// Close this document. Forwards to `client.closeDocument(_:options:)` and
    /// reports what it decided.
    ///
    /// The result matters because the eviction is conditional: an
    /// `options.evictLocal` close keeps the local data, and reports
    /// `evicted: false`, while the server is still missing this client's
    /// writes. Returning `Void` here made a skipped eviction
    /// unobservable through the handle — `client.closeDocument` and
    /// `DocumentsAPI.close` both propagate the verdict, and this is the third
    /// Swift path to the same call.
    ///
    /// With the client gone there is nothing to close and nothing was
    /// evicted, which is the nil handling `DocumentsAPI.close` already uses.
    /// - Stability: production
    @available(*, deprecated, message: "The documents family is deprecated: build on db3 (client.db3). It keeps answering until a later removal project. (api-surface-stability)")
    @discardableResult
    public func close(
        options: CloseDocumentOptions = CloseDocumentOptions()
    ) async -> CloseDocumentResult {
        guard let client else { return CloseDocumentResult(evicted: false) }
        return await client.closeDocument(documentId, options: options)
    }

    /// The open `YDocument`, or `nil` when the document is not open.
    /// - Stability: production
    /// - Serves: inbound subscribe
    @available(*, deprecated, message: "The documents family is deprecated: build on db3 (client.db3). It keeps answering until a later removal project. (api-surface-stability)")
    public var doc: YDocument? {
        client?.getDoc(documentId)
    }

    /// - Stability: production
    /// - Serves: inbound subscribe
    @available(*, deprecated, message: "The documents family is deprecated: build on db3 (client.db3). It keeps answering until a later removal project. (api-surface-stability)")
    public func isSynced() -> Bool {
        client?.isSynced(documentId) ?? false
    }

    /// - Stability: production
    /// - Serves: GET /app/{appId}/api/documents/{documentId}/blobs
    @available(*, deprecated, message: "The documents family is deprecated: build on db3 (client.db3). It keeps answering until a later removal project. (api-surface-stability)")
    public func blobs() -> DocumentBlobContext {
        DocumentBlobContext(
            documentId: documentId,
            transport: transport,
            blobManager: blobManager
        )
    }
}

/// The connect / re-authenticate Task the most recent token application
/// started. Its own lock, not the client's: `handleTokenApplied` runs
/// synchronously on whatever thread applied the token, and the client's `lock`
/// is not recursive.
final class PendingTokenConnectBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _task: Task<Void, Never>?

    func store(_ task: Task<Void, Never>) { lock.withLock { _task = task } }

    var value: Task<Void, Never>? { lock.withLock { _task } }

    /// Drop and cancel the stored work — teardown, so nothing it would do to
    /// the socket outlives the client.
    func cancel() {
        let task = lock.withLock { () -> Task<Void, Never>? in
            let current = _task
            _task = nil
            return current
        }
        task?.cancel()
    }
}

/// Holds the first `authFailed` seen while a `waitForAuthReady` is in flight,
/// so the polling waiter can turn it into a throw. One writer (the event
/// callback) and one reader (the waiting task) on different executors, hence
/// the lock.
final class AuthFailureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _event: AuthFailedEvent?

    func record(_ event: AuthFailedEvent) {
        lock.withLock { if _event == nil { _event = event } }
    }

    var value: AuthFailedEvent? { lock.withLock { _event } }
}

// MARK: - Channel control frames (#3278)

/// `{type:"channel.subscribe", channel, grant}` — byte-identical to the JS
/// client's frame.
private struct ChannelSubscribeFrame: Encodable, Sendable {
    let type = "channel.subscribe"
    let channel: String
    let grant: String
}

/// `{type:"channel.unsubscribe", channel}`.
private struct ChannelUnsubscribeFrame: Encodable, Sendable {
    let type = "channel.unsubscribe"
    let channel: String
}

// MARK: - Resource-held db3s

extension JsBaoClient {
    /// Note that `id` names a db3 a resource holds (an agent session's),
    /// before it is subscribed, so its subscribe asks the documents
    /// API nothing: its format is 3 (a db3), so no format lookup is made, and
    /// its open takes `reader`, the permission every caller who may open it
    /// holds, instead of reading the document's info. The session's `get`
    /// has already refused a caller who may not read it, and the room's open
    /// answers the rest.
    func noteResourceHeldDb3(_ id: String) {
        recordLogState.noteResolvedFormat(id, RecordLogTransport.documentFormat)
        documentManager.noteDocumentFormat(id, RecordLogTransport.documentFormat)
        documentManager.noteResourceHeld(id)
    }
}

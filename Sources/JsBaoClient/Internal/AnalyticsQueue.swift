import Foundation

/// Batches and sends analytics events, with rate limiting and persistence.
///
/// An `actor` since #1993 Phase D3. What used to be one `NSLock` around six
/// pieces of mutable state is actor isolation; the `@unchecked Sendable`
/// opt-out and every `lock.withLock` are gone. Two consequences worth stating
/// because they are not obvious from the type:
///
/// * **The buffer is typed.** `Any` cannot cross an isolation boundary, so the
///   buffer holds `[String: JSONValue]` rows — the same shape `OfflineStore`
///   has taken since Phase D2. The bridge D2 put at the persist call site
///   (`asJSONRows` / `asAnyRows`, which dropped a bad row silently) is gone;
///   the one remaining conversion is at the untyped entry point below, and it
///   logs what it drops.
/// * **Everything here is async.** The public analytics surface —
///   `client.analytics` (`AnalyticsAPI`) and the `…Async` members on
///   `JsBaoClient` — awaits into this actor. The synchronous forms that bridged
///   the conversion were since removed.
public actor AnalyticsQueue {
    public static let unauthenticatedUser = "UNAUTHENTICATED"

    /// Shared formatter — `ISO8601DateFormatter` is expensive to construct,
    /// so we reuse one instance instead of allocating per event. The class
    /// is documented as thread-safe for `string(from:)` calls, so the
    /// immutable shared instance is safe to read concurrently even though
    /// `ISO8601DateFormatter` is not `Sendable` — hence `nonisolated(unsafe)`.
    nonisolated(unsafe) private static let timestampFormatter = ISO8601DateFormatter()

    /// Immutable and `Sendable`, so the `nonisolated` entry points below can
    /// report a dropped event without hopping onto the actor first.
    private nonisolated let logger: Logger

    // Buffer
    private var buffer: [[String: JSONValue]] = []
    private var flushTimer: Task<Void, Never>?
    private var rateCounter = 0
    private var rateWindowStart: Date = Date()

    // In-flight flush task (send + persist-on-failure). Tracked so
    // destroy() can await any final flush before the storage layer
    // closes — see AuthController.pendingPersistTask for the same
    // pattern's motivation.
    private var pendingFlushTask: Task<Void, Never>?

    // Every batch handed to the transport and not yet settled, by id. A
    // `flush()` can start while an earlier send is still out, so the latest
    // task alone does not account for them all; the logout drain and
    // `awaitPendingPersistence()` wait for each one (#6597).
    private var inFlightDeliveries: [Int: Task<Void, Never>] = [:]
    private var nextDeliveryId = 0

    // Bumped when a logout retires the signed-out user's queue. A batch or a
    // restore started under an earlier generation settles without touching the
    // buffer, so a late failure cannot hand their events to the next user (#6597).
    private var generation = 0

    // True until the signed-in user's stored events are back in the buffer:
    // at construction and after each logout. Until then a persist would
    // replace their row with only what was logged since, so it restores
    // first (#6597).
    private var needsRestore = true
    private var restoreInFlight: (id: Int, userId: String, task: Task<Void, Never>)?
    private var nextRestoreId = 0

    // The user whose session the buffer was filled under, read at every entry
    // point. When the signed-in user is another one, with or without a logout
    // in between, the buffer is retired before anything is sent or persisted
    // under the new user (#6597). `nil` until the first read.
    private var sessionUser: String??

    // The user the last logout drained, whose row a wiping logout deletes.
    private var loggedOutUser: String?

    /// How long a logout waits for the signed-out user's events to be sent or
    /// stored before it carries on. A stalled socket must not hang sign-out;
    /// the web client uses the same bound.
    static let logoutSettleNanoseconds: UInt64 = 2_000_000_000

    // Overrides
    private var planOverride: String?
    private var appVersionOverride: String?

    // Config
    private static let flushIntervalMs: Int = 100
    private static let rateLimit: Int = 300
    private static let burstCap: Int = 60
    private static let maxPersistedBytes: Int = 1024 * 1024
    private static let contextBlobLimit: Int = 1024

    // Dependencies. Supplied at construction rather than assigned afterwards:
    // an actor has no synchronous setter, and `JsBaoClient` builds the queue
    // in its own `init` where the collaborators are already in hand (the same
    // ordering fix Phase D2 made for `KvCache`'s emitter).
    private let sendMessage: (@Sendable (String) async throws -> Void)?
    private let getConnectionId: (@Sendable () -> String?)?
    private let getUserId: (@Sendable () -> String?)?
    private let offlineStore: OfflineStore?
    private let appId: String
    /// The client's version, stamped as `app_version` on events that carry
    /// none of their own.
    private let appVersion: String?

    /// Test-observability hook: invoked with the fully-prepared event right
    /// before it is buffered. Internal (visible only via `@testable import`)
    /// — the live-integration analytics tests use it to observe auto-events
    /// the same way the JS tests observe `client.analyticsQueue`.
    /// Never set in production code.
    private var onEventLogged: (@Sendable ([String: JSONValue]) -> Void)?

    /// Test-observability hook: invoked once each time `scheduleFlush()`
    /// actually creates a new flush timer (not on calls that find one
    /// already scheduled). Internal (visible only via `@testable import`)
    /// — the #1985 concurrency test uses it to assert that a burst of
    /// concurrent `logEvent`s schedules exactly one timer. Never set in
    /// production code.
    private var onFlushScheduled: (@Sendable () -> Void)?

    // Internal: takes the module-internal `Logger` (#2363).
    init(
        logger: Logger,
        appId: String = "",
        offlineStore: OfflineStore? = nil,
        sendMessage: (@Sendable (String) async throws -> Void)? = nil,
        getConnectionId: (@Sendable () -> String?)? = nil,
        getUserId: (@Sendable () -> String?)? = nil,
        appVersion: String? = nil
    ) {
        self.logger = logger.forScope(scope: "analytics")
        self.appId = appId
        self.appVersion = appVersion
        self.offlineStore = offlineStore
        self.sendMessage = sendMessage
        self.getConnectionId = getConnectionId
        self.getUserId = getUserId
    }

    // MARK: - Test hooks

    func setOnEventLogged(_ hook: (@Sendable ([String: JSONValue]) -> Void)?) {
        onEventLogged = hook
    }

    func setOnFlushScheduled(_ hook: (@Sendable () -> Void)?) {
        onFlushScheduled = hook
    }

    /// The buffered rows, for tests that need to assert what a restore or a
    /// failed send actually put back.
    var bufferedEvents: [[String: JSONValue]] { buffer }

    // MARK: - Overrides

    /// Override the plan field on all subsequent analytics events.
    public func setPlanOverride(_ plan: String?) {
        planOverride = plan
    }

    /// Override the app version field on all subsequent analytics events.
    public func setAppVersionOverride(_ version: String?) {
        appVersionOverride = version
    }

    // MARK: - Preparing an event off the actor

    /// An event that has been lowered into the buffer's row shape but not yet
    /// buffered, carrying the instant it was logged.
    ///
    /// The instant travels as a `Date` rather than a formatted string because
    /// `ISO8601DateFormatter` is the single most expensive step per event, and
    /// a rate-limited event never needs it — the queue formats after it has
    /// decided to keep the event. Carrying it at all is what lets a caller that
    /// prepares an event off the actor (`prepared(_:)`, which the client's
    /// `logAnalyticsEventAsync` uses) record the time it *logged* the event
    /// rather than the time the actor got to it.
    public struct PreparedEvent: Sendable {
        var row: [String: JSONValue]
        var occurredAt: Date
    }

    /// Lower a caller's untyped event into the buffer's row shape **on the
    /// calling thread** — the untyped shape cannot cross the actor boundary, so
    /// this is where an `Any` graph stops.
    ///
    /// Returns `nil` for an event that is not JSON-representable. Such an event
    /// is dropped, but never silently: the drop is logged here, which is the
    /// visibility the Phase D2 bridge lost when it replaced a throwing
    /// `JSONSerialization` call with a `compactMap`.
    public nonisolated func prepared(_ event: [String: Any]) -> PreparedEvent? {
        do {
            let row = try JSONValue.typedRow(from: event, subject: "Analytics event fields")
            return PreparedEvent(row: row, occurredAt: Date())
        } catch {
            logger.warn("Dropping a non-JSON-representable analytics event:", error.localizedDescription)
            return nil
        }
    }

    /// The typed twin of `prepared(_:)` — nothing can fail here, and no
    /// conversion is needed: `AnalyticsEventInput` builds the row directly.
    public nonisolated func prepared(_ event: AnalyticsEventInput) -> PreparedEvent {
        PreparedEvent(row: event.asJSONObject(), occurredAt: Date())
    }

    // MARK: - Event Logging

    /// Typed entry point used by `client.analytics.logEvent(_:)`. Funnels
    /// through the same defaulting / override / rate-limit logic as every
    /// other entry point.
    public func logEvent(_ event: AnalyticsEventInput) {
        ingest(event.asJSONObject(), occurredAt: Date())
    }

    /// Log an event that is `origin`'s, the user signed in when it happened
    /// (`nil`: nobody). It is dropped when another user, or nobody, is signed
    /// in by the time it reaches the buffer, and one that happened signed out
    /// is stamped `UNAUTHENTICATED` whoever signs in meanwhile.
    func logEvent(_ event: AnalyticsEventInput, origin: String?) {
        var row = event.asJSONObject()
        if row["user_ulid"] == nil { row["user_ulid"] = .string(origin ?? Self.unauthenticatedUser) }
        ingest(row, occurredAt: Date(), onlyFor: origin)
    }

    /// Entry point for a row prepared off the actor (see `prepared(_:)`).
    public func logEvent(_ event: PreparedEvent) {
        ingest(event.row, occurredAt: event.occurredAt)
    }

    /// Entry point for callers that build the typed shape themselves.
    public func logEvent(_ event: [String: JSONValue]) {
        ingest(event, occurredAt: Date())
    }

    /// `owner`, when given, is the user the event belongs to. They are compared
    /// after the retire: a change of user between the two reads drops the event
    /// here or retires it with the buffer at the next entry point.
    private func ingest(_ event: [String: JSONValue], occurredAt: Date, onlyFor owner: String? = nil) {
        retireIfUserChanged()
        if let owner, owner != getUserId?() {
            logger.debug("Dropping an analytics event logged by a user who is no longer signed in")
            return
        }
        guard isWithinRateLimit() else {
            logger.debug("Analytics rate limit exceeded, dropping event")
            return
        }

        var preparedEvent = event
        if preparedEvent["user_ulid"] == nil {
            preparedEvent["user_ulid"] = .string(getUserId?() ?? Self.unauthenticatedUser)
        }
        preparedEvent["timestamp"] = .string(Self.timestampFormatter.string(from: occurredAt))

        // Apply overrides
        if let plan = planOverride { preparedEvent["plan"] = .string(plan) }
        // The override wins, then the event's own value, then the client's.
        if let version = appVersionOverride {
            preparedEvent["app_version"] = .string(version)
        } else if preparedEvent["app_version"] == nil, let appVersion {
            preparedEvent["app_version"] = .string(appVersion)
        }

        // Trim context_json if too large
        if let context = preparedEvent["context_json"], context.objectValue != nil,
           let data = try? JSONCoding.encodeData(context), data.count > Self.contextBlobLimit {
            preparedEvent["context_json"] = nil
        }

        buffer.append(preparedEvent)

        onEventLogged?(preparedEvent)

        scheduleFlush()
    }

    // MARK: - Flush

    /// Drain the buffer and hand the batch to the transport **without waiting
    /// for the send**. This is the shape the queue has always had — the send
    /// has always run in an unstructured `Task`.
    public func flush() {
        retireIfUserChanged()
        guard let batch = takeBatch() else { return }
        startDelivery(batch)
    }

    /// Drain the buffer and wait until the batch has actually reached the
    /// socket — or, on a send failure, until the events are re-buffered and
    /// persisted.
    ///
    /// This is what the fire-and-forget `flush()` above cannot offer: it
    /// returns as soon as the send is *scheduled*, so a caller that flushes and
    /// then tears the client down can lose the batch. The public `flushAsync()`
    /// and `flushAnalyticsAsync()` come through here.
    public func flushAndWait() async {
        retireIfUserChanged()
        guard let batch = takeBatch() else { return }
        await startDelivery(batch).value
    }

    /// Hand a batch to the transport in its own task, tracked until it settles.
    @discardableResult
    private func startDelivery(_ batch: (message: String, events: [[String: JSONValue]])) -> Task<Void, Never> {
        let id = nextDeliveryId
        nextDeliveryId += 1
        let batchGeneration = generation
        let task = Task {
            await self.deliver(batch, generation: batchGeneration)
            self.finishDelivery(id)
        }
        inFlightDeliveries[id] = task
        pendingFlushTask = task
        return task
    }

    private func finishDelivery(_ id: Int) {
        inFlightDeliveries[id] = nil
    }

    /// Wait until no batch is out, including any started while waiting.
    private func awaitInFlightDeliveries() async {
        while let task = inFlightDeliveries.values.first {
            await task.value
        }
    }

    /// Take the whole buffer and encode it as one `analytics.batch` frame.
    ///
    /// Returns `nil` — leaving the events buffered — when there is nothing to
    /// send, when there is no connection to send it on, or when the frame
    /// cannot be encoded. The buffer is only emptied for a batch that is
    /// actually handed on.
    private func takeBatch() -> (message: String, events: [[String: JSONValue]])? {
        let events = buffer
        buffer.removeAll()
        guard !events.isEmpty else { return nil }

        guard let connectionId = getConnectionId?() else {
            // Re-buffer for later
            buffer.insert(contentsOf: events, at: 0)
            return nil
        }

        let message: [String: JSONValue] = [
            "type": .string("analytics.batch"),
            "connection_id": .string(connectionId),
            "events": .array(events.map { .object($0) }),
        ]

        guard let jsonData = try? JSONCoding.encodeData(message),
              let jsonString = String(data: jsonData, encoding: .utf8) else {
            // Not reachable for a `JSONValue` graph, but re-buffer rather than
            // drop: the pre-D3 code returned here and lost the batch.
            buffer.insert(contentsOf: events, at: 0)
            logger.warn("Failed to encode an analytics batch; keeping the events buffered")
            return nil
        }

        return (jsonString, events)
    }

    private func deliver(_ batch: (message: String, events: [[String: JSONValue]]), generation batchGeneration: Int) async {
        do {
            try await sendMessage?(batch.message)
        } catch {
            // A logout retired the queue this batch was taken from: its events
            // belong to the signed-out user, so they are dropped rather than
            // buffered or persisted under whoever is signed in now (#6597).
            guard batchGeneration == generation else {
                logger.debug("Dropping a failed analytics batch from a signed-out session")
                return
            }
            // Persist failed events
            buffer.insert(contentsOf: batch.events, at: 0)
            await persistBuffer()
        }
    }

    /// Wait for any in-flight flush task to drain. Called from
    /// `JsBaoClient.destroy()` after `destroy()` cancels the periodic
    /// flush timer and triggers the final flush — without awaiting,
    /// the persist-on-failure path could race the SQLite close.
    public func awaitPendingPersistence() async {
        await awaitInFlightDeliveries()
    }

    // MARK: - Persistence

    public func persistBuffer() async {
        retireIfUserChanged()
        let userId = getUserId?()
        let persistGeneration = generation
        if let userId {
            // The signed-in user's stored row comes back into the buffer
            // before anything is written over it (#6597).
            await restoreIfNeeded(userId: userId)
            // The restore suspends. When the user changed meanwhile, the
            // buffer is the previous user's: it is retired here, and this
            // persist is abandoned rather than given the new user's row.
            retireIfUserChanged()
            guard generation == persistGeneration, getUserId?() == userId else {
                logger.debug("Dropping an analytics persist that outlived its user")
                return
            }
        }

        // Enforce the persisted-bytes cap (oldest-event eviction) before
        // reading the buffer to persist, mirroring the JS client's
        // `enforcePersistenceCap()` which trims the buffer in place ahead
        // of every persist (analyticsQueue.ts).
        enforcePersistenceCap()

        let events = buffer

        guard !events.isEmpty, let userId else { return }

        do {
            try await offlineStore?.persistAnalyticsQueue(appId: appId, userId: userId, events: events)
        } catch {
            logger.warn("Failed to persist analytics queue:", error.localizedDescription)
        }
    }

    /// Trim the oldest buffered events until the serialized buffer fits
    /// within `maxPersistedBytes` (1 MiB), matching the JS client's FIFO
    /// `enforcePersistenceCap()`. Byte count is the UTF-8 length of the
    /// JSON-serialized buffer — the same payload the OfflineStore persists.
    private func enforcePersistenceCap() {
        var totalBytes = estimatedBufferBytes(buffer)
        if totalBytes <= Self.maxPersistedBytes { return }

        logger.warn(
            "Offline analytics queue exceeded capacity; truncating oldest events",
            "totalBytes=\(totalBytes) limit=\(Self.maxPersistedBytes)"
        )

        while !buffer.isEmpty && totalBytes > Self.maxPersistedBytes {
            buffer.removeFirst()
            totalBytes = estimatedBufferBytes(buffer)
        }
    }

    /// UTF-8 byte length of the JSON-serialized events, matching JS's
    /// `estimatedBufferBytes` (`utf8ByteLength(JSON.stringify(events))`).
    /// Returns 0 for an empty buffer.
    private func estimatedBufferBytes(_ events: [[String: JSONValue]]) -> Int {
        if events.isEmpty { return 0 }
        guard let data = try? JSONCoding.encodeData(events.map { JSONValue.object($0) }) else { return 0 }
        return data.count
    }

    /// Put the signed-in user's stored events back in front of the buffer,
    /// once per session: at start-up, and at the first sign-in after each
    /// logout. A no-op when this session's restore already ran.
    public func restoreBuffer() async {
        retireIfUserChanged()
        guard let userId = getUserId?() else { return }
        await restoreIfNeeded(userId: userId)
    }

    private func restoreIfNeeded(userId: String) async {
        guard needsRestore else { return }
        if let inFlight = restoreInFlight, inFlight.userId == userId {
            await inFlight.task.value
            return
        }
        let id = nextRestoreId
        nextRestoreId += 1
        let restoreGeneration = generation
        let task = Task { await self.loadStoredEvents(userId: userId, generation: restoreGeneration) }
        restoreInFlight = (id, userId, task)
        await task.value
        if restoreInFlight?.id == id { restoreInFlight = nil }
    }

    private func loadStoredEvents(userId: String, generation restoreGeneration: Int) async {
        var events: [[String: JSONValue]] = []
        do {
            events = try await offlineStore?.loadAnalyticsQueue(appId: appId, userId: userId) ?? []
        } catch {
            logger.warn("Failed to restore analytics queue:", error.localizedDescription)
        }
        // A logout that ran while the row was loading retired this user's
        // queue; another user signed in meanwhile restores their own.
        guard restoreGeneration == generation, getUserId?() == userId else { return }
        needsRestore = false
        if !events.isEmpty {
            buffer.insert(contentsOf: events, at: 0)
            scheduleFlush()
        }
    }

    // MARK: - Logout and user changes

    /// The signed-in user, `nil` when nobody is.
    private func currentUser() -> String? {
        guard let userId = getUserId?(), !userId.isEmpty else { return nil }
        return userId
    }

    /// Retire the buffer when the signed-in user is no longer the one it was
    /// filled under: another user's token replaced theirs, or theirs was
    /// cleared. What they had buffered is dropped, never sent or persisted
    /// under whoever is signed in now. Events logged while nobody was signed in
    /// carry on into the next session.
    private func retireIfUserChanged() {
        let current = currentUser()
        guard let recorded = sessionUser else {
            sessionUser = .some(current)
            return
        }
        guard recorded != current else { return }
        sessionUser = .some(current)
        guard recorded != nil else { return }
        if !buffer.isEmpty {
            logger.debug("Dropping \(buffer.count) analytics event(s) logged by the previous user")
        }
        retire()
    }

    /// End the buffer's session: batches still out and restores still loading
    /// settle without touching the buffer, the next user's stored events are
    /// restored at their sign-in, and the buffer is emptied.
    private func retire() {
        generation += 1
        needsRestore = true
        restoreInFlight = nil
        flushTimer?.cancel()
        flushTimer = nil
        buffer.removeAll()
    }

    /// Called when the client's signed-in user changed, so the previous
    /// user's buffer is retired at once rather than at the queue's next use.
    func signedInUserChanged() {
        retireIfUserChanged()
    }

    /// Hand the signed-in user's events on before their session goes, and
    /// empty the buffer: what reaches the socket is sent under their session,
    /// and the rest is persisted under their key, or, on a wiping logout,
    /// dropped along with their stored row. Called at the start of a logout,
    /// while the token and the socket are still up (#6597).
    ///
    /// Waits at most `timeout` nanoseconds. Past it the batches still out are
    /// retired (sent if their send succeeds, dropped if it fails), the rest of
    /// the buffer is dropped, and the logout carries on.
    func drainForLogout(
        wipeLocal: Bool = false,
        within timeout: UInt64 = AnalyticsQueue.logoutSettleNanoseconds
    ) async {
        retireIfUserChanged()
        flushTimer?.cancel()
        flushTimer = nil
        let userId = currentUser()
        loggedOutUser = userId
        let drainGeneration = generation
        let handOff = Task {
            await self.handOffForLogout(userId: userId, wipeLocal: wipeLocal, generation: drainGeneration)
        }
        if await taskFinishes(handOff, withinNanoseconds: timeout) { return }
        logger.warn("The logout's analytics hand-off did not settle in time; dropping the unsent events")
        if generation == drainGeneration { retire() }
    }

    private func handOffForLogout(userId: String?, wipeLocal: Bool, generation drainGeneration: Int) async {
        // Every batch already in flight settles first: sent, or put back and persisted.
        await awaitInFlightDeliveries()
        guard generation == drainGeneration else { return }
        // Their stored events not yet restored this session go out now too,
        // and are not written over by the persist below.
        if let userId { await restoreIfNeeded(userId: userId) }
        guard generation == drainGeneration else { return }
        await flushAndWait()
        await awaitInFlightDeliveries()
        guard generation == drainGeneration else { return }
        // No connection, or a send that failed: the buffer is the user's
        // unsent events. It replaces what their row held, or on a wiping
        // logout it is dropped and the row deleted.
        if let userId {
            enforcePersistenceCap()
            do {
                if wipeLocal {
                    try await offlineStore?.clearAnalyticsQueue(appId: appId, userId: userId)
                } else {
                    try await offlineStore?.persistAnalyticsQueue(appId: appId, userId: userId, events: buffer)
                }
            } catch {
                logger.warn("Failed to hand the analytics queue on at logout:", error.localizedDescription)
            }
        }
        guard generation == drainGeneration else { return }
        buffer.removeAll()
    }

    /// Drop whatever is still buffered once the signed-out user's token is
    /// gone, so nothing they logged is sent or persisted under the next user.
    /// A batch still in flight is not awaited: the generation bump means a
    /// late failure drops its events instead of re-buffering them. A wiping
    /// logout deletes the signed-out user's stored row again here, in case a
    /// send that failed since the drain stored it.
    func discardForLogout(wipeLocal: Bool = false) async {
        retire()
        sessionUser = .some(currentUser())
        guard wipeLocal, let userId = loggedOutUser else { return }
        do {
            try await offlineStore?.clearAnalyticsQueue(appId: appId, userId: userId)
        } catch {
            logger.warn("Failed to delete the analytics queue at logout:", error.localizedDescription)
        }
    }

    // MARK: - Lifecycle

    /// Cancel the periodic flush timer and drain whatever is buffered, waiting
    /// for the send. `JsBaoClient.destroy()` closes the storage layer right
    /// after, so this must not return while a persist-on-failure write is
    /// still outstanding.
    public func destroy() async {
        flushTimer?.cancel()
        flushTimer = nil
        await flushAndWait()
    }

    deinit {
        // Final safety net: if the owning client was destroyed without
        // calling destroy() (and therefore without flushing), we still cancel
        // the timer here. We can't await in a deinit, so we cannot call the
        // async persistBuffer() — callers should call destroy() explicitly
        // before letting the queue go out of scope to guarantee persistence.
        flushTimer?.cancel()
    }

    // MARK: - Private

    private func scheduleFlush() {
        // Check-and-schedule must be atomic: the `flushTimer != nil` check and
        // the assignment must not be separated, or two concurrent `logEvent`s
        // could both see "no timer" and each schedule one (issue #1985). Under
        // the lock that was one `withLock` hold; under actor isolation it is
        // this region containing **no `await`** — a property the compiler does
        // not check for you, so `AnalyticsQueueFlushTimerRaceTests` asserts the
        // behavior and the D3 structural test asserts the region. Creating the
        // Task does not run its body, so it introduces no suspension; the
        // timer's own body (sleep, then flush) runs later.
        guard flushTimer == nil else { return }
        flushTimer = makeFlushTimer()
        onFlushScheduled?()
    }

    /// The timer's body lives here, not inline in `scheduleFlush()`, so the
    /// decision region above stays free of the word `await` — the structural
    /// test slices it on those two anchors, and an `await` inside a closure
    /// that does not run yet would read the same as a real suspension point.
    private func makeFlushTimer() -> Task<Void, Never> {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.flushIntervalMs) * 1_000_000)
            await self?.flushTimerFired()
        }
    }

    /// The timer's body, back on the actor: clear the timer slot first so a
    /// `logEvent` arriving during the flush schedules the next one.
    private func flushTimerFired() {
        flushTimer = nil
        flush()
    }

    private func isWithinRateLimit() -> Bool {
        let now = Date()
        let windowElapsed = now.timeIntervalSince(rateWindowStart)

        if windowElapsed >= 60 {
            rateCounter = 0
            rateWindowStart = now
        }

        if rateCounter >= Self.rateLimit {
            return false
        }

        // Burst check
        if rateCounter >= Self.burstCap && windowElapsed < 10 {
            return false
        }

        rateCounter += 1
        return true
    }
}

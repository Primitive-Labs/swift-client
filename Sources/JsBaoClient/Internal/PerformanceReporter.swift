import Foundation

/// The performance reporter (#7028): what the client sends to
/// `POST analytics/client-timings` when `performanceReporting` is on. A port
/// of the JS client's `performanceReporter.ts`.
///
/// It is built only when reporting is on. It queues, in memory, each answered
/// call over the slow threshold as a slow entry and a `sampleRate` sample of
/// the other answered calls into its route's histogram, and posts at most once
/// per 60 s, when the app enters the background, and on `disconnect()` (which
/// `destroy()` runs).
///
/// - A call is queued only when the session it was sent in (the identity
///   epoch read with its token) is still the current one, signed in. The queue
///   belongs to one epoch: an event or a post under another discards it, and a
///   batch is posted only with a token read together with its epoch.
/// - The queue is bounded: 50 slow entries (later ones are dropped) and 50
///   routes, the 50th being `(other)`, into which every further route folds.
/// - Every body is one the server accepts: at most 50 slow entries, 50 routes,
///   200 rows and 32,768 bytes. Routes that do not fit wait for the next post
///   (and are dropped by the post on `disconnect`).
/// - A refused or failed post drops its batch and logs one `[perf]` line;
///   after a 429 or 503 the next post waits `Retry-After`, at least 60 s.
///
/// State is guarded by a lock rather than an actor, so a call's event is
/// queued synchronously, before the call returns to the app.
final class PerformanceReporter: @unchecked Sendable {
    /// The server's batch limits, which every posted body stays within.
    enum Limits {
        static let maxSlow = 50
        static let maxRoutes = 50
        static let maxRows = 200
        static let maxBodyBytes = 32_768
        static let maxMs: Double = 600_000
        static let maxCount = 100_000
    }

    /// How long the reporter waits between posts, and the least it waits after a 429 or 503.
    static let intervalMs: Double = 60_000

    /// The platforms the server accepts in a body.
    static let platforms: Set<String> = [
        "web", "node", "worker", "react-native", "ios", "macos", "tvos", "watchos", "visionos", "android", "other",
    ]

    private static let httpMethods: Set<String> = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]
    private static let otherRoute = "(other)"

    enum FlushReason: Sendable {
        case timer
        case background
        case disconnect
    }

    /// One slow call, as the body carries it.
    struct SlowEntry: Codable, Equatable, Sendable {
        let transport: String
        let method: String
        let route: String
        let ms: Double
        var serverMs: Double?
        var status: Int?
        var requestId: String?
    }

    /// One route's histogram, as `queued()` shows it.
    struct RouteSnapshot: Sendable {
        let transport: String
        let method: String
        let route: String
        let buckets: [(Int, Int)]
    }

    /// What is queued now, for tests and diagnostics.
    struct Snapshot: Sendable {
        let slow: [SlowEntry]
        let routes: [RouteSnapshot]
    }

    private struct HistogramEntry: Encodable {
        let transport: String
        let method: String
        let route: String
        let buckets: [[Int]]
    }

    private struct Body: Encodable {
        let v = 1
        let histogramVersion = perfHistogramVersion
        let sdk = "swift"
        let platform: String?
        let sampleRate: Double
        var slow: [SlowEntry]?
        var histograms: [HistogramEntry]?
    }

    private struct QueuedRoute {
        let transport: String
        let method: String
        let route: String
        var buckets: [Int: Int] = [:]
    }

    typealias Post = @Sendable (_ body: String, _ token: String) async throws -> (status: Int, retryAfter: String?)
    typealias SetTimer = @Sendable (_ ms: Double, _ fire: @escaping @Sendable () -> Void) -> (@Sendable () -> Void)

    private let settings: PerformanceReportingSettings
    private let platform: String?
    private let now: @Sendable () -> Double
    private let random: @Sendable () -> Double
    private let setTimer: SetTimer
    private let currentCredentials: @Sendable () -> RequestCredentials
    private let networkingAllowed: @Sendable () -> Bool
    private let post: Post
    private let log: @Sendable (String) -> Void

    // Guarded by `lock`.
    private let lock = NSLock()
    private var slow: [SlowEntry] = []
    private var routeOrder: [String] = []
    private var routes: [String: QueuedRoute] = [:]
    /// The epoch the queue was filled in, or nil while it belongs to none.
    private var epoch: UInt64?
    private var cancelTimer: (@Sendable () -> Void)?
    /// No post before this moment: the back-off after a 429 or 503.
    private var nextPostAt: Double = 0
    private var stopped = false

    init(
        settings: PerformanceReportingSettings,
        platform: String?,
        now: @escaping @Sendable () -> Double = RequestTimer.monotonicMs,
        random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
        setTimer: @escaping SetTimer = PerformanceReporter.taskTimer,
        currentCredentials: @escaping @Sendable () -> RequestCredentials,
        networkingAllowed: @escaping @Sendable () -> Bool,
        post: @escaping Post,
        log: @escaping @Sendable (String) -> Void
    ) {
        self.settings = settings
        self.platform = platform.flatMap { Self.platforms.contains($0) ? $0 : nil }
        self.now = now
        self.random = random
        self.setTimer = setTimer
        self.currentCredentials = currentCredentials
        self.networkingAllowed = networkingAllowed
        self.post = post
        self.log = log
    }

    /// A timer on a task; cancelling it cancels the task.
    static let taskTimer: SetTimer = { ms, fire in
        let task = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0, ms) * 1_000_000))
            if !Task.isCancelled { fire() }
        }
        return { task.cancel() }
    }

    // MARK: - Queue

    /// What is queued now.
    func queued() -> Snapshot {
        lock.withLock {
            Snapshot(
                slow: slow,
                routes: routeOrder.compactMap { routes[$0] }.map { route in
                    RouteSnapshot(
                        transport: route.transport, method: route.method, route: route.route,
                        buckets: route.buckets.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
                    )
                }
            )
        }
    }

    /// The signed-in user changed: discard the queue and its timer.
    func sessionChanged() {
        lock.withLock { clearLocked() }
    }

    /// Stop the timer; nothing more is queued and only a `disconnect` flush posts.
    func stop() {
        let cancel: (@Sendable () -> Void)? = lock.withLock {
            stopped = true
            let cancel = cancelTimer
            cancelTimer = nil
            return cancel
        }
        cancel?()
    }

    /// Stop for good and discard what is queued: the client is being destroyed.
    func dispose() {
        stop()
        lock.withLock { clearLocked() }
    }

    private func clearLocked() {
        slow = []
        routeOrder = []
        routes = [:]
        epoch = nil
        cancelTimer?()
        cancelTimer = nil
    }

    private static func clampMs(_ ms: Double) -> Double {
        guard ms.isFinite, ms >= 0 else { return 0 }
        return min(Limits.maxMs, (ms * 10).rounded() / 10)
    }

    private static func isWsRoute(_ route: String) -> Bool {
        let bytes = Array(route.utf8)
        guard (1...48).contains(bytes.count), let first = bytes.first, isLetter(first) else { return false }
        return bytes.allSatisfy { isLetter($0) || $0 == 0x2e }
    }

    private static func isLetter(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) }

    private static func isHttpRoute(_ route: String) -> Bool {
        let bytes = Array(route.utf8)
        guard bytes.first == 0x2f, bytes.count <= 160 else { return false }
        return bytes.allSatisfy { (0x21...0x7e).contains($0) && $0 != 0x3f && $0 != 0x23 && $0 != 0x40 && $0 != 0x25 }
    }

    /// The transport, method and route a body may carry for `event`, or nil.
    private static func reportable(_ event: RequestTimingEvent) -> (transport: String, method: String, route: String)? {
        switch event.transport {
        case .ws:
            return isWsRoute(event.route) ? ("ws", "WS", event.route) : nil
        case .http:
            guard httpMethods.contains(event.method) else { return nil }
            let valid = event.route == otherRoute || isHttpRoute(event.route)
            return ("http", event.method, valid ? event.route : otherRoute)
        }
    }

    /// Queue one timed call sent in `mark`'s session, when it is reportable.
    func record(_ event: RequestTimingEvent, _ mark: ReportingSessionMark) {
        let current = currentCredentials().mark
        lock.withLock {
            guard !stopped else { return }
            if let epoch, epoch != current.epoch { clearLocked() }
            guard mark.signedIn, current.signedIn, mark.epoch == current.epoch else { return }
            switch event.transport {
            case .http where event.status == nil: return
            case .ws where !event.ok: return
            default: break
            }
            guard let target = Self.reportable(event) else { return }
            if event.slow {
                guard slow.count < Limits.maxSlow else { return }
                var entry = SlowEntry(transport: target.transport, method: target.method, route: target.route, ms: Self.clampMs(event.durationMs))
                if target.transport == "http" {
                    if let serverMs = event.serverMs { entry.serverMs = Self.clampMs(serverMs) }
                    if let status = event.status, (100...599).contains(status) { entry.status = status }
                    if let requestId = event.requestId, rayId(of: requestId) == requestId { entry.requestId = requestId }
                }
                epoch = current.epoch
                slow.append(entry)
            } else {
                guard random() < settings.sampleRate else { return }
                epoch = current.epoch
                countLocked(target, bucket: perfHistogramBucket(event.durationMs))
            }
            scheduleLocked()
        }
    }

    private func countLocked(_ target: (transport: String, method: String, route: String), bucket: Int) {
        var key = "\(target.transport) \(target.method) \(target.route)"
        if routes[key] == nil {
            let otherKey = "http GET \(Self.otherRoute)"
            if routes.count >= Limits.maxRoutes - 1, key != otherKey {
                key = otherKey
                if routes[key] == nil {
                    routes[key] = QueuedRoute(transport: "http", method: "GET", route: Self.otherRoute)
                    routeOrder.append(key)
                }
            } else {
                routes[key] = QueuedRoute(transport: target.transport, method: target.method, route: target.route)
                routeOrder.append(key)
            }
        }
        let count = min(Limits.maxCount, (routes[key]?.buckets[bucket] ?? 0) + 1)
        routes[key]?.buckets[bucket] = count
    }

    private func scheduleLocked() {
        guard !stopped, cancelTimer == nil else { return }
        let wait = max(Self.intervalMs, nextPostAt - now())
        cancelTimer = setTimer(wait) { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.cancelTimer = nil }
            Task { await self.flush(reason: .timer) }
        }
    }

    private var emptyLocked: Bool { slow.isEmpty && routes.isEmpty }

    /// One body from the queue, removing what it carries; nil when empty.
    private func takeBatchLocked() -> (body: String, heldBack: Int)? {
        guard !emptyLocked else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var body = Body(platform: platform, sampleRate: settings.sampleRate)
        let takenSlow = slow
        slow = []
        if !takenSlow.isEmpty { body.slow = takenSlow }
        var rows = takenSlow.count
        var probe = body
        probe.histograms = []
        var bytes = (try? encoder.encode(probe).count) ?? 0
        var histograms: [HistogramEntry] = []
        var sent: Set<String> = []
        for key in routeOrder {
            guard let route = routes[key] else { continue }
            if histograms.count >= Limits.maxRoutes { break }
            let entry = HistogramEntry(
                transport: route.transport, method: route.method, route: route.route,
                buckets: route.buckets.sorted { $0.key < $1.key }.map { [$0.key, $0.value] }
            )
            let entryBytes = ((try? encoder.encode(entry).count) ?? Limits.maxBodyBytes) + 1
            if rows + entry.buckets.count > Limits.maxRows { continue }
            if bytes + entryBytes > Limits.maxBodyBytes { continue }
            histograms.append(entry)
            rows += entry.buckets.count
            bytes += entryBytes
            sent.insert(key)
        }
        for key in sent { routes.removeValue(forKey: key) }
        routeOrder.removeAll { sent.contains($0) }
        if !histograms.isEmpty { body.histograms = histograms }
        guard !takenSlow.isEmpty || !histograms.isEmpty,
              let data = try? encoder.encode(body), let text = String(data: data, encoding: .utf8)
        else { return nil }
        return (text, routes.count)
    }

    // MARK: - Posting

    /// Post what is queued, when networking is allowed, the session is still
    /// the one that filled the queue, and no back-off is running. On
    /// `disconnect` the routes that do not fit one body are dropped. Never throws.
    func flush(reason: FlushReason) async {
        let credentials = currentCredentials()
        let networking = networkingAllowed()
        enum Step { case none, post(body: String, token: String) }
        let step: Step = lock.withLock {
            if stopped && reason != .disconnect { return .none }
            guard let epoch, epoch == credentials.mark.epoch, credentials.mark.signedIn else {
                if epoch != nil { clearLocked() }
                return .none
            }
            if emptyLocked { return .none }
            if !networking || now() < nextPostAt {
                scheduleLocked()
                return .none
            }
            guard let token = credentials.token, let batch = takeBatchLocked() else { return .none }
            if reason == .disconnect, batch.heldBack > 0 {
                routes = [:]
                routeOrder = []
                log("[perf] dropped \(batch.heldBack) held-back routes that did not fit the last report before disconnect")
            }
            cancelTimer?()
            cancelTimer = nil
            return .post(body: batch.body, token: token)
        }
        guard case let .post(body, token) = step else { return }
        let answer: (status: Int, retryAfter: String?)
        do {
            answer = try await post(body, token)
        } catch {
            log("[perf] client timings were not sent: \(error.localizedDescription)")
            lock.withLock { if !emptyLocked { scheduleLocked() } }
            return
        }
        lock.withLock {
            if answer.status == 429 || answer.status == 503 {
                let seconds = answer.retryAfter.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                let waitMs = max(Self.intervalMs, (seconds?.isFinite ?? false) ? seconds! * 1000 : 0)
                nextPostAt = now() + waitMs
                log("[perf] client timings were refused (HTTP \(answer.status)); the next report waits \(Int((waitMs / 1000).rounded())) s")
            } else if !(200..<300).contains(answer.status) {
                log("[perf] client timings were refused (HTTP \(answer.status)); the batch was dropped")
            }
            if !emptyLocked { scheduleLocked() }
        }
    }

    /// `flush(reason:)`, waiting at most `seconds`: a post that does not
    /// answer in time is left to finish on its own.
    func flush(reason: FlushReason, within seconds: Double) async {
        let work = Task { await self.flush(reason: reason) }
        let once = OnceSignal()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            once.arm(continuation)
            Task {
                await work.value
                once.fire()
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                once.fire()
            }
        }
    }
}

/// Resumes one continuation once, whichever party fires first.
private final class OnceSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var fired = false

    func arm(_ continuation: CheckedContinuation<Void, Never>) {
        let resumeNow = lock.withLock { () -> Bool in
            if fired { return true }
            self.continuation = continuation
            return false
        }
        if resumeNow { continuation.resume() }
    }

    func fire() {
        let continuation: CheckedContinuation<Void, Never>? = lock.withLock {
            guard !fired else { return nil }
            fired = true
            let taken = self.continuation
            self.continuation = nil
            return taken
        }
        continuation?.resume()
    }
}

/// How the reporter, built during the client's construction, reaches the
/// client once it exists. Weak, so the reporter never keeps the client alive.
final class PerformanceReporterRelay: @unchecked Sendable {
    private let lock = NSLock()
    private weak var _client: JsBaoClient?

    var client: JsBaoClient? {
        get { lock.withLock { _client } }
        set { lock.withLock { _client = newValue } }
    }
}

import XCTest
@testable import JsBaoClient

/// #7028 behaviors 22 to 30, 25b and 32, edge cases E8 to E10 — the
/// performance reporter, on its own seams: an injected clock, timers, random
/// source, identity and post. Port of the JS client's
/// `performanceReporter.ts` rules; the body is the one
/// `POST analytics/client-timings` accepts (version 1, `sdk: "swift"`).
final class PerformanceReporterHermeticTests: XCTestCase {

    // MARK: - Fakes

    final class World: @unchecked Sendable {
        let lock = NSLock()
        var now: Double = 1_000_000
        var draws: [Double] = []
        var credentials = RequestCredentials(token: "token-a", mark: ReportingSessionMark(epoch: 3, signedIn: true))
        var networking = true
        var timers: [(ms: Double, fire: @Sendable () -> Void, cancelled: Bool)] = []
        var posts: [(body: [String: Any], bytes: Int, token: String)] = []
        var answers: [Result<(status: Int, retryAfter: String?), Error>] = []
        var lines: [String] = []
        var postGate: (() async -> Void)?

        func draw() -> Double { lock.withLock { draws.isEmpty ? 0 : draws.removeFirst() } }
        var liveTimers: [Double] { lock.withLock { timers.filter { !$0.cancelled }.map(\.ms) } }
        func fireTimer() {
            let fire: (@Sendable () -> Void)? = lock.withLock {
                guard let index = timers.firstIndex(where: { !$0.cancelled }) else { return nil }
                timers[index].cancelled = true
                return timers[index].fire
            }
            fire?()
        }
    }

    private func reporter(
        _ world: World,
        slowThresholdMs: Double = 500,
        sampleRate: Double = 1,
        platform: String? = "ios"
    ) -> PerformanceReporter {
        PerformanceReporter(
            settings: PerformanceReportingSettings(enabled: true, slowThresholdMs: slowThresholdMs, sampleRate: sampleRate),
            platform: platform,
            now: { world.lock.withLock { world.now } },
            random: { world.draw() },
            setTimer: { ms, fire in
                let index = world.lock.withLock { () -> Int in
                    world.timers.append((ms, fire, false))
                    return world.timers.count - 1
                }
                return { world.lock.withLock { world.timers[index].cancelled = true } }
            },
            currentCredentials: { world.lock.withLock { world.credentials } },
            networkingAllowed: { world.lock.withLock { world.networking } },
            post: { body, token in
                if let gate = world.lock.withLock({ world.postGate }) { await gate() }
                let parsed = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any] ?? [:]
                let answer: Result<(status: Int, retryAfter: String?), Error> = world.lock.withLock {
                    world.posts.append((parsed, body.utf8.count, token))
                    return world.answers.isEmpty ? .success((202, nil)) : world.answers.removeFirst()
                }
                return try answer.get()
            },
            log: { line in world.lock.withLock { world.lines.append(line) } }
        )
    }

    private static let mark = ReportingSessionMark(epoch: 3, signedIn: true)

    private static func http(
        _ route: String = "/me", method: String = "GET", ms: Double = 20, status: Int? = 200,
        serverMs: Double? = nil, requestId: String? = nil, slow: Bool = false
    ) -> RequestTimingEvent {
        RequestTimingEvent(
            transport: .http, method: method, path: route, route: route, durationMs: ms, status: status,
            ok: status.map { (200..<300).contains($0) } ?? false, serverMs: serverMs,
            networkMs: serverMs.map { max(0, ms - $0) }, serverTiming: serverMs.map { ["total": $0] },
            requestId: requestId, slow: slow
        )
    }

    private static func ws(_ name: String = "channel.subscribe", ms: Double = 20, ok: Bool = true, slow: Bool = false) -> RequestTimingEvent {
        RequestTimingEvent(
            transport: .ws, method: "WS", path: name, route: name, durationMs: ms, status: nil, ok: ok,
            serverMs: nil, networkMs: nil, serverTiming: nil, requestId: nil, slow: slow
        )
    }

    // MARK: - Behavior 22

    func testASlowHttpEventIsQueuedRoundedAndCapped() {
        let world = World()
        let reporter = reporter(world)
        reporter.record(Self.http(ms: 812.345, serverMs: 400.06, requestId: "a6827188fda82c39", slow: true), Self.mark)
        reporter.record(Self.http("/big", ms: 9_999_999, slow: true), Self.mark)
        reporter.record(Self.ws(ms: 700.04, slow: true), Self.mark)
        let slow = reporter.queued().slow
        XCTAssertEqual(slow.count, 3)
        XCTAssertEqual(slow[0], PerformanceReporter.SlowEntry(
            transport: "http", method: "GET", route: "/me", ms: 812.3, serverMs: 400.1, status: 200, requestId: "a6827188fda82c39"
        ))
        XCTAssertEqual(slow[1].ms, 600_000)
        XCTAssertEqual(slow[2], PerformanceReporter.SlowEntry(
            transport: "ws", method: "WS", route: "channel.subscribe", ms: 700, serverMs: nil, status: nil, requestId: nil
        ))
    }

    // MARK: - Behavior 23

    func testANonSlowEventIsSampledIntoItsRoutesBucket() {
        let world = World()
        world.draws = [0.05, 0.2, 0.0999]
        let reporter = reporter(world, sampleRate: 0.1)
        reporter.record(Self.http(ms: 12), Self.mark)
        reporter.record(Self.http(ms: 12), Self.mark)
        reporter.record(Self.http(ms: 12), Self.mark)
        let routes = reporter.queued().routes
        XCTAssertEqual(routes.count, 1)
        XCTAssertEqual(routes.first?.route, "/me")
        XCTAssertEqual(routes.first?.buckets.map(\.0), [perfHistogramBucket(12)])
        XCTAssertEqual(routes.first?.buckets.map(\.1), [2], "the draws under 0.1 are counted, the one over is not")
    }

    func testABucketsCountStopsAt100000() {
        let world = World()
        let reporter = reporter(world)
        for _ in 0..<100_005 { reporter.record(Self.http(ms: 3), Self.mark) }
        XCTAssertEqual(reporter.queued().routes.first?.buckets.first?.1, 100_000)
    }

    // MARK: - Behavior 24

    func testUnansweredAndUnreportableEventsAreNotQueued() {
        let world = World()
        let reporter = reporter(world)
        reporter.record(Self.http(status: nil, slow: true), Self.mark)
        reporter.record(Self.http(status: nil), Self.mark)
        reporter.record(Self.ws(ok: false, slow: true), Self.mark)
        reporter.record(Self.ws(ok: false), Self.mark)
        reporter.record(Self.http(method: "PROPFIND", slow: true), Self.mark)
        reporter.record(Self.http(method: "TRACE"), Self.mark)
        let queued = reporter.queued()
        XCTAssertEqual(queued.slow.count, 0)
        XCTAssertEqual(queued.routes.count, 0)
        XCTAssertEqual(world.liveTimers, [], "nothing queued, nothing scheduled")
    }

    // MARK: - Behavior 25

    func testOnlyTheCurrentSignedInSessionIsQueued() {
        let world = World()
        let reporter = reporter(world)
        reporter.record(Self.http(slow: true), ReportingSessionMark(epoch: 3, signedIn: false))
        reporter.record(Self.http(slow: true), ReportingSessionMark(epoch: 2, signedIn: true))
        XCTAssertEqual(reporter.queued().slow.count, 0)
        reporter.record(Self.http(slow: true), Self.mark)
        XCTAssertEqual(reporter.queued().slow.count, 1)
    }

    func testAUserChangeEmptiesTheQueueAndCancelsItsTimer() {
        let world = World()
        let reporter = reporter(world)
        reporter.record(Self.http(slow: true), Self.mark)
        XCTAssertEqual(world.liveTimers, [60_000])
        reporter.sessionChanged()
        XCTAssertEqual(reporter.queued().slow.count, 0)
        XCTAssertEqual(world.liveTimers, [])
    }

    func testAnEventUnderANewEpochDiscardsTheOldQueue() {
        let world = World()
        let reporter = reporter(world)
        reporter.record(Self.http("/a", slow: true), Self.mark)
        world.lock.withLock { world.credentials = RequestCredentials(token: "token-b", mark: ReportingSessionMark(epoch: 4, signedIn: true)) }
        reporter.record(Self.http("/b", slow: true), ReportingSessionMark(epoch: 4, signedIn: true))
        XCTAssertEqual(reporter.queued().slow.map(\.route), ["/b"])
    }

    func testATokenRefreshForTheSameUserKeepsTheQueueAndTimer() async {
        let world = World()
        let reporter = reporter(world)
        reporter.record(Self.http(slow: true), Self.mark)
        world.lock.withLock { world.credentials = RequestCredentials(token: "token-a2", mark: Self.mark) }
        reporter.record(Self.http("/two", slow: true), Self.mark)
        XCTAssertEqual(reporter.queued().slow.count, 2)
        XCTAssertEqual(world.liveTimers, [60_000])
        await reporter.flush(reason: .timer)
        XCTAssertEqual(world.posts.first?.token, "token-a2", "posted with the refreshed token")
    }

    // MARK: - Behavior 25b, E10

    func testAPostUnderAnotherEpochSendsNothingAndDiscardsTheBatch() async {
        let world = World()
        let reporter = reporter(world)
        reporter.record(Self.http(slow: true), Self.mark)
        // Signed out and back in as the same user: the epoch moved on by two.
        world.lock.withLock { world.credentials = RequestCredentials(token: "token-a", mark: ReportingSessionMark(epoch: 5, signedIn: true)) }
        await reporter.flush(reason: .timer)
        XCTAssertEqual(world.posts.count, 0)
        XCTAssertEqual(reporter.queued().slow.count, 0)
        world.lock.withLock { world.credentials = RequestCredentials(token: "token-a", mark: Self.mark) }
        await reporter.flush(reason: .timer)
        XCTAssertEqual(world.posts.count, 0, "the discarded batch is never posted")
    }

    func testAPostCarriesTheTokenOfTheSnapshotItChecked() async {
        let world = World()
        let reporter = reporter(world)
        reporter.record(Self.http(slow: true), Self.mark)
        world.lock.withLock { world.credentials = RequestCredentials(token: "token-current", mark: Self.mark) }
        await reporter.flush(reason: .timer)
        XCTAssertEqual(world.posts.map(\.token), ["token-current"])
    }

    // MARK: - Behavior 26

    func testTheQueueHoldsFiftySlowEntriesAndFiftyRoutes() {
        let world = World()
        let reporter = reporter(world)
        for index in 0..<60 { reporter.record(Self.http("/slow/\(index)", slow: true), Self.mark) }
        for index in 0..<60 { reporter.record(Self.http("/r\(index)"), Self.mark) }
        let queued = reporter.queued()
        XCTAssertEqual(queued.slow.count, 50)
        XCTAssertEqual(queued.slow.last?.route, "/slow/49", "later slow entries are dropped")
        XCTAssertEqual(queued.routes.count, 50)
        let other = queued.routes.last
        XCTAssertEqual(other?.route, "(other)")
        XCTAssertEqual(other?.transport, "http")
        XCTAssertEqual(other?.method, "GET")
        XCTAssertEqual(other?.buckets.first?.1, 11, "routes 49 to 59 fold into (other)")
    }

    // MARK: - Behaviors 27 and 28

    func testABodyHasExactlyTheVersionOneKeys() async throws {
        let world = World()
        let reporter = reporter(world, sampleRate: 1)
        reporter.record(Self.http(slow: true), Self.mark)
        reporter.record(Self.http("/x"), Self.mark)
        await reporter.flush(reason: .timer)
        let body = try XCTUnwrap(world.posts.first?.body)
        XCTAssertEqual(Set(body.keys), ["v", "histogramVersion", "sdk", "platform", "sampleRate", "slow", "histograms"])
        XCTAssertEqual(body["v"] as? Int, 1)
        XCTAssertEqual(body["histogramVersion"] as? Int, 1)
        XCTAssertEqual(body["sdk"] as? String, "swift")
        XCTAssertEqual(body["platform"] as? String, "ios")
        XCTAssertEqual(body["sampleRate"] as? Double, 1)

        let slowOnly = World()
        let second = self.reporter(slowOnly, platform: "linux")
        second.record(Self.http(slow: true), Self.mark)
        await second.flush(reason: .timer)
        XCTAssertEqual(Set(try XCTUnwrap(slowOnly.posts.first?.body).keys), ["v", "histogramVersion", "sdk", "sampleRate", "slow"],
                       "no platform the server does not list, and no empty histograms")
    }

    func testEveryServerPlatformIsSentAndOthersAreLeftOut() async {
        for platform in ["ios", "macos", "tvos", "watchos", "visionos"] {
            let world = World()
            let reporter = reporter(world, platform: platform)
            reporter.record(Self.http(slow: true), Self.mark)
            await reporter.flush(reason: .timer)
            XCTAssertEqual(world.posts.first?.body["platform"] as? String, platform)
        }
        for platform in ["linux", "kiosk", nil] as [String?] {
            let world = World()
            let reporter = reporter(world, platform: platform)
            reporter.record(Self.http(slow: true), Self.mark)
            await reporter.flush(reason: .timer)
            XCTAssertNil(world.posts.first?.body["platform"], platform ?? "nil")
        }
    }

    func testABodyStaysWithinTheRowAndByteLimitsAndTheRestGoNext() async throws {
        let world = World()
        let reporter = reporter(world)
        // 49 routes of 43 buckets each: 2,107 rows, far over 200.
        for index in 0..<49 {
            for bucket in perfHistogramLowerBounds { reporter.record(Self.http("/route/\(index)/\(String(repeating: "q", count: 30))", ms: bucket), Self.mark) }
            reporter.record(Self.http("/route/\(index)/\(String(repeating: "q", count: 30))", ms: 0.5), Self.mark)
        }
        var rowsSent = 0
        for _ in 0..<20 {
            world.lock.withLock { world.now += 120_000 }
            await reporter.flush(reason: .timer)
        }
        for post in world.posts {
            let histograms = post.body["histograms"] as? [[String: Any]] ?? []
            let rows = histograms.reduce(0) { $0 + (($1["buckets"] as? [[Int]])?.count ?? 0) } + ((post.body["slow"] as? [Any])?.count ?? 0)
            XCTAssertLessThanOrEqual(rows, 200)
            XCTAssertLessThanOrEqual(post.bytes, 32_768)
            XCTAssertLessThanOrEqual(histograms.count, 50)
            rowsSent += rows
        }
        XCTAssertGreaterThan(world.posts.count, 1, "the routes that did not fit went in later posts")
        XCTAssertEqual(rowsSent, 49 * 43, "every queued row was sent")
        XCTAssertEqual(reporter.queued().routes.count, 0)
    }

    // MARK: - Behavior 29

    func testTheFirstQueuedEventSchedulesOnePostSixtySecondsLater() async {
        let world = World()
        let reporter = reporter(world)
        reporter.record(Self.http(slow: true), Self.mark)
        reporter.record(Self.http("/b", slow: true), Self.mark)
        XCTAssertEqual(world.liveTimers, [60_000], "one timer for the queue")
        world.fireTimer()
        for _ in 0..<50 where world.posts.isEmpty { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(world.posts.count, 1)
        XCTAssertEqual((world.posts.first?.body["slow"] as? [Any])?.count, 2)
    }

    func testBackgroundAndDisconnectPost() async {
        for reason in [PerformanceReporter.FlushReason.background, .disconnect] {
            let world = World()
            let reporter = reporter(world)
            reporter.record(Self.http(slow: true), Self.mark)
            await reporter.flush(reason: reason)
            XCTAssertEqual(world.posts.count, 1, "\(reason)")
            XCTAssertEqual(world.liveTimers, [], "the post took the queue's timer")
        }
    }

    func testNothingIsPostedWhileEmptySignedOutOrOffline() async {
        let world = World()
        let reporter = reporter(world)
        await reporter.flush(reason: .timer)
        XCTAssertEqual(world.posts.count, 0, "empty queue")

        reporter.record(Self.http(slow: true), Self.mark)
        world.lock.withLock { world.networking = false }
        await reporter.flush(reason: .timer)
        XCTAssertEqual(world.posts.count, 0, "networking not allowed")
        XCTAssertEqual(reporter.queued().slow.count, 1, "kept")
        XCTAssertEqual(world.liveTimers, [60_000], "rescheduled")

        world.lock.withLock {
            world.networking = true
            world.credentials = RequestCredentials(token: nil, mark: ReportingSessionMark(epoch: 4, signedIn: false))
        }
        await reporter.flush(reason: .timer)
        XCTAssertEqual(world.posts.count, 0, "signed out")
    }

    // MARK: - Behavior 30

    func testA429Or503DelaysTheNextPostByRetryAfter() async {
        for (status, retryAfter, wait) in [(429, "120", 120_000.0), (503, nil, 60_000.0), (429, "soon", 60_000.0), (503, "5", 60_000.0)] as [(Int, String?, Double)] {
            let world = World()
            world.answers = [.success((status, retryAfter))]
            let reporter = reporter(world)
            reporter.record(Self.http(slow: true), Self.mark)
            await reporter.flush(reason: .timer)
            XCTAssertEqual(world.lines.count, 1, "one [perf] line for \(status) \(retryAfter ?? "nil")")
            XCTAssertTrue(world.lines.first?.hasPrefix("[perf]") ?? false)
            XCTAssertEqual(reporter.queued().slow.count, 0, "the batch is dropped, not re-queued")

            reporter.record(Self.http(slow: true), Self.mark)
            XCTAssertEqual(world.liveTimers, [wait], "\(status) \(retryAfter ?? "nil")")
            world.lock.withLock { world.now += wait - 1 }
            await reporter.flush(reason: .background)
            XCTAssertEqual(world.posts.count, 1, "no post inside the back-off")
            world.lock.withLock { world.now += 1 }
            await reporter.flush(reason: .background)
            XCTAssertEqual(world.posts.count, 2, "the post after the back-off")
        }
    }

    func testARefusalOrTransportErrorDropsTheBatchAndLogsOnce() async {
        let world = World()
        world.answers = [.success((400, nil)), .failure(URLError(.notConnectedToInternet))]
        let reporter = reporter(world)
        reporter.record(Self.http(slow: true), Self.mark)
        await reporter.flush(reason: .timer)
        reporter.record(Self.http(slow: true), Self.mark)
        await reporter.flush(reason: .timer)
        XCTAssertEqual(world.posts.count, 2)
        XCTAssertEqual(world.lines.count, 2)
        XCTAssertTrue(world.lines.allSatisfy { $0.hasPrefix("[perf]") })
        XCTAssertEqual(reporter.queued().slow.count, 0)
        world.lock.withLock { world.now += 1 }
        await reporter.flush(reason: .timer)
        XCTAssertEqual(world.posts.count, 2, "nothing re-queued")
    }

    // MARK: - Behavior 32, E8

    func testAfterDisposeNothingIsHeldOrPosted() async {
        let world = World()
        let reporter = reporter(world)
        reporter.record(Self.http(slow: true), Self.mark)
        reporter.dispose()
        XCTAssertEqual(reporter.queued().slow.count, 0)
        XCTAssertEqual(world.liveTimers, [])
        reporter.record(Self.http(slow: true), Self.mark)
        await reporter.flush(reason: .disconnect)
        await reporter.flush(reason: .timer)
        XCTAssertEqual(world.posts.count, 0)
        XCTAssertEqual(reporter.queued().slow.count, 0)
    }

    func testABoundedFlushReturnsWhileAPostHangs() async {
        let world = World()
        world.postGate = { try? await Task.sleep(nanoseconds: 10_000_000_000) }
        let reporter = reporter(world)
        reporter.record(Self.http(slow: true), Self.mark)
        let started = ContinuousClock.now
        await reporter.flush(reason: .disconnect, within: 0.3)
        reporter.dispose()
        XCTAssertLessThan(RequestTimingHttpHermeticTests.ms(ContinuousClock.now - started), 2_000)
        reporter.record(Self.http(slow: true), Self.mark)
        await reporter.flush(reason: .disconnect)
        XCTAssertLessThanOrEqual(world.posts.count, 1, "nothing is posted after dispose")
    }

    // MARK: - E9

    func testOnDisconnectRoutesThatDoNotFitAreDroppedWithOneLine() async throws {
        let world = World()
        let reporter = reporter(world)
        for index in 0..<10 {
            for bucket in perfHistogramLowerBounds { reporter.record(Self.http("/route/\(index)", ms: bucket), Self.mark) }
        }
        await reporter.flush(reason: .disconnect)
        XCTAssertEqual(world.posts.count, 1)
        XCTAssertEqual(reporter.queued().routes.count, 0)
        let line = try XCTUnwrap(world.lines.first { $0.contains("dropped") })
        XCTAssertTrue(line.hasPrefix("[perf] dropped 6 "), line)
        XCTAssertEqual(world.lines.count, 1)
    }
}

import XCTest
@testable import JsBaoClient

/// #7028 behaviors 21, 25a and 31, edge cases E7 and E10 — the reporter as
/// the client wires it, over real `URLSession` transport against a loopback
/// API server that records every request it receives.
final class PerformanceReportingClientHermeticTests: XCTestCase {

    private static let appId = "perf-client-app"
    private var api: LoopbackAPIServer?
    private var clients: [JsBaoClient] = []

    override func tearDown() async throws {
        for client in clients { await client.destroy() }
        clients = []
        api?.stop()
        api = nil
    }

    private func serve(_ answer: @escaping @Sendable (LoopbackAPIServer.Request) -> (LoopbackAPIServer.Response, delayMs: Int)) throws -> String {
        let api = try LoopbackAPIServer(deferredResponder: { request, respond in
            let (response, delayMs) = answer(request)
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(delayMs)) { respond(response) }
        })
        self.api = api
        return try api.start()
    }

    private static func me(_ request: LoopbackAPIServer.Request) -> LoopbackAPIServer.Response {
        .json(#"{"userId":"user-perf","email":"perf@example.com"}"#)
    }

    private func client(_ base: String, reporting: PerformanceReporting, userId: String = "user-perf") -> JsBaoClient {
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: base, wsUrl: "ws://127.0.0.1:9", appId: Self.appId, token: makeTestJwt(userId: userId),
            offline: false, logLevel: .none, storageConfig: .memory, autoNetwork: false, performanceReporting: reporting
        ))
        clients.append(client)
        return client
    }

    private var timingPosts: [LoopbackAPIServer.Request] {
        (api?.requests ?? []).filter { $0.apiPathOnly == "/analytics/client-timings" }
    }

    private static let network = FetchCachedOptions(waitForLoad: .network)

    // MARK: - Behavior 21

    func testWithDefaultOptionsNothingIsEverSentToClientTimings() async throws {
        let counter = TimingCounter()
        let base = try serve { request in
            // The second /me is slow: 600 ms before any answer.
            let delay = request.apiPathOnly == "/me" && counter.next() == 2 ? 600 : 0
            return (Self.me(request), delay)
        }
        let client = client(base, reporting: .off)
        XCTAssertNil(client.performanceReporter, "no reporter is built with reporting off")
        let log = TimingLog()
        let subscription = client.eventEmitter.subscribe(RequestTimingEvent.self) { log.append($0, ReportingSessionMark(epoch: 0, signedIn: true)) }
        _ = try await client.me.get(options: Self.network)
        _ = try await client.me.get(options: Self.network)
        await client.performanceReporterEnteredBackground()
        await client.disconnect()
        await client.destroy()
        subscription.cancel()

        let me = log.events.filter { $0.path == "/me" }
        XCTAssertEqual(me.count, 2, "both calls are timed and emitted")
        XCTAssertEqual(me.map(\.slow), [false, true], "the second is over the 500 ms default")
        XCTAssertEqual(timingPosts.count, 0, "no request to analytics/client-timings: \(api?.paths ?? [])")
    }

    // MARK: - Behavior 31

    func testTheReportersOwnPostIsUntimedAndNeverRefreshes() async throws {
        let base = try serve { request in
            switch request.apiPathOnly {
            case "/analytics/client-timings": return (.status(401, "expired"), 0)
            case "/me": return (Self.me(request), 0)
            default: return (.json("{}"), 0)
            }
        }
        let client = client(base, reporting: .on(slowThresholdMs: 0.001, sampleRate: 1))
        XCTAssertNotNil(client.performanceReporter)
        let log = TimingLog()
        let subscription = client.eventEmitter.subscribe(RequestTimingEvent.self) { log.append($0, ReportingSessionMark(epoch: 0, signedIn: true)) }
        _ = try await client.me.get(options: Self.network)
        await client.disconnect()
        subscription.cancel()

        XCTAssertEqual(timingPosts.count, 1, "one post, not retried after its 401: \(api?.paths ?? [])")
        let post = try XCTUnwrap(timingPosts.first)
        XCTAssertEqual(post.method, "POST")
        XCTAssertEqual(post.header("Authorization"), "Bearer \(try XCTUnwrap(client.authController.getToken()))")
        XCTAssertEqual(post.header("Content-Type"), "application/json")
        XCTAssertEqual(post.header("X-Global-Admin-App-Id"), "global-admin-app")
        let body = try XCTUnwrap(post.jsonBody)
        XCTAssertEqual(body["sdk"] as? String, "swift")
        XCTAssertEqual((body["slow"] as? [[String: Any]])?.first?["route"] as? String, "/me")
        XCTAssertNil(body["userId"])
        XCTAssertNil(body["psnId"])
        XCTAssertNil(body["appId"])
        XCTAssertFalse(String(data: post.body ?? Data(), encoding: .utf8)?.contains("user-perf") ?? true, "no user id in the body")
        XCTAssertFalse((api?.paths ?? []).contains { $0.hasPrefix("/auth/refresh") }, "no token refresh")
        XCTAssertEqual(log.events.filter { $0.path == "/analytics/client-timings" }.count, 0, "the post emits no requestTiming")
    }

    // MARK: - E10

    func testSigningOutAndBackInAsTheSameUserStartsANewSession() async throws {
        let base = try serve { request in (request.apiPathOnly == "/me" ? Self.me(request) : .json("{}"), 0) }
        let client = client(base, reporting: .on(slowThresholdMs: 0.001, sampleRate: 1))
        let before = client.authController.identity().epoch
        _ = try await client.me.get(options: Self.network)
        XCTAssertEqual(client.performanceReporter?.queued().slow.count, 1)
        client.updateToken(nil)
        client.updateToken(makeTestJwt(userId: "user-perf"))
        XCTAssertEqual(client.authController.identity().epoch, before + 2, "out and back in advances the epoch twice")
        await client.disconnect()
        XCTAssertEqual(timingPosts.count, 0, "calls from before the sign-out are not posted after it")
        XCTAssertEqual(client.performanceReporter?.queued().slow.count, 0)
    }

    // MARK: - Behavior 25a

    func testAUserChangeBetweenTheCredentialReadAndTheSendIsNeverQueued() async throws {
        let server = try LoopbackPacedHTTPServer(script: { _ in LoopbackPacedHTTPServer.answer() })
        let base = try server.start()
        defer { server.stop() }
        let userA = RequestCredentials(token: "token-a", mark: ReportingSessionMark(epoch: 10, signedIn: true))
        let userB = RequestCredentials(token: "token-b", mark: ReportingSessionMark(epoch: 11, signedIn: true))
        // The request reads A's snapshot; by the time anything else asks, B is signed in.
        let identity = TimingCounter()
        let current: @Sendable () -> RequestCredentials = { identity.next() == 1 ? userA : userB }
        let reporter = PerformanceReporter(
            settings: PerformanceReportingSettings(enabled: true, slowThresholdMs: 0.001, sampleRate: 1),
            platform: "macos",
            currentCredentials: current,
            networkingAllowed: { true },
            post: { _, _ in (202, nil) },
            log: { _ in }
        )
        let log = TimingLog()
        let timer = RequestTimer(apiUrl: base, appId: Self.appId, slowThresholdMs: 0.001) { event, mark in
            log.append(event, mark)
            reporter.record(event, mark)
        }
        let http = HttpClient(config: HttpClientConfig(
            apiUrl: base, appId: Self.appId, getToken: { "unused" }, getConnectionId: { nil },
            getGlobalAdminAppId: { "global-admin-app" }, logger: Logger(level: .error), refreshAccessToken: { .success },
            requestTimer: timer, credentials: current
        ))
        _ = try await http.executeRaw(method: "GET", path: "/me", body: nil, options: nil)
        XCTAssertEqual(server.requests.first?.header("Authorization"), "Bearer token-a", "the request carries A's token")
        XCTAssertEqual(log.marks, [userA.mark], "the event carries A's mark")
        XCTAssertEqual(reporter.queued().slow.count, 0, "and is not queued under B")
        reporter.dispose()
    }

    // MARK: - CSO-7028-001: an Authorization the snapshot does not vouch for

    func testACallCarryingAnotherTokenThanItsSnapshotIsEmittedButNeverQueued() async throws {
        let server = try LoopbackPacedHTTPServer(script: { _ in LoopbackPacedHTTPServer.answer() })
        let base = try server.start()
        defer { server.stop() }
        // B is signed in; an upload still carries A's pinned token.
        let userB = RequestCredentials(token: "token-b", mark: ReportingSessionMark(epoch: 11, signedIn: true))
        let reporter = PerformanceReporter(
            settings: PerformanceReportingSettings(enabled: true, slowThresholdMs: 0.001, sampleRate: 1),
            platform: "macos",
            currentCredentials: { userB },
            networkingAllowed: { true },
            post: { _, _ in (202, nil) },
            log: { _ in }
        )
        let log = TimingLog()
        let timer = RequestTimer(apiUrl: base, appId: Self.appId, slowThresholdMs: 0.001) { event, mark in
            log.append(event, mark)
            reporter.record(event, mark)
        }
        let http = HttpClient(config: HttpClientConfig(
            apiUrl: base, appId: Self.appId, getToken: { "unused" }, getConnectionId: { nil },
            getGlobalAdminAppId: { "global-admin-app" }, logger: Logger(level: .error), refreshAccessToken: { .success },
            requestTimer: timer, credentials: { userB }
        ))
        let pinned = RequestOptions(customHeaders: ["Authorization": "Bearer token-a"])
        _ = try await http.executeRaw(method: "PUT", path: "/documents/d1/blobs/b1", body: Data([1]), options: pinned)
        XCTAssertEqual(server.requests.first?.header("Authorization"), "Bearer token-a", "the request carries A's pinned token")
        XCTAssertEqual(log.events.count, 1, "the call is still timed and emitted")
        XCTAssertEqual(log.marks, [userB.mark.unreportable])
        XCTAssertEqual(reporter.queued().slow.count, 0, "and is never queued under B")

        // An override that is the snapshot's own token keeps its session.
        let own = RequestOptions(customHeaders: ["authorization": "Bearer token-b"])
        _ = try await http.executeRaw(method: "PUT", path: "/documents/d1/blobs/b2", body: Data([1]), options: own)
        XCTAssertEqual(log.marks.last, userB.mark)
        XCTAssertEqual(reporter.queued().slow.count, 1)
        reporter.dispose()
    }

    // MARK: - E7

    func testConcurrentCallsSumToTheirHistogramCounts() async throws {
        let server = try LoopbackPacedHTTPServer(script: { _ in LoopbackPacedHTTPServer.answer() })
        let base = try server.start()
        defer { server.stop() }
        let signedIn = RequestCredentials(token: "token-a", mark: ReportingSessionMark(epoch: 1, signedIn: true))
        let reporter = PerformanceReporter(
            settings: PerformanceReportingSettings(enabled: true, slowThresholdMs: 600_000, sampleRate: 1),
            platform: "macos",
            currentCredentials: { signedIn },
            networkingAllowed: { true },
            post: { _, _ in (202, nil) },
            log: { _ in }
        )
        let log = TimingLog()
        let timer = RequestTimer(apiUrl: base, appId: Self.appId, slowThresholdMs: 600_000) { event, mark in
            log.append(event, mark)
            reporter.record(event, mark)
        }
        let http = HttpClient(config: HttpClientConfig(
            apiUrl: base, appId: Self.appId, getToken: { "token-a" }, getConnectionId: { nil },
            getGlobalAdminAppId: { "global-admin-app" }, logger: Logger(level: .error), refreshAccessToken: { .success },
            requestTimer: timer, credentials: { signedIn }
        ))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<200 {
                group.addTask { _ = try await http.executeRaw(method: "GET", path: "/items/\(index)", body: nil, options: nil) }
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(log.events.count, 200)
        let counted = reporter.queued().routes.flatMap(\.buckets).reduce(0) { $0 + $1.1 }
        XCTAssertEqual(counted, 200, "every non-slow call is counted at sampleRate 1")
        reporter.dispose()
    }

    // MARK: - The option travels with a resolved backend

    func testAResolvedBackendKeepsTheOption() {
        let options = JsBaoClientOptions(apiUrl: "https://a.example", wsUrl: "wss://a.example", appId: "a", performanceReporting: .on(sampleRate: 0.1))
        let backend = ResolvedBackend(appId: "b", apiUrl: "https://b.example", wsUrl: "wss://b.example", overridden: true, source: .fresh)
        XCTAssertEqual(backend.applied(to: options).performanceReporting, .on(sampleRate: 0.1))
    }
}

/// A thread-safe counter: `next()` answers 1, 2, 3, …
final class TimingCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
}

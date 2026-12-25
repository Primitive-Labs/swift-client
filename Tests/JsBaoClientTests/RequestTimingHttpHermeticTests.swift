import XCTest
@testable import JsBaoClient

/// #7028 behaviors 9 to 12, 14 and 16, edge cases E1, E2 and E5 to E7 — the
/// Swift client times each app-API call from sending until the response is
/// handed to it, reads `Server-Timing` and `CF-Ray`, and emits one
/// `requestTiming` event per attempt; every other request passes untimed.
///
/// The calls run over real `URLSession` transport against a loopback server
/// (`LoopbackPacedHTTPServer`) that writes its answer in timed pieces, which
/// no live route can do.
///
/// Apple's network stack hands a response to the app only once the head and
/// the first bytes of the body have arrived (or the whole answer, for an empty
/// body): neither the async API nor a task or session delegate sees the head
/// any earlier. So "the body arrives late" is a head sent with the body's
/// first byte and the rest of the body held back, which is how a real server's
/// first packet looks.
final class RequestTimingHttpHermeticTests: XCTestCase {

    private static let appId = "timing-app"
    private static let signedIn = ReportingSessionMark(epoch: 7, signedIn: true)

    private var server: LoopbackPacedHTTPServer?

    override func tearDown() async throws {
        server?.stop()
        server = nil
    }

    private func start(_ script: @escaping @Sendable (LoopbackPacedHTTPServer.Request) -> [LoopbackPacedHTTPServer.Piece]) throws -> String {
        let server = try LoopbackPacedHTTPServer(script: script)
        self.server = server
        return try server.start()
    }

    private func timer(_ base: String, slowThresholdMs: Double = 500, appId: String = appId, log: TimingLog) -> RequestTimer {
        RequestTimer(apiUrl: base, appId: appId, slowThresholdMs: slowThresholdMs) { event, mark in
            log.append(event, mark)
        }
    }

    private func http(_ base: String, timer: RequestTimer, token: String = "token-a") -> HttpClient {
        HttpClient(config: HttpClientConfig(
            apiUrl: base,
            appId: Self.appId,
            getToken: { token },
            getConnectionId: { nil },
            getGlobalAdminAppId: { "global-admin-app" },
            logger: Logger(level: .error),
            refreshAccessToken: { .success },
            requestTimer: timer,
            credentials: { RequestCredentials(token: token, mark: Self.signedIn) }
        ))
    }

    // MARK: - Behavior 9

    func testAnAppApiCallEmitsOneEventWithItsRouteAndStatus() async throws {
        let base = try start { _ in LoopbackPacedHTTPServer.answer(body: #"{"id":"u1"}"#) }
        let log = TimingLog()
        let response = try await http(base, timer: timer(base, log: log))
            .executeRaw(method: "GET", path: "/me?x=1", body: nil, options: nil)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(String(data: response.body, encoding: .utf8), #"{"id":"u1"}"#, "the body is returned whole")
        let events = log.events
        XCTAssertEqual(events.count, 1)
        let event = try XCTUnwrap(events.first)
        XCTAssertEqual(event.transport, .http)
        XCTAssertEqual(event.method, "GET")
        XCTAssertEqual(event.path, "/me")
        XCTAssertEqual(event.route, "/me")
        XCTAssertEqual(event.status, 200)
        XCTAssertTrue(event.ok)
        XCTAssertGreaterThanOrEqual(event.durationMs, 0)
        XCTAssertFalse(event.slow)
        XCTAssertEqual(log.marks, [Self.signedIn], "the event carries the mark read with the request's token")
    }

    func testANon2xxAnswerIsNotOk() async throws {
        let base = try start { _ in LoopbackPacedHTTPServer.answer(status: 404, body: #"{"error":"no"}"#) }
        let log = TimingLog()
        _ = try await http(base, timer: timer(base, log: log)).executeRaw(method: "DELETE", path: "/documents/01JX7027C11ENT000000000000", body: nil, options: nil)
        let event = try XCTUnwrap(log.events.first)
        XCTAssertEqual(event.status, 404)
        XCTAssertFalse(event.ok)
        XCTAssertEqual(event.method, "DELETE")
        XCTAssertEqual(event.route, "/documents/:id")
    }

    // MARK: - Behavior 10, E5

    func testServerTimingAndCfRayAreRead() async throws {
        let base = try start { request in
            if request.path.hasSuffix("/bare") { return LoopbackPacedHTTPServer.answer() }
            if request.path.hasSuffix("/over") {
                return LoopbackPacedHTTPServer.answer(headers: ["Server-Timing": "total;dur=99999"])
            }
            return LoopbackPacedHTTPServer.answer(headers: [
                "Server-Timing": "db;dur=12, total;dur=40",
                "CF-Ray": "a6827188fda82c39-SJC",
            ])
        }
        let log = TimingLog()
        let client = http(base, timer: timer(base, log: log))
        _ = try await client.executeRaw(method: "GET", path: "/me", body: nil, options: nil)
        _ = try await client.executeRaw(method: "GET", path: "/bare", body: nil, options: nil)
        _ = try await client.executeRaw(method: "GET", path: "/over", body: nil, options: nil)
        let events = log.events
        XCTAssertEqual(events.count, 3)
        XCTAssertEqual(events[0].serverMs, 40)
        XCTAssertEqual(events[0].serverTiming, ["db": 12, "total": 40])
        XCTAssertEqual(events[0].requestId, "a6827188fda82c39")
        XCTAssertEqual(try XCTUnwrap(events[0].networkMs), max(0, events[0].durationMs - 40), accuracy: 1e-9)
        XCTAssertNil(events[1].serverMs)
        XCTAssertNil(events[1].networkMs)
        XCTAssertNil(events[1].serverTiming)
        XCTAssertNil(events[1].requestId)
        XCTAssertEqual(events[2].serverMs, 99999)
        XCTAssertEqual(events[2].networkMs, 0, "a server share over the duration floors the network share at 0")
    }

    // MARK: - Behavior 11 and 11a

    func testTheDurationOfADataCallEndsBeforeALateBody() async throws {
        let body = String(repeating: "b", count: 64)
        let base = try start { _ in
            [
                .init(LoopbackPacedHTTPServer.head(status: 200, bodyLength: body.utf8.count) + "b"),
                .init(afterMs: 400, String(body.dropFirst())),
            ]
        }
        let log = TimingLog()
        let started = ContinuousClock.now
        let response = try await http(base, timer: timer(base, log: log)).executeRaw(method: "GET", path: "/slow-body", body: nil, options: nil)
        let elapsed = Self.ms(ContinuousClock.now - started)
        XCTAssertEqual(response.body.count, body.utf8.count, "the whole body is returned")
        XCTAssertGreaterThanOrEqual(elapsed, 400, "the call itself waits for the body")
        let event = try XCTUnwrap(log.events.first)
        XCTAssertLessThan(event.durationMs, 300, "the duration ends when the response is handed over, not at the body's end")
    }

    func testTheDurationOfABytesCallEndsBeforeALateBody() async throws {
        let body = String(repeating: "b", count: 64)
        let base = try start { _ in
            [
                .init(LoopbackPacedHTTPServer.head(status: 200, bodyLength: body.utf8.count) + "b"),
                .init(afterMs: 400, String(body.dropFirst())),
            ]
        }
        let log = TimingLog()
        let timer = timer(base, log: log)
        let request = URLRequest(url: URL(string: "\(base)/app/\(Self.appId)/api/blobs/b1/download")!)
        let started = ContinuousClock.now
        let (bytes, _) = try await NetworkSession.bytes(for: request, timing: RequestTiming(timer: timer, mark: Self.signedIn))
        var count = 0
        for try await _ in bytes { count += 1 }
        XCTAssertEqual(count, body.utf8.count)
        XCTAssertGreaterThanOrEqual(Self.ms(ContinuousClock.now - started), 400)
        let event = try XCTUnwrap(log.events.first)
        XCTAssertEqual(event.path, "/blobs/b1/download")
        XCTAssertLessThan(event.durationMs, 300)
    }

    func testTheDurationRunsUntilLateHeadersFinish() async throws {
        let base = try start { _ in
            [
                .init("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"),
                .init(afterMs: 400, "Content-Length: 2\r\nConnection: close\r\n\r\n{}"),
            ]
        }
        let log = TimingLog()
        _ = try await http(base, timer: timer(base, log: log)).executeRaw(method: "GET", path: "/slow-head", body: nil, options: nil)
        let event = try XCTUnwrap(log.events.first)
        XCTAssertGreaterThanOrEqual(event.durationMs, 350)
    }

    // MARK: - Behavior 12

    func testARequestThatFailsBeforeAnAnswerEmitsNoStatusAndThrowsTheSameError() async throws {
        let closed = try LoopbackPacedHTTPServer(script: { _ in [] })
        let base = try closed.start()
        closed.stop()
        let log = TimingLog()
        let url = URL(string: "\(base)/app/\(Self.appId)/api/me")!

        var untimed: Error?
        do { _ = try await NetworkSession.data(for: URLRequest(url: url)) } catch { untimed = error }
        var timed: Error?
        do {
            _ = try await NetworkSession.data(for: URLRequest(url: url), timing: RequestTiming(timer: timer(base, log: log), mark: Self.signedIn))
        } catch { timed = error }

        let untimedError = try XCTUnwrap(untimed as? JsBaoNetworkError, "\(String(describing: untimed))")
        let timedError = try XCTUnwrap(timed as? JsBaoNetworkError, "\(String(describing: timed))")
        XCTAssertEqual(timedError.urlErrorCode, untimedError.urlErrorCode)
        let event = try XCTUnwrap(log.events.first)
        XCTAssertEqual(log.events.count, 1)
        XCTAssertNil(event.status)
        XCTAssertFalse(event.ok)
        XCTAssertNil(event.serverMs)
        XCTAssertNil(event.networkMs)
        XCTAssertNil(event.serverTiming)
        XCTAssertNil(event.requestId)
    }

    // MARK: - Behavior 14

    func testOnlyUrlsUnderTheAppApiAreTimed() {
        let timer = RequestTimer(apiUrl: "https://api.example", appId: Self.appId, slowThresholdMs: 500) { _, _ in }
        func probe(_ url: String) -> RequestTimingProbe? {
            timer.probe(for: URLRequest(url: URL(string: url)!), mark: Self.signedIn)
        }
        XCTAssertNil(probe("https://bucket.example/app/\(Self.appId)/api/me"), "another origin")
        XCTAssertNil(probe("http://api.example/app/\(Self.appId)/api/me"), "another scheme")
        XCTAssertNil(probe("https://api.example:8443/app/\(Self.appId)/api/me"), "another port")
        XCTAssertNil(probe("https://api.example/doc-artifact/abc"), "outside the app API")
        XCTAssertNil(probe("https://api.example/app/\(Self.appId)/apix/me"), "a prefix that is not a path segment")
        XCTAssertNil(probe("https://api.example/app/\(Self.appId)/api"), "the prefix itself")
        XCTAssertNil(probe("https://api.example/app/other-app/api/me"), "another app's id")
        let timed = probe("https://api.example/app/\(Self.appId)/api/documents/abc?limit=5")
        XCTAssertNotNil(timed)
        XCTAssertEqual(timed?.path, "/documents/abc")
        XCTAssertEqual(timed?.mark, Self.signedIn)

        let trailing = RequestTimer(apiUrl: "https://api.example/", appId: Self.appId, slowThresholdMs: 500) { _, _ in }
        XCTAssertNotNil(trailing.probe(for: URLRequest(url: URL(string: "https://api.example/app/\(Self.appId)/api/me")!), mark: Self.signedIn))
    }

    func testAnUntimedRequestEmitsNothing() async throws {
        let base = try start { _ in LoopbackPacedHTTPServer.answer() }
        let log = TimingLog()
        let timer = timer(base, log: log)
        _ = try await NetworkSession.data(for: URLRequest(url: URL(string: "\(base)/signed/upload")!), timing: RequestTiming(timer: timer, mark: Self.signedIn))
        _ = try await NetworkSession.data(for: URLRequest(url: URL(string: "\(base)/app/\(Self.appId)/api/me")!))
        XCTAssertEqual(log.events.count, 0)
        XCTAssertEqual(server?.requests.count, 2)
    }

    func testAPercentEscapedPathIsTimedAsSent() async throws {
        let base = try start { _ in LoopbackPacedHTTPServer.answer() }
        let log = TimingLog()
        _ = try await NetworkSession.data(
            for: URLRequest(url: URL(string: "\(base)/app/\(Self.appId)/api/files/a%20b")!),
            timing: RequestTiming(timer: timer(base, log: log), mark: Self.signedIn)
        )
        XCTAssertEqual(log.events.first?.path, "/files/a%20b")
        XCTAssertEqual(log.events.first?.route, "/files/:id")
    }

    // MARK: - Behavior 16

    func testSlowFollowsTheThreshold() async throws {
        let base = try start { request in
            request.path.hasSuffix("/late")
                ? [.init(afterMs: 600, LoopbackPacedHTTPServer.head(status: 200, bodyLength: 2) + "{}")]
                : LoopbackPacedHTTPServer.answer()
        }
        let low = TimingLog()
        _ = try await http(base, timer: timer(base, slowThresholdMs: 0.001, log: low)).executeRaw(method: "GET", path: "/me", body: nil, options: nil)
        XCTAssertEqual(low.events.first?.slow, true)

        let defaults = TimingLog()
        let client = http(base, timer: timer(base, log: defaults))
        _ = try await client.executeRaw(method: "GET", path: "/late", body: nil, options: nil)
        let late = try XCTUnwrap(defaults.events.first)
        XCTAssertGreaterThan(late.durationMs, 500)
        XCTAssertTrue(late.slow, "over the 500 ms default, with reporting off")
    }

    // MARK: - E1

    func testARedirectEmitsOneEventEndingAtTheFinalResponse() async throws {
        let base = try start { request in
            if request.path.hasSuffix("/old") {
                return [.init(LoopbackPacedHTTPServer.head(status: 302, headers: ["Location": "/app/\(Self.appId)/api/new"], bodyLength: 0))]
            }
            return [.init(afterMs: 300, LoopbackPacedHTTPServer.head(status: 200, bodyLength: 2) + "{}")]
        }
        let log = TimingLog()
        let response = try await http(base, timer: timer(base, log: log)).executeRaw(method: "GET", path: "/old", body: nil, options: nil)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(server?.requests.count, 2, "the redirect was followed")
        XCTAssertEqual(log.events.count, 1)
        let event = try XCTUnwrap(log.events.first)
        XCTAssertEqual(event.status, 200)
        XCTAssertEqual(event.path, "/old", "the path the call was made for")
        XCTAssertGreaterThanOrEqual(event.durationMs, 280)
    }

    // MARK: - E2

    func testAProbeFinishedDirectlyEmitsOnceWithTheTimeUntilTheFinish() async throws {
        let log = TimingLog()
        let timer = RequestTimer(apiUrl: "https://api.example", appId: Self.appId, slowThresholdMs: 500) { event, mark in
            log.append(event, mark)
        }
        let url = URL(string: "https://api.example/app/\(Self.appId)/api/me")!
        let probe = try XCTUnwrap(timer.probe(for: URLRequest(url: url), mark: Self.signedIn))
        try await Task.sleep(nanoseconds: 50_000_000)
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        probe.finish(response: response)
        probe.finish(response: response)
        probe.finish(error: URLError(.cancelled))
        XCTAssertEqual(log.events.count, 1)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(log.events.first).durationMs, 45)
        XCTAssertEqual(log.events.first?.status, 200)
    }

    // MARK: - E6

    func testACancelledCallEmitsNoStatus() async throws {
        let base = try start { _ in [.init(afterMs: 3_000, LoopbackPacedHTTPServer.head(status: 200, bodyLength: 2) + "{}")] }
        let log = TimingLog()
        let client = http(base, timer: timer(base, log: log))
        let call = Task { try await client.executeRaw(method: "GET", path: "/me", body: nil, options: nil) }
        try await Task.sleep(nanoseconds: 200_000_000)
        call.cancel()
        do {
            _ = try await call.value
            XCTFail("a cancelled call throws")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(log.events.count, 1)
        XCTAssertNil(log.events.first?.status)
        XCTAssertEqual(log.events.first?.ok, false)
    }

    // MARK: - E7

    func testConcurrentCallsEachEmitOneEvent() async throws {
        let base = try start { _ in LoopbackPacedHTTPServer.answer() }
        let log = TimingLog()
        let client = http(base, timer: timer(base, log: log))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<200 {
                group.addTask { _ = try await client.executeRaw(method: "GET", path: "/items/\(index)", body: nil, options: nil) }
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(log.events.count, 200)
        XCTAssertEqual(Set(log.events.map(\.path)).count, 200)
        XCTAssertEqual(Set(log.events.map(\.route)), ["/items/:id"])
    }

    // MARK: - Client wiring

    func testTheClientEmitsTheEventToItsSubscribers() async throws {
        let api = try LoopbackAPIServer(responder: { request in
            request.apiPathOnly == "/me" ? .json(#"{"userId":"user-timing","email":"t@example.com"}"#) : .json("{}")
        })
        let base = try api.start()
        defer { api.stop() }
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: base, wsUrl: "ws://127.0.0.1:9", appId: Self.appId, token: makeTestJwt(userId: "user-timing"),
            offline: false, logLevel: .none, storageConfig: .memory, autoNetwork: false
        ))
        let log = TimingLog()
        let subscription = client.eventEmitter.subscribe(RequestTimingEvent.self) { event in
            log.append(event, Self.signedIn)
        }
        _ = try? await client.me.get()
        let events = log.events.filter { $0.path == "/me" }
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.status, 200)
        subscription.cancel()
        await client.destroy()
    }

    // MARK: - Helpers

    static func ms(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }
}

/// Every event a timer handed over, in order.
final class TimingLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _entries: [(RequestTimingEvent, ReportingSessionMark)] = []

    func append(_ event: RequestTimingEvent, _ mark: ReportingSessionMark) {
        lock.withLock { _entries.append((event, mark)) }
    }

    var events: [RequestTimingEvent] { lock.withLock { _entries.map(\.0) } }
    var marks: [ReportingSessionMark] { lock.withLock { _entries.map(\.1) } }
}

import XCTest
@testable import JsBaoClient

/// #7028 behaviors 13, 33, 34 and 35 — a Swift client against the local test
/// service times its requests, and with `performanceReporting` on its post
/// to `POST analytics/client-timings` is stored as `client` rows, read back
/// through the local capture `GET /test/perf-records/{appId}`.
final class RequestTimingLiveTests: XCTestCase {
    var ctx: TestContext!
    var testApp: TestApp!
    private var clients: [JsBaoClient] = []
    private var subscriptions: [EventSubscription] = []

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        testApp = try await ctx.createTestApp(name: "swift-timing-7028")
    }

    override func tearDown() async throws {
        for subscription in subscriptions { subscription.cancel() }
        subscriptions = []
        for client in clients { await client.destroy() }
        clients = []
        await ctx.cleanup()
    }

    private func client(token: String, reporting: PerformanceReporting = .off) -> (JsBaoClient, TimingLog) {
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: TestConfig.httpUrl,
            wsUrl: TestConfig.wsUrl,
            appId: testApp.appId,
            token: token,
            offline: false,
            globalAdminAppId: TestConfig.globalAdminAppId,
            wsHeaders: ["X-Global-Admin-App-Id": TestConfig.globalAdminAppId],
            logLevel: .warn,
            storageConfig: .memory,
            autoNetwork: false,
            performanceReporting: reporting
        ), connectivityMonitor: nil)
        clients.append(client)
        let log = TimingLog()
        subscriptions.append(client.eventEmitter.subscribe(RequestTimingEvent.self) { event in
            log.append(event, ReportingSessionMark(epoch: 0, signedIn: true))
        })
        return (client, log)
    }

    private static func claims(_ jwt: String) -> [String: Any] {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return [:] }
        var base64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return json
    }

    /// The `client` rows the local capture holds for the app since `since` (epoch ms).
    private func clientRows(since: Int) async throws -> [[String: Any]] {
        let url = URL(string: "\(TestConfig.httpUrl)/test/perf-records/\(testApp.appId)?since=\(since)")!
        var request = URLRequest(url: url)
        request.setValue(TestConfig.testAdminToken, forHTTPHeaderField: "X-Test-Auth")
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, String(data: data, encoding: .utf8) ?? "")
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return ((json?["points"] as? [[String: Any]]) ?? []).filter { ($0["kind"] as? String) == "client" }
    }

    private func waitForRow(since: Int, _ match: ([String: Any]) -> Bool) async throws -> [String: Any]? {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if let row = try await clientRows(since: since).first(where: { match(($0["fields"] as? [String: Any]) ?? [:]) }) {
                return row
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        return nil
    }

    private static var nowMs: Int { Int(Date().timeIntervalSince1970 * 1000) }
    private static let network = FetchCachedOptions(waitForLoad: .network)

    // MARK: - Behavior 13

    func testA401ThatRefreshesEmitsOneEventPerAttempt() async throws {
        let refreshToken = try await ctx.mintRefreshToken(appId: testApp.appId, userId: testApp.ownerUserId)
        let cookiePath = "/app/\(testApp.appId)/api/"
        let refreshUrl = URL(string: "\(TestConfig.httpUrl)\(cookiePath)auth/refresh")!
        let cookies = HTTPCookie.cookies(
            withResponseHeaderFields: ["Set-Cookie": "rt-\(testApp.appId)=\(refreshToken); Path=\(cookiePath); Max-Age=604800; HttpOnly; SameSite=None"],
            for: refreshUrl
        )
        XCTAssertEqual(cookies.count, 1)
        for cookie in cookies { HTTPCookieStorage.shared.setCookie(cookie) }
        defer { for cookie in cookies { HTTPCookieStorage.shared.deleteCookie(cookie) } }

        // The owner's own token with its signature broken: unexpired, so no
        // refresh runs before the call, and refused by the server.
        let broken = String(testApp.ownerJWT.dropLast(4)) + (testApp.ownerJWT.hasSuffix("AAAA") ? "BBBB" : "AAAA")
        let (client, log) = client(token: broken)
        let me = try await client.requestJSON(method: .get, path: "/me")
        XCTAssertEqual(me?.objectValue?["userId"]?.stringValue, testApp.ownerUserId)
        let attempts = log.events.filter { $0.path == "/me" }
        XCTAssertEqual(attempts.map(\.status), [401, 200], "one event per attempt, in order")
        XCTAssertEqual(attempts.map(\.ok), [false, true])
        XCTAssertTrue(log.events.contains { $0.path == "/auth/refresh" }, "the refresh itself is an app-API call and is timed")
    }

    // MARK: - Behavior 33

    func testWithDefaultOptionsACallIsTimedAndNoClientRowIsStored() async throws {
        let since = Self.nowMs
        let (client, log) = client(token: testApp.ownerJWT)
        _ = try await client.me.get(options: Self.network)
        let event = try XCTUnwrap(log.events.first { $0.path == "/me" })
        XCTAssertEqual(event.status, 200)
        XCTAssertEqual(event.route, "/me")
        XCTAssertTrue(event.ok)
        await client.disconnect()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let stored = try await clientRows(since: since)
        XCTAssertEqual(stored.count, 0, "reporting off stores nothing")
    }

    // MARK: - Behavior 34

    func testASlowCallIsStoredAsAClientSlowRowWithTheCallersPsnId() async throws {
        let psnId = try XCTUnwrap(Self.claims(testApp.ownerJWT)["psnId"] as? String, "the minted token carries a psnId")
        let since = Self.nowMs
        let (client, log) = client(token: testApp.ownerJWT, reporting: .on(slowThresholdMs: 0.001, sampleRate: 1))
        _ = try await client.me.get(options: Self.network)
        XCTAssertEqual(log.events.first { $0.path == "/me" }?.slow, true)
        await client.disconnect()

        let row = try await waitForRow(since: since) { $0["rowType"] as? String == "slow" && $0["route"] as? String == "/me" }
        let seen = try await clientRows(since: since)
        let found = try XCTUnwrap(row, "a client slow row for /me: \(seen)")
        XCTAssertEqual(found["index"] as? String, "\(testApp.appId):client")
        let fields = try XCTUnwrap(found["fields"] as? [String: Any])
        XCTAssertEqual(fields["sdk"] as? String, "swift")
        XCTAssertEqual(fields["transport"] as? String, "http")
        XCTAssertEqual(fields["method"] as? String, "GET")
        XCTAssertEqual((fields["status"] as? NSNumber)?.intValue, 200)
        XCTAssertEqual(fields["psnId"] as? String, psnId)
        for (key, value) in fields {
            XCTAssertNotEqual(value as? String, testApp.ownerUserId, "field \(key) holds the user id")
        }
    }

    // MARK: - Behavior 35

    func testASampledCallIsStoredAsAHistogramRow() async throws {
        let since = Self.nowMs
        let (client, _) = client(token: testApp.ownerJWT, reporting: .on(slowThresholdMs: 600_000, sampleRate: 1))
        _ = try await client.me.get(options: Self.network)
        await client.disconnect()

        let row = try await waitForRow(since: since) { $0["rowType"] as? String == "histogram" && $0["route"] as? String == "/me" }
        let seen = try await clientRows(since: since)
        let found = try XCTUnwrap(row, "a client histogram row for /me: \(seen)")
        let fields = try XCTUnwrap(found["fields"] as? [String: Any])
        XCTAssertEqual(fields["sdk"] as? String, "swift")
        let bucket = try XCTUnwrap(Int(fields["bucketIndex"] as? String ?? (fields["bucketIndex"] as? NSNumber)?.stringValue ?? ""))
        XCTAssertTrue((0...42).contains(bucket), "\(bucket)")
        XCTAssertGreaterThanOrEqual((fields["count"] as? NSNumber)?.doubleValue ?? 0, 1)
        XCTAssertEqual((fields["sampleWeight"] as? NSNumber)?.doubleValue, 1)
    }
}

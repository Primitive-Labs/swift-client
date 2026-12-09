import XCTest
@testable import JsBaoClient

/// An offline period must not turn the WebSocket connection off (#6953).
///
/// Offline, every connect fails before the socket opens and every token
/// refresh ends in `.network`: the server was never reached, so nothing was
/// learned about the token. Each such failure used to spend one of the
/// recovery's refresh attempts, so the third failed connect inside the 60s
/// window emitted `auth-failed` (`ws_handshake_refresh_exhausted`) and stopped
/// the client for good while it still held its token. Only evidence about the
/// token may stop it: an `.invalid` refresh, or refreshes that succeed while
/// the handshake is still refused.
///
/// Server-free: the policy is driven through `WsAuthRecoveryHost`.
final class WsAuthRecoveryOutageHermeticTests: XCTestCase {

    /// Records what the policy asked for and replays scripted refresh outcomes
    /// (the last one repeats).
    private final class FakeHost: WsAuthRecoveryHost, @unchecked Sendable {
        private let lock = NSLock()
        var outcomes: [RefreshOutcome] = [.network(nil)]
        private(set) var refreshCount = 0
        private(set) var reconnectCount = 0
        private(set) var stopCount = 0
        private(set) var authFailureReasons: [String] = []

        func wsAuthRecoveryHasToken() -> Bool { true }
        func wsAuthRecoveryShouldConnect() async -> Bool { lock.withLock { stopCount == 0 } }
        func wsAuthRecoveryIsConnectedOrConnecting() async -> Bool { false }

        func wsAuthRecoveryRefresh(cause: String) async -> RefreshOutcome {
            lock.withLock {
                refreshCount += 1
                return outcomes[min(refreshCount - 1, outcomes.count - 1)]
            }
        }

        func wsAuthRecoveryReconnect() async { lock.withLock { reconnectCount += 1 } }
        func wsAuthRecoveryStopConnecting() async { lock.withLock { stopCount += 1 } }

        func wsAuthRecoveryEmitAuthFailed(reason: String, code: Int?, statusText: String?) {
            lock.withLock { authFailureReasons.append(reason) }
        }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var now = Date(timeIntervalSince1970: 2_000_000)
        var date: Date { lock.withLock { now } }
        func advance(_ seconds: TimeInterval) { lock.withLock { now = now.addingTimeInterval(seconds) } }
    }

    private func makeRecovery(_ clock: Clock) -> WsAuthRecovery {
        WsAuthRecovery(logger: Logger(level: .error, scope: "test"), now: { clock.date })
    }

    /// A connect attempt that fails before the socket opens, a few seconds
    /// after the previous one — the transport's backoff, well inside the
    /// recovery window.
    private func failConnect(_ recovery: WsAuthRecovery, _ host: FakeHost, _ clock: Clock) async {
        recovery.noteConnecting()
        await recovery.handleClose(code: nil, reason: "The Internet connection appears to be offline.", host: host)
        clock.advance(3)
    }

    func testConnectFailuresWhoseRefreshCannotReachTheServerNeverStopTheClient() async {
        let clock = Clock()
        let recovery = makeRecovery(clock)
        let host = FakeHost()
        host.outcomes = [.network(nil)]

        for _ in 0..<6 { await failConnect(recovery, host, clock) }

        XCTAssertEqual(host.refreshCount, 6, "every failed connect still tries a refresh")
        XCTAssertEqual(host.authFailureReasons, [], "an offline period is not an auth failure")
        XCTAssertEqual(host.stopCount, 0, "the connection must stay on through an offline period")

        // The server is reachable again: the first refresh that succeeds
        // reconnects, with no relaunch and no new sign-in.
        await recovery.handleAuthRefreshRecovered(host: host)
        XCTAssertEqual(host.reconnectCount, 1)
    }

    func testOnlyRefreshesThatReachedTheServerCountTowardGivingUp() async {
        let clock = Clock()
        let recovery = makeRecovery(clock)
        let host = FakeHost()
        host.outcomes = [.network(nil), .network(nil), .success, .network(nil), .success]

        for _ in 0..<5 { await failConnect(recovery, host, clock) }
        XCTAssertEqual(host.authFailureReasons, [], "two successful refreshes leave the budget at its bound, not past it")

        // The handshake is still refused after two refreshes the server
        // accepted: that is evidence about the token, and the client stops.
        await failConnect(recovery, host, clock)
        XCTAssertEqual(host.refreshCount, 5)
        XCTAssertEqual(host.authFailureReasons, ["ws_handshake_refresh_exhausted"])
        XCTAssertEqual(host.stopCount, 1)
    }

    func testARejectedRefreshAfterAnOutageStillStopsTheClient() async {
        let clock = Clock()
        let recovery = makeRecovery(clock)
        let host = FakeHost()
        host.outcomes = [.network(nil), .network(nil), .network(nil), .invalid]

        for _ in 0..<4 { await failConnect(recovery, host, clock) }

        XCTAssertEqual(host.authFailureReasons, ["ws_handshake_refresh_failed"])
        XCTAssertEqual(host.stopCount, 1)
    }
}

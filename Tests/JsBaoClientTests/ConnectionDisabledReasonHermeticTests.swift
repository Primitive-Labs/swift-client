import XCTest
@testable import JsBaoClient

/// `CONNECTION_DISABLED` names the real reason the connection is off (#6953).
///
/// The error used to say "This may indicate an authentication failure or the
/// client was logged out" whatever had happened, so an app whose connection a
/// refused handshake had turned off — the user still signed in, the token
/// still held — was told it might have been logged out. Each case turns the
/// connection off one way and reads the open's error: the message says why,
/// `details["reason"]` carries it as a code, and only a client with no token
/// is called signed out.
///
/// Server-free: the client dials a closed local port. Marked deprecated
/// because it opens through the deprecated `openDocument`, the door whose
/// error this pins.
@available(*, deprecated)
final class ConnectionDisabledReasonHermeticTests: XCTestCase {

    private var clients: [JsBaoClient] = []

    override func tearDown() async throws {
        for client in clients { await client.destroy() }
        clients = []
    }

    private func makeClient(
        token: String? = "test-token",
        monitor: FakeConnectivityMonitor? = nil
    ) -> JsBaoClient {
        let client = JsBaoClient(
            options: JsBaoClientOptions(
                apiUrl: "http://127.0.0.1:1",
                wsUrl: "ws://127.0.0.1:1",
                appId: "connection-disabled-reason-app",
                token: token,
                offline: false,
                logLevel: .none,
                storageConfig: .memory,
                autoNetwork: monitor != nil
            ),
            connectivityMonitor: monitor
        )
        clients.append(client)
        return client
    }

    /// The `JsBaoError` a `.network` open throws, failing the test when the
    /// open resolves or throws anything else.
    private func openError(
        _ client: JsBaoClient,
        waitForLoad: WaitForLoadMode = .network,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> JsBaoError? {
        do {
            _ = try await client.openDocument(
                "reason-\(UUID().uuidString.prefix(8))",
                options: OpenDocumentOptions(waitForLoad: waitForLoad, enableNetworkSync: true, availabilityWait: 1)
            )
            XCTFail("the open resolved; expected CONNECTION_DISABLED", file: file, line: line)
        } catch let error as JsBaoError {
            XCTAssertEqual(error.code.rawValue, "CONNECTION_DISABLED", file: file, line: line)
            return error
        } catch {
            XCTFail("expected JsBaoError(CONNECTION_DISABLED), got \(error)", file: file, line: line)
        }
        return nil
    }

    func testTurnedOffByTheAppSaysSoAndNotThatTheUserMayBeLoggedOut() async throws {
        for turnOff in ["setShouldConnect", "disconnect"] {
            let client = makeClient()
            if turnOff == "setShouldConnect" {
                await client.setShouldConnect(false)
            } else {
                await client.disconnect()
            }

            let caught = await openError(client)
            let error = try XCTUnwrap(caught)

            XCTAssertEqual(error.details?["reason"], .string("turned_off_by_app"), turnOff)
            XCTAssertTrue(error.message.contains("disconnect()"), "\(turnOff): \(error.message)")
            XCTAssertFalse(error.message.lowercased().contains("logged out"), "\(turnOff): \(error.message)")
        }
    }

    /// The recovery policy reports the failure and then stops the connection
    /// through these two host calls (`WsAuthRecovery`'s `.invalid` and
    /// `.exhausted` branches); the token stays set.
    func testAnAuthFailureThatStoppedTheConnectionIsNamedWhileTheTokenIsHeld() async throws {
        let client = makeClient()
        client.wsAuthRecoveryEmitAuthFailed(reason: "ws_handshake_refresh_failed", code: 4401, statusText: nil)
        await client.wsAuthRecoveryStopConnecting()
        XCTAssertTrue(client.wsAuthRecoveryHasToken(), "precondition: the token is kept")

        let caught = await openError(client)
        let error = try XCTUnwrap(caught)

        XCTAssertEqual(error.details?["reason"], .string("auth_failed"))
        XCTAssertEqual(error.details?["authReason"], .string("ws_handshake_refresh_failed"))
        XCTAssertTrue(error.message.contains("ws_handshake_refresh_failed"), error.message)
        XCTAssertTrue(error.message.contains("still holds"), error.message)
        XCTAssertFalse(error.message.lowercased().contains("logged out"), error.message)
    }

    /// The message's advice has to work: `connect()` does not turn a stopped
    /// connection back on (the manager aborts while `shouldConnect` is false),
    /// so it must neither be recommended nor erase the recorded reason.
    func testConnectAfterAnAuthStopKeepsTheReasonAndTheAdviceIsSetShouldConnect() async throws {
        let client = makeClient()
        client.wsAuthRecoveryEmitAuthFailed(reason: "ws_handshake_refresh_exhausted", code: 4401, statusText: nil)
        await client.wsAuthRecoveryStopConnecting()

        try await client.connect()

        let caught = await openError(client)
        let error = try XCTUnwrap(caught)

        XCTAssertEqual(error.details?["reason"], .string("auth_failed"), error.message)
        XCTAssertEqual(error.details?["authReason"], .string("ws_handshake_refresh_exhausted"))
        XCTAssertTrue(error.message.contains("setShouldConnect(true)"), error.message)
        XCTAssertFalse(error.message.contains("connect() to"), error.message)
    }

    /// A signed-in client that the reachability monitor paused was not turned
    /// off by the app: a default open with no local copy says it is offline.
    func testAReachabilityPauseIsNamedOfflineNotTurnedOffByTheApp() async throws {
        let monitor = FakeConnectivityMonitor()
        let client = makeClient(monitor: monitor)
        try await eventually(timeout: 3, description: "monitor started") { monitor.isStarted }

        monitor.push(false)
        try await eventually(timeout: 3, description: "gate closed after loss") {
            client.networkingAllowed() == false
        }
        // The monitor queues this same pause; awaiting it here makes sure it
        // has landed before the open reads the reason.
        await client.pauseSocketForReachabilityLoss()

        let caught = await openError(client, waitForLoad: .localIfAvailableElseNetwork)
        let error = try XCTUnwrap(caught)

        XCTAssertEqual(error.details?["reason"], .string("offline"), error.message)
        XCTAssertFalse(error.message.contains("app turned it off"), error.message)
        XCTAssertFalse(error.message.lowercased().contains("logged out"), error.message)
    }

    func testAClientWithNoTokenIsCalledSignedOut() async throws {
        let client = makeClient(token: nil)

        let caught = await openError(client)
        let error = try XCTUnwrap(caught)

        XCTAssertEqual(error.details?["reason"], .string("signed_out"))
        XCTAssertTrue(error.message.contains("signed out"), error.message)
    }
}

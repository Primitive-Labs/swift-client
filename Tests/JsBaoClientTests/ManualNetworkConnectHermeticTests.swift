import XCTest
@testable import JsBaoClient

/// When a client built with `autoNetwork: false` opens its socket for a token
/// (#7774). `setShouldConnect(true)` is the app asking for a connection, and
/// it stands while there is no session to connect with; the client opens no
/// socket the app did not ask for, or has since turned off.
///
/// The offline launch the issue reports, and a refresh that signs a signed-out
/// client in, are proved against the test service in `OfflineLaunchLiveTests`.
final class ManualNetworkConnectHermeticTests: XCTestCase {
    private var server: LoopbackWebSocketServer!
    private var client: JsBaoClient!

    override func setUp() async throws {
        server = try LoopbackWebSocketServer()
        client = await makeSignedOutClient(server: try server.start())
    }

    /// The API host is a closed port, so the launch refresh fails and the
    /// client starts with no token.
    private func makeSignedOutClient(server url: URL) async -> JsBaoClient {
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: "http://127.0.0.1:1",
            // The client appends "/app/<appId>/ws".
            wsUrl: String(url.absoluteString.dropLast()),
            appId: "test-app",
            token: nil,
            offline: false,
            logLevel: .error,
            storageConfig: .memory,
            autoNetwork: false
        ))
        _ = await client.waitForStorageReady(timeout: 5)
        await client.authController.waitForAuthReady()
        XCTAssertNil(client.authController.getToken(), "the launch holds no token")
        return client
    }

    override func tearDown() async throws {
        await client?.destroy()
        server?.stop()
    }

    private func assertStaysDown(_ message: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        let accepted = server.acceptedCount
        try await delay(0.7)
        XCTAssertFalse(client.isConnected, message, file: file, line: line)
        XCTAssertEqual(server.acceptedCount, accepted, message, file: file, line: line)
    }

    func testAConnectionAskedForWhileSignedOutOpensAtTheSignIn() async throws {
        await client.setShouldConnect(true)
        XCTAssertEqual(server.acceptedCount, 0, "no token, so nothing to connect with yet")
        client.updateToken(makeTestJwt(userId: "u1"))
        try await eventually(timeout: 5, description: "the socket opens") { self.client.isConnected }

        // Asked for again after a logout, it opens for the next user.
        try await client.logout()
        await client.setShouldConnect(true)
        client.updateToken(makeTestJwt(userId: "u2"))
        try await eventually(timeout: 5, description: "the socket opens again") { self.client.isConnected }
    }

    func testAPinnedOfflineModeHoldsTheConnectionUntilTheAppReturnsToAuto() async throws {
        await client.setShouldConnect(true)
        client.setNetworkMode(.offline)
        client.updateToken(makeTestJwt(userId: "u1"))
        try await assertStaysDown("the app pinned the client offline")

        client.setNetworkMode(.auto)
        try await eventually(timeout: 5, description: "the socket opens") { self.client.isConnected }
    }

    func testATokenOpensNoSocketTheAppNeverAskedFor() async throws {
        client.updateToken(makeTestJwt(userId: "u1"))
        try await assertStaysDown("the app did not ask for a connection")
    }

    func testAConnectionTheAppTurnedOffStaysOffWhenATokenArrives() async throws {
        await client.setShouldConnect(true)
        await client.setShouldConnect(false)
        client.updateToken(makeTestJwt(userId: "u1"))
        try await assertStaysDown("setShouldConnect(false) ends the earlier request")
    }

    func testDisconnectEndsTheRequestForAConnection() async throws {
        await client.setShouldConnect(true)
        await client.disconnect()
        client.updateToken(makeTestJwt(userId: "u1"))
        try await assertStaysDown("disconnect() ends the earlier request")
    }

    func testLogoutEndsTheRequestForAConnection() async throws {
        client.updateToken(makeTestJwt(userId: "u1"))
        await client.setShouldConnect(true)
        try await eventually(timeout: 5, description: "the socket opens") { self.client.isConnected }

        try await client.logout()
        client.updateToken(makeTestJwt(userId: "u2"))
        try await assertStaysDown("logout() ends the earlier request")
    }

    // MARK: - A token that lands while the upgrade is pending

    /// A signed-out client against a server that never answers the upgrade, so
    /// a connect stays in flight.
    private func withPendingUpgrade(
        _ body: (JsBaoClient, LoopbackWebSocketServer) async throws -> Void
    ) async throws {
        let stalled = try LoopbackWebSocketServer(completesHandshake: false)
        let client = await makeSignedOutClient(server: try stalled.start())
        do {
            try await body(client, stalled)
        } catch {
            await client.destroy()
            stalled.stop()
            throw error
        }
        await client.destroy()
        stalled.stop()
    }

    /// The token the current upgrade request carries.
    private func handshakeToken(_ client: JsBaoClient) -> String? {
        client.wsManager.snapshot.task?.originalRequest?.url
            .flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?
            .queryItems?.first { $0.name == "token" }?.value
    }

    func testAnotherUserSigningInDuringTheUpgradeReplacesTheConnection() async throws {
        try await withPendingUpgrade { client, server in
            let first = makeTestJwt(userId: "u1"), second = makeTestJwt(userId: "u2")
            await client.setShouldConnect(true)
            client.updateToken(first)
            try await eventually(description: "the first upgrade") { server.acceptedCount == 1 }
            let firstTask = try XCTUnwrap(client.wsManager.snapshot.task)
            XCTAssertEqual(self.handshakeToken(client), first)

            client.updateToken(second)
            try await eventually(description: "an upgrade as the second user") {
                server.acceptedCount == 2 && self.handshakeToken(client) == second
            }
            try await eventually(description: "the first upgrade ends") { firstTask.state == .completed }
            XCTAssertEqual(client.wsManager.connectionStatus, .connecting)
        }
    }

    /// A connection opened with `connect()` is no standing request, but one in
    /// flight is still the app's: it is replaced, not dropped.
    func testAnotherUserSigningInReplacesAPendingConnectToo() async throws {
        try await withPendingUpgrade { client, server in
            let first = makeTestJwt(userId: "u1"), second = makeTestJwt(userId: "u2")
            client.updateToken(first)
            let connecting = Task { try? await client.connect() }
            try await eventually(description: "the first upgrade") { server.acceptedCount == 1 }

            client.updateToken(second)
            try await eventually(description: "an upgrade as the second user") {
                server.acceptedCount == 2 && self.handshakeToken(client) == second
            }
            await connecting.value
        }
    }

    func testANewTokenForTheSameUserKeepsThePendingUpgrade() async throws {
        try await withPendingUpgrade { client, server in
            await client.setShouldConnect(true)
            client.updateToken(makeTestJwt(userId: "u1"))
            try await eventually(description: "the first upgrade") { server.acceptedCount == 1 }
            let task = client.wsManager.snapshot.task

            client.updateToken(makeTestJwt(userId: "u1"))
            try await delay(0.7)
            XCTAssertEqual(server.acceptedCount, 1)
            XCTAssertTrue(client.wsManager.snapshot.task === task)
        }
    }

    /// The manager judges the socket it holds, not the last user it saw: a
    /// connect that already carries the new user's token is left alone.
    func testAConnectAlreadyCarryingTheNewTokenIsKept() async throws {
        try await withPendingUpgrade { client, server in
            let second = makeTestJwt(userId: "u2")
            await client.setShouldConnect(true)
            client.updateToken(makeTestJwt(userId: "u1"))
            try await eventually(description: "the first upgrade") { server.acceptedCount == 1 }
            await client.disconnect()

            client.updateToken(second)
            let connecting = Task { await client.setShouldConnect(true) }
            try await eventually(description: "an upgrade as the second user") {
                server.acceptedCount == 2 && self.handshakeToken(client) == second
            }
            let task = client.wsManager.snapshot.task
            guard case .notOpen = await client.wsManager.applyToken(second) else {
                return XCTFail("the pending upgrade was not left alone")
            }
            try await delay(0.3)
            XCTAssertEqual(server.acceptedCount, 2)
            XCTAssertTrue(client.wsManager.snapshot.task === task)
            await client.disconnect()
            await connecting.value
        }
    }

    func testAnotherUserSigningInWhilePinnedOfflineDropsThePendingUpgrade() async throws {
        try await withPendingUpgrade { client, server in
            let second = makeTestJwt(userId: "u2")
            await client.setShouldConnect(true)
            client.updateToken(makeTestJwt(userId: "u1"))
            try await eventually(description: "the first upgrade") { server.acceptedCount == 1 }

            client.setNetworkMode(.offline)
            client.updateToken(second)
            try await eventually(description: "the first upgrade is dropped") {
                client.wsManager.connectionStatus == .disconnected
            }
            try await delay(0.7)
            XCTAssertEqual(server.acceptedCount, 1, "no socket opens while pinned offline")

            client.setNetworkMode(.auto)
            try await eventually(description: "an upgrade as the second user") {
                server.acceptedCount == 2 && self.handshakeToken(client) == second
            }
        }
    }

    // MARK: - A socket authenticated as the previous user

    /// Clearing the token tells the client nothing about the socket, so the
    /// next sign-in has no previous token to compare with: what counts is the
    /// user the socket's own upgrade carried.
    func testASessionClearedDuringTheUpgradeDoesNotKeepTheSocketForTheNextUser() async throws {
        let first = makeTestJwt(userId: "u1"), second = makeTestJwt(userId: "u2")
        await client.setShouldConnect(true)
        client.updateToken(first)
        try await eventually(description: "the first upgrade") { self.client.wsManager.snapshot.task != nil }
        client.updateToken(nil)
        try await eventually(description: "the first upgrade completes") { self.client.isConnected }

        client.updateToken(second)
        try await eventually(description: "a connection as the second user") {
            self.client.isConnected && self.handshakeToken(self.client) == second
        }
        XCTAssertEqual(server.acceptedCount, 2)
        XCTAssertTrue(server.isClosed(connection: 0), "the first user's socket is closed")
        XCTAssertFalse(
            server.receivedFrames(onConnection: 0).contains { $0.contains(second) },
            "the second user's token never goes out on the first user's socket"
        )
    }

    /// Another user signing in while the app holds the client offline ends the
    /// previous user's socket, and the replacement waits for `.auto`.
    private func assertAnOfflineSwitchWaitsForAuto(sendsReady: Bool) async throws {
        let server = try LoopbackWebSocketServer(sendsReady: sendsReady)
        let client = await makeSignedOutClient(server: try server.start())
        defer {
            server.stop()
            Task { await client.destroy() }
        }
        let second = makeTestJwt(userId: "u2")
        await client.setShouldConnect(true)
        client.updateToken(makeTestJwt(userId: "u1"))
        try await eventually(description: "the first socket opens") {
            client.wsManager.isTransportOpen && client.isConnected == sendsReady
        }

        client.setNetworkMode(.offline)
        client.updateToken(second)
        try await eventually(description: "the first user's socket ends") { server.isClosed(connection: 0) }
        try await delay(0.7)
        XCTAssertEqual(server.acceptedCount, 1, "no socket opens while pinned offline")
        XCTAssertEqual(client.wsManager.connectionStatus, .disconnected)

        server.sendsReady = true
        client.setNetworkMode(.auto)
        try await eventually(timeout: 5, description: "a connection as the second user") {
            client.isConnected && self.handshakeToken(client) == second
        }
    }

    func testAnotherUserSigningInWhilePinnedOfflineWaitsForAuto() async throws {
        try await assertAnOfflineSwitchWaitsForAuto(sendsReady: true)
    }

    func testAnUpgradeCompletingDuringAnOfflineSwitchWaitsForAutoToo() async throws {
        try await assertAnOfflineSwitchWaitsForAuto(sendsReady: false)
    }

    /// The mode can be pinned after the switch asked the old socket to close and
    /// before its close arrives; the replacement starts from that close.
    func testAnOfflinePinBeforeThePreviousSocketClosesHoldsTheReplacement() async throws {
        let client = self.client!
        let second = makeTestJwt(userId: "u2")
        await client.setShouldConnect(true)
        client.updateToken(makeTestJwt(userId: "u1"))
        try await eventually(description: "the first socket opens") { client.isConnected }

        // Runs on the way in, before the manager acts on the close.
        await client.wsManager.setEventHandledHookForTest { [weak client] event in
            switch event {
            case .closed, .completed, .receiveLoopFailed: client?.setNetworkMode(.offline)
            case .opened, .ready: break
            }
        }
        client.updateToken(second)
        try await eventually(description: "the first user's socket ends") {
            self.server.isClosed(connection: 0) && client.networkMode == .offline
        }
        try await delay(0.7)
        XCTAssertEqual(server.acceptedCount, 1, "no socket opens while pinned offline")
        XCTAssertFalse(client.isConnected)
        await client.wsManager.setEventHandledHookForTest(nil)

        client.setNetworkMode(.auto)
        try await eventually(timeout: 5, description: "a connection as the second user") {
            client.isConnected && self.handshakeToken(client) == second
        }
    }

    /// Two account switches in a row, back to the socket's own user, before the
    /// client has acted on the first: the token in between is nobody's to send.
    func testATokenReplacedBeforeItReachedTheSocketIsNeverSent() async throws {
        let client = self.client!
        let first = makeTestJwt(userId: "u1"), between = makeTestJwt(userId: "u2")
        let last = makeTestJwt(userId: "u1", exp: 9_999_999_998)
        await client.setShouldConnect(true)
        client.updateToken(first)
        try await eventually(description: "the socket opens") { client.isConnected }

        // Hold the manager, so the work for both tokens waits behind it.
        let held = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        await client.wsManager.setEventHandledHookForTest { _ in
            held.signal()
            release.wait()
        }
        let nobody = NSObject()
        client.wsManager.emit(.ready(task: ObjectIdentifier(nobody)))
        XCTAssertTrue(waitFor(held), "the manager is held")
        client.updateToken(between)
        try await delay(0.2)
        client.updateToken(last)
        release.signal()
        await client.wsManager.setEventHandledHookForTest(nil)

        try await eventually(description: "the last token goes out") {
            self.server.receivedFrames(onConnection: 0).contains { $0.contains(last) }
        }
        try await delay(0.3)
        XCTAssertFalse(server.receivedFrames(onConnection: 0).contains { $0.contains(between) })
        XCTAssertTrue(client.isConnected)
        XCTAssertEqual(server.acceptedCount, 1, "the socket is the signed-in user's own")
    }

    private func waitFor(_ semaphore: DispatchSemaphore) -> Bool {
        semaphore.wait(timeout: .now() + 5) == .success
    }
}

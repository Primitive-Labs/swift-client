import XCTest
@testable import JsBaoClient

/// #7028 behaviors 17 to 20, 18a and 18b, edge case E13 — the three
/// request-shaped socket operations (`channel.subscribe`,
/// `document.uploadUrl`, `document.stateVectorCheck`) are timed from the
/// moment their frame is handed to the socket until the answering frame, and
/// emit a `ws` event; an operation that never sent a frame emits nothing.
///
/// Outbound frames go over a real socket to the in-process
/// `LoopbackWebSocketServer`; answering frames are handed to
/// `handleWebSocketMessage` the way the transport delivers them.
final class RequestTimingSocketHermeticTests: XCTestCase {

    private var servers: [LoopbackWebSocketServer] = []
    private var clients: [JsBaoClient] = []
    private var http: LoopbackPacedHTTPServer?
    private var subscriptions: [EventSubscription] = []

    override func tearDown() async throws {
        for subscription in subscriptions { subscription.cancel() }
        subscriptions = []
        for client in clients { await client.destroy() }
        clients = []
        for server in servers { server.stop() }
        servers = []
        http?.stop()
        http = nil
    }

    private func server(sendsReady: Bool = true) throws -> (LoopbackWebSocketServer, String) {
        let server = try LoopbackWebSocketServer(sendsReady: sendsReady)
        let url = try server.start().absoluteString
        servers.append(server)
        return (server, url.hasSuffix("/") ? String(url.dropLast()) : url)
    }

    private func client(wsUrl: String, apiUrl: String = "http://127.0.0.1:1") -> (JsBaoClient, TimingLog) {
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: apiUrl, wsUrl: wsUrl, appId: "socket-timing", token: makeTestJwt(userId: "user-socket"),
            offline: false, logLevel: .none, storageConfig: .memory, autoNetwork: false
        ))
        clients.append(client)
        let log = TimingLog()
        subscriptions.append(client.eventEmitter.subscribe(RequestTimingEvent.self) { event in
            if event.transport == .ws { log.append(event, ReportingSessionMark(epoch: 0, signedIn: true)) }
        })
        return (client, log)
    }

    private func deliver(_ frame: [String: Any], to client: JsBaoClient) async {
        let data = try! JSONSerialization.data(withJSONObject: frame)
        await client.handleWebSocketMessage(String(data: data, encoding: .utf8)!)
    }

    private func frames(_ server: LoopbackWebSocketServer, type: String) -> [[String: Any]] {
        server.receivedFrames.compactMap { text -> [String: Any]? in
            guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                  json["type"] as? String == type else { return nil }
            return json
        }
    }

    private func waitUntil(_ description: String, timeout: TimeInterval = 5, _ check: @escaping () -> Bool) async throws {
        try await eventually(timeout: timeout, interval: 0.02, description: description) { check() }
    }

    private func subscribe(_ client: JsBaoClient, _ channel: String) -> Task<ChannelSubscription, Error> {
        Task { try await client.subscribeToChannel(channel, grant: "grant-\(channel)") }
    }

    // MARK: - Behavior 17

    func testASocketProbeEmitsOneWsEventAndAbandonEmitsNothing() async throws {
        let log = TimingLog()
        let timer = RequestTimer(apiUrl: "https://api.example", appId: "a", slowThresholdMs: 500) { log.append($0, $1) }
        let mark = ReportingSessionMark(epoch: 2, signedIn: true)

        let answered = timer.socketProbe(ClientSocketOperation.channelSubscribe, mark: mark)
        try await Task.sleep(nanoseconds: 50_000_000)
        answered.finish(ok: true)
        answered.finish(ok: false)
        answered.abandon()
        let refused = timer.socketProbe(ClientSocketOperation.uploadUrl, mark: mark)
        refused.finish(ok: false)
        let unsent = timer.socketProbe(ClientSocketOperation.stateVectorCheck, mark: mark)
        unsent.abandon()
        unsent.finish(ok: true)

        let events = log.events
        XCTAssertEqual(events.count, 2)
        let first = try XCTUnwrap(events.first)
        XCTAssertEqual(first.transport, .ws)
        XCTAssertEqual(first.method, "WS")
        XCTAssertEqual(first.path, "channel.subscribe")
        XCTAssertEqual(first.route, "channel.subscribe")
        XCTAssertTrue(first.ok)
        XCTAssertNil(first.status)
        XCTAssertNil(first.serverMs)
        XCTAssertNil(first.networkMs)
        XCTAssertNil(first.serverTiming)
        XCTAssertNil(first.requestId)
        XCTAssertGreaterThanOrEqual(first.durationMs, 45)
        XCTAssertFalse(first.slow)
        XCTAssertEqual(events.last?.route, "document.uploadUrl")
        XCTAssertEqual(events.last?.ok, false)
        XCTAssertEqual(log.marks, [mark, mark])
    }

    // MARK: - Behavior 18

    func testAnAcknowledgedSubscribeIsOkAndATimedOutOneIsNot() async throws {
        let (server, wsUrl) = try server()
        let (client, log) = client(wsUrl: wsUrl)
        try await client.connect()

        let join = subscribe(client, "orders:1")
        try await waitUntil("the subscribe frame") { !self.frames(server, type: "channel.subscribe").isEmpty }
        await deliver(["type": "channel.subscribed", "channel": "orders:1", "expiresAt": 1], to: client)
        _ = try await join.value
        XCTAssertEqual(log.events.map(\.route), ["channel.subscribe"])
        XCTAssertEqual(log.events.first?.ok, true)

        client.channelSubscribeAckTimeoutForTest = 0.2
        let silent = subscribe(client, "orders:2")
        do {
            _ = try await silent.value
            XCTFail("an unanswered subscribe throws")
        } catch {
            XCTAssertEqual((error as? JsBaoError)?.code, .channelSubscribeFailed)
        }
        XCTAssertEqual(log.events.count, 2)
        XCTAssertEqual(log.events.last?.ok, false)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(log.events.last).durationMs, 150)
    }

    // MARK: - Behavior 18a

    func testTimeWaitingForTheSocketIsNotCounted() async throws {
        let (server, wsUrl) = try server(sendsReady: false)
        let (client, log) = client(wsUrl: wsUrl)
        let started = ContinuousClock.now
        let join = subscribe(client, "orders:late")
        try await waitUntil("the socket to be accepted") { server.acceptedCount > 0 }
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertTrue(frames(server, type: "channel.subscribe").isEmpty, "held back until the socket is ready")
        XCTAssertTrue(server.push(LoopbackWebSocketServer.readyFrame))
        try await waitUntil("the held-back frame") { !self.frames(server, type: "channel.subscribe").isEmpty }
        await deliver(["type": "channel.subscribed", "channel": "orders:late", "expiresAt": 1], to: client)
        _ = try await join.value
        XCTAssertGreaterThanOrEqual(RequestTimingHttpHermeticTests.ms(ContinuousClock.now - started), 400)
        XCTAssertEqual(log.events.count, 1)
        XCTAssertLessThan(try XCTUnwrap(log.events.first).durationMs, 300, "timed from the frame's send, not the call")
    }

    // MARK: - Behavior 18b

    func testASubscribeThatNeverConnectsEmitsNothing() async throws {
        let (client, log) = client(wsUrl: "ws://127.0.0.1:1")
        client.channelSubscribeAckTimeoutForTest = 0.3
        do {
            _ = try await subscribe(client, "orders:never").value
            XCTFail("a subscribe that never connects throws")
        } catch {
            XCTAssertEqual((error as? JsBaoError)?.code, .channelSubscribeFailed)
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(log.events.count, 0)
    }

    // MARK: - E13

    func testASubscribeLostWithItsSocketIsNotOkAndTheReissueIsTimedOnItsOwn() async throws {
        let (server, wsUrl) = try server()
        let (client, log) = client(wsUrl: wsUrl)
        try await client.connect()
        let join = subscribe(client, "orders:lost")
        try await waitUntil("the subscribe frame") { self.frames(server, type: "channel.subscribe").count == 1 }
        await client.disconnect()
        _ = try? await join.value
        XCTAssertEqual(log.events.map(\.ok), [false], "the sent join ends with its socket")

        await client.setShouldConnect(true)
        try await waitForConnection(client: client, timeout: 10)
        try await waitUntil("the re-issued frame") { self.frames(server, type: "channel.subscribe").count == 2 }
        await deliver(["type": "channel.subscribed", "channel": "orders:lost", "expiresAt": 2], to: client)
        try await waitUntil("the re-issue's event") { log.events.count == 2 }
        XCTAssertEqual(log.events.map(\.ok), [false, true])
        XCTAssertEqual(Set(log.events.map(\.route)), ["channel.subscribe"])
    }

    // MARK: - CSO-7028-003: timed from the frame's dispatch

    func testASubscribeQueuedBehindAnotherControlFrameIsTimedFromItsDispatch() async throws {
        let (server, wsUrl) = try server()
        let (client, log) = client(wsUrl: wsUrl)
        try await client.connect()
        client.enqueueControlSendForTest(Task { try? await Task.sleep(nanoseconds: 400_000_000) })

        let started = ContinuousClock.now
        let join = subscribe(client, "orders:queued")
        try await waitUntil("the queued subscribe frame") { !self.frames(server, type: "channel.subscribe").isEmpty }
        await deliver(["type": "channel.subscribed", "channel": "orders:queued", "expiresAt": 1], to: client)
        _ = try await join.value
        XCTAssertGreaterThanOrEqual(RequestTimingHttpHermeticTests.ms(ContinuousClock.now - started), 400)
        XCTAssertEqual(log.events.count, 1)
        XCTAssertLessThan(try XCTUnwrap(log.events.first).durationMs, 300, "the wait behind the predecessor is not counted")
    }

    func testASubscribeWhoseSocketClosesWhileItsFrameIsQueuedEmitsNothing() async throws {
        let (server, wsUrl) = try server()
        let (client, log) = client(wsUrl: wsUrl)
        try await client.connect()
        client.enqueueControlSendForTest(Task { try? await Task.sleep(nanoseconds: 400_000_000) })

        let join = subscribe(client, "orders:queued-closed")
        // The join's send is claimed at once (the socket is open); its frame
        // waits behind the predecessor.
        try await Task.sleep(nanoseconds: 100_000_000)
        await client.disconnect()
        _ = try? await join.value
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(frames(server, type: "channel.subscribe").isEmpty, "the frame never went out")
        XCTAssertEqual(log.events.count, 0, "a frame that was never dispatched emits nothing")
    }

    // MARK: - CSO-7028-005: a sent join cancelled by unsubscribe

    func testASentSubscribeCancelledByUnsubscribeIsNotOkAndAnUnsentOneEmitsNothing() async throws {
        let (server, wsUrl) = try server()
        let (client, log) = client(wsUrl: wsUrl)
        try await client.connect()
        let join = subscribe(client, "orders:left")
        try await waitUntil("the subscribe frame") { !self.frames(server, type: "channel.subscribe").isEmpty }
        client.unsubscribeFromChannel("orders:left")
        do {
            _ = try await join.value
            XCTFail("a join left before its ack throws")
        } catch {
            XCTAssertEqual((error as? JsBaoError)?.code, .channelSubscribeFailed)
        }
        XCTAssertEqual(log.events.map(\.route), ["channel.subscribe"])
        XCTAssertEqual(log.events.map(\.ok), [false], "the sent attempt ends unanswered")

        let (offline, offlineLog) = self.client(wsUrl: "ws://127.0.0.1:1")
        let unsent = subscribe(offline, "orders:never-sent")
        try await Task.sleep(nanoseconds: 100_000_000)
        offline.unsubscribeFromChannel("orders:never-sent")
        _ = try? await unsent.value
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(offlineLog.events.count, 0, "an attempt that sent nothing emits nothing")
    }

    // MARK: - CSO-7028-002: the socket's own session

    func testASocketOperationBelongsToTheSessionItsSocketWasAuthenticatedIn() async throws {
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: "http://127.0.0.1:1", wsUrl: "ws://127.0.0.1:1", appId: "socket-timing",
            token: makeTestJwt(userId: "user-a"), offline: false, logLevel: .none, storageConfig: .memory,
            autoNetwork: false, performanceReporting: .on(slowThresholdMs: 0.001, sampleRate: 1)
        ))
        clients.append(client)
        let reporter = try XCTUnwrap(client.performanceReporter)

        // The socket is authenticated as A; then B signs in before the socket
        // is rebuilt.
        let request = client.webSocketManagerBuildConnectionRequest(connectionId: "conn-a")
        XCTAssertTrue(request.url.absoluteString.contains("token="))
        let socketMark = client.socketReportingMark.current
        XCTAssertEqual(socketMark, RequestCredentials.current(client.authController).mark)
        client.updateToken(makeTestJwt(userId: "user-b"))
        XCTAssertNotEqual(client.authController.identity().epoch, socketMark.epoch)

        let onOldSocket = client.startSocketProbe(ClientSocketOperation.stateVectorCheck)
        XCTAssertEqual(onOldSocket.mark, socketMark, "the operation carries the socket's session, not B's")
        onOldSocket.finish(ok: true)
        XCTAssertEqual(reporter.queued().slow.count, 0, "an operation on A's socket is never reported under B")

        // The rebuilt socket carries B's token and B's session.
        _ = client.webSocketManagerBuildConnectionRequest(connectionId: "conn-b")
        let onNewSocket = client.startSocketProbe(ClientSocketOperation.stateVectorCheck)
        XCTAssertEqual(onNewSocket.mark, RequestCredentials.current(client.authController).mark)
        onNewSocket.finish(ok: true)
        XCTAssertEqual(reporter.queued().slow.count, 1)
    }

    // MARK: - Behavior 19

    func testAnUploadUrlRequestIsTimedAndAClosedSocketEmitsNothing() async throws {
        let put = try LoopbackPacedHTTPServer(script: { _ in LoopbackPacedHTTPServer.answer(body: "") })
        http = put
        let httpBase = try put.start()
        let (server, wsUrl) = try server()
        let (client, log) = client(wsUrl: wsUrl, apiUrl: httpBase)

        let closed = await client.uploadOutboundUpdate(documentId: "doc-upload", payload: [1, 2, 3])
        XCTAssertNil(closed, "with the socket closed there is no upload URL")
        XCTAssertEqual(log.events.count, 0)

        try await client.connect()
        let upload = Task { await client.uploadOutboundUpdate(documentId: "doc-upload", payload: [1, 2, 3]) }
        try await waitUntil("the getUploadUrl frame") { !self.frames(server, type: "getUploadUrl").isEmpty }
        let requestId = try XCTUnwrap(frames(server, type: "getUploadUrl").first?["requestId"] as? String)
        await deliver([
            "type": "getUploadUrlResponse", "requestId": requestId, "uploadId": "upload-7028", "url": "\(httpBase)/signed/put",
        ], to: client)
        let uploadId = await upload.value
        XCTAssertEqual(uploadId, "upload-7028")
        XCTAssertEqual(log.events.map(\.route), ["document.uploadUrl"])
        XCTAssertEqual(log.events.first?.ok, true)
    }

    // MARK: - Behavior 20

    func testAStateVectorCheckIsTimedOnlyWhenItsFrameIsSent() async throws {
        let (server, wsUrl) = try server()
        let (client, log) = client(wsUrl: wsUrl)

        let closed = await client.stateVectorCheck(documentId: "doc-sv", timeout: 1)
        XCTAssertEqual(closed.includesWrites, false)
        XCTAssertEqual(closed.inSync, false)
        try await client.connect()
        let noDoc = await client.stateVectorCheck(documentId: "doc-absent", timeout: 1)
        XCTAssertEqual(noDoc.includesWrites, true)
        XCTAssertEqual(noDoc.inSync, true)
        XCTAssertEqual(log.events.count, 0, "nothing sent, nothing emitted")

        _ = try await client.documentManager.openDocument(
            documentId: "doc-sv",
            options: OpenDocumentOptions(waitForLoad: .localIfAvailableElseNetwork, enableNetworkSync: false)
        )
        let check = Task { await client.stateVectorCheck(documentId: "doc-sv", timeout: 5) }
        try await waitUntil("the stateVectorCheck frame") { !self.frames(server, type: "stateVectorCheck").isEmpty }
        await deliver(["type": "stateVectorCheckResponse", "documentId": "doc-sv", "includesWrites": true, "inSync": true], to: client)
        let answered = await check.value
        XCTAssertEqual(answered.includesWrites, true)
        XCTAssertEqual(answered.inSync, true)
        XCTAssertEqual(log.events.map(\.route), ["document.stateVectorCheck"])
        XCTAssertEqual(log.events.first?.ok, true)

        let unanswered = await client.stateVectorCheck(documentId: "doc-sv", timeout: 0.3)
        XCTAssertEqual(unanswered.includesWrites, false)
        XCTAssertEqual(log.events.count, 2)
        XCTAssertEqual(log.events.last?.ok, false, "a sent check with no answer in time")
    }
}

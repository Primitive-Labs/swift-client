import XCTest
@testable import JsBaoClient

/// The `blob_upload_started` auto-event: logged once per upload, when its
/// first attempt begins, from every door that uploads a blob, so started,
/// succeeded and failed counts compare across the clients.
///
/// A real client over `SessionUploadServer`; logged events are read through
/// `AnalyticsQueue.setOnEventLogged`.
final class AnalyticsBlobUploadStartedHermeticTests: XCTestCase {
    private typealias Row = [String: JSONValue]

    private static let bytes = Data("started bytes".utf8)
    private static let started = "blob_upload_started"
    private static let succeeded = "blob_upload_succeeded"
    private static let failed = "blob_upload_failed"

    private var cleanups: [() async -> Void] = []

    override func tearDown() async throws {
        for cleanup in cleanups.reversed() { await cleanup() }
        cleanups = []
    }

    private func server(
        _ route: @escaping @Sendable (LoopbackAPIServer.Request) -> LoopbackAPIServer.Response = SessionUploadServer.acceptAll
    ) throws -> SessionUploadServer {
        let server = try SessionUploadServer(route)
        cleanups.append { server.stop() }
        return server
    }

    private func client(
        _ server: SessionUploadServer, config: AnalyticsAutoEventsConfig = AnalyticsAutoEventsConfig()
    ) async -> (client: JsBaoClient, logged: LockedBox<[Row]>) {
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: server.baseUrl, wsUrl: "ws://127.0.0.1:1", appId: "blob-upload-started",
            token: makeTestJwt(userId: "u-a"), offline: false, logLevel: .none,
            storageConfig: .memory, autoNetwork: false, analyticsAutoEvents: config
        ))
        cleanups.append { await client.destroy() }
        let logged = LockedBox([Row]())
        await client.analyticsQueue.setOnEventLogged { row in logged.withValue { $0.append(row) } }
        return (client, logged)
    }

    private static func rows(_ logged: LockedBox<[Row]>, _ action: String) -> [Row] {
        logged.value.filter { $0["action"]?.stringValue == action }
    }

    private static func attempts(_ logged: LockedBox<[Row]>, _ action: String) -> [JSONValue?] {
        rows(logged, action).map { row in
            guard case .object(let context)? = row["context_json"] else { return nil }
            return context["attempts"]
        }
    }

    private static func isBlobPut(_ request: LoopbackAPIServer.Request) -> Bool {
        request.method == "PUT"
    }

    /// One started row, for `blobId`, carrying what the JavaScript client's does.
    private func assertStartedOnce(
        _ logged: LockedBox<[Row]>, container: String, blobId: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let rows = Self.rows(logged, Self.started)
        XCTAssertEqual(rows.count, 1, "one started event per upload", file: file, line: line)
        XCTAssertEqual(rows.first?["feature"]?.stringValue, "blobs", file: file, line: line)
        XCTAssertEqual(rows.first?["context_json"], .object([
            "documentId": .string(container),
            "blobId": .string(blobId),
            "attempts": .number(1),
            "numBytes": .number(Double(Self.bytes.count)),
        ]), file: file, line: line)
    }

    private func waitForOne(_ action: String, _ logged: LockedBox<[Row]>) async throws {
        try await eventually(timeout: 5, description: action) { !Self.rows(logged, action).isEmpty }
    }

    // MARK: - Every door

    func testADb3UploadLogsStartedOnce() async throws {
        let (client, logged) = await client(try server())
        let result = try await client.db3.blobs("db3-1").upload(data: Self.bytes)
        try await waitForOne(Self.succeeded, logged)
        try await waitForOne(Self.started, logged)
        assertStartedOnce(logged, container: "db3-1", blobId: result.blobId)
    }

    func testABucketUploadLogsStartedOnce() async throws {
        let (client, logged) = await client(try server())
        let result = try await client.blobBuckets.blobs("bucket-1").upload(data: Self.bytes)
        try await waitForOne(Self.succeeded, logged)
        try await waitForOne(Self.started, logged)
        assertStartedOnce(logged, container: "bucket-1", blobId: result.blobId)
        XCTAssertEqual(Self.attempts(logged, Self.succeeded), [.number(1)])
    }

    @available(*, deprecated)
    func testADocumentUploadLogsStartedOnce() async throws {
        let (client, logged) = await client(try server())
        let result = try await client.documents.blobs(documentId: "doc-1").upload(data: Self.bytes)
        try await waitForOne(Self.succeeded, logged)
        try await waitForOne(Self.started, logged)
        assertStartedOnce(logged, container: "doc-1", blobId: result.blobId)
    }

    func testAnAgentSessionUploadLogsStartedOnce() async throws {
        let (client, logged) = await client(try server())
        let attachments = client.blobManager.forAgentSession(sessionId: "s1", documentId: "d1")
        let attachment = try await attachments.upload(Self.bytes)
        try await waitForOne(Self.succeeded, logged)
        try await waitForOne(Self.started, logged)
        assertStartedOnce(logged, container: "d1", blobId: attachment.blobId)
    }

    // MARK: - When it begins, and only once

    func testStartedIsLoggedWhileTheUploadIsStillInFlight() async throws {
        let server = try server()
        server.hold(Self.isBlobPut)
        let (client, logged) = await client(server)
        let upload = Task { try await client.db3.blobs("db3-1").upload(data: Self.bytes) }
        try await waitForOne(Self.started, logged)
        XCTAssertEqual(Self.rows(logged, Self.succeeded).count, 0, "nothing has answered the upload yet")

        try await eventually(timeout: 10, description: "the PUT is in flight") { server.heldRequests.count == 1 }
        server.hold(nil)
        server.release(SessionUploadServer.created(server.heldRequests[0]))
        let result = try await upload.value
        try await waitForOne(Self.succeeded, logged)
        assertStartedOnce(logged, container: "db3-1", blobId: result.blobId)
    }

    func testARetriedUploadLogsStartedOnce() async throws {
        let puts = LockedBox(0)
        let server = try server { request in
            guard Self.isBlobPut(request) else { return SessionUploadServer.acceptAll(request) }
            let first = puts.withValue { (count: inout Int) -> Bool in
                count += 1
                return count == 1
            }
            return first ? .status(503, "busy") : SessionUploadServer.acceptAll(request)
        }
        let (client, logged) = await client(server)
        let result = try await client.db3.blobs("db3-1").upload(data: Self.bytes)
        try await waitForOne(Self.succeeded, logged)
        try await waitForOne(Self.failed, logged)
        try await waitForOne(Self.started, logged)
        XCTAssertEqual(puts.value, 2, "the upload was attempted twice")
        assertStartedOnce(logged, container: "db3-1", blobId: result.blobId)
        XCTAssertEqual(Self.attempts(logged, Self.failed), [.number(1)], "the first attempt failed")
        XCTAssertEqual(Self.attempts(logged, Self.succeeded), [.number(2)], "the second one succeeded")
    }

    func testARefusedUploadLogsStartedAndFailed() async throws {
        let (client, logged) = await client(try server { _ in SessionUploadServer.refused(403, "FORBIDDEN") })
        let error = await thrown { _ = try await client.db3.blobs("db3-1").upload(data: Self.bytes) }
        XCTAssertNotNil(error)
        try await waitForOne(Self.failed, logged)
        try await waitForOne(Self.started, logged)
        XCTAssertEqual(Self.rows(logged, Self.started).count, 1)
        XCTAssertEqual(Self.attempts(logged, Self.failed), [.number(1)])
    }

    func testAnUploadQueuedOfflineLogsStartedOnlyOnceItIsAttempted() async throws {
        let (client, logged) = await client(try server())
        await client.goOffline()
        let result = try await client.db3.blobs("db3-1").upload(data: Self.bytes)
        XCTAssertEqual(result.bytesTransferred, 0, "queued")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(Self.rows(logged, Self.started).count, 0, "nothing was attempted while offline")

        await client.goOnline()
        try await waitForOne(Self.succeeded, logged)
        try await waitForOne(Self.started, logged)
        assertStartedOnce(logged, container: "db3-1", blobId: result.blobId)
    }

    // MARK: - Whose event it is

    func testAUserChangeBeforeTheEventIsBufferedDropsIt() async throws {
        let server = try server()
        server.hold(Self.isBlobPut)
        let (client, _) = await client(server)
        let queue = client.analyticsQueue

        // Occupies the queue's actor, so the started event cannot be buffered
        // until the gate opens. The wait is bounded: a failure cannot hang it.
        let gate = DispatchSemaphore(value: 0)
        let logged = LockedBox([Row]())
        await queue.setOnEventLogged { row in
            logged.withValue { $0.append(row) }
            if row["action"]?.stringValue == "test_gate" { _ = gate.wait(timeout: .now() + 20) }
        }
        let gated = Task { await queue.logEvent(AnalyticsEventInput(action: "test_gate")) }
        try await waitForOne("test_gate", logged)

        let upload = Task { try await client.db3.blobs("db3-1").upload(data: Self.bytes) }
        // The attempt is reported before its PUT leaves.
        try await eventually(timeout: 10, description: "the PUT is in flight") { server.heldRequests.count == 1 }
        client.updateToken(makeTestJwt(userId: "u-b"))
        gate.signal()
        await gated.value

        await queue.logEvent(AnalyticsEventInput(action: "test_b"))
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(Self.rows(logged, "test_b").first?["user_ulid"], .string("u-b"), "u-b is signed in")
        XCTAssertEqual(Self.rows(logged, Self.started), [], "u-a's upload is not logged in u-b's session")

        server.hold(nil)
        server.release(SessionUploadServer.created(server.heldRequests[0]))
        _ = await upload.result
    }

    /// Success, failure and sync errors follow the client's own events, which
    /// are delivered as they are emitted.
    func testAUserChangeBeforeAnOutcomeOrSyncErrorIsBufferedDropsIt() async throws {
        let (client, _) = await client(try server())
        let queue = client.analyticsQueue
        func emitAll(_ id: String) {
            client.eventEmitter.emit(BlobUploadCompletedEvent(
                documentId: "db3-1", blobId: id, queueId: id, filename: "f", contentType: "text/plain",
                numBytes: 1, attempts: 1, updatedAt: 0
            ))
            client.eventEmitter.emit(BlobUploadFailedEvent(
                documentId: "db3-1", blobId: id, queueId: id, filename: "f", contentType: "text/plain",
                numBytes: 1, attempts: 1, willRetry: false, nextAttemptAt: 0, updatedAt: 0
            ))
            client.eventEmitter.emit(DocumentCreateCommitFailedEvent(documentId: id, reason: "nope"))
        }
        let actions = [Self.succeeded, Self.failed, "sync_error"]

        // Occupies the queue's actor until the gate opens, as above.
        let gate = DispatchSemaphore(value: 0)
        let logged = LockedBox([Row]())
        await queue.setOnEventLogged { row in
            logged.withValue { $0.append(row) }
            if row["action"]?.stringValue == "test_gate" { _ = gate.wait(timeout: .now() + 20) }
        }
        let gated = Task { await queue.logEvent(AnalyticsEventInput(action: "test_gate")) }
        try await waitForOne("test_gate", logged)
        emitAll("blob-a")
        client.updateToken(makeTestJwt(userId: "u-b"))
        gate.signal()
        await gated.value
        await queue.logEvent(AnalyticsEventInput(action: "test_b"))
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(Self.rows(logged, "test_b").first?["user_ulid"], .string("u-b"), "u-b is signed in")
        for action in actions {
            XCTAssertEqual(Self.rows(logged, action), [], "u-a's \(action) is not logged in u-b's session")
        }
    }

    func testAnOutcomeOrSyncErrorIsLoggedForTheUserSignedIn() async throws {
        let (client, logged) = await client(try server { _ in SessionUploadServer.refused(403, "FORBIDDEN") })
        client.eventEmitter.emit(DocumentCreateCommitFailedEvent(documentId: "doc-1", reason: "nope"))
        _ = await thrown { _ = try await client.db3.blobs("db3-1").upload(data: Self.bytes) }
        for action in [Self.failed, "sync_error"] {
            try await waitForOne(action, logged)
            XCTAssertEqual(Self.rows(logged, action).map { $0["user_ulid"] }, [.string("u-a")], action)
        }
    }

    func testTheQueueKeepsAnEventOnlyForTheUserItBelongsTo() async throws {
        let user = LockedBox<String?>("u-a")
        let queue = AnalyticsQueue(logger: Logger(level: .none, scope: "event-origin"), getUserId: { user.value })
        await queue.logEvent(AnalyticsEventInput(action: "test_own"), origin: "u-a")
        var buffered = await queue.bufferedEvents
        XCTAssertEqual(buffered.map { $0["user_ulid"] }, [.string("u-a")])

        user.value = nil
        await queue.logEvent(AnalyticsEventInput(action: "test_signed_out"), origin: "u-a")
        buffered = await queue.bufferedEvents
        XCTAssertEqual(buffered, [], "nobody is signed in: u-a's event is dropped")

        user.value = "u-b"
        await queue.logEvent(AnalyticsEventInput(action: "test_anonymous"), origin: nil)
        buffered = await queue.bufferedEvents
        XCTAssertEqual(
            buffered.map { $0["user_ulid"] }, [.string(AnalyticsQueue.unauthenticatedUser)],
            "an event of nobody's is not u-b's"
        )
    }

    // MARK: - The option

    func testBlobUploadsStartTurnsTheStartedEventOnAndOff() async throws {
        let server = try server()
        let (byDefault, loggedByDefault) = await client(server)
        _ = try await byDefault.db3.blobs("db3-1").upload(data: Self.bytes)
        try await waitForOne(Self.started, loggedByDefault)

        var config = AnalyticsAutoEventsConfig()
        config.blobUploadsStart = false
        let (off, loggedOff) = await client(server, config: config)
        _ = try await off.db3.blobs("db3-1").upload(data: Self.bytes)
        try await waitForOne(Self.succeeded, loggedOff)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(Self.rows(loggedOff, Self.started).count, 0)
    }
}

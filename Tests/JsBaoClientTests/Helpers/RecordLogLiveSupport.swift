import Foundation
import XCTest
@testable import JsBaoClient

extension TestContext {
    /// One of a record-log document's test routes:
    /// `POST /__test__/document/{appId}/{documentId}/{action}` with
    /// `X-Test-Auth` — `state`, `rotate`, `checkpoint`, `set-limits`,
    /// `drop-writer`, `fail-delivery` — the lever the JS live suites use.
    @discardableResult
    func documentTestRoute(
        appId: String, documentId: String, action: String, body: [String: Any] = [:]
    ) async throws -> [String: Any] {
        guard let url = URL(string: "\(TestConfig.httpUrl)/__test__/document/\(appId)/\(documentId)/\(action)") else {
            throw TestSetupError("bad test route URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(ProcessInfo.processInfo.environment["TEST_ADMIN_TOKEN"] ?? "local-test-secret", forHTTPHeaderField: "X-Test-Auth")
        request.setValue(TestConfig.globalAdminAppId, forHTTPHeaderField: "X-Global-Admin-App-Id")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        // A pooled connection the dev server closed while it sat idle fails the
        // next request on it with "the network connection was lost" before the
        // request is read. URLSession sends an idempotent method again on its
        // own but not a POST, so this sends it once more on a fresh connection.
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let error as URLError where error.code == .networkConnectionLost {
            (data, response) = try await URLSession.shared.data(for: request)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw TestSetupError("\(action) answered \(status): \(String(data: data, encoding: .utf8) ?? "")")
        }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// The room's authoritative rows of `model`, by id.
    func roomRows(appId: String, documentId: String, model: String, jwt: String) async throws -> [String: [String: Any]] {
        let answer = try await appRequest(
            method: "GET", appId: appId, path: "/documents/\(documentId)/records/\(model)?limit=200", body: nil, jwt: jwt
        )
        let items = (answer["items"] as? [[String: Any]]) ?? (answer["records"] as? [[String: Any]]) ?? []
        var rows: [String: [String: Any]] = [:]
        for item in items {
            if let id = item["id"] as? String { rows[id] = item }
        }
        return rows
    }
}

/// Create a db3 on `client` and subscribe until its room admits the caller.
/// The connection worker refuses every document frame from a socket that is
/// not its latest handshake under the client's connection id (#5092), and a
/// launch that races two connects can leave the client's live socket one
/// handshake behind for the rest of the session: each `record.open` is then
/// answered `DB3_ACCESS_REFUSED`, and a refused subscription stays refused.
/// So on that refusal this setup step reconnects, which makes the client's
/// socket the latest handshake, and starts over with a fresh db3, up to
/// `attempts` times. Any other error is thrown at once. For tests whose
/// subject is not the room's admission; refusals are proved by the db3
/// refusal suites.
func createAdmittedDb3(
    _ client: JsBaoClient, title: String, attempts: Int = 3,
    file: StaticString = #filePath, line: UInt = #line
) async throws -> (id: String, handle: Db3Subscription) {
    var lastRefusal: Error?
    for attempt in 0..<max(1, attempts) {
        if attempt > 0 {
            await client.wsManager.forceReconnect(origin: .caller)
            let dropDeadline = Date().addingTimeInterval(2)
            while client.isConnected, Date() < dropDeadline {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            try await waitForConnection(client: client, timeout: 15)
        }
        let created = try await client.db3.create(title: title)
        try await waitForCreateCommit(client, created.id, file: file, line: line)
        let handle = try client.db3.subscribe(created.id)
        do {
            try await handle.ready()
            return (created.id, handle)
        } catch let error as JsBaoError where error.code.rawValue == "DB3_ACCESS_REFUSED" {
            handle.dispose()
            lastRefusal = error
        }
    }
    throw lastRefusal ?? TestSetupError("no db3 was admitted")
}

/// Wait for a create to leave `pendingCreate`. On a timeout the failure names
/// what the client knows about the commit (its last error, the retry count, the
/// next attempt, whether networking is allowed and the socket is up), so a
/// stalled commit says why instead of only that it timed out.
func waitForCreateCommit(
    _ client: JsBaoClient, _ documentId: String, timeout: TimeInterval = 20,
    file: StaticString = #filePath, line: UInt = #line
) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if client.documentManager.getLocalMetadata(documentId)?.pendingCreate != true { return }
        try await Task.sleep(nanoseconds: 50_000_000)
    }
    let meta = client.documentManager.getLocalMetadata(documentId)
    guard meta?.pendingCreate == true else { return }
    XCTFail(
        "Timeout waiting for the create of \(documentId) to commit: "
            + "commitError=\(meta?.commitError?.message ?? "nil") "
            + "retries=\(meta?.commitRetryCount ?? 0) "
            + "nextAttemptAt=\(meta?.nextCommitAttemptAt ?? "nil") "
            + "networkingAllowed=\(client.networkingAllowed()) "
            + "connected=\(client.isConnected) "
            + "pendingCreates=\(client.documentManager.listPendingCreates())",
        file: file, line: line
    )
}

/// A live format-3 app: clients over their own databases, documents created
/// as `documentFormat: 3`, and what each client's store holds.
final class RecordLogLiveApp {
    let ctx: TestContext
    let app: TestApp
    let directory: String
    private(set) var clients: [JsBaoClient] = []
    private var consoleClient: JsBaoClient?

    init(ctx: TestContext, app: TestApp) throws {
        self.ctx = ctx
        self.app = app
        directory = NSTemporaryDirectory() + "rl-live-app-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }

    /// A file of this app's directory, for clients that share one store (one at a time).
    func file(_ name: String) -> String { directory + "/\(name).sqlite" }

    func client(
        _ name: String, models: [PrimitiveSchema], token: String? = nil, file: String? = nil, deviceIndexes: Db3DeviceIndexes = .all,
        staleWrites: Db3StaleWrites = .resend
    ) async throws -> JsBaoClient {
        let client = createTestClient(
            appId: app.appId, token: token ?? app.ownerJWT,
            storageConfig: .sqlite(directory: file ?? directory + "/\(name)-\(UUID().uuidString.prefix(4)).sqlite"), autoNetwork: true,
            deviceIndexes: deviceIndexes, staleWrites: staleWrites
        )
        client.registerModels(models)
        clients.append(client)
        _ = await client.waitForStorageReady()
        try await client.connect()
        try await waitForConnection(client: client, timeout: 10)
        return client
    }

    /// The app's operator (#6968): a connected client on the console token,
    /// for what no app user may do (buckets, a db3's sync, app and public
    /// access, another user's alias or access). One client, made on first use.
    func console() async throws -> JsBaoClient {
        if let consoleClient { return consoleClient }
        let made = try await client("console", models: [], token: app.consoleJWT)
        consoleClient = made
        return made
    }

    /// A client whose startup stops after binding the user of `token` (the
    /// owner by default) and before storage is ready, until `storageReadyHold`
    /// returns. Not waited for and not connected.
    func startingClient(
        _ name: String, models: [PrimitiveSchema], token: String? = nil, file: String? = nil,
        storageReadyHold: @escaping @Sendable () async -> Void
    ) -> JsBaoClient {
        let client = createTestClient(
            appId: app.appId, token: token ?? app.ownerJWT,
            storageConfig: .sqlite(directory: file ?? directory + "/\(name)-\(UUID().uuidString.prefix(4)).sqlite"), autoNetwork: true,
            storageReadyHoldForTest: storageReadyHold
        )
        client.registerModels(models)
        clients.append(client)
        return client
    }

    /// A client started with no session, over its own file. With
    /// `storageReadyHold` its startup stops after binding nobody and before
    /// storage is ready, until the hold returns; without one it is waited for
    /// until storage is ready. Not connected.
    func signedOutClient(
        _ name: String, models: [PrimitiveSchema], storageReadyHold: (@Sendable () async -> Void)? = nil
    ) async -> JsBaoClient {
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: TestConfig.httpUrl,
            wsUrl: TestConfig.wsUrl,
            appId: app.appId,
            token: nil,
            globalAdminAppId: TestConfig.globalAdminAppId,
            wsHeaders: ["X-Global-Admin-App-Id": TestConfig.globalAdminAppId],
            logLevel: .warn,
            storageConfig: .sqlite(directory: directory + "/\(name)-\(UUID().uuidString.prefix(4)).sqlite"),
            autoNetwork: true
        ), connectivityMonitor: nil, storageReadyHoldForTest: storageReadyHold)
        client.registerModels(models)
        clients.append(client)
        if storageReadyHold == nil { _ = await client.waitForStorageReady() }
        return client
    }

    @available(*, deprecated)
    func createDocument(_ client: JsBaoClient) async throws -> String {
        let created = try await client.createDocument(options: CreateDocumentOptions(title: "record log", documentFormat: 3))
        let documentId = try XCTUnwrap(created.metadata?["documentId"]?.stringValue)
        try await waitForCreateCommit(client, documentId)
        return documentId
    }

    @available(*, deprecated)
    func open(_ client: JsBaoClient, _ documentId: String) async throws {
        _ = try await client.openDocument(documentId, options: OpenDocumentOptions(waitForLoad: .network, enableNetworkSync: true))
        try await waitForSync(client: client, documentId: documentId, timeout: 30)
    }

    func member(_ client: JsBaoClient, _ documentId: String, _ model: String) throws -> DynamicModel {
        try XCTUnwrap(client.sharedModel(model)?.member(docId: documentId))
    }

    func binding(_ client: JsBaoClient, _ documentId: String) throws -> RecordLogDocumentBinding {
        try XCTUnwrap(client.recordLogBinding(documentId))
    }

    /// This client's writer's entries the room has not judged.
    func pending(_ client: JsBaoClient, _ documentId: String) throws -> [RecordLogPendingEntry] {
        let binding = try binding(client, documentId)
        return try binding.store.pendingOf(binding.writer)
    }

    /// Wait until this client holds no unjudged entry of its own writer.
    func settled(_ client: JsBaoClient, _ documentId: String, timeout: TimeInterval = 30) async throws {
        try await eventually(timeout: timeout, description: "\(documentId)'s entries to settle") {
            try self.pending(client, documentId).isEmpty
        }
    }

    func route(_ documentId: String, _ action: String, _ body: [String: Any] = [:]) async throws -> [String: Any] {
        try await ctx.documentTestRoute(appId: app.appId, documentId: documentId, action: action, body: body)
    }

    func roomRows(_ documentId: String, _ model: String) async throws -> [String: [String: Any]] {
        try await ctx.roomRows(appId: app.appId, documentId: documentId, model: model, jwt: app.ownerJWT)
    }

    func destroy() async {
        for client in clients { await client.destroy() }
        clients = []
        consoleClient = nil
        try? FileManager.default.removeItem(atPath: directory)
    }
}

/// #5000 — a live client's db3 commits, held. The client's
/// `documentManager.createRemoteDb3` (the hook that sends a pending db3
/// create's `POST db3`) is wrapped: each commit is recorded, waits until
/// `open()`, and is then forwarded to the original hook, which sends it to
/// the server. `failNext(_:)` makes the next forwarded commit throw that error
/// instead of being sent (once).
final class HeldDb3Commit: @unchecked Sendable {
    private let gate = RecordLogReceiptHarness.Gate()
    private let sent = LockedBox<[[String: JSONValue]]>([])
    private let failure = LockedBox<Error?>(nil)

    /// Every commit body the client handed the hook, in order.
    var bodies: [[String: JSONValue]] { sent.value }

    /// Let every held commit, and every later one, through to the server.
    func open() { gate.open() }

    /// Answer the next forwarded commit with `error`, sending nothing.
    func failNext(_ error: Error) { failure.value = error }

    fileprivate func record(_ body: JSONValue) { sent.withValue { $0.append(body.objectValue ?? [:]) } }
    fileprivate func waitOpen() async { await gate.wait() }
    fileprivate func takeFailure() -> Error? { failure.withValue { error in defer { error = nil }; return error } }
}

/// Hold `client`'s db3 commits until the answer's `open()` (see ``HeldDb3Commit``).
func heldDb3Commit(_ client: JsBaoClient) -> HeldDb3Commit {
    let held = HeldDb3Commit()
    let original = client.documentManager.createRemoteDb3
    client.documentManager.createRemoteDb3 = { body in
        held.record(body)
        await held.waitOpen()
        if let error = held.takeFailure() { throw error }
        guard let original else { throw JsBaoError(code: .unavailable, message: "no db3 commit hook") }
        return try await original(body)
    }
    return held
}

/// #5000 — `client.db3.create`, returning once the server has the db3. A
/// local-first create returns before its commit lands, so a test that reads
/// the server's copy right after one waits here. It asks
/// `client.db3.commitCreate(_:)` for the verdict: `created`, or
/// `not_pending` once the create is no longer pending (the commit landed
/// first), returns; `refused` throws; a transient failure waits for the
/// backoff's commit, until `timeout`.
func createdOnServer(
    _ client: JsBaoClient, title: String, type: String? = nil, tags: [String]? = nil, timeout: TimeInterval = 10
) async throws -> Db3Info {
    let info = try await client.db3.create(title: title, type: type, tags: tags)
    let verdict: Db3CommitResult?
    do {
        verdict = try await client.db3.commitCreate(info.id)
    } catch {
        verdict = nil
    }
    if verdict?.created == true { return info }
    if verdict?.refused == true {
        throw TestSetupError("the server refused \(info.id): \(verdict?.reason ?? "")")
    }
    let deadline = Date().addingTimeInterval(timeout)
    while try await client.db3.state(info.id).pendingCreate {
        guard Date() < deadline else { throw TestSetupError("timed out waiting for \(info.id) on the server (last: \(verdict.map { "\($0)" } ?? "none"))") }
        try await Task.sleep(nanoseconds: 100_000_000)
    }
    return info
}

import XCTest
@testable import JsBaoClient

/// #6597 — a logout whose only remaining documents are db3s logs no "close
/// sweep did not drain" warning.
///
/// The sweep closes each document without evicting it, and a db3 closed that
/// way keeps its store bound, so it stays connected to the shared models. The
/// logout's db3 release unbinds it right after, so it does not stay readable
/// and the warning has nothing to report. No server: each db3 lives only on
/// this device.
final class LogoutDb3SweepHermeticTests: XCTestCase {

    private var directories: [String] = []
    private var clients: [JsBaoClient] = []
    private var lines: ThreadSafeBox<[(LogLevel, String, String)]>!

    override func setUp() {
        super.setUp()
        let lines = ThreadSafeBox<[(LogLevel, String, String)]>([])
        self.lines = lines
        Logger.lineForTest = { level, scope, message in lines.mutate { $0.append((level, scope, message)) } }
    }

    override func tearDown() async throws {
        Logger.lineForTest = nil
        for client in clients { await client.destroy() }
        clients = []
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        try await super.tearDown()
    }

    static let note = PrimitiveSchema(
        name: "SweepNote",
        fields: ["id": FieldDescriptor(type: .id), "title": FieldDescriptor(type: .string)]
    )

    /// A client signed in as `user-a` over its own SQLite store, networking stopped.
    private func offlineClient() async throws -> JsBaoClient {
        let directory = NSTemporaryDirectory() + "/logout-db3-sweep-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: "http://127.0.0.1:1",
            wsUrl: "ws://127.0.0.1:1",
            appId: "logout-db3-sweep-6597",
            token: makeTestJwt(userId: "user-a"),
            logLevel: .warn,
            storageConfig: .sqlite(directory: directory + "/store.sqlite"),
            autoNetwork: false
        ))
        clients.append(client)
        _ = await client.waitForStorageReady()
        await client.goOffline()
        client.registerModels([Self.note])
        return client
    }

    private func createDb3(_ client: JsBaoClient, title: String) async throws -> String {
        try await Db3API(lifecycle: client._db3Lifecycle, transport: RecordingTransport(status: 500, json: "{}"), client: client)
            .create(title: title, localOnly: true).id
    }

    private var drainWarnings: [String] {
        lines.value.filter { $0.0 == .warn && $0.2.contains("did not drain") }.map(\.2)
    }

    func testALogoutLeavingOnlyDb3sLogsNoDrainWarning() async throws {
        for wipeLocal in [false, true] {
            lines.mutate { $0.removeAll() }
            let client = try await offlineClient()
            let first = try await createDb3(client, title: "Profile")
            let second = try await createDb3(client, title: "Household")
            let sub = try client.db3.subscribe(first)
            try await sub.ready()
            let shared = try XCTUnwrap(client.sharedModel("SweepNote"))
            XCTAssertTrue(
                Set([first, second]).isSubset(of: Set(shared.connectedDocIds)),
                "precondition: both db3s are connected to the shared models"
            )

            try await client.logout(wipeLocal: wipeLocal)
            sub.dispose()

            XCTAssertEqual(drainWarnings, [], "wipeLocal: \(wipeLocal) — the db3s the logout releases are not left open")
            XCTAssertTrue(shared.connectedDocIds.isEmpty, "wipeLocal: \(wipeLocal) — the release unbinds every db3")
        }
    }
}

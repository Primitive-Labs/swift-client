import XCTest
@testable import JsBaoClient

/// An agent session's db3 opens in a known-types build (#7200).
///
/// A session's db3 is of the platform type `primitive:agentSession`, which no
/// app declares. With `registerDb3Types` turning the setting on, a stored copy
/// of that type is not refused for its type and is not listed
/// `knownType == false`, while a copy of an app type the build does not
/// declare still throws `.db3TypeUnknownToClient`.
///
/// Hermetic: clients over their own SQLite stores, with no server.
final class KnownTypesPlatformHermeticTests: XCTestCase {

    private var directories: [String] = []
    private var clients: [JsBaoClient] = []

    override func tearDown() async throws {
        for client in clients { await client.destroy() }
        clients = []
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        try await super.tearDown()
    }

    private static let on = PrimitiveDb3Types(knownTypesOnly: true, types: [PrimitiveDb3Types.DeclaredType(name: "notes")])

    private func directory() throws -> String {
        let directory = NSTemporaryDirectory() + "/known-types-7200-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        return directory
    }

    /// A client signed in as `user-a` over the store in `directory`, with no server.
    private func client(_ directory: String) async throws -> JsBaoClient {
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: "http://127.0.0.1:1",
            wsUrl: "ws://127.0.0.1:1",
            appId: "known-types-7200",
            token: makeTestJwt(userId: "user-a"),
            logLevel: .none,
            storageConfig: .sqlite(directory: directory + "/store.sqlite"),
            autoNetwork: false
        ))
        clients.append(client)
        client.registerDb3Types(Self.on)
        _ = await client.waitForStorageReady()
        client.documentManager.createRemoteDocument = { _ in
            throw JsBaoError(code: .unavailable, message: "no server in this test")
        }
        return client
    }

    func testTheRegistryOpensTheAgentSessionTypeAndStillGuardsAppTypes() {
        let registry = Db3KnownTypeRegistry()
        registry.register(Self.on)
        XCTAssertTrue(registry.isKnown("primitive:agentSession"))
        XCTAssertTrue(registry.opens("session-7200", type: "primitive:agentSession"))
        XCTAssertTrue(registry.opens("notes-7200", type: "notes"))
        XCTAssertFalse(registry.isKnown("undeclared"))
        XCTAssertFalse(registry.opens("app-7200", type: "undeclared"))
    }

    func testAStoredAgentSessionCopyIsNotRefusedWhileAnUndeclaredAppTypeIs() async throws {
        let directory = try directory()
        let first = try await client(directory)
        let session = try await first.db3.create(title: "Session", type: "primitive:agentSession", allowUnknownType: true)
        let app = try await first.db3.create(title: "App", type: "undeclared", allowUnknownType: true)
        await first.destroy()
        clients.removeAll { $0 === first }

        // Another launch of the same build: neither db3 was let in on it.
        let second = try await client(directory)
        let sessionEntry = try await second.db3.stored().first { $0.id == session.id }
        // A listed copy names its type only beside `knownType == false`.
        XCTAssertNotNil(sessionEntry)
        XCTAssertNil(sessionEntry?.knownType, "the platform type is not listed as unknown")

        let opened = try second.db3.subscribe(session.id, options: Db3SubscribeOptions(readyTimeout: 0.5))
        do {
            try await opened.ready()
        } catch let error as JsBaoError {
            XCTAssertNotEqual(error.code, .db3TypeUnknownToClient)
        }
        opened.dispose()
        let state = try await second.db3.state(session.id)
        XCTAssertNotEqual(state.error?.code, "DB3_TYPE_UNKNOWN_TO_CLIENT")

        let refused = try second.db3.subscribe(app.id)
        do {
            try await refused.ready()
            XCTFail("expected a refusal")
        } catch let error as JsBaoError {
            XCTAssertEqual(error.code, .db3TypeUnknownToClient)
            XCTAssertEqual(error.details?["type"], .string("undeclared"))
        }
    }
}

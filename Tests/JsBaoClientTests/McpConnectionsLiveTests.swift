import XCTest
@testable import JsBaoClient

/// `client.mcp` against the dev server: a member lists and revokes their own
/// MCP connections, and nobody else's. The connection is one a console admin
/// makes, which needs no consent page; an `oauth` one differs only in the
/// values of its item, which `McpAPIHermeticTests` decodes.
final class McpConnectionsLiveTests: XCTestCase {
    private var ctx: TestContext!
    private var app: TestApp!
    private var clients: [JsBaoClient] = []

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        app = try await ctx.createTestApp(name: "swift-mcp-connections")
    }

    override func tearDown() async throws {
        for client in clients { await client.destroy() }
        clients = []
        await ctx?.cleanup()
    }

    // MARK: - Fixture

    private static let agentKey = "planner"

    /// An agent an outside assistant may use, with one scope.
    private func createAgent() async throws {
        try await ctx.adminPost("/admin/api/apps/\(app.appId)/prompts", body: [
            "accessRule": "true", "promptKey": Self.agentKey, "displayName": "Planner", "kind": "agent",
            "provider": "openrouter", "model": "anthropic/claude-sonnet-4.5", "temperature": 0, "maxTokens": 400,
            "systemPrompt": "Reply with the single word: ok.",
            "inputSchema": ["type": "object", "properties": ["plan": ["type": "string"]]],
            "agent": ["mcp": ["scopes": [["name": "read", "description": "Read your plans"]]]],
        ])
    }

    /// A connection a console admin makes for `member`; its id.
    private func connect(_ member: TestUser) async throws -> String {
        let answer = try await ctx.adminPost("/admin/api/apps/\(app.appId)/mcp/connections", body: [
            "userId": member.userId, "agent": Self.agentKey, "scopes": ["read"],
            "variables": ["plan": "summer"], "name": "Phone test",
        ])
        let connectionId = try XCTUnwrap(answer["connectionId"] as? String)
        XCTAssertFalse(connectionId.isEmpty)
        return connectionId
    }

    private func signedIn(_ user: TestUser) async throws -> JsBaoClient {
        let client = createTestClient(appId: app.appId, token: user.jwt)
        clients.append(client)
        try await client.connect()
        try await waitForConnection(client: client, timeout: 15)
        return client
    }

    /// The error `operation` throws, which must be an `HttpError`.
    private func refusal(
        file: StaticString = #filePath, line: UInt = #line, _ operation: () async throws -> Void
    ) async throws -> HttpError {
        do {
            try await operation()
        } catch let error as HttpError {
            return error
        }
        XCTFail("expected a refusal", file: file, line: line)
        throw TestSetupError("the call was not refused")
    }

    // MARK: - Tests

    func testAMemberListsAndRevokesTheirOwnConnectionsOnly() async throws {
        try await createAgent()
        let member = try await ctx.createTestUser(appId: app.appId)
        let other = try await ctx.createTestUser(appId: app.appId)
        let connectionId = try await connect(member)
        let mine = try await signedIn(member)
        let theirs = try await signedIn(other)

        // The member sees the connection, whole.
        let listed = try await mine.mcp.listConnections()
        XCTAssertEqual(listed.count, 1)
        let connection = try XCTUnwrap(listed.first)
        XCTAssertEqual(connection.connectionId, connectionId)
        XCTAssertEqual(connection.agent, Self.agentKey)
        XCTAssertEqual(connection.origin, .cli)
        XCTAssertNil(connection.clientId)
        XCTAssertEqual(connection.clientName, "Phone test")
        XCTAssertEqual(connection.scopes, ["read"])
        XCTAssertEqual(connection.variables, ["plan": .string("summer")])
        XCTAssertNotNil(connection.expiresAt)
        XCTAssertNil(connection.lastUsedAt)
        XCTAssertFalse(connection.createdAt.isEmpty)

        // Another member neither sees it nor can end it.
        let othersBefore = try await theirs.mcp.listConnections()
        XCTAssertEqual(othersBefore, [])
        let notTheirs = try await refusal { try await theirs.mcp.revokeConnection(connectionId: connectionId) }
        XCTAssertEqual(notTheirs.status, 404)
        XCTAssertEqual(notTheirs.serverCode, "MCP_CONNECTION_NOT_FOUND")
        let stillListed = try await mine.mcp.listConnections()
        XCTAssertEqual(stillListed.map(\.connectionId), [connectionId])

        // The member ends it, once.
        try await mine.mcp.revokeConnection(connectionId: connectionId)
        let afterRevoke = try await mine.mcp.listConnections()
        XCTAssertEqual(afterRevoke, [])
        let again = try await refusal { try await mine.mcp.revokeConnection(connectionId: connectionId) }
        XCTAssertEqual(again.status, 400)
        XCTAssertEqual(again.serverCode, "MCP_CONNECTION_ALREADY_REVOKED")

        // Neither client is left unusable by the refusals.
        let othersAfter = try await theirs.mcp.listConnections()
        XCTAssertEqual(othersAfter, [])
        let afterRefusal = try await mine.mcp.listConnections()
        XCTAssertEqual(afterRefusal, [])
    }

    /// A client with no token sends no `Authorization` header; its 401 goes
    /// through the production client's refresh path and reaches the caller.
    func testASignedOutClientIsRefused() async throws {
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: TestConfig.httpUrl,
            wsUrl: TestConfig.wsUrl,
            appId: app.appId,
            offline: false,
            globalAdminAppId: TestConfig.globalAdminAppId,
            wsHeaders: ["X-Global-Admin-App-Id": TestConfig.globalAdminAppId],
            logLevel: .warn,
            storageConfig: .memory,
            autoNetwork: false
        ))
        clients.append(client)
        let error = try await refusal { _ = try await client.mcp.listConnections() }
        XCTAssertEqual(error.status, 401)
    }
}

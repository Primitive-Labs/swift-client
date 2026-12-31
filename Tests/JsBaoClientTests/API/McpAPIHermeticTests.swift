import XCTest
@testable import JsBaoClient

/// `McpAPI` on a scripted transport: what each call puts on the wire, and how
/// the answers decode. The `oauth` item follows the route's declared schema;
/// the live suite (`McpConnectionsLiveTests`) can only make `cli` ones.
final class McpAPIHermeticTests: XCTestCase {

    private static let oauthItem = #"""
    {
      "connectionId": "01ARZ3NDEKTSV4RRFFQ69G5FAV",
      "agent": "planner",
      "origin": "oauth",
      "clientId": "https://assistant.example/client.json",
      "clientName": "Assistant",
      "scopes": ["read", "write"],
      "variables": { "household": { "id": "h1", "rooms": [1, "two", null] }, "limit": 2.5, "active": true },
      "expiresAt": null,
      "lastUsedAt": "2026-12-20T10:00:00.000Z",
      "createdAt": "2026-12-01T09:30:00.000Z"
    }
    """#

    private static let cliItem = #"""
    {
      "connectionId": "01ARZ3NDEKTSV4RRFFQ69G5FAA",
      "agent": "helper",
      "origin": "cli",
      "clientId": null,
      "clientName": "Phone test",
      "scopes": [],
      "variables": {},
      "expiresAt": "2027-01-01T00:00:00.000Z",
      "lastUsedAt": null,
      "createdAt": "2026-11-30T08:00:00.000Z"
    }
    """#

    private func list(_ body: String) async throws -> [McpConnectionInfo] {
        try await McpAPI(transport: RecordingTransport(json: body)).listConnections()
    }

    // MARK: - listConnections

    func testListConnectionsGetsTheMembersConnectionsInTheServersOrder() async throws {
        let transport = RecordingTransport(json: "{\"items\":[\(Self.oauthItem),\(Self.cliItem)],\"hasMore\":false}")

        let connections = try await McpAPI(transport: transport).listConnections()

        XCTAssertEqual(transport.calls.count, 1)
        XCTAssertEqual(transport.lastCall?.method, .get)
        XCTAssertEqual(transport.lastCall?.path, "/mcp/connections")
        XCTAssertNil(transport.lastCall?.body)

        XCTAssertEqual(connections.count, 2)
        let oauth = try XCTUnwrap(connections.first)
        XCTAssertEqual(oauth.connectionId, "01ARZ3NDEKTSV4RRFFQ69G5FAV")
        XCTAssertEqual(oauth.id, oauth.connectionId)
        XCTAssertEqual(oauth.agent, "planner")
        XCTAssertEqual(oauth.origin, .oauth)
        XCTAssertEqual(oauth.clientId, "https://assistant.example/client.json")
        XCTAssertEqual(oauth.clientName, "Assistant")
        XCTAssertEqual(oauth.scopes, ["read", "write"])
        XCTAssertNil(oauth.expiresAt)
        XCTAssertEqual(oauth.lastUsedAt, "2026-12-20T10:00:00.000Z")
        XCTAssertEqual(oauth.createdAt, "2026-12-01T09:30:00.000Z")

        let cli = try XCTUnwrap(connections.last)
        XCTAssertEqual(cli.connectionId, "01ARZ3NDEKTSV4RRFFQ69G5FAA")
        XCTAssertEqual(cli.agent, "helper")
        XCTAssertEqual(cli.origin, .cli)
        XCTAssertNil(cli.clientId)
        XCTAssertEqual(cli.clientName, "Phone test")
        XCTAssertEqual(cli.scopes, [])
        XCTAssertEqual(cli.variables, [:])
        XCTAssertEqual(cli.expiresAt, "2027-01-01T00:00:00.000Z")
        XCTAssertNil(cli.lastUsedAt)
        XCTAssertEqual(cli.createdAt, "2026-11-30T08:00:00.000Z")
    }

    func testVariablesKeepNestedJSONAndAnEmptyListIsEmpty() async throws {
        let connections = try await list("{\"items\":[\(Self.oauthItem)],\"hasMore\":false}")
        XCTAssertEqual(connections.first?.variables, [
            "household": .object(["id": .string("h1"), "rooms": .array([.number(1), .string("two"), .null])]),
            "limit": .number(2.5),
            "active": .bool(true),
        ])

        let none = try await list(#"{"items":[],"hasMore":false}"#)
        XCTAssertEqual(none, [])
    }

    func testAnUnknownOriginIsKeptAndDoesNotFailTheList() async throws {
        let future = Self.cliItem.replacingOccurrences(of: #""origin": "cli""#, with: #""origin": "future-kind""#)
        let connections = try await list("{\"items\":[\(Self.oauthItem),\(future),\(Self.cliItem)],\"hasMore\":false}")
        XCTAssertEqual(connections.map(\.origin), [.oauth, .unknown("future-kind"), .cli])
        XCTAssertEqual(connections.map(\.origin.rawValue), ["oauth", "future-kind", "cli"])
    }

    func testAListWithoutHasMoreOrWithExtraKeysDecodes() async throws {
        let bare = try await list("{\"items\":[\(Self.cliItem)]}")
        XCTAssertEqual(bare.map(\.clientName), ["Phone test"])

        let extended = Self.cliItem.replacingOccurrences(of: #""origin": "cli""#, with: #""origin": "cli", "added": { "later": 1 }"#)
        let extra = try await list("{\"items\":[\(extended)],\"hasMore\":false,\"total\":1}")
        XCTAssertEqual(extra, bare)
    }

    func testAnItemWithoutItsIdFailsTheListAsADecodingFailure() async throws {
        let partial = Self.cliItem.replacingOccurrences(of: #""connectionId": "01ARZ3NDEKTSV4RRFFQ69G5FAA","#, with: "")
        do {
            let connections = try await list("{\"items\":[\(partial)],\"hasMore\":false}")
            XCTFail("a partial item must not be returned: \(connections)")
        } catch let error as HttpError {
            XCTAssertEqual(error.serverCode, HttpError.decodingFailedCode)
        }
    }

    // MARK: - revokeConnection

    func testRevokeConnectionDeletesTheConnection() async throws {
        let transport = RecordingTransport(json: #"{"success":true}"#)
        try await McpAPI(transport: transport).revokeConnection(connectionId: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
        XCTAssertEqual(transport.calls.count, 1)
        XCTAssertEqual(transport.lastCall?.method, .delete)
        XCTAssertEqual(transport.lastCall?.path, "/mcp/connections/01ARZ3NDEKTSV4RRFFQ69G5FAV")
    }

    func testRevokeConnectionSendsTheIdAsOnePathSegment() async throws {
        let transport = RecordingTransport(json: #"{"success":true}"#)
        try await McpAPI(transport: transport).revokeConnection(connectionId: "a/b c%")
        XCTAssertEqual(transport.calls.map(\.path), ["/mcp/connections/a%2Fb%20c%25"])
    }

    func testRevokeConnectionRefusesAnIdThatNamesNoConnectionBeforeAnyRequest() async throws {
        let transport = RecordingTransport(json: #"{"success":true}"#)
        for id in ["", ".", ".."] {
            do {
                try await McpAPI(transport: transport).revokeConnection(connectionId: id)
                XCTFail("'\(id)' must be refused")
            } catch let error as JsBaoError {
                XCTAssertEqual(error.code, .invalidArgument, "'\(id)'")
            }
        }
        XCTAssertEqual(transport.calls.count, 0)
    }

    func testRevokeConnectionThrowsTheServersRefusal() async throws {
        let transport = RecordingTransport(
            status: 404,
            json: #"{"error":"No such connection","code":"MCP_CONNECTION_NOT_FOUND"}"#
        )
        do {
            try await McpAPI(transport: transport).revokeConnection(connectionId: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
            XCTFail("a 404 must throw")
        } catch let error as HttpError {
            XCTAssertEqual(error.status, 404)
            XCTAssertEqual(error.serverCode, "MCP_CONNECTION_NOT_FOUND")
        }
    }
}

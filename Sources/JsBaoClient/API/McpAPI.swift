import Foundation

// MARK: - McpAPI

/// The signed-in member's MCP connections, available as `client.mcp`: the
/// outside assistants that may use the app's agents as them. Use it for a
/// settings screen where members see what is connected and disconnect it.
///
/// ```swift
/// let connections = try await client.mcp.listConnections()
/// for connection in connections {
///     print("\(connection.clientName) can use \(connection.agent)")
/// }
/// ```
///
/// A refusal throws `HttpError` with the HTTP `status` and the server's code
/// in `serverCode`.
public final class McpAPI: @unchecked Sendable {
    private let transport: any Transport

    /// Designated initializer — the typed transport spine.
    public init(transport: any Transport) {
        self.transport = transport
    }

    /// The signed-in member's live connections in this app, newest first; at
    /// most 20. Never another member's.
    /// - Stability: beta
    public func listConnections() async throws -> [McpConnectionInfo] {
        let envelope: McpConnectionsEnvelope = try await transport.request(method: .get, path: "/mcp/connections")
        return envelope.items
    }

    /// End one of the signed-in member's connections. Its client is refused
    /// from its next request and must be approved again to reconnect.
    ///
    /// Throws `HttpError` with status 404 and `serverCode`
    /// `MCP_CONNECTION_NOT_FOUND` for an id that is not one of the member's,
    /// and 400 `MCP_CONNECTION_ALREADY_REVOKED` for one already revoked. An
    /// empty id, `.` or `..` throws `JsBaoError` `.invalidArgument` before any
    /// request is made.
    ///
    /// - Parameter connectionId: The `connectionId` of one of
    ///   ``listConnections()``'s answers.
    /// - Stability: beta
    public func revokeConnection(connectionId: String) async throws {
        guard !connectionId.isEmpty else {
            throw JsBaoError(
                code: .invalidArgument,
                message: "connectionId must not be empty",
                details: ["parameter": .string("connectionId")]
            )
        }
        let segment = try URLEncoding.pathSegment(connectionId, name: "connectionId")
        let _: SuccessResult = try await transport.request(method: .delete, path: "/mcp/connections/\(segment)")
    }
}

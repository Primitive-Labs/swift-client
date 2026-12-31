import Foundation

// MARK: - MCP connections: response models

/// How an MCP connection was made: `oauth` when the member approved it, `cli`
/// when a console admin made it. An origin this client does not know decodes
/// as `.unknown`.
public enum McpConnectionOrigin: RawRepresentable, Codable, Sendable, Hashable {
    /// The member approved the client on the app's consent page.
    case oauth
    /// A console admin made the connection for the member.
    case cli
    /// An origin this client does not know, as the server sent it.
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "oauth": self = .oauth
        case "cli": self = .cli
        default: self = .unknown(rawValue)
        }
    }

    /// The wire string.
    public var rawValue: String {
        switch self {
        case .oauth: return "oauth"
        case .cli: return "cli"
        case .unknown(let value): return value
        }
    }

    public init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// One of the signed-in member's MCP connections: a client, such as an outside
/// assistant, that may use one of the app's agents as them. Mirrors JS
/// `McpConnectionInfo`.
public struct McpConnectionInfo: Decodable, Sendable, Equatable, Identifiable {
    /// Pass it to ``McpAPI/revokeConnection(connectionId:)`` to end the
    /// connection.
    public let connectionId: String
    /// The agent's key.
    public let agent: String
    /// Whether the member approved the connection or a console admin made it.
    public let origin: McpConnectionOrigin
    /// The URL of the client's metadata document; `nil` on a `cli` connection.
    public let clientId: String?
    /// The client's own name for itself, or its host when it gives none.
    public let clientName: String
    /// The scopes granted, by name.
    public let scopes: [String]
    /// The agent's variables, fixed when the connection was made.
    public let variables: [String: JSONValue]
    /// When a `cli` connection ends, ISO 8601; `nil` on an `oauth` one, which
    /// lasts until it is revoked or unused for 90 days.
    public let expiresAt: String?
    /// The last use, to within an hour, ISO 8601; `nil` when never used.
    public let lastUsedAt: String?
    /// When the connection was made, ISO 8601.
    public let createdAt: String

    /// The `connectionId`.
    public var id: String { connectionId }
}

/// The list route's answer. It decodes `items` alone: the route answers every
/// live connection in one page.
struct McpConnectionsEnvelope: Decodable {
    let items: [McpConnectionInfo]
}

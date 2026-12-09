import Foundation

/// Why the client's WebSocket connection is off, so a `CONNECTION_DISABLED`
/// error can say so instead of guessing. Mirrors the JS client's
/// `ConnectionOffReason` (`src/client/internal/connectionOffReason.ts`).
enum ConnectionOffReason: Equatable, Sendable {
    /// The client holds no token, so there is nothing to connect as.
    case signedOut
    /// The app called `disconnect()` or `setShouldConnect(false)`.
    case turnedOffByApp
    /// Network mode is offline, or reachability was lost in `.auto`: the
    /// client paused the connection itself and resumes it when the network
    /// returns.
    case offline
    /// The server refused the token and the client stopped connecting; the
    /// token is still held. The value is the `auth-failed` reason emitted.
    case authFailed(String)

    /// The code `details["reason"]` carries — the same strings as JS.
    var code: String {
        switch self {
        case .signedOut: return "signed_out"
        case .turnedOffByApp: return "turned_off_by_app"
        case .offline: return "offline"
        case .authFailed: return "auth_failed"
        }
    }

    /// The `CONNECTION_DISABLED` message for this reason.
    var disabledMessage: String {
        let prefix = "Cannot sync document: WebSocket connection is disabled because"
        switch self {
        case .signedOut:
            return "\(prefix) the client is signed out (it holds no token). Sign in to connect."
        case .turnedOffByApp:
            return "\(prefix) the app turned it off (disconnect() or setShouldConnect(false)). "
                + "Call setShouldConnect(true) to connect again."
        case .offline:
            return "\(prefix) the client is offline (network mode or reachability). "
                + "It connects again when the network returns."
        case .authFailed(let reason):
            return "\(prefix) the server refused the client's token (\(reason)). "
                + "The client still holds the token; sign in again, or call setShouldConnect(true) to retry."
        }
    }

    /// `details` for the `CONNECTION_DISABLED` error.
    func errorDetails(documentId: String) -> [String: JSONValue] {
        var details: [String: JSONValue] = [
            "documentId": .string(documentId),
            "reason": .string(code),
        ]
        if case .authFailed(let reason) = self {
            details["authReason"] = .string(reason)
        }
        return details
    }
}

import Foundation
@testable import JsBaoClient

/// A `Transport` that records each call (method, path, body) and forwards it
/// unchanged to a real transport, answering with the real response (#6250).
///
/// It fabricates nothing: every answer is the server's, so a live suite can
/// assert what the client sent and how it read the server's real answer.
/// Wrap a client's `gatedTransport` to keep its offline gate.
final class ForwardingRecordingTransport: Transport, @unchecked Sendable {
    /// One call as it was sent, and the status the server answered (`nil`
    /// when the call threw before an answer, offline or unreachable).
    struct Call: Sendable {
        let method: HTTPMethod
        let path: String
        let body: Data?
        var status: Int?

        /// The body decoded as a JSON object, or nil.
        var jsonBody: [String: Any]? {
            guard let body else { return nil }
            return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        }
    }

    private let base: any Transport
    private let box = LockedBox([Call]())

    init(_ base: any Transport) {
        self.base = base
    }

    var calls: [Call] { box.value }

    /// The calls to a path containing `needle`.
    func calls(to needle: String) -> [Call] {
        box.value.filter { $0.path.contains(needle) }
    }

    func execute(method: HTTPMethod, path: String, body: Data?, options: RequestOptions?) async throws -> TransportResponse {
        let index = box.withValue { calls -> Int in
            calls.append(Call(method: method, path: path, body: body, status: nil))
            return calls.count - 1
        }
        let response = try await base.execute(method: method, path: path, body: body, options: options)
        box.withValue { $0[index].status = response.status }
        return response
    }
}

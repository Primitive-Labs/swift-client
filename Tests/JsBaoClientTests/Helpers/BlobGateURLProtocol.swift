import Foundation

/// The blob download boundary for the cache-rule suites (#6247): a
/// `URLProtocol` that records each request a session from
/// `makeBlobGateSession()` sends (method, URL, headers), answers it from a
/// scripted responder, and can hold the next request a predicate matches
/// until the test releases it with an answer of its choosing.
///
/// `BlobManager.read` and `prefetch` download on the manager's
/// `networkSession`; a manager built over this session sends them here.
/// State is static (the loading system makes a protocol instance per
/// request); suites call `reset()` in `setUp`.
final class BlobGateURLProtocol: URLProtocol {
    struct Captured: Sendable {
        let method: String
        let url: String
        let headers: [String: String]

        var ifNoneMatch: String? { headers["If-None-Match"] }
    }

    /// What a request is answered. `status == 0` fails it with a network error.
    struct Answer: Sendable {
        var status: Int
        var headers: [String: String] = [:]
        var body: Data = Data()

        static func ok(_ body: Data, etag: String? = nil) -> Answer {
            Answer(status: 200, headers: etag.map { ["ETag": $0] } ?? [:], body: body)
        }

        static let notModified = Answer(status: 304)
        static let networkError = Answer(status: 0)
        static func refusal(_ status: Int) -> Answer {
            Answer(status: status, headers: ["Content-Type": "application/json"], body: Data(#"{"error":"refused"}"#.utf8))
        }
    }

    /// One held request: `held` once a request reached it, answered by `release`.
    final class Gate: @unchecked Sendable {
        fileprivate let matches: @Sendable (Captured) -> Bool
        private let state = LockedBox<(held: Captured?, answer: Answer?)>((nil, nil))
        private let released = DispatchSemaphore(value: 0)

        fileprivate init(_ matches: @escaping @Sendable (Captured) -> Bool) {
            self.matches = matches
        }

        fileprivate func park(_ request: Captured) {
            state.withValue { $0.held = request }
        }

        fileprivate func waitForAnswer() -> Answer {
            released.wait()
            return state.value.answer ?? Answer(status: 500)
        }

        /// The request held here, once one is.
        var heldRequest: Captured? { state.value.held }

        /// Wait until a request is held here.
        func waitUntilHeld(timeout: TimeInterval = 5) async throws {
            let deadline = Date().addingTimeInterval(timeout)
            while state.value.held == nil {
                guard Date() < deadline else { throw URLError(.timedOut) }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }

        /// Answer the held request with `answer`.
        func release(_ answer: Answer) {
            state.withValue { $0.answer = answer }
            released.signal()
        }
    }

    private struct Script {
        var responder: @Sendable (Captured) -> Answer = { _ in Answer(status: 404) }
        var requests: [Captured] = []
        var gates: [Gate] = []
    }

    private static let script = LockedBox(Script())

    static func reset() {
        script.value = Script()
    }

    /// Answer every request that no gate holds with `responder`.
    static func respond(_ responder: @escaping @Sendable (Captured) -> Answer) {
        script.withValue { $0.responder = responder }
    }

    /// Hold the next request `matches` accepts.
    static func hold(_ matches: @escaping @Sendable (Captured) -> Bool = { _ in true }) -> Gate {
        let gate = Gate(matches)
        script.withValue { $0.gates.append(gate) }
        return gate
    }

    /// Every request sent since the last `reset()`, oldest first.
    static var requests: [Captured] { script.value.requests }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let captured = Captured(
            method: request.httpMethod ?? "GET", url: request.url?.absoluteString ?? "",
            headers: request.allHTTPHeaderFields ?? [:]
        )
        let (gate, responder) = Self.script.withValue { script -> (Gate?, @Sendable (Captured) -> Answer) in
            script.requests.append(captured)
            if let index = script.gates.firstIndex(where: { $0.matches(captured) }) {
                return (script.gates.remove(at: index), script.responder)
            }
            return (nil, script.responder)
        }
        guard let gate else {
            deliver(responder(captured))
            return
        }
        gate.park(captured)
        // The loading system keeps this instance until it finishes; the held
        // answer is delivered from a queue that waits for the release.
        let instance = HeldLoad(self)
        DispatchQueue.global().async {
            instance.protocolInstance.deliver(gate.waitForAnswer())
        }
    }

    fileprivate func deliver(_ answer: Answer) {
        guard answer.status > 0 else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        var headers = answer.headers
        if headers["Content-Length"] == nil { headers["Content-Length"] = "\(answer.body.count)" }
        let response = HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !answer.body.isEmpty { client?.urlProtocol(self, didLoad: answer.body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// A protocol instance handed to the queue that answers its held request.
private struct HeldLoad: @unchecked Sendable {
    let protocolInstance: BlobGateURLProtocol
    init(_ instance: BlobGateURLProtocol) { protocolInstance = instance }
}

/// A session whose every request reaches `BlobGateURLProtocol`.
func makeBlobGateSession() -> URLSession {
    makeStubSession(protocolClass: BlobGateURLProtocol.self)
}

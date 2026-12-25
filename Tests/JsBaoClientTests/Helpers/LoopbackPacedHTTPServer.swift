import Foundation
import Network

/// In-process HTTP/1.1 server that writes each answer in timed pieces, so a
/// test can hold back a response's body, or the end of its headers, over real
/// `URLSession` transport (#7028).
///
/// `LoopbackAPIServer` writes a whole answer at once. This one asks a script
/// for a list of `Piece`s per request and writes each after its delay, then
/// closes the connection (`Connection: close`), the same shape the other
/// loopback servers use. Every request it receives is recorded.
final class LoopbackPacedHTTPServer: @unchecked Sendable {
    /// One request as the server saw it.
    struct Request: Sendable {
        let method: String
        /// The path as it arrived, query included.
        let path: String
        /// Headers, names lower-cased.
        let headers: [String: String]

        func header(_ name: String) -> String? { headers[name.lowercased()] }
    }

    /// Bytes to write, after waiting `delayMs` from the previous piece.
    struct Piece: Sendable {
        let delayMs: Int
        let bytes: Data

        init(afterMs delayMs: Int = 0, _ text: String) {
            self.delayMs = delayMs
            self.bytes = Data(text.utf8)
        }
    }

    /// A whole answer in one piece: status, headers and body.
    static func answer(
        status: Int = 200,
        headers: [String: String] = [:],
        body: String = "{}"
    ) -> [Piece] {
        [Piece(head(status: status, headers: headers, bodyLength: body.utf8.count) + body)]
    }

    /// The status line and headers of an answer, ending with the blank line.
    static func head(status: Int, headers: [String: String] = [:], bodyLength: Int) -> String {
        var text = "HTTP/1.1 \(status) Status\r\n"
        if !headers.keys.contains(where: { $0.lowercased() == "content-type" }) {
            text += "Content-Type: application/json\r\n"
        }
        for (name, value) in headers.sorted(by: { $0.key < $1.key }) {
            text += "\(name): \(value)\r\n"
        }
        text += "Content-Length: \(bodyLength)\r\nConnection: close\r\n\r\n"
        return text
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "loopback-paced-http-server")
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var _requests: [Request] = []
    private let script: @Sendable (Request) -> [Piece]

    /// Every request received, in order.
    var requests: [Request] { lock.withLock { _requests } }

    private(set) var port: UInt16 = 0

    init(script: @escaping @Sendable (Request) -> [Piece]) throws {
        self.script = script
        listener = try NWListener.loopbackOnly()
    }

    /// Starts the listener and answers the base URL, `http://127.0.0.1:<port>`.
    func start() throws -> String {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.lock.withLock { self.connections.append(connection) }
            connection.start(queue: self.queue)
            self.read(connection, received: Data())
        }
        listener.start(queue: queue)
        if ready.wait(timeout: .now() + 5) == .timedOut {
            throw NSError(domain: "LoopbackPacedHTTPServer", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "listener did not become ready"])
        }
        port = listener.port?.rawValue ?? 0
        return "http://127.0.0.1:\(port)"
    }

    func stop() {
        listener.cancel()
        lock.withLock {
            for connection in connections { connection.cancel() }
            connections.removeAll()
        }
    }

    private func read(_ connection: NWConnection, received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            [weak self] chunk, _, isComplete, error in
            guard let self, error == nil else {
                connection.cancel()
                return
            }
            var buffer = received
            if let chunk { buffer.append(chunk) }
            guard let request = Self.parse(buffer) else {
                if isComplete { connection.cancel() } else { self.read(connection, received: buffer) }
                return
            }
            self.lock.withLock { self._requests.append(request) }
            self.write(self.script(request), on: connection)
        }
    }

    private func write(_ pieces: [Piece], on connection: NWConnection) {
        guard let first = pieces.first else {
            connection.cancel()
            return
        }
        let rest = Array(pieces.dropFirst())
        queue.asyncAfter(deadline: .now() + .milliseconds(first.delayMs)) { [weak self] in
            guard let server = self else {
                connection.cancel()
                return
            }
            connection.send(content: first.bytes, completion: .contentProcessed { _ in
                if rest.isEmpty {
                    connection.cancel()
                } else {
                    server.write(rest, on: connection)
                }
            })
        }
    }

    private static func parse(_ buffer: Data) -> Request? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)),
              let text = String(data: buffer[buffer.startIndex..<end.lowerBound], encoding: .utf8)
        else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let pieces = line.split(separator: ":", maxSplits: 1)
            guard pieces.count == 2 else { continue }
            headers[pieces[0].trimmingCharacters(in: .whitespaces).lowercased()] =
                pieces[1].trimmingCharacters(in: .whitespaces)
        }
        return Request(method: String(parts[0]), path: String(parts[1]), headers: headers)
    }
}

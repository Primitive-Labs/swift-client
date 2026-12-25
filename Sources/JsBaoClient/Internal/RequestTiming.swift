import Foundation

// Request timing (#7028): the `requestTiming` event the client emits for each
// request it sends to the app API and each request-shaped socket operation.
// A port of the JS client's `requestTiming.ts`; the parsing functions answer
// the same shared vectors (`tests/fixtures/request-timing-vectors-7028.json`).

/// The names the client's request-shaped socket operations are reported under.
enum ClientSocketOperation {
    static let channelSubscribe = "channel.subscribe"
    static let uploadUrl = "document.uploadUrl"
    static let stateVectorCheck = "document.stateVectorCheck"
}

// MARK: - Parsing

/// Split `text` on `separator` outside double quotes; nil when a quote is left open.
private func splitOutsideQuotes(_ text: String, _ separator: Character) -> [String]? {
    var parts: [String] = []
    var current = ""
    var quoted = false
    let characters = Array(text)
    var index = 0
    while index < characters.count {
        let character = characters[index]
        if quoted, character == "\\", index + 1 < characters.count {
            current.append(character)
            current.append(characters[index + 1])
            index += 2
            continue
        }
        if character == "\"" { quoted.toggle() }
        if character == separator, !quoted {
            parts.append(current)
            current = ""
        } else {
            current.append(character)
        }
        index += 1
    }
    if quoted { return nil }
    parts.append(current)
    return parts
}

private func jsTrim(_ text: some StringProtocol) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// JavaScript's `Number(string)`: whitespace trimmed, empty is 0, a decimal
/// literal or a `0x`/`0o`/`0b` integer; anything else (and an infinity) is nil.
private func jsNumber(_ raw: String) -> Double? {
    let text = jsTrim(raw)
    if text.isEmpty { return 0 }
    let scalars = Array(text.unicodeScalars)
    if scalars.count > 2, scalars[0] == "0" {
        let radix: Int?
        switch scalars[1] {
        case "x", "X": radix = 16
        case "o", "O": radix = 8
        case "b", "B": radix = 2
        default: radix = nil
        }
        if let radix {
            var value: Double = 0
            for scalar in scalars.dropFirst(2) {
                guard let digit = Int(String(scalar), radix: radix) else { return nil }
                value = value * Double(radix) + Double(digit)
            }
            return value
        }
    }
    // [+-]? (digits [. digits?] | . digits) ([eE] [+-]? digits)?
    var index = 0
    func digits() -> Int {
        let start = index
        while index < scalars.count, ("0"..."9").contains(scalars[index]) { index += 1 }
        return index - start
    }
    if index < scalars.count, scalars[index] == "+" || scalars[index] == "-" { index += 1 }
    let whole = digits()
    var fraction = 0
    if index < scalars.count, scalars[index] == "." {
        index += 1
        fraction = digits()
    }
    guard whole + fraction > 0 else { return nil }
    if index < scalars.count, scalars[index] == "e" || scalars[index] == "E" {
        index += 1
        if index < scalars.count, scalars[index] == "+" || scalars[index] == "-" { index += 1 }
        guard digits() > 0 else { return nil }
    }
    guard index == scalars.count, let value = Double(text), value.isFinite else { return nil }
    return value
}

/// A `Server-Timing` metric name: an HTTP token.
private func isTimingName(_ name: String) -> Bool {
    guard !name.isEmpty else { return false }
    return name.unicodeScalars.allSatisfy { scalar in
        switch scalar {
        case "0"..."9", "A"..."Z", "a"..."z": return true
        default: return "!#$%&'*+.^_`|~-".unicodeScalars.contains(scalar)
        }
    }
}

/// Each `Server-Timing` entry's `dur` by name (the first entry of a name
/// wins), or nil when the header is absent or holds no entry with a `dur`. A
/// quoted `desc` may hold commas.
func parseServerTiming(_ header: String?) -> [String: Double]? {
    guard let header, !jsTrim(header).isEmpty else { return nil }
    guard let entries = splitOutsideQuotes(header, ",") else { return nil }
    var out: [String: Double] = [:]
    for entry in entries {
        guard let params = splitOutsideQuotes(entry, ";") else { return nil }
        let name = jsTrim(params[0])
        guard isTimingName(name) else { continue }
        for param in params.dropFirst() {
            guard let equals = param.firstIndex(of: "="),
                  jsTrim(param[..<equals]).lowercased() == "dur" else { continue }
            var value = jsTrim(param[param.index(after: equals)...])
            if value.hasPrefix("\"") { value.removeFirst() }
            if value.hasSuffix("\"") { value.removeLast() }
            guard let number = jsNumber(value) else { continue }
            if out[name] == nil { out[name] = number }
            break
        }
    }
    return out.isEmpty ? nil : out
}

/// The id part of a `CF-Ray` value when it is 16 lowercase hex characters, else nil.
func rayId(of header: String?) -> String? {
    guard let header else { return nil }
    let id = header.components(separatedBy: "-").first ?? ""
    let isLowerHex = id.utf8.count == 16 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    return isLowerHex ? id : nil
}

private let routeMaxBytes = 160

/// The letters a ULID is written in (Crockford base32), either case.
private func isUlidLetter(_ byte: UInt8) -> Bool {
    switch byte {
    case 48...57: return true                        // 0-9
    case 65...90, 97...122:
        let upper = byte & ~0x20
        return upper != 73 && upper != 76 && upper != 79 && upper != 85  // not I, L, O, U
    default: return false
    }
}

private func isUuid(_ segment: [UInt8]) -> Bool {
    guard segment.count == 36 else { return false }
    for (index, byte) in segment.enumerated() {
        if [8, 13, 18, 23].contains(index) {
            if byte != 45 { return false }
        } else if !((48...57).contains(byte) || (97...102).contains(byte | 0x20)) {
            return false
        }
    }
    return true
}

/// A path as a route: the query and fragment dropped, and each id-shaped
/// segment (a ULID anywhere in it in either case, a UUID, a `psn_` id, all
/// digits, over 40 characters, or one the server's route grammar refuses)
/// replaced by `:id`. A route over 160 bytes is `(other)`.
func clientRoute(of path: String) -> String {
    let bare = String(path.prefix { $0 != "?" && $0 != "#" })
    let rooted = bare.hasPrefix("/") ? bare : "/" + bare
    let segments = rooted.components(separatedBy: "/").map { segment -> String in
        if segment.isEmpty || segment == ":id" { return segment }
        let bytes = Array(segment.utf8)
        // Printable ASCII only, and none of `?`, `#`, `@`, `%`.
        let grammar = bytes.allSatisfy { (0x21...0x7e).contains($0) && $0 != 0x3f && $0 != 0x23 && $0 != 0x40 && $0 != 0x25 }
        if !grammar { return ":id" }
        if isUuid(bytes) || segment.lowercased().hasPrefix("psn_")
            || bytes.allSatisfy({ (48...57).contains($0) }) || bytes.count > 40 {
            return ":id"
        }
        var out = ""
        var index = 0
        while index < bytes.count {
            if index + 26 <= bytes.count, bytes[index..<(index + 26)].allSatisfy(isUlidLetter) {
                out += ":id"
                index += 26
            } else {
                out.append(Character(Unicode.Scalar(bytes[index])))
                index += 1
            }
        }
        return out
    }
    let route = segments.joined(separator: "/")
    return route.utf8.count > routeMaxBytes ? "(other)" : route
}

// MARK: - Sessions

/// Which reporting session a timed call belongs to: the `AuthController`
/// identity epoch read together with the token the call carries, and whether
/// that snapshot named a signed-in user. The reporter queues a call only when
/// its epoch is still the current one.
struct ReportingSessionMark: Sendable, Equatable {
    let epoch: UInt64
    let signedIn: Bool

    /// The same session, marked so the reporter never queues it: for a call
    /// whose credentials no snapshot vouches for.
    var unreportable: ReportingSessionMark { ReportingSessionMark(epoch: epoch, signedIn: false) }
}

/// A token and the session it belongs to, read under one lock.
struct RequestCredentials: Sendable {
    let token: String?
    let mark: ReportingSessionMark
}

// MARK: - The timer

/// Times the client's app-API requests and hands each event over.
///
/// A request is timed when its URL is under `<apiUrl>/app/<appId>/api` on the
/// API's own origin; every other request (a signed URL on another origin, the
/// refresh proxy) is not, and emits nothing.
final class RequestTimer: Sendable {
    let slowThresholdMs: Double
    private let scheme: String?
    private let host: String?
    private let port: Int?
    private let roots: [String]
    private let now: @Sendable () -> Double
    private let onTiming: @Sendable (RequestTimingEvent, ReportingSessionMark) -> Void

    /// A monotonic clock in milliseconds.
    static func monotonicMs() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000
    }

    init(
        apiUrl: String,
        appId: String,
        slowThresholdMs: Double,
        now: @escaping @Sendable () -> Double = RequestTimer.monotonicMs,
        onTiming: @escaping @Sendable (RequestTimingEvent, ReportingSessionMark) -> Void
    ) {
        let base = URLComponents(string: apiUrl)
        scheme = base?.scheme?.lowercased()
        host = base?.host?.lowercased()
        port = Self.effectivePort(base)
        var basePath = base?.percentEncodedPath ?? ""
        while basePath.hasSuffix("/") { basePath.removeLast() }
        // `HttpClient` replaces the API URL's path; the other call sites
        // append to it. Either form is the app API.
        roots = Array(Set(["/app/\(appId)/api", "\(basePath)/app/\(appId)/api"]))
        self.slowThresholdMs = slowThresholdMs
        self.now = now
        self.onTiming = onTiming
    }

    private static func effectivePort(_ components: URLComponents?) -> Int? {
        if let port = components?.port { return port }
        switch components?.scheme?.lowercased() {
        case "https", "wss": return 443
        case "http", "ws": return 80
        default: return nil
        }
    }

    /// The path after the app-API prefix, percent-encoded and without its
    /// query, when `url` is under the prefix; else nil.
    func appApiPath(of url: URL?) -> String? {
        guard let url, let host,
              let target = URLComponents(url: url, resolvingAgainstBaseURL: true),
              target.scheme?.lowercased() == scheme,
              target.host?.lowercased() == host,
              Self.effectivePort(target) == port
        else { return nil }
        let path = target.percentEncodedPath
        for root in roots where path.hasPrefix(root + "/") {
            return String(path.dropFirst(root.count))
        }
        return nil
    }

    /// A probe for `request` when its URL is under the app API, else nil.
    func probe(for request: URLRequest, mark: ReportingSessionMark) -> RequestTimingProbe? {
        guard let path = appApiPath(of: request.url) else { return nil }
        return RequestTimingProbe(
            timer: self, mark: mark, method: (request.httpMethod ?? "GET").uppercased(), path: path, started: now()
        )
    }

    func elapsedMs(since started: Double) -> Double { max(0, now() - started) }

    /// Hand one event over. The receiver must not throw into the call.
    func deliver(_ event: RequestTimingEvent, _ mark: ReportingSessionMark) {
        onTiming(event, mark)
    }
}

/// What a call site hands `NetworkSession` so its request is timed.
struct RequestTiming: Sendable {
    let timer: RequestTimer
    let mark: ReportingSessionMark

    func probe(for request: URLRequest) -> RequestTimingProbe? {
        timer.probe(for: request, mark: mark)
    }
}

// MARK: - The probe

/// One timed HTTP attempt: started when it is made, finished exactly once —
/// with the response when it is handed to the client, or with the error when
/// the attempt failed before an answer.
///
/// It is also the per-task delegate `NetworkSession` runs a timed `data` call
/// with: Apple's stack calls the delegate's response callback once the head
/// (and the body's first bytes) have arrived, which is the instant the
/// duration ends; the body is collected from the data callbacks.
final class RequestTimingProbe: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let mark: ReportingSessionMark
    let method: String
    let path: String
    private let timer: RequestTimer
    private let started: Double

    private let lock = NSLock()
    private var finished = false
    // A timed data call's state, guarded by `lock`.
    private var response: URLResponse?
    private var body = Data()
    private var continuation: CheckedContinuation<(Data, URLResponse), Error>?

    init(timer: RequestTimer, mark: ReportingSessionMark, method: String, path: String, started: Double) {
        self.timer = timer
        self.mark = mark
        self.method = method
        self.path = path
        self.started = started
    }

    private func claim() -> Bool {
        lock.withLock {
            guard !finished else { return false }
            finished = true
            return true
        }
    }

    /// The response was handed to the client: emit its event, once.
    func finish(response: URLResponse) {
        guard claim() else { return }
        let durationMs = timer.elapsedMs(since: started)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode
        let serverTiming = parseServerTiming(http?.value(forHTTPHeaderField: "Server-Timing"))
        let serverMs = serverTiming?["total"]
        timer.deliver(RequestTimingEvent(
            transport: .http,
            method: method,
            path: path,
            route: clientRoute(of: path),
            durationMs: durationMs,
            status: status,
            ok: status.map { (200..<300).contains($0) } ?? false,
            serverMs: serverMs,
            networkMs: serverMs.map { max(0, durationMs - $0) },
            serverTiming: serverTiming,
            requestId: rayId(of: http?.value(forHTTPHeaderField: "CF-Ray")),
            slow: durationMs > timer.slowThresholdMs
        ), mark)
    }

    /// The attempt failed before an answer: emit an event with no status, once.
    func finish(error: Error) {
        guard claim() else { return }
        let durationMs = timer.elapsedMs(since: started)
        timer.deliver(RequestTimingEvent(
            transport: .http,
            method: method,
            path: path,
            route: clientRoute(of: path),
            durationMs: durationMs,
            status: nil,
            ok: false,
            serverMs: nil,
            networkMs: nil,
            serverTiming: nil,
            requestId: nil,
            slow: durationMs > timer.slowThresholdMs
        ), mark)
    }

    /// Run `task` (not yet resumed) with this probe as its delegate,
    /// answering what `URLSession.data(for:)` answers. `NetworkSession`
    /// makes the task, as it makes every `URLSession` call.
    func run(_ task: URLSessionDataTask) async throws -> (Data, URLResponse) {
        task.delegate = self
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock { self.continuation = continuation }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        lock.withLock {
            self.response = response
            body = Data()
            if response.expectedContentLength > 0 {
                body.reserveCapacity(Int(min(response.expectedContentLength, 64 * 1024 * 1024)))
            }
        }
        finish(response: response)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock { body.append(data) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (continuation, response, body) = lock.withLock {
            let taken = (self.continuation, self.response, self.body)
            self.continuation = nil
            self.body = Data()
            return taken
        }
        if let error {
            finish(error: error)
            continuation?.resume(throwing: error)
        } else if let response {
            finish(response: response)
            continuation?.resume(returning: (body, response))
        } else {
            let failure = URLError(.badServerResponse)
            finish(error: failure)
            continuation?.resume(throwing: failure)
        }
    }
}

extension RequestCredentials {
    /// The token in force and its reporting session, from one
    /// `AuthController.identity()` snapshot. Signed in means the snapshot has
    /// both a token and the user it names.
    static func current(_ auth: AuthController?) -> RequestCredentials {
        guard let identity = auth?.identity() else {
            return RequestCredentials(token: nil, mark: ReportingSessionMark(epoch: 0, signedIn: false))
        }
        return RequestCredentials(
            token: identity.token,
            mark: ReportingSessionMark(epoch: identity.epoch, signedIn: identity.token != nil && identity.userId != nil)
        )
    }
}

extension JsBaoClient {
    /// The timing for a request this client builds now: the reporting
    /// session is read before the request reads its token, so a user change
    /// in between leaves an older session on the call, which is then never
    /// reported under the new user.
    func currentRequestTiming() -> RequestTiming {
        RequestTiming(timer: requestTimer, mark: RequestCredentials.current(authController).mark)
    }
}

// MARK: - Socket operations

extension RequestTimer {
    /// A probe for a socket operation whose frame is being handed to the
    /// socket now, in the session `mark` names.
    func socketProbe(_ name: String, mark: ReportingSessionMark) -> SocketOperationProbe {
        let probe = SocketOperationProbe(timer: self, name: name)
        probe.sent(mark: mark)
        return probe
    }

    /// A probe for a socket operation whose frame waits to be sent: it times
    /// nothing until `sent(mark:)`.
    func pendingSocketProbe(_ name: String) -> SocketOperationProbe {
        SocketOperationProbe(timer: self, name: name)
    }
}

/// One request-shaped socket operation, timed from its frame's send until the
/// answering frame. Ends exactly once: `finish(ok:)` emits its `ws` event when
/// the frame was sent; `abandon()`, or a finish before `sent(mark:)` (the
/// frame never went out), emits nothing.
final class SocketOperationProbe: @unchecked Sendable {
    let name: String
    private let timer: RequestTimer
    private let lock = NSLock()
    private var ended = false
    private var started: Double?
    private var _mark: ReportingSessionMark?

    init(timer: RequestTimer, name: String) {
        self.timer = timer
        self.name = name
    }

    /// The session the frame was sent in; nil until it was sent.
    var mark: ReportingSessionMark? { lock.withLock { _mark } }

    /// The frame is being handed to the socket now, which was authenticated
    /// in the session `mark` names. Only the first call counts, and none
    /// after the probe ended.
    func sent(mark: ReportingSessionMark) {
        lock.withLock {
            guard !ended, started == nil else { return }
            started = RequestTimer.monotonicMs()
            _mark = mark
        }
    }

    private func claim() -> (started: Double, mark: ReportingSessionMark)? {
        lock.withLock {
            guard !ended else { return nil }
            ended = true
            guard let started, let _mark else { return nil }
            return (started, _mark)
        }
    }

    /// The operation settled: `ok` when the answering frame resolved it,
    /// false on a timeout, a refusal, a lost socket or a cancelled join.
    func finish(ok: Bool) {
        guard let (started, mark) = claim() else { return }
        let durationMs = max(0, RequestTimer.monotonicMs() - started)
        timer.deliver(RequestTimingEvent(
            transport: .ws,
            method: "WS",
            path: name,
            route: name,
            durationMs: durationMs,
            status: nil,
            ok: ok,
            serverMs: nil,
            networkMs: nil,
            serverTiming: nil,
            requestId: nil,
            slow: durationMs > timer.slowThresholdMs
        ), mark)
    }

    /// The frame was never sent: emit nothing.
    func abandon() {
        _ = claim()
    }
}

extension JsBaoClient {
    /// A probe for a socket operation whose frame is sent now on the open
    /// socket, in the session that socket was authenticated in.
    func startSocketProbe(_ name: String) -> SocketOperationProbe {
        requestTimer.socketProbe(name, mark: socketReportingMark.current)
    }

    /// A probe for a frame that waits behind others; `markSocketProbeSent`
    /// starts it where the frame is handed to the socket.
    func pendingSocketProbe(_ name: String) -> SocketOperationProbe {
        requestTimer.pendingSocketProbe(name)
    }

    func markSocketProbeSent(_ probe: SocketOperationProbe) {
        probe.sent(mark: socketReportingMark.current)
    }
}

/// The reporting session the socket's credentials belong to (#7028): set
/// from the same identity snapshot as the token the connection request
/// carries, and again when a token pushed in band is the one in force. A
/// socket still authenticated as a previous user keeps that user's (now
/// stale) session, so its operations are never reported under the new one.
final class SocketReportingMark: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ReportingSessionMark(epoch: 0, signedIn: false)

    var current: ReportingSessionMark { lock.withLock { value } }

    func set(_ mark: ReportingSessionMark) {
        lock.withLock { value = mark }
    }
}

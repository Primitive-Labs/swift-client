import Foundation

/// The one sender behind `client.blobBuckets.uploadSigned` and
/// `client.db3.uploadSigned`: a single credential-less `PUT` of the bytes to
/// a signed upload URL a server function minted. Mirrors the JS client's
/// `internal/signedUpload.ts`.
///
/// It asks the networking gate first and throws `.offline` before anything
/// is sent; refuses a string that is not an absolute http(s) URL; with
/// `requireBucket`, refuses a URL whose token names a db3. The request
/// carries `Content-Type`, the base64 SHA-256 of the bytes in
/// `X-Blob-Sha256` (the door requires it of an upload over 10 MB) and the
/// client's identity headers, never `Authorization`. It is never queued, retried or kept on the device, and
/// the URL (which is the credential) is never logged or put in an error.
final class SignedUploadSender: @unchecked Sendable {
    /// The one network call: `NetworkSession.data(for:)`.
    typealias Send = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    /// A test's wrapper around the network call: it receives the request and
    /// the real call, and may forward to it or answer on its own.
    typealias Intercept = @Sendable (URLRequest, Send) async throws -> (Data, URLResponse)

    /// The path a signed upload's errors name in place of the URL.
    static let path = "/blob-upload"

    private let offlineError: @Sendable (HTTPMethod, String) -> JsBaoError?
    private let applyIdentity: @Sendable (inout URLRequest) -> Void
    private let lock = NSLock()
    private var interceptForTest: Intercept?

    init(
        offlineError: @escaping @Sendable (HTTPMethod, String) -> JsBaoError?,
        applyIdentity: @escaping @Sendable (inout URLRequest) -> Void
    ) {
        self.offlineError = offlineError
        self.applyIdentity = applyIdentity
    }

    /// Gated by `transport` when it is the client's gated transport (one
    /// built without a client has no gate and sends ungated), with the
    /// identity headers `blobManager` applies to its downloads.
    convenience init(transport: any Transport, blobManager: BlobManager) {
        let gated = transport as? NetworkGatedTransport
        self.init(
            offlineError: { [weak gated] method, path in
                guard let gated else { return nil }
                do {
                    try gated.requireNetworking(method: method, path: path)
                    return nil
                } catch let error as JsBaoError {
                    return error
                } catch {
                    return JsBaoError(code: .offline, message: "Client is offline")
                }
            },
            applyIdentity: { [blobManager] request in blobManager.applyIdentityHeaders(to: &request) }
        )
    }

    /// Route each request through `intercept` from now on; `nil` restores the
    /// network call. Internal; never set in production code.
    func interceptSendForTest(_ intercept: Intercept?) {
        lock.withLock { interceptForTest = intercept }
    }

    /// Send `data` to `url` once and decode the door's answer as `T`.
    func upload<T: Decodable>(url: String, data: Data, contentType: String?, requireBucket: Bool) async throws -> T {
        if let error = offlineError(.put, Self.path) { throw error }
        guard let target = Self.httpURL(url) else {
            throw JsBaoError(
                code: .invalidArgument,
                message: "uploadSigned takes the absolute http(s) URL a signed upload mint answered"
            )
        }
        let token = Self.token(of: target)
        let payload = Self.payload(of: token)
        if requireBucket, Self.namesDb3(token: token, payload: payload) {
            throw JsBaoError(
                code: .invalidArgument,
                message: "This signed upload URL is for a db3, not a bucket: send it with client.db3.uploadSigned"
            )
        }
        var request = URLRequest(url: target)
        request.httpMethod = HTTPMethod.put.rawValue
        request.httpBody = data
        applyIdentity(&request)
        if let type = contentType ?? payload?.contentType {
            request.setValue(type, forHTTPHeaderField: "Content-Type")
        }
        request.setValue(hashSHA256Base64(data), forHTTPHeaderField: "X-Blob-Sha256")

        let send: Send = { try await NetworkSession.data(for: $0) }
        let body: Data
        let response: URLResponse
        do {
            if let intercept = lock.withLock({ interceptForTest }) {
                (body, response) = try await intercept(request, send)
            } else {
                (body, response) = try await send(request)
            }
        } catch let error as JsBaoNetworkError {
            throw JsBaoNetworkError(message: "Network request to \(Self.path) failed", urlErrorCode: error.urlErrorCode)
        }
        guard let http = response as? HTTPURLResponse else {
            throw JsBaoNetworkError(message: "Network request to \(Self.path) failed")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw HttpError.fromBytes(status: http.statusCode, message: "Signed upload refused", body: body)
        }
        return try JSONDecoder().decode(T.self, from: body)
    }

    // MARK: - The URL's token

    /// `url` when it is an absolute http or https URL with a host.
    static func httpURL(_ url: String) -> URL? {
        guard let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = parsed.host, !host.isEmpty else { return nil }
        return parsed
    }

    /// The path segment after `blob-upload`, or the second segment; "" when there is none.
    static func token(of url: URL) -> String {
        let parts = url.path.split(separator: "/").map(String.init)
        if let at = parts.firstIndex(of: "blob-upload"), at + 1 < parts.count { return parts[at + 1] }
        return parts.count > 1 ? parts[1] : ""
    }

    /// The fields of a token's payload the client reads.
    struct TokenPayload: Decodable, Sendable {
        let kind: String?
        let contentType: String?
    }

    /// A token's payload, decoded, or `nil` when it cannot be read.
    static func payload(of token: String) -> TokenPayload? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count > 1, !parts[1].isEmpty else { return nil }
        var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64) else { return nil }
        return try? JSONDecoder().decode(TokenPayload.self, from: data)
    }

    /// Whether a readable token names a db3: a `v2` token of kind `db3`, or a shipped `v1` token.
    static func namesDb3(token: String, payload: TokenPayload?) -> Bool {
        guard let payload else { return false }
        if token.hasPrefix("v1.") { return true }
        return payload.kind == "db3"
    }
}

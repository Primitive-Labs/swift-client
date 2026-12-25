import Foundation

/// The request header a db3 share link's key travels in.
let db3LinkKeyHeader = "X-Db3-Link-Key"

/// The parts of a db3 share link: the db3 it opens and its key.
/// - Stability: beta
public struct Db3LinkParts: Sendable, Equatable {
    /// The db3 the link opens.
    public let db3Id: String
    /// The link's key, 43 base64url characters.
    public let key: String
}

/// What `client.db3.useLink(_:)` answers: the db3 the link opens.
/// - Stability: beta
public struct Db3LinkUse: Sendable, Equatable {
    /// The db3 the link opens; subscribe to it and read it by this id.
    public let db3Id: String
}

/// Split a db3 share link (`<db3Id>.<key>`, as `setLinkAccess` and
/// `rotateLink` answer it) into the db3's id and the key. The key is always
/// the last 43 characters, so an id containing a dot parses too.
///
/// ```swift
/// let parts = try parseDb3Link(link)
/// print(parts.db3Id)
/// ```
///
/// - Parameter link: The link.
/// - Throws: `JsBaoError` `.invalidArgument` when the string is not a db3 share link.
/// - Stability: beta
public func parseDb3Link(_ link: String) throws -> Db3LinkParts {
    let characters = Array(link.utf8)
    if characters.count > 44, characters[characters.count - 44] == UInt8(ascii: ".") {
        let tail = characters[(characters.count - 43)...]
        if tail.allSatisfy(isBase64UrlCharacter) {
            return Db3LinkParts(
                db3Id: String(decoding: characters[..<(characters.count - 44)], as: UTF8.self),
                key: String(decoding: tail, as: UTF8.self)
            )
        }
    }
    throw JsBaoError(code: .invalidArgument, message: "parseDb3Link: not a db3 share link (expected `<db3Id>.<key>`)")
}

private func isBase64UrlCharacter(_ byte: UInt8) -> Bool {
    switch byte {
    case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
         UInt8(ascii: "-"), UInt8(ascii: "_"):
        return true
    default:
        return false
    }
}

/// The share-link keys a client presents, in memory only, one per db3.
///
/// Each key belongs to the user the client's credential named when it was
/// remembered, and is answered only while the credential names that same
/// user (`identity`, read at each send): a request never pairs one user's
/// credential with another user's key, and a key is forgotten once another
/// user is seen. A key remembered while no user was known belongs to the
/// first user seen after it. Every change of the client's identity settles
/// the store (``settle(_:)``): a key another user remembered is forgotten then,
/// whether or not its db3 is read again, so a return to that user never brings
/// it back. The key a db3's last `record.open` carried is noted, so a refusal
/// of that open forgets it: a dead link is presented once.
final class Db3LinkKeys: @unchecked Sendable {
    private struct Remembered {
        var key: String
        var owner: String?
    }

    private let lock = NSLock()
    private var keys: [String: Remembered] = [:]
    private var presented: [String: String] = [:]
    private let identity: @Sendable () -> String?

    /// - Parameter identity: The user the client's current credential names, or `nil`. Read at every send.
    init(identity: @escaping @Sendable () -> String?) {
        self.identity = identity
    }

    /// Remember `key` for `db3Id`, replacing any key it had, for the user the credential names now.
    func remember(_ db3Id: String, key: String) {
        let owner = identity()
        lock.withLock { keys[db3Id] = Remembered(key: key, owner: owner) }
    }

    /// Forget `db3Id`'s key; `true` when one was remembered.
    @discardableResult
    func forget(_ db3Id: String) -> Bool {
        lock.withLock {
            presented[db3Id] = nil
            return keys.removeValue(forKey: db3Id) != nil
        }
    }

    /// Forget every key (a sign-out).
    func clear() {
        lock.withLock {
            keys = [:]
            presented = [:]
        }
    }

    /// The client's identity changed to `userId` (`nil`: no user, as after
    /// `updateToken(nil)` or a rejected refresh): every key another user
    /// remembered is forgotten, and one remembered while no user was known
    /// becomes `userId`'s (the JS client's `settle`).
    func settle(_ userId: String?) {
        lock.withLock {
            for (db3Id, remembered) in keys {
                if let owner = remembered.owner {
                    if owner != userId {
                        keys[db3Id] = nil
                        presented[db3Id] = nil
                    }
                } else if let userId {
                    keys[db3Id] = Remembered(key: remembered.key, owner: userId)
                }
            }
        }
    }

    /// `db3Id`'s key, while the credential names the user it belongs to; otherwise `nil`.
    func key(for db3Id: String) -> String? {
        let user = identity()
        return lock.withLock {
            guard var remembered = keys[db3Id], let user else { return nil }
            if remembered.owner == nil {
                remembered.owner = user
                keys[db3Id] = remembered
            }
            guard remembered.owner == user else {
                keys[db3Id] = nil
                presented[db3Id] = nil
                return nil
            }
            return remembered.key
        }
    }

    /// The header carrying `db3Id`'s key (see ``key(for:)``), or none.
    func headers(for db3Id: String) -> [String: String] {
        key(for: db3Id).map { [db3LinkKeyHeader: $0] } ?? [:]
    }

    /// The header for the db3 an app-API `path` names (`/db3/<id>` or below it), or none.
    func headers(forPath path: String) -> [String: String] {
        Self.db3Id(ofPath: path).map { headers(for: $0) } ?? [:]
    }

    /// The db3 an app-API path names when it is `/db3/<id>` or below it, decoded, or `nil`.
    static func db3Id(ofPath path: String) -> String? {
        guard path.hasPrefix("/db3/") else { return nil }
        let rest = path.dropFirst("/db3/".count)
        let segment = rest.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        guard !segment.isEmpty else { return nil }
        // A route that names no single db3 (`/db3/records/parallel`) matches
        // too; no key is ever remembered under such a segment.
        return String(segment).removingPercentEncoding
    }

    /// `frame` as it goes out on the socket: a `record.open` carries the key
    /// remembered for its db3, and the key it carried is noted. Called as the
    /// frame is dispatched, not when it is queued, so the key is the one the
    /// identity in force at the send may present.
    func outgoing(_ frame: [String: JSONValue]) -> [String: JSONValue] {
        guard frame["type"]?.stringValue == "record.open", let db3Id = frame["documentId"]?.stringValue else { return frame }
        guard let key = key(for: db3Id) else {
            lock.withLock { presented[db3Id] = nil }
            return frame
        }
        lock.withLock { presented[db3Id] = key }
        var sent = frame
        sent["linkKey"] = .string(key)
        return sent
    }

    /// The room refused `db3Id`'s open for access: the key that open
    /// presented is forgotten, unless another was remembered since.
    func openRefused(_ db3Id: String) {
        lock.withLock {
            guard let shown = presented.removeValue(forKey: db3Id), keys[db3Id]?.key == shown else { return }
            keys[db3Id] = nil
        }
    }
}

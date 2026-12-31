import Foundation

/// Whether this client's storage can host a record-log document, and the
/// refusal when it cannot. The `Format2` name and the
/// `FORMAT2_STORAGE_UNAVAILABLE` code are kept from the large-document format
/// this was built for, which is no longer served.
public enum Format2Storage {

    /// Why a record-log document cannot be stored here. The JS client's
    /// `Format2StorageUnavailableError` reasons, verbatim.
    public enum Reason: String, Sendable {
        /// The provider keeps nothing on disk, so the document could not
        /// outlive the session — and a record-log document IS its local store.
        case notPersistent = "not-persistent"
        /// The device has no room for it.
        case overQuota = "over-quota"
    }

    /// The typed refusal.
    public static func unavailable(reason: Reason, documentId: String? = nil) -> JsBaoError {
        var details: [String: JSONValue] = ["reason": .string(reason.rawValue)]
        if let documentId { details["documentId"] = .string(documentId) }
        return JsBaoError(
            code: .format2StorageUnavailable,
            message: message(for: reason),
            details: details
        )
    }

    /// The refusal of a record-log bind made while no user is known: each
    /// user's db3s live in a store of their own, and with nobody signed in
    /// (or known offline) there is no store to bind in.
    static func noKnownUser(documentId: String? = nil) -> JsBaoError {
        var details: [String: JSONValue] = ["reason": "no-user"]
        if let documentId { details["documentId"] = .string(documentId) }
        return JsBaoError(
            code: .format2StorageUnavailable,
            message: "A record-log document is kept in the store of the user it was opened for, and no user is signed in.",
            details: details
        )
    }

    /// The refusal of a record-log store asked for once the client was
    /// destroyed, whose stores are closed and stay closed.
    static func clientDestroyed() -> JsBaoError {
        JsBaoError(
            code: .format2StorageUnavailable,
            message: "The client was destroyed; its record-log stores are closed.",
            details: ["reason": "client-destroyed"]
        )
    }

    /// The record-store host for a provider, or the typed refusal.
    ///
    /// The capability is a CONFORMANCE, not a probe: a provider that cannot
    /// host a record-log document does not implement ``Format2SqlHost``, so the
    /// question is answered by the type system and there is no runtime state
    /// that could answer it differently on the second call.
    ///
    /// Called from `openDocument` BEFORE any frame goes out, so an app that
    /// configured `.memory` storage and opened a record-log document is told what
    /// is wrong instead of being connected to a document it cannot store.
    public static func host(
        for provider: any StorageProvider,
        documentId: String? = nil
    ) throws -> any Format2SqlHost {
        guard let host = provider as? any Format2SqlHost else {
            throw unavailable(reason: .notPersistent, documentId: documentId)
        }
        return host
    }

    private static func message(for reason: Reason) -> String {
        switch reason {
        case .notPersistent:
            return "A record-log document needs persistent on-device storage. "
                + "Configure the client with `.sqlite` storage — an in-memory "
                + "provider cannot hold one, because a record-log document IS its local store."
        case .overQuota:
            return "There is not enough room on this device for this document."
        }
    }
}

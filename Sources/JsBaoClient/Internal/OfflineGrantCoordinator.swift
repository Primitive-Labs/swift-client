import Foundation

/// What the clients of one app share about the offline grant in this process.
/// They all keep it in the same Keychain item (`service`), so whether the
/// grant changed, and whose turn it is to change it, cannot be known by one
/// `AuthController` alone (#7621).
///
/// Two guards, for two lengths of work:
///
/// - `withRevision` is a lock held for the check of the revision and the
///   Keychain write that follows from it. Taken with a controller's own lock
///   held, never the other way round; nothing in it calls back out.
/// - `exclusively` queues whole changes, the Keychain item together with the
///   offline store's copy of it, which is written across `await`s. One change
///   ends before the next begins, so a copy is never written, or put back,
///   over the copy of a grant that came later.
///
/// Another process (two running copies of a Mac app) shares the Keychain
/// item but not this.
final class OfflineGrantCoordinator: @unchecked Sendable {
    /// What the Keychain holds, as a change left it or a read found it.
    enum KnownGrant: Sendable {
        case grant(StoredGrantSummary)
        /// No grant, or one no unlock can open.
        case nothingUsable
    }

    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var registry: [String: OfflineGrantCoordinator] = [:]

    /// The one coordinator of the grant store named `service`.
    static func shared(service: String) -> OfflineGrantCoordinator {
        registryLock.withLock {
            if let existing = registry[service] { return existing }
            let made = OfflineGrantCoordinator()
            registry[service] = made
            return made
        }
    }

    #if DEBUG
    /// The next client made for `service` starts as in a new process, knowing
    /// nothing of the stored grant.
    static func forgetForTesting(service: String) {
        registryLock.withLock { registry[service] = nil }
    }
    #endif

    private init() {}

    private let revisionLock = NSLock()
    private var currentRevision: UInt64 = 0
    private var knownGrant: KnownGrant?

    /// Advanced by every change of the stored grant.
    var revision: UInt64 { revisionLock.withLock { currentRevision } }

    /// What the last change, or a later read of the Keychain, showed it to
    /// hold; `nil` until a client here changed or read the grant. It outranks
    /// any offline store's copy: clients of the app may keep different stores,
    /// and a change writes only one of them.
    var known: KnownGrant? { revisionLock.withLock { knownGrant } }

    /// Record what a read of the Keychain begun at `revision` found, or an
    /// unlock found out about it, unless the grant changed since.
    func noteRead(_ grant: KnownGrant, at revision: UInt64) {
        revisionLock.withLock {
            if currentRevision == revision { knownGrant = grant }
        }
    }

    /// Run `body` with the revision held still. A body that changes the
    /// stored grant returns what it left, which advances the revision; one that
    /// changed nothing returns `nil`. Answers whether it changed.
    @discardableResult
    func withRevision(_ body: (_ revision: UInt64) throws -> KnownGrant?) rethrows -> Bool {
        try revisionLock.withLock {
            guard let change = try body(currentRevision) else { return false }
            currentRevision &+= 1
            knownGrant = change
            return true
        }
    }

    private let turnLock = NSLock()
    private var changing = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// Run `change` after every change begun before it ended, and before any
    /// later one starts. Not reentrant: `change` does local storage work only,
    /// never a request, a prompt or a callback into the app.
    func exclusively<T: Sendable>(_ change: () async throws -> T) async rethrows -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let free = turnLock.withLock { () -> Bool in
                guard changing else {
                    changing = true
                    return true
                }
                waiting.append(continuation)
                return false
            }
            if free { continuation.resume() }
        }
        defer {
            // The turn passes straight to the next in line.
            let next = turnLock.withLock { () -> CheckedContinuation<Void, Never>? in
                guard !waiting.isEmpty else {
                    changing = false
                    return nil
                }
                return waiting.removeFirst()
            }
            next?.resume()
        }
        return try await change()
    }
}

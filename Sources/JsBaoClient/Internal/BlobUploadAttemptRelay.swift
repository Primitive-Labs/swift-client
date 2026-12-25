import Foundation

/// Forwards attempt starts to the client's auto-events. The blob manager is
/// built before the client can be referenced, so the handler is set later.
final class BlobUploadAttemptRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var _handler: (@Sendable (BlobUploadAttemptStart) -> Void)?

    var handler: (@Sendable (BlobUploadAttemptStart) -> Void)? {
        get { lock.withLock { _handler } }
        set { lock.withLock { _handler = newValue } }
    }
}

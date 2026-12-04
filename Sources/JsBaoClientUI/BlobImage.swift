@_spi(JsBaoClientUI) import JsBaoClient
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Where a `BlobImage` load stands, as `AsyncImagePhase` is for `AsyncImage`.
public enum BlobImagePhase {
    /// Not loaded yet, or loading.
    case empty
    /// The blob, decoded as an image.
    case success(Image)
    /// The load failed: the error `read` threw (`JsBaoError` `.offline` with
    /// no local copy while offline, `HttpError` for a refusal), or
    /// `JsBaoError` `.invalidArgument` for bytes that are not an image.
    case failure(any Error)

    /// The image, in the `.success` phase.
    public var image: Image? {
        if case .success(let image) = self { return image }
        return nil
    }

    /// The error, in the `.failure` phase.
    public var error: (any Error)? {
        if case .failure(let error) = self { return error }
        return nil
    }
}

/// A db3 or bucket blob shown as an image, as `AsyncImage` shows a URL.
///
/// It loads through `blobs.read(blobId:)`, so the request carries the
/// signed-in user's auth, a local copy is shown without a request, and while
/// the client is offline with no local copy the load fails with
/// `JsBaoError` `.offline`. The load restarts when the client, the db3 or
/// bucket, or the blob changes.
///
/// ```swift
/// BlobImage(client.db3.blobs(db3Id), blobId: blobId) { image in
///     image.resizable().scaledToFit()
/// } placeholder: {
///     ProgressView()
/// }
/// BlobImage(client.blobBuckets.blobs("avatars"), blobId: avatarId)
/// ```
public struct BlobImage<Content: View>: View {
    private let source: BlobImageSource
    private let blobId: String
    private let content: (BlobImagePhase) -> Content
    /// The plain form shows a placeholder of its own until the image loads.
    private let showsPlaceholder: Bool
    @StateObject private var loader = BlobImageLoader()

    /// The image, or a plain placeholder while it loads or when it fails.
    /// - Parameters:
    ///   - blobs: The db3's blobs, `client.db3.blobs(db3Id)`.
    ///   - blobId: The blob.
    public init(_ blobs: Db3BlobContext, blobId: String) where Content == Image {
        self.source = .db3(blobs)
        self.blobId = blobId
        self.content = { phase in phase.image ?? Image(systemName: "photo") }
        self.showsPlaceholder = true
    }

    /// The image through `content`, and `placeholder` while it loads or when it fails.
    /// - Parameters:
    ///   - blobs: The db3's blobs, `client.db3.blobs(db3Id)`.
    ///   - blobId: The blob.
    ///   - content: The view for the loaded image.
    ///   - placeholder: The view until then, and on failure.
    public init<I: View, P: View>(
        _ blobs: Db3BlobContext,
        blobId: String,
        @ViewBuilder content: @escaping (Image) -> I,
        @ViewBuilder placeholder: @escaping () -> P
    ) where Content == _ConditionalContent<I, P> {
        self.source = .db3(blobs)
        self.blobId = blobId
        self.content = { phase in
            Self.conditional(phase.image, content: content, placeholder: placeholder)
        }
        self.showsPlaceholder = false
    }

    /// A view for each phase of the load.
    /// - Parameters:
    ///   - blobs: The db3's blobs, `client.db3.blobs(db3Id)`.
    ///   - blobId: The blob.
    ///   - content: The view for a phase.
    public init(
        _ blobs: Db3BlobContext,
        blobId: String,
        @ViewBuilder content: @escaping (BlobImagePhase) -> Content
    ) {
        self.source = .db3(blobs)
        self.blobId = blobId
        self.content = content
        self.showsPlaceholder = false
    }

    /// A bucket's image, or a plain placeholder while it loads or when it fails.
    /// - Parameters:
    ///   - blobs: The bucket's blobs, `client.blobBuckets.blobs(bucket)`.
    ///   - blobId: The blob.
    public init(_ blobs: BucketBlobContext, blobId: String) where Content == Image {
        self.source = .bucket(blobs)
        self.blobId = blobId
        self.content = { phase in phase.image ?? Image(systemName: "photo") }
        self.showsPlaceholder = true
    }

    /// A bucket's image through `content`, and `placeholder` while it loads or when it fails.
    /// - Parameters:
    ///   - blobs: The bucket's blobs, `client.blobBuckets.blobs(bucket)`.
    ///   - blobId: The blob.
    ///   - content: The view for the loaded image.
    ///   - placeholder: The view until then, and on failure.
    public init<I: View, P: View>(
        _ blobs: BucketBlobContext,
        blobId: String,
        @ViewBuilder content: @escaping (Image) -> I,
        @ViewBuilder placeholder: @escaping () -> P
    ) where Content == _ConditionalContent<I, P> {
        self.source = .bucket(blobs)
        self.blobId = blobId
        self.content = { phase in
            Self.conditional(phase.image, content: content, placeholder: placeholder)
        }
        self.showsPlaceholder = false
    }

    /// A view for each phase of a bucket blob's load.
    /// - Parameters:
    ///   - blobs: The bucket's blobs, `client.blobBuckets.blobs(bucket)`.
    ///   - blobId: The blob.
    ///   - content: The view for a phase.
    public init(
        _ blobs: BucketBlobContext,
        blobId: String,
        @ViewBuilder content: @escaping (BlobImagePhase) -> Content
    ) {
        self.source = .bucket(blobs)
        self.blobId = blobId
        self.content = content
        self.showsPlaceholder = false
    }

    /// The view for the current phase.
    public var body: some View {
        Group {
            if showsPlaceholder, loader.phase.image == nil {
                Color.secondary.opacity(0.15)
            } else {
                content(loader.phase)
            }
        }
        .task(id: BlobImageLoadKey(source, blobId: blobId)) { [loader, source, blobId] in
            await loader.load(source, blobId: blobId)
        }
    }

    @ViewBuilder
    private static func conditional<I: View, P: View>(
        _ image: Image?, content: (Image) -> I, placeholder: () -> P
    ) -> _ConditionalContent<I, P> {
        if let image {
            content(image)
        } else {
            placeholder()
        }
    }
}

/// Where a `BlobImage` reads from: a db3's blobs or a bucket's.
enum BlobImageSource: Sendable {
    case db3(Db3BlobContext)
    case bucket(BucketBlobContext)

    func read(blobId: String) async throws -> Data {
        switch self {
        case .db3(let blobs): return try await blobs.read(blobId: blobId)
        case .bucket(let blobs): return try await blobs.read(blobId: blobId)
        }
    }
}

/// What a `BlobImage` load is of: the client behind the context, the kind
/// and id of the container (a db3 or a bucket), and the blob. A change of
/// any of them restarts the load.
struct BlobImageLoadKey: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case db3
        case bucket
    }

    let client: ObjectIdentifier
    let kind: Kind
    let containerId: String
    let blobId: String

    init(_ blobs: Db3BlobContext, blobId: String) {
        self.init(.db3(blobs), blobId: blobId)
    }

    init(_ blobs: BucketBlobContext, blobId: String) {
        self.init(.bucket(blobs), blobId: blobId)
    }

    init(_ source: BlobImageSource, blobId: String) {
        switch source {
        case .db3(let blobs):
            (client, kind, containerId) = (blobs.backingClientIdentity, .db3, blobs.db3Id)
        case .bucket(let blobs):
            (client, kind, containerId) = (blobs.backingClientIdentity, .bucket, blobs.bucket)
        }
        self.blobId = blobId
    }
}

/// Loads a `BlobImage`'s blob and publishes its phase.
@MainActor
final class BlobImageLoader: ObservableObject {
    @Published private(set) var phase: BlobImagePhase = .empty
    /// The load the phase belongs to.
    private(set) var loadedKey: BlobImageLoadKey?

    /// Read a db3's blob and publish the result.
    func load(_ blobs: Db3BlobContext, blobId: String) async {
        await load(.db3(blobs), blobId: blobId)
    }

    /// Read a bucket's blob and publish the result.
    func load(_ blobs: BucketBlobContext, blobId: String) async {
        await load(.bucket(blobs), blobId: blobId)
    }

    /// Read the blob and publish the result. A load of a new key shows
    /// `.empty` until it ends; a cancelled load publishes nothing.
    func load(_ source: BlobImageSource, blobId: String) async {
        guard !Task.isCancelled else { return }
        let key = BlobImageLoadKey(source, blobId: blobId)
        if key != loadedKey {
            loadedKey = key
            phase = .empty
        }
        let result: BlobImagePhase
        do {
            let data = try await source.read(blobId: blobId)
            if let image = Self.image(from: data) {
                result = .success(image)
            } else {
                result = .failure(JsBaoError(code: .invalidArgument, message: "Blob \(blobId) is not an image"))
            }
        } catch {
            result = .failure(error)
        }
        guard !Task.isCancelled, loadedKey == key else { return }
        phase = result
    }

    private static func image(from data: Data) -> Image? {
        #if canImport(UIKit)
        guard let image = UIImage(data: data) else { return nil }
        return Image(uiImage: image)
        #elseif canImport(AppKit)
        guard let image = NSImage(data: data) else { return nil }
        return Image(nsImage: image)
        #else
        return nil
        #endif
    }
}

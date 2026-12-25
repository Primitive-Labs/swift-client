import Foundation
import CryptoKit

/// Manages blob upload/download with queue, caching, and SHA256 hashing.
///
/// An `actor` since #2172 (the follow-up split out of #1993 Phase D). What used
/// to be one `NSLock` guarding the upload queue, the memory blob cache, the
/// concurrency setting and the coalesced queue timer is actor isolation; the
/// `@unchecked Sendable` opt-out and every `lock.withLock` are gone, and no
/// lock of any kind survives. Four consequences worth stating because they are
/// not obvious from the type:
///
/// * **The network work stays off the actor.** `uploadImmediate`, `read`,
///   `prefetch`, `processQueue` and `runUploadTask` are `nonisolated`, so
///   concurrent transfers stay genuinely concurrent. The actor serializes only
///   the same critical sections the lock did — selecting tasks, bookkeeping a
///   result, arming the timer.
/// * **Emissions run off the actor.** `EventEmitter` delivers callback
///   subscribers *synchronously*, so an emit runs arbitrary app code. Every
///   emit helper is `nonisolated` and no isolated method calls one, which is
///   what stops a slow `blobs:upload-progress` handler from occupying the
///   upload queue (the rule Phase D2 shipped for `KvCache`).
/// * **`downloadUrl` and `downloadRequest` stay synchronous, permanently.**
///   They read only the immutable `getApiUrl` / `getAppId` / `getToken` /
///   `getGlobalAdminAppId` closures, so they are `nonisolated` and keep their
///   exact shape — they are called straight from SwiftUI bodies. The URL
///   carries no credentials, so a bare `AsyncImage` of it is refused; the
///   request carries them, and `BlobImage` (`JsBaoClientUI`) reads through
///   `read`, which sends it.
/// * **Everything else on the queue surface is `async`.** The public forms are
///   the `…Async` members on `JsBaoClient`, `DocumentsAPI` and
///   `DocumentBlobContext`. The synchronous forms that bridged the conversion
///   were removed; `DocumentsAPI` keeps a few as unavailable-renamed
///   stubs so the compiler points a migrating call at its twin (see the note
///   above its app-wide upload-queue verbs).
public actor BlobManager {
    private nonisolated let logger: Logger

    // Dependencies. Supplied at construction rather than assigned afterwards
    // (#2172): an actor has no synchronous setter — the same wall Phase D2 hit
    // with `KvCache.setEmitter` and D3 with the analytics collaborators.
    // Immutable and `Sendable`, so they are `nonisolated` and readable from the
    // nonisolated members above without an actor hop.
    /// The typed HTTP transport. Blob upload/download go through
    /// `Transport.requestData`, which returns the response bytes untouched —
    /// the previous raw closure reconstructed them from decoded text and
    /// corrupted any non-UTF-8 payload.
    nonisolated let transport: (any Transport)?
    nonisolated let getApiUrl: (@Sendable () -> String)?
    nonisolated let getAppId: (@Sendable () -> String)?
    nonisolated let getToken: (@Sendable () -> String?)?
    nonisolated let getGlobalAdminAppId: (@Sendable () -> String)?
    /// The client's version and platform, sent beside the tenant header on the
    /// two requests this manager builds itself.
    nonisolated let versionHeaders: ClientVersionHeaders
    /// Told when the server refuses the client as outdated on one of them.
    nonisolated let onUpdateRequired: (@Sendable () -> Void)?
    /// The share-link header to send with a db3 download from the app API,
    /// or none. Never sent to a signed storage URL.
    nonisolated let db3LinkHeaders: (@Sendable (String) -> [String: String])?
    /// The timing an app-API download is sent with, read before its token
    /// (#7028); nil times nothing.
    nonisolated let requestTiming: (@Sendable () -> RequestTiming?)?

    /// Emits the blob lifecycle events (`blobs:upload-*`, `blobs:queue-drained`).
    /// A closure rather than a `weak var emitter: EventEmitter?` — the exact
    /// shape `KvCache` took in Phase D2 (`JsBaoClient.swift`, `KvCache.init`):
    /// it preserves the previous weak lifetime (the closure captures the
    /// emitter weakly), it is `Sendable`, and it is callable from `nonisolated`
    /// context.
    ///
    /// **It is invoked from `nonisolated` context, never while the actor is
    /// held.** `EventEmitter.dispatch` delivers callback subscribers
    /// *synchronously*, so this closure runs arbitrary app code. Emitting from
    /// an isolated step would put that app code on the manager's executor,
    /// where a slow `blobs:upload-progress` handler serializes the whole upload
    /// queue and a handler that waits on work needing the manager deadlocks
    /// outright. Before the conversion the emits ran with no lock held; keeping
    /// them off the actor preserves exactly that.
    nonisolated let emit: (@Sendable (any JsBaoEventPayload) -> Void)?
    /// Told of every upload attempt as it begins, for each family, off the
    /// actor as `emit` is. A document upload's first attempt emits no
    /// `uploading` progress, so the events alone do not say when one starts.
    nonisolated let attemptStarted: (@Sendable (BlobUploadAttemptStart) -> Void)?

    /// The token in force and the user it names, read together: one token
    /// read, the user parsed from that token, so the pair always agrees. An
    /// upload belongs to the user signed in when it was queued and is
    /// attempted only with that user's token (`isRunnable(_:in:)`).
    nonisolated let currentIdentity: (@Sendable () -> UploadIdentity)?
    /// Whether the client may use the network now (its network mode and,
    /// in `.auto`, reachability). Session and db3 uploads wait for it, and a
    /// db3 read refuses a download without it; document uploads do not
    /// consult it.
    nonisolated let networkingAllowed: (@Sendable () -> Bool)?
    /// Whether a db3 is one created here whose create the server does not
    /// have yet: its uploads wait in the queue until it does.
    nonisolated let pendingDb3Create: (@Sendable (String) -> Bool)?
    /// Where the queue is kept across launches: the client's own database,
    /// one record and one bytes row per upload in the stores of the app and
    /// the upload's user (`OfflineStore.blobUploadsStore`). `nil` keeps the
    /// queue in memory only, as a manager built for a unit test does.
    nonisolated let offlineStore: OfflineStore?
    /// The session `read` downloads on: `NetworkSession.uncached` in
    /// production, a session over a capturing `URLProtocol` in a hermetic
    /// test (the `AuthController.init` precedent).
    private nonisolated let networkSession: URLSession

    // Upload queue — isolated state, exactly what the NSLock guarded.
    private var uploadQueue: [String: UploadTask] = [:]
    private var activeUploads = 0
    private var uploadConcurrency: Int

    /// Advanced on every change of signed-in user (`identityChanged()`). A
    /// session task carries the generation it was queued or re-adopted
    /// under, and anything that captured an older one acts on nothing.
    private var identityGeneration: UInt64 = 0
    /// The auth epoch (`UploadIdentity.epoch`) the queue last settled.
    private var settledEpoch: UInt64 = 0
    /// Who waits for which session upload, by blob id.
    private var uploadWaiters: [String: [UploadWaiter]] = [:]
    /// Session uploads completed in this process under the current identity,
    /// so `waitUntilUploaded` answers them at once.
    private var completedSessionUploads: [String: CompletedSessionUpload] = [:]

    // Persistence. A write is issued in the isolated step that changes the
    // task and applied, in issue order, by the write chain off the actor.
    /// Whether the storage provider is bound (`storageDidBecomeReady()`).
    /// Before it is, nothing is written; what is queued then is written
    /// when it binds.
    private var storageBound = false
    /// Set by `shutdown()`: nothing is selected, written or recorded after.
    private var isShutdown = false
    /// The last write issued; each write waits for the one before it.
    private var persistenceTail: Task<Void, Never>?
    /// Every upload this manager has queued or attempted, by owner and blob
    /// id. A restored row whose upload is one of them is not queued again:
    /// the task in memory is newer than any row. Another user's upload of the
    /// same id does not hide the row (CSO-6247-003).
    private var knownUploads: Set<KnownUpload> = []
    /// What the last restore for the identity generation in force could not
    /// put in the queue: whether the stored records could not be listed, and
    /// the ids of rows left stored (bytes unreadable, or the id held here by
    /// another user's upload). An upload naming one of those ids is refused,
    /// so it never overwrites a row it could not be checked against
    /// (CSO-6247-002).
    private var restoreGaps: (generation: UInt64, listFailed: Bool, unrestored: Set<String>)?
    /// Uploads naming their own id that wait for a restore under way, by
    /// waiter id: resumed when it ends, thrown `.unavailable` by `shutdown()`
    /// (CSO-6247-005).
    private var restoreWaiters: [UInt64: CheckedContinuation<Void, any Error>] = [:]
    private var nextRestoreWaiter: UInt64 = 0
    /// Unbound uploads (nobody signed in) whose first PUT is in flight: never
    /// written, but their ids are held here until the attempt settles, so an
    /// upload naming the same id is checked against them (CSO-6247-004).
    private var unboundUploads: [String: UploadTask] = [:]
    /// The uploads successful db3 and bucket deletes removed, by requester,
    /// target and blob id. A restore of stored uploads still out when a
    /// delete answered, or started after it, drops a row naming one of them
    /// instead of queueing it, so a deleted blob is not uploaded again
    /// (CSO-6245-013).
    private var deletedUploads: Set<DeletedUpload> = []
    /// Uploads naming their own id that wait for storage to bind before they
    /// are admitted (`uploadsRestored()`): resumed once it binds, thrown
    /// `.unavailable` by `shutdown()`.
    private var storageWaiters: [CheckedContinuation<Void, any Error>] = []
    /// The restore of stored uploads in progress or last started, with the
    /// identity generation it restores for.
    private var hydration: (generation: UInt64, task: Task<Void, Never>)?
    /// Owned document uploads whose first PUT is in flight: not queued (not
    /// listed, not attempted), but written, so a process that ends during
    /// the PUT restores them.
    private var immediateUploads: [String: UploadTask] = [:]

    // The single coalesced queue timer, mirroring the JS client's
    // `uploadTimer` / `scheduleQueueProcessing` / `clearQueueTimer`
    // (`src/client/internal/blobManager.ts`). One timer is pending at a time,
    // armed for the earliest retry deadline — never one timer per failure.
    private var queueTimerTask: Task<Void, Never>?
    private var queueTimerDeadline: TimeInterval?
    private var queueTimerGeneration: UInt64 = 0
    /// Number of queue timers actually started. Test-visible so the
    /// "one coalesced timer, not one per failure" invariant can be asserted.
    private var queueTimerStartCountValue = 0

    // Memory cache for blobs: the bytes, and for the db3 and bucket families
    // the tag, the time last confirmed and the user each copy was kept under.
    private var memoryBlobs: [String: LocalBlobCopy] = [:]

    // Removal marks (DSO-6247-002). Every removal of db3 or bucket copies
    // advances the counters that cover what it removed: one for every copy,
    // one per family and container, one per blob. A download or revalidation
    // reads the three that cover its key, and the user, when it looks for
    // the copy; its write is applied only while they are unchanged. The
    // per-container and per-blob tables are emptied whenever no such
    // download is running, so they do not grow.
    private var removalsOfAll: UInt64 = 0
    private var removalsByContainer: [String: UInt64] = [:]
    private var removalsByBlob: [String: UInt64] = [:]
    private var managedDownloads = 0
    /// The status the last revalidation of each copy was answered (0 for a
    /// network error). Test-visible through `lastRevalidation`.
    private var lastRevalidationStatus: [String: Int] = [:]
    /// How many times a db3's copies were dropped (`dropLocalCopies(db3Id:)`).
    private(set) var db3CopyDrops = 0

    // Backoff settings. `nonisolated` so `computeBackoff` needs no actor hop.
    private nonisolated let backoffBase: Int
    private nonisolated let backoffMax: Int

    /// The largest db3 or bucket blob kept as a local copy: a larger one is
    /// returned and not kept, and `prefetch` skips it. A queued upload keeps
    /// its bytes at any size until it lands.
    nonisolated let localCopyMaxBytes: Int
    static let defaultLocalCopyMaxBytes = 10 * 1024 * 1024

    /// The one designated initializer. Every collaborator is supplied here —
    /// there is no post-construction setter, because an `actor` cannot have one,
    /// and this is also why the previous `convenience init` is gone:
    /// the Swift 6 language mode rejects convenience initializers on an actor
    /// (`KvCache.swift`'s two designated inits record the same precedent).
    ///
    /// `backoffBaseMs` / `backoffMaxMs` default to the production 2s…60s bounds
    /// when omitted; they are injectable so tests can exercise the retry loop on
    /// a millisecond timescale. They are `Int?` rather than defaulted to the
    /// `defaultBackoff*Ms` constants because those constants are `internal`, and
    /// a public default argument cannot reference an internal declaration.
    // Internal: takes the module-internal `Logger` (#2363).
    init(
        logger: Logger,
        uploadConcurrency: Int = 2,
        backoffBaseMs: Int? = nil,
        backoffMaxMs: Int? = nil,
        transport: (any Transport)? = nil,
        getApiUrl: (@Sendable () -> String)? = nil,
        getAppId: (@Sendable () -> String)? = nil,
        getToken: (@Sendable () -> String?)? = nil,
        getGlobalAdminAppId: (@Sendable () -> String)? = nil,
        emit: (@Sendable (any JsBaoEventPayload) -> Void)? = nil,
        attemptStarted: (@Sendable (BlobUploadAttemptStart) -> Void)? = nil,
        currentIdentity: (@Sendable () -> UploadIdentity)? = nil,
        networkingAllowed: (@Sendable () -> Bool)? = nil,
        pendingDb3Create: (@Sendable (String) -> Bool)? = nil,
        offlineStore: OfflineStore? = nil,
        networkSession: URLSession = NetworkSession.uncached,
        versionHeaders: ClientVersionHeaders = .none,
        onUpdateRequired: (@Sendable () -> Void)? = nil,
        localCopyMaxBytes: Int? = nil,
        db3LinkHeaders: (@Sendable (String) -> [String: String])? = nil,
        requestTiming: (@Sendable () -> RequestTiming?)? = nil
    ) {
        self.logger = logger.forScope(scope: "blob")
        self.localCopyMaxBytes = max(0, localCopyMaxBytes ?? BlobManager.defaultLocalCopyMaxBytes)
        self.uploadConcurrency = uploadConcurrency
        self.backoffBase = max(1, backoffBaseMs ?? BlobManager.defaultBackoffBaseMs)
        self.backoffMax = max(1, backoffMaxMs ?? BlobManager.defaultBackoffMaxMs)
        self.transport = transport
        self.getApiUrl = getApiUrl
        self.getAppId = getAppId
        self.getToken = getToken
        self.getGlobalAdminAppId = getGlobalAdminAppId
        self.emit = emit
        self.attemptStarted = attemptStarted
        self.currentIdentity = currentIdentity
        self.networkingAllowed = networkingAllowed
        self.pendingDb3Create = pendingDb3Create
        self.offlineStore = offlineStore
        self.networkSession = networkSession
        self.versionHeaders = versionHeaders
        self.onUpdateRequired = onUpdateRequired
        self.db3LinkHeaders = db3LinkHeaders
        self.requestTiming = requestTiming
    }

    static let defaultBackoffBaseMs = 2000
    static let defaultBackoffMaxMs = 60000

    /// Deadlines within 5ms of an already-armed timer are treated as covered
    /// by it, so concurrent scheduling requests coalesce onto one timer.
    private static let queueTimerCoalesceSlack: TimeInterval = 0.005

    /// Cancel the pending queue timer.
    ///
    /// The safety argument is **rewritten** for the actor, not carried
    /// over: the pre-conversion one was "the lock makes this read safe", which
    /// says nothing once there is no lock. The argument now is that `deinit`
    /// runs only when no reference to the actor remains, so no isolated work
    /// can be in flight and none can be scheduled — nothing can race this read
    /// of `queueTimerTask`. The timer holds `self` **weakly**
    /// (see `makeQueueTimer`), so a pending timer never kept the actor alive,
    /// and cancelling it only wakes a sleeping task to exit.
    ///
    /// What it explicitly **cannot** do is drain the queue: cancelling
    /// in-flight uploads and emitting `blobs:queue-drained` needs `await`, and
    /// a `deinit` cannot await — the same limitation `AnalyticsQueue.deinit`
    /// records. Queued uploads are dropped from memory with the manager; what
    /// the write chain already applied stays in storage.
    deinit {
        queueTimerTask?.cancel()
    }

    /// Number of queue timers started since this manager was created.
    var queueTimerStartCount: Int { queueTimerStartCountValue }

    /// Whether a queue timer is currently armed.
    var hasPendingQueueTimer: Bool { queueTimerDeadline != nil }

    /// The generation the currently-armed timer was issued under. Test-visible
    /// so the stale-re-arm guard (`claimQueueTimer`) can be exercised directly
    /// rather than through a microsecond-wide timing race.
    var currentQueueTimerGeneration: UInt64 { queueTimerGeneration }

    // MARK: - Upload

    /// Upload a blob immediately.
    ///
    /// `nonisolated`: it touches no isolated state (the transport and the emit
    /// closure are both immutable), so the network transfer runs off the actor
    /// and concurrent uploads stay concurrent.
    public nonisolated func uploadImmediate(
        documentId: String,
        blobId: String,
        data: Data,
        options: BlobUploadSourceOptions = BlobUploadSourceOptions(),
        attempts: Int = 1
    ) async throws -> BlobUploadResult {
        let contentType = options.contentType ?? "application/octet-stream"
        try await putDocumentBlob(documentId: documentId, blobId: blobId, data: data, options: options, token: nil)

        let result = BlobUploadResult(
            blobId: blobId,
            numBytes: data.count,
            contentType: contentType,
            bytesTransferred: data.count
        )

        emitImmediateCompleted(documentId: documentId, blobId: blobId, data: data, options: options, attempts: attempts)
        return result
    }

    /// Mirror JS `emitUploadComplete`: carry the full queue record. The
    /// immediate path isn't queued, so `queueId == blobId` (the JS invariant)
    /// and `attempts` reflects the attempt count passed in by the caller (1
    /// for a first immediate try).
    private nonisolated func emitImmediateCompleted(
        documentId: String, blobId: String, data: Data, options: BlobUploadSourceOptions, attempts: Int
    ) {
        emit?(BlobUploadCompletedEvent(
            documentId: documentId,
            blobId: blobId,
            queueId: blobId,
            filename: options.filename ?? blobId,
            contentType: options.contentType ?? "application/octet-stream",
            numBytes: data.count,
            attempts: attempts,
            retainLocal: options.retainLocal,
            updatedAt: Date().timeIntervalSince1970
        ))
    }

    /// One PUT to the document's blob route, emitting nothing. `token`, when
    /// given, is the attempt's own `Authorization`, as `putSessionAttachment`
    /// sends it: the transport applies a custom header over its default on
    /// the first dispatch and on its refresh-and-retry alike, so a queued
    /// attempt never takes on whoever is signed in when it leaves. `nil`
    /// sends the transport's current token.
    ///
    /// Answers the response body: a bucket upload reads its
    /// `bytesTransferred` and `etag` from it. A bucket PUT also carries
    /// `tags` (`X-Blob-Tags`) and never a disposition, which its route does
    /// not take.
    @discardableResult
    nonisolated func putDocumentBlob(
        documentId: String,
        blobId: String,
        data: Data,
        options: BlobUploadSourceOptions,
        token: String?,
        family: BlobRouteFamily = .documents,
        tags: [String]? = nil,
        uploadToken: String? = nil
    ) async throws -> Data {
        var headers = Self.uploadHeaders(
            byteCount: data.count,
            filename: options.filename ?? blobId,
            contentType: options.contentType ?? "application/octet-stream",
            sha256: options.sha256Base64 ?? hashSHA256Base64(data),
            disposition: family == .bucket ? nil : options.disposition
        )
        if family == .bucket, let tags, !tags.isEmpty,
           let encoded = try? JSONEncoder().encode(tags), let text = String(data: encoded, encoding: .utf8) {
            headers["X-Blob-Tags"] = text
        }
        if let token { headers["Authorization"] = "Bearer \(token)" }
        // A db3 upload slot's token admits the upload in place of write access.
        if family == .db3, let uploadToken { headers["X-Blob-Upload-Token"] = uploadToken }

        guard let transport = transport else {
            throw JsBaoError(code: .unavailable, message: "HTTP client not configured")
        }

        let (responseData, status) = try await transport.requestData(
            method: .put,
            path: try Self.blobPath(family, documentId: documentId, blobId: blobId),
            body: data,
            options: RequestOptions(customHeaders: headers)
        )

        guard status >= 200 && status < 300 else {
            // #3403 — the raw-bytes paths do not go through the JSON spine, so
            // the parse `HttpClient` applies to every other failure is applied
            // here too. The message is unchanged; only the server's own cause
            // is added, where before `serverCode` was always nil.
            throw HttpError.fromBytes(
                status: status,
                message: "Blob upload failed",
                body: responseData
            )
        }
        return responseData
    }

    /// What an upload's answer says, as far as a local copy needs it: the
    /// bytes the server took and the tag the download route answers for
    /// them (a bucket's 201 and its readable 200 carry one; a db3's answer
    /// and a non-reader's repeat do not).
    struct UploadAnswer: Decodable, Sendable {
        let bytesTransferred: Int?
        let etag: String?

        static func parse(_ body: Data) -> UploadAnswer {
            (try? JSONDecoder().decode(UploadAnswer.self, from: body)) ?? UploadAnswer(bytesTransferred: nil, etag: nil)
        }
    }

    /// Whether `id` is a ULID: 26 Crockford base-32 characters, read without
    /// regard to case, whose first is 0 to 7.
    static func isULID(_ id: String) -> Bool {
        id.range(of: "^[0-7][0-9A-HJKMNP-TV-Z]{25}$", options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Where an upload over `family`'s routes to `container` goes.
    static func destination(_ family: BlobRouteFamily, _ container: String) -> UploadDestination {
        switch family {
        case .documents: return .document
        case .db3: return .db3(container)
        case .bucket: return .bucket(container)
        }
    }

    /// Upload from source data with queuing.
    ///
    /// `nonisolated`: the transfer and the emits run off the actor; only the
    /// state steps (keep the bytes and bind the owner, settle the outcome)
    /// hop onto it. Each post-`await` step re-derives from the actor's
    /// current state rather than assuming the pre-`await` one — an actor
    /// releases isolation at every suspension point.
    ///
    /// With a user signed in and storage bound, the upload's record
    /// (`uploading`, no attempts yet) and bytes are written before the PUT
    /// leaves, so a process that ends during it restores the upload. The
    /// rows are deleted before this returns or throws a refusal, and read
    /// `pending` before it throws a queued failure. The write emits nothing.
    /// The PUT sends the token of the user it is bound to, taken with the
    /// binding; an outcome that answers while another user is signed in is
    /// not theirs: a landed upload's rows go with nothing emitted, a failed
    /// one stays queued for its user.
    public nonisolated func uploadFromSource(
        documentId: String,
        source: Data,
        options: BlobUploadSourceOptions = BlobUploadSourceOptions()
    ) async throws -> BlobUploadResult {
        try await uploadFromSource(documentId: documentId, source: source, options: options, family: .documents)
    }

    /// `uploadFromSource` over `family`'s routes. The db3 family follows the
    /// JS client's rules where the documents family does not: while the
    /// client may not use the network nothing is sent and the queued result
    /// (`bytesTransferred: 0`) is answered; an attempt refused for a
    /// retryable reason answers the queued result instead of throwing; a 409
    /// (other bytes under the id, or `NOT_A_DB3`) is terminal.
    ///
    /// The bucket family follows the db3 family's rules, sends `tags`, and
    /// takes the caller's `blobId`. An upload that names its own id is
    /// admitted only once the requesting user's stored uploads are restored
    /// (`uploadsRestored()`); an id that is not a ULID throws
    /// `.invalidArgument` before anything is stored or awaited. When the id
    /// is already held here (queued or in flight) for the same bucket, with
    /// the same bytes, by the same owner, the queued result is answered and
    /// nothing is added; held otherwise, it throws `.invalidArgument` and the
    /// held upload, its record and its bytes stay as they were. An upload
    /// with a minted id takes none of these steps.
    nonisolated func uploadFromSource(
        documentId: String,
        source: Data,
        options: BlobUploadSourceOptions,
        family: BlobRouteFamily,
        blobId suppliedId: String? = nil,
        tags: [String]? = nil,
        uploadToken: String? = nil
    ) async throws -> BlobUploadResult {
        if let suppliedId {
            guard Self.isULID(suppliedId) else {
                throw JsBaoError(
                    code: .invalidArgument, message: "Blob id \"\(suppliedId)\" is not a ULID",
                    details: ["blobId": .string(suppliedId)]
                )
            }
        }
        var restoredFor: UInt64?
        if suppliedId != nil { restoredFor = try await uploadsRestored() }
        let blobId = suppliedId ?? ULID.generate()
        let sha256 = options.sha256Base64 ?? hashSHA256Base64(source)
        let queuedResult = BlobUploadResult(
            blobId: blobId,
            numBytes: source.count,
            contentType: options.contentType ?? "application/octet-stream",
            bytesTransferred: 0
        )

        // Keep the bytes, take the upload's owner (the user signed in now,
        // whose upload it stays if it is queued) and write it. A supplied id
        // is checked and reserved in the same isolated step, under the user
        // whose restore it waited for; a change of user meanwhile sends it
        // back to wait for that user's restore.
        let pending = UploadTask(
            blobId: blobId,
            documentId: documentId,
            data: source,
            options: options,
            sha256: sha256,
            attempts: 0,
            lastError: nil,
            destination: Self.destination(family, documentId),
            tags: family == .bucket ? tags : nil,
            uploadToken: family == .db3 ? uploadToken : nil
        )
        var admitted: (task: UploadTask, token: String?, write: Task<Void, Never>?)?
        while admitted == nil {
            switch await admitUpload(pending, restoredFor: restoredFor) {
            case .begun(let started):
                admitted = started
            case .held:
                return queuedResult
            case .refused:
                throw JsBaoError(
                    code: .invalidArgument,
                    message: "An upload of blob \"\(blobId)\" is already held on this device for another target, with other bytes or by another user",
                    details: ["blobId": .string(blobId)]
                )
            case .stale:
                restoredFor = try await uploadsRestored()
            }
        }
        guard let begun = admitted else { preconditionFailure("admission loop ended without an admission") }
        await begun.write?.value

        let immediateOptions = BlobUploadSourceOptions(
            filename: options.filename,
            contentType: options.contentType,
            sha256Base64: sha256,
            disposition: options.disposition,
            retainLocal: options.retainLocal
        )

        if family.queuesWhileOffline {
            emitUploadProgress(begun.task, status: "queued")
            // JS `runUploadTask`: no attempt while the network is not allowed,
            // or while the server does not have the db3 yet (#5000): its route
            // would answer 404, and that answer drops the upload.
            guard networkingAllowed?() ?? true, family != .db3 || !isHeldForDb3Create(documentId) else {
                var task = begun.task
                task.nextAttemptAt = Date().timeIntervalSince1970
                let queued = await queueForRetry(task)
                if queued.live {
                    emitUploadProgress(task, status: "pending")
                    // The network may have come back while the task was being
                    // queued, after `networkingChanged()` found nothing to arm.
                    await scheduleQueueProcessing()
                }
                await queued.write?.value
                return queuedResult
            }
            emitUploadProgress(begun.task, status: "uploading")
        }
        noteAttemptStarted(begun.task)

        // Try immediate upload
        do {
            let body = try await putOwnedDocumentBlob(begun.task, options: immediateOptions, token: begun.token)
            let answer = UploadAnswer.parse(body)
            // A bucket and a db3 answer what they stored (0 when the same
            // bytes were already there under the id, as for a repeat of a
            // signed upload's slot, #6565); the documents route is answered
            // with the size sent.
            let result = BlobUploadResult(
                blobId: blobId,
                numBytes: source.count,
                contentType: options.contentType ?? "application/octet-stream",
                bytesTransferred: family == .documents ? source.count : (answer.bytesTransferred ?? source.count)
            )
            // After `shutdown()` the outcome changes nothing: the row stays as
            // written and nothing is emitted. Under another user the rows go
            // and nothing is emitted.
            let finished = await finishImmediateUpload(begun.task, answer: answer)
            guard finished.live else {
                await finished.write?.value
                return result
            }
            emitImmediateCompleted(
                documentId: documentId, blobId: blobId, data: source, options: immediateOptions, attempts: 1
            )
            // retainLocal defaults to `true` (matching JS). When the caller
            // opts out, drop the bytes from the local cache after a successful
            // upload so a later `read` re-fetches from the server.
            if options.retainLocal == false {
                await evict(documentId: documentId, blobId: blobId, family: family)
            }
            await finished.write?.value
            return result
        } catch {
            var task = begun.task
            task.attempts = 1
            task.lastError = error.localizedDescription
            task.lastErrorCode = Self.serverCode(of: error)
            task.updatedAt = Date().timeIntervalSince1970

            // JS gates the requeue on `shouldQueueError`
            // (`src/client/internal/blobManager.ts:1188-1192`): a permanent
            // rejection is never queued at all. The record and the retained
            // bytes are dropped, a single terminal `willRetry: false` is
            // emitted, and the error propagates to the caller.
            guard Self.shouldQueueError(error, family: family) else {
                let dropped = await dropImmediateUpload(task)
                if dropped.live { emitTerminalUploadFailure(task) }
                await dropped.write?.value
                throw error
            }

            // Queue for retry
            let queued = await queueForRetry(task)
            guard queued.live else {
                await queued.write?.value
                throw error
            }

            // Mirror JS `emitUploadFailed`: carry the full queue record. The
            // task was just queued (attempt 1), so it will be retried — hence
            // `willRetry: true`. `lastError` is optional in the payload (JS
            // parity) but always present here.
            emit?(BlobUploadFailedEvent(
                documentId: documentId,
                blobId: blobId,
                queueId: task.queueId,
                filename: task.filename,
                contentType: task.contentType,
                numBytes: task.data.count,
                attempts: task.attempts,
                retainLocal: task.retainLocal,
                lastError: task.lastError,
                lastErrorCode: task.lastErrorCode,
                willRetry: true,
                nextAttemptAt: task.nextAttemptAt,
                updatedAt: task.updatedAt
            ))
            // JS `handleUploadFailure` follows the failed event with a
            // progress frame showing the queued-for-retry state (#996).
            emitUploadProgress(task, status: "pending")

            await scheduleQueueProcessing()
            await queued.write?.value
            // The db3 and bucket families answer the queued upload, as JS
            // does; the documents family keeps throwing the failure.
            if family.queuesWhileOffline { return queuedResult }
            throw error
        }
    }

    // MARK: - Download

    /// Build download URL for a blob.
    ///
    /// Mirrors JS `getDownloadUrl` / `BlobDownloadUrlParams`: an optional
    /// `disposition` plus an optional `attachmentFilename` that overrides the
    /// download filename. The filename is emitted as an RFC 5987 ext-value
    /// (`UTF-8''<pct-encoded>`), matching the JS client's `encodeRFC5987Value`.
    ///
    /// The URL carries no credentials: the route answers 401 to a load that
    /// does not add `Authorization` (an `AsyncImage`, an `<img>`). Send
    /// `downloadRequest(family:…)` instead, or show the blob with `BlobImage`
    /// (`JsBaoClientUI`).
    ///
    /// `nonisolated`, and therefore **synchronous permanently** — it reads only
    /// the immutable `getApiUrl` / `getAppId` closures. This is deliberate: it
    /// is a blob member likely to be called from a SwiftUI `body`, so it
    /// carries no deprecation and no `Async` twin.
    public nonisolated func downloadUrl(
        documentId: String,
        blobId: String,
        disposition: BlobDisposition? = nil,
        attachmentFilename: String? = nil
    ) -> String {
        // The documents family's route never throws.
        (try? downloadUrl(
            family: .documents, documentId: documentId, blobId: blobId,
            disposition: disposition, attachmentFilename: attachmentFilename
        )) ?? ""
    }

    /// `downloadUrl` over `family`'s route: the db3 family's is
    /// `/app/<appId>/api/db3/<id>/blobs/<blobId>/download`, each id encoded,
    /// and throws `.invalidArgument` for an id of exactly `.` or `..`.
    nonisolated func downloadUrl(
        family: BlobRouteFamily,
        documentId: String,
        blobId: String,
        disposition: BlobDisposition? = nil,
        attachmentFilename: String? = nil
    ) throws -> String {
        guard let apiUrl = getApiUrl?(), let appId = getAppId?() else { return "" }
        var url = try "\(apiUrl)/app/\(appId)/api" + Self.blobPath(family, documentId: documentId, blobId: blobId) + "/download"
        var query: [String] = []
        if let disposition = disposition {
            query.append("disposition=\(disposition.rawValue)")
        }
        if let attachmentFilename = attachmentFilename, !attachmentFilename.isEmpty {
            let encoded = "UTF-8''\(Self.encodeRFC5987Value(attachmentFilename))"
            query.append("attachmentFilename=\(encoded)")
        }
        if !query.isEmpty {
            url += "?" + query.joined(separator: "&")
        }
        return url
    }

    /// The authenticated GET of `downloadUrl(family:…)`: `Authorization:
    /// Bearer` with the token in force when it is called (none without one),
    /// and `X-Global-Admin-App-Id` when the client has one. `nil` when the URL
    /// cannot be built (no API URL or app id). `read` sends exactly this.
    ///
    /// `nonisolated` and synchronous, as `downloadUrl` is: it reads only the
    /// immutable closures.
    nonisolated func downloadRequest(
        family: BlobRouteFamily,
        documentId: String,
        blobId: String,
        disposition: BlobDisposition? = nil,
        attachmentFilename: String? = nil
    ) throws -> URLRequest? {
        let url = try downloadUrl(
            family: family, documentId: documentId, blobId: blobId,
            disposition: disposition, attachmentFilename: attachmentFilename
        )
        guard !url.isEmpty, let requestUrl = URL(string: url) else { return nil }
        var request = URLRequest(url: requestUrl)
        request.httpMethod = "GET"
        if let token = getToken?() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let adminAppId = getGlobalAdminAppId?() {
            request.setValue(adminAppId, forHTTPHeaderField: "X-Global-Admin-App-Id")
        }
        versionHeaders.apply(to: &request)
        // A db3 download carries the share-link key remembered for the db3.
        if case .db3 = family {
            for (key, value) in db3LinkHeaders?(documentId) ?? [:] { request.setValue(value, forHTTPHeaderField: key) }
        }
        return request
    }

    /// The client's identity headers on `request`: `X-Global-Admin-App-Id`
    /// when the client has one, and the app-version headers. No
    /// `Authorization`. A signed upload sends exactly these.
    nonisolated func applyIdentityHeaders(to request: inout URLRequest) {
        if let adminAppId = getGlobalAdminAppId?() {
            request.setValue(adminAppId, forHTTPHeaderField: "X-Global-Admin-App-Id")
        }
        versionHeaders.apply(to: &request)
    }

    /// Percent-encode a string as an RFC 5987 ext-value payload. Everything
    /// outside the unreserved set is percent-encoded so the result is always
    /// safe to decode server-side. Mirrors the JS client's `encodeRFC5987Value`.
    static func encodeRFC5987Value(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// Read a blob's content.
    ///
    /// - Parameter disposition: serve the download `inline` (the default when
    ///   omitted) or as an `attachment`. Mirrors JS `BlobReadOptions.disposition`:
    ///   the disposition is folded into the cache key so an `inline` and an
    ///   `attachment` read of the same blob don't collide, and is forwarded to
    ///   the download URL.
    ///
    /// `nonisolated`: only the two cache steps hop onto the actor, so a
    /// download never occupies it and concurrent reads stay concurrent.
    public nonisolated func read(documentId: String, blobId: String, force: Bool = false, disposition: BlobDisposition? = nil) async throws -> Data {
        try await read(family: .documents, documentId: documentId, blobId: blobId, force: force, disposition: disposition)
    }

    /// `read` over `family`'s route and local copies. The db3 family's copies
    /// are its own, and with no local copy it refuses to download while the
    /// client may not use the network (JS: "Blob cache unavailable while
    /// offline"), on the `readSessionAttachment` precedent.
    ///
    /// The db3 and bucket families follow the cache rules
    /// (`readManaged(…)`): a copy is served only to the user it was kept
    /// under, a copy 30 minutes old is revalidated while the client is
    /// online, a 403 or 404 removes every copy of the blob, and a blob over
    /// `localCopyMaxBytes` is returned and not kept. The read is the user's
    /// signed in when it is called: once another is, it sends nothing and
    /// throws `.blobReadIdentityChanged`.
    ///
    /// With `retainLocal: false`, a download adds no copy; a copy already
    /// kept is still used, under the same rules, and is never removed by
    /// the option.
    nonisolated func read(
        family: BlobRouteFamily, documentId: String, blobId: String, force: Bool = false, disposition: BlobDisposition? = nil,
        retainLocal: Bool = true
    ) async throws -> Data {
        if family.keepsCacheRules {
            let startedIn = currentIdentity?().epoch
            return try await readManaged(
                family: family, documentId: documentId, blobId: blobId, force: force, disposition: disposition, prefetching: false,
                startedIn: startedIn, retainLocal: retainLocal
            ) ?? Data()
        }
        // Effective disposition for both the cache key and the request — JS
        // defaults `read` to the inline variant when none is supplied.
        let effectiveDisposition = disposition ?? .inline
        // Check memory cache first. The disposition is part of the key so an
        // inline read and an attachment read of the same blob cache separately,
        // mirroring js-bao's `::disp=` cache-key suffix in `blobManager.ts`.
        let cacheKey = Self.cacheKey(family, documentId, blobId, effectiveDisposition)
        if !force {
            if let cached = await cachedBlob(forKey: cacheKey) {
                return cached
            }
        }
        // Download from server. The timing's session is read before the
        // request reads its token (#7028).
        let timing = requestTiming?()
        guard let request = try downloadRequest(
            family: family, documentId: documentId, blobId: blobId, disposition: effectiveDisposition
        ) else {
            throw JsBaoError(code: .invalidArgument, message: "Invalid blob URL")
        }

        let (data, response) = try await NetworkSession.data(for: request, using: networkSession, timing: timing)
        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode >= 200 && httpResponse.statusCode < 300 else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if ClientVersionRules.isUpdateRequiredRefusal(status: status, body: data) { onUpdateRequired?() }
            // #3403 — this one discarded the body outright, so a refusal the
            // server named reached the app as a bare status. The bytes of a
            // failed download ARE the error envelope.
            throw HttpError.fromBytes(
                status: status,
                message: "Blob download failed",
                body: data
            )
        }

        // Cache in memory, unless the caller keeps no copy.
        if retainLocal { await cacheBlob(data, forKey: cacheKey) }

        return data
    }

    /// Prefetch multiple blobs.
    public nonisolated func prefetch(documentId: String, blobIds: [String], concurrency: Int = 2) async {
        await prefetch(family: .documents, documentId: documentId, blobIds: blobIds, concurrency: concurrency)
    }

    /// `prefetch` over `family`'s route and local copies. A blob that fails
    /// is skipped; the db3 and bucket families log why. A db3 or bucket
    /// prefetch is the user's signed in when it is called: once another is,
    /// none of its remaining blobs is requested.
    nonisolated func prefetch(family: BlobRouteFamily, documentId: String, blobIds: [String], concurrency: Int = 2) async {
        let startedIn = family.keepsCacheRules ? currentIdentity?().epoch : nil
        await withTaskGroup(of: Void.self) { group in
            var active = 0
            for (index, blobId) in blobIds.enumerated() {
                if active >= concurrency {
                    await group.next()
                    active -= 1
                }
                if let startedIn, currentIdentity?().epoch != startedIn {
                    self.logger.debug(
                        "Prefetch stopped: the signed-in user changed",
                        "family=\(family) container=\(documentId) remaining=\(blobIds.count - index)"
                    )
                    break
                }
                group.addTask {
                    do {
                        if family.keepsCacheRules {
                            _ = try await self.readManaged(
                                family: family, documentId: documentId, blobId: blobId, force: false, disposition: nil,
                                prefetching: true, startedIn: startedIn
                            )
                        } else {
                            _ = try await self.read(family: family, documentId: documentId, blobId: blobId)
                        }
                    } catch where family.keepsCacheRules {
                        self.logger.debug("Prefetch skipped a blob", "documentId=\(documentId) blobId=\(blobId) error=\(error)")
                    } catch {}
                }
                active += 1
            }
        }
    }

    // MARK: - Queue Management

    /// Pause an in-progress upload by blob ID. When `documentId` is supplied,
    /// the upload is only paused if it belongs to that document (mirrors JS
    /// `pauseUpload(queueId, documentId?)`, which the per-document context
    /// passes its own id to).
    ///
    /// `nonisolated` so the two emits run off the actor; the mutation itself is
    /// the isolated `markUploadPaused`.
    public nonisolated func pauseUpload(_ blobId: String, documentId: String? = nil) async -> Bool {
        await pauseUpload(blobId, documentId: documentId, family: nil)
    }

    /// `pauseUpload` of `family`'s uploads only; `nil` matches either.
    nonisolated func pauseUpload(_ blobId: String, documentId: String?, family: BlobRouteFamily?) async -> Bool {
        guard let task = await markUploadPaused(blobId, documentId: documentId, family: family) else { return false }
        // Mirror JS `pauseUpload`: paused event + progress frame (#996).
        emitUploadPaused(task)
        emitUploadProgress(task, status: "paused")
        // The pending timer may have been armed for this task; re-arm it for
        // whatever is still runnable (or clear it when nothing is).
        await rearmQueueTimer()
        return true
    }

    private func markUploadPaused(_ blobId: String, documentId: String?, family: BlobRouteFamily?) -> UploadTask? {
        guard var task = uploadQueue[blobId], !task.isSession, isAvailable(task, to: runContext().identity) else {
            return nil
        }
        if let documentId = documentId, task.documentId != documentId { return nil }
        if let family, task.family != family { return nil }
        if task.paused { return nil }
        task.paused = true
        task.updatedAt = Date().timeIntervalSince1970
        uploadQueue[blobId] = task
        persist(task)
        return task
    }

    /// Resume a paused upload by blob ID, optionally scoped to `documentId`.
    public nonisolated func resumeUpload(_ blobId: String, documentId: String? = nil) async -> Bool {
        await resumeUpload(blobId, documentId: documentId, family: nil)
    }

    /// `resumeUpload` of `family`'s uploads only; `nil` matches either.
    nonisolated func resumeUpload(_ blobId: String, documentId: String?, family: BlobRouteFamily?) async -> Bool {
        guard let task = await markUploadResumed(blobId, documentId: documentId, family: family) else { return false }
        // Mirror JS `resumeUpload`: resumed event + progress frame with the
        // queued-for-retry ("pending") state (#996).
        emitUploadResumed(task)
        emitUploadProgress(task, status: "pending")
        await scheduleQueueProcessing()
        return true
    }

    private func markUploadResumed(_ blobId: String, documentId: String?, family: BlobRouteFamily?) -> UploadTask? {
        guard var task = uploadQueue[blobId], !task.isSession, isAvailable(task, to: runContext().identity) else {
            return nil
        }
        if let documentId = documentId, task.documentId != documentId { return nil }
        if let family, task.family != family { return nil }
        guard task.paused else { return nil }
        task.paused = false
        task.nextAttemptAt = Date().timeIntervalSince1970
        task.updatedAt = Date().timeIntervalSince1970
        uploadQueue[blobId] = task
        persist(task)
        return task
    }

    /// Pause every queued upload, optionally scoped to a single document.
    public nonisolated func pauseAll(documentId: String? = nil) async {
        await pauseAll(documentId: documentId, family: nil)
    }

    /// `pauseAll` of `family`'s uploads only; `nil` matches either.
    nonisolated func pauseAll(documentId: String?, family: BlobRouteFamily?) async {
        let pausedTasks = await markAllPaused(documentId: documentId, family: family)
        for task in pausedTasks {
            emitUploadPaused(task)
            emitUploadProgress(task, status: "paused")
        }
        if !pausedTasks.isEmpty {
            await rearmQueueTimer()
        }
    }

    private func markAllPaused(documentId: String?, family: BlobRouteFamily?) -> [UploadTask] {
        let identity = runContext().identity
        var paused: [UploadTask] = []
        for (blobId, var task) in uploadQueue where !task.isSession && isAvailable(task, to: identity) {
            if let documentId = documentId, task.documentId != documentId { continue }
            if let family, task.family != family { continue }
            if task.paused { continue }
            task.paused = true
            task.updatedAt = Date().timeIntervalSince1970
            uploadQueue[blobId] = task
            persist(task)
            paused.append(task)
        }
        return paused
    }

    /// Resume every paused upload, optionally scoped to a single document.
    public nonisolated func resumeAll(documentId: String? = nil) async {
        await resumeAll(documentId: documentId, family: nil)
    }

    /// `resumeAll` of `family`'s uploads only; `nil` matches either.
    nonisolated func resumeAll(documentId: String?, family: BlobRouteFamily?) async {
        let resumedTasks = await markAllResumed(documentId: documentId, family: family)
        for task in resumedTasks {
            emitUploadResumed(task)
            emitUploadProgress(task, status: "pending")
        }
        if !resumedTasks.isEmpty {
            await scheduleQueueProcessing()
        }
    }

    private func markAllResumed(documentId: String?, family: BlobRouteFamily?) -> [UploadTask] {
        let identity = runContext().identity
        var resumed: [UploadTask] = []
        for (blobId, var task) in uploadQueue where !task.isSession && isAvailable(task, to: identity) {
            if let documentId = documentId, task.documentId != documentId { continue }
            if let family, task.family != family { continue }
            if task.paused {
                task.paused = false
                task.nextAttemptAt = Date().timeIntervalSince1970
                task.updatedAt = Date().timeIntervalSince1970
                uploadQueue[blobId] = task
                persist(task)
                resumed.append(task)
            }
        }
        return resumed
    }

    /// Remove a queued upload (if any) for a blob and evict its cached bytes.
    /// Mirrors the queue-cleanup half of JS `delete`: a delete issued
    /// mid-upload cancels the in-flight transfer and emits `queue-drained`
    /// once the queue empties.
    nonisolated func cancelQueuedUpload(documentId: String, blobId: String, family: BlobRouteFamily = .documents) async {
        let outcome = await removeQueuedUpload(documentId: documentId, blobId: blobId, family: family)
        if outcome.removed {
            // The cancelled task may have been the one the timer was armed for.
            await rearmQueueTimer()
        }
        if outcome.removed && outcome.queueEmpty {
            emit?(BlobsQueueDrainedEvent())
        }
    }

    /// The cleanup a db3 batch or single delete runs once the server accepted it: for
    /// each id, a queued upload is removed only when it is this db3's (not a
    /// session's, available to the signed-in user, family `.db3` and stored
    /// target `db3Id`), and this db3's copy of the id is evicted. An upload of
    /// the id queued for another db3, a document or a session stays queued
    /// with its bytes: the server skipped that id.
    ///
    /// The uploads matched are `requester`'s (the user signed in when the
    /// batch was sent, from `requestingUserId()`), not those of whoever is
    /// signed in now: a user who signed in while the request was out keeps
    /// every upload, and the requester's queued upload does not survive to
    /// be sent on their next sign-in (CSO-6245-009).
    ///
    /// The requester's stored uploads are cleaned too, whether or not a
    /// restore has queued them yet: a named row is dropped by any later
    /// restore, and the rows still stored are deleted before this returns
    /// (CSO-6245-013).
    nonisolated func cancelQueuedUploadsInDb3(db3Id: String, blobIds: [String], requester: String?) async {
        await cancelQueuedUploads(family: .db3, container: db3Id, blobIds: blobIds, requester: requester)
    }

    /// The same cleanup for any target: `family`'s uploads to `container`
    /// (a db3, or a bucket as the caller named it).
    nonisolated func cancelQueuedUploads(
        family: BlobRouteFamily, container: String, blobIds: [String], requester: String?
    ) async {
        let (outcome, stored) = await removeTargetUploads(
            Self.destination(family, container), blobIds: blobIds, requester: requester
        )
        if outcome.removed { await rearmQueueTimer() }
        if outcome.removed && outcome.queueEmpty { emit?(BlobsQueueDrainedEvent()) }
        await stored?.value
    }

    /// The queue half of a batch's cleanup, then its stored half for the
    /// requester, in one isolated step: from here a restore drops the named
    /// uploads, and the write deletes the named rows no restore has queued.
    /// A row of an upload whose first PUT is in flight is left to that
    /// upload's outcome, as the queue cleanup leaves the upload.
    private func removeTargetUploads(
        _ target: UploadDestination, blobIds: [String], requester: String?
    ) -> (outcome: (removed: Bool, queueEmpty: Bool), stored: Task<Void, Never>?) {
        let outcome = removeQueuedTargetUploads(target, blobIds: blobIds, requester: requester)
        guard let requester else { return (outcome, nil) }
        let named = Set(blobIds)
        for blobId in named {
            deletedUploads.insert(DeletedUpload(userId: requester, destination: target, blobId: blobId))
        }
        let ids = named.filter { immediateUploads[$0] == nil }
        guard !ids.isEmpty else { return (outcome, nil) }
        let stored = schedulePersistence("delete rows of deleted blobs target=\(target) count=\(ids.count)") { store, appId in
            for record in try await store.loadBlobUploads(appId: appId, userId: requester)
            where ids.contains(record.blobId) && record.destination == target {
                try await store.deleteBlobUpload(
                    appId: appId, userId: requester, queueId: record.queueId,
                    documentId: record.documentId, blobId: record.blobId
                )
            }
        }
        return (outcome, stored)
    }

    /// The user signed in now, read before a request whose cleanup must be
    /// that user's whoever is signed in when the answer arrives.
    nonisolated func requestingUserId() -> String? {
        currentIdentity?().userId
    }

    private func removeQueuedTargetUploads(
        _ target: UploadDestination, blobIds: [String], requester: String?
    ) -> (removed: Bool, queueEmpty: Bool) {
        // Settles an identity change before the queue is read, as every decision does.
        _ = runContext()
        var removed = false
        let family: BlobRouteFamily
        let container: String
        switch target {
        case .db3(let id): (family, container) = (.db3, id)
        case .bucket(let id): (family, container) = (.bucket, id)
        case .document, .agentSession: return (false, uploadQueue.isEmpty)
        }
        for blobId in Set(blobIds) {
            if let task = uploadQueue[blobId], !task.isSession, task.userId == nil || task.userId == requester,
               task.destination == target {
                // A transfer in flight is stopped, and its outcome finds the
                // entry gone, so it completes nothing (CSO-6245-011).
                task.cancelQueuedTransfer?()
                uploadQueue.removeValue(forKey: blobId)
                unpersist(task)
                removed = true
            }
            evict(documentId: container, blobId: blobId, family: family)
        }
        return (removed, uploadQueue.isEmpty)
    }

    /// Drop the queue record and the retained bytes in one isolated step. Under
    /// the lock these were two separate holds with a window between them.
    private func removeQueuedUpload(
        documentId: String,
        blobId: String,
        family: BlobRouteFamily
    ) -> (removed: Bool, queueEmpty: Bool) {
        // A session upload is the session's, cancelled only through
        // `view.attachments.cancel`: a document delete leaves it and its bytes.
        // So does a delete while another user than the upload's is signed in,
        // and a delete through the other route family.
        if let task = uploadQueue[blobId],
           task.isSession || !isAvailable(task, to: runContext().identity) || task.family != family {
            return (false, uploadQueue.isEmpty)
        }
        let removedTask = uploadQueue.removeValue(forKey: blobId)
        if let removedTask { unpersist(removedTask) }
        let removed = removedTask != nil
        let queueEmpty = uploadQueue.isEmpty
        evict(documentId: documentId, blobId: blobId, family: family)
        return (removed, queueEmpty)
    }

    public func setUploadConcurrency(_ value: Int) {
        uploadConcurrency = max(1, value)
    }

    public func getUploadConcurrency() -> Int {
        uploadConcurrency
    }

    /// Snapshot of tracked uploads, newest-updated first. When `documentId` is
    /// supplied only that document's uploads are returned (mirrors JS
    /// `getUploads(documentId?)`, which the per-document context scopes).
    /// A session upload is never listed here, nor paused, resumed or
    /// cancelled by the document members: it is `view.attachments`'. Nor is
    /// an upload another user queued, until that user signs in again.
    public func listUploads(documentId: String? = nil) -> [BlobUploadStatus] {
        listUploads(documentId: documentId, family: nil)
    }

    /// `listUploads` of `family`'s uploads only; `nil` lists either.
    func listUploads(documentId: String?, family: BlobRouteFamily?) -> [BlobUploadStatus] {
        let identity = runContext().identity
        return uploadQueue.values
            .filter {
                !$0.isSession && isAvailable($0, to: identity) && (documentId == nil || $0.documentId == documentId)
                    && (family == nil || $0.family == family)
            }
            .map { task in
                BlobUploadStatus(
                    queueId: task.queueId,
                    documentId: task.documentId,
                    blobId: task.blobId,
                    filename: task.filename,
                    contentType: task.contentType,
                    numBytes: task.data.count,
                    status: task.paused ? "paused" : (task.uploading ? "uploading" : "pending"),
                    attempts: task.attempts,
                    nextAttemptAt: task.nextAttemptAt,
                    retainLocal: task.retainLocal,
                    lastError: task.lastError,
                    updatedAt: task.updatedAt
                )
            }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    // MARK: - Agent session uploads

    /// The identity and network state one decision reads, once.
    private struct RunContext {
        let identity: UploadIdentity
        let networking: Bool
    }

    /// Read once per decision. A change of user the read reveals is settled
    /// here, before the caller acts on anything: the generation advances,
    /// transfers in flight are invalidated and waits end, so no step ever
    /// runs one user's identity against the previous user's generation.
    private func runContext() -> RunContext {
        let context = RunContext(
            identity: currentIdentity?() ?? UploadIdentity(token: nil, userId: nil),
            networking: networkingAllowed?() ?? true
        )
        if context.identity.epoch != settledEpoch {
            settledEpoch = context.identity.epoch
            Self.rejectIdentityWaits(advanceIdentity(for: context.identity))
        }
        return context
    }

    /// The one rule for what the queue may attempt now, read by
    /// `selectDueTasks`, `scheduleQueueProcessing` and `nextQueueDelayMs`
    /// alike, so the timer is armed only for work selection can take: not
    /// paused and not in flight; for a document task with a user, owned by the
    /// signed-in user under the current generation, and for a db3 task only
    /// while the client may use the network (JS) and the server has the db3;
    /// for a session task also not failed, owned, and only while the
    /// client may use the network.
    private func isRunnable(_ task: UploadTask, in context: RunContext) -> Bool {
        guard !task.paused, !task.uploading else { return false }
        guard task.isSession else {
            return isAvailable(task, to: context.identity)
                && (task.family == .documents
                    || (context.networking && (task.family != .db3 || !isHeldForDb3Create(task.documentId))))
        }
        return !task.failed && context.networking && isOwned(task, by: context.identity)
    }

    /// Whether a task belongs to the user signed in now. Every session task
    /// has a user; a document task has one when a user was signed in when
    /// it was queued.
    private func isOwned(_ task: UploadTask, by identity: UploadIdentity) -> Bool {
        task.generation == identityGeneration && task.userId != nil && task.userId == identity.userId
    }

    /// Whether the document members may list and act on a task now: it is
    /// the signed-in user's, or it was queued with nobody signed in.
    private func isAvailable(_ task: UploadTask, to identity: UploadIdentity) -> Bool {
        task.userId == nil || isOwned(task, by: identity)
    }

    /// The queued upload `blobId` when it is this session's and the signed-in
    /// user's.
    private func sessionTask(_ blobId: String, sessionId: String, identity: UploadIdentity) -> UploadTask? {
        guard let task = uploadQueue[blobId], task.sessionId == sessionId, isOwned(task, by: identity) else {
            return nil
        }
        return task
    }

    /// A session's attachments over this queue: uploads go to the session's
    /// attachment route and are listed, paused and resumed here, never in a
    /// document context; reads fall back to the session's download route.
    /// `documentId` is the binding's, for the local store and the events only.
    nonisolated func forAgentSession(
        sessionId: String, documentId: String, isClosed: @escaping @Sendable () -> Bool = { false }
    ) -> AgentSessionAttachments {
        AgentSessionAttachments(manager: self, sessionId: sessionId, documentId: documentId, isClosed: isClosed)
    }

    /// Store the bytes, queue the upload for the signed-in user and make one
    /// attempt at once while the client may use the network. Returns once it
    /// landed or is queued; throws a refusal. With no signed-in user nothing
    /// is queued: one attempt is made and its failure thrown.
    nonisolated func uploadSessionAttachment(
        sessionId: String, documentId: String, data: Data, options: AgentSessionAttachmentUploadOptions
    ) async throws -> AgentSessionAttachment {
        let task = UploadTask(
            blobId: ULID.generate(),
            documentId: documentId,
            data: data,
            options: BlobUploadSourceOptions(
                filename: options.filename ?? "blob-\(Int64(Date().timeIntervalSince1970 * 1000))",
                contentType: options.contentType ?? "application/octet-stream",
                disposition: options.disposition,
                retainLocal: true
            ),
            sha256: hashSHA256Base64(data),
            attempts: 0,
            lastError: nil,
            destination: .agentSession(sessionId)
        )
        switch await startSessionTask(task) {
        case .direct(let token):
            do {
                try await putSessionAttachment(task, token: token)
            } catch {
                await evict(documentId: documentId, blobId: task.blobId)
                throw error
            }
            await rememberCompleted(task)
            return task.attachment
        case .queued(let queued, let write):
            // Written before this returns, so the upload outlives the process.
            await write?.value
            emitUploadProgress(queued, status: "queued")
            return task.attachment
        case .attempt(let started, let token, let write):
            // Written before the first PUT leaves.
            await write?.value
            emitUploadProgress(started, status: "queued")
            switch await runSessionAttempt(started, token: token, countsSlot: false) {
            case .completed:
                return task.attachment
            case .failed(let error):
                throw error
            case .queued:
                break
            case .stale:
                // Invalidated meanwhile: a failure recorded since is this
                // call's answer; a pause, a cancel or a user change is not.
                if let failure = await sessionFailure(task.blobId) { throw failure }
            }
            await scheduleQueueProcessing()
            return task.attachment
        }
    }

    private enum SessionStart: Sendable {
        /// No signed-in user: one attempt with this token, nothing queued.
        case direct(token: String?)
        /// Queued without an attempt: the client may not use the network.
        /// `write` stores its record and bytes.
        case queued(UploadTask, write: Task<Void, Never>?)
        /// Queued and in flight with the signed-in user's token, once `write`
        /// has stored its record and bytes.
        case attempt(UploadTask, token: String?, write: Task<Void, Never>?)
    }

    /// Keep the bytes and queue the task, in one isolated step that also reads
    /// the identity the task belongs to and takes its first attempt's token,
    /// and issue the write of its record and bytes, which the caller awaits
    /// before it returns or sends anything.
    private func startSessionTask(_ task: UploadTask) -> SessionStart {
        var task = task
        cacheBlob(task.data, forKey: Self.cacheKey(task.documentId, task.blobId, task.options.disposition ?? .inline))
        let context = runContext()
        guard let userId = context.identity.userId else { return .direct(token: context.identity.token) }
        let now = Date().timeIntervalSince1970
        knownUploads.insert(KnownUpload(userId: userId, blobId: task.blobId))
        task.userId = userId
        task.generation = identityGeneration
        task.nextAttemptAt = now
        task.updatedAt = now
        guard context.networking else {
            uploadQueue[task.blobId] = task
            return .queued(task, write: persist(task, withBytes: true))
        }
        task.uploading = true
        task.attempt &+= 1
        uploadQueue[task.blobId] = task
        return .attempt(task, token: context.identity.token, write: persist(task, withBytes: true))
    }

    private func rememberCompleted(_ task: UploadTask) {
        guard let sessionId = task.sessionId else { return }
        completedSessionUploads[task.blobId] = CompletedSessionUpload(sessionId: sessionId, attachment: task.attachment)
    }

    /// The failure of a session upload that failed, if it did.
    private func sessionFailure(_ blobId: String) -> (any Error)? {
        guard let task = uploadQueue[blobId], task.failed else { return nil }
        return task.failureError
    }

    /// One queued attempt of a session task, then the timer re-armed.
    private nonisolated func runSessionUploadTask(_ task: UploadTask, token: String?) async {
        _ = await runSessionAttempt(task, token: token, countsSlot: true)
        await rearmQueueTimer()
    }

    private enum SessionAttemptOutcome: Sendable {
        case completed
        case queued
        case failed(any Error)
        /// The attempt was invalidated (a pause, a cancel, a resume, a user
        /// change, the session observed gone): its outcome changed nothing.
        case stale
    }

    /// One attempt of a session task with `token`, the credentials taken when
    /// it was selected. The transfer runs as its own task so a pause, a
    /// cancel or a user change can cancel it; whatever it answers is recorded
    /// only while its attempt token is still the task's.
    private nonisolated func runSessionAttempt(
        _ task: UploadTask, token: String?, countsSlot: Bool
    ) async -> SessionAttemptOutcome {
        emitUploadProgress(task, status: "uploading")
        noteAttemptStarted(task)
        guard let transfer = await startTransfer(task, token: token, countsSlot: countsSlot) else {
            // Invalidated since it was selected: nothing was sent.
            return .stale
        }
        switch await transfer.result {
        case .success:
            guard let done = await completeSessionTask(task, countsSlot: countsSlot) else { return .stale }
            emit?(BlobUploadCompletedEvent(
                documentId: done.task.documentId,
                blobId: done.task.blobId,
                queueId: done.task.queueId,
                filename: done.task.filename,
                contentType: done.task.contentType,
                numBytes: done.task.data.count,
                attempts: done.task.attempts + 1,
                retainLocal: done.task.retainLocal,
                updatedAt: Date().timeIntervalSince1970
            ))
            for waiter in done.waiters { waiter.continuation.resume(returning: done.task.attachment) }
            if done.queueEmpty { emit?(BlobsQueueDrainedEvent()) }
            return .completed
        case .failure(let error):
            if Self.isSessionGone(error) {
                // The session route answered that the session is gone: every
                // queued upload of the session fails with this answer, this
                // one included.
                guard let failed = await settleGoneAttempt(task, error: error, countsSlot: countsSlot) else {
                    return .stale
                }
                deliverSessionGone(failed, error: error)
                return .failed(error)
            }
            // A 401 is the token's, not the upload's: retried while its user
            // is signed in (the next attempt takes that user's token then),
            // inert otherwise.
            let retryable = Self.shouldQueueError(error) || (error as? HttpError)?.status == 401
            guard let recorded = await recordSessionFailure(
                task, error: error, retryable: retryable, countsSlot: countsSlot
            ) else { return .stale }
            if retryable {
                emitSessionUploadFailed(recorded.task, willRetry: true)
                emitUploadProgress(recorded.task, status: "pending")
                return .queued
            }
            emitSessionUploadFailed(recorded.task, willRetry: false)
            for waiter in recorded.waiters { waiter.continuation.resume(throwing: error) }
            return .failed(error)
        }
    }

    /// Start the attempt's transfer and record its cancel handle, in one
    /// isolated step that first checks the attempt is still the task's: a
    /// pause, a cancel, a user change or the session observed gone either
    /// came first, and nothing starts, or comes after and finds the handle.
    /// An attempt that does not start gives back its slot.
    private func startTransfer(_ task: UploadTask, token: String?, countsSlot: Bool) -> Task<Void, any Error>? {
        _ = runContext()
        guard var current = uploadQueue[task.blobId], current.attempt == task.attempt, current.uploading else {
            if countsSlot { activeUploads = max(0, activeUploads - 1) }
            return nil
        }
        let transfer = makeTransfer(task, token: token)
        current.cancelTransfer = { transfer.cancel() }
        uploadQueue[task.blobId] = current
        return transfer
    }

    /// Start a queued document or db3 attempt's transfer and record its
    /// cancel handle on the queue entry, in one isolated step, for the batch
    /// delete to stop it (CSO-6245-011). The identity is not settled here:
    /// an attempt selected for a user leaves with that user's token, as it
    /// always did, and its outcome is judged by its attempt token. An attempt
    /// whose entry was removed before it left (a delete or a cancel came
    /// first) is not sent, and gives back its slot.
    private func startQueuedTransfer(_ task: UploadTask, token: String?) -> Task<Data, any Error>? {
        guard var current = uploadQueue[task.blobId], current.reservation == task.reservation else {
            activeUploads = max(0, activeUploads - 1)
            return nil
        }
        let transfer = makeQueuedTransfer(task, token: token)
        let earlier = current.cancelQueuedTransfer
        current.cancelQueuedTransfer = {
            earlier?()
            transfer.cancel()
        }
        uploadQueue[task.blobId] = current
        return transfer
    }

    private nonisolated func makeQueuedTransfer(_ task: UploadTask, token: String?) -> Task<Data, any Error> {
        Task { try await self.putOwnedDocumentBlob(task, options: task.options, token: token) }
    }

    /// The transfer task, made off the actor (as `makeQueueTimer` is) so its
    /// body does not inherit the actor's isolation.
    private nonisolated func makeTransfer(_ task: UploadTask, token: String?) -> Task<Void, any Error> {
        Task { try await self.putSessionAttachment(task, token: token) }
    }

    /// Ends the attempt in flight, if any: its transfer is cancelled and its
    /// outcome will find a newer attempt token.
    private func invalidateAttempt(_ task: inout UploadTask) {
        task.attempt &+= 1
        task.cancelTransfer?()
        task.cancelTransfer = nil
        task.uploading = false
    }

    /// Success bookkeeping for a session attempt, unless it was invalidated.
    private func completeSessionTask(
        _ task: UploadTask, countsSlot: Bool
    ) -> (task: UploadTask, waiters: [UploadWaiter], queueEmpty: Bool)? {
        if countsSlot { activeUploads = max(0, activeUploads - 1) }
        guard !isShutdown else { return nil }
        _ = runContext()
        guard let current = uploadQueue[task.blobId], current.attempt == task.attempt else { return nil }
        uploadQueue.removeValue(forKey: task.blobId)
        unpersist(current)
        rememberCompleted(current)
        return (current, uploadWaiters.removeValue(forKey: task.blobId) ?? [], uploadQueue.isEmpty)
    }

    /// Failure bookkeeping for a session attempt, unless it was invalidated:
    /// a retryable failure is scheduled on the queue's backoff; a refusal
    /// makes the upload `failed`, keeping its record and bytes, and hands back
    /// its waiters.
    private func recordSessionFailure(
        _ task: UploadTask, error: any Error, retryable: Bool, countsSlot: Bool
    ) -> (task: UploadTask, waiters: [UploadWaiter])? {
        if countsSlot { activeUploads = max(0, activeUploads - 1) }
        guard !isShutdown else { return nil }
        _ = runContext()
        guard var current = uploadQueue[task.blobId], current.attempt == task.attempt else { return nil }
        let now = Date().timeIntervalSince1970
        current.uploading = false
        current.cancelTransfer = nil
        current.attempts += 1
        current.lastError = error.localizedDescription
        current.updatedAt = now
        if retryable {
            current.nextAttemptAt = now + Double(computeBackoff(attempts: current.attempts)) / 1000.0
            uploadQueue[task.blobId] = current
            persist(current)
            return (current, [])
        }
        current.failed = true
        current.failure = error
        current.lastErrorCode = (error as? HttpError)?.serverCode
        uploadQueue[task.blobId] = current
        persist(current)
        return (current, uploadWaiters.removeValue(forKey: task.blobId) ?? [])
    }

    /// One PUT to the session's attachment route with the document route's
    /// headers. `token` is the attempt's own `Authorization`: the transport
    /// applies a custom header over its default on the first dispatch and on
    /// its refresh-and-retry alike, so the request never takes on whoever is
    /// signed in when it leaves.
    private nonisolated func putSessionAttachment(_ task: UploadTask, token: String?) async throws {
        guard case .agentSession(let sessionId) = task.destination else {
            throw JsBaoError(code: .invalidArgument, message: "Upload \(task.blobId) is not a session upload")
        }
        guard let transport = transport else {
            throw JsBaoError(code: .unavailable, message: "HTTP client not configured")
        }
        try Task.checkCancellation()
        var headers = Self.uploadHeaders(
            byteCount: task.data.count, filename: task.filename, contentType: task.contentType,
            sha256: task.sha256, disposition: task.options.disposition
        )
        if let token { headers["Authorization"] = "Bearer \(token)" }
        let (body, status) = try await transport.requestData(
            method: .put,
            path: Self.sessionAttachmentPath(sessionId: sessionId, blobId: task.blobId),
            body: task.data,
            options: RequestOptions(customHeaders: headers)
        )
        guard (200..<300).contains(status) else {
            throw HttpError.fromBytes(status: status, message: "Attachment upload failed", body: body)
        }
    }

    /// The session's uploads that have not completed, for the signed-in user,
    /// most recently changed first.
    func listSessionUploads(sessionId: String) -> [AgentSessionUploadStatus] {
        let identity = runContext().identity
        return uploadQueue.values
            .filter { $0.sessionId == sessionId && isOwned($0, by: identity) }
            .map(\.sessionStatus)
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Pause a pending or uploading session upload, cancelling its transfer.
    nonisolated func pauseSessionUpload(blobId: String, sessionId: String) async -> Bool {
        guard let task = await markSessionPaused(blobId: blobId, sessionId: sessionId) else { return false }
        emitUploadPaused(task)
        emitUploadProgress(task, status: "paused")
        return true
    }

    private func markSessionPaused(blobId: String, sessionId: String) -> UploadTask? {
        guard var task = sessionTask(blobId, sessionId: sessionId, identity: runContext().identity),
              !task.failed, !task.paused
        else { return nil }
        if task.uploading { invalidateAttempt(&task) }
        task.paused = true
        task.updatedAt = Date().timeIntervalSince1970
        uploadQueue[blobId] = task
        persist(task)
        rearmQueueTimer()
        return task
    }

    /// Make a paused or failed session upload pending at once.
    nonisolated func resumeSessionUpload(blobId: String, sessionId: String) async -> Bool {
        guard let task = await markSessionResumed(blobId: blobId, sessionId: sessionId) else { return false }
        emitUploadResumed(task)
        emitUploadProgress(task, status: "pending")
        return true
    }

    private func markSessionResumed(blobId: String, sessionId: String) -> UploadTask? {
        guard var task = sessionTask(blobId, sessionId: sessionId, identity: runContext().identity),
              !task.uploading, task.paused || task.failed
        else { return nil }
        // Whatever an earlier attempt answers from now on changes nothing.
        task.attempt &+= 1
        task.paused = false
        task.failed = false
        task.failure = nil
        task.lastErrorCode = nil
        let now = Date().timeIntervalSince1970
        task.nextAttemptAt = now
        task.updatedAt = now
        uploadQueue[blobId] = task
        persist(task)
        scheduleQueueProcessing()
        return task
    }

    /// Drop a queued session upload with its local bytes; its transfer is
    /// cancelled and its waiters throw `.agentSessionUploadCancelled`.
    nonisolated func cancelSessionUpload(blobId: String, sessionId: String) async -> Bool {
        guard let dropped = await dropSessionTask(blobId: blobId, sessionId: sessionId) else { return false }
        let error = Self.uploadWaitError(.agentSessionUploadCancelled, blobId: blobId)
        for waiter in dropped.waiters { waiter.continuation.resume(throwing: error) }
        if dropped.queueEmpty { emit?(BlobsQueueDrainedEvent()) }
        return true
    }

    private func dropSessionTask(blobId: String, sessionId: String) -> (waiters: [UploadWaiter], queueEmpty: Bool)? {
        guard var task = sessionTask(blobId, sessionId: sessionId, identity: runContext().identity) else { return nil }
        invalidateAttempt(&task)
        uploadQueue.removeValue(forKey: blobId)
        unpersist(task)
        evict(documentId: task.documentId, blobId: blobId)
        rearmQueueTimer()
        return (uploadWaiters.removeValue(forKey: blobId) ?? [], uploadQueue.isEmpty)
    }

    /// Return once the session upload completes, or at once for one completed
    /// in this process. Throws its failure, `.agentSessionUploadCancelled`,
    /// `.agentSessionUploadIdentityChanged`, `.agentSessionUploadUnknown`,
    /// `.unavailable` once the client is destroyed, or `CancellationError`
    /// when the waiting task is cancelled (the upload is left as it was).
    func waitUntilSessionUploaded(blobId: String, sessionId: String) async throws -> AgentSessionAttachment {
        guard !isShutdown else { throw Self.uploadWaitError(.unavailable, blobId: blobId) }
        if let task = sessionTask(blobId, sessionId: sessionId, identity: runContext().identity) {
            if task.failed { throw task.failureError }
            let id = UUID()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    addWaiter(UploadWaiter(id: id, continuation: continuation), blobId: blobId)
                }
            } onCancel: {
                Task { await self.cancelWaiter(id, blobId: blobId) }
            }
        }
        if let done = completedSessionUploads[blobId], done.sessionId == sessionId { return done.attachment }
        throw Self.uploadWaitError(.agentSessionUploadUnknown, blobId: blobId)
    }

    private func addWaiter(_ waiter: UploadWaiter, blobId: String) {
        if Task.isCancelled {
            waiter.continuation.resume(throwing: CancellationError())
            return
        }
        if isShutdown {
            waiter.continuation.resume(throwing: Self.uploadWaitError(.unavailable, blobId: blobId))
            return
        }
        uploadWaiters[blobId, default: []].append(waiter)
    }

    private func cancelWaiter(_ id: UUID, blobId: String) {
        guard var waiters = uploadWaiters[blobId], let at = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: at)
        uploadWaiters[blobId] = waiters.isEmpty ? nil : waiters
        waiter.continuation.resume(throwing: CancellationError())
    }

    /// A session's file: the local copy first (an upload this client made, or
    /// an earlier read), else the session's download route, kept locally. The
    /// session counterpart of `read(documentId:blobId:)`, which stays the
    /// document route's.
    nonisolated func readSessionAttachment(
        sessionId: String, documentId: String, blobId: String, force: Bool, disposition: BlobDisposition?,
        retainLocal: Bool = true
    ) async throws -> Data {
        let generation = await captureIdentity()
        let cacheKey = Self.cacheKey(documentId, blobId, disposition ?? .inline)
        if !force, let cached = await localSessionCopy(documentId, blobId, preferring: cacheKey) {
            return cached
        }
        guard networkingAllowed?() ?? true else {
            throw JsBaoError(
                code: .offline, message: "Attachment \(blobId) has no local copy and the client is offline",
                details: ["blobId": .string(blobId)]
            )
        }
        guard let apiUrl = getApiUrl?(), let appId = getAppId?() else {
            throw JsBaoError(code: .unavailable, message: "HTTP client not configured")
        }
        var url = "\(apiUrl)/app/\(appId)/api" + Self.sessionAttachmentPath(sessionId: sessionId, blobId: blobId)
            + "/download"
        if let disposition { url += "?disposition=\(disposition.rawValue)" }
        guard let requestUrl = URL(string: url) else {
            throw JsBaoError(code: .invalidArgument, message: "Invalid attachment URL")
        }
        var request = URLRequest(url: requestUrl)
        let timing = requestTiming?()
        if let token = getToken?() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let adminAppId = getGlobalAdminAppId?() {
            request.setValue(adminAppId, forHTTPHeaderField: "X-Global-Admin-App-Id")
        }
        versionHeaders.apply(to: &request)
        let (data, response) = try await NetworkSession.data(for: request, timing: timing)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            if ClientVersionRules.isUpdateRequiredRefusal(status: status, body: data) { onUpdateRequired?() }
            let error = HttpError.fromBytes(status: status, message: "Attachment download failed", body: data)
            // The session is gone for the identity that asked: its uploads fail too.
            if Self.isSessionGone(error) {
                await failAgentSessionUploads(sessionId: sessionId, error: error, identity: generation)
            }
            throw error
        }
        if retainLocal { await cacheBlob(data, forKey: cacheKey) }
        return data
    }

    /// A session file's local copy, under the requested disposition first and
    /// else under any other: the bytes do not depend on it, and an upload
    /// keeps its bytes under the disposition it was made with.
    private func localSessionCopy(_ documentId: String, _ blobId: String, preferring key: String) -> Data? {
        if let exact = memoryBlobs[key] { return exact.data }
        let prefix = "\(documentId)::\(blobId)::disp="
        return memoryBlobs.first { $0.key.hasPrefix(prefix) }?.value.data
    }

    /// The identity generation now: a session call captures it before its
    /// request and passes it back with what it observed, so an observation
    /// made for one user never acts on the next one's queue.
    func captureIdentity() -> UInt64 {
        _ = runContext()
        return identityGeneration
    }

    /// The session is gone (deleted, or this user is no longer in it): every
    /// queued upload of `sessionId` becomes `failed` with `error`, keeping its
    /// record and bytes until it is resumed or cancelled; its waiters throw
    /// `error`; `blobs:upload-failed` fires once for each, `willRetry: false`.
    /// An attempt in flight is cancelled and its outcome ignored. Nothing
    /// happens when `identity` is not the current generation, or for an
    /// upload already failed.
    nonisolated func failAgentSessionUploads(sessionId: String, error: any Error, identity: UInt64) async {
        guard let failed = await markSessionGone(sessionId: sessionId, error: error, identity: identity) else { return }
        deliverSessionGone(failed, error: error)
    }

    private func markSessionGone(
        sessionId: String, error: any Error, identity: UInt64
    ) -> [(task: UploadTask, waiters: [UploadWaiter])]? {
        let owner = runContext().identity
        guard identity == identityGeneration else {
            logger.debug(
                "Dropped a session-gone observation made under another identity",
                "sessionId=\(sessionId) generation=\(identity) current=\(identityGeneration)"
            )
            return nil
        }
        let now = Date().timeIntervalSince1970
        var failed: [(task: UploadTask, waiters: [UploadWaiter])] = []
        for (blobId, var task) in uploadQueue
        where task.sessionId == sessionId && !task.failed && isOwned(task, by: owner) {
            invalidateAttempt(&task)
            task.paused = false
            task.failed = true
            task.failure = error
            task.lastError = error.localizedDescription
            task.lastErrorCode = (error as? HttpError)?.serverCode
            task.updatedAt = now
            uploadQueue[blobId] = task
            persist(task)
            failed.append((task, uploadWaiters.removeValue(forKey: blobId) ?? []))
        }
        guard !failed.isEmpty else { return nil }
        logger.debug("Failed the uploads of a session observed gone", "sessionId=\(sessionId) failed=\(failed.count)")
        rearmQueueTimer()
        return failed
    }

    /// The bookkeeping of an attempt the session route answered gone, unless
    /// it was invalidated: the session's uploads fail under the generation the
    /// attempt was selected in.
    private func settleGoneAttempt(
        _ task: UploadTask, error: any Error, countsSlot: Bool
    ) -> [(task: UploadTask, waiters: [UploadWaiter])]? {
        if countsSlot { activeUploads = max(0, activeUploads - 1) }
        guard !isShutdown else { return nil }
        _ = runContext()
        guard let current = uploadQueue[task.blobId], current.attempt == task.attempt,
              let sessionId = current.sessionId
        else { return nil }
        return markSessionGone(sessionId: sessionId, error: error, identity: current.generation) ?? []
    }

    private nonisolated func deliverSessionGone(
        _ failed: [(task: UploadTask, waiters: [UploadWaiter])], error: any Error
    ) {
        for (task, waiters) in failed {
            emitSessionUploadFailed(task, willRetry: false)
            for waiter in waiters { waiter.continuation.resume(throwing: error) }
        }
    }

    /// Whether `error` is a session route's answer that the session is gone
    /// for this user.
    static func isSessionGone(_ error: any Error) -> Bool {
        (error as? HttpError)?.serverCode == "AGENT_SESSION_NOT_FOUND"
    }

    /// The signed-in user changed: another user's token applied, a logout, or
    /// a sign-in after one. A new generation; every owned attempt in flight
    /// is invalidated (a session transfer is cancelled); every waiter throws
    /// `.agentSessionUploadIdentityChanged`; the completed-upload memory is
    /// cleared. The owned tasks of the user signed in now, session and
    /// document alike, are re-adopted under the new generation and listed and
    /// attempted again; the others stay inert until their user signs in
    /// again.
    nonisolated func identityChanged() async {
        Self.rejectIdentityWaits(await advanceIdentity())
    }

    /// Settle a change of user the client reported, if the queue has not
    /// already met it (`runContext()`). Nothing happens when it has.
    func syncIdentity() {
        _ = runContext()
    }

    private func advanceIdentity() -> [String: [UploadWaiter]] {
        advanceIdentity(for: runContext().identity)
    }

    private static func rejectIdentityWaits(_ rejected: [String: [UploadWaiter]]) {
        for (blobId, waiters) in rejected {
            let error = uploadWaitError(.agentSessionUploadIdentityChanged, blobId: blobId)
            for waiter in waiters { waiter.continuation.resume(throwing: error) }
        }
    }

    private func advanceIdentity(for identity: UploadIdentity) -> [String: [UploadWaiter]] {
        identityGeneration &+= 1
        var changed = false
        for (blobId, var task) in uploadQueue where task.userId != nil {
            if task.uploading {
                invalidateAttempt(&task)
                changed = true
            }
            if let userId = task.userId, userId == identity.userId {
                task.generation = identityGeneration
                changed = true
            }
            uploadQueue[blobId] = task
        }
        completedSessionUploads.removeAll()
        dropOtherUsersCopies(keeping: identity.userId)
        let waiting = uploadWaiters
        uploadWaiters.removeAll()
        if changed { rearmQueueTimer() }
        logger.debug("Identity changed; owned uploads re-read", "generation=\(identityGeneration)")
        // The rows the user signed in now left in storage, restored.
        startHydration(for: identity)
        return waiting
    }

    /// The client's networking may be allowed again: arm the timer for
    /// whatever is runnable now (the session and db3 uploads that waited).
    /// Whether an upload to `db3Id` waits for that db3's create to commit.
    private nonisolated func isHeldForDb3Create(_ db3Id: String) -> Bool {
        pendingDb3Create?(db3Id) ?? false
    }

    /// The create of `db3Id` committed: its uploads, held while the
    /// server did not have the db3, go now.
    func db3Committed(_ db3Id: String) {
        guard uploadQueue.values.contains(where: { $0.family == .db3 && $0.documentId == db3Id }) else { return }
        scheduleQueueProcessing()
    }

    func networkingChanged() {
        let context = runContext()
        guard uploadQueue.values.contains(where: { isRunnable($0, in: context) }) else { return }
        rearmQueueTimer()
    }

    /// The headers both upload routes take.
    static func uploadHeaders(
        byteCount: Int, filename: String, contentType: String, sha256: String, disposition: BlobDisposition?
    ) -> [String: String] {
        var headers: [String: String] = [
            "Content-Type": contentType,
            "X-Blob-Filename": filename.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? filename,
            "X-Blob-Size": "\(byteCount)",
            "X-Blob-Sha256": sha256,
        ]
        if let disposition { headers["X-Blob-Disposition"] = disposition.rawValue }
        return headers
    }

    /// `/agent-sessions/{sessionId}/attachments/{blobId}`, each id encoded.
    static func sessionAttachmentPath(sessionId: String, blobId: String) -> String {
        "/agent-sessions/\(URLEncoding.encodeComponent(sessionId))/attachments/\(URLEncoding.encodeComponent(blobId))"
    }

    /// The error a wait throws when the upload itself did not fail.
    static func uploadWaitError(_ code: JsBaoErrorCode, blobId: String) -> JsBaoError {
        let message: String
        switch code {
        case .agentSessionUploadUnknown:
            message = "No upload \"\(blobId)\" is queued or completed on this client"
        case .agentSessionUploadCancelled:
            message = "The upload \"\(blobId)\" was cancelled"
        case .unavailable:
            message = "The client was destroyed while waiting for the upload \"\(blobId)\""
        default:
            message = "The signed-in user changed while waiting for the upload \"\(blobId)\""
        }
        return JsBaoError(code: code, message: message, details: ["blobId": .string(blobId)])
    }

    private nonisolated func emitSessionUploadFailed(_ task: UploadTask, willRetry: Bool) {
        emit?(BlobUploadFailedEvent(
            documentId: task.documentId,
            blobId: task.blobId,
            queueId: task.queueId,
            filename: task.filename,
            contentType: task.contentType,
            numBytes: task.data.count,
            attempts: task.attempts,
            retainLocal: task.retainLocal,
            lastError: task.lastError,
            lastErrorCode: task.lastErrorCode,
            willRetry: willRetry,
            nextAttemptAt: task.nextAttemptAt,
            updatedAt: task.updatedAt
        ))
    }

    // MARK: - Persistence

    /// Write `task`'s record, and its bytes when `withBytes`, unless it has
    /// no user (an unbound upload is never written). Issued in the caller's
    /// isolated step; applied by the write chain.
    @discardableResult
    private func persist(_ task: UploadTask, withBytes: Bool = false) -> Task<Void, Never>? {
        guard let userId = task.userId else { return nil }
        let record = task.persistedRecord
        let bytes = withBytes ? task.data : nil
        return schedulePersistence("put queueId=\(task.queueId) status=\(record.status)") { store, appId in
            try await store.putBlobUpload(appId: appId, userId: userId, record: record, bytes: bytes)
        }
    }

    /// Delete `task`'s record and bytes.
    @discardableResult
    private func unpersist(_ task: UploadTask) -> Task<Void, Never>? {
        guard let userId = task.userId else { return nil }
        let (queueId, documentId, blobId) = (task.queueId, task.documentId, task.blobId)
        return schedulePersistence("delete queueId=\(queueId)") { store, appId in
            try await store.deleteBlobUpload(
                appId: appId, userId: userId, queueId: queueId, documentId: documentId, blobId: blobId
            )
        }
    }

    /// Append one write to the chain. Nothing is written before storage is
    /// bound, nor after `shutdown()`.
    private func schedulePersistence(
        _ what: String, _ write: @escaping @Sendable (OfflineStore, String) async throws -> Void
    ) -> Task<Void, Never>? {
        guard let store = offlineStore, storageBound, let appId = getAppId?() else { return nil }
        guard !isShutdown else {
            logger.debug("Refused an upload write after shutdown", what)
            return nil
        }
        let next = makePersistenceWrite(after: persistenceTail, store: store, appId: appId, what: what, write)
        persistenceTail = next
        return next
    }

    /// One write of the chain, made off the actor (as `makeQueueTimer` is) so
    /// its body does not inherit the actor's isolation. It waits for the
    /// write before it, so writes apply in the order they were issued however
    /// the actor is re-entered. A write that fails is a warning: the upload
    /// goes on in memory.
    private nonisolated func makePersistenceWrite(
        after previous: Task<Void, Never>?, store: OfflineStore, appId: String, what: String,
        _ write: @escaping @Sendable (OfflineStore, String) async throws -> Void
    ) -> Task<Void, Never> {
        Task { [logger] in
            await previous?.value
            do {
                try await write(store, appId)
            } catch {
                logger.warn("An upload write failed; the upload goes on in memory", "\(what) error=\(error)")
            }
        }
    }

    /// Return once every write issued so far has applied.
    func awaitPendingPersistence() async {
        await persistenceTail?.value
    }

    // MARK: - Hydration

    /// Storage is bound: write what was queued before it was, then restore
    /// the signed-in user's uploads. Returns once they are in the queue.
    func storageDidBecomeReady() async {
        await beginStorage()?.value
    }

    private func beginStorage() -> Task<Void, Never>? {
        let identity = runContext().identity
        guard offlineStore != nil, !storageBound, !isShutdown else { return nil }
        storageBound = true
        for task in uploadQueue.values { persist(task, withBytes: true) }
        for task in immediateUploads.values {
            var inFlight = task
            inFlight.uploading = true
            persist(inFlight, withBytes: true)
        }
        let restore = startHydration(for: identity)
        // Uploads naming their own id go on to wait for this restore.
        let waiting = storageWaiters
        storageWaiters.removeAll()
        for waiter in waiting { waiter.resume() }
        return restore
    }

    /// Read `identity`'s rows after every write issued so far, and queue
    /// those this manager does not already hold. Restoring emits nothing:
    /// a restored upload's first event is its next attempt's.
    @discardableResult
    private func startHydration(for identity: UploadIdentity) -> Task<Void, Never>? {
        guard let store = offlineStore, storageBound, !isShutdown, let appId = getAppId?(),
              let userId = identity.userId
        else {
            hydration = nil
            return nil
        }
        let task = makeHydration(
            after: persistenceTail, store: store, appId: appId, userId: userId, generation: identityGeneration
        )
        hydration = (identityGeneration, task)
        return task
    }

    /// The read, off the actor. Bytes are read only for rows of uploads this
    /// manager does not hold. A row is missing its bytes only when the read
    /// answers none; a read that fails, of a row's record or of its bytes,
    /// leaves the row as it is, for the next hydration, and is recorded as a
    /// gap of this restore, as is a listing that fails (`restoreGaps`).
    private nonisolated func makeHydration(
        after previous: Task<Void, Never>?, store: OfflineStore, appId: String, userId: String, generation: UInt64
    ) -> Task<Void, Never> {
        Task { [weak self, logger] in
            await previous?.value
            let records: [PersistedUploadRecord]
            // Rows whose record could not be read: their key is their blob id.
            var unread: Set<String> = []
            do {
                let loaded = try await store.loadBlobUploadsReportingUnread(appId: appId, userId: userId)
                records = loaded.records
                unread = Set(loaded.unreadKeys)
            } catch {
                logger.warn("Could not read the stored uploads", "error=\(error)")
                await self?.noteRestoreGaps(generation: generation, listFailed: true, unrestored: [])
                return
            }
            for key in unread.sorted() {
                logger.warn("Could not read a stored upload's record; it stays stored", "queueId=\(key)")
            }
            guard let self else { return }
            guard !records.isEmpty else {
                await self.noteRestoreGaps(generation: generation, listFailed: false, unrestored: unread)
                return
            }
            let unknown = await self.unknownUploads(records, userId: userId)
            var restorable: [(record: PersistedUploadRecord, data: Data)] = []
            var missing: [PersistedUploadRecord] = []
            for record in unknown {
                let data: Data?
                do {
                    data = try await store.loadBlobUploadBytes(
                        appId: appId, userId: userId, documentId: record.documentId, blobId: record.blobId
                    )
                } catch {
                    logger.warn(
                        "Could not read a stored upload's bytes; it stays stored",
                        "queueId=\(record.queueId) error=\(error)"
                    )
                    unread.insert(record.blobId)
                    continue
                }
                if let data {
                    restorable.append((record, data))
                } else {
                    missing.append(record)
                }
            }
            // The drops are part of the restore: storage reports ready only
            // once they are written.
            let drops = await self.adoptRestoredUploads(
                restorable, missing: missing, unread: unread, userId: userId, generation: generation
            )
            for drop in drops { await drop.value }
        }
    }

    private func unknownUploads(_ records: [PersistedUploadRecord], userId: String) -> [PersistedUploadRecord] {
        records.filter { !knownUploads.contains(KnownUpload(userId: userId, blobId: $0.blobId)) && $0.status != "uploaded" }
    }

    /// Record what the restore for `generation` left stored, when it is still
    /// the generation in force (a restore read for an earlier user says
    /// nothing about this one's rows).
    private func noteRestoreGaps(generation: UInt64, listFailed: Bool, unrestored: Set<String>) {
        guard generation == identityGeneration else { return }
        restoreGaps = (generation, listFailed, unrestored)
    }

    /// Whether `blobId` is held here by an upload of another owner than
    /// `userId`, queued or in flight. The queue is keyed by blob id alone, so
    /// a restored row of that id waits stored instead of replacing it.
    private func heldByAnotherOwner(_ blobId: String, userId: String) -> Bool {
        [uploadQueue[blobId], immediateUploads[blobId], unboundUploads[blobId]].contains { held in
            guard let held else { return false }
            return held.userId != userId
        }
    }

    /// Queue the restored uploads, unless the signed-in user changed while
    /// they were read: then they are not this user's, and their owner's next
    /// sign-in reads them again. A row whose bytes are gone is deleted;
    /// returns those deletes. A row whose id another user's upload holds here
    /// stays stored, as does one whose bytes could not be read (`unread`);
    /// both are recorded as this restore's gaps.
    private func adoptRestoredUploads(
        _ rows: [(record: PersistedUploadRecord, data: Data)], missing: [PersistedUploadRecord],
        unread: Set<String>, userId: String, generation: UInt64
    ) -> [Task<Void, Never>] {
        guard !isShutdown, generation == identityGeneration else {
            logger.debug("Discarded the uploads read for a user no longer signed in", "rows=\(rows.count)")
            return []
        }
        var unrestored = unread
        defer { noteRestoreGaps(generation: generation, listFailed: false, unrestored: unrestored) }
        var drops: [Task<Void, Never>] = []
        for record in missing where !knownUploads.contains(KnownUpload(userId: userId, blobId: record.blobId)) {
            logger.warn("Dropped a stored upload whose bytes are missing", "queueId=\(record.queueId)")
            if let drop = unpersist(UploadTask(restoring: record, data: Data(), userId: userId, generation: generation)) {
                drops.append(drop)
            }
        }
        var restored = 0
        for row in rows where !knownUploads.contains(KnownUpload(userId: userId, blobId: row.record.blobId)) {
            guard !heldByAnotherOwner(row.record.blobId, userId: userId) else {
                // Not queued now (it would replace the other owner's task),
                // nor marked known: a later restore of this user's queues it.
                logger.debug(
                    "Left a stored upload stored: another user's upload holds its id here",
                    "queueId=\(row.record.queueId)"
                )
                unrestored.insert(row.record.blobId)
                continue
            }
            let task = UploadTask(restoring: row.record, data: row.data, userId: userId, generation: generation)
            if task.family != .documents,
               deletedUploads.contains(DeletedUpload(userId: userId, destination: task.destination, blobId: task.blobId)) {
                // A delete of this user's removed it while it was stored (CSO-6245-013).
                logger.debug("Dropped a stored upload a delete removed", "queueId=\(task.queueId)")
                if let drop = unpersist(task) { drops.append(drop) }
                continue
            }
            knownUploads.insert(KnownUpload(userId: userId, blobId: task.blobId))
            uploadQueue[task.blobId] = task
            cacheBlob(row.data, forKey: task.cacheKey, userId: userId)
            restored += 1
        }
        guard restored > 0 else { return drops }
        logger.debug("Restored stored uploads", "count=\(restored)")
        rearmQueueTimer()
        return drops
    }

    // MARK: - Shutdown

    /// The client is going away (`JsBaoClient.destroy()`): nothing is
    /// selected or written from now on, the queue timer is cancelled, and an
    /// attempt in flight changes neither the queue nor the store when it
    /// answers. Rows stay as written, so an upload in flight restores
    /// `pending` next launch. Writes issued before this still apply;
    /// `awaitPendingPersistence()` waits for them. Every wait for a session
    /// upload, and every later one, throws `.unavailable`: no outcome will
    /// end it.
    func shutdown() {
        guard !isShutdown else { return }
        isShutdown = true
        clearQueueTimer()
        let waiting = uploadWaiters
        uploadWaiters.removeAll()
        for (blobId, waiters) in waiting {
            let error = Self.uploadWaitError(.unavailable, blobId: blobId)
            for waiter in waiters { waiter.continuation.resume(throwing: error) }
        }
        let admissions = storageWaiters
        storageWaiters.removeAll()
        for waiter in admissions {
            waiter.resume(throwing: JsBaoError(code: .unavailable, message: "The client was destroyed before the upload was admitted"))
        }
        // An admission waiting on a restore under way ends now, whether or
        // not the storage read it waits on ever returns (CSO-6247-005).
        let restoring = restoreWaiters
        restoreWaiters.removeAll()
        for waiter in restoring.values {
            waiter.resume(throwing: JsBaoError(code: .unavailable, message: "The client was destroyed before the upload was admitted"))
        }
        logger.debug("Upload queue shut down", "queued=\(uploadQueue.count) waits=\(waiting.count)")
    }

    /// Test-visible: whether `blobId` is in the queue, whoever it belongs to.
    func hasQueuedUpload(_ blobId: String) -> Bool {
        uploadQueue[blobId] != nil
    }

    // MARK: - Cleanup

    /// Drop every locally-retained blob. Async-only — there is no synchronous
    /// form and no twin: the facade path (`JsBaoClient.evictAllLocal`)
    /// was already `async`, and a direct holder of the manager is taking the
    /// all-members-async break anyway.
    public func clearCache() {
        memoryBlobs.removeAll()
        lastRevalidationStatus.removeAll()
        removalsOfAll &+= 1
    }

    /// Evict a single blob from the local memory cache (no server call).
    /// Mirrors JS `deleteBlobBytes`, so a deleted blob isn't served stale
    /// from cache on a later `read`. With `keepingPendingUpload`, a blob
    /// whose upload to `family`'s `documentId` is queued or in flight keeps
    /// its copies. Answers how many copies were removed.
    @discardableResult
    func evict(
        documentId: String, blobId: String, family: BlobRouteFamily = .documents, keepingPendingUpload: Bool = false
    ) -> Int {
        // Drop every disposition variant cached for this blob (the key is
        // disposition-qualified), plus any legacy un-qualified entry, so a
        // deleted blob can't be served stale under any disposition. Only
        // `family`'s copies go: the other family's are its own.
        let prefix = Self.cachePrefix(family, documentId, blobId)
        let removed = removeCopies(
            prefix: prefix, keepingPendingUpload: keepingPendingUpload ? (family, documentId, blobId) : nil
        )
        if family.keepsCacheRules {
            noteRemoval(blob: prefix)
            if removed > 0 {
                logger.debug("Removed local copies", "family=\(family) container=\(documentId) blobId=\(blobId) reason=evicted")
            }
        }
        return removed
    }

    /// A blob context's `evict(blobIds:)`: for each distinct id, every copy
    /// of `family`'s `container` removed, except while an upload of it to
    /// that container is queued or in flight (checked and removed in this one
    /// actor turn). Answers how many ids had a copy removed; 0 when no user
    /// is signed in.
    func evict(family: BlobRouteFamily, container: String, blobIds: [String]) -> Int {
        guard runContext().identity.userId != nil else { return 0 }
        var evicted = Set<String>()
        for blobId in blobIds where !evicted.contains(blobId) {
            if evict(documentId: container, blobId: blobId, family: family, keepingPendingUpload: true) > 0 {
                evicted.insert(blobId)
            }
        }
        return evicted.count
    }

    // MARK: - Local copies (db3 and bucket cache rules)

    /// How long a db3 or bucket copy is served with no request after it was
    /// last confirmed.
    static let localCopyMaxAge: TimeInterval = 30 * 60

    /// Remove every copy under `prefix` (each disposition), except, when
    /// `keepingPendingUpload` names the blob's family and container, while
    /// an upload of the blob to it is queued or in flight. Answers how many
    /// were removed.
    @discardableResult
    private func removeCopies(prefix: String, keepingPendingUpload pending: (BlobRouteFamily, String, String)?) -> Int {
        if let (family, container, blobId) = pending, hasPendingUpload(family, container, blobId) { return 0 }
        var removed = 0
        for key in memoryBlobs.keys where key == prefix || key.hasPrefix("\(prefix)::") {
            memoryBlobs.removeValue(forKey: key)
            lastRevalidationStatus.removeValue(forKey: key)
            removed += 1
        }
        return removed
    }

    /// Whether an upload of `blobId` to `family`'s `container` is queued or in flight here.
    private func hasPendingUpload(_ family: BlobRouteFamily, _ container: String, _ blobId: String) -> Bool {
        [uploadQueue[blobId], immediateUploads[blobId]].contains { task in
            guard let task else { return false }
            return !task.isSession && task.family == family && task.documentId == container
        }
    }

    /// Advance the mark of one blob's copies, while a download could hold it.
    private func noteRemoval(blob prefix: String) {
        guard managedDownloads > 0 else { return }
        removalsByBlob[prefix, default: 0] &+= 1
    }

    /// Advance the mark of one container's copies, while a download could hold it.
    private func noteRemoval(container: String) {
        guard managedDownloads > 0 else { return }
        removalsByContainer[container, default: 0] &+= 1
    }

    private static func containerMark(_ family: BlobRouteFamily, _ container: String) -> String {
        "\(family)::\(container)"
    }

    /// The marks a db3 or bucket download read before it left, and the user
    /// signed in then.
    struct CopyTicket: Sendable {
        let key: String
        let prefix: String
        let container: String
        let family: BlobRouteFamily
        let documentId: String
        let blobId: String
        let all: UInt64
        let byContainer: UInt64
        let byBlob: UInt64
        let userId: String?
        let revalidating: Bool
    }

    /// How a db3 or bucket read starts.
    private enum ManagedReadStart: Sendable {
        /// The copy, served with no request.
        case serve(Data)
        /// No copy, and the client may not use the network.
        case offline
        /// The user signed in is not the one the read was called under.
        case identityChanged
        /// A request, revalidating `copy` when there is one.
        case fetch(CopyTicket, copy: LocalBlobCopy?)
    }

    /// Look for the copy and, when a request must leave, read the marks that
    /// cover it, in one isolated step. A copy kept under another user is not
    /// this user's. A copy is served as it is while it is fresh, while its
    /// upload is queued or in flight, and while the client may not use the
    /// network, or while no session token is held (a bucket answers a request
    /// with no token 403, which must not read as a revoke). A read called
    /// under another auth epoch (`startedIn`) is served nothing and sends
    /// nothing.
    private func beginManagedRead(
        family: BlobRouteFamily, documentId: String, blobId: String, key: String, force: Bool, startedIn: UInt64?
    ) -> ManagedReadStart {
        let context = runContext()
        if let startedIn, context.identity.epoch != startedIn { return .identityChanged }
        let userId = context.identity.userId
        var copy: LocalBlobCopy?
        if !force, let entry = memoryBlobs[key], entry.userId == userId {
            let fresh = Date().timeIntervalSince1970 - entry.confirmedAt < Self.localCopyMaxAge
            let hasToken = getToken?() != nil
            if fresh || !context.networking || !hasToken || hasPendingUpload(family, documentId, blobId) {
                return .serve(entry.data)
            }
            copy = entry
        }
        guard context.networking else { return .offline }
        let prefix = Self.cachePrefix(family, documentId, blobId)
        let container = Self.containerMark(family, documentId)
        managedDownloads += 1
        return .fetch(CopyTicket(
            key: key, prefix: prefix, container: container, family: family, documentId: documentId, blobId: blobId,
            all: removalsOfAll, byContainer: removalsByContainer[container] ?? 0, byBlob: removalsByBlob[prefix] ?? 0,
            userId: userId, revalidating: copy != nil
        ), copy: copy)
    }

    /// What a db3 or bucket download ended in.
    private enum ManagedOutcome: Sendable {
        /// New bytes and their tag: kept, unless a removal or a change of user came since.
        case store(Data, etag: String?)
        /// A 304 for the copy that carried `etag`: its 30 minutes restart.
        case confirm(etag: String?)
        /// A 403 or 404: every copy of the blob goes.
        case remove
        /// Nothing to keep (a prefetch over the cap, a failure).
        case none
    }

    /// Apply a download's outcome, in one isolated step, and end its ticket.
    private func settleManagedRead(_ ticket: CopyTicket, _ outcome: ManagedOutcome, status: Int) {
        defer { endManagedDownload() }
        let userId = runContext().identity.userId
        if ticket.revalidating { lastRevalidationStatus[ticket.key] = status }
        let unchanged = removalsOfAll == ticket.all
            && (removalsByContainer[ticket.container] ?? 0) == ticket.byContainer
            && (removalsByBlob[ticket.prefix] ?? 0) == ticket.byBlob
            && userId == ticket.userId
        let now = Date().timeIntervalSince1970
        switch outcome {
        case .remove:
            let removed = removeCopies(
                prefix: ticket.prefix, keepingPendingUpload: (ticket.family, ticket.documentId, ticket.blobId)
            )
            noteRemoval(blob: ticket.prefix)
            logger.debug(
                "Removed local copies",
                "family=\(ticket.family) container=\(ticket.documentId) blobId=\(ticket.blobId) reason=\(status) removed=\(removed)"
            )
        case .store(let data, let etag):
            guard unchanged else {
                logger.debug(
                    "Kept no copy: a removal or a change of user came while the download ran",
                    "family=\(ticket.family) container=\(ticket.documentId) blobId=\(ticket.blobId)"
                )
                return
            }
            guard !hasPendingUpload(ticket.family, ticket.documentId, ticket.blobId) else { return }
            guard data.count <= localCopyMaxBytes else {
                memoryBlobs.removeValue(forKey: ticket.key)
                logger.debug(
                    "Kept no copy of a blob over the cap",
                    "family=\(ticket.family) container=\(ticket.documentId) blobId=\(ticket.blobId) bytes=\(data.count)"
                )
                return
            }
            memoryBlobs[ticket.key] = LocalBlobCopy(data: data, etag: etag, confirmedAt: now, userId: ticket.userId)
        case .confirm(let etag):
            guard unchanged, var entry = memoryBlobs[ticket.key], entry.etag == etag, entry.userId == ticket.userId else { return }
            entry.confirmedAt = now
            memoryBlobs[ticket.key] = entry
        case .none:
            return
        }
    }

    /// A db3 or bucket download ended without an outcome to apply.
    private func abandonManagedRead(_ ticket: CopyTicket, status: Int) {
        if ticket.revalidating { lastRevalidationStatus[ticket.key] = status }
        endManagedDownload()
    }

    /// A db3 or bucket read that sent nothing (its user changed).
    private func cancelManagedRead(_ ticket: CopyTicket) {
        endManagedDownload()
    }

    /// What a db3 or bucket read throws once the user signed in is no longer
    /// the one it was called under.
    private static func readIdentityChanged(_ blobId: String) -> JsBaoError {
        JsBaoError(
            code: .blobReadIdentityChanged,
            message: "The signed-in user changed before blob \(blobId) was read; nothing was sent or returned",
            details: ["blobId": .string(blobId)]
        )
    }

    private func endManagedDownload() {
        managedDownloads = max(0, managedDownloads - 1)
        if managedDownloads == 0 {
            removalsByContainer.removeAll()
            removalsByBlob.removeAll()
        }
    }

    /// One db3 or bucket download as `readManaged` reads it.
    private struct ManagedFetch: Sendable {
        let status: Int
        let etag: String?
        /// The bytes of a 2xx; `nil` when a prefetch abandoned a body over the cap.
        let body: Data?
        /// The bytes of anything else, the error envelope.
        let errorBody: Data
    }

    /// `read` and `prefetch` for the db3 and bucket families: the local copy
    /// under the cache rules, else the server's, kept under the rules.
    ///
    /// A stale copy is revalidated with the download GET, carrying
    /// `If-None-Match` when the copy has a tag of its own and none when it
    /// does not; a HEAD is never sent. 304 restarts the copy's 30 minutes;
    /// 200 replaces it; 403 or 404 removes every copy of the blob and throws;
    /// anything else (a network error, 401, 429, 5xx) serves the copy
    /// unchanged. A prefetch reads the declared length before the body and
    /// abandons a body over the cap. Answers `nil` only for such a prefetch.
    ///
    /// `startedIn` is the auth epoch the read or prefetch was called under:
    /// when the user signed in has changed since, at the read's first step
    /// or by the time its request is built, nothing is served or sent and it
    /// throws `.blobReadIdentityChanged` (JS `BLOB_READ_IDENTITY_CHANGED`).
    /// The request carries a token read before that last check, so it is
    /// never sent with another user's token.
    nonisolated func readManaged(
        family: BlobRouteFamily, documentId: String, blobId: String, force: Bool, disposition: BlobDisposition?,
        prefetching: Bool, startedIn: UInt64? = nil, retainLocal: Bool = true
    ) async throws -> Data? {
        let effectiveDisposition = disposition ?? .inline
        let key = Self.cacheKey(family, documentId, blobId, effectiveDisposition)
        let ticket: CopyTicket
        let copy: LocalBlobCopy?
        switch await beginManagedRead(
            family: family, documentId: documentId, blobId: blobId, key: key, force: force, startedIn: startedIn
        ) {
        case .serve(let data):
            return data
        case .identityChanged:
            throw Self.readIdentityChanged(blobId)
        case .offline:
            throw JsBaoError(
                code: .offline, message: "Blob \(blobId) has no local copy and the client is offline",
                details: ["blobId": .string(blobId)]
            )
        case .fetch(let started, let local):
            ticket = started
            copy = local
        }
        let built: URLRequest?
        let timing = requestTiming?()
        do {
            built = try downloadRequest(
                family: family, documentId: documentId, blobId: blobId, disposition: effectiveDisposition
            )
        } catch {
            await abandonManagedRead(ticket, status: 0)
            throw error
        }
        guard var request = built else {
            await abandonManagedRead(ticket, status: 0)
            throw JsBaoError(code: .invalidArgument, message: "Invalid blob URL")
        }
        // The token was read above; a change of user since leaves this
        // read with nothing to send.
        if let startedIn, let currentIdentity, currentIdentity().epoch != startedIn {
            await cancelManagedRead(ticket)
            logger.debug("A read sent nothing: the signed-in user changed", "family=\(family) container=\(documentId) blobId=\(blobId)")
            throw Self.readIdentityChanged(blobId)
        }
        if let etag = copy?.etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }

        let fetched: ManagedFetch
        do {
            fetched = prefetching
                ? try await fetchStreaming(request, timing: timing)
                : try await fetchWhole(request, timing: timing)
        } catch {
            await abandonManagedRead(ticket, status: 0)
            if let copy {
                logger.debug("A revalidation could not reach the server; the copy is served", "blobId=\(blobId) error=\(error)")
                return copy.data
            }
            throw error
        }
        let status = fetched.status
        // A read that keeps no copy, with no copy found (or a forced one):
        // the bytes are returned, and nothing is stored or removed.
        if !retainLocal && copy == nil {
            await abandonManagedRead(ticket, status: status)
            if (200..<300).contains(status) { return fetched.body }
            if ClientVersionRules.isUpdateRequiredRefusal(status: status, body: fetched.errorBody) { onUpdateRequired?() }
            throw HttpError.fromBytes(status: status, message: "Blob download failed", body: fetched.errorBody)
        }
        if status == 304, let copy {
            await settleManagedRead(ticket, .confirm(etag: copy.etag), status: status)
            return copy.data
        }
        if (200..<300).contains(status) {
            guard let body = fetched.body else {
                await settleManagedRead(ticket, .none, status: status)
                return nil
            }
            await settleManagedRead(ticket, .store(body, etag: fetched.etag), status: status)
            return body
        }
        if ClientVersionRules.isUpdateRequiredRefusal(status: status, body: fetched.errorBody) { onUpdateRequired?() }
        let error = HttpError.fromBytes(status: status, message: "Blob download failed", body: fetched.errorBody)
        if status == 403 || status == 404 {
            await settleManagedRead(ticket, .remove, status: status)
            throw error
        }
        await abandonManagedRead(ticket, status: status)
        if let copy {
            logger.debug("A revalidation could not decide; the copy is served", "blobId=\(blobId) status=\(status)")
            return copy.data
        }
        throw error
    }

    private nonisolated func fetchWhole(_ request: URLRequest, timing: RequestTiming?) async throws -> ManagedFetch {
        let (data, response) = try await NetworkSession.data(for: request, using: networkSession, timing: timing)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        let ok = (200..<300).contains(status)
        return ManagedFetch(
            status: status, etag: http?.value(forHTTPHeaderField: "ETag"), body: ok ? data : nil, errorBody: ok ? Data() : data
        )
    }

    /// A prefetch's download: the declared length is read before the body,
    /// and a body over the cap is abandoned, unread past the cap.
    private nonisolated func fetchStreaming(_ request: URLRequest, timing: RequestTiming?) async throws -> ManagedFetch {
        do {
            let (bytes, response) = try await NetworkSession.bytes(for: request, using: networkSession, timing: timing)
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            let etag = http?.value(forHTTPHeaderField: "ETag")
            let ok = (200..<300).contains(status)
            if ok, response.expectedContentLength > Int64(localCopyMaxBytes) {
                bytes.task.cancel()
                logger.debug("Prefetch skipped a blob over the cap", "url=\(request.url?.path ?? "") bytes=\(response.expectedContentLength)")
                return ManagedFetch(status: status, etag: etag, body: nil, errorBody: Data())
            }
            var body = Data()
            if response.expectedContentLength > 0 { body.reserveCapacity(Int(response.expectedContentLength)) }
            for try await byte in bytes {
                body.append(byte)
                if ok, body.count > localCopyMaxBytes {
                    bytes.task.cancel()
                    logger.debug("Prefetch skipped a blob over the cap", "url=\(request.url?.path ?? "")")
                    return ManagedFetch(status: status, etag: etag, body: nil, errorBody: Data())
                }
            }
            return ManagedFetch(status: status, etag: etag, body: ok ? body : nil, errorBody: ok ? Data() : body)
        } catch {
            throw JsBaoNetworkError.normalizing(error)
        }
    }

    /// The client learned a db3 is gone or evicted: that db3's copies go,
    /// except those of an upload still queued or in flight, and any download
    /// of its blobs running now keeps nothing. Each removal logs one line.
    func dropLocalCopies(db3Id: String) {
        db3CopyDrops += 1
        let containerPrefix = "\(Self.cachePrefix(.db3, db3Id, ""))"
        let pending = Set(
            (Array(uploadQueue.values) + Array(immediateUploads.values))
                .filter { !$0.isSession && $0.family == .db3 && $0.documentId == db3Id }
                .map { Self.cachePrefix(.db3, db3Id, $0.blobId) }
        )
        var removed = 0
        for key in memoryBlobs.keys where key.hasPrefix(containerPrefix) {
            if pending.contains(where: { key == $0 || key.hasPrefix("\($0)::") }) { continue }
            memoryBlobs.removeValue(forKey: key)
            lastRevalidationStatus.removeValue(forKey: key)
            removed += 1
        }
        noteRemoval(container: Self.containerMark(.db3, db3Id))
        logger.debug("Removed a db3's local copies", "family=db3 container=\(db3Id) removed=\(removed) reason=db3-gone-or-evicted")
    }

    /// The hook the client's db3 lifecycle runs on every event it emits: a
    /// `Db3GoneEvent` or `Db3EvictedEvent`, whatever its reason, schedules
    /// `dropLocalCopies(db3Id:)` and answers its task; any other event
    /// schedules nothing.
    @discardableResult
    nonisolated func dropLocalCopies(onDb3Loss payload: any JsBaoEventPayload) -> Task<Void, Never>? {
        let db3Id: String
        if let gone = payload as? Db3GoneEvent {
            db3Id = gone.id
        } else if let evicted = payload as? Db3EvictedEvent {
            db3Id = evicted.id
        } else {
            return nil
        }
        return Task { await self.dropLocalCopies(db3Id: db3Id) }
    }

    /// A change of user: the db3 and bucket copies kept under anyone else go
    /// (a queued or in-flight upload's stay with its upload), and every
    /// download running now keeps nothing.
    private func dropOtherUsersCopies(keeping userId: String?) {
        removalsOfAll &+= 1
        let pending = Set(
            (Array(uploadQueue.values) + Array(immediateUploads.values))
                .filter { !$0.isSession && $0.family.keepsCacheRules }
                .map { Self.cachePrefix($0.family, $0.documentId, $0.blobId) }
        )
        var removed = 0
        for (key, entry) in memoryBlobs where entry.userId != userId && (key.hasPrefix("db3::") || key.hasPrefix("bucket::")) {
            if pending.contains(where: { key.hasPrefix("\($0)::") }) { continue }
            memoryBlobs.removeValue(forKey: key)
            lastRevalidationStatus.removeValue(forKey: key)
            removed += 1
        }
        if removed > 0 { logger.debug("Removed another user's local copies", "removed=\(removed) reason=user-changed") }
    }

    /// Test-visible: the copy kept under `key`'s parts, whoever it is for.
    func localCopy(family: BlobRouteFamily, documentId: String, blobId: String, disposition: BlobDisposition) -> LocalBlobCopy? {
        memoryBlobs[Self.cacheKey(family, documentId, blobId, disposition)]
    }

    /// Test hook: move every copy's confirmation `seconds` into the past, so
    /// the 30 minutes are reached without waiting.
    func backdateLocalCopies(by seconds: TimeInterval) {
        for (key, var entry) in memoryBlobs {
            entry.confirmedAt -= seconds
            memoryBlobs[key] = entry
        }
    }

    /// Test hook: keep a copy for the user signed in now.
    func storeLocalCopyForTest(
        family: BlobRouteFamily, documentId: String, blobId: String, data: Data, etag: String? = nil,
        disposition: BlobDisposition = .inline
    ) {
        memoryBlobs[Self.cacheKey(family, documentId, blobId, disposition)] = LocalBlobCopy(
            data: data, etag: etag, confirmedAt: Date().timeIntervalSince1970, userId: runContext().identity.userId
        )
    }

    /// Test-visible: the status the last revalidation of a copy was answered
    /// (0 for a network error), or `nil` when it was never revalidated.
    func lastRevalidation(family: BlobRouteFamily, documentId: String, blobId: String, disposition: BlobDisposition) -> Int? {
        lastRevalidationStatus[Self.cacheKey(family, documentId, blobId, disposition)]
    }

    // MARK: - Private

    /// The isolated half of the memory cache, so `read` / `uploadFromSource`
    /// can stay `nonisolated` and keep their network work off the actor.
    private func cachedBlob(forKey key: String) -> Data? {
        memoryBlobs[key]?.data
    }

    /// Keep `data` under `key`, confirmed now, for `userId` (the cache rules
    /// read it for the db3 and bucket families only).
    private func cacheBlob(_ data: Data, forKey key: String, userId: String? = nil) {
        memoryBlobs[key] = LocalBlobCopy(data: data, etag: nil, confirmedAt: Date().timeIntervalSince1970, userId: userId)
    }

    /// How an upload is admitted (`admitUpload(_:restoredFor:)`).
    private enum UploadAdmission: Sendable {
        /// Kept, bound and written, as `beginDocumentUpload` does.
        case begun((task: UploadTask, token: String?, write: Task<Void, Never>?))
        /// The id is held here for the same target, bytes and owner.
        case held
        /// The id is held here for another target, with other bytes or by
        /// another owner.
        case refused
        /// The user signed in changed since the restore the caller waited
        /// for (or that restore must be read again): wait again, then retry.
        case stale
    }

    /// Admit an upload, in one isolated step: an upload naming its own id
    /// is checked against the queue, the uploads in flight (bound or not)
    /// and the rows the last restore left stored, and only a free id is
    /// kept, bound and written. `restoredFor` is the identity generation
    /// whose restore the caller waited for (`uploadsRestored()`); when the
    /// user signed in now is another, nothing is decided (`.stale`), so an
    /// upload is never bound to a user whose stored uploads were not read
    /// first (CSO-6247-001). The user is read once, and the check and the
    /// reservation both use that read: a change of user after it is settled
    /// by the next step, with this upload already bound to the user it was
    /// checked for (CSO-6247-006). Nothing is written for an id this step
    /// does not admit.
    private func admitUpload(_ task: UploadTask, restoredFor: UInt64?) -> UploadAdmission {
        let identity = runContext().identity
        if let restoredFor {
            let owner = identity.userId
            guard restoredFor == identityGeneration else { return .stale }
            if let gaps = restoreGaps, gaps.generation == identityGeneration {
                if gaps.listFailed { return .stale }
                if gaps.unrestored.contains(task.blobId) {
                    logger.debug("Refused an upload naming the id of a stored upload not restored", "blobId=\(task.blobId)")
                    return .refused
                }
            }
            if let held = uploadQueue[task.blobId] ?? immediateUploads[task.blobId] ?? unboundUploads[task.blobId] {
                if !held.isSession, held.destination == task.destination, held.sha256 == task.sha256, held.userId == owner {
                    return .held
                }
                logger.debug(
                    "Refused an upload naming an id already held here",
                    "blobId=\(task.blobId) sameTarget=\(held.destination == task.destination) sameBytes=\(held.sha256 == task.sha256)"
                )
                return .refused
            }
        }
        return .begun(beginDocumentUpload(task, identity: identity))
    }

    /// Return once the stored uploads of the user signed in now have been
    /// restored into the queue, answering the identity generation they were
    /// restored for: at once with no offline store or nobody signed in;
    /// after `storageDidBecomeReady()` when storage is not bound yet; after
    /// the restore under way otherwise. A restore that could not read
    /// everything is read once more; when the stored records still cannot be
    /// listed it throws `.unavailable` (an upload naming its own id cannot be
    /// checked against them). Throws `.unavailable` once `shutdown()` has run
    /// or when it runs during the wait, whether or not the read it waits on
    /// returns.
    func uploadsRestored() async throws -> UInt64 {
        var reread = false
        while true {
            guard !isShutdown else {
                throw JsBaoError(code: .unavailable, message: "The client was destroyed before the upload was admitted")
            }
            guard offlineStore != nil, runContext().identity.userId != nil else { return identityGeneration }
            guard storageBound else {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    storageWaiters.append(continuation)
                }
                continue
            }
            let generation = identityGeneration
            if let restore = hydration, restore.generation == generation {
                try await awaitRestore(restore.task)
            }
            guard !isShutdown else { continue }
            // A change of user meanwhile has its own restore: wait for that one.
            let context = runContext()
            guard generation == identityGeneration else { continue }
            guard let gaps = restoreGaps, gaps.generation == generation,
                  gaps.listFailed || !gaps.unrestored.isEmpty
            else { return generation }
            if !reread {
                reread = true
                logger.debug("Reading the stored uploads again before admitting an upload naming its own id")
                startHydration(for: context.identity)
                continue
            }
            guard !gaps.listFailed else {
                throw JsBaoError(
                    code: .unavailable,
                    message: "The stored uploads could not be read, so an upload naming its own id cannot be admitted"
                )
            }
            // The rows still left stored are refused by id at admission.
            return generation
        }
    }

    /// Wait for `restore`, or until `shutdown()` ends the wait.
    private func awaitRestore(_ restore: Task<Void, Never>) async throws {
        let id = nextRestoreWaiter
        nextRestoreWaiter &+= 1
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            restoreWaiters[id] = continuation
            Task {
                await restore.value
                self.endRestoreWait(id)
            }
        }
    }

    private func endRestoreWait(_ id: UInt64) {
        restoreWaiters.removeValue(forKey: id)?.resume()
    }

    /// Keep a document upload's bytes and bind it to the user signed in now,
    /// in one isolated step, and write its record (`uploading`, no attempts)
    /// and bytes. `token` is that user's, from the same read: the first PUT
    /// sends it whoever is signed in by the time it leaves. With no user
    /// signed in it stays unbound, nothing is written and the PUT sends the
    /// transport's token. `identity` is the caller's read of the user, taken
    /// in this same isolated step (`runContext()`), so the generation in
    /// force is still that user's; it is not read again here.
    private func beginDocumentUpload(
        _ task: UploadTask, identity: UploadIdentity
    ) -> (task: UploadTask, token: String?, write: Task<Void, Never>?) {
        var task = task
        cacheBlob(task.data, forKey: task.cacheKey, userId: identity.userId)
        knownUploads.insert(KnownUpload(userId: identity.userId, blobId: task.blobId))
        guard let userId = identity.userId else {
            // Not written, but its id is held until the first PUT settles.
            unboundUploads[task.blobId] = task
            return (task, nil, nil)
        }
        task.userId = userId
        task.generation = identityGeneration
        immediateUploads[task.blobId] = task
        var inFlight = task
        inFlight.uploading = true
        return (task, identity.token, persist(inFlight, withBytes: true))
    }

    /// The first attempt of `task` settled (landed, dropped or queued): it is
    /// no longer in flight, bound or not.
    private func settleFirstAttempt(_ task: UploadTask) {
        immediateUploads.removeValue(forKey: task.blobId)
        unboundUploads.removeValue(forKey: task.blobId)
    }

    /// Whether the first PUT's outcome is its user's to see: the upload is
    /// unbound, or its user is signed in now.
    private func ownerSignedIn(_ task: UploadTask) -> Bool {
        task.userId == nil || task.userId == runContext().identity.userId
    }

    /// The first PUT landed: its rows go. `live` is false after `shutdown()`,
    /// when nothing changes, and while another user is signed in, when the
    /// rows go and nothing is emitted.
    private func finishImmediateUpload(_ task: UploadTask, answer: UploadAnswer) -> (live: Bool, write: Task<Void, Never>?) {
        settleFirstAttempt(task)
        guard !isShutdown else { return (false, nil) }
        if task.retainLocal != false { landedUploadCopy(task, answer: answer) }
        return (ownerSignedIn(task), unpersist(task))
    }

    /// A db3 or bucket upload landed: its copy takes the tag of its own
    /// answer (none when the answer has none) and its 30 minutes start now;
    /// a copy over the cap is dropped. Isolated and `await`-free.
    private func landedUploadCopy(_ task: UploadTask, answer: UploadAnswer) {
        guard task.family.keepsCacheRules, var entry = memoryBlobs[task.cacheKey] else { return }
        guard task.data.count <= localCopyMaxBytes else {
            memoryBlobs.removeValue(forKey: task.cacheKey)
            logger.debug(
                "Kept no copy of an upload over the cap",
                "family=\(task.family) container=\(task.documentId) blobId=\(task.blobId) bytes=\(task.data.count)"
            )
            return
        }
        entry.etag = answer.etag
        entry.confirmedAt = Date().timeIntervalSince1970
        memoryBlobs[task.cacheKey] = entry
    }

    /// The first PUT was refused: the bytes and the rows go. While another
    /// user is signed in the refusal is not applied: the upload is queued
    /// for its user instead, and `live` is false.
    private func dropImmediateUpload(_ task: UploadTask) -> (live: Bool, write: Task<Void, Never>?) {
        guard ownerSignedIn(task) else { return queueForRetry(task) }
        settleFirstAttempt(task)
        guard !isShutdown else { return (false, nil) }
        evict(documentId: task.documentId, blobId: task.blobId, family: task.family)
        return (true, unpersist(task))
    }

    /// The first PUT failed and may be retried: the task is queued and its
    /// record reads `pending` with one attempt. The bytes are written again,
    /// in case the write before the PUT failed. While another user is signed
    /// in it is queued inert for its user, who re-adopts it on sign-in, and
    /// `live` is false: nothing is emitted.
    private func queueForRetry(_ task: UploadTask) -> (live: Bool, write: Task<Void, Never>?) {
        settleFirstAttempt(task)
        guard !isShutdown else { return (false, nil) }
        var task = task
        let live = ownerSignedIn(task)
        if live, task.userId != nil { task.generation = identityGeneration }
        uploadQueue[task.blobId] = task
        return (live, persist(task, withBytes: true))
    }

    /// The owner's token now, when a 401 answered `token`, the one an
    /// attempt of `task` sent, and the owner has another since (the
    /// transport refreshed it): the owner is still signed in and the attempt
    /// is still the task's. `nil` otherwise.
    private func refreshedToken(for task: UploadTask, replacing token: String) -> String? {
        guard !isShutdown, let userId = task.userId else { return nil }
        let identity = runContext().identity
        guard identity.userId == userId, let current = identity.token, current != token else { return nil }
        if let queued = uploadQueue[task.blobId] {
            guard queued.reservation == task.reservation, queued.attempt == task.attempt, queued.uploading else { return nil }
        } else if immediateUploads[task.blobId]?.reservation != task.reservation {
            return nil
        }
        return current
    }

    /// One PUT of a document upload with `token`, its owner's (`nil` for an
    /// unbound upload, which sends the transport's). A 401 is the token's:
    /// the transport's refresh-and-retry re-sends the attempt's own header,
    /// so when the owner has a new token since, the PUT is sent once more
    /// with it, which is what the transport's retry did before the header
    /// was pinned.
    @discardableResult
    private nonisolated func putOwnedDocumentBlob(
        _ task: UploadTask, options: BlobUploadSourceOptions, token: String?
    ) async throws -> Data {
        do {
            return try await putDocumentBlob(
                documentId: task.documentId, blobId: task.blobId, data: task.data, options: options, token: token,
                family: task.family, tags: task.tags, uploadToken: task.uploadToken
            )
        } catch let error as HttpError where error.status == 401 {
            guard let token, let refreshed = await refreshedToken(for: task, replacing: token) else { throw error }
            return try await putDocumentBlob(
                documentId: task.documentId, blobId: task.blobId, data: task.data, options: options, token: refreshed,
                family: task.family, tags: task.tags, uploadToken: task.uploadToken
            )
        }
    }

    /// Build the memory-cache key for a blob read/write. The disposition is
    /// part of the key so an inline read and an attachment read of the same
    /// blob cache separately, mirroring js-bao's `::disp=` cache-key suffix
    /// in `blobManager.ts`.
    private static func cacheKey(
        _ documentId: String,
        _ blobId: String,
        _ disposition: BlobDisposition
    ) -> String {
        return "\(documentId)::\(blobId)::disp=\(disposition.rawValue)"
    }

    /// The memory-cache key of `family`'s copy: the db3 family's are
    /// `db3::<id>::<blob>::disp=…`, so a copy one family fetched is never
    /// served by the other (the JS `memoryKey` rule).
    static func cacheKey(
        _ family: BlobRouteFamily,
        _ documentId: String,
        _ blobId: String,
        _ disposition: BlobDisposition
    ) -> String {
        "\(cachePrefix(family, documentId, blobId))::disp=\(disposition.rawValue)"
    }

    /// Every key of `family`'s copies of a blob starts with this.
    static func cachePrefix(_ family: BlobRouteFamily, _ documentId: String, _ blobId: String) -> String {
        switch family {
        case .documents: return "\(documentId)::\(blobId)"
        case .db3: return "db3::\(documentId)::\(blobId)"
        case .bucket: return "bucket::\(documentId)::\(blobId)"
        }
    }

    /// The route of a blob in `family`: `/documents/{documentId}/blobs/{blobId}`
    /// as it always was, or `/db3/{db3Id}/blobs/{blobId}` and
    /// `/blob-buckets/{bucket}/blobs/{blobId}` with each id encoded.
    /// The db3 and bucket families throw `.invalidArgument` for an id of
    /// exactly `.` or `..`.
    static func blobPath(_ family: BlobRouteFamily, documentId: String, blobId: String) throws -> String {
        switch family {
        case .documents:
            return "/documents/\(documentId)/blobs/\(blobId)"
        case .db3:
            let db3 = try URLEncoding.pathSegment(documentId, name: "db3Id")
            let blob = try URLEncoding.pathSegment(blobId, name: "blobId")
            return "/db3/\(db3)/blobs/\(blob)"
        case .bucket:
            let bucket = try URLEncoding.pathSegment(documentId, name: "bucket")
            let blob = try URLEncoding.pathSegment(blobId, name: "blobId")
            return "/blob-buckets/\(bucket)/blobs/\(blob)"
        }
    }

    /// Arm the single shared queue timer to run `processQueue()` in `delayMs`.
    ///
    /// Mirrors JS `scheduleQueueProcessing` (`src/client/internal/blobManager.ts`):
    /// at most one timer is pending at a time, and an already-armed timer that
    /// fires no later than the requested deadline is kept rather than replaced.
    /// The previous implementation spawned a fresh detached `Task` per failure,
    /// so a repeatedly failing upload accumulated concurrent retry passes —
    /// each of which re-selected the same task and bumped its `attempts`.
    ///
    /// **The whole method is one isolated, `await`-free decision region.** Under
    /// the lock this took two or three separate holds — `nextQueueDelayMs()`
    /// took one, the coalescing check took another, and storing the timer handle
    /// took a third — with a window for another pass to interleave in each gap.
    /// Atomicity strictly increases here. The post-hoc "store the handle only if
    /// this generation is still current" step the third hold needed is gone with
    /// it: the task is created and assigned inside this region, and its body
    /// cannot re-enter the actor before the region returns (its first act is a
    /// suspension). An `await` anywhere in here would reopen the
    /// double-arming class, which is why the structural test slices it.
    func scheduleQueueProcessing(delayMs: Int = 0) {
        guard !isShutdown else {
            clearQueueTimer()
            return
        }
        let delay = max(0, delayMs)
        let deadline = Date().timeIntervalSince1970 + Double(delay) / 1000.0

        // Nothing runnable: drop any pending timer, like JS's
        // `clearQueueTimer()` on an empty / fully paused queue. Runnable is
        // the one rule selection uses too, so the timer never fires for a
        // task selection cannot take.
        let context = runContext()
        let hasRunnable = uploadQueue.values.contains { isRunnable($0, in: context) }
        guard hasRunnable else {
            clearQueueTimer()
            return
        }
        // Coalesce: an existing timer that already fires by this deadline
        // covers this request. The small tolerance keeps a burst of
        // concurrent requests for the "same" deadline — each of which reads
        // its own `now` — from replacing each other's timer in turn.
        if let existing = queueTimerDeadline, existing <= deadline + Self.queueTimerCoalesceSlack {
            return
        }
        clearQueueTimer()
        queueTimerGeneration &+= 1
        queueTimerDeadline = deadline
        queueTimerStartCountValue += 1
        queueTimerTask = makeQueueTimer(delayMs: delay, generation: queueTimerGeneration)
    }

    /// The queue timer's body lives here, in a **`nonisolated`** factory, and
    /// not inline in `scheduleQueueProcessing()`. Two reasons, both load-bearing:
    ///
    /// * A `Task {}` created inside an isolated context **inherits the actor's
    ///   isolation**, so an inline timer would sleep and re-enter as an isolated
    ///   task and the claim reasoning below would silently change. (Phase D2's
    ///   `testIsolatedCompletionStepsDoNotEmit` records the same lesson for
    ///   `KvCache.makeFetchTask`.)
    /// * It keeps the word `await` out of the decision region above, which the
    ///   structural test slices on code anchors.
    ///
    /// `[weak self]` so a pending timer never keeps the manager alive — the
    /// property `deinit`'s safety argument depends on.
    private nonisolated func makeQueueTimer(delayMs: Int, generation: UInt64) -> Task<Void, Never> {
        Task { [weak self] in
            if delayMs > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
            }
            guard !Task.isCancelled, let self = self else { return }
            guard await self.claimQueueTimer(generation: generation) else { return }
            await self.processQueue()
        }
    }

    /// The generation check, as one isolated step.
    ///
    /// Actor isolation does **not** subsume the generation counter. The timer
    /// body sleeps *outside* isolation and re-enters here afterwards, so between
    /// its wake and this call another `scheduleQueueProcessing` can have
    /// superseded it — exactly the stale re-arm the counter exists to reject.
    /// A superseded generation declines to run and says so at debug level,
    /// which makes the failure mode this conversion is most likely to introduce
    /// greppable.
    ///
    /// Internal rather than private so the guard has a direct test — see
    /// `ActorizedBlobManagerTests.testASupersededGenerationDeclinesToRunTheQueue`.
    func claimQueueTimer(generation: UInt64) -> Bool {
        guard queueTimerGeneration == generation else {
            logger.debug(
                "Queue timer generation superseded; declining to process the queue",
                "generation=\(generation) current=\(queueTimerGeneration)"
            )
            return false
        }
        queueTimerTask = nil
        queueTimerDeadline = nil
        return true
    }

    /// Cancel any pending queue timer. Isolated (it was `…Locked` before).
    private func clearQueueTimer() {
        queueTimerGeneration &+= 1
        queueTimerTask?.cancel()
        queueTimerTask = nil
        queueTimerDeadline = nil
    }

    /// Milliseconds until the earliest runnable (`isRunnable(_:in:)`)
    /// queued task is due, or `nil` when nothing is runnable. Mirrors JS
    /// `computeNextDelay`.
    private func nextQueueDelayMs() -> Int? {
        let now = Date().timeIntervalSince1970
        let context = runContext()
        var minWait: Double?
        for task in uploadQueue.values where isRunnable(task, in: context) {
            let wait = max(0, task.nextAttemptAt - now)
            if minWait == nil || wait < minWait! { minWait = wait }
        }
        guard let minWait = minWait else { return nil }
        // Cap in the Double domain before converting (see `computeBackoff`).
        return Int(min(minWait * 1000.0, Double(backoffMax)).rounded(.up))
    }

    /// Re-arm the shared timer for whatever is due next, or clear it when the
    /// queue has nothing runnable left. Mirrors the `finally` block of JS
    /// `processUploadQueue`. Isolated and `await`-free, so the "what is due"
    /// read and the arming decision can no longer be split by another pass.
    private func rearmQueueTimer() {
        if let delay = nextQueueDelayMs() {
            scheduleQueueProcessing(delayMs: delay)
        } else {
            clearQueueTimer()
        }
    }

    /// `nonisolated` so the child uploads run off the actor — the conversion
    /// must not turn concurrent transfers into serialized ones.
    nonisolated func processQueue() async {
        let selection = await selectDueTasks()

        guard !selection.selected.isEmpty else {
            // Every slot is busy: the in-flight uploads re-arm the timer when
            // they finish. Re-arming here would ask for a zero delay (the due
            // task is runnable, just unschedulable) and spin.
            guard !selection.saturated else { return }
            // Nothing due yet — make sure the shared timer is armed for the
            // earliest deadline instead of dropping the queue on the floor.
            await rearmQueueTimer()
            return
        }

        await withTaskGroup(of: Void.self) { group in
            for selected in selection.selected {
                group.addTask { [weak self] in
                    if selected.task.isSession {
                        await self?.runSessionUploadTask(selected.task, token: selected.token)
                    } else {
                        await self?.runUploadTask(selected.task, token: selected.token)
                    }
                }
            }
            await group.waitForAll()
        }
    }

    /// Select tasks and mark them in-flight in **one isolated, `await`-free
    /// region**, so concurrent passes can never select the same task twice.
    /// `now` is read inside the region too — reading it outside left a window
    /// where two passes filtered against different clocks. This is the
    /// #2056 guard itself; an `await` in here reopens the double-selection class.
    ///
    /// An owned task's credentials are taken here too, session or document,
    /// from the same single read of the identity that decided it is
    /// runnable: the token whose user is the task's. Its attempt sends that
    /// token whatever is signed in by the time the request leaves or is
    /// retried, and takes a new attempt token, so an outcome that answers
    /// after a change of user finds a newer one and changes nothing.
    private func selectDueTasks() -> (selected: [SelectedUpload], saturated: Bool) {
        guard !isShutdown else { return ([], true) }
        var available = uploadConcurrency - activeUploads
        guard available > 0 else { return ([], true) }

        let context = runContext()
        let candidates = uploadQueue.values
            .filter { isRunnable($0, in: context) }
            .sorted(by: { $0.nextAttemptAt < $1.nextAttemptAt })

        let now = Date().timeIntervalSince1970
        var selected: [SelectedUpload] = []
        for var task in candidates {
            if available <= 0 { break }
            guard task.nextAttemptAt <= now else { continue }
            task.uploading = true
            task.updatedAt = now
            let owned = task.userId != nil
            if owned { task.attempt &+= 1 }
            uploadQueue[task.blobId] = task
            persist(task)
            activeUploads += 1
            available -= 1
            selected.append(SelectedUpload(task: task, token: owned ? context.identity.token : nil))
        }
        return (selected, available <= 0)
    }

    /// Run one attempt for a queued task, then re-arm the shared timer.
    /// Mirrors JS `runUploadTask` plus the `finally` that reschedules.
    ///
    /// `nonisolated`: the transfer and all four emits stay off the actor, and
    /// the bookkeeping hops onto it as one isolated step each. `token` is the
    /// one taken at selection for an owned task, `nil` for an unbound one.
    private nonisolated func runUploadTask(_ task: UploadTask, token: String?) async {
        // Mirror JS `runUploadTask`: progress frame when the attempt
        // actually starts (#996).
        emitUploadProgress(task, status: "uploading")
        noteAttemptStarted(task)

        do {
            // The transfer runs in its own task whose cancel handle the queue
            // entry holds, so a batch delete that removes the entry stops the
            // PUT (CSO-6245-011). A cancel of this run still reaches it.
            guard let transfer = await startQueuedTransfer(task, token: token) else {
                await rearmQueueTimer()
                return
            }
            let body = try await withTaskCancellationHandler {
                try await transfer.value
            } onCancel: {
                transfer.cancel()
            }

            // An attempt that is no longer the task's (its user signed out,
            // or it was cancelled) completes nothing and emits nothing.
            if let queueEmpty = await completeUploadTask(task, answer: UploadAnswer.parse(body)) {
                // Mirror JS `emitUploadComplete`: carry the full queue record.
                // `task.attempts` counts the failed attempts; this one, which
                // succeeded, is the next.
                emit?(BlobUploadCompletedEvent(
                    documentId: task.documentId,
                    blobId: task.blobId,
                    queueId: task.queueId,
                    filename: task.filename,
                    contentType: task.contentType,
                    numBytes: task.data.count,
                    attempts: task.attempts + 1,
                    retainLocal: task.retainLocal,
                    updatedAt: Date().timeIntervalSince1970
                ))
                if queueEmpty {
                    emit?(BlobsQueueDrainedEvent())
                }
            }
        } catch {
            // JS `runUploadTask` classifies the error before deciding what to
            // do with the task (`shouldQueueError`,
            // `src/client/internal/blobManager.ts:1188-1192`). A permanent
            // rejection (a 4xx other than 408/409/429) is terminal: retrying
            // it re-sends the same bytes to the same rejection forever.
            let queueable = Self.shouldQueueError(error, family: task.family)
            let outcome = await recordUploadFailure(task, error: error, queueable: queueable)

            if let failedTask = outcome.failedTask, !queueable {
                // JS `handleUploadFailure` (non-queueable): the queue record and
                // the locally-retained bytes are already gone (both dropped in
                // the isolated step above); emit a single terminal
                // `willRetry: false` and let the queue drain. No progress frame
                // — the task no longer exists.
                emitTerminalUploadFailure(failedTask)
                if outcome.queueEmpty {
                    emit?(BlobsQueueDrainedEvent())
                }
            } else if let failedTask = outcome.failedTask {
                // Mirror JS `emitUploadFailed`: emit on every failed attempt
                // (not just the first), carrying the updated queue record so
                // subscribers see the incremented `attempts`, the backoff
                // `nextAttemptAt`, and the latest `lastError`. The task stays
                // queued, so `willRetry: true` — a *queueable* failure (5xx,
                // 408/409/429, network) retries indefinitely at the
                // `backoffMax` cap, matching JS.
                emit?(BlobUploadFailedEvent(
                    documentId: failedTask.documentId,
                    blobId: failedTask.blobId,
                    queueId: failedTask.queueId,
                    filename: failedTask.filename,
                    contentType: failedTask.contentType,
                    numBytes: failedTask.data.count,
                    attempts: failedTask.attempts,
                    retainLocal: failedTask.retainLocal,
                    lastError: failedTask.lastError,
                    lastErrorCode: failedTask.lastErrorCode,
                    willRetry: true,
                    nextAttemptAt: failedTask.nextAttemptAt,
                    updatedAt: failedTask.updatedAt
                ))
                // JS `handleUploadFailure` parity: progress frame with
                // the queued-for-retry state (#996).
                emitUploadProgress(failedTask, status: failedTask.paused ? "paused" : "pending")
            }
        }

        await rearmQueueTimer()
    }

    /// Success bookkeeping. Removing the task clears its in-flight marker with
    /// it. Returns whether the queue is now empty, or `nil` when the attempt
    /// of an owned task is no longer the task's (a change of user or a cancel
    /// came first): nothing is completed. An unbound task completes as it
    /// always did.
    private func completeUploadTask(_ task: UploadTask, answer: UploadAnswer) -> Bool? {
        activeUploads = max(0, activeUploads - 1)
        guard !isShutdown else { return nil }
        _ = runContext()
        if task.userId != nil {
            guard let current = uploadQueue[task.blobId], current.attempt == task.attempt else { return nil }
        }
        // An upload of the same id made since this one was removed is not
        // this one's to complete (CSO-6247-009).
        if let current = uploadQueue[task.blobId], current.reservation != task.reservation { return nil }
        if let removed = uploadQueue.removeValue(forKey: task.blobId) { unpersist(removed) }
        // JS `handleUploadSuccess`: a db3 or bucket upload made with
        // `retainLocal: false` keeps no local copy once it lands, queued or not.
        if task.family != .documents, task.retainLocal == false {
            evict(documentId: task.documentId, blobId: task.blobId, family: task.family)
        } else {
            landedUploadCopy(task, answer: answer)
        }
        return uploadQueue.isEmpty
    }

    /// Failure bookkeeping, as **one isolated, `await`-free region**. It
    /// deliberately re-reads `uploadQueue[task.blobId]` rather than trusting the
    /// copy taken before the upload `await`: a task cancelled (or drained)
    /// mid-flight is simply gone, and there is nothing to unmark. That was
    /// already true under the lock and must not be "simplified" away here —
    /// an actor releases isolation at every suspension point, so the pre-await
    /// copy is even less trustworthy than it was.
    private func recordUploadFailure(
        _ task: UploadTask,
        error: Error,
        queueable: Bool
    ) -> (failedTask: UploadTask?, queueEmpty: Bool) {
        activeUploads = max(0, activeUploads - 1)
        guard !isShutdown else { return (nil, false) }
        _ = runContext()
        guard var updatedTask = uploadQueue[task.blobId] else {
            return (nil, uploadQueue.isEmpty)
        }
        // Another upload of the id, made since this one was removed, records
        // nothing of this attempt (CSO-6247-009); nor does an owned task's
        // attempt that is no longer its own.
        if updatedTask.reservation != task.reservation { return (nil, false) }
        if updatedTask.userId != nil, updatedTask.attempt != task.attempt {
            return (nil, false)
        }
        updatedTask.attempts += 1
        updatedTask.lastError = error.localizedDescription
        updatedTask.lastErrorCode = Self.serverCode(of: error)
        let now = Date().timeIntervalSince1970
        updatedTask.updatedAt = now

        guard queueable else {
            // Terminal: drop the queue record entirely and release the retained
            // bytes, mirroring JS `handleUploadFailure`'s non-queueable branch.
            // The matching terminal event is emitted by the nonisolated caller.
            uploadQueue.removeValue(forKey: task.blobId)
            evict(documentId: updatedTask.documentId, blobId: updatedTask.blobId, family: updatedTask.family)
            unpersist(updatedTask)
            return (updatedTask, uploadQueue.isEmpty)
        }

        // Clear the in-flight marker on the failure path so the task
        // becomes eligible again once its backoff elapses.
        updatedTask.uploading = false
        updatedTask.cancelQueuedTransfer = nil
        let delay = computeBackoff(attempts: updatedTask.attempts)
        updatedTask.nextAttemptAt = now + Double(delay) / 1000.0
        uploadQueue[task.blobId] = updatedTask
        persist(updatedTask)
        return (updatedTask, false)
    }

    /// Emit `blobs:upload-progress` with the full queue record, mirroring
    /// JS `emitUploadProgress` (`src/client/internal/blobManager.ts`).
    /// `status` ∈ `"queued" | "uploading" | "pending" | "paused"`.
    ///
    /// `nonisolated`, like every emit helper here: the closure runs app code.
    private nonisolated func emitUploadProgress(_ task: UploadTask, status: String) {
        emit?(BlobUploadProgressEvent(
            documentId: task.documentId,
            blobId: task.blobId,
            queueId: task.queueId,
            filename: task.filename,
            contentType: task.contentType,
            numBytes: task.data.count,
            status: status,
            attempts: task.attempts,
            nextAttemptAt: task.nextAttemptAt,
            retainLocal: task.retainLocal,
            lastError: task.lastError,
            updatedAt: task.updatedAt
        ))
    }

    /// `task.attempts` counts the attempts that failed; the one starting is
    /// the next, as the JS client numbers it.
    private nonisolated func noteAttemptStarted(_ task: UploadTask) {
        attemptStarted?(BlobUploadAttemptStart(
            documentId: task.documentId, blobId: task.blobId, attempt: task.attempts + 1, numBytes: task.data.count,
            userId: task.userId ?? currentIdentity?().userId
        ))
    }

    /// Terminal failure path, emit half: one `blobs:upload-failed` with
    /// `willRetry: false`. Mirrors the non-queueable branch of JS
    /// `handleUploadFailure` (`src/client/internal/blobManager.ts:1348-1355`),
    /// which deletes the upload record, calls `deleteBlobBytes`, and emits the
    /// terminal event.
    ///
    /// The state half — dropping the queue record and releasing the
    /// locally-retained bytes — is the caller's, and it happens in an isolated
    /// step. The two used to be one method; they are split because the
    /// state work belongs on the actor and the emit must not run there.
    private nonisolated func emitTerminalUploadFailure(_ task: UploadTask) {
        emit?(BlobUploadFailedEvent(
            documentId: task.documentId,
            blobId: task.blobId,
            queueId: task.queueId,
            filename: task.filename,
            contentType: task.contentType,
            numBytes: task.data.count,
            attempts: task.attempts,
            retainLocal: task.retainLocal,
            lastError: task.lastError,
            lastErrorCode: task.lastErrorCode,
            willRetry: false,
            nextAttemptAt: task.nextAttemptAt,
            updatedAt: task.updatedAt
        ))
    }

    private nonisolated func emitUploadPaused(_ task: UploadTask) {
        emit?(BlobUploadPausedEvent(
            documentId: task.documentId,
            blobId: task.blobId,
            queueId: task.queueId,
            filename: task.filename,
            contentType: task.contentType,
            numBytes: task.data.count,
            attempts: task.attempts,
            retainLocal: task.retainLocal,
            updatedAt: task.updatedAt
        ))
    }

    private nonisolated func emitUploadResumed(_ task: UploadTask) {
        emit?(BlobUploadResumedEvent(
            documentId: task.documentId,
            blobId: task.blobId,
            queueId: task.queueId,
            filename: task.filename,
            contentType: task.contentType,
            numBytes: task.data.count,
            attempts: task.attempts,
            retainLocal: task.retainLocal,
            updatedAt: task.updatedAt
        ))
    }

    nonisolated func computeBackoff(attempts: Int) -> Int {
        return Self.uploadBackoffMs(attempts: attempts, baseMs: backoffBase, maxMs: backoffMax)
    }

    /// Whether a failed upload attempt should be requeued for retry.
    ///
    /// Port of the JS client's `shouldQueueError`
    /// (`src/client/internal/blobManager.ts:1305-1318`):
    ///
    /// - `408` (request timeout), `409` (conflict) and `429` (rate limited)
    ///   are retryable even though they are 4xx; a db3 or bucket `409` is
    ///   terminal (`shouldQueueError(_:family:)`).
    /// - Any `5xx` is retryable — the server may recover.
    /// - Every other `4xx` (400 validation, 401, 403, 404, 413, …) is
    ///   permanent: retrying re-sends the same bytes to the same rejection
    ///   forever, pinning them in memory and re-emitting a failure every
    ///   backoff interval.
    /// - Everything else — network failures (`URLError`), transport errors,
    ///   any error carrying no HTTP status — is retryable, matching JS's
    ///   `isNetworkError` branch and its `return true` fallthrough.
    ///
    /// A refresh-time transport failure takes that last branch: no HTTP
    /// response was received, so the error carries `status == 0` and never
    /// reaches the terminal `status >= 400` case. It used to arrive here as a
    /// synthetic `HttpError(status: 401)`, which is what dropped the upload;
    /// the fix is at the throw site in `HttpClient.fetchWithRefresh`,
    /// so no rule here needs to know how that failure is spelled.
    /// `BlobRefreshOutageTests` pins the behavior end to end.
    static func shouldQueueError(_ error: Error, family: BlobRouteFamily) -> Bool {
        // A db3 or bucket 409 says other bytes are stored under the id, or
        // (db3 `NOT_A_DB3`) that the document is not a db3: no retry changes
        // either. A document upload's 409 is still retried.
        if family == .db3 || family == .bucket, let httpError = error as? HttpError, httpError.status == 409 {
            return false
        }
        return shouldQueueError(error)
    }

    static func shouldQueueError(_ error: Error) -> Bool {
        if let httpError = error as? HttpError {
            let status = httpError.status
            if status == 408 || status == 409 || status == 429 { return true }
            if status >= 500 { return true }
            if status >= 400 { return false }
        }
        // Network / transport failures and anything without a status: retry.
        return true
    }

    /// Test-visible: whether any locally-retained bytes are still cached for
    /// this blob under any disposition. A terminal upload failure must release
    /// them (JS `handleUploadFailure` → `deleteBlobBytes`).
    func hasCachedBytes(documentId: String, blobId: String, family: BlobRouteFamily = .documents) -> Bool {
        let prefix = Self.cachePrefix(family, documentId, blobId)
        return memoryBlobs.keys.contains { $0 == prefix || $0.hasPrefix("\(prefix)::") }
    }

    /// Pure exponential-backoff delay for a queued upload retry, split out so
    /// it can be unit tested independently of the manager's isolation and queue
    /// state.
    ///
    /// The cap is applied in the `Double` domain *before* converting to `Int`.
    /// Doing the `min` in `Int` (the old `min(Int(delay), maxMs)`) traps once
    /// `baseMs * 2^(attempts-1)` exceeds `Int.max` — from `attempts == 54` on
    /// with the production 2000ms base — and the trap aborts the whole process
    /// before the cap can clamp anything. In `Double`, an overflowing
    /// `pow` simply yields `.infinity`, which `min` discards in favour of the
    /// finite cap, so the final `Int(...)` is always in range. The explicit
    /// non-finite guard covers a NaN input as well.
    ///
    /// Mirrors the JS reference (`src/client/internal/blobManager.ts`
    /// `computeBackoff`), including its `max(0, attempts - 1)` exponent clamp.
    static func uploadBackoffMs(attempts: Int, baseMs: Int, maxMs: Int) -> Int {
        // `Double(attempts) - 1` rather than `attempts - 1`: the Int form
        // would itself overflow for `attempts == Int.min`.
        let exponent = max(0.0, Double(attempts) - 1.0)
        let delay = Double(baseMs) * pow(2.0, exponent)
        guard delay.isFinite else { return maxMs }
        return Int(min(delay, Double(maxMs)))
    }

    private nonisolated func hashSHA256Base64(_ data: Data) -> String {
        Self.sha256Base64(data)
    }

    /// The server's error `code` an upload failure carries, for the failed
    /// event's `lastErrorCode`; `nil` for a failure that reached no server.
    static func serverCode(of error: any Error) -> String? {
        (error as? HttpError)?.serverCode
    }

    /// The base64 SHA-256 the upload routes check (`X-Blob-Sha256`).
    static func sha256Base64(_ data: Data) -> String {
        let hash = SHA256.hash(data: data)
        return Data(hash).base64EncodedString()
    }
}

// MARK: - Supporting Types

/// `Sendable` since #2172 — it crosses the manager's actor boundary on every
/// selection and bookkeeping step. Every field already was.
struct UploadTask: Sendable {
    let blobId: String
    let documentId: String
    let data: Data
    let options: BlobUploadSourceOptions
    let sha256: String
    var attempts: Int
    var lastError: String?
    var paused: Bool = false
    /// In-flight marker, mirroring the JS record's `status === "uploading"`.
    /// Set synchronously in the same isolated step that snapshots the queue
    /// when a `processQueue()` pass selects the task, and cleared on every exit
    /// path (success removes the task outright; failure clears it; a cancelled
    /// task is already gone). Without it, concurrent passes re-select the same
    /// task and each bumps `attempts`.
    var uploading: Bool = false
    var nextAttemptAt: TimeInterval = 0
    var updatedAt: TimeInterval = Date().timeIntervalSince1970
    /// When the upload was first queued, as JS records it.
    var createdAt: TimeInterval = Date().timeIntervalSince1970

    // The session-upload fields. A document upload keeps their defaults and
    // behaves exactly as it did before they existed.

    /// Where each attempt PUTs: the document's blob route, the db3's blob
    /// route or the session's attachment route.
    var destination: UploadDestination = .document
    /// The user the upload was queued by: always set for a session upload,
    /// and for a document upload queued while a user was signed in. It is
    /// listed and attempted only while that user is signed in, with their
    /// token. `nil` is an unbound document upload, as before.
    var userId: String?
    /// The identity generation the task was queued or re-adopted under.
    var generation: UInt64 = 0
    /// A session upload the server refused: kept, with its bytes, until
    /// `resume` retries it or `cancel` drops it.
    var failed = false
    /// The refusal a failed upload's waiters throw.
    var failure: (any Error)?
    /// The server's `code` for a failed upload.
    var lastErrorCode: String?
    /// Taken by each attempt of an owned upload; a user change, a cancel
    /// and, for a session upload, a pause, a resume or the session observed
    /// gone take a new one, so whatever an earlier attempt answers changes
    /// nothing.
    var attempt: UInt64 = 0
    /// Cancels the session attempt in flight.
    var cancelTransfer: (@Sendable () -> Void)?
    /// Cancels the transfers in flight of a queued document or db3 upload;
    /// only a db3 batch delete calls it (CSO-6245-011).
    var cancelQueuedTransfer: (@Sendable () -> Void)?
    /// A bucket upload's tags (`X-Blob-Tags`); `nil` for every other upload.
    var tags: [String]?
    /// A db3 upload slot's token (`X-Blob-Upload-Token`); `nil` for every other upload.
    var uploadToken: String?
    /// This upload, as distinct from any other upload of the same blob id:
    /// taken when the upload is made or restored and kept by every copy of
    /// it. The queue is keyed by blob id, and an id the caller names can be
    /// queued again once its upload was deleted, so an attempt checks the
    /// entry it finds is still its own upload before it starts or applies
    /// its outcome (CSO-6247-009); the attempt token alone restarts at each
    /// upload and can match.
    let reservation = UUID()

    /// The queue identifier. Mirrors JS, where `queueId === blobId`.
    var queueId: String { blobId }
    var filename: String { options.filename ?? blobId }
    var contentType: String { options.contentType ?? "application/octet-stream" }
    var retainLocal: Bool? { options.retainLocal }

    var isSession: Bool { sessionId != nil }

    /// The route family a document or db3 upload uses; a session upload's
    /// local copy is kept as a document one is.
    var family: BlobRouteFamily {
        switch destination {
        case .db3: return .db3
        case .bucket: return .bucket
        case .document, .agentSession: return .documents
        }
    }

    /// The memory-cache key of the upload's bytes, under its disposition.
    var cacheKey: String {
        BlobManager.cacheKey(family, documentId, blobId, options.disposition ?? .inline)
    }

    var sessionId: String? {
        if case .agentSession(let sessionId) = destination { return sessionId }
        return nil
    }

    var attachment: AgentSessionAttachment {
        AgentSessionAttachment(blobId: blobId, filename: filename, contentType: contentType, numBytes: data.count)
    }

    /// What a failed upload throws to its waiters: the refusal itself, or,
    /// for one restored from storage, an `HttpError` carrying its server code
    /// (JS `failureOf` rebuilds the same).
    var failureError: any Error {
        failure ?? HttpError(status: 0, message: lastError ?? "Upload failed", serverCode: lastErrorCode)
    }

    var sessionStatus: AgentSessionUploadStatus {
        let state: AgentSessionUploadStatus.State = failed ? .failed : paused ? .paused : uploading ? .uploading : .pending
        return AgentSessionUploadStatus(
            blobId: blobId, filename: filename, contentType: contentType, numBytes: data.count, state: state,
            attempts: attempts, nextAttemptAt: nextAttemptAt, updatedAt: updatedAt,
            lastError: failed ? nil : lastError,
            error: failed ? AgentSessionUploadStatus.Failure(code: lastErrorCode, message: lastError ?? "Upload failed") : nil
        )
    }
}

extension UploadTask {
    /// The status a record stores: `uploaded` is never written.
    var persistedStatus: String {
        failed ? "failed" : paused ? "paused" : uploading ? "uploading" : "pending"
    }

    /// The JS `UploadRecord` for this task, times in ms since the epoch.
    var persistedRecord: PersistedUploadRecord {
        var record = PersistedUploadRecord(
            queueId: queueId,
            documentId: documentId,
            blobId: blobId,
            filename: filename,
            contentType: contentType,
            sha256Base64: sha256,
            disposition: options.disposition?.rawValue,
            retainLocal: options.retainLocal,
            numBytes: data.count,
            status: persistedStatus,
            attempts: attempts,
            nextAttemptAt: Self.milliseconds(nextAttemptAt),
            createdAt: Self.milliseconds(createdAt),
            updatedAt: Self.milliseconds(updatedAt),
            lastError: lastError,
            lastErrorCode: lastErrorCode,
            destination: destination == .document ? nil : destination,
            tags: tags
        )
        record.uploadToken = uploadToken
        return record
    }

    /// A task restored from `record` for `userId`, as JS
    /// `hydrateUploadsForIdentity` restores one: `uploading` comes back
    /// `pending`, `paused` and `failed` stay.
    init(restoring record: PersistedUploadRecord, data: Data, userId: String, generation: UInt64) {
        let sha256 = record.sha256Base64.isEmpty ? BlobManager.sha256Base64(data) : record.sha256Base64
        self.init(
            blobId: record.blobId,
            documentId: record.documentId,
            data: data,
            options: BlobUploadSourceOptions(
                filename: record.filename,
                contentType: record.contentType,
                sha256Base64: sha256,
                disposition: record.disposition.flatMap(BlobDisposition.init(rawValue:)),
                retainLocal: record.retainLocal
            ),
            sha256: sha256,
            attempts: record.attempts,
            lastError: record.lastError
        )
        paused = record.status == "paused"
        failed = record.status == "failed"
        lastErrorCode = record.lastErrorCode
        nextAttemptAt = record.nextAttemptAt / 1000
        createdAt = record.createdAt / 1000
        updatedAt = record.updatedAt / 1000
        destination = record.destination ?? .document
        tags = record.tags
        if case .db3 = destination { uploadToken = record.uploadToken }
        self.userId = userId
        self.generation = generation
    }

    private static func milliseconds(_ seconds: TimeInterval) -> Double {
        (seconds * 1000).rounded()
    }
}

/// A blob's local copy: its bytes, and, read by the db3 and bucket cache
/// rules, the tag that came with those bytes, when it was last confirmed and
/// the user it was kept under.
struct LocalBlobCopy: Sendable, Equatable {
    var data: Data
    var etag: String?
    var confirmedAt: TimeInterval
    var userId: String?
}

/// An upload a successful db3 or bucket delete of `userId`'s removed.
struct DeletedUpload: Hashable, Sendable {
    let userId: String
    let destination: UploadDestination
    let blobId: String
}

/// An upload this manager has queued or attempted, by the user it is bound
/// to (`nil` when it is unbound, which is never stored) and its blob id.
struct KnownUpload: Hashable, Sendable {
    let userId: String?
    let blobId: String
}

/// Where an upload goes.
enum UploadDestination: Sendable, Equatable, Hashable {
    /// `/documents/{documentId}/blobs/{blobId}`.
    case document
    /// `/db3/{db3Id}/blobs/{blobId}`, the db3 being the upload's document.
    case db3(String)
    /// `/agent-sessions/{sessionId}/attachments/{blobId}`.
    case agentSession(String)
    /// `/blob-buckets/{bucket}/blobs/{blobId}`, the bucket (its id or key, as
    /// the caller gave it) being the upload's document.
    case bucket(String)
}

/// Which routes a blob is reached through: `documents/:id/blobs/*`, or a
/// db3's own `db3/:id/blobs/*`. The two keep their local copies apart, and
/// the db3 family follows the JS client's offline rules.
enum BlobRouteFamily: Sendable, Equatable, Hashable {
    case documents
    case db3
    /// A bucket's `blob-buckets/:bucket/blobs/*` routes.
    case bucket

    /// Whether uploads wait in the queue while the client may not use the
    /// network, and a read with no local copy throws `.offline`: the db3 and
    /// bucket families.
    var queuesWhileOffline: Bool { self != .documents }

    /// Whether local copies follow the cache rules (bound to a user, capped,
    /// revalidated when 30 minutes old, removed on a 403 or 404): the db3 and
    /// bucket families.
    var keepsCacheRules: Bool { self != .documents }
}

/// The token in force, the user it names, and the auth epoch: a count the
/// client advances in the same step that installs a token for another user
/// or clears it, so a change of user is seen with the token that made it.
struct UploadIdentity: Sendable, Equatable {
    let token: String?
    let userId: String?
    var epoch: UInt64 = 0
}

/// A task a selection pass took, with the token an owned task's attempt
/// sends (`nil` for an unbound document task).
struct SelectedUpload: Sendable {
    let task: UploadTask
    let token: String?
}

/// One `waitUntilUploaded` in progress.
struct UploadWaiter: Sendable {
    let id: UUID
    let continuation: CheckedContinuation<AgentSessionAttachment, any Error>
}

struct CompletedSessionUpload: Sendable {
    let sessionId: String
    let attachment: AgentSessionAttachment
}

public struct BlobUploadResult: Sendable {
    public let blobId: String
    public let numBytes: Int
    public let contentType: String
    public let bytesTransferred: Int?
}

/// Status of a tracked upload. Field-for-field mirror of the JS
/// `BlobUploadStatus` returned by `uploads()`.
public struct BlobUploadStatus: Sendable {
    public let queueId: String
    public let documentId: String
    public let blobId: String
    public let filename: String
    public let contentType: String
    public let numBytes: Int
    public let status: String
    public let attempts: Int
    public let nextAttemptAt: TimeInterval
    public let retainLocal: Bool?
    public let lastError: String?
    public let updatedAt: TimeInterval
}

public struct BlobListResult: Sendable, Codable {
    public let items: [BlobInfo]
}

public struct BlobInfo: Sendable, Codable {
    public let blobId: String
    public let filename: String?
    public let contentType: String?
    public let numBytes: Int?
    public let sha256: String?
    public let createdAt: String?
    public let disposition: String?
    /// The user id of the member who uploaded a db3 blob; `nil` when the app
    /// stored it, and for a document blob, whose routes do not send it.
    /// - Stability: beta
    public let createdBy: String?
    /// The entity tag a db3 blob's download answers; `nil` for a document blob.
    /// - Stability: beta
    public let etag: String?
    /// `uploaded`.
    /// - Stability: beta
    public let status: String?
    /// A signed read URL of a db3 blob, on a `list` page asked for with
    /// `signedUrls: true`; `nil` otherwise.
    /// - Stability: beta
    public let signedUrl: String?
    /// When `signedUrl` stops working, in unix seconds.
    /// - Stability: beta
    public let signedUrlExpiresAt: Int?
}

// MARK: - ULID Generator

enum ULID {
    private static let encoding: [Character] = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    static func generate() -> String {
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        var chars = [Character](repeating: "0", count: 26)

        // Encode 10-char timestamp (48-bit ms) in Crockford's Base32, big-endian
        var t = now
        for i in stride(from: 9, through: 0, by: -1) {
            chars[i] = encoding[Int(t & 0x1F)]
            t >>= 5
        }

        // Encode 16 chars of randomness
        for i in 10..<26 {
            chars[i] = encoding[Int.random(in: 0..<32)]
        }

        return String(chars)
    }
}

/// One upload attempt beginning: where the blob goes, and which attempt it is
/// (1 for the first).
struct BlobUploadAttemptStart: Sendable {
    let documentId: String
    let blobId: String
    let attempt: Int
    let numBytes: Int
    /// The user whose upload it is: its owner, or for an unbound upload the
    /// user signed in as the attempt begins (`nil`: nobody).
    let userId: String?
}

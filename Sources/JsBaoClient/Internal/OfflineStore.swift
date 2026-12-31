import Foundation

/// Manages offline storage for metadata, grants, analytics, and JWT persistence.
/// Replaces IndexedDB-based OfflineStore from the JS client with SQLite-backed storage.
///
/// ## An actor (Phase D2)
///
/// This is one of the async-domain service managers: every operation on it
/// already awaited the storage provider, so there was nothing synchronous worth
/// preserving. Actor isolation replaces the `NSLock` + `@unchecked Sendable`
/// pair outright — no snapshot holder survives, so the whole type is
/// compiler-checked. The provider accessors that used to be synchronous
/// (`setStorageProvider`, `setAuthStorageProvider`, `getStorageProvider`) are
/// isolated now and their callers `await`; `DocumentManager` is the only one in
/// the client, and both of its call sites already sat in `async` functions.
public actor OfflineStore {
    private var storageProvider: StorageProvider?
    private var authStorageProvider: StorageProvider?
    private var currentNamespace: String?
    private var isInitialized = false
    /// Set by `closeStorage`, and never cleared: a closed store binds no
    /// provider and opens no file again (see `closeStorage`).
    private var isClosed = false

    // Store names matching JS constants
    /// The store every user's document metadata shared before per-user
    /// storage, keyed by document id alone. Quarantined: nothing reads it,
    /// and only a `wipeLocal` logout (`clearAllDocumentData`) clears it. A row in it
    /// carries no owner, and the first user to sign in after an upgrade is
    /// not necessarily the one who wrote it, so loading or adopting it would
    /// hand one user's pending creates to another.
    static let legacyStoreMetaDocs = "meta"
    static let storeGrants = "grants"
    static let storeAnalytics = "analytics"
    static let storeAnalyticsMeta = "analyticsMeta"
    static let storeAuth = "auth"
    static let storeKv = "kv"

    /// The analytics queue's row for one user. The app's SQLite file is
    /// shared by every user who signs in on the device, so the key is what
    /// keeps one user's unsent events from being restored under another.
    private static func analyticsQueueKey(userId: String) -> String { "queue:\(userId)" }
    private static let analyticsMetaKey = "metadata"

    public init() {}

    // MARK: - Provider Setup

    /// Bind the provider for metadata and the other general stores. Ignored
    /// once the store is closed.
    public func setStorageProvider(_ provider: StorageProvider) {
        guard !isClosed else { return }
        self.storageProvider = provider
    }

    /// Bind the provider for the JWT and the other auth records. Ignored once
    /// the store is closed.
    public func setAuthStorageProvider(_ provider: StorageProvider) {
        guard !isClosed else { return }
        self.authStorageProvider = provider
    }

    public func getStorageProvider() -> StorageProvider? {
        storageProvider
    }

    // MARK: - Initialization

    /// Bind the storage provider for an app and user, at most once per
    /// namespace. A `SQLiteStorageProvider` given a path opens that one file
    /// for every namespace, so binding does not separate users; the
    /// metadata store name does (`metadataStore(appId:userId:)`).
    ///
    /// The three steps are the same three the `NSLock` version had — read the
    /// decision from isolated state, `await` the provider's `initialize` with
    /// nothing held, then write the result back — and the reentrancy story is
    /// unchanged with it: the `await` is a suspension point, so two concurrent
    /// first calls for the same namespace can both pass the guard and both
    /// initialize. That was equally true under the lock (it was released across
    /// the same `await`), and every `StorageProvider` in the client treats a
    /// repeated `initialize` for the same namespace as idempotent. Converting
    /// this to a single-flight would be a behavior change, not part of the
    /// conversion, so it is deliberately left alone.
    public func ensureMetadataDb(appId: String, userId: String) async throws {
        let namespace = "\(appId):\(userId)"
        guard let provider = storageProvider else { return }
        if currentNamespace == namespace && isInitialized { return }

        try await provider.initialize(namespace: namespace)

        // A close that ran while the provider was opening has the last word.
        guard !isClosed else { return }
        currentNamespace = namespace
        isInitialized = true
    }

    // MARK: - Metadata Operations

    /// The document metadata of one app and user, keyed by document id. The
    /// app's SQLite file is shared by every user who signs in on the device,
    /// so the store name is what keeps one user's rows (pending creates
    /// among them) from loading for another. Same naming as the upload
    /// queue's stores; the JS client gets the same split from its per-user
    /// database.
    ///
    /// No row is persisted without an owner: with an empty `userId` every
    /// metadata operation below writes nothing and reads nothing, as the JS
    /// client's `if (!ctx.userId) return` guard does. A write refused that
    /// way reports `false`, and `DocumentManager` replays it under the user
    /// the client binds. The provider is still bound first, as before: the
    /// document content store and the other stores in the file rely on a
    /// metadata call having opened it.
    static func metadataStore(appId: String, userId: String) -> String {
        "\(metadataStorePrefix)\(appId):\(userId)"
    }

    /// The prefix every user's metadata store name starts with.
    static let metadataStorePrefix = "meta:"

    public func loadAllMetadata(appId: String, userId: String) async throws -> [LocalMetadataEntry] {
        try await ensureMetadataDb(appId: appId, userId: userId)
        guard !userId.isEmpty else { return [] }
        guard let provider = storageProvider else { return [] }

        var results: [LocalMetadataEntry] = []
        try await provider.iterate(store: Self.metadataStore(appId: appId, userId: userId)) { (record: StorageRecord<LocalMetadataEntry>) in
            results.append(record.value)
        }
        return results
    }

    public func putMetadata(appId: String, userId: String, record: LocalMetadataEntry) async throws {
        _ = try await putMetadataReporting(appId: appId, userId: userId, record: record)
    }

    /// `putMetadata`, but reporting whether anything was actually written.
    ///
    /// With no provider bound this silently wrote nothing, which on a cold
    /// start is how a `documents.create` — metadata-only since #3200 — could
    /// return successfully and leave no durable trace at all. The caller uses
    /// the answer to remember the row and replay it when storage binds. A
    /// write with no user is not taken either: the row would have no owner.
    @discardableResult
    public func putMetadataReporting(
        appId: String, userId: String, record: LocalMetadataEntry
    ) async throws -> Bool {
        try await ensureMetadataDb(appId: appId, userId: userId)
        guard !userId.isEmpty else { return false }
        guard let provider = storageProvider else { return false }
        try await provider.put(
            store: Self.metadataStore(appId: appId, userId: userId), key: record.documentId, value: record, metadata: nil
        )
        return true
    }

    public func putMetadataBatch(appId: String, userId: String, records: [LocalMetadataEntry]) async throws {
        try await ensureMetadataDb(appId: appId, userId: userId)
        guard !userId.isEmpty else { return }
        guard let provider = storageProvider else { return }
        let items = records.map { (key: $0.documentId, value: $0, metadata: nil as [String: String]?) }
        try await provider.putBatch(store: Self.metadataStore(appId: appId, userId: userId), records: items)
    }

    public func deleteMetadata(appId: String, userId: String, documentId: String) async throws {
        try await ensureMetadataDb(appId: appId, userId: userId)
        guard !userId.isEmpty else { return }
        guard let provider = storageProvider else { return }
        try await provider.delete(store: Self.metadataStore(appId: appId, userId: userId), key: documentId)
    }

    public func getMetadata(appId: String, userId: String, documentId: String) async throws -> LocalMetadataEntry? {
        try await readMetadata(appId: appId, userId: userId, documentId: documentId).entry
    }

    /// `getMetadata`, but reporting whether the store was actually read.
    ///
    /// `nil` means two different things on a cold start: "no row for this
    /// document" and "no provider bound yet, so nothing could be read". The
    /// local-only classification has to tell them apart — the second is
    /// *unknown*, not "ordinary", and a document whose classification is
    /// unknown may not have its content put on the wire. With no user bound
    /// yet there is no store to read, which is unknown in the same way.
    public func readMetadata(
        appId: String,
        userId: String,
        documentId: String
    ) async throws -> (entry: LocalMetadataEntry?, readable: Bool) {
        try await ensureMetadataDb(appId: appId, userId: userId)
        guard !userId.isEmpty else { return (nil, false) }
        guard let provider = storageProvider else { return (nil, false) }
        let record: StorageRecord<LocalMetadataEntry>? = try await provider.get(
            store: Self.metadataStore(appId: appId, userId: userId), key: documentId
        )
        return (record?.value, true)
    }

    /// Store-level purge of the locally persisted document data a
    /// `wipeLocal` logout removes: this user's metadata store, the unscoped
    /// pre-#4829 `meta` store, and this user's rows in the Yjs CRDT store
    /// (`yjs_docs`). Each is purged directly on disk, independent of any
    /// in-memory document index — so rows for documents that were never
    /// loaded into memory are removed too. Other users' metadata stores are
    /// left in place, as the JS client's wipe leaves other users' databases.
    ///
    /// `yjs_docs` is keyed by `documentId` alone and shared by every user of
    /// the file, so its rows are told apart by the metadata stores: a row
    /// another user's store lists is theirs too and stays, and every other
    /// row goes — the ones only this user listed, and the ones no user lists
    /// (written before per-user storage, or left without a row), so a prior account's
    /// content cannot hydrate a reused document id. Clearing the table
    /// outright took another user's unsynced pending creates with it.
    /// A failed read of the stores throws before any row is deleted, since a
    /// partial list would pass another user's rows off as unowned.
    public func clearAllDocumentData(appId: String, userId: String) async throws {
        try await clearAllDocumentData(appId: appId, userId: userId, keeping: [])
    }

    /// `clearAllDocumentData`, leaving the metadata row and the content of
    /// every id in `keeping` (a sweep that keeps some documents). A kept row
    /// is never deleted, so an interruption cannot lose it.
    func clearAllDocumentData(appId: String, userId: String, keeping: Set<String>) async throws {
        try await ensureBoundDb(appId: appId, userId: userId)
        guard let provider = storageProvider else { return }
        let ownStore = Self.metadataStore(appId: appId, userId: userId)
        // The content goes first: until the metadata stores are cleared they
        // still say which rows this wipe owns, so an interrupted wipe can run
        // again.
        for documentId in try await contentRemovedByWipe(of: ownStore, provider: provider) where !keeping.contains(documentId) {
            try await provider.delete(store: YjsSQLitePersistence.store, key: documentId)
        }
        if keeping.isEmpty {
            try await provider.clear(store: ownStore)
        } else {
            for documentId in try await provider.keys(store: ownStore) where !keeping.contains(documentId) {
                try await provider.delete(store: ownStore, key: documentId)
            }
        }
        try await provider.clear(store: Self.legacyStoreMetaDocs)
    }

    /// The `yjs_docs` rows a wipe of the metadata store `ownStore` removes:
    /// every row no other user's metadata store lists. A provider that cannot
    /// name its stores cannot say what the other users stored, so with one
    /// only the rows `ownStore` and the legacy store list go.
    private func contentRemovedByWipe(of ownStore: String, provider: StorageProvider) async throws -> [String] {
        let content = try await provider.keys(store: YjsSQLitePersistence.store)
        guard !content.isEmpty else { return [] }
        guard let lister = provider as? StoreNameListing else {
            var listed = Set(try await provider.keys(store: ownStore))
            listed.formUnion(try await provider.keys(store: Self.legacyStoreMetaDocs))
            return content.filter(listed.contains)
        }
        var kept = Set<String>()
        for store in try await lister.storeNames(withPrefix: Self.metadataStorePrefix) where store != ownStore {
            kept.formUnion(try await provider.keys(store: store))
        }
        return content.filter { !kept.contains($0) }
    }

    // MARK: - Grant Operations

    public func putGrant(appId: String, userId: String, key: String, record: OfflineGrant) async throws {
        try await ensureMetadataDb(appId: appId, userId: userId)
        guard let provider = storageProvider else { return }
        try await provider.put(store: Self.storeGrants, key: key, value: record, metadata: nil)
    }

    public func getGrant(appId: String, userId: String, key: String) async throws -> OfflineGrant? {
        try await ensureMetadataDb(appId: appId, userId: userId)
        guard let provider = storageProvider else { return nil }
        let record: StorageRecord<OfflineGrant>? = try await provider.get(store: Self.storeGrants, key: key)
        return record?.value
    }

    /// The stored copy of the offline grant, read without binding a user's
    /// metadata store: at launch the store is not bound to anyone yet. A read
    /// that fails is `.unreadable`, never `.absent`, so a grant that may be a
    /// protected one is not taken for a missing one.
    func lookupGrant(key: String = "grant") async -> OfflineGrantLookup {
        guard let provider = storageProvider, provider.isReady() else { return .unreadable }
        do {
            let record: StorageRecord<OfflineGrant>? = try await provider.get(store: Self.storeGrants, key: key)
            guard let grant = record?.value else { return .absent }
            return .found(grant)
        } catch {
            return .unreadable
        }
    }

    public func deleteGrant(appId: String, userId: String, key: String) async throws {
        try await ensureMetadataDb(appId: appId, userId: userId)
        guard let provider = storageProvider else { return }
        try await provider.delete(store: Self.storeGrants, key: key)
    }

    // MARK: - Analytics

    /// Persist the buffered analytics events.
    ///
    /// The payload is `[[String: JSONValue]]`, not `[[String: Any]]`:
    /// the events cross this type's new isolation boundary, and an
    /// `Any` cannot do that under Swift 6. `JSONValue` is also what the events
    /// already had to be — they are serialized to JSON on the very next line —
    /// so the type now states a constraint the storage format always imposed.
    /// Since Phase D3 `AnalyticsQueue` buffers `[[String: JSONValue]]` itself,
    /// so it hands its rows straight over with no bridging step in between.
    public func persistAnalyticsQueue(appId: String, userId: String, events: [[String: JSONValue]]) async throws {
        try await ensureMetadataDb(appId: appId, userId: userId)
        guard let provider = storageProvider else { return }
        try await putAnalyticsEvents(provider, key: Self.analyticsQueueKey(userId: userId), events)
    }

    /// The analytics events persisted for `userId`. The row every user of the
    /// app shared before the queue was stored per user is not read: its
    /// events name no owner the store can trust.
    public func loadAnalyticsQueue(appId: String, userId: String) async throws -> [[String: JSONValue]] {
        try await ensureMetadataDb(appId: appId, userId: userId)
        guard let provider = storageProvider else { return [] }
        return try await getAnalyticsEvents(provider, key: Self.analyticsQueueKey(userId: userId))
    }

    /// Delete the analytics events persisted for `userId`. A wiping logout
    /// calls this so none of the signed-out user's unsent events stay on the
    /// device.
    public func clearAnalyticsQueue(appId: String, userId: String) async throws {
        try await ensureBoundDb(appId: appId, userId: userId)
        guard let provider = storageProvider else { return }
        try await provider.delete(store: Self.storeAnalytics, key: Self.analyticsQueueKey(userId: userId))
    }

    private func putAnalyticsEvents(_ provider: StorageProvider, key: String, _ events: [[String: JSONValue]]) async throws {
        let data = try JSONCoding.encodeData(events)
        let jsonString = String(data: data, encoding: .utf8) ?? "[]"
        try await provider.put(
            store: Self.storeAnalytics,
            key: key,
            value: jsonString,
            metadata: ["updatedAt": ISO8601DateFormatter().string(from: Date())]
        )
    }

    private func getAnalyticsEvents(_ provider: StorageProvider, key: String) async throws -> [[String: JSONValue]] {
        let record: StorageRecord<String>? = try await provider.get(store: Self.storeAnalytics, key: key)
        guard let jsonString = record?.value,
              let data = jsonString.data(using: .utf8),
              let arr = try? JSONCoding.decodeData([[String: JSONValue]].self, from: data) else {
            return []
        }
        return arr
    }

    public func persistAnalyticsMetadata(appId: String, userId: String, metadata: AnalyticsMetadataRecord?) async throws {
        try await ensureMetadataDb(appId: appId, userId: userId)
        guard let provider = storageProvider else { return }
        if let metadata = metadata {
            try await provider.put(store: Self.storeAnalyticsMeta, key: Self.analyticsMetaKey, value: metadata, metadata: nil)
        } else {
            try await provider.delete(store: Self.storeAnalyticsMeta, key: Self.analyticsMetaKey)
        }
    }

    public func loadAnalyticsMetadata(appId: String, userId: String) async throws -> AnalyticsMetadataRecord? {
        try await ensureMetadataDb(appId: appId, userId: userId)
        guard let provider = storageProvider else { return nil }
        let record: StorageRecord<AnalyticsMetadataRecord>? = try await provider.get(store: Self.storeAnalyticsMeta, key: Self.analyticsMetaKey)
        return record?.value
    }

    // MARK: - Blob upload queue

    /// The upload records of one app and user: one `PersistedUploadRecord`
    /// per queue id. The Swift counterpart of the JS client's
    /// `js-bao:blobs:<app>:<user>` database and its `uploads` store.
    static func blobUploadsStore(appId: String, userId: String) -> String {
        "blobUploads:\(appId):\(userId)"
    }

    /// The queued bytes of one app and user, keyed `<documentId>::<blobId>`.
    static func blobUploadBytesStore(appId: String, userId: String) -> String {
        "blobUploadBytes:\(appId):\(userId)"
    }

    static func blobUploadBytesKey(documentId: String, blobId: String) -> String {
        "\(documentId)::\(blobId)"
    }

    /// Bind the database for work on stores that name their app and user (an
    /// upload's, a wiped user's) without re-binding it.
    ///
    /// That work does not need the database bound to the user it is for, and
    /// it must not move it: `MemoryStorageProvider.initialize` empties every
    /// store, so a re-bind for another user would take the signed-in user's
    /// rows with it.
    private func ensureBoundDb(appId: String, userId: String) async throws {
        if isInitialized { return }
        try await ensureMetadataDb(appId: appId, userId: userId)
    }

    /// Write an upload's record, and its bytes when given. The bytes go
    /// first, so a record is never stored without them.
    func putBlobUpload(appId: String, userId: String, record: PersistedUploadRecord, bytes: Data?) async throws {
        try await ensureBoundDb(appId: appId, userId: userId)
        guard let provider = storageProvider else { return }
        if let bytes {
            try await provider.put(
                store: Self.blobUploadBytesStore(appId: appId, userId: userId),
                key: Self.blobUploadBytesKey(documentId: record.documentId, blobId: record.blobId),
                value: bytes,
                metadata: nil
            )
        }
        try await provider.put(
            store: Self.blobUploadsStore(appId: appId, userId: userId), key: record.queueId, value: record, metadata: nil
        )
    }

    /// Delete an upload's record, then its bytes.
    func deleteBlobUpload(appId: String, userId: String, queueId: String, documentId: String, blobId: String) async throws {
        try await ensureBoundDb(appId: appId, userId: userId)
        guard let provider = storageProvider else { return }
        try await provider.delete(store: Self.blobUploadsStore(appId: appId, userId: userId), key: queueId)
        try await provider.delete(
            store: Self.blobUploadBytesStore(appId: appId, userId: userId),
            key: Self.blobUploadBytesKey(documentId: documentId, blobId: blobId)
        )
    }

    /// Every upload record of one app and user. A row that does not decode
    /// as a record is skipped; the rest load.
    func loadBlobUploads(appId: String, userId: String) async throws -> [PersistedUploadRecord] {
        try await loadBlobUploadsReportingUnread(appId: appId, userId: userId).records
    }

    /// The stored upload records of one app and user, and the keys of those
    /// whose read failed. A row that is not a record (it does not decode) is
    /// skipped, as `loadBlobUploads` does; a row whose read throws anything
    /// else is left stored and its key reported, so a restore can count it
    /// as not restored instead of as absent (CSO-6247-007). A record's key is
    /// its `queueId`, which is its `blobId`.
    func loadBlobUploadsReportingUnread(
        appId: String, userId: String
    ) async throws -> (records: [PersistedUploadRecord], unreadKeys: [String]) {
        try await ensureBoundDb(appId: appId, userId: userId)
        guard let provider = storageProvider else { return ([], []) }
        let store = Self.blobUploadsStore(appId: appId, userId: userId)
        var records: [PersistedUploadRecord] = []
        var unreadKeys: [String] = []
        for key in try await provider.keys(store: store) {
            do {
                let row: StorageRecord<PersistedUploadRecord>? = try await provider.get(store: store, key: key)
                if let record = row?.value { records.append(record) }
            } catch is DecodingError {
                continue
            } catch SQLiteStorageError.decodingFailed {
                continue
            } catch {
                unreadKeys.append(key)
            }
        }
        return (records, unreadKeys)
    }

    func loadBlobUploadBytes(appId: String, userId: String, documentId: String, blobId: String) async throws -> Data? {
        try await ensureBoundDb(appId: appId, userId: userId)
        guard let provider = storageProvider else { return nil }
        let row: StorageRecord<Data>? = try await provider.get(
            store: Self.blobUploadBytesStore(appId: appId, userId: userId),
            key: Self.blobUploadBytesKey(documentId: documentId, blobId: blobId)
        )
        return row?.value
    }

    // MARK: - JWT Persistence

    public func loadPersistedJwt(appId: String, namespace: String) async throws -> PersistedJwtRecord? {
        let provider = authStorageProvider ?? storageProvider
        guard let provider = provider else { return nil }

        let storeKey = "auth:\(appId):\(namespace)"
        try await provider.initialize(namespace: storeKey)

        let record: StorageRecord<PersistedJwtRecord>? = try await provider.get(store: Self.storeAuth, key: "session")
        return record?.value
    }

    public func persistJwt(appId: String, namespace: String, record: PersistedJwtRecord) async throws {
        let provider = authStorageProvider ?? storageProvider
        guard let provider = provider else { return }

        let storeKey = "auth:\(appId):\(namespace)"
        try await provider.initialize(namespace: storeKey)
        try await provider.put(store: Self.storeAuth, key: "session", value: record, metadata: nil)
    }

    public func clearPersistedJwt(appId: String, namespace: String) async throws {
        let provider = authStorageProvider ?? storageProvider
        guard let provider = provider else { return }

        let storeKey = "auth:\(appId):\(namespace)"
        try await provider.initialize(namespace: storeKey)
        try await provider.delete(store: Self.storeAuth, key: "session")
    }

    // MARK: - Signed-out record

    /// The key of the record that says the user signed out on this device.
    /// The app id and the storage prefix are in the key itself: a SQLite
    /// provider opened on a fixed path ignores the namespace passed to
    /// `initialize`, so the namespace alone would not keep two prefixes of one
    /// app apart.
    static func signedOutRecordKey(appId: String, namespace: String) -> String {
        "signed-out:\(appId):\(namespace)"
    }

    /// The auth provider, bound for the record. Initialized only when it is
    /// not ready yet, as the version policy's is: initializing a ready memory
    /// provider empties it.
    private func readyRecordProvider(appId: String, namespace: String) async throws -> StorageProvider? {
        guard let provider = authStorageProvider ?? storageProvider else { return nil }
        if !provider.isReady() {
            try await provider.initialize(namespace: "auth:\(appId):\(namespace)")
        }
        return provider
    }

    /// A write or removal of the signed-out record asked for before any
    /// provider was bound.
    private enum DeferredSignedOutRecordOperation {
        case write(SignedOutRecord)
        case remove
    }

    /// Signed-out record operations asked for before a provider was bound,
    /// by record key. Only the latest for a key is kept: the operations reach
    /// this actor in the order the sign-outs and sign-ins that caused them
    /// happened, so the latest is the state to store. Applied by
    /// `applyDeferredSignedOutRecord` once a provider is bound, and consulted
    /// by `loadSignedOutRecord` until then, so a sign-out made before storage
    /// bound is neither lost nor missed by the launch check.
    private var deferredSignedOutRecords: [String: DeferredSignedOutRecordOperation] = [:]

    func loadSignedOutRecord(appId: String, namespace: String) async throws -> SignedOutRecord? {
        let key = Self.signedOutRecordKey(appId: appId, namespace: namespace)
        if let deferred = deferredSignedOutRecords[key] {
            switch deferred {
            case .write(let record): return record
            case .remove: return nil
            }
        }
        guard let provider = try await readyRecordProvider(appId: appId, namespace: namespace) else { return nil }
        let record: StorageRecord<SignedOutRecord>? = try await provider.get(store: Self.storeAuth, key: key)
        return record?.value
    }

    func persistSignedOutRecord(appId: String, namespace: String, record: SignedOutRecord) async throws {
        try await applySignedOutRecord(.write(record), appId: appId, namespace: namespace)
    }

    func clearSignedOutRecord(appId: String, namespace: String) async throws {
        try await applySignedOutRecord(.remove, appId: appId, namespace: namespace)
    }

    /// Store an operation asked for before storage bound. Called on the auth
    /// controller's persistence chain once the providers are bound, so it
    /// lands before any record operation queued after it. A no-op when
    /// nothing is deferred or nothing is bound yet.
    func applyDeferredSignedOutRecord(appId: String, namespace: String) async throws {
        let key = Self.signedOutRecordKey(appId: appId, namespace: namespace)
        guard authStorageProvider ?? storageProvider != nil,
              let deferred = deferredSignedOutRecords[key] else { return }
        try await applySignedOutRecord(deferred, appId: appId, namespace: namespace)
    }

    /// Write or remove the record, or keep the operation for later when no
    /// provider is bound. The deferred entry is set or consumed before the
    /// first suspension, so a later operation always supersedes it.
    private func applySignedOutRecord(
        _ operation: DeferredSignedOutRecordOperation,
        appId: String,
        namespace: String
    ) async throws {
        let key = Self.signedOutRecordKey(appId: appId, namespace: namespace)
        guard authStorageProvider ?? storageProvider != nil else {
            deferredSignedOutRecords[key] = operation
            return
        }
        deferredSignedOutRecords[key] = nil
        guard let provider = try await readyRecordProvider(appId: appId, namespace: namespace) else { return }
        switch operation {
        case .write(let record):
            try await provider.put(store: Self.storeAuth, key: key, value: record, metadata: nil)
        case .remove:
            try await provider.delete(store: Self.storeAuth, key: key)
        }
    }

    // MARK: - Last-user slot

    /// The key of the last-user slot: the last user who signed in on this
    /// device, or the marker that their session ended. Keyed like the
    /// signed-out record, so two storage prefixes of one app keep their own.
    static func lastUserKey(appId: String, namespace: String) -> String {
        "last-user:\(appId):\(namespace)"
    }

    /// Slot writes asked for before any provider was bound, by key; only the
    /// latest is kept, as for the signed-out record.
    private var deferredLastUser: [String: LastUserRecord] = [:]

    /// Read the slot. A slot that exists but cannot be read, or whose content
    /// is neither an active record nor an ended marker, is `.unreadable`.
    func loadLastUser(appId: String, namespace: String) async -> LastUserSlot {
        let key = Self.lastUserKey(appId: appId, namespace: namespace)
        if let deferred = deferredLastUser[key] { return LastUserSlot(deferred) }
        do {
            guard let provider = try await readyRecordProvider(appId: appId, namespace: namespace) else {
                return .unreadable
            }
            let row: StorageRecord<LastUserRecord>? = try await provider.get(store: Self.storeAuth, key: key)
            guard let record = row?.value else { return .absent }
            return LastUserSlot(record)
        } catch {
            return .unreadable
        }
    }

    /// Replace the slot's content. An ended marker written with nobody
    /// signed in keeps the name the slot has: it is what still says who was
    /// last signed in on the device (`logout(wipeLocal: true)`).
    func persistLastUser(appId: String, namespace: String, record: LastUserRecord) async throws {
        let key = Self.lastUserKey(appId: appId, namespace: namespace)
        var record = record
        let namesNobody = record.ended == true && record.userId?.isEmpty != false
        if namesNobody { record.userId = deferredLastUser[key]?.userId }
        guard authStorageProvider ?? storageProvider != nil else {
            deferredLastUser[key] = record
            return
        }
        deferredLastUser[key] = nil
        guard let provider = try await readyRecordProvider(appId: appId, namespace: namespace) else { return }
        if namesNobody, record.userId == nil {
            let row: StorageRecord<LastUserRecord>? = try? await provider.get(store: Self.storeAuth, key: key)
            if let row, let userId = LastUserSlot(row.value).userId { record.userId = userId }
        }
        try await provider.put(store: Self.storeAuth, key: key, value: record, metadata: nil)
    }

    /// Store a slot write asked for before storage bound. A no-op when there
    /// is none, or nothing is bound yet.
    func applyDeferredLastUser(appId: String, namespace: String) async throws {
        let key = Self.lastUserKey(appId: appId, namespace: namespace)
        guard authStorageProvider ?? storageProvider != nil, let record = deferredLastUser[key] else { return }
        try await persistLastUser(appId: appId, namespace: namespace, record: record)
    }

    // MARK: - Client version policy

    /// The store and key of the app's last fetched version policy: beside the
    /// session in the auth store, which no sign-out clears, because the policy
    /// is public app-level data and not the user's.
    private static let clientVersionsKey = "client-versions"

    /// The auth provider, bound for use. The provider is initialized only when
    /// it is not ready yet: initializing a ready memory provider empties it.
    private func readyAuthProvider(appId: String) async throws -> StorageProvider? {
        guard let provider = authStorageProvider ?? storageProvider else { return nil }
        if !provider.isReady() {
            try await provider.initialize(namespace: "auth:\(appId):\(Self.clientVersionsKey)")
        }
        return provider
    }

    /// The last version policy stored for `appId`, or `nil`. An entry that
    /// sets none of the policy keys (stored before such entries were dropped)
    /// reads as no table.
    func loadClientVersions(appId: String) async -> ClientVersionPolicyRecord? {
        guard let provider = try? await readyAuthProvider(appId: appId) else { return nil }
        let row: StorageRecord<ClientVersionPolicyRecord>? = try? await provider.get(
            store: Self.storeAuth, key: "\(Self.clientVersionsKey):\(appId)"
        )
        return row?.value.droppingEmptyEntries()
    }

    /// Store `record` as the version policy for `appId`, replacing the last.
    func persistClientVersions(appId: String, record: ClientVersionPolicyRecord) async {
        guard let provider = try? await readyAuthProvider(appId: appId) else { return }
        try? await provider.put(
            store: Self.storeAuth, key: "\(Self.clientVersionsKey):\(appId)", value: record, metadata: nil
        )
    }

    // MARK: - Lifecycle

    /// Close both providers, for good.
    ///
    /// The store lets go of its providers too, so work still in flight when
    /// the client is destroyed (a db3 commit's failure record, a JWT write)
    /// finds no provider and writes nothing. Before, it found the closed
    /// provider, whose `initialize` opened the SQLite file again, and the
    /// next client on the same file met that second connection as
    /// `database is locked`.
    public func closeStorage() async {
        // Read the two providers and reset the init state in one uninterrupted
        // isolated step — no `await` between them, so a concurrent
        // `ensureMetadataDb` cannot observe "still initialized" against a
        // provider that is about to close. (The `lock.withLock` this replaces
        // was doing exactly that job.)
        let provider = storageProvider
        let authProvider = authStorageProvider
        isClosed = true
        storageProvider = nil
        authStorageProvider = nil
        isInitialized = false
        currentNamespace = nil

        // Await both closes so the SQLite handles are fully released
        // before this returns. A subsequent client that opens the same
        // database file would otherwise race the close and hit
        // SQLITE_BUSY ("database is locked").
        await provider?.close()
        await authProvider?.close()
    }
}

// MARK: - Supporting Types

public struct LocalMetadataEntry: Codable, Sendable {
    public var documentId: String
    public var title: String?
    public var permission: String?
    public var createdBy: String?
    public var createdAt: String?
    public var modifiedAt: String?
    public var tags: [String]?
    public var pendingCreate: Bool?
    public var localOnly: Bool?
    public var commitError: CommitError?
    public var metadataSyncedAt: String?
    /// ISO-8601 timestamp of the most recent `openDocument` / persist
    /// for this doc. Drives `setRetentionPolicy` TTL and LRU eviction.
    /// Mirrors js-bao `LocalMetadataEntry.lastOpenedAt`.
    public var lastOpenedAt: String?
    /// Byte length of the doc's Yjs state-as-update at the most recent
    /// persist. Drives `setRetentionPolicy` `maxBytes` enforcement.
    /// Mirrors js-bao `LocalMetadataEntry.localBytes`.
    public var localBytes: Int?
    /// Number of failed background-commit attempts for a pending create.
    /// Mirrors js-bao `LocalMetadataEntry.commitRetryCount`.
    public var commitRetryCount: Int?
    /// ISO-8601 timestamp of the next scheduled background-commit retry.
    /// Mirrors js-bao `LocalMetadataEntry.nextCommitAttemptAt`.
    public var nextCommitAttemptAt: String?
    /// Opaque create-time metadata blob supplied via
    /// `documents.create({ metadata })` / `createDocument(metadata:)`.
    /// Stashed locally so `commitOfflineCreate` can replay it into the
    /// server POST body instead of dropping it. Mirrors js-bao's
    /// `LocalMetadataEntry.docMetadata`.
    public var docMetadata: JSONValue?
    /// The document's format, once this client knows it: `3` for a record-log
    /// document, `1` for an ordinary one. `2` names a large document, which is
    /// no longer served: an open of one is refused.
    ///
    /// `nil` is "not known yet" — a document this client has never completed a
    /// handshake for — and it is a THIRD state, not a synonym for 1. The
    /// socket's receive limit is raised for anything that is not known to be
    /// format 1, because a first open may learn it in a frame the limit
    /// protects. A row written before this
    /// field existed decodes with it absent, which is the same state.
    public var documentFormat: Int?

    // The fields below mirror js-bao's `LocalMetadataEntry`
    // (`src/client/internal/documentManager.ts`) so offline listings can
    // report the same state the JS client reports (#2662, parity C26). All
    // optional: rows written before the widening still decode.

    /// The permission last known for this document, cached locally so an
    /// offline listing can still report access level. Mirrors js-bao
    /// `lastKnownPermission`. `permission` above stays as the raw
    /// server-listing value; this one is written by the permission-apply path.
    public var lastKnownPermission: String?
    /// ISO-8601 timestamp of when `lastKnownPermission` was cached — the age
    /// a caller needs to decide whether to trust it. Mirrors js-bao
    /// `permissionCachedAt`.
    public var permissionCachedAt: String?
    /// ISO-8601 timestamp of the document's last known server-side
    /// modification, tracked separately from `metadataSyncedAt` (which records
    /// when *this client* last refreshed the metadata). Mirrors js-bao
    /// `lastSyncedAt`.
    public var lastSyncedAt: String?
    /// Whether this document holds a local edit that has not reached the
    /// server. Persisted so the flag survives a restart — the in-memory
    /// `unconfirmedLocalWrites` set does not. Mirrors js-bao
    /// `hasUnsyncedLocalChanges`.
    public var hasUnsyncedLocalChanges: Bool?
    /// Blob id of the document's thumbnail, for offline listings that render
    /// one. Mirrors js-bao `thumbnailBlobId`.
    public var thumbnailBlobId: String?
    /// ISO-8601 timestamp of when access to this document was granted.
    /// Mirrors js-bao `grantedAt`.
    public var grantedAt: String?
    /// ISO-8601 timestamp of when a pending create actually committed to the
    /// server. Mirrors js-bao `createCommittedAt`, the GSI-lag bridge:
    /// the owned-docs merge recency-gates on the later of this and
    /// `createdAt`, so a slow-to-commit offline create is still bridged while
    /// the server's `permissionsForUser` GSI catches up.
    public var createCommittedAt: String?
    /// Whether a local CRDT snapshot exists for this document. Named for
    /// js-bao's `hasIndexedDbSnapshot`; Swift's local store is SQLite, and the
    /// field keeps the JS name so cross-platform consumers read one vocabulary.
    public var hasIndexedDbSnapshot: Bool?
    /// A db3 `client.db3.create` made on this device: its pending
    /// create commits through `POST db3` under its id, not `POST /documents`.
    public var db3Create: Bool?
    /// The db3 type that commit asks the server to install.
    public var db3Type: String?
    /// The server refused this pending db3 create for good (the
    /// refusal is in `commitError`): reconnects do not repeat it, and
    /// `commitOfflineCreate(documentId:)` tries again.
    public var commitRefused: Bool?

    public init(
        documentId: String,
        title: String? = nil,
        permission: String? = nil,
        createdBy: String? = nil,
        createdAt: String? = nil,
        modifiedAt: String? = nil,
        tags: [String]? = nil,
        pendingCreate: Bool? = nil,
        localOnly: Bool? = nil,
        commitError: CommitError? = nil,
        metadataSyncedAt: String? = nil,
        lastOpenedAt: String? = nil,
        localBytes: Int? = nil,
        commitRetryCount: Int? = nil,
        nextCommitAttemptAt: String? = nil,
        docMetadata: JSONValue? = nil,
        lastKnownPermission: String? = nil,
        permissionCachedAt: String? = nil,
        lastSyncedAt: String? = nil,
        hasUnsyncedLocalChanges: Bool? = nil,
        thumbnailBlobId: String? = nil,
        grantedAt: String? = nil,
        createCommittedAt: String? = nil,
        hasIndexedDbSnapshot: Bool? = nil,
        db3Create: Bool? = nil,
        db3Type: String? = nil,
        commitRefused: Bool? = nil
    ) {
        self.documentId = documentId
        self.title = title
        self.permission = permission
        self.createdBy = createdBy
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
        self.tags = tags
        self.pendingCreate = pendingCreate
        self.localOnly = localOnly
        self.commitError = commitError
        self.metadataSyncedAt = metadataSyncedAt
        self.lastOpenedAt = lastOpenedAt
        self.localBytes = localBytes
        self.commitRetryCount = commitRetryCount
        self.nextCommitAttemptAt = nextCommitAttemptAt
        self.docMetadata = docMetadata
        self.lastKnownPermission = lastKnownPermission
        self.permissionCachedAt = permissionCachedAt
        self.lastSyncedAt = lastSyncedAt
        self.hasUnsyncedLocalChanges = hasUnsyncedLocalChanges
        self.thumbnailBlobId = thumbnailBlobId
        self.grantedAt = grantedAt
        self.createCommittedAt = createCommittedAt
        self.hasIndexedDbSnapshot = hasIndexedDbSnapshot
        self.db3Create = db3Create
        self.db3Type = db3Type
        self.commitRefused = commitRefused
    }
}

public struct CommitError: Codable, Sendable {
    public var message: String
    public var at: String
    /// The server's refusal code, for a pending db3 create the server refused.
    public var code: String?
    /// The refusal's HTTP status, which a `client.db3` call waiting
    /// for the create throws with.
    var status: Int?

    public init(message: String, at: String, code: String? = nil) {
        self.message = message
        self.at = at
        self.code = code
    }
}

/// A stored offline grant.
///
/// A grant stored with PIN fallback (`method` `"pin"`) keeps only `key`,
/// `userId`, `appId`, `expiresAt` and `method` in clear: the rest of the
/// claims are sealed in `ivB64`/`ciphertextB64` under a data key that `pin`
/// holds wrapped by a key derived from the user's PIN.
public struct OfflineGrant: Codable, Sendable {
    public var key: String
    public var userId: String
    public var appId: String
    public var rootDocId: String?
    public var email: String?
    public var name: String?
    public var expiresAt: String?
    public var method: String?
    /// The grant the server signed, as `POST /auth/offline-grant` answered
    /// it. `nil` in a grant stored by an earlier version of the client.
    public var token: String?
    /// For a PIN-protected grant, the AES-GCM IV of the sealed claims
    /// (base64url). `nil` otherwise.
    public var ivB64: String? = nil
    /// For a PIN-protected grant, the sealed claims with their tag
    /// (base64url). `nil` otherwise.
    public var ciphertextB64: String? = nil
    /// For a PIN-protected grant, how the PIN derives the key that unwraps
    /// the data key. `nil` otherwise.
    public var pin: OfflineGrantPinParams? = nil
}

/// How a PIN-protected offline grant's PIN becomes its key: PBKDF2-HMAC-SHA-256
/// over the PIN's UTF-8 bytes with `saltB64` and `iterations`, whose 32-byte
/// output opens `wrappedDek`, the AES-GCM-wrapped data key.
public struct OfflineGrantPinParams: Codable, Sendable, Equatable {
    /// The data key, sealed with AES-GCM under the key the PIN derives.
    public struct WrappedDek: Codable, Sendable, Equatable {
        /// The AES-GCM IV (base64url).
        public var ivB64: String
        /// The wrapped data key with its tag (base64url).
        public var ctB64: String
    }

    /// The PBKDF2 salt (base64url).
    public var saltB64: String
    /// The PBKDF2 rounds.
    public var iterations: Int
    /// The wrapped data key.
    public var wrappedDek: WrappedDek
}

extension OfflineGrant {
    /// Decodes the fields an earlier client stored as before, and the PIN
    /// wrapping leniently: a wrapping value of the wrong type reads as absent,
    /// so the header still decodes and a `pin` record is still seen as one.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        key = try container.decode(String.self, forKey: .key)
        userId = try container.decode(String.self, forKey: .userId)
        appId = try container.decode(String.self, forKey: .appId)
        rootDocId = try container.decodeIfPresent(String.self, forKey: .rootDocId)
        email = try container.decodeIfPresent(String.self, forKey: .email)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        expiresAt = try container.decodeIfPresent(String.self, forKey: .expiresAt)
        method = try container.decodeIfPresent(String.self, forKey: .method)
        token = try container.decodeIfPresent(String.self, forKey: .token)
        ivB64 = try? container.decodeIfPresent(String.self, forKey: .ivB64)
        ciphertextB64 = try? container.decodeIfPresent(String.self, forKey: .ciphertextB64)
        pin = try? container.decodeIfPresent(OfflineGrantPinParams.self, forKey: .pin)
    }

    /// A `pin` grant with all of its wrapping: the PIN parameters and the
    /// sealed claims. A `pin` grant without them is one an earlier build
    /// stored unprotected.
    var isPinWrapped: Bool {
        method == "pin" && pin != nil && ivB64 != nil && ciphertextB64 != nil
    }

    /// The `method` and `userId` of a stored record read on their own, for a
    /// record that does not decode as a grant. Each is `nil` when absent or
    /// not a string, and both are for data that is not a JSON object. No
    /// other value of the record is decoded, so one this client cannot
    /// represent (a number such as `1e400`) does not hide a `pin` method.
    static func storedMethod(of data: Data) -> (method: String?, userId: String?) {
        guard let header = try? JSONDecoder().decode(StoredMethodHeader.self, from: data) else { return (nil, nil) }
        return (header.method, header.userId)
    }

    /// Only `method` and `userId` of a stored record, each read on its own.
    private struct StoredMethodHeader: Decodable {
        var method: String?
        var userId: String?

        private enum CodingKeys: String, CodingKey { case method, userId }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            method = try? container.decodeIfPresent(String.self, forKey: .method)
            userId = try? container.decodeIfPresent(String.self, forKey: .userId)
        }
    }

    /// The claims a PIN seals: everything the server granted.
    struct SealedClaims: Codable, Sendable {
        var userId: String
        var appId: String
        var rootDocId: String?
        var email: String?
        var name: String?
        var expiresAt: String?
        var token: String?
    }

    /// The record to store for `claims` under `pin`: a fresh salt and data
    /// key, the claims sealed, and only `key`, `userId`, `appId`, `expiresAt`
    /// and `method` in clear. `nil` for an empty PIN.
    static func pinWrapped(claims: OfflineGrant, pin: String) -> OfflineGrant? {
        let sealedClaims = SealedClaims(
            userId: claims.userId, appId: claims.appId, rootDocId: claims.rootDocId,
            email: claims.email, name: claims.name, expiresAt: claims.expiresAt, token: claims.token
        )
        guard let plaintext = try? JSONEncoder().encode(sealedClaims),
              let sealed = OfflinePinCipher.sealWithPin(plaintext, pin: pin)
        else { return nil }
        var record = claims.pinHeader
        record.ivB64 = sealed.ivB64
        record.ciphertextB64 = sealed.ciphertextB64
        record.pin = OfflineGrantPinParams(
            saltB64: sealed.saltB64, iterations: sealed.iterations,
            wrappedDek: .init(ivB64: sealed.wrappedDekIvB64, ctB64: sealed.wrappedDekCtB64)
        )
        return record
    }

    /// The clear part of a PIN-protected grant, which the offline store's
    /// copy holds: no sealed claims and no wrapping.
    var pinHeader: OfflineGrant {
        OfflineGrant(
            key: key, userId: userId, appId: appId, rootDocId: nil, email: nil, name: nil,
            expiresAt: expiresAt, method: "pin", token: nil
        )
    }

    /// The sealed parts of a PIN-protected grant, `nil` unless it is one.
    var pinSealed: OfflinePinCipher.Sealed? {
        guard isPinWrapped, let pin, let ivB64, let ciphertextB64 else { return nil }
        return OfflinePinCipher.Sealed(
            saltB64: pin.saltB64, iterations: pin.iterations,
            wrappedDekIvB64: pin.wrappedDek.ivB64, wrappedDekCtB64: pin.wrappedDek.ctB64,
            ivB64: ivB64, ciphertextB64: ciphertextB64
        )
    }
}

/// What the clear part of a stored grant says of it: whose it is, its method
/// and when it expires. Both the Keychain record and the offline store's copy
/// hold it.
struct StoredGrantSummary: Sendable {
    let userId: String
    let appId: String
    let expiresAt: String?
    let method: String
    /// A `pin` grant an earlier build stored with its claims in clear, which
    /// is never unlocked. A PIN-protected one has only its header in clear.
    let isUnprotectedPin: Bool

    init(_ grant: OfflineGrant) {
        userId = grant.userId
        appId = grant.appId
        expiresAt = grant.expiresAt
        method = grant.method ?? "signed"
        isUnprotectedPin = method == "pin"
            && (grant.token != nil || grant.email != nil || grant.name != nil || grant.rootDocId != nil)
    }
}

/// What a read of the stored offline grant found.
enum OfflineGrantLookup: Sendable {
    case found(OfflineGrant)
    case absent
    case unreadable
}

/// The content of the last-user slot, as stored: an active record names the
/// last user who signed in and when they were last online; an ended marker
/// says that user's session ended (`cause` is `logout`, `rejected` for a
/// refresh the server answered 401, or `cleared` for a token the app cleared).
/// Times are milliseconds since the epoch, as in the JS client.
struct LastUserRecord: Codable, Sendable, Equatable {
    var version: Int
    var ended: Bool?
    var userId: String?
    var email: String?
    var name: String?
    var lastOnlineAt: Double?
    var endedAt: Double?
    var cause: String?

    static func active(userId: String, email: String? = nil, name: String? = nil, lastOnlineAt: Date = Date()) -> LastUserRecord {
        LastUserRecord(
            version: 1, ended: nil, userId: userId, email: email, name: name,
            lastOnlineAt: (lastOnlineAt.timeIntervalSince1970 * 1000).rounded(), endedAt: nil, cause: nil
        )
    }

    static func endedMarker(userId: String?, cause: String, at date: Date = Date()) -> LastUserRecord {
        LastUserRecord(
            version: 1, ended: true, userId: userId, email: nil, name: nil,
            lastOnlineAt: nil, endedAt: (date.timeIntervalSince1970 * 1000).rounded(), cause: cause
        )
    }
}

/// What the last-user slot holds.
enum LastUserSlot: Sendable, Equatable {
    case absent
    case active(LastUserRecord)
    case ended(LastUserRecord)
    case unreadable

    init(_ record: LastUserRecord) {
        if record.ended == true {
            self = .ended(record)
        } else if let userId = record.userId, !userId.isEmpty, record.lastOnlineAt != nil {
            self = .active(record)
        } else {
            self = .unreadable
        }
    }

    /// Who the slot says was last signed in; `nil` when it names nobody.
    var userId: String? {
        switch self {
        case .active(let record), .ended(let record): return record.userId.flatMap { $0.isEmpty ? nil : $0 }
        case .absent, .unreadable: return nil
        }
    }
}

public struct PersistedJwtRecord: Codable, Sendable {
    public var key: String
    public var token: String
    public var expiresAt: String?
    public var storedAt: String?
    public var userId: String?
    public var version: Int?
}

/// The device's record that the user signed out. It holds no credential:
/// while it is present, a launch starts signed out and does not try the
/// refresh cookie. Only an explicit sign-in removes it.
struct SignedOutRecord: Codable, Sendable {
    var version: Int
    /// ISO 8601 time of the sign-out.
    var signedOutAt: String
}

/// One queued upload as the client keeps it across launches: the JS client's
/// `UploadRecord` (`src/client/internal/blobManager.ts`), field for field, so
/// both clients describe an upload the same way. Times are ms since the
/// epoch. `status` is `pending`, `uploading`, `paused` or `failed`;
/// `uploaded` is never written. `destination` is set for a session upload
/// and a db3 upload only, and a record without one is a document upload.
struct PersistedUploadRecord: Codable, Sendable, Equatable {
    var queueId: String
    var documentId: String
    var blobId: String
    var filename: String
    var contentType: String
    var sha256Base64: String
    var disposition: String?
    var retainLocal: Bool?
    var numBytes: Int
    var status: String
    var attempts: Int
    var nextAttemptAt: Double
    var createdAt: Double
    var updatedAt: Double
    var lastError: String?
    var lastErrorCode: String?
    var destination: UploadDestination?
    /// A bucket upload's tags; absent on every other upload.
    var tags: [String]?
    /// A db3 upload slot's token, sent as `X-Blob-Upload-Token`; absent on
    /// every other upload, and on every record written before slots.
    var uploadToken: String?

    init(
        queueId: String, documentId: String, blobId: String, filename: String, contentType: String,
        sha256Base64: String, disposition: String?, retainLocal: Bool?, numBytes: Int, status: String,
        attempts: Int, nextAttemptAt: Double, createdAt: Double, updatedAt: Double,
        lastError: String?, lastErrorCode: String?, destination: UploadDestination?, tags: [String]? = nil
    ) {
        self.queueId = queueId
        self.documentId = documentId
        self.blobId = blobId
        self.filename = filename
        self.contentType = contentType
        self.sha256Base64 = sha256Base64
        self.disposition = disposition
        self.retainLocal = retainLocal
        self.numBytes = numBytes
        self.status = status
        self.attempts = attempts
        self.nextAttemptAt = nextAttemptAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastError = lastError
        self.lastErrorCode = lastErrorCode
        self.destination = destination
        self.tags = tags
    }

    private enum CodingKeys: String, CodingKey {
        case queueId, documentId, blobId, filename, contentType, sha256Base64, disposition, retainLocal
        case numBytes, status, attempts, nextAttemptAt, createdAt, updatedAt, lastError, lastErrorCode, destination, tags
        case uploadToken
    }

    /// Tolerant, as JS `hydrateUploadsForIdentity` is: unknown keys are
    /// ignored, and a missing field takes the default JS gives it.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let now = (Date().timeIntervalSince1970 * 1000).rounded()
        blobId = try c.decode(String.self, forKey: .blobId)
        queueId = try c.decodeIfPresent(String.self, forKey: .queueId) ?? blobId
        documentId = try c.decode(String.self, forKey: .documentId)
        filename = try c.decodeIfPresent(String.self, forKey: .filename) ?? blobId
        contentType = try c.decodeIfPresent(String.self, forKey: .contentType) ?? "application/octet-stream"
        sha256Base64 = try c.decodeIfPresent(String.self, forKey: .sha256Base64) ?? ""
        disposition = try c.decodeIfPresent(String.self, forKey: .disposition)
        retainLocal = try c.decodeIfPresent(Bool.self, forKey: .retainLocal)
        numBytes = try c.decodeIfPresent(Int.self, forKey: .numBytes) ?? 0
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "pending"
        attempts = try c.decodeIfPresent(Int.self, forKey: .attempts) ?? 0
        nextAttemptAt = try c.decodeIfPresent(Double.self, forKey: .nextAttemptAt) ?? now
        createdAt = try c.decodeIfPresent(Double.self, forKey: .createdAt) ?? now
        updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt) ?? now
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
        lastErrorCode = try c.decodeIfPresent(String.self, forKey: .lastErrorCode)
        destination = try? c.decodeIfPresent(UploadDestination.self, forKey: .destination)
        tags = try? c.decodeIfPresent([String].self, forKey: .tags)
        uploadToken = try? c.decodeIfPresent(String.self, forKey: .uploadToken)
    }
}

/// The JS record's `destination`: `{ kind: "agent-session", sessionId }` for
/// a session upload, `{ kind: "db3", documentId }` for a db3 upload,
/// `{ kind: "bucket", bucketId }` for a bucket upload (the bucket as the
/// caller named it). A `document` destination is read but never written, and
/// an unknown kind reads as one.
extension UploadDestination: Codable {
    private enum CodingKeys: String, CodingKey { case kind, sessionId, documentId, bucketId }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        switch kind {
        case "agent-session":
            self = .agentSession(try c.decode(String.self, forKey: .sessionId))
        case "db3":
            self = .db3(try c.decode(String.self, forKey: .documentId))
        case "bucket":
            self = .bucket(try c.decode(String.self, forKey: .bucketId))
        default:
            self = .document
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .document:
            try c.encode("document", forKey: .kind)
        case .db3(let documentId):
            try c.encode("db3", forKey: .kind)
            try c.encode(documentId, forKey: .documentId)
        case .agentSession(let sessionId):
            try c.encode("agent-session", forKey: .kind)
            try c.encode(sessionId, forKey: .sessionId)
        case .bucket(let bucketId):
            try c.encode("bucket", forKey: .kind)
            try c.encode(bucketId, forKey: .bucketId)
        }
    }
}

public struct AnalyticsMetadataRecord: Codable, Sendable {
    public var lastDailyAuthDate: String?
    public var lastReturnActiveAt: String?
    public var firstDocOpenEmitted: Bool?
    public var firstDocEditEmitted: Bool?
}

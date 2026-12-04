import Foundation
import YSwift
import Yniffi

/// Runtime-schema-driven model layer. `DynamicModel` owns a model's root
/// Y.Map inside the doc and surfaces CRUD against `PrimitiveRecord`
/// instances. It's the read/write counterpart of `PrimitiveSchema` and
/// the attach point for Work Item 2's per-record observers.
///
/// Structure in the doc:
/// ```
/// {modelName}       (Y.Map of record-id → record Y.Map)
///   {record-id}     (Y.Map of field-name → encoded value)
///     id            = "\"record-id\""
///     field1        = ...
///     ...
/// _meta_{modelName} (Y.Map — written by SchemaSync.syncModelMeta)
/// ```
///
/// ## `@unchecked Sendable` — safety argument (Phase C)
///
/// `DynamicModel` is deliberately a class guarded by locks, not an actor:
/// generated reads are synchronous by design and the fork's sync
/// transaction API is first-class. The conformance is therefore
/// unchecked, and this is the argument a reviewer should check it against.
///
/// | State | Confinement |
/// |---|---|
/// | `schema`, `docId` | `let`, `Sendable` value types |
/// | `doc` (`YDocument`) | `let`. `YDocument` is a reference type that is not `Sendable`; **every** FFI touch goes through `doc.withExclusiveAccess` / `doc.transact` / `doc.transactSync`, all of which serialize on the doc's single `ffiLock` (`yswift-fork/Sources/YSwift/YDocument.swift:53,61`) |
/// | `queryEngine` | `let`; `BaoModelQueryEngine` is itself `@unchecked Sendable` under its own `NSLock` |
/// | `recordSubscriptions`, `rootSubscription` | mutated and read under `observerLock` — including the `init`-time installs, which take it *inside* the open transaction (`ffiLock → observerLock`, the same order `installRecordObserverUnlocked` / `cancelRecordObserverUnlocked` use) — except in `deinit` (see below) |
/// | `docUpdateSubscription` | assigned in `init` under `observerLock`; read-and-cleared in `deinit` under `observerLock`, with the `cancel()` FFI call made after the lock is released (it was previously touched with no lock at all) |
/// | `listeners` | mutated and read under `listenerLock`; the snapshot taken there is invoked **outside** the lock so a callback may (un)subscribe re-entrantly |
/// | `observerDrainQueue`, `reconcileQueue`, `drainQueueKey` | `let` Dispatch primitives, themselves thread-safe |
/// | the `activeTx` / `pendingNotify` transaction bookkeeping | thread-local (`Thread.current.threadDictionary`), so it is per-thread by construction and never shared |
///
/// **`ffiLock` is an `NSRecursiveLock`, and that reentrancy is required, not
/// incidental.** The observer path re-enters `withExclusiveAccess` while a
/// transaction on the same thread is already open (`deinit` dropping raw
/// `Yniffi.YSubscription` handles can itself run inside a held transaction),
/// so a safety argument that claimed mutual exclusion *without* reentrancy
/// would be wrong. `observerLock` and `listenerLock` are plain `NSLock`s and
/// are never re-entered.
///
/// **`deinit` is the one place `recordSubscriptions` / `rootSubscription` are
/// touched without `observerLock`** — by then no other reference to the
/// instance exists, so there is nothing to exclude; they are instead dropped
/// under the doc's `ffiLock` (`withExclusiveAccess`), which is what actually
/// matters there: observer deregistration must be serialized against
/// transactions on the shared doc.
///
/// **Listener closures are `@Sendable`.** Confining the `listeners`
/// dictionary under `listenerLock` says nothing about state a callback
/// captures, and callbacks run on whichever thread committed the change (a
/// local writer's thread, or the observer-drain queue), so the closure type
/// carries the requirement rather than the container.
///
/// **What the locks do NOT give you.** Sync and async transactions serialize
/// on separate queues with no cross-paradigm ordering guarantee: never split
/// one logical batch across `transact` and `transactSync`. That is a review
/// invariant, not a compiler-checked one.
/// The guards and confirmation of a db3 write on the model API
/// (`save(id:values:changedFields:options:)`, `delete(id:options:)`,
/// `increment(id:fields:options:)`).
public struct Db3WriteOptions: Sendable {
    /// The record must be live and match this filter (the query filter
    /// grammar, e.g. `["version": 3]`) when the room applies the write;
    /// otherwise the room refuses it `.db3ConditionNotMet` and hands it back
    /// with the record's current row (`details["current"]`). The write shows
    /// on this device only once the room accepts it. Ignored on a format-1
    /// document.
    public var condition: DocumentFilter?
    /// `save` only: save the whole state as a create that lands only when no
    /// live record has the id; otherwise the room refuses it
    /// `.db3ConditionNotMet`. Ignored on a format-1 document.
    public var ifNotExists: Bool
    /// Return only once the room has acknowledged the write (an increment:
    /// applied it, answering the values it left), throwing its refusal.
    /// Ignored inside `transact`, and on a format-1 document.
    public var confirm: Bool

    public init(condition: DocumentFilter? = nil, ifNotExists: Bool = false, confirm: Bool = false) {
        self.condition = condition
        self.ifNotExists = ifNotExists
        self.confirm = confirm
    }
}

public final class DynamicModel: @unchecked Sendable {
    public let schema: PrimitiveSchema
    /// #3719 — the sentence every write of this model is refused with when its
    /// schema declares a unique constraint on a stringset field; `nil`
    /// otherwise. Computed once: the schema is immutable.
    private let uniqueStringsetRefusal: String?
    internal let doc: YDocument

    /// Identifier for this doc within a shared SQLite store. Defaults
    /// to `BaoModelQueryEngine.legacyDefaultDocId`
    /// ("__legacy_default__" — js-bao's `DEFAULT_LEGACY_DOC_ID`) for
    /// single-doc usage. When multiple `DynamicModel`s share the same
    /// `BaoModelQueryEngine`, every row is tagged with
    /// `_meta_doc_id = self.docId` so per-doc queries scope correctly
    /// and `MultiDocModel` can run cross-doc aggregations.
    public let docId: String

    /// Query path: SQLite mirror kept synchronously-consistent on
    /// local writes + eventually-consistent on remote writes via a
    /// root-map observer + per-record observers. The engine may be
    /// shared across multiple DynamicModel instances (one per doc) —
    /// when shared, every row gets a `_meta_doc_id` column.
    private let queryEngine: BaoModelQueryEngine

    /// Internal accessor for the underlying SQLite mirror — used by the
    /// fileprivate `RootMapObserver` (record delete path) and by tests.
    internal var queryEngineInternal: BaoModelQueryEngine { queryEngine }

    /// Public accessor for the in-memory SQLite mirror that backs queries.
    /// Exposed so debug tooling (the inspector's "Memory SQL" tab, integration
    /// tests, ad-hoc REPL inspection) can run `rawQuery` against the live
    /// projection without having to recreate it. Treat as read-only — direct
    /// writes will desync from the YMap source of truth.
    public var inspectionQueryEngine: BaoModelQueryEngine { queryEngine }

    /// Convenience for inspection callers that want this model's SQL table
    /// name (after `sanitizedTableName` substitutions). Use with `rawQuery`
    /// on `inspectionQueryEngine` to get this model's rows.
    public var inspectionTableName: String {
        BaoModelQueryEngine.sanitizeTableName(schema.name)
    }
    /// The store this model's records live in when the document is a
    /// record-log one. `nil` — the ordinary case — means the records are
    /// nested Y.Maps in `doc`, and every path below reads and writes them
    /// directly.
    ///
    /// Guarded by `observerLock`, and written once by `bindRecordLog` before
    /// the member is handed to anyone.
    private var localStorage: (any LocalRecordDelegate)?

    /// The delegate of a document that keeps its records in a local store — a
    /// record-log (format-3) document — or `nil` for an ordinary document.
    /// Every read and write below routes through it.
    var local: (any LocalRecordDelegate)? { observerLock.withLock { localStorage } }

    /// The record-log delegate, or `nil` for any other document.
    var recordLog: RecordLogModelDelegate? { local as? RecordLogModelDelegate }

    /// Hears a save of this model into a format-1 document (the model, the
    /// document): the client logs the deprecation warning through it. Set by
    /// the client's shared store before the member is handed out; guarded by
    /// `observerLock`.
    private var format1SaveWarning: (@Sendable (String, String) -> Void)?
    /// Whether this member has warned already: once per model per document.
    private var warnedFormat1Save = false

    /// Install the format-1 save warning (the client's shared store does).
    func setFormat1SaveWarning(_ hook: (@Sendable (String, String) -> Void)?) {
        observerLock.withLock { format1SaveWarning = hook }
    }

    /// A save, create or update into a format-1 document (records nested in
    /// the Y.Doc): warn once for this model in this document. What the save
    /// writes, returns and throws is unchanged.
    private func warnFormat1Save() {
        let hook = observerLock.withLock { () -> (@Sendable (String, String) -> Void)? in
            guard localStorage == nil, !warnedFormat1Save, let hook = format1SaveWarning else { return nil }
            warnedFormat1Save = true
            return hook
        }
        hook?(schema.name, docId)
    }

    /// Point this member at a record-log (format-3) document's store. Called by
    /// the client right after `connect`, for a document resolved as format 3;
    /// the model's query tables are rebuilt from the view when they do not
    /// hold it. Remote changes reach `subscribe` through the binding, since no
    /// Y.Map observer fires for a document whose records are not in the Y.Doc.
    func bindRecordLog(_ binding: RecordLogDocumentBinding) throws {
        let delegate = try RecordLogModelDelegate(binding: binding, schema: schema)
        observerLock.withLock { localStorage = delegate }
        binding.onModelChanged(schema.name) { [weak self] in
            self?.notifyListeners()
        }
    }

    /// Doc-level `observe_update_v1` handle, kept so `deinit` can cancel it.
    /// Guarded by `observerLock` like the other subscription handles — it was
    /// previously assigned in `init` and cancelled in `deinit` with no lock at
    /// all, which the `@unchecked Sendable` argument above could not have
    /// covered.
    private var docUpdateSubscription: YSwift.YSubscription?

    // MARK: - Per-record observation

    /// Subscriptions for each record's nested Y.Map, keyed by record
    /// id. One per live record. Cancelled on record delete + on
    /// model deinit.
    private var recordSubscriptions: [String: Yniffi.YSubscription] = [:]
    /// Subscription on the model's root Y.Map — fires `.insertedNested`
    /// on record add, `.removedNested` on record delete.
    private var rootSubscription: Yniffi.YSubscription?
    private let observerLock = NSLock()

    // MARK: - Public change-listener API (Model.subscribe)

    /// Registered change listeners. Keyed by UUID so unsubscribe can
    /// find and remove its own entry without an identity trick on the
    /// closure. Guarded by `listenerLock`.
    private var listeners: [UUID: @Sendable () -> Void] = [:]
    private let listenerLock = NSLock()

    /// Register a callback that fires after any add, update, or
    /// delete on the model. Returns an unsubscribe closure. Matches
    /// js-bao browser's `Model.subscribe` (browser.js:3628).
    ///
    /// The callback runs on whichever thread committed the change:
    /// local writes fire synchronously on the writing thread AFTER the
    /// write transaction commits (matching js-bao, which notifies
    /// post-commit); remote changes fire from the
    /// observer-drain queue. A batch (`transact`) notifies once per
    /// model, not once per write. Callbacks may safely re-enter the
    /// model (query, write) since no transaction is open when they
    /// run. Keep callbacks fast and non-blocking.
    @discardableResult
    public func subscribe(_ callback: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let id = UUID()
        listenerLock.lock()
        listeners[id] = callback
        listenerLock.unlock()
        return { [weak self] in
            guard let self else { return }
            self.listenerLock.lock()
            self.listeners.removeValue(forKey: id)
            self.listenerLock.unlock()
        }
    }

    /// Fire every registered listener. Snapshot under the lock, then
    /// invoke outside it so a listener can safely (un)subscribe from
    /// within its own callback without deadlocking.
    internal func notifyListeners() {
        listenerLock.lock()
        let snapshot = Array(listeners.values)
        listenerLock.unlock()
        for cb in snapshot { cb() }
    }

    /// Notify listeners of a local write, deferring until the
    /// enclosing write transaction commits. js-bao notifies after the
    /// Y.Doc transaction closes; firing synchronously *inside* the
    /// open yrs transaction (the previous behavior) meant a
    /// subscriber observed half-committed batch state — and could
    /// deadlock if its callback touched anything that needs a new
    /// transaction (`query()` draining an observer task that calls
    /// `transactSync`, for example).
    ///
    /// Inside a transaction (the thread-local `activeTx` is set by
    /// `transact` / `withTx` / `withThrowingTx`), the model is queued
    /// on the thread's pending list — deduplicated, so a batch of N
    /// writes notifies once, matching js-bao's once-per-commit
    /// semantics. The outermost transaction wrapper flushes the queue
    /// right after `transactSync` returns. Outside a transaction it
    /// fires immediately.
    internal func notifyListenersAfterWrite() {
        // A record-log (format-3) transaction holds its saves for one entry;
        // the binding notifies each model it touched once that entry is applied.
        if let recordLog, recordLog.binding.isStagingOnThisThread { return }
        if activeTx != nil {
            let dict = Thread.current.threadDictionary
            var pending = dict[Self.pendingNotifyKey] as? [DynamicModel] ?? []
            if !pending.contains(where: { $0 === self }) {
                pending.append(self)
            }
            dict[Self.pendingNotifyKey] = pending
        } else {
            notifyListeners()
        }
    }

    /// Fire (and clear) the notifications queued on this thread for
    /// models bound to `docKey`'s doc. Called by the transaction
    /// wrappers after their `transactSync` closes — i.e. after the yrs
    /// commit — so subscriber callbacks observe fully-committed state
    /// and are free to open new transactions (query, write, etc.).
    /// Doc-scoped to match `activeTxByDoc`: a nested transaction on doc
    /// B closing must not flush notifications queued under doc A's
    /// still-open transaction.
    fileprivate static func flushPendingNotifications(for docKey: ObjectIdentifier) {
        let dict = Thread.current.threadDictionary
        guard let pending = dict[pendingNotifyKey] as? [DynamicModel],
              !pending.isEmpty else { return }
        let mine = pending.filter { $0.docIdentity == docKey }
        let rest = pending.filter { $0.docIdentity != docKey }
        if rest.isEmpty {
            dict.removeObject(forKey: pendingNotifyKey)
        } else {
            dict[pendingNotifyKey] = rest
        }
        for model in mine { model.notifyListeners() }
    }
    /// Serial queue that drains observer-driven SQLite work. Observers
    /// fire from inside yrs's commit hook (RwLock held), so they can't
    /// open a new `transactSync` directly — they dispatch here.
    /// Query methods sync on this queue before reading to ensure the
    /// SQLite mirror has caught up with any pending remote changes.
    /// Accessed by the observer delegates at file scope.
    internal let observerDrainQueue = DispatchQueue(
        label: "JsBaoClient.DynamicModel.observerDrain"
    )

    /// Per-instance queue marker so `awaitObserverDrain` can detect a
    /// re-entrant call from this model's own drain queue (a listener
    /// callback that runs `query()`, say) and skip the self-deadlocking
    /// `sync`. Set on `observerDrainQueue` in `init`.
    private let drainQueueKey = DispatchSpecificKey<Bool>()

    /// Serial queue used to run uniqueness reconciliation *off* the
    /// yrs update-observer callback. yrs's `observe_update_v1` fires
    /// from inside the commit path while the RwLock is still held, so
    /// opening a new `transactSync` from there would deadlock. See
    /// BaoModel.swift for the prior-art comment.
    private let reconcileQueue = DispatchQueue(
        label: "JsBaoClient.DynamicModel.reconcile"
    )

    // MARK: - Active-transaction thread-local
    //
    // `transact { ... }` stores the open yrs transaction on the
    // current thread's thread-dictionary. Every write/read helper in
    // DynamicModel routes through `withTx` (or `withThrowingTx`),
    // which reuses the thread-local if present or opens a new
    // transactSync otherwise. This gives batch atomicity (one yrs
    // commit for N writes) without threading a YrsTransaction through
    // every method signature.

    fileprivate static let activeTxKey = "JsBaoClient.DynamicModel.activeTx"

    /// Thread-local list of models with listener notifications queued
    /// while a write transaction is open. Flushed by the outermost
    /// transaction wrapper after `transactSync` returns.
    fileprivate static let pendingNotifyKey = "JsBaoClient.DynamicModel.pendingNotify"

    /// Open yrs transactions on this thread, keyed by the YDocument's
    /// identity. **Doc-scoped, not global**: a YrsTransaction is bound to
    /// one yrs doc, so a write to a model on doc B nested inside a
    /// `transact` on doc A must open B's own transaction — reusing A's
    /// would apply B's mutations through a transaction object belonging
    /// to a different doc. Same-doc nesting (any model sharing the same
    /// `YDocument` instance) still reuses the open transaction, which is
    /// what dodges the yrs reentrant-RwLock deadlock.
    fileprivate static var activeTxByDoc: [ObjectIdentifier: YrsTransaction] {
        get {
            Thread.current.threadDictionary[activeTxKey]
                as? [ObjectIdentifier: YrsTransaction] ?? [:]
        }
        set {
            if newValue.isEmpty {
                Thread.current.threadDictionary.removeObject(forKey: activeTxKey)
            } else {
                Thread.current.threadDictionary[activeTxKey] = newValue
            }
        }
    }

    fileprivate var docIdentity: ObjectIdentifier { ObjectIdentifier(doc) }

    /// The open transaction for **this model's doc** on the current
    /// thread, if any.
    fileprivate var activeTx: YrsTransaction? {
        Self.activeTxByDoc[docIdentity]
    }

    /// Open a single yrs transaction spanning every write/read done
    /// inside the closure. Mirrors js-bao's `BaseModel.withTransaction`.
    ///
    /// - Batch atomicity: observers fire once per batch, not per write.
    /// - Uniqueness enforcement sees records created earlier in the
    ///   batch, so consecutive creates with the same key still throw.
    /// - Nested `transact` calls reuse the outer transaction — no new
    ///   commit.
    /// - Partial-commit on throw: yrs does NOT roll back. Writes made
    ///   before a throw remain committed. Callers that need strict
    ///   all-or-nothing must track and undo manually.
    @discardableResult
    public func transact<T>(_ body: () throws -> T) throws -> T {
        // A record-log document's writes do not go through a yrs
        // transaction: its records are in its store, and its own `transact`
        // collects the saves into one entry.
        //
        // Nothing is lost by running the body directly. What `transact` buys a
        // format-1 model — one commit, uniqueness that sees the batch, one
        // notification — a record-log document already has per write: each write is
        // its own serialized operation that checks uniqueness against the
        // view and commits before it publishes. The one property that
        // does NOT carry over is batching, and yrs does not roll back either,
        // so neither layout ever offered all-or-nothing.
        // A record-log (format-3) document collects the saves made on this
        // thread into one entry, committed when the outermost transact exits —
        // the JS client's `withTransaction` on a format-3 document.
        if let recordLog {
            return try recordLog.binding.transaction(body)
        }
        if local != nil {
            return try body()
        }
        // Nested transact on the same doc: reuse the outer tx, no new
        // commit. A transact on a *different* doc opens its own.
        if activeTx != nil {
            return try body()
        }
        let docKey = docIdentity
        var result: Result<T, Error>!
        // `body` is non-escaping but `transactSync`'s closure wants
        // @escaping. Use withoutActuallyEscaping — the closure truly
        // doesn't escape past this call.
        withoutActuallyEscaping(body) { body in
            doc.transactSync { txn in
                Self.activeTxByDoc[docKey] = txn
                defer {
                    var map = Self.activeTxByDoc
                    map.removeValue(forKey: docKey)
                    Self.activeTxByDoc = map
                }
                do { result = .success(try body()) }
                catch { result = .failure(error) }
            }
        }
        // Commit is done — deliver listener notifications queued
        // during the batch (even on a throw: yrs doesn't roll back,
        // so writes made before the throw ARE committed).
        Self.flushPendingNotifications(for: docKey)
        return try result.get()
    }

    /// Non-throwing variant used by reads / deletes. Reuses the active
    /// transaction when one is in scope; otherwise opens one and
    /// publishes it via the thread-local so nested helpers (and the
    /// post-commit notification queue) see it.
    fileprivate func withTx<T>(_ body: (YrsTransaction) -> T) -> T {
        if let existing = activeTx {
            return body(existing)
        }
        let docKey = docIdentity
        var result: T!
        withoutActuallyEscaping(body) { body in
            doc.transactSync { txn in
                Self.activeTxByDoc[docKey] = txn
                defer {
                    var map = Self.activeTxByDoc
                    map.removeValue(forKey: docKey)
                    Self.activeTxByDoc = map
                }
                result = body(txn)
            }
        }
        Self.flushPendingNotifications(for: docKey)
        return result
    }

    /// Throwing variant used by writes. Errors thrown inside the body
    /// surface out of `transactSync` intact.
    fileprivate func withThrowingTx<T>(
        _ body: (YrsTransaction) throws -> T
    ) throws -> T {
        if let existing = activeTx {
            return try body(existing)
        }
        let docKey = docIdentity
        var result: Result<T, Error>!
        withoutActuallyEscaping(body) { body in
            doc.transactSync { txn in
                Self.activeTxByDoc[docKey] = txn
                defer {
                    var map = Self.activeTxByDoc
                    map.removeValue(forKey: docKey)
                    Self.activeTxByDoc = map
                }
                do { result = .success(try body(txn)) }
                catch { result = .failure(error) }
            }
        }
        Self.flushPendingNotifications(for: docKey)
        return try result.get()
    }

    /// Opens the model bound to a YDocument and syncs the `_meta_*`
    /// metadata. Safe to call on the same (doc, schema) pair multiple
    /// times — `SchemaSync` has a session cache.
    ///
    /// `DynamicModel` is the **untyped / runtime-schema** model — use it when
    /// you don't have a codegen'd type (generic tooling, the debug inspector,
    /// schema-from-the-wire). For a known model, prefer the codegen'd type's
    /// `Model.*` statics. Internally it's also the per-document engine that
    /// `MultiDocModel` connects into the shared cross-document store.
    ///
    /// - Parameters:
    ///   - doc: the YDocument hosting this model's records.
    ///   - schema: the model's runtime schema.
    ///   - docId: identifier for this doc inside the SQLite mirror.
    ///     Required when sharing an engine with other docs — see
    ///     `MultiDocModel`. Defaults to js-bao's legacy doc id
    ///     (`__legacy_default__`) for single-doc usage.
    ///   - sharedEngine: if non-nil, this DynamicModel writes its
    ///     rows into the supplied engine (tagged with `docId`).
    ///     When nil, a fresh engine is created. Multi-doc setups
    ///     pass the same engine to every per-doc model.
    public init(
        doc: YDocument,
        schema: PrimitiveSchema,
        docId: String = BaoModelQueryEngine.legacyDefaultDocId,
        sharedEngine: BaoModelQueryEngine? = nil
    ) {
        self.doc = doc
        self.schema = schema
        self.uniqueStringsetRefusal = schema.uniqueStringsetViolation?.message
        self.docId = docId
        observerDrainQueue.setSpecific(key: drainQueueKey, value: true)

        // Resolve the engine first so the table exists by the time
        // init's seeding loop tries to upsert rows into it.
        let engine = sharedEngine ?? BaoModelQueryEngine()
        let fields = schema.fields.map { (name: $0.key, type: $0.value.type.toLegacyFieldType()) }
        let indexedFields = Set(schema.fields.compactMap { (name, desc) in
            (desc.indexed || desc.unique) ? name : nil
        })
        let stringsetFields = Set(schema.fields.compactMap { (name, desc) in
            desc.type == .stringset ? name : nil
        })
        engine.ensureTable(
            modelName: schema.name,
            fields: fields,
            indexedFields: indexedFields,
            withDocIdColumn: true,
            stringsetFields: stringsetFields
        )
        self.queryEngine = engine

        // NOTE: _meta_* is NOT written here. js-bao parity (#2587): the JS
        // client writes model metadata at save-time (`BaseModel.save` ->
        // `syncModelMeta`), never at open/connect, so a client that only
        // reads a document sends no pre-sync CRDT writes — a cold open's
        // syncStep1 carries a genuinely empty state vector. See
        // `applyWrite`/`save`, which call the in-transaction
        // `SchemaSync.syncModelMeta(doc:schema:transaction:)`.

        // One-shot init transaction: install the root observer, then
        // iterate existing records and install per-record observers
        // + seed their SQLite rows. Doing this in a single tx means
        // we can't miss a record that gets added between "install
        // root obs" and "iterate records" — yrs is single-writer,
        // so no writes land while we hold the tx open.
        doc.transactSync { [self] txn in
            guard let root = txn.transactionGetOrInsertMap(name: self.schema.name)
                    as YrsMap? else { return }
            let rootDelegate = RootMapObserver(model: self)
            // Assigned under `observerLock` for the same reason as
            // `docUpdateSubscription` below (#1992): the instance has not
            // escaped yet, but taking the lock here is what makes the "every
            // subscription handle is `observerLock`-confined" claim in the
            // type's safety argument true without an extra exception. This
            // runs inside `transactSync`, so it nests `ffiLock -> observerLock`
            // — the same one-directional order the install path at
            // `installRecordObserverUnlocked` / `cancelRecordObserverUnlocked`
            // already uses.
            let subscription = root.observe(delegate: rootDelegate)
            self.observerLock.withLock { self.rootSubscription = subscription }
            let idCollector = KeyCollector()
            root.keys(tx: txn, delegate: idCollector)
            for recordId in idCollector.keys {
                self.installRecordObserverUnlocked(id: recordId, rootMap: root, tx: txn)
                self.upsertSqliteRow(id: recordId, rootMap: root, tx: txn)
            }
        }

        // Keep the doc-level subscription for post-merge unique
        // reconciliation. Cheap: just queues async work.
        //
        // Registered under `observerLock` so the handle's lifetime is covered
        // by the same lock as the other subscription handles (#1992). The
        // instance has not escaped yet, but taking the lock here is what makes
        // the "every subscription handle is `observerLock`-confined" claim in
        // the type's safety argument true without an exception.
        let subscription = doc.observeUpdate { [weak self] _ in
            guard let self else { return }
            self.reconcileQueue.async { [weak self] in
                self?.reconcileUniqueConstraints()
            }
        }
        observerLock.withLock { self.docUpdateSubscription = subscription }
    }

    deinit {
        // Read + clear under `observerLock`, then cancel outside it: `cancel()`
        // calls into the FFI and must not run with an unrelated lock held.
        let docSub = observerLock.withLock { () -> YSwift.YSubscription? in
            let s = docUpdateSubscription
            docUpdateSubscription = nil
            return s
        }
        docSub?.cancel()
        // `Yniffi.YSubscription` is the raw FFI handle — it auto-cancels on
        // Drop, which calls into yrs to unobserve. That unobserve MUST be
        // serialized against transactions on the same doc: multiple
        // DynamicModels bind one shared YDocument, so this deinit (running on
        // an arbitrary thread) can otherwise race another model's
        // transaction — the observer-deregistration-vs-transaction crash
        // class behind #1126. Drop the raw handles under the per-doc FFI lock
        // (recursive, so this is safe even if deinit fires inside a held
        // transaction on the same thread).
        doc.withExclusiveAccess {
            rootSubscription = nil
            recordSubscriptions.removeAll()
        }
    }

    public var modelName: String { schema.name }

    // MARK: - Create

    /// Create a record with a caller-supplied id. Throws
    /// `UniqueConstraintViolationError` if any resolved unique
    /// constraint is already held by a different record.
    @discardableResult
    public func create(id: String, values: [String: PrimitiveValue]) throws -> PrimitiveRecord {
        let seq = try applyWrite(id: id, values: values, isUpdate: false)
        return PrimitiveRecord(modelName: schema.name, id: id, model: self, recordLogSeq: seq)
    }

    /// Create a record auto-assigning its id from the `id` field's
    /// function default (typically `$generate_ulid`).
    @discardableResult
    public func create(values: [String: PrimitiveValue]) throws -> PrimitiveRecord {
        let id: String
        if let supplied = values["id"]?.asId ?? values["id"]?.asString {
            id = supplied
        } else if let def = schema.fields["id"]?.default,
                  case let .function(name) = def,
                  let gen = PrimitiveSchemaRegistry.shared.resolve(name),
                  let generated = gen().asString {
            id = generated
        } else {
            id = PrimitiveSchemaRegistry.generateULID()
        }
        var vals = values
        vals.removeValue(forKey: "id")
        return try create(id: id, values: vals)
    }

    /// Update the given fields on an existing record. Same uniqueness
    /// semantics as `create`. Omitted fields are left unchanged.
    public func update(id: String, values: [String: PrimitiveValue]) throws {
        try applyWrite(id: id, values: values, isUpdate: true)
    }

    /// Create-or-update by id, the way js-bao's `BaseModel.save` does:
    /// insert the record if it doesn't exist yet, otherwise update it in
    /// place. The insert-vs-update decision is made *inside* the write
    /// transaction (so it can't race a concurrent local write), and drives
    /// the same default-filling difference as `create` vs `update` — a new
    /// id fills unspecified fields from schema defaults; an existing id
    /// leaves omitted fields untouched.
    ///
    /// - Parameter changedFields: the fields the caller actually assigned,
    ///   js-bao's `_localChanges`. On the **update** path only these are
    ///   written, so a save built from a stale fetch doesn't re-write — and
    ///   clobber — fields another device changed concurrently. `nil`
    ///   means "no tracking information": every supplied value counts as a
    ///   change, which is the contract for untyped callers that already pass
    ///   just the fields they mean to write. The insert path ignores the set
    ///   and writes every supplied value — a brand-new record needs all of
    ///   its fields.
    ///
    ///   One thing `nil` does NOT opt out of: the second-stage value diff
    ///   (js-bao's `_diffWithYjsData`) runs on every update. A supplied
    ///   value that already equals the persisted one emits no op either
    ///   way, so an unchanged field never gets a fresh last-writer-wins
    ///   clock. Writing the same value again is not a way to win against a
    ///   concurrent remote edit.
    @discardableResult
    public func save(
        id: String,
        values: [String: PrimitiveValue],
        changedFields: Set<String>? = nil
    ) throws -> PrimitiveRecord {
        try refuseUniqueStringsetDeclaration()
        // A record-log document has no nested record maps, so the
        // insert-vs-update decision is read from the view and the write
        // goes through the record store. This is the path the GENERATED models
        // take (`CodegenAPI.save(in:)` → `MultiDocModel.save` → here), so it
        // has to route exactly as `create`/`update` do — a save that fell
        // through to `applyWriteInternal` would write format-1 nested maps into
        // a Y.Doc nothing reads, leaving no row in the view and no pending entry.
        //
        // `isUpdate: nil` — the decision is made INSIDE the document's
        // operation, against the view, so it cannot race a concurrent
        // local write. That is what the nested-map path below gets for free
        // from reading the record map inside its own transaction.
        if let local {
            let seq = try applyLocalWrite(
                local, id: id, values: values,
                isUpdate: nil, changedFields: changedFields
            )
            return PrimitiveRecord(modelName: schema.name, id: id, model: self, recordLogSeq: seq)
        }
        // Format 1: a model saved here is deprecated (records belong in a db3).
        try refuseVectorFieldsOffDb3()
        warnFormat1Save()
        try withThrowingTx { [self] txn in
            let root = txn.transactionGetOrInsertMap(name: self.schema.name)
            let isUpdate = root.getMap(tx: txn, key: id) != nil
            try self.applyWriteInternal(
                id: id, values: values, isUpdate: isUpdate,
                changedFields: changedFields, tx: txn
            )
            // JS parity: meta syncs at save-time (see applyWrite; #2587).
            SchemaSync.syncModelMeta(doc: self.doc, schema: self.schema, transaction: txn)
        }
        return PrimitiveRecord(modelName: schema.name, id: id, model: self)
    }

    /// `save`, and on a record-log (format-3) document, with `confirm: true`,
    /// return only once the room has acknowledged the entry the save
    /// committed — throwing the hand-back's `JsBaoError` when the room refuses
    /// it, or `.notFound` when the document closes first. With `confirm:
    /// false`, and on any other document, it returns as `save` does.
    @discardableResult
    public func save(
        id: String,
        values: [String: PrimitiveValue],
        changedFields: Set<String>? = nil,
        confirm: Bool
    ) async throws -> PrimitiveRecord {
        let record = try save(id: id, values: values, changedFields: changedFields)
        guard confirm, let recordLog, let seq = record.recordLogSeq else { return record }
        try await recordLog.binding.whenAcknowledged(seq)
        return record
    }

    /// `save` with a db3 write's guards (`options.condition`,
    /// `options.ifNotExists`) and `options.confirm`. On a record-log (format-3)
    /// document the guards ride the entry and the room judges them: a refused
    /// save is handed back as a `DocumentWriteRefusedEvent` carrying
    /// `current`, and with `confirm` thrown as `.db3ConditionNotMet` with
    /// `details["current"]`. `ifNotExists` saves the whole state as a create.
    /// On any other document the options are ignored and it saves as
    /// `save(id:values:changedFields:)` does.
    @discardableResult
    public func save(
        id: String,
        values: [String: PrimitiveValue],
        changedFields: Set<String>? = nil,
        options: Db3WriteOptions
    ) async throws -> PrimitiveRecord {
        guard let recordLog else { return try save(id: id, values: values, changedFields: changedFields) }
        try refuseUniqueStringsetDeclaration()
        let guards = RecordLogWriteGuards(condition: options.condition.map { .object($0) }, ifNotExists: options.ifNotExists)
        let seq = try applyLocalWrite(
            recordLog, id: id, values: values,
            isUpdate: options.ifNotExists ? false : nil, changedFields: changedFields, guards: guards
        )
        let record = PrimitiveRecord(modelName: schema.name, id: id, model: self, recordLogSeq: seq)
        if options.confirm, let seq { try await recordLog.binding.whenAcknowledged(seq) }
        return record
    }

    /// Add each of `fields` to a db3 record's field: a missing or non-numeric
    /// field starts at 0, and two increments of one field, made offline or
    /// concurrently on two devices, both count. Answers each field's new value
    /// as this device now shows it. Inside `transact` the increment joins the
    /// transaction's entry after the writes made before it, folded per field.
    /// A record neither the view nor the transaction holds throws
    /// `.db3RecordNotFound` and nothing is sent. Only a record-log (format-3)
    /// document takes an increment: any other throws `.invalidArgument`.
    /// `options.condition` rides the entry; for the room's values, or
    /// `options.confirm`, use the `async` form.
    @discardableResult
    public func increment(
        id: String, fields: [String: Double], options: Db3WriteOptions = Db3WriteOptions()
    ) throws -> [String: Double] {
        let recordLog = try incrementTarget()
        let (values, _) = try recordLog.increment(id: id, fields: fields, condition: options.condition.map { .object($0) })
        notifyListenersAfterWrite()
        return values
    }

    /// `increment` as a db3 write the room judges: with `options.confirm` or
    /// an `options.condition`, returns once the room applied it, with the
    /// values it left (never those of other writes still pending here), and
    /// throws its refusal: `.db3ConditionNotMet`, or `.db3RecordNotFound` for
    /// a record deleted meanwhile, each with `details["current"]`.
    ///
    /// ```swift
    /// let views = try await posts.increment(id: postId, fields: ["views": 1])
    /// ```
    @discardableResult
    public func increment(
        id: String, fields: [String: Double], options: Db3WriteOptions = Db3WriteOptions()
    ) async throws -> [String: Double] {
        let recordLog = try incrementTarget()
        let (values, seq) = try recordLog.increment(id: id, fields: fields, condition: options.condition.map { .object($0) })
        notifyListenersAfterWrite()
        guard let seq, options.confirm || options.condition != nil else { return values }
        let settlement = try await recordLog.binding.whenSettled(seq)
        guard let row = settlement.rows.first(where: { $0.model == schema.name && $0.id == id })?.row else { return values }
        return Dictionary(uniqueKeysWithValues: fields.keys.map { ($0, recordLogNumeric(row[$0])) })
    }

    /// The record-log delegate an increment writes through, or the refusal of a document that is not a db3.
    private func incrementTarget() throws -> RecordLogModelDelegate {
        guard let recordLog else {
            throw JsBaoError(
                code: .invalidArgument,
                message: "`\(schema.name).increment` writes to a db3; document `\(docId)` is not one. Nothing was written.",
                details: ["documentId": .string(docId)]
            )
        }
        return recordLog
    }

    /// Add a single member to a stringset field WITHOUT replacing the
    /// rest of the set. The underlying Y.Map is updated with one
    /// `insert(member, "true")` op — concurrent offline writes from
    /// other clients adding *different* members will all union when
    /// the docs reconcile (CRDT-friendly).
    ///
    /// This is the path to use for "add this tag", "add this user to
    /// the participants set", etc. The full-replace path
    /// (`update(id:, values: [field: .stringset([...])])`) overwrites
    /// the entire nested Y.Map, which loses concurrent adds.
    ///
    /// Throws if `fieldName` isn't a `.stringset` in the schema, the
    /// record doesn't exist, or the `maxCount` constraint would be
    /// violated.
    public func addStringsetMember(
        id: String,
        fieldName: String,
        member: String
    ) throws {
        guard let desc = schema.fields[fieldName] else {
            throw JsBaoError(
                code: .invalidArgument,
                message: "Unknown field `\(fieldName)` on model `\(schema.name)`"
            )
        }
        guard desc.type == .stringset else {
            throw JsBaoError(
                code: .invalidArgument,
                message: "Field `\(fieldName)` is type `\(desc.type)`, not stringset"
            )
        }
        if let maxLen = desc.maxLength, member.count > maxLen {
            throw FieldValidationError.stringsetMemberTooLong(
                field: fieldName, modelName: schema.name,
                limit: maxLen, member: member
            )
        }
        // A record-log document keeps its members in the store's member
        // index, not in a nested Y.Map, so the lookup below would report
        // `notFound` for a record this document holds and can read. One member
        // is a `patch` carrying one stringset delta: the same CRDT-friendly
        // union as the nested map's single `insert`.
        if let local {
            try local.addMember(
                id: id, field: fieldName, member: member, maxCount: desc.maxCount
            )
            notifyListenersAfterWrite()
            return
        }
        try withThrowingTx { tx in
            guard let root = tx.transactionGetOrInsertMap(name: schema.name)
                    as YrsMap? else {
                throw JsBaoError(
                    code: .notFound,
                    message: "Record `\(id)` not found on model `\(schema.name)`"
                )
            }
            guard let rec = root.getMap(tx: tx, key: id) else {
                throw JsBaoError(
                    code: .notFound,
                    message: "Record `\(id)` not found on model `\(schema.name)`"
                )
            }
            // Get-or-create the nested member map. Returns the existing
            // map when present, so we don't clobber concurrent members.
            let nested = rec.getOrInsertMap(tx: tx, key: fieldName)
            if let max = desc.maxCount {
                let collector = KeyCollector()
                nested.keys(tx: tx, delegate: collector)
                let willHaveCount = collector.keys.contains(member)
                    ? collector.keys.count
                    : collector.keys.count + 1
                if willHaveCount > max {
                    throw FieldValidationError.stringsetMaxCountExceeded(
                        field: fieldName, modelName: schema.name,
                        limit: max, got: willHaveCount
                    )
                }
            }
            nested.insert(tx: tx, key: member, value: "true")
        }
    }

    /// Remove a single member from a stringset field WITHOUT touching
    /// other members. Concurrent offline removes converge to "the
    /// member is gone"; concurrent adds of the same member after a
    /// remove follow yrs's standard last-writer-wins on the per-key
    /// position.
    ///
    /// No-ops if the member wasn't present. Throws if the record
    /// doesn't exist or the field isn't a stringset.
    public func removeStringsetMember(
        id: String,
        fieldName: String,
        member: String
    ) throws {
        guard let desc = schema.fields[fieldName] else {
            throw JsBaoError(
                code: .invalidArgument,
                message: "Unknown field `\(fieldName)` on model `\(schema.name)`"
            )
        }
        guard desc.type == .stringset else {
            throw JsBaoError(
                code: .invalidArgument,
                message: "Field `\(fieldName)` is type `\(desc.type)`, not stringset"
            )
        }
        // The large-document half, for the same reason as the add above.
        if let local {
            guard try local.removeMember(id: id, field: fieldName, member: member)
            else { return }
            notifyListenersAfterWrite()
            return
        }
        try withThrowingTx { tx in
            guard let root = tx.transactionGetOrInsertMap(name: schema.name)
                    as YrsMap? else {
                throw JsBaoError(
                    code: .notFound,
                    message: "Record `\(id)` not found on model `\(schema.name)`"
                )
            }
            guard let rec = root.getMap(tx: tx, key: id) else {
                throw JsBaoError(
                    code: .notFound,
                    message: "Record `\(id)` not found on model `\(schema.name)`"
                )
            }
            guard let nested = rec.getMap(tx: tx, key: fieldName) else {
                return // no-op: field absent
            }
            _ = try? nested.remove(tx: tx, key: member)
        }
    }

    /// Reject an empty primary key the CALLER supplied to an upsert,
    /// before any match resolution runs.
    ///
    /// `applyWriteInternal`'s guard sees only the *resolved* id, and on an
    /// upsert merge that's the matched record's id — the caller's invalid
    /// one is discarded on the way there (JS auto-id parity), so the guard
    /// never fires and the write lands on the matched record. js-bao draws
    /// the line earlier: `save()` runs its falsy-id check (`if (!this.id)
    /// throw "Cannot save item without an id."`) BEFORE the deferred
    /// `upsertOn` lookup, and `upsertByUnique` assigns `dataToUpsert` onto
    /// the matched record so an empty `id` there trips that same check on
    /// the merge path. So an empty key is rejected whether or not the
    /// unique value already names a record.
    ///
    /// "Supplied" follows the same precedence the insert paths use to
    /// resolve the id: the explicit `id:` argument first, then an `id`
    /// carried in the caller's values. `nil` means the caller supplied no
    /// key at all — that's the auto-generate path, not an empty one.
    internal static func requireNonEmptySuppliedId(
        _ id: String?,
        data: [String: PrimitiveValue],
        modelName: String
    ) throws {
        let supplied = id ?? data["id"].flatMap { $0.asId ?? $0.asString }
        guard let supplied, supplied.isEmpty else { return }
        throw FieldValidationError.requiredFieldMissing(
            field: "id", modelName: modelName
        )
    }

    /// Insert-or-update by a single-field unique value. Mirrors
    /// js-bao's `save({ upsertOn: field })`.
    ///
    /// If `_uniqueIdx_{model}_{constraint}` already holds an entry for
    /// the built key, this merges the caller-supplied fields into that
    /// existing record (id is reassigned). Otherwise a new record is
    /// inserted with the supplied or auto-generated id.
    ///
    /// Only caller-provided fields are written on the merge path —
    /// fields not mentioned are left untouched. Schema defaults apply
    /// only on the insert path.
    /// - Parameter explicitId: `true` when `id` was pinned by the caller
    ///   (the codegen's designated `init(id:…)`), `false` when it was
    ///   auto-generated (the auto-id convenience init). On the merge
    ///   path an explicit id that differs from the matched record's id
    ///   throws `UpsertError.explicitIdConflict` — mirroring js-bao's
    ///   `_constructorProvidedId && this.id !== existingId` guard. A
    ///   non-explicit id is silently discarded on merge (JS auto-id
    ///   parity), which is the default.
    /// - Parameter changedFields: the fields the caller actually assigned
    ///   (see `save(id:values:changedFields:)`). Applies to the merge path
    ///   only — the insert path writes every supplied value. The lookup key
    ///   is always built from the full `values`, changed or not.
    @discardableResult
    public func upsert(
        _ values: [String: PrimitiveValue],
        on field: String,
        id: String? = nil,
        explicitId: Bool = false,
        changedFields: Set<String>? = nil
    ) throws -> UpsertResult {
        // --- Validate the upsert-on input up-front (no tx yet) -------
        guard let fieldValue = values[field] else {
            throw UpsertError.missingField(field: field)
        }
        // Match js-bao: null/undefined/empty-string disallowed.
        if case let .string(s) = fieldValue, s.isEmpty {
            throw UpsertError.nullOrEmptyField(field: field)
        }

        // The field must have a registered single-field unique
        // constraint (compound uniques are not a valid upsert target).
        let constraintOpt = schema.resolvedUniqueConstraints.first {
            $0.fields == [field]
        }
        guard let constraint = constraintOpt else {
            throw UpsertError.noSingleFieldUniqueConstraint(field: field)
        }

        // Build the upsert key eagerly — bails if the value can't key.
        guard let key = UniqueIndex.buildKey(fields: [field], values: values) else {
            throw UpsertError.nullOrEmptyField(field: field)
        }

        // The caller's key is checked here, not just after resolution —
        // the merge path below would otherwise substitute the matched
        // record's id for it. js-bao's guard sits in the same place: after
        // the `upsertOn` validation, before the deferred lookup.
        try Self.requireNonEmptySuppliedId(
            id, data: values, modelName: schema.name
        )

        // --- Resolve inside a single transaction to avoid TOCTOU ----
        var resolved: Result<(id: String, wasCreated: Bool), Error> =
            .success((id: "", wasCreated: false))

        // A record-log document keeps no `_uniqueIdx_*` map: the write path
        // checks uniqueness against the view, because an index map
        // cannot hold a document of this size. Reading one here would find it
        // empty for EVERY value, take the insert path, and then be refused by
        // that same view check — so upserting an existing value threw a
        // uniqueness violation instead of updating the record it names.
        let resolveExisting: () -> String? = { [self] in
            if let local {
                return try? local.findId(fields: [field], values: [fieldValue])
            }
            // Only a readable owner is a match: an index entry with no
            // record behind it is a miss, not a record to merge into —
            // and a readable row the index does not name is the record
            // to merge into (#3252 — see `readableOwner`).
            return withTx { txn in
                let root = txn.transactionGetOrInsertMap(name: self.schema.name)
                return self.readableOwner(
                    of: key, values: values, constraint: constraint,
                    rootMap: root, tx: txn
                )
            }
        }

        if let existingId = resolveExisting() {
            // Merge path. JS `save({ upsertOn })` matches by the unique
            // field and updates the existing record — the existing id
            // wins. JS throws its upsertOn-conflict error ONLY when the
            // caller pinned an explicit id that differs from the match
            // (`_constructorProvidedId && this.id !== existingId`); an
            // auto-generated id is silently discarded. We mirror that
            // exactly via the `explicitId` provenance flag.
            if explicitId, let supplied = id, supplied != existingId {
                resolved = .failure(
                    UpsertError.explicitIdConflict(
                        supplied: supplied, existing: existingId
                    )
                )
            } else {
                resolved = .success((id: existingId, wasCreated: false))
            }
        } else {
            // Insert path. Resolve the id: caller-supplied > schema
            // default generator > fallback ULID.
            let newId: String
            if let supplied = id {
                newId = supplied
            } else if let suppliedId = values["id"]?.asId
                      ?? values["id"]?.asString {
                newId = suppliedId
            } else if let def = self.schema.fields["id"]?.default,
                      case let .function(name) = def,
                      let gen = PrimitiveSchemaRegistry.shared.resolve(name),
                      let generated = gen().asString {
                newId = generated
            } else {
                newId = PrimitiveSchemaRegistry.generateULID()
            }
            resolved = .success((id: newId, wasCreated: true))
        }

        let outcome = try resolved.get()

        // --- Apply the write through the existing enforcement path --
        // `isUpdate = !wasCreated` so applyWrite only writes
        // caller-provided fields on the merge path, and applies schema
        // defaults only on the insert path.
        var toWrite = values
        toWrite.removeValue(forKey: "id")
        // A record-log document's room resolves an upsert too: a create that
        // found no holder in this client's view travels as an upsert on the
        // field, so two clients creating the same key apart end as one record.
        let seq = try applyWrite(
            id: outcome.id, values: toWrite, isUpdate: !outcome.wasCreated,
            changedFields: changedFields, upsertOn: outcome.wasCreated ? field : nil
        )

        return UpsertResult(
            record: PrimitiveRecord(
                modelName: schema.name, id: outcome.id, model: self, recordLogSeq: seq
            ),
            wasCreated: outcome.wasCreated
        )
    }

    // MARK: - Read

    public func find(id: String) -> PrimitiveRecord? {
        // A record-log document's records are in its store, not in nested
        // maps.
        if let local {
            guard (try? local.exists(id: id)) == true else { return nil }
            return PrimitiveRecord(modelName: schema.name, id: id, model: self)
        }
        let exists = withTx { [self] txn in
            let root = txn.transactionGetMap(name: self.schema.name)
            return root?.getMap(tx: txn, key: id) != nil
        }
        return exists ? PrimitiveRecord(modelName: schema.name, id: id, model: self) : nil
    }

    public func findAll() -> [PrimitiveRecord] {
        if let local {
            return ((try? local.allIds()) ?? []).map {
                PrimitiveRecord(modelName: schema.name, id: $0, model: self)
            }
        }
        return withTx { [self] txn in
            guard let root = txn.transactionGetMap(name: self.schema.name) else { return [] }
            let collector = KeyCollector()
            root.keys(tx: txn, delegate: collector)
            return collector.keys.map {
                PrimitiveRecord(modelName: self.schema.name, id: $0, model: self)
            }
        }
    }

    // MARK: - Query (SQLite-backed mirror)

    /// MongoDB-style filtered query against a SQLite mirror of the
    /// model's records. Local writes keep the mirror synchronously
    /// up-to-date; remote writes are picked up asynchronously via
    /// the root-map observer. We drain that queue before reading so
    /// callers always see the latest state.
    public func query(_ filter: DocumentFilter? = nil, options: QueryOptions? = nil) throws -> [[String: JSONValue]] {
        // A record-log document's records are not in this engine's mirror;
        // they are in its own store's view.
        if let local { return try local.query(filter: filter, options: options) }
        awaitObserverDrain()
        return try queryEngine.query(
            modelName: schema.name, filter: filter, options: options,
            scopedToDocId: docId,
            stringsetFields: stringsetFieldNames
        )
    }

    /// Names of fields that use the stringset layout — stored in
    /// per-field junction tables `{main}__{field}` rather than on the
    /// main row. Consumed by the engine's `$contains` translator and
    /// by the post-query population pass, and by the delete/upsert
    /// paths so the right junction tables get swept.
    internal var stringsetFieldNames: Set<String> {
        Set(schema.fields.compactMap { $0.value.type == .stringset ? $0.key : nil })
    }

    /// Batch-prefetch variant. Runs the base query then, for each
    /// include spec, collects FK values and does ONE target lookup
    /// per spec instead of N-per-record. Mirrors js-bao's
    /// `query(filter, {include: [...]})` — results arrive with
    /// related records attached under `row["_related"][resultKey]`.
    public func query(
        _ filter: DocumentFilter? = nil,
        options: QueryOptions? = nil,
        include: [Include]
    ) throws -> [[String: JSONValue]] {
        // A db3's includes resolve within its own view, by the reader's statements.
        if let local { return try local.query(filter: filter, options: options, include: include) }
        var rows = try query(filter, options: options)
        try IncludeResolver.resolve(rows: &rows, includes: include, depth: 0)
        return rows
    }

    /// Paginated include variant. Same batching semantics, but the
    /// result carries cursors.
    ///
    /// Rows come back as the shared `Sendable` row bag (`PrimitiveRow`)
    /// with the `_related` attachment inside `raw` exactly as before.
    public func queryPaged(
        _ filter: DocumentFilter? = nil,
        options: QueryOptions? = nil,
        include: [Include]
    ) throws -> PagedQueryResult<PrimitiveRow> {
        if let local { return try local.queryPaged(filter: filter, options: options, include: include) }
        let base = try localPaged(filter: filter, options: options)
        // Unwrap → resolve includes (which mutates the rows in place) → rewrap.
        var rows = base.data.map(\.raw)
        try IncludeResolver.resolve(rows: &rows, includes: include, depth: 0)
        return PagedQueryResult(
            data: rows.map(PrimitiveRow.init(raw:)),
            nextCursor: base.nextCursor,
            prevCursor: base.prevCursor,
            hasMore: base.hasMore
        )
    }

    /// Paginated variant. Returns a `PaginatedResult` carrying the
    /// page's rows plus opaque cursors for next/prev navigation.
    /// Throws `InvalidCursorError` if the supplied cursor was
    /// generated under a different sort order.
    public func queryPaged(
        _ filter: DocumentFilter? = nil,
        options: QueryOptions? = nil
    ) throws -> PagedQueryResult<PrimitiveRow> {
        try localPaged(filter: filter, options: options)
    }

    /// One page, from whichever store holds this document's records.
    private func localPaged(
        filter: DocumentFilter?, options: QueryOptions?
    ) throws -> PagedQueryResult<PrimitiveRow> {
        if let local { return try local.queryPaged(filter: filter, options: options) }
        awaitObserverDrain()
        return try queryEngine.queryPaged(
            modelName: schema.name, filter: filter, options: options,
            scopedToDocId: docId,
            stringsetFields: stringsetFieldNames
        )
    }

    /// How many of this document's records match `filter`. On a db3,
    /// `options.maxDrift` refuses the count `DB3_DRIFT_EXCEEDED` as a page is;
    /// the other options do not apply to a count.
    public func count(_ filter: DocumentFilter? = nil, options: QueryOptions? = nil) throws -> Int {
        if let local { return try local.count(filter: filter, options: options) }
        awaitObserverDrain()
        return try queryEngine.count(
            modelName: schema.name, filter: filter, scopedToDocId: docId,
            stringsetFields: stringsetFieldNames
        )
    }

    public func aggregate(_ options: AggregateOptions) throws -> [[String: JSONValue]] {
        try QueryTranslator.validatePeriodLevels(options.groupBy, fields: schema.fields)
        if let local { return try local.aggregate(options) }
        awaitObserverDrain()
        // `options.documents` reaches the engine through `options`, which
        // ANDs it with `scopedToDocId`: on a shared engine this member must
        // never answer another document's rows for a scope it was handed
        // (finding 3760-R6).
        return try queryEngine.aggregate(
            modelName: schema.name, options: options, scopedToDocId: docId,
            stringsetFields: stringsetFieldNames
        )
    }

    /// Convert a `PrimitiveValue` into the bind-friendly value that
    /// `BaoModelQueryEngine.bindValue` understands.
    ///
    /// Stringsets are deliberately omitted here — they no longer live
    /// on the main table's row dict. `upsertSqliteRow` pulls stringset
    /// values out separately and passes them to the engine via its
    /// `stringsets` parameter so they land in the junction tables.
    private func sqliteRepresentation(of value: PrimitiveValue) -> JSONValue? {
        switch value {
        case let .string(s):    return .string(s)
        case let .number(n):    return .number(n)
        case let .boolean(b):   return .bool(b)
        case let .id(s):        return .string(s)
        case let .date(s):      return .string(s)
        case .stringset:        return nil
        case let .json(d):      return .string(String(data: d, encoding: .utf8) ?? "")
        case let .vector(v):    return .array(v.map { .number(Double($0)) })
        case let .other(_, json): return json
        }
    }

    /// Resolve and validate the constraint + lookup key for an
    /// `upsertByUnique` call. Shared by the single-doc path below and by
    /// `MultiDocModel.upsertByUnique`'s cross-doc search so both build
    /// the identical key. Mirrors js-bao's lookup-key construction,
    /// including the optional `uniqueLookupValue` cross-check.
    ///
    /// - Parameter uniqueLookupValue: when non-nil, the explicit lookup
    ///   values (one per constraint field). They must match the values
    ///   carried in `data` for those fields — js-bao throws on mismatch.
    ///   When nil, the lookup values come straight from `data` (the
    ///   single-arg Swift convention).
    func resolveUpsertConstraintKey(
        constraint name: String,
        data: [String: PrimitiveValue],
        uniqueLookupValue: [PrimitiveValue]? = nil
    ) throws -> (constraint: ConstraintDescriptor, key: String) {
        guard let constraint = schema.resolvedUniqueConstraints
            .first(where: { $0.name == name })
        else {
            throw FindByUniqueError.constraintNotFound(name)
        }

        // Every constraint field must be present in `data` — we need
        // all of them (the merged write carries them too).
        for f in constraint.fields where data[f] == nil {
            throw UpsertByUniqueError.missingConstraintField(field: f)
        }

        // When the caller hands us an explicit lookup value, validate
        // its arity + that it agrees with `data` field-by-field, then
        // key off it. Otherwise key off `data` directly.
        let keyValues: [PrimitiveValue]
        if let lookup = uniqueLookupValue {
            guard lookup.count == constraint.fields.count else {
                throw UpsertByUniqueError.lookupValueArityMismatch(
                    constraint: name,
                    expected: constraint.fields.count,
                    got: lookup.count
                )
            }
            for (idx, field) in constraint.fields.enumerated() {
                if data[field] != lookup[idx] {
                    throw UpsertByUniqueError.lookupValueMismatch(
                        constraint: name, field: field
                    )
                }
            }
            keyValues = lookup
            guard let key = UniqueIndex.buildKey(
                fields: constraint.fields,
                values: Dictionary(
                    uniqueKeysWithValues: zip(constraint.fields, keyValues)
                )
            ) else {
                throw UpsertByUniqueError.missingConstraintField(
                    field: constraint.fields.first ?? ""
                )
            }
            return (constraint, key)
        }

        guard let key = UniqueIndex.buildKey(
            fields: constraint.fields, values: data
        ) else {
            // Shouldn't happen if every constraint field is non-null,
            // but `buildKey` is the source of truth.
            throw UpsertByUniqueError.missingConstraintField(
                field: constraint.fields.first ?? ""
            )
        }
        return (constraint, key)
    }

    /// Look up the existing record id for a precomputed constraint key
    /// inside this doc, or `nil`. Used by the cross-doc search.
    ///
    /// - Parameter orderedValues: the constraint's values in field order. A
    ///   record-log document has no `_uniqueIdx_*` map to look a KEY up in — it asks
    ///   the view for the row holding those values — so a caller
    ///   that wants an answer from one has to pass them. Without them a large
    ///   document answers `nil`, which is "no owner here". On the nested-map
    ///   path the same values feed the mirror fallback in `readableOwner`;
    ///   without them only the index entry is vetted.
    func existingRecordId(
        constraintName name: String,
        key: String,
        orderedValues: [PrimitiveValue]? = nil
    ) -> String? {
        guard let constraint = schema.resolvedUniqueConstraints
            .first(where: { $0.name == name })
        else { return nil }
        if let local {
            guard let orderedValues else { return nil }
            return try? local.findId(
                fields: constraint.fields, values: orderedValues
            )
        }
        var values: [String: PrimitiveValue] = [:]
        if let orderedValues {
            for (f, v) in zip(constraint.fields, orderedValues) { values[f] = v }
        }
        // Outside a write transaction, let the mirror catch up first so
        // the fallback sees what `query` would (draining inside an open
        // transaction would deadlock — see `awaitObserverDrain`).
        if activeTx == nil { awaitObserverDrain() }
        return withTx { [self] txn in
            let root = txn.transactionGetOrInsertMap(name: self.schema.name)
            return self.readableOwner(
                of: key, values: values, constraint: constraint,
                rootMap: root, tx: txn
            )
        }
    }

    /// The record that readably owns `key` under `constraint`, or `nil`.
    ///
    /// The `_uniqueIdx_*` map is a cache over the records, not the record
    /// store, and the two can disagree: a replica can hold an index
    /// entry for a record whose structs have not landed yet, or an entry a
    /// field change or delete left behind. The app then sees a `query` that
    /// returns no row for the key and a save refused for that same row —
    /// the index knew a row nothing else could read.
    ///
    /// So an entry counts only when its owner is readable: the record map
    /// exists under that id, and the key built from the record's stored
    /// fields is `key`. Anything else is a stale entry, and every lookup
    /// that decides between "collides" and "free" — the save pre-flight,
    /// `upsert(on:)`, `upsertByUnique` and the cross-document search —
    /// treats it as a miss, so the write that follows lands and rewrites
    /// the entry to the record that really holds the key.
    ///
    /// A miss is not yet "free", though. The row store can hold a record
    /// the index does not name — a stale entry pointing elsewhere, or a
    /// record written before index maintenance — and `query` returns that
    /// row. Taking the miss at face value would let a duplicate in that the
    /// next reconciliation resolves by deleting one of the two. So on a miss
    /// the mirror behind `query` is asked for the constraint `values` (the
    /// same fallback js-bao's `save()` runs on an index miss), and a row it
    /// lists counts only when it is readable in `tx` by the same rule as an
    /// index entry — the mirror can lag a remote change, and the record
    /// store, not the mirror, decides. `excluding` skips the record being
    /// written, so an update that keeps its own key is not its own conflict.
    ///
    /// Nested-map documents only: a record-log document has no `_uniqueIdx_*`
    /// map and checks uniqueness against its view, so the
    /// rule does not apply there.
    ///
    /// Reads inside the caller's transaction so the decision is made
    /// against the same state the write commits.
    private func readableOwner(
        of key: String,
        values: [String: PrimitiveValue],
        constraint: ConstraintDescriptor,
        rootMap: YrsMap,
        tx: YrsTransaction,
        excluding excludedId: String? = nil
    ) -> String? {
        let indexMap = tx.transactionGetOrInsertMap(
            name: UniqueIndex.mapName(
                modelName: schema.name, constraintName: constraint.name
            )
        )
        if let raw = try? indexMap.get(tx: tx, key: key),
           let owner = PrimitiveValue.decodeJsonString(raw),
           holds(key, recordId: owner, constraint: constraint, rootMap: rootMap, tx: tx) {
            return owner
        }

        // Index miss (or stale entry): the mirror `query` reads decides.
        var filter: DocumentFilter = [:]
        for field in constraint.fields {
            guard let value = values[field],
                  let sql = sqliteRepresentation(of: value)
            else { return nil }
            filter[field] = sql
        }
        guard let rows = try? queryEngine.query(
            modelName: schema.name, filter: filter,
            scopedToDocId: docId, stringsetFields: stringsetFieldNames
        ) else { return nil }
        for row in rows {
            guard let candidate = row["id"]?.stringValue,
                  candidate != excludedId,
                  holds(key, recordId: candidate, constraint: constraint,
                        rootMap: rootMap, tx: tx)
            else { continue }
            return candidate
        }
        return nil
    }

    /// Whether the record under `recordId` is readable in `tx` and the key
    /// its stored fields build under `constraint` is `key`.
    private func holds(
        _ key: String,
        recordId: String,
        constraint: ConstraintDescriptor,
        rootMap: YrsMap,
        tx: YrsTransaction
    ) -> Bool {
        guard let rec = rootMap.getMap(tx: tx, key: recordId) else { return false }
        let held = UniqueIndex.buildKey(
            fields: constraint.fields,
            values: snapshotFromMap(rec: rec, tx: tx)
        )
        return held == key
    }

    /// Merge `data` into the existing record `existingId` in this doc.
    /// Shared by the single- and cross-doc merge paths.
    ///
    /// - Parameter changedFields: the caller-assigned fields (see
    ///   `save(id:values:changedFields:)`); `nil` merges every supplied value.
    func mergeExisting(
        existingId: String,
        data: [String: PrimitiveValue],
        changedFields: Set<String>? = nil
    ) throws -> UpsertResult {
        var values = data
        values.removeValue(forKey: "id")
        try applyWrite(
            id: existingId, values: values, isUpdate: true,
            changedFields: changedFields
        )
        return UpsertResult(
            record: PrimitiveRecord(
                modelName: schema.name, id: existingId, model: self
            ),
            wasCreated: false
        )
    }

    /// Insert a new record in this doc, resolving the id the same way
    /// the single-doc path does.
    func insertNew(
        id: String?, data: [String: PrimitiveValue]
    ) throws -> UpsertResult {
        let newId: String
        if let supplied = id {
            newId = supplied
        } else if let dataId = data["id"]?.asId ?? data["id"]?.asString {
            newId = dataId
        } else if let def = schema.fields["id"]?.default,
                  case let .function(name) = def,
                  let gen = PrimitiveSchemaRegistry.shared.resolve(name),
                  let generated = gen().asString {
            newId = generated
        } else {
            newId = PrimitiveSchemaRegistry.generateULID()
        }
        var values = data
        values.removeValue(forKey: "id")
        try applyWrite(id: newId, values: values, isUpdate: false)
        return UpsertResult(
            record: PrimitiveRecord(
                modelName: schema.name, id: newId, model: self
            ),
            wasCreated: true
        )
    }

    /// Explicit "find by constraint OR create" primitive. Mirrors
    /// js-bao's `BaseModel.upsertByUnique`.
    ///
    /// - Parameters:
    ///   - name: resolved unique constraint name (single-field or compound).
    ///   - data: the full or partial record. MUST include every field
    ///     named by the constraint — those values form the lookup key.
    ///   - mode: `.either` insert-or-update; `.mustExist` only update;
    ///     `.mustNotExist` only insert.
    ///   - id: optional caller-supplied id used when inserting.
    ///   - uniqueLookupValue: optional explicit lookup value(s), one per
    ///     constraint field. Mirrors js-bao's separate `uniqueLookupValue`
    ///     argument; when nil the key is built from `data`.
    ///   - changedFields: the fields the caller actually assigned (see
    ///     `save(id:values:changedFields:)`). Applies to the merge path only.
    ///
    /// Single-doc scope: searches only this doc. Cross-doc search (every
    /// connected document, per js-bao) is `MultiDocModel.upsertByUnique`.
    @discardableResult
    public func upsertByUnique(
        constraint name: String,
        data: [String: PrimitiveValue],
        mode: UpsertMode = .either,
        id: String? = nil,
        uniqueLookupValue: [PrimitiveValue]? = nil,
        changedFields: Set<String>? = nil
    ) throws -> UpsertResult {
        let (constraint, key) = try resolveUpsertConstraintKey(
            constraint: name, data: data, uniqueLookupValue: uniqueLookupValue
        )

        // Before the lookup: a match would otherwise supply the id the
        // caller failed to (see `requireNonEmptySuppliedId`).
        try Self.requireNonEmptySuppliedId(
            id, data: data, modelName: schema.name
        )

        let existingId = existingRecordId(
            constraintName: name, key: key,
            orderedValues: constraint.fields.compactMap { data[$0] }
        )

        switch mode {
        case .mustExist where existingId == nil:
            throw UpsertByUniqueError.recordNotFound(constraint: name)
        case .mustNotExist where existingId != nil:
            throw UniqueConstraintViolationError(
                modelName: schema.name,
                constraintName: name,
                fields: constraint.fields,
                attemptedRecordId: id ?? "(auto)",
                existingRecordId: existingId!
            )
        default:
            break
        }

        if let existingId {
            return try mergeExisting(
                existingId: existingId, data: data, changedFields: changedFields
            )
        }
        return try insertNew(id: id, data: data)
    }

    // MARK: - Post-merge uniqueness reconciliation

    /// Scan the model's records for post-merge uniqueness invariant
    /// violations and repair them. Mirrors js-bao's
    /// `resolveConflictsForBatch` in `BaseModel.ts`.
    ///
    /// When two offline clients create records that both pass the local
    /// uniqueness check and later merge via yrs, both records survive —
    /// yrs is deterministic at the CRDT level, but the application-layer
    /// uniqueness invariant is now broken. For each unique constraint,
    /// this method groups records by unique key, picks the largest id
    /// as the winner (matches js-bao's ULID-sortable convention),
    /// deletes the losers, and rewrites the `_uniqueIdx_*` entries to
    /// point at the survivors.
    ///
    /// Safe to call any time — a no-op when no duplicates exist.
    /// Idempotent.
    public func reconcileUniqueConstraints() {
        guard !schema.resolvedUniqueConstraints.isEmpty else { return }
        withTx { [self] txn in
            self.runReconcile(tx: txn)
        }
    }

    private func runReconcile(tx: YrsTransaction) {
        guard let root = tx.transactionGetMap(name: schema.name) else { return }

        // Collect all record ids.
        let idCollector = KeyCollector()
        root.keys(tx: tx, delegate: idCollector)
        if idCollector.keys.count < 2 { return }

        // Pre-read every record's field values once.
        var recordValues: [String: [String: PrimitiveValue]] = [:]
        for recordId in idCollector.keys {
            guard let rec = root.getMap(tx: tx, key: recordId) else { continue }
            recordValues[recordId] = snapshotFromMap(rec: rec, tx: tx)
        }

        // Per-constraint: build key→[recordId…] groups; losers go to
        // idsToDiscard. Mirrors js-bao's "sort ascending, keep last"
        // deterministic winner rule.
        var idsToDiscard: Set<String> = []
        for constraint in schema.resolvedUniqueConstraints {
            var groups: [String: [String]] = [:]
            for (recordId, values) in recordValues where !idsToDiscard.contains(recordId) {
                guard let key = UniqueIndex.buildKey(
                    fields: constraint.fields, values: values
                ) else { continue } // null-keyed → exempt
                groups[key, default: []].append(recordId)
            }
            for (_, ids) in groups where ids.count > 1 {
                let sorted = ids.sorted()
                for loser in sorted.dropLast() {
                    idsToDiscard.insert(loser)
                }
            }
        }

        if idsToDiscard.isEmpty { return }

        // Delete each loser and clean its `_uniqueIdx_*` entries (only
        // if the index still points at the discarded id; the yrs LWW
        // merge may have pre-picked a different owner).
        for loserId in idsToDiscard {
            let losersValues = recordValues[loserId] ?? [:]
            for constraint in schema.resolvedUniqueConstraints {
                guard let key = UniqueIndex.buildKey(
                    fields: constraint.fields, values: losersValues
                ) else { continue }
                let indexMap = tx.transactionGetOrInsertMap(
                    name: UniqueIndex.mapName(
                        modelName: schema.name,
                        constraintName: constraint.name
                    )
                )
                if let raw = try? indexMap.get(tx: tx, key: key),
                   PrimitiveValue.decodeJsonString(raw) == loserId {
                    _ = try? indexMap.remove(tx: tx, key: key)
                }
            }
            _ = try? root.remove(tx: tx, key: loserId)
        }

        // Reconcile `_uniqueIdx_*` to point at surviving records.
        // Matches js-bao's final pass (BaseModel.ts lines 1608–1628).
        for constraint in schema.resolvedUniqueConstraints {
            let indexMap = tx.transactionGetOrInsertMap(
                name: UniqueIndex.mapName(
                    modelName: schema.name,
                    constraintName: constraint.name
                )
            )
            for (recordId, values) in recordValues where !idsToDiscard.contains(recordId) {
                guard let key = UniqueIndex.buildKey(
                    fields: constraint.fields, values: values
                ) else { continue }
                if let raw = try? indexMap.get(tx: tx, key: key),
                   PrimitiveValue.decodeJsonString(raw) == recordId {
                    continue
                }
                indexMap.insert(
                    tx: tx,
                    key: key,
                    value: PrimitiveValue.jsonEncodeString(recordId)
                )
            }
        }
    }

    // MARK: - findByUnique

    /// Look up a record by the value of a single-field unique
    /// constraint. Convenience wrapper over the compound form.
    ///
    /// Matches js-bao's `findByUnique(constraintName, value)` shape
    /// (see `BaseModel.ts` line 3631).
    public func findByUnique(
        constraint name: String,
        value: PrimitiveValue
    ) throws -> PrimitiveRecord? {
        try findByUnique(constraint: name, values: [value])
    }

    /// Look up a record by the positional values of a resolved
    /// unique constraint. Values must be in the same order as
    /// `constraint.fields`.
    ///
    /// Returns nil on an index miss or a null/missing value (matches
    /// js-bao's null-key bypass). Throws if the constraint name is
    /// unknown or the value count doesn't match the field count.
    public func findByUnique(
        constraint name: String,
        values: [PrimitiveValue]
    ) throws -> PrimitiveRecord? {
        guard let constraint = schema.resolvedUniqueConstraints
            .first(where: { $0.name == name })
        else {
            throw FindByUniqueError.constraintNotFound(name)
        }
        guard values.count == constraint.fields.count else {
            throw FindByUniqueError.fieldCountMismatch(
                expected: constraint.fields.count, got: values.count
            )
        }

        // A record-log document keeps no `_uniqueIdx_*` map: the view
        // answers the uniqueness question, which is also what its write path
        // checks against. Looking in the index map would miss every record the
        // store holds.
        if let local {
            guard let id = try local.findId(
                fields: constraint.fields, values: values
            ) else { return nil }
            return find(id: id)
        }

        // Pair positional values with field names to reuse the
        // canonical key builder.
        var valueDict: [String: PrimitiveValue] = [:]
        for (f, v) in zip(constraint.fields, values) { valueDict[f] = v }
        guard let key = UniqueIndex.buildKey(
            fields: constraint.fields, values: valueDict
        ) else { return nil }

        // A stale entry — no record behind it, or one holding another
        // value — is a miss here too, and a readable row the index does
        // not name is still found (#3252, `readableOwner`).
        guard let id = existingRecordId(
            constraintName: name, key: key, orderedValues: values
        ) else { return nil }
        return find(id: id)
    }

    // MARK: - Delete

    /// Delete with a db3 write's `options.condition` and `options.confirm`. On
    /// a record-log (format-3) document the condition rides the delete and
    /// the room judges it; with `confirm` it returns once the room
    /// acknowledged the delete, throwing its refusal. With neither, and on any
    /// other document, it deletes as `delete(id:)` does.
    public func delete(id: String, options: Db3WriteOptions) async throws {
        guard let recordLog, options.condition != nil || options.confirm else {
            delete(id: id)
            return
        }
        let seq = try recordLog.delete(id: id, condition: options.condition.map { .object($0) })
        notifyListenersAfterWrite()
        if options.confirm, let seq { try await recordLog.binding.whenAcknowledged(seq) }
    }

    public func delete(id: String) {
        if let local {
            // The tombstone is a write like any other: it commits with a
            // pending op and then publishes, so the server learns of it.
            //
            // This verb cannot throw, so a refusal past the offline window has
            // no caller to reach: `quietly` reports it as
            // `DocumentWriteRefusedEvent` and logs one line (#3437,
            // behavior 2a). Every other error is swallowed as `try?` did.
            local.quietly(recordId: id) { try local.delete(id: id) }
            notifyListenersAfterWrite()
            return
        }
        withTx { [self] txn in
            // Clean up the unique indexes first so their entries drop
            // along with the record — otherwise a subsequent create
            // with the same unique value would see a stale lookup and
            // falsely report a violation.
            self.clearUniqueIndexesForRecord(id: id, tx: txn)

            let root = txn.transactionGetOrInsertMap(name: self.schema.name)
            _ = try? root.remove(tx: txn, key: id)
        }

        // Direct SQLite + observer cleanup on local delete. The
        // root-map observer will ALSO fire `.removedNested` on commit
        // and redundantly delete/cancel — both paths are idempotent.
        cancelRecordObserverUnlocked(id: id)
        queryEngine.deleteRecord(
            modelName: schema.name, id: id, scopedToDocId: docId,
            stringsetFields: stringsetFieldNames
        )
        // Deferred when inside an outer `transact` batch (#1116).
        notifyListenersAfterWrite()
    }

    // MARK: - Write + uniqueness enforcement

    /// Core write path shared by `create` and `update`. Opens a single
    /// transaction and, inside it:
    ///   1. Reads the record's existing state (for update).
    ///   2. Builds a merged "dataToSave" (old + new, minus id).
    ///   3. For each resolved unique constraint, checks that the key is
    ///      free (or already owned by this record).
    ///   4. Writes the new fields into the record Y.Map.
    ///   5. Releases any old unique-index entries whose keys changed.
    ///   6. Writes the new unique-index entries.
    ///
    /// Everything is in one yrs transaction so the uniqueness check
    /// cannot race a concurrent local write.
    @discardableResult
    private func applyWrite(
        id: String,
        values newValues: [String: PrimitiveValue],
        isUpdate: Bool,
        changedFields: Set<String>? = nil,
        upsertOn: String? = nil
    ) throws -> Int? {
        try refuseUniqueStringsetDeclaration()
        // A record-log document has no nested record maps to write into.
        // The same save, decided the same way, commits to the record store
        // instead.
        if let local {
            return try applyLocalWrite(
                local, id: id, values: newValues,
                isUpdate: isUpdate, changedFields: changedFields, upsertOn: upsertOn
            )
        }
        // Format 1: a model saved here is deprecated (records belong in a db3).
        try refuseVectorFieldsOffDb3()
        warnFormat1Save()
        try withThrowingTx { [self] txn in
            try self.applyWriteInternal(
                id: id,
                values: newValues,
                isUpdate: isUpdate,
                changedFields: changedFields,
                tx: txn
            )
            // After a successful write, mirror js-bao `BaseModel.save`:
            // ensure the doc carries this model's `_meta_*` (op-free when
            // it already matches; #2587).
            SchemaSync.syncModelMeta(doc: self.doc, schema: self.schema, transaction: txn)
        }
        return nil
    }

    /// Refuse a write for a schema that declares a unique constraint on a
    /// stringset field, BEFORE the transaction that would write the
    /// record and record the declaration into `_meta_<model>`.
    ///
    /// The public `PrimitiveSchema` initializer cannot throw (the read path
    /// builds schemas with it), so an author's programmatic schema is refused
    /// here, on the first save, with the sentence js-bao answers. Reads and
    /// queries are unaffected; a discovered schema never reaches a
    /// `DynamicModel`.
    private func refuseUniqueStringsetDeclaration() throws {
        if let message = uniqueStringsetRefusal {
            throw JsBaoError(code: .invalidArgument, message: message)
        }
    }

    /// Refuse a save of a model declaring a vector field to a document that
    /// is not a db3, before anything is written: a vector field
    /// belongs to a db3, and a format-1 document holds no vectors. js-bao's
    /// `VectorFieldFormatError`.
    private func refuseVectorFieldsOffDb3() throws {
        guard local == nil else { return }
        try refuseGeoFieldsOffDb3()
        let vectors = schema.fields.filter { $0.value.type == .vector }.keys.sorted()
        guard !vectors.isEmpty else { return }
        throw JsBaoError(
            code: .invalidArgument,
            message: "[\(schema.name)] Cannot save to document '\(docId)': the model declares the vector field "
                + "\(vectors.joined(separator: ", ")), and a vector field belongs to a db3. Save it to a db3 instead.",
            details: ["fields": .array(vectors.map { .string($0) })]
        )
    }

    /// Refuse a save of a model declaring a geo field to a document that is
    /// not a db3, before anything is written: a geo field belongs to a db3.
    /// js-bao's `GeoFieldFormatError`.
    private func refuseGeoFieldsOffDb3() throws {
        let geo = schema.fields.filter { $0.value.type == .geo }.keys.sorted()
        guard !geo.isEmpty else { return }
        throw JsBaoError(
            code: .invalidArgument,
            message: "[\(schema.name)] Cannot save to document '\(docId)': the model declares the geo field "
                + "\(geo.joined(separator: ", ")), and a geo field belongs to a db3. Save it to a db3 instead.",
            details: ["fields": .array(geo.map { .string($0) })]
        )
    }

    private func applyWriteInternal(
        id: String,
        values: [String: PrimitiveValue],
        isUpdate: Bool,
        changedFields: Set<String>? = nil,
        tx txn: YrsTransaction
    ) throws {
        try refuseVectorFieldsOffDb3()
        // Every write funnels through here — `create`, `update`, `save`,
        // both upsert forms — so this is where the primary key's presence
        // is enforced, once, for all of them. Mirrors js-bao's `save()`
        // guard (`if (!this.id) throw new Error("Cannot save item without
        // an id. Ensure id is set.")`, BaseModel.ts), which likewise runs
        // before `validateBeforeSave` and is falsy-based: `""` is not an
        // id. Swift's non-optional `String` covers the null half already,
        // so emptiness is all that's left to check (#2885).
        //
        // It runs before anything is read or materialized, so a rejected
        // write leaves no record and no root map behind.
        guard !id.isEmpty else {
            throw FieldValidationError.requiredFieldMissing(
                field: "id", modelName: self.schema.name
            )
        }

        let root = txn.transactionGetOrInsertMap(name: self.schema.name)

        // Read existing record (if any) WITHOUT creating it —
        // creating an empty nested map before validation would
        // leak a visible empty record when we later throw.
        let existing = root.getMap(tx: txn, key: id)
        let oldData: [String: PrimitiveValue] = existing.map {
            self.snapshotFromMap(rec: $0, tx: txn)
        } ?? [:]

        // Everything from here to the dirty check is about the RECORD, not
        // about the layout it is stored in — narrowing, auto-stamps,
        // defaults, validation, bounds — so a record-log document's write path
        // runs exactly the same code.
        guard let prepared = try preparedWrite(
            id: id, values: values, isUpdate: isUpdate,
            changedFields: changedFields, oldData: oldData
        ) else { return }
        let dataToSave = prepared.dataToSave
        let newValues = prepared.changes

        // Validation passed — now it's safe to materialize the nested
        // record map.
        let rec = existing ?? root.insertMap(tx: txn, key: id)

        // Pre-flight: enforce every resolved unique constraint.
        //
        // Only a readable owner collides (#3252): an index entry whose
        // record the document does not hold — or holds under another key —
        // is stale, and the write below rewrites it. A readable row the
        // index does not name still collides — the mirror fallback in
        // `readableOwner` finds it, so a stale entry cannot let a duplicate
        // in past a row `query` returns. A query and the constraint must
        // see the same rows, so before the violation is thrown the owner's
        // mirror row is written again: whatever put the mirror out of step
        // with the record store, the id the error carries is a row `query`
        // and `find` return.
        for constraint in self.schema.resolvedUniqueConstraints {
            guard let newKey = UniqueIndex.buildKey(
                fields: constraint.fields,
                values: dataToSave
            ) else { continue } // null-values → not enforced
            if let owner = self.readableOwner(
                   of: newKey, values: dataToSave, constraint: constraint,
                   rootMap: root, tx: txn, excluding: id
               ),
               owner != id {
                self.upsertSqliteRow(id: owner, rootMap: root, tx: txn)
                throw UniqueConstraintViolationError(
                    modelName: self.schema.name,
                    constraintName: constraint.name,
                    fields: constraint.fields,
                    attemptedRecordId: id,
                    existingRecordId: owner
                )
            }
        }

        // Apply id (only needed on create; idempotent on update).
        rec.insert(tx: txn, key: "id",
                   value: PrimitiveValue.jsonEncodeString(id))

        // Write the requested field changes. (If this is a create we
        // also need to write any defaulted fields from dataToSave that
        // weren't in newValues.)
        var toWrite = newValues
        if !isUpdate {
            for (k, v) in dataToSave where toWrite[k] == nil {
                toWrite[k] = v
            }
        }
        for (fieldName, value) in toWrite where fieldName != "id" {
            self.writeValue(rec, fieldName: fieldName, value: value, tx: txn)
        }

        // Reconcile unique-index entries:
        //   - for each constraint, delete the old key if it changed
        //   - set the new key → this.id
        for constraint in self.schema.resolvedUniqueConstraints {
            let indexMap = txn.transactionGetOrInsertMap(
                name: UniqueIndex.mapName(
                    modelName: self.schema.name,
                    constraintName: constraint.name
                )
            )
            let oldKey = UniqueIndex.buildKey(
                fields: constraint.fields,
                values: oldData
            )
            let newKey = UniqueIndex.buildKey(
                fields: constraint.fields,
                values: dataToSave
            )
            if let oldKey, oldKey != newKey {
                _ = try? indexMap.remove(tx: txn, key: oldKey)
            }
            if let newKey {
                indexMap.insert(
                    tx: txn,
                    key: newKey,
                    value: PrimitiveValue.jsonEncodeString(id)
                )
            }
        }

        // --- SQLite mirror: direct incremental write --------------
        // Keeps the mirror synchronously consistent with the Y.Map
        // after every local write. The root-map observer will ALSO
        // fire asynchronously (same commit → queued re-upsert), but
        // that's idempotent. This direct call is what makes queries
        // immediately after a write see the new state without waiting
        // for the observer queue to drain.
        //
        // For new records we also install the per-record observer
        // here so future field changes reach SQLite via the observer
        // pipeline too.
        if !isUpdate {
            self.installRecordObserverUnlocked(id: id, rootMap: root, tx: txn)
        }
        self.upsertSqliteRow(id: id, rootMap: root, tx: txn)
        // applyWriteInternal always runs inside the write transaction —
        // the notification is queued and delivered by the transaction
        // wrapper after the yrs commit (#1116).
        self.notifyListenersAfterWrite()
    }

    /// What a write resolves to, before anything is stored.
    struct PreparedWrite {
        /// The record's whole post-write state: what was persisted, plus the
        /// caller's changes, plus stamps and defaults.
        let dataToSave: [String: PrimitiveValue]
        /// Just the fields this write actually writes.
        let changes: [String: PrimitiveValue]
        /// The fields this update clears: held before, absent from `dataToSave`.
        var cleared: Set<String> = []
    }

    /// Narrow, stamp, default, validate — everything a write decides about a
    /// RECORD, with no reference to how the record is stored.
    ///
    /// Shared by the nested-map path and a record-log document's store path
    ///: the two layouts differ in where a record lives, not in what a
    /// save means, and a second copy of this would be a second answer to
    /// "does this save pass validation".
    ///
    /// - Parameter keepUnchanged: keep the fields the caller assigned even
    ///   when they equal what is persisted, and skip the dirty check: a
    ///   guarded db3 save is the room's to judge, so it travels unchanged
    ///   (js-bao sends the fields a guarded save touched the same way).
    /// - Parameter cleared: on an update, the fields the caller set to nil
    ///   (a generated model's `primitiveValues()` leaves them out): they leave
    ///   the record's state before it is stamped, validated and dirty-checked,
    ///   so a clear-only save is a change and a cleared required field is
    ///   refused. Only a record-log document's save passes any.
    /// - Parameter unwritten: on an update, the defaulted fields the stored
    ///   record does not hold, which a read fills with their default (js-bao's
    ///   getter on a record-log document): a required one of them the save
    ///   leaves alone is present, as js-bao's validator reads it, and one the
    ///   save clears is written `null`, so the next read is `nil`.
    /// - Returns: `nil` when the dirty check finds nothing to do.
    private func preparedWrite(
        id: String,
        values: [String: PrimitiveValue],
        isUpdate: Bool,
        changedFields: Set<String>?,
        oldData: [String: PrimitiveValue],
        keepUnchanged: Bool = false,
        cleared: Set<String> = [],
        unwritten: Set<String> = []
    ) throws -> PreparedWrite? {
        var newValues = values
        // Stage 1 of js-bao's two-stage narrowing — `_localChanges` (#2459).
        // Keep only the fields the caller actually assigned. `nil` means the
        // caller supplied no tracking information, so every supplied value
        // counts as a change (the untyped `DynamicModel` contract).
        //
        // Stage 2 below is NOT gated on `changedFields` — it runs on every
        // update, so `nil` is "no narrowing by assignment", not "write
        // everything unconditionally".
        //
        // UPDATE path only: an insert must write every field it was handed —
        // that's what makes "read a record from doc A, save it into doc B"
        // carry the whole record even though nothing was assigned.
        //
        // Why this matters: writing a Y.Map key is a real op with a fresh
        // clock even when the value is identical, so it wins last-writer-wins
        // against another device's concurrent edit to that key. A save built
        // from a stale read would therefore silently revert fields the caller
        // never touched. Everything downstream — the merged `dataToSave`
        // view, validation, the dirty check, unique-index reconciliation, and
        // the write itself — sees the narrowed set, so the record's post-write
        // state is `persisted + real changes`.
        if isUpdate, let changedFields {
            newValues = newValues.filter { changedFields.contains($0.key) }
        }

        // Apply schema-declared auto-timestamps BEFORE validation so a
        // `required: true` + `auto_stamp = "create"` field doesn't trip
        // the required check. Mirrors js-bao `BaseModel.save` (the
        // pre-transact stamp block) + the schemaless `applyAutoStamps`:
        //
        //   - `create`: stamp only on insert (`!isUpdate`) AND only when
        //     the caller didn't supply a non-nil value AND no value is
        //     already persisted. (`isUpdate` here is the in-transaction
        //     insert-vs-update decision `save()` already computed.)
        //   - `update` / `both`: stamp on every write unless the caller
        //     supplied an explicit non-nil value on this save.
        //
        // The stamp is `Date.now()` — epoch milliseconds as a number,
        // matching js-bao's `Date.now()` value (a JS number). We fold it
        // into `newValues` so the rest of the path (merge, dirty-check,
        // unique-index reconciliation, write) treats it like any caller
        // field. "Explicit" = the field is present in the caller's
        // `values`. (Swift's typed `primitiveValues()` omits nil fields
        // entirely, so an absent key is the analogue of js-bao's
        // null/undefined — there is no in-dict null sentinel.) A
        // persisted-from-a-previous-save value is NOT treated as explicit,
        // so `update` keeps firing on every save.
        let nowMillis = (Date().timeIntervalSince1970 * 1000).rounded()
        // The fields this save stamps, kept before stage 2 drops a stamp equal
        // to the stored value: a stamped field is written, never cleared.
        var stamped: Set<String> = []
        for (fname, desc) in self.schema.fields {
            guard let stamp = desc.autoStamp else { continue }
            // Explicit-wins: caller set this field on this save.
            if newValues[fname] != nil { continue }
            switch stamp {
            case .create:
                if isUpdate { continue }
                // Don't overwrite an already-persisted value.
                if oldData[fname] != nil { continue }
            case .update, .both:
                break  // always fire (caller didn't set it, per check above)
            }
            newValues[fname] = .number(nowMillis)
            stamped.insert(fname)
        }

        // Stage 2 of the narrowing — js-bao's `_diffWithYjsData` (#2459):
        // drop any change whose value already equals what's persisted. Runs
        // AFTER the stamp block so an explicitly-supplied auto_stamp value
        // still counts as explicit (js-bao stamps off `_localChanges`, then
        // diffs), and on the UPDATE path only for the same reason as stage 1.
        if isUpdate, !keepUnchanged {
            newValues = newValues.filter { oldData[$0.key] != $0.value }
        }

        // Merge caller values on top of existing, and fill in
        // schema defaults for anything still missing (only
        // meaningful on create; a no-op on update since existing
        // fields will already cover the dict).
        var dataToSave = oldData
        // A field the caller cleared leaves the state, unless this save writes
        // it again (an `update` stamp, even one equal to the stored value).
        let clearedFields: Set<String> = isUpdate
            ? cleared.filter {
                newValues[$0] == nil && !stamped.contains($0) && (oldData[$0] != nil || unwritten.contains($0))
            }
            : []
        for field in clearedFields { dataToSave.removeValue(forKey: field) }
        for (k, v) in newValues { dataToSave[k] = v }
        if !isUpdate {
            for (fname, desc) in self.schema.fields where dataToSave[fname] == nil {
                if let def = desc.default, let v = self.materializeDefault(def) {
                    dataToSave[fname] = v
                }
            }
        }

        // Declarative required-field validation — runs on EVERY save
        // (insert and update), matching js-bao's `validateBeforeSave`
        // (BaseModel.ts line 2159). The merged-state view above
        // (oldData + newValues) is what we check: an update that
        // leaves a required field untouched passes because the old
        // value is still in dataToSave; an update that explicitly
        // clears it would fail.
        //
        // Presence check only — matches js-bao's `null || undefined`
        // guard (BaseModel.ts line 844). Empty strings are
        // considered present and pass.
        //
        // `id` is the one field read off the write itself rather than out of
        // the merged data (#2885). The primary key never travels in `values`
        // — the generated `primitiveValues()` omits it and every write path
        // resolves it into the separate `id:` argument (caller-supplied, or
        // auto-assigned from the id field's generator) before getting here.
        // So on an insert `dataToSave["id"]` is empty for a value the runtime
        // has already guaranteed, and `required = true` on `id` — a shape the
        // codegen accepts, and `auto_assign` gives no `default` for the
        // materialization loop above to fill — used to fail every insert.
        // js-bao's `validateBeforeSave` reads the same field the same way
        // (`fieldKey === "id" ? this.id : this.getValue(fieldKey)`, #613), so
        // one `models.toml` now behaves identically from both clients. It is
        // a different *source* for the value, not an exemption: an id that
        // isn't there still fails — the guard at the top of this method has
        // already rejected it, exactly as js-bao's `save()` does before its
        // validator runs.
        for (fname, desc) in self.schema.fields where desc.required {
            let readsDefault = unwritten.contains(fname) && newValues[fname] == nil && !(changedFields?.contains(fname) ?? false)
            let present = fname == "id" ? !id.isEmpty : dataToSave[fname] != nil || readsDefault
            guard present else {
                throw FieldValidationError.requiredFieldMissing(
                    field: fname, modelName: self.schema.name
                )
            }
        }

        // Stringset bounds — mirrors js-bao browser.js:3016-3030.
        // Check BEFORE materializing the nested record map so a
        // failed bounds check doesn't leak a visible partial record
        // (same no-partial-write contract as required-field validation).
        for (fname, desc) in self.schema.fields where desc.type == .stringset {
            guard case let .stringset(members) = dataToSave[fname] else { continue }
            if let limit = desc.maxCount, members.count > limit {
                throw FieldValidationError.stringsetMaxCountExceeded(
                    field: fname, modelName: self.schema.name,
                    limit: limit, got: members.count
                )
            }
            if let limit = desc.maxLength {
                for member in members where member.count > limit {
                    throw FieldValidationError.stringsetMemberTooLong(
                        field: fname, modelName: self.schema.name,
                        limit: limit, member: member
                    )
                }
            }
        }

        // A finite number the yrs FFI cannot be made to store exactly
        // (#3456). The FFI parses every scalar write as JSON, and its float
        // branch is not correctly rounded, so above `2^64` there are doubles
        // no literal reaches — see `PrimitiveValue.exactFloatLiteral`. Saving
        // a neighbor instead would silently change a value the caller's own
        // type system accepted AND leave the unique-index key, which is built
        // from the caller's value, describing something the record does not
        // hold. So the write is refused, by the error the issue's Expected
        // behavior asks for: a Swift error naming the field, not a process
        // abort and not a silent edit.
        //
        // Runs with the other pre-write validation, before the record map is
        // materialized, so a refused save leaves no partial record. Checked
        // on exactly the values this save will write — every resolved field
        // on an insert, the narrowed changes on an update — so an update of
        // one field is never rejected for another field's stored value.
        for (fname, value) in (isUpdate ? newValues : dataToSave) {
            guard case let .number(n) = value, n.isFinite else { continue }
            guard PrimitiveValue.encodeNumberForYrs(n) == nil else { continue }
            throw JsBaoError(
                code: .invalidArgument,
                message: "Field `\(fname)` on model `\(self.schema.name)`: "
                    + "\(PrimitiveValue.encodeNumber(n) ?? "\(n)") cannot be stored "
                    + "exactly — the CRDT's JSON number parser has no literal for "
                    + "this Double. Round the value, or declare the field as "
                    + "`string` to keep every digit."
            )
        }

        // Dirty-check short-circuit — mirrors js-bao `BaseModel.save`,
        // which skips the write entirely when the diff finds no changes
        // ("No changes detected for ${id}, skipping save"). Only applies
        // to the update path: a brand-new record is always written (an
        // insert is, by definition, a change — matching js-bao, whose
        // diff treats every field of a new record as "added"). For an
        // existing record we compare the fully-merged target state
        // (`dataToSave` = old + caller + stamps) against what's already
        // persisted (`oldData`); if they're identical, nothing changed.
        //
        // Composition with auto_stamp: an `update`/`both` stamp was
        // already folded into `dataToSave` above, so it makes the record
        // dirty and the write proceeds — exactly as js-bao, where the
        // pre-transact stamp lands in `_localChanges` before the diff. A
        // pure no-op update of an `auto_stamp = "create"`-only model
        // stays clean (create doesn't fire on update) and is skipped.
        // A clear of a field the record does not hold leaves `dataToSave`
        // equal to `oldData`, yet writes `null` over the default a read fills.
        if isUpdate, dataToSave == oldData, clearedFields.isEmpty, !(keepUnchanged && !newValues.isEmpty) {
            return nil
        }


        return PreparedWrite(dataToSave: dataToSave, changes: newValues, cleared: clearedFields)
    }


    // MARK: - Documents with a local record store

    /// The same save, against a record-log document's record store.
    ///
    /// Everything about the RECORD — narrowing, stamps, defaults, required
    /// fields, stringset bounds, the dirty check — is decided by
    /// `preparedWrite`, exactly as the nested-map path decides it. What
    /// differs is where the result goes: one serialized operation that commits
    /// the view's row and the pending entry together.
    ///
    /// The WHOLE of it runs under the document's operation lock, not just the
    /// commit: reading the record's prior state, resolving the write, and
    /// checking uniqueness against the view are all decisions about a view
    /// another write can move. Serializing only the commit would let two
    /// concurrent creates each find the same unique value free and then commit
    /// one after the other — and the derived query tables carry ordinary
    /// indexes, so nothing downstream would reject the second. The nested-map
    /// path gets the same property from its single yrs transaction.
    ///
    /// - Parameter isUpdate: `nil` for `save`, which has no answer of its own:
    ///   the insert-vs-update decision is read from the view INSIDE the
    ///   operation, so it cannot race a concurrent local write.
    private func applyLocalWrite(
        _ delegate: any LocalRecordDelegate,
        id: String,
        values: [String: PrimitiveValue],
        isUpdate requestedIsUpdate: Bool?,
        changedFields: Set<String>?,
        upsertOn: String? = nil,
        guards: RecordLogWriteGuards? = nil
    ) throws -> Int? {
        guard !id.isEmpty else {
            throw FieldValidationError.requiredFieldMissing(
                field: "id", modelName: schema.name
            )
        }
        // Whatever has already arrived is settled BEFORE the lock is taken, so
        // a read inside the operation answers from the current view rather
        // than one an arrived change has already moved past.
        delegate.settle()
        let wrote = try delegate.withOperation { () throws -> (Bool, Int?) in
            let isUpdate = try requestedIsUpdate ?? delegate.exists(id: id)
            let oldData = try localCurrentValues(delegate, id: id)
            // A defaulted field the record does not hold reads as its default
            // (a stored `null` is held): a required one is present, and one
            // the caller clears is written `null`. A string set the generated
            // model fills on read (`defaultOnRead`) counts too, though its
            // descriptor declares no default (CSO-5896-019).
            var unwritten: Set<String> = []
            if isUpdate {
                for (name, field) in schema.fields where name != "id" && (field.default != nil || field.defaultOnRead) {
                    if try delegate.holds(id: id, field: name) == false { unwritten.insert(name) }
                }
            }
            // A schema not written by swift-bao-codegen does not say which
            // unheld set a read fills (a set's default is the model's, not
            // the schema's: a create writes none). A set the caller set to nil that the
            // record does not hold is therefore treated as one a read fills:
            // the clear is written `null`, so the next read is `nil` and not
            // the default again. A set without a default reads the same either
            // way. Only a set the caller assigned is looked at, so a required
            // set the save leaves alone is still validated as before.
            if isUpdate, let changedFields {
                for name in changedFields where values[name] == nil && oldData[name] == nil
                    && schema.fields[name]?.type == .stringset && !unwritten.contains(name) {
                    if try delegate.holds(id: id, field: name) == false { unwritten.insert(name) }
                }
            }
            // On a db3, a field the caller assigned and gave no value was set
            // to nil: the save clears it, as js-bao writes a touched field with
            // no value as null. A field is cleared when the record holds it or
            // a read fills it with its default; otherwise it already reads nil.
            var cleared: Set<String> = []
            if isUpdate, delegate is RecordLogModelDelegate, let changedFields {
                cleared = changedFields.filter {
                    $0 != "id" && values[$0] == nil && schema.fields[$0] != nil
                        && (oldData[$0] != nil || unwritten.contains($0))
                }
            }
            guard let prepared = try preparedWrite(
                id: id, values: values, isUpdate: isUpdate,
                changedFields: changedFields, oldData: oldData,
                keepUnchanged: guards?.condition != nil,
                cleared: cleared,
                unwritten: unwritten
            ) else { return (false, nil) }

            // Uniqueness against the VIEW, which is the whole document — not
            // against a `_uniqueIdx_*` map, which a record-log document does not
            // have. A constraint whose
            // fields are not all present is not enforced, matching js-bao's null
            // semantics and the nested-map path's `buildKey` returning nil.
            for constraint in schema.resolvedUniqueConstraints {
                // One the room keeps out of force (format 3) is not held here either.
                guard delegate.constraintInForce(constraint.name) else { continue }
                let values = constraint.fields.compactMap { prepared.dataToSave[$0] }
                guard values.count == constraint.fields.count else { continue }
                guard let owner = try delegate.findId(
                    fields: constraint.fields, values: values
                ), owner != id else { continue }
                throw UniqueConstraintViolationError(
                    modelName: schema.name,
                    constraintName: constraint.name,
                    fields: constraint.fields,
                    attemptedRecordId: id,
                    existingRecordId: owner
                )
            }

            // A create writes every field it resolved, defaults included; an
            // update writes only what changed. Same split as the nested-map path.
            var toWrite = prepared.changes
            if !isUpdate {
                for (name, value) in prepared.dataToSave where toWrite[name] == nil {
                    toWrite[name] = value
                }
            }
            let seq: Int?
            if let recordLog = delegate as? RecordLogModelDelegate, guards != nil || !prepared.cleared.isEmpty {
                seq = try recordLog.write(
                    id: id, values: toWrite, isUpdate: isUpdate, upsertOn: upsertOn,
                    guards: guards ?? RecordLogWriteGuards(), cleared: prepared.cleared
                )
            } else {
                seq = try delegate.write(id: id, values: toWrite, isUpdate: isUpdate, upsertOn: upsertOn)
            }

            // The model's declaration, published the way the document's format
            // publishes it. A record-log (format-3) document declares its models
            // in `record.declare` and its `YDocument` is never written, so its
            // delegate's publication is a no-op. After the write, so a failed
            // commit publishes nothing at all.
            delegate.publishDeclaration(doc: self.doc, schema: self.schema)
            return (true, seq)
        }
        guard wrote.0 else { return nil }
        // Outside the operation: a listener is application code, and running it
        // under the document's lock would let it deadlock against its own reads.
        notifyListenersAfterWrite()
        return wrote.1
    }

    /// A record's persisted state, read out of the view with the same
    /// decoding `snapshotFromMap` uses on a nested map.
    private func localCurrentValues(
        _ delegate: any LocalRecordDelegate, id: String
    ) throws -> [String: PrimitiveValue] {
        guard try delegate.exists(id: id) else { return [:] }
        var out: [String: PrimitiveValue] = [:]
        for (fieldName, desc) in schema.fields {
            if desc.type == .stringset {
                let members = try delegate.members(id: id, field: fieldName)
                if !members.isEmpty { out[fieldName] = .stringset(Set(members)) }
            } else if let raw = try delegate.readRaw(id: id, field: fieldName),
                      let value = PrimitiveValue.decode(yrsString: raw, as: desc.type) {
                out[fieldName] = value
            }
        }
        return out
    }

    /// Snapshot a record's fields WITHOUT opening a new transaction.
    /// Used during `applyWrite` to read the pre-write state for the
    /// unique-index cleanup.
    private func snapshotFromMap(rec: YrsMap, tx: YrsTransaction) -> [String: PrimitiveValue] {
        var out: [String: PrimitiveValue] = [:]
        for (fieldName, desc) in schema.fields {
            if desc.type == .stringset {
                guard let nested = rec.getMap(tx: tx, key: fieldName) else { continue }
                let collector = KeyCollector()
                nested.keys(tx: tx, delegate: collector)
                out[fieldName] = .stringset(Set(collector.keys))
            } else if let raw = try? rec.get(tx: tx, key: fieldName),
                      let v = PrimitiveValue.decode(yrsString: raw, as: desc.type) {
                out[fieldName] = v
            }
        }
        return out
    }

    /// Iterate every `_uniqueIdx_*` map for this model's resolved
    /// constraints and drop any entries whose value matches the given
    /// record id. Called on delete.
    private func clearUniqueIndexesForRecord(id: String, tx: YrsTransaction) {
        for constraint in schema.resolvedUniqueConstraints {
            let indexMap = tx.transactionGetOrInsertMap(
                name: UniqueIndex.mapName(
                    modelName: schema.name,
                    constraintName: constraint.name
                )
            )
            let collector = KeyCollector()
            indexMap.keys(tx: tx, delegate: collector)
            for key in collector.keys {
                if let raw = try? indexMap.get(tx: tx, key: key),
                   PrimitiveValue.decodeJsonString(raw) == id {
                    _ = try? indexMap.remove(tx: tx, key: key)
                }
            }
        }
    }

    // MARK: - Record-backed accessors (used from PrimitiveRecord subscript)

    internal func readField(recordId: String, field: String) -> PrimitiveValue? {
        // Stringsets live in a nested Y.Map, not as a scalar; the raw
        // `rec.get(field)` call errors for non-Any values, so we route
        // stringsets through their own nested-map read path first.
        if schema.fields[field]?.type == .stringset {
            return readStringSet(recordId: recordId, field: field)
        }
        guard let raw = readRaw(recordId: recordId, field: field) else {
            // Schema says stringset-less, but the value might still be a
            // nested Y.Map (e.g. schema drift). Try the nested path as a
            // fallback so readers of drifted docs degrade gracefully.
            if schema.fields[field] == nil,
               let v = readStringSet(recordId: recordId, field: field) {
                return v
            }
            return nil
        }
        // If the schema knows the type, decode using it.
        if let type = schema.fields[field]?.type {
            // On a format-3 document a value that misfits its declared type
            // reads as missing, as its query-table projection does (#4624):
            // a number in a boolean field is a boolean on format 1 only (#2825).
            if local != nil, type == .boolean, raw != "true", raw != "false" { return nil }
            return PrimitiveValue.decode(yrsString: raw, as: type)
        }
        // Otherwise, best-effort inference.
        return inferValue(fromRaw: raw)
    }

    /// Read a stringset field by iterating its nested Y.Map. Returns nil
    /// if the field doesn't exist OR isn't a Y.Map.
    private func readStringSet(recordId: String, field: String) -> PrimitiveValue? {
        if let local {
            guard let members = try? local.members(id: recordId, field: field),
                  !members.isEmpty
            else { return nil }
            return .stringset(Set(members))
        }
        return withTx { [self] txn in
            guard let root = txn.transactionGetMap(name: self.schema.name),
                  let rec  = root.getMap(tx: txn, key: recordId),
                  let nested = rec.getMap(tx: txn, key: field) else { return nil }
            let collector = KeyCollector()
            nested.keys(tx: txn, delegate: collector)
            return .stringset(Set(collector.keys))
        }
    }

    internal func readRaw(recordId: String, field: String) -> String? {
        if let local { return try? local.readRaw(id: recordId, field: field) }
        return withTx { [self] txn in
            guard let root = txn.transactionGetMap(name: self.schema.name),
                  let rec  = root.getMap(tx: txn, key: recordId) else { return nil }
            return try? rec.get(tx: txn, key: field)
        }
    }

    internal func writeField(recordId: String, field: String, value: PrimitiveValue) {
        if let local {
            local.quietly(recordId: recordId) {
                try applyWrite(id: recordId, values: [field: value], isUpdate: true)
            }
            return
        }
        withTx { [self] txn in
            guard let root = txn.transactionGetMap(name: self.schema.name) else { return }
            let rec = root.getOrInsertMap(tx: txn, key: recordId)
            self.writeValue(rec, fieldName: field, value: value, tx: txn)
        }
    }

    /// Assign one field from a `PrimitiveRecord` subscript, which cannot throw.
    ///
    /// Routed through the throwing `update` so unique constraints are
    /// enforced, exactly as the subscript did before — a violation leaves the
    /// record untouched and callers that need the error use
    /// `DynamicModel.update(id:values:)` directly. On a record-log document a
    /// refusal past the offline window reaches the app as
    /// `DocumentWriteRefusedEvent` rather than vanishing (behavior 2a);
    /// an ordinary document's path is unchanged.
    internal func assignFieldFromRecord(
        recordId: String, field: String, value: PrimitiveValue
    ) {
        guard let local else {
            try? update(id: recordId, values: [field: value])
            return
        }
        local.quietly(recordId: recordId) {
            try update(id: recordId, values: [field: value])
        }
    }

    internal func clearField(recordId: String, field: String) {
        if let local {
            // An explicit unset, through the write path: the pending entry
            // records it, so the server and every peer learn the field was
            // cleared. Non-throwing, so a refusal reaches the app as an event.
            local.quietly(recordId: recordId) {
                try local.clearField(id: recordId, field: field)
            }
            notifyListenersAfterWrite()
            return
        }
        withTx { [self] txn in
            guard let root = txn.transactionGetMap(name: self.schema.name),
                  let rec  = root.getMap(tx: txn, key: recordId) else { return }
            _ = try? rec.remove(tx: txn, key: field)
        }
    }

    /// Whether the stored record holds `field`, a stored `null` included, on
    /// a document that can tell: a record-log (format-3) one, where clearing a
    /// field stores `null`. `nil` on a Y.Map document, where clearing a field
    /// removes its key, so a missing key may be a cleared field.
    internal func holds(recordId: String, field: String) -> Bool? {
        guard let local else { return nil }
        return (try? local.holds(id: recordId, field: field)) ?? nil
    }

    /// Whether the db3's held revision clears `field`; `false` on a Y.Map
    /// document, where a record lacking a field merely lacks it.
    internal func isCleared(recordId: String, field: String) -> Bool {
        local?.clears(field: field) ?? false
    }

    /// The stored value of `field` when it is of the kind `type` takes,
    /// judged on its stored spelling (`PrimitiveRecord.fitting`); `nil` when
    /// missing, `null` or of another kind. A Y.Map document's `0` and `1` are
    /// booleans.
    internal func fittingValue(recordId: String, field: String, type: PrimitiveFieldType) -> PrimitiveValue? {
        guard let raw = readRaw(recordId: recordId, field: field), let value = JSONValue(jsonText: raw) else { return nil }
        return PrimitiveRecord.fitting(value, as: type, numericBooleans: local == nil)
    }

    internal func fieldNames(recordId: String) -> Set<String> {
        if let local { return (try? local.fieldNames(id: recordId)) ?? [] }
        return withTx { [self] txn in
            guard let root = txn.transactionGetMap(name: self.schema.name),
                  let rec  = root.getMap(tx: txn, key: recordId) else { return [] }
            let collector = KeyCollector()
            rec.keys(tx: txn, delegate: collector)
            return Set(collector.keys)
        }
    }

    internal func snapshot(recordId: String) -> [String: PrimitiveValue] {
        var out: [String: PrimitiveValue] = [:]
        for (fieldName, _) in schema.fields {
            // Route through `readField` so the stringset nested-map path
            // and the scalar decode path are both covered.
            if let v = readField(recordId: recordId, field: fieldName) {
                out[fieldName] = v
            }
        }
        return out
    }

    // MARK: - Internals

    private func writeValue(
        _ rec: YrsMap,
        fieldName: String,
        value: PrimitiveValue,
        tx: YrsTransaction
    ) {
        if case let .stringset(items) = value {
            // Per-member layout: each member is a key in the nested
            // Y.Map with value `true`. Mirrors js-bao's wire format
            // (browser.ts `setStringSet`).
            //
            // Full-set assignment is a DIFF against the locally-known
            // members, not a wholesale map replacement — mirrors
            // js-bao's `applyStringSetChangeToYMap` (BaseModel.ts),
            // which only `target.set(member, true)`s additions and
            // `target.delete(member)`s removals on the *existing*
            // nested Y.Map. Keeping the same Y.Map instance alive is
            // what preserves CRDT union semantics: a concurrent
            // offline add from another client targets this map, so it
            // survives a full-set assignment that doesn't know about
            // it. Replacing the map (the previous behavior) orphaned
            // those concurrent inserts and they were lost on merge
            // (#1114).
            if let nested = rec.getMap(tx: tx, key: fieldName) {
                let collector = KeyCollector()
                nested.keys(tx: tx, delegate: collector)
                let existing = Set(collector.keys)
                for member in items.subtracting(existing) {
                    nested.insert(tx: tx, key: member, value: "true")
                }
                for member in existing.subtracting(items) {
                    _ = try? nested.remove(tx: tx, key: member)
                }
            } else {
                // No nested map yet (fresh field, or a legacy scalar
                // value that getMap can't see) — clear any scalar and
                // materialize the map with the full member set.
                _ = try? rec.remove(tx: tx, key: fieldName)
                let nested = rec.insertMap(tx: tx, key: fieldName)
                for item in items {
                    nested.insert(tx: tx, key: item, value: "true")
                }
            }
            return
        }
        if let encoded = value.encodedForYrs() {
            rec.insert(tx: tx, key: fieldName, value: encoded)
        }
    }

    private func materializeDefault(_ def: DefaultValue) -> PrimitiveValue? {
        switch def {
        case let .scalar(v):
            return v
        case let .function(name):
            return PrimitiveSchemaRegistry.shared.resolve(name)?()
        }
    }

    /// Schema-less inference for an unknown field's raw value. Mirrors
    /// `SchemaDiscovery.inferTypeFromValue` but decodes into a
    /// `PrimitiveValue` directly.
    private func inferValue(fromRaw raw: String) -> PrimitiveValue? {
        if raw == "true"  { return .boolean(true)  }
        if raw == "false" { return .boolean(false) }
        if let n = Double(raw) { return .number(n) }
        if let s = PrimitiveValue.decodeJsonString(raw) { return .string(s) }
        return nil
    }

    // MARK: - Per-record observer installation + SQLite row helpers

    /// Install (or re-install) a per-record observer on the nested
    /// Y.Map for `id`. Caller holds neither observerLock nor any yrs
    /// lock. Safe to call with a held tx.
    internal func installRecordObserverUnlocked(
        id: String,
        rootMap: YrsMap,
        tx: YrsTransaction
    ) {
        guard let rec = rootMap.getMap(tx: tx, key: id) else { return }
        observerLock.lock()
        // Replacing the entry drops the old subscription → auto-cancel
        // via Rust's Drop. No explicit cancel on the raw FFI handle.
        recordSubscriptions[id] = rec.observe(
            delegate: RecordObserver(model: self, recordId: id)
        )
        observerLock.unlock()
    }

    internal func cancelRecordObserverUnlocked(id: String) {
        // Removing from the dictionary drops the last strong ref, triggering
        // Rust Drop → yrs unobserve. Like deinit, that unobserve must be
        // serialized against transactions on the shared doc (#1126 class).
        // Some callers already hold the FFI lock (observer callbacks fire
        // during commit); others don't (e.g. the local-delete path after its
        // `withTx` closes). The lock is recursive, so taking it here is safe
        // either way. Ordering is always FFI lock → observerLock, matching
        // the install path (transaction held, then observerLock).
        doc.withExclusiveAccess {
            observerLock.lock()
            recordSubscriptions.removeValue(forKey: id)
            observerLock.unlock()
        }
    }

    /// Build the SQLite row for a record and upsert it. Uses a held
    /// transaction to read the nested Y.Map (including stringset
    /// nested maps). Does NOT open a new transaction — callers must
    /// provide one.
    internal func upsertSqliteRow(
        id: String,
        rootMap: YrsMap,
        tx: YrsTransaction
    ) {
        guard let rec = rootMap.getMap(tx: tx, key: id) else {
            // Record gone — treat as delete.
            queryEngine.deleteRecord(
                modelName: schema.name, id: id, scopedToDocId: docId,
                stringsetFields: stringsetFieldNames
            )
            return
        }
        // Main-row dict (scalars only). `_meta_doc_id` makes the row
        // addressable under the shared-engine compound PK.
        var row: [String: JSONValue] = ["id": .string(id), "_meta_doc_id": .string(docId)]
        // Stringsets routed separately into junction tables.
        var stringsets: [String: [String]] = [:]
        let snap = snapshotFromMap(rec: rec, tx: tx)
        for (name, _) in schema.fields where name != "id" {
            guard let v = snap[name] else { continue }
            if case let .stringset(set) = v {
                stringsets[name] = Array(set)
            } else if let sql = sqliteRepresentation(of: v) {
                row[name] = sql
            }
        }
        // A stored value the decode above converts (a number in a boolean
        // field) or drops (a number in a date field) is listed as stored, so
        // a model built from the row judges the stored kind as it does for
        // the record (#6304). The row's columns, and so every filter and
        // sort, are unchanged.
        if let stored = PrimitiveRecord.storedKinds(of: schema.fields, raw: { try? rec.get(tx: tx, key: $0) }) {
            row[PrimitiveRecord.storedKindsKey] = BaoModelQueryEngine.storedKindsColumn(stored)
        }
        queryEngine.upsertRecord(
            modelName: schema.name,
            record: row,
            stringsets: stringsets
        )
    }

    /// Block until the observer-drain queue is empty. Queries call
    /// this before reading so remote-driven async upserts finish
    /// before the SELECT runs. Idempotent; cheap when queue is idle.
    ///
    /// Re-entrancy-safe: when called from this model's own drain
    /// queue (a subscriber callback delivered there that re-enters
    /// `query()`, for example), the `sync` would self-deadlock — and
    /// it's also unnecessary, because the mirror already reflects
    /// every change applied before the current task. We detect that
    /// case via the queue-specific marker and return immediately.
    internal func awaitObserverDrain() {
        if DispatchQueue.getSpecific(key: drainQueueKey) == true { return }
        observerDrainQueue.sync {}
    }

    // MARK: - Delegate used for raw key iteration

    internal final class KeyCollector: YrsMapIteratorDelegate {
        var keys: [String] = []
        func call(value: String) { keys.append(value) }
    }
}

// MARK: - Observer delegates

/// Fires on the model's root Y.Map. Values there are nested Y.Maps
/// (one per record), so we only expect `.insertedNested` /
/// `.updatedNested` / `.removedNested` events.
///
/// - `.insertedNested` / `.updatedNested`: dispatch async. The
///   callback can't open a transaction directly (yrs RwLock held
///   during observer fire), so we hop to a serial queue to install
///   the per-record observer and seed the SQLite row.
///
/// - `.removedNested`: synchronously cancel the per-record observer
///   and delete the SQLite row — neither operation needs a tx.
private final class RootMapObserver: YrsMapObservationDelegate {
    weak var model: DynamicModel?
    init(model: DynamicModel) { self.model = model }
    func call(value: [YrsMapChange]) {
        guard let model else { return }
        for event in value {
            switch event.change {
            case .insertedNested, .updatedNested:
                let key = event.key
                model.observerDrainQueue.async { [weak model] in
                    guard let model else { return }
                    model.doc.transactSync { txn in
                        guard let root = txn.transactionGetMap(name: model.modelName)
                                as YrsMap? else { return }
                        model.installRecordObserverUnlocked(
                            id: key, rootMap: root, tx: txn
                        )
                        model.upsertSqliteRow(id: key, rootMap: root, tx: txn)
                    }
                    model.notifyListeners()
                }
            case .removedNested:
                model.cancelRecordObserverUnlocked(id: event.key)
                model.queryEngineInternal.deleteRecord(
                    modelName: model.modelName,
                    id: event.key,
                    scopedToDocId: model.docId,
                    stringsetFields: model.stringsetFieldNames
                )
                // Notify from the drain queue, not from inside yrs's
                // commit hook (where this observer fires with the doc
                // lock held) — a listener that re-enters the model
                // would deadlock against the in-flight commit (#1116).
                model.observerDrainQueue.async { [weak model] in
                    model?.notifyListeners()
                }
            default:
                // Scalar events on the root map are not a normal
                // layout for this schema — ignore.
                break
            }
        }
    }
}

/// Fires on a single record's nested Y.Map. Any field change —
/// scalar or nested (stringset) — dispatches a re-read + upsert.
///
/// We always re-read the full record rather than patching the single
/// column because (a) writing one column still needs INSERT OR
/// REPLACE on the full row (SQLite primary-key semantics), and
/// (b) stringset field changes don't carry the new value in the
/// event, so a re-read is required anyway.
private final class RecordObserver: YrsMapObservationDelegate {
    weak var model: DynamicModel?
    let recordId: String
    init(model: DynamicModel, recordId: String) {
        self.model = model
        self.recordId = recordId
    }
    func call(value: [YrsMapChange]) {
        guard let model else { return }
        let id = recordId
        model.observerDrainQueue.async { [weak model] in
            guard let model else { return }
            model.doc.transactSync { txn in
                guard let root = txn.transactionGetMap(name: model.modelName)
                        as YrsMap? else { return }
                model.upsertSqliteRow(id: id, rootMap: root, tx: txn)
            }
            model.notifyListeners()
        }
    }
}

// MARK: - PrimitiveFieldType ↔ legacy FieldType bridge

internal extension PrimitiveFieldType {
    /// Coerce to the legacy `FieldType` used by `BaoModelQueryEngine` for
    /// SQLite column-type inference. Lossy by design: dates and ids
    /// become TEXT columns; stringset/json become JSON-string columns.
    func toLegacyFieldType() -> FieldType {
        switch self {
        case .number:                     return .number
        case .boolean:                    return .boolean
        case .string, .date, .id:         return .string
        default:
            // `json`, `stringset`, `vector`, `geo` and any type this client
            // does not name: a JSON column, never indexed or sorted as text.
            return .json
        }
    }
}

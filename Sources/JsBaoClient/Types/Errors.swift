import Foundation

/// Error codes matching the JS client's JsBaoErrorCode: each constant's
/// `rawValue` is the JS client's string verbatim.
///
/// A code is a name, not a closed set: a code this client does not name (one a
/// newer server or room sends) is carried as itself, so
/// `JsBaoErrorCode(rawValue: error.serverCode)` always answers a code. Compare
/// with `==` or match constants with `case`; a `switch` needs a `default`:
///
/// ```swift
/// switch error.code {
/// case .db3GeoInvalid: showLocationHint()
/// case .offline: retryLater()
/// default: report(error.code.rawValue)
/// }
/// ```
public struct JsBaoErrorCode: RawRepresentable, Sendable, Hashable, CustomStringConvertible {
    /// The code's string, as the JS client and the server spell it.
    public let rawValue: String

    /// The code spelled `rawValue`, named by this client or not.
    public init(rawValue: String) { self.rawValue = rawValue }

    /// The raw value.
    public var description: String { rawValue }

    public static let offline = JsBaoErrorCode(rawValue: "OFFLINE")
    public static let documentUnavailableOffline = JsBaoErrorCode(rawValue: "DOCUMENT_UNAVAILABLE_OFFLINE")
    public static let localOnlyUnsupportedOption = JsBaoErrorCode(rawValue: "LOCAL_ONLY_UNSUPPORTED_OPTION")
    public static let pendingCreate = JsBaoErrorCode(rawValue: "PENDING_CREATE")
    public static let accessDenied = JsBaoErrorCode(rawValue: "ACCESS_DENIED")
    public static let notFound = JsBaoErrorCode(rawValue: "NOT_FOUND")
    public static let aliasInvalid = JsBaoErrorCode(rawValue: "ALIAS_INVALID")
    public static let invalidArgument = JsBaoErrorCode(rawValue: "INVALID_ARGUMENT")
    public static let aliasUserRequired = JsBaoErrorCode(rawValue: "ALIAS_USER_REQUIRED")
    public static let aliasNotFound = JsBaoErrorCode(rawValue: "ALIAS_NOT_FOUND")
    public static let listTimeout = JsBaoErrorCode(rawValue: "LIST_TIMEOUT")
    public static let listUnavailableOffline = JsBaoErrorCode(rawValue: "LIST_UNAVAILABLE_OFFLINE")
    public static let unavailable = JsBaoErrorCode(rawValue: "UNAVAILABLE")
    public static let websocketNotConnected = JsBaoErrorCode(rawValue: "WEBSOCKET_NOT_CONNECTED")
    public static let integrationNotFound = JsBaoErrorCode(rawValue: "INTEGRATION_NOT_FOUND")
    public static let integrationSecretMissing = JsBaoErrorCode(rawValue: "INTEGRATION_SECRET_MISSING")
    public static let integrationRequestInvalid = JsBaoErrorCode(rawValue: "INTEGRATION_REQUEST_INVALID")
    public static let integrationProxyFailed = JsBaoErrorCode(rawValue: "INTEGRATION_PROXY_FAILED")
    /// `functions.waitFor` gave up after its timeout without the run reaching
    /// a terminal state. Mirrors the JS client's `FUNCTION_WAIT_TIMEOUT`.
    public static let functionWaitTimeout = JsBaoErrorCode(rawValue: "FUNCTION_WAIT_TIMEOUT")
    /// `openDocument` waited out its `availabilityWait` budget without the
    /// document's sync completing — the server never answered. Mirrors JS
    /// `waitForAvailability`'s `NETWORK_TIMEOUT` (parity C8).
    public static let networkTimeout = JsBaoErrorCode(rawValue: "NETWORK_TIMEOUT")
    /// `openDocument` needed the network, but the WebSocket is neither up nor
    /// able to come up — no token, or `setShouldConnect(false)` (the state an
    /// auth failure or a logout leaves behind). Mirrors JS
    /// `waitForAvailability`'s `CONNECTION_DISABLED` (parity C8).
    public static let connectionDisabled = JsBaoErrorCode(rawValue: "CONNECTION_DISABLED")
    /// `openDocument` had no local copy of the document and no way to fetch
    /// one — `waitForLoad: .localIfAvailableElseNetwork` with the document's
    /// sync left to the caller (`enableNetworkSync: false`). Mirrors JS
    /// `waitForAvailability`'s `NO_LOCAL_AND_NO_NETWORK` (parity C8).
    public static let noLocalAndNoNetwork = JsBaoErrorCode(rawValue: "NO_LOCAL_AND_NO_NETWORK")
    /// `openDocument` asked for the network path (`waitForLoad: .network`)
    /// with `enableNetworkSync: false`, so nothing would ever start the sync
    /// it is waiting for. Mirrors JS `waitForAvailability`'s
    /// `NETWORK_REQUIRES_AUTOSTART` (parity C8).
    public static let networkRequiresAutostart = JsBaoErrorCode(rawValue: "NETWORK_REQUIRES_AUTOSTART")
    /// `subscribeToChannel` did not get its channel's ack: the server's
    /// uniform refusal, the 20 s ack timeout, the channel was left while the
    /// join was in flight, or the socket closed while joining.
    /// `details` carry `channel`; the message is the server's refusal text
    /// when there was one.
    public static let channelSubscribeFailed = JsBaoErrorCode(rawValue: "CHANNEL_SUBSCRIBE_FAILED")

    // MARK: - Local record stores
    //
    // Raw values are the JS client's strings verbatim. A Swift app and a JS
    // app hitting the same condition report the same code, which is what
    // makes a shared runbook possible (principle 11). The `FORMAT2_` codes
    // keep the name of the large-document format they were introduced for,
    // which is no longer served; a record-log document raises them now.

    /// A record-log document was opened on storage that cannot host its
    /// record store. `details` carry `reason`: `not-persistent` (an in-memory
    /// provider) or `over-quota`.
    public static let format2StorageUnavailable = JsBaoErrorCode(rawValue: "FORMAT2_STORAGE_UNAVAILABLE")
    /// An unscoped query on a model whose connected documents are of both
    /// kinds. The two kinds' rows live in different query engines, so there is
    /// no one table to answer from; scope the query to documents of one kind.
    public static let format2QueryScope = JsBaoErrorCode(rawValue: "FORMAT2_QUERY_SCOPE")
    /// A model was read on a record-log document whose rows have not been
    /// loaded.
    public static let format2ModelNotHydrated = JsBaoErrorCode(rawValue: "FORMAT2_MODEL_NOT_HYDRATED")
    /// A snapshot manifest is malformed. `details` carry `reason`.
    public static let snapshotManifestInvalid = JsBaoErrorCode(rawValue: "SNAPSHOT_MANIFEST_INVALID")
    /// A snapshot manifest is well formed but written in a shape this client
    /// does not read. `details` carry `version`.
    public static let snapshotManifestUnsupported = JsBaoErrorCode(rawValue: "SNAPSHOT_MANIFEST_UNSUPPORTED")
    /// A write the room refused because this client had not synced for
    /// longer than the document's offline write window. `details` carry what
    /// the room sent. The JS client's own code string.
    public static let documentOfflineWindowExpired = JsBaoErrorCode(rawValue: "DOCUMENT_OFFLINE_WINDOW_EXPIRED")
    /// This client opened a document as one format and the platform resolved the
    /// other. The document is NOT served: a format-1 client fed a
    /// record-log document's frames is a client silently reading the wrong
    /// document. The connection is not closed — the disagreement is about one
    /// document — and the document is closed under the app with its store
    /// intact. `details` carry
    /// `documentId`, `declared` and `actual`. The JS client's code, verbatim.
    public static let documentFormatMismatch = JsBaoErrorCode(rawValue: "DOCUMENT_FORMAT_MISMATCH")
    /// An agent session view's `cancel()` found no turn to cancel: none was
    /// named, the session row names none and `get` answers none. Nothing was
    /// sent. The JS client's code, verbatim.
    public static let agentSessionNoActiveTurn = JsBaoErrorCode(rawValue: "AGENT_SESSION_NO_ACTIVE_TURN")
    // The record-log (`documentFormat: 3`) codes. Each is the JS client's string verbatim.
    /// The platform no longer serves this document's format — a large
    /// document (`documentFormat: 2`). Thrown by a create that asks for one
    /// and by an open whose format resolves to it, before anything is sent,
    /// and for the platform's own refusal (an HTTP 410, a refused open). The
    /// document is closed under the app with its local store left as it was.
    /// `details` carry `documentId` when there is one.
    public static let documentFormatUnsupported = JsBaoErrorCode(rawValue: "DOCUMENT_FORMAT_UNSUPPORTED")
    /// A write to a format-3 document would give two records the same unique
    /// key. `details` carry `documentId`, `scope`, `constraint` and `conflicting`.
    public static let documentConstraintViolated = JsBaoErrorCode(rawValue: "DOCUMENT_CONSTRAINT_VIOLATED")
    /// A format-3 write was made in an epoch the room has frozen; it is handed
    /// back with nothing applied.
    public static let documentEpochFrozen = JsBaoErrorCode(rawValue: "DOCUMENT_EPOCH_FROZEN")
    /// A format-3 document's local store was purged (an eviction or an account
    /// wipe) with writes the room had not judged; they are handed back.
    public static let documentStorePurged = JsBaoErrorCode(rawValue: "DOCUMENT_STORE_PURGED")
    /// This client's copies of the two epochs it may write into are full;
    /// connect so the room can rotate before writing more.
    public static let documentEpochBudget = JsBaoErrorCode(rawValue: "DOCUMENT_EPOCH_BUDGET")
    /// A format-3 write is larger than the room reads (1 MiB of JSON).
    public static let documentEntryTooLarge = JsBaoErrorCode(rawValue: "DOCUMENT_ENTRY_TOO_LARGE")
    /// A format-3 write holds a value the wire cannot carry exactly: a number
    /// that is not finite, or an integer outside ±2^53.
    public static let documentEntryInvalid = JsBaoErrorCode(rawValue: "DOCUMENT_ENTRY_INVALID")
    /// A format-3 write names an epoch the room has not opened.
    public static let documentEpochNotOpen = JsBaoErrorCode(rawValue: "DOCUMENT_EPOCH_NOT_OPEN")
    /// This client may no longer write to the document; its unjudged writes
    /// are handed back.
    public static let writeAccessDenied = JsBaoErrorCode(rawValue: "WRITE_ACCESS_DENIED")
    // The agent session upload codes. Each is the JS client's string verbatim.
    /// `view.attachments.waitUntilUploaded` named an upload this client
    /// neither queued nor completed. `details` carry `blobId`.
    public static let agentSessionUploadUnknown = JsBaoErrorCode(rawValue: "AGENT_SESSION_UPLOAD_UNKNOWN")
    /// A session upload was cancelled (`view.attachments.cancel`) while
    /// something waited for it. `details` carry `blobId`.
    public static let agentSessionUploadCancelled = JsBaoErrorCode(rawValue: "AGENT_SESSION_UPLOAD_CANCELLED")
    /// The signed-in user changed (another user's token, or a logout) while
    /// something waited for a session upload. The upload stays with the user
    /// who queued it. `details` carry `blobId`.
    public static let agentSessionUploadIdentityChanged = JsBaoErrorCode(rawValue: "AGENT_SESSION_UPLOAD_IDENTITY_CHANGED")
    // The db3 code: the JS client's string verbatim.
    /// A db3 read whose answer would pass its limits and cannot be shortened
    /// without changing it: an aggregate whose rows pass 8 MiB of JSON, a page
    /// whose `_related` takes it past 8 MiB, or a `hasMany` include reading more
    /// than 1,000 related rows for the page. `details` carry `bytes` and `limit`,
    /// or `include`, `rows` and `limit` for an include leg. Narrow the filter,
    /// group more coarsely, or pass `sort` and a smaller `limit`.
    public static let db3PageTooLarge = JsBaoErrorCode(rawValue: "DB3_PAGE_TOO_LARGE")
    // The `client.db3` lifecycle codes: each is the JS client's string verbatim.
    /// A subscription's `ready()` waited its `readyTimeout` with no progress.
    /// The client keeps retrying; `details` carry `db3Id` and `readyTimeoutMs`.
    public static let db3ReadyTimeout = JsBaoErrorCode(rawValue: "DB3_READY_TIMEOUT")
    /// The room refused this user access to the db3 (a revoked grant): its
    /// subscriptions' `ready()` throws it, and `Db3GoneEvent` carries it.
    public static let db3AccessRefused = JsBaoErrorCode(rawValue: "DB3_ACCESS_REFUSED")
    /// `client.db3.evict` without `force` while the db3 holds writes the room
    /// has not judged. `details` carry `db3Id` and `pendingWrites`.
    public static let db3PendingWrites = JsBaoErrorCode(rawValue: "DB3_PENDING_WRITES")
    /// `client.db3.evict` while another holder keeps the db3's store. Declared
    /// for parity with the JS client, where another tab can; one process holds
    /// a Swift client's store file, so it is never raised here.
    public static let db3Held = JsBaoErrorCode(rawValue: "DB3_HELD")
    /// A subscription was disposed, or its client destroyed or signed out,
    /// before `ready()` settled.
    public static let db3Disposed = JsBaoErrorCode(rawValue: "DB3_DISPOSED")
    /// `client.db3.subscribe` of a document that is not a db3. `details` carry
    /// `db3Id` and `documentFormat`.
    public static let notADb3 = JsBaoErrorCode(rawValue: "NOT_A_DB3")
    /// A db3 read or save named a db3 whose rows have not been loaded on this
    /// device (its first load did not complete). Subscribe and await
    /// `available()` first. `details` carry `documents`.
    public static let db3NotResident = JsBaoErrorCode(rawValue: "DB3_NOT_RESIDENT")
    // The db3 write codes: each is the JS client's string verbatim.
    /// A db3 write's `condition` did not hold, or `ifNotExists` met a live
    /// record: the room did not apply it. `details.current` is the record it
    /// was judged against (`{ model, id, row }`, `row` null when it has none).
    public static let db3ConditionNotMet = JsBaoErrorCode(rawValue: "DB3_CONDITION_NOT_MET")
    /// An increment named a db3 record that does not exist or was deleted:
    /// refused here when this device's view holds no row, or by the room,
    /// whose refusal carries `details.current` with `row` null.
    public static let db3RecordNotFound = JsBaoErrorCode(rawValue: "DB3_RECORD_NOT_FOUND")
    /// The room needs a newer client than this one to sync the db3: it refused
    /// the open for the wire version this client speaks. Subscriptions'
    /// `ready()` throws it and `Db3GoneEvent` carries it
    /// (`reason: .clientOutdated`). Update the client; the rows stay readable.
    public static let db3ClientOutdated = JsBaoErrorCode(rawValue: "DB3_CLIENT_OUTDATED")
    /// The db3's sync is off (a console admin or a function turned it off): no socket
    /// reaches it. A subscription's `ready()` throws it, and the db3 is gone
    /// with `Db3GoneEvent.Reason.syncOff`, until its sync is on again.
    public static let db3SyncOff = JsBaoErrorCode(rawValue: "DB3_SYNC_OFF")
    /// The db3 was deleted: a subscription's `ready()` throws it, and the db3
    /// is gone with `Db3GoneEvent.Reason.deleted`. Its rows stay readable on
    /// the device until it is evicted.
    public static let db3Deleted = JsBaoErrorCode(rawValue: "DB3_DELETED")
    /// One of the db3's triggers refused the write: the room did not apply
    /// it. `details.reason` is the refusing trigger's own code.
    public static let db3TriggerRefused = JsBaoErrorCode(rawValue: "DB3_TRIGGER_REFUSED")
    /// The db3 is typed: its type declares its models, so the room declares
    /// nothing the client sends. The client carries on under the type's
    /// declarations, and a subscription still becomes ready.
    public static let db3DeclarationRefusedTyped = JsBaoErrorCode(rawValue: "DB3_DECLARATION_REFUSED_TYPED")
    /// A write to a model the db3's type does not declare: the room did not
    /// apply it, and the write is handed back with this code.
    public static let db3ModelNotDeclared = JsBaoErrorCode(rawValue: "DB3_MODEL_NOT_DECLARED")
    /// The db3 lives only on this device (`client.db3.create(title:localOnly:
    /// true)`) and has no server record: a call that would send a request
    /// naming it and an eviction door (its only copy is here) are refused
    /// with it before anything is sent or removed. `details` carry `db3Id`.
    public static let db3LocalOnly = JsBaoErrorCode(rawValue: "DB3_LOCAL_ONLY")
    // `client.db3.indexes` on a db3 that lives only on this device, refused by
    // the room's rules on the device, with the room's codes.
    /// An invalid registration (`model`, `field` or `fields`, `unique`, `name`).
    public static let db3IndexInvalid = JsBaoErrorCode(rawValue: "DB3_INDEX_INVALID")
    /// A field declared a string set takes no index of its own value: register
    /// it with `members: true`. `details` carry `field`.
    public static let db3IndexSetField = JsBaoErrorCode(rawValue: "DB3_INDEX_SET_FIELD")
    /// A member index on a field that holds one value, not a string set. `details` carry `field`.
    public static let db3IndexNotSetField = JsBaoErrorCode(rawValue: "DB3_INDEX_NOT_SET_FIELD")
    /// Another index of the model holds the name over other fields. `details` carry `index`.
    public static let db3IndexNameTaken = JsBaoErrorCode(rawValue: "DB3_INDEX_NAME_TAKEN")
    /// The fields are indexed already under another name. `details` carry `index`.
    public static let db3IndexExists = JsBaoErrorCode(rawValue: "DB3_INDEX_EXISTS")
    /// A unique registration over records sharing a key. `details` carry `duplicates`.
    public static let db3IndexNotUnique = JsBaoErrorCode(rawValue: "DB3_INDEX_NOT_UNIQUE")
    /// No index has the name. `details` carry `index`.
    public static let db3IndexNotFound = JsBaoErrorCode(rawValue: "DB3_INDEX_NOT_FOUND")
    /// A declaration keeps the index. `details` carry `index` and `origins`.
    public static let db3IndexInUse = JsBaoErrorCode(rawValue: "DB3_INDEX_IN_USE")
    /// An index kind and placement no side builds yet, refused before anything
    /// is recorded: `details` carry `kind` and `on`. On a db3 that lives only
    /// on this device, `.server` or `.both` is `DB3_LOCAL_ONLY` instead. Also
    /// a query that needs a device index this device could not build: a
    /// `$search` whose text index, or a `$near` whose vector index, is not
    /// built here, with `details.engine` (`swift-sqlite`) and
    /// `details.reason`; every other query answers.
    public static let db3IndexPlacementUnsupported = JsBaoErrorCode(rawValue: "DB3_INDEX_PLACEMENT_UNSUPPORTED")
    /// A vector field's value does not fit its encoding: the wrong
    /// number of numbers, a number that is not finite, an `f16` value past
    /// 65504, or stored text that is not the encoding's canonical base64. A
    /// save is refused with it before anything commits (`details.scope:
    /// "local"`), a typed db3's room hands a write back with it, and
    /// `VectorCodec` throws it.
    public static let db3VectorInvalid = JsBaoErrorCode(rawValue: "DB3_VECTOR_INVALID")
    /// A write that would leave a value outside a field's enum where the
    /// db3's type enforces it (`enforce_enum = true`). A save is
    /// refused with it before anything commits (`details.scope: "local"`),
    /// and a typed db3's room hands a write back with it.
    public static let db3ValueNotInEnum = JsBaoErrorCode(rawValue: "DB3_VALUE_NOT_IN_ENUM")
    /// A type write to a type at least one db3 is of, refused because it
    /// would make stored records unreadable: a removed model or field, a
    /// changed field type, a removed enum value, a field made required or a
    /// new required one, a changed vector. `details["reasons"]` lists
    /// each change as `{ path, change, reason }`.
    public static let db3TypeNotAppendOnly = JsBaoErrorCode(rawValue: "DB3_TYPE_NOT_APPEND_ONLY")
    /// A type write that asked for `allowFieldRemoval` on an app whose stored
    /// settings do not have `allowFieldRemoval = true`.
    public static let db3TypeFieldRemovalNotEnabled = JsBaoErrorCode(rawValue: "DB3_TYPE_FIELD_REMOVAL_NOT_ENABLED")
    /// A create, alias create or type attach of a db3 type the app archived
    /// (`archived = true` in its file): the type takes no new db3s,
    /// and existing db3s of it keep working. `details["type"]` names the
    /// type. A local-first create returns first and reports it as
    /// `Db3CreateFailedEvent`.
    public static let db3TypeArchived = JsBaoErrorCode(rawValue: "DB3_TYPE_ARCHIVED")
    /// A create, alias create or type attach the caller's role may not make:
    /// the type says `create = "admins"` in its file, or the db3 is
    /// untyped and the app says `untypedDb3Create = "admins"` in app.toml.
    /// `details["type"]` names the type (`null` for an untyped db3). Console
    /// admins and server functions create as before. A local-first
    /// create returns first and reports it as `Db3CreateFailedEvent`.
    public static let db3CreateRoleRequired = JsBaoErrorCode(rawValue: "DB3_CREATE_ROLE_REQUIRED")
    /// A subscribe or refresh of a db3 whose type the build was not generated
    /// with, in a build generated with `--known-types-only`
    /// (`GeneratedModels.register(on:)`). `details["db3Id"]` and
    /// `details["type"]` name them. Nothing of the db3 is applied and the
    /// open is not retried; subscribe with `allowUnknownType` to open it anyway.
    public static let db3TypeUnknownToClient = JsBaoErrorCode(rawValue: "DB3_TYPE_UNKNOWN_TO_CLIENT")
    /// A db3 that lives only on this device whose type's declarations do
    /// not stand with this build: ``Db3State/error`` when the build's
    /// declarations were not installed (`reasons`, named as a push refusal
    /// names them), diverged from the ones the copy holds, or cannot be
    /// read. A write refused for the last two carries `details["scope"]`
    /// `"local"` and `details["diverged"]` or `details["unreadable"]`.
    public static let db3TypeRefused = JsBaoErrorCode(rawValue: "DB3_TYPE_REFUSED")
    /// A device read with `QueryOptions.maxDrift` whose db3 copy is further
    /// behind the server than the bound, or has not heard the server's
    /// position yet (`details["drift"]` is then `null`). `details` carry
    /// `db3Id`, `drift` and `maxDrift`. Subscribe to the db3 and await
    /// `ready()`, or widen the bound. A db3 that lives only on this device
    /// never is.
    public static let db3DriftExceeded = JsBaoErrorCode(rawValue: "DB3_DRIFT_EXCEEDED")
    /// A read needs an index this device does not hold, refused before
    /// anything is read: a `$search` on a model with no text index on this
    /// device (register one with `kind: .text, on: .device`; `details` carry
    /// `model`), or a `$near` on a field with no vector index (register one
    /// with `kind: .vector`; `details` carry `operator`, `model` and `field`).
    public static let queryIndexNotOnDevice = JsBaoErrorCode(rawValue: "QUERY_INDEX_NOT_ON_DEVICE")
    /// A read the server answers needs an index the server does not hold: a
    /// `$search` on a model with no text index on the server (`details` carry
    /// `model`, and `index` when the model's text index is built on devices
    /// only), or `$near` in a records query, count or aggregate, which the
    /// server never answers (`details` carry `operator`, `model` and `field`).
    public static let queryIndexNotOnServer = JsBaoErrorCode(rawValue: "QUERY_INDEX_NOT_ON_SERVER")
    /// A device read that cannot answer without an index this device declined
    /// (`client.db3.indexes.decline`, or the client's `deviceIndexes` option
    /// with nothing built): a `$search` on a declined text index, refused
    /// before anything is read, and a `$near` on a declined vector index.
    /// `details` carry `model`, `index` (the room's name) and `kind`;
    /// `client.db3.indexes.accept` builds it again. A read a declined scalar
    /// or member index only speeds answers by a scan.
    public static let db3IndexDeclinedOnDevice = JsBaoErrorCode(rawValue: "DB3_INDEX_DECLINED_ON_DEVICE")
    /// A read explained on this device (`client.db3.records(id).explain`)
    /// forced onto an index that cannot serve it. `details` carry `index`,
    /// `model` and `reason`: `kind` (a text or vector index), `placement`
    /// (placed on the server only), `unbuilt` (not built here; with `status`
    /// and `why`), `fields` (the read neither filters, sorts nor groups on its
    /// fields), `shape` (no statement of the read took it), `search` (a
    /// `$search` under `none`), `near` (a `$near` under any force) or `plan`
    /// (SQLite found no plan through it). A name the db3's index list does not
    /// have is `.db3IndexNotFound`.
    public static let db3IndexCannotServe = JsBaoErrorCode(rawValue: "DB3_INDEX_CANNOT_SERVE")
    // A vector index's shared model (`client.db3.indexes.fetchModel`,
    // `uploadModel`, `deleteModel`): an `HttpError` whose `serverCode` is one
    // of these. `JsBaoErrorCode(rawValue: error.serverCode)` reads it.
    /// The index has a model, or another device holds the claim on its upload
    /// (`details.pending` true, with `expiresAt`): fetch it instead.
    public static let db3IndexModelExists = JsBaoErrorCode(rawValue: "DB3_INDEX_MODEL_EXISTS")
    /// The upload names another generation of the index than the room's: the
    /// index was dropped and registered again since the list was read.
    public static let db3IndexGenerationStale = JsBaoErrorCode(rawValue: "DB3_INDEX_GENERATION_STALE")
    /// The upload names a revision the room has moved past (its model was
    /// deleted), or a claim that lapsed: read the index list again.
    public static let db3IndexModelStale = JsBaoErrorCode(rawValue: "DB3_INDEX_MODEL_STALE")
    /// The index has no model to fetch or delete.
    public static let db3IndexModelNotFound = JsBaoErrorCode(rawValue: "DB3_INDEX_MODEL_NOT_FOUND")
    /// The model is more than 64 MiB.
    public static let db3IndexModelTooLarge = JsBaoErrorCode(rawValue: "DB3_INDEX_MODEL_TOO_LARGE")
    /// The upload carries no body, or headers that do not describe one.
    public static let db3IndexModelInvalid = JsBaoErrorCode(rawValue: "DB3_INDEX_MODEL_INVALID")
    // The blob read code: the JS client's string verbatim.
    /// The signed-in user changed after a db3 or bucket blob `read` started:
    /// nothing was sent for it and nothing is returned. A `prefetch` stops at
    /// the same change. `details` carry `blobId`. Read again as the user
    /// signed in now.
    public static let blobReadIdentityChanged = JsBaoErrorCode(rawValue: "BLOB_READ_IDENTITY_CHANGED")
    // The db3 geo codes (#6582).
    /// A value written to a db3 `geo` field is not `null` or a point
    /// (`{ lat, lng }` in degrees, lat -90..90, lng -180..180), or the write
    /// increments the field or changes it as a string set.
    public static let db3GeoInvalid = JsBaoErrorCode(rawValue: "DB3_GEO_INVALID")
    /// A geo query read more candidate rows than its budget allows; nothing
    /// was answered. `details` carry `model`, `field`, `operator` and `budget`.
    public static let queryGeoBudgetExceeded = JsBaoErrorCode(rawValue: "QUERY_GEO_BUDGET_EXCEEDED")
    /// A server route refused a geo field outside a db3 type: an `HttpError`
    /// whose `serverCode` is this code.
    public static let geoFieldDb3Only = JsBaoErrorCode(rawValue: "GEO_FIELD_DB3_ONLY")
    /// A share, grant or add would pass one of the app's sharing limits: an
    /// `HttpError` (status 409) whose `serverCode` is this code. Its
    /// `shareLimit` names the limit, its maximum and the current count.
    public static let shareLimit = JsBaoErrorCode(rawValue: "SHARE_LIMIT")
    /// The app's db3 directory cannot answer a `client.db3.search(_:)` now:
    /// an `HttpError` (status 503) whose `serverCode` is this code. Its
    /// `db3DirectoryUnavailable` names the cause and when to try again.
    public static let db3DirectoryUnavailable = JsBaoErrorCode(rawValue: "DB3_DIRECTORY_UNAVAILABLE")

    /// Every code this client names.
    static let named: Set<JsBaoErrorCode> = [
        .offline, .documentUnavailableOffline, .localOnlyUnsupportedOption, .pendingCreate,
        .accessDenied, .notFound, .aliasInvalid, .invalidArgument,
        .aliasUserRequired, .aliasNotFound, .listTimeout, .listUnavailableOffline,
        .unavailable, .websocketNotConnected, .integrationNotFound, .integrationSecretMissing,
        .integrationRequestInvalid, .integrationProxyFailed, .functionWaitTimeout, .networkTimeout,
        .connectionDisabled, .noLocalAndNoNetwork, .networkRequiresAutostart, .channelSubscribeFailed,
        .format2StorageUnavailable, .format2QueryScope, .format2ModelNotHydrated, .snapshotManifestInvalid,
        .snapshotManifestUnsupported, .documentOfflineWindowExpired, .documentFormatMismatch, .agentSessionNoActiveTurn,
        .documentFormatUnsupported, .documentConstraintViolated, .documentEpochFrozen, .documentStorePurged,
        .documentEpochBudget, .documentEntryTooLarge, .documentEntryInvalid, .documentEpochNotOpen,
        .writeAccessDenied, .agentSessionUploadUnknown, .agentSessionUploadCancelled, .agentSessionUploadIdentityChanged,
        .db3PageTooLarge, .db3ReadyTimeout, .db3AccessRefused, .db3PendingWrites,
        .db3Held, .db3Disposed, .notADb3, .db3NotResident,
        .db3ConditionNotMet, .db3RecordNotFound, .db3ClientOutdated, .db3SyncOff,
        .db3Deleted, .db3TriggerRefused, .db3DeclarationRefusedTyped, .db3ModelNotDeclared,
        .db3LocalOnly, .db3IndexInvalid, .db3IndexSetField, .db3IndexNotSetField,
        .db3IndexNameTaken, .db3IndexExists, .db3IndexNotUnique, .db3IndexNotFound,
        .db3IndexInUse, .db3IndexPlacementUnsupported, .db3VectorInvalid, .db3ValueNotInEnum,
        .db3TypeNotAppendOnly, .db3TypeFieldRemovalNotEnabled, .db3TypeArchived, .db3CreateRoleRequired,
        .db3TypeUnknownToClient, .db3TypeRefused, .db3DriftExceeded, .queryIndexNotOnDevice,
        .queryIndexNotOnServer, .db3IndexDeclinedOnDevice, .db3IndexCannotServe, .db3IndexModelExists,
        .db3IndexGenerationStale, .db3IndexModelStale, .db3IndexModelNotFound, .db3IndexModelTooLarge,
        .db3IndexModelInvalid, .blobReadIdentityChanged, .db3GeoInvalid, .queryGeoBudgetExceeded,
        .geoFieldDb3Only, .shareLimit, .db3DirectoryUnavailable,
    ]
}

/// Main error type for the JsBao client library
public struct JsBaoError: Error, Sendable {
    public let code: JsBaoErrorCode
    public let message: String
    /// Optional structured diagnostic details. Typed as `[String: JSONValue]?`
    /// to mirror JS's `details?: any` (`src/client/errors.ts`): nested objects,
    /// numbers, and bools are all representable, and because `JSONValue` is
    /// itself `Sendable` the struct's `Sendable` conformance stays real (a raw
    /// `[String: Any]?` would quietly violate it).
    public let details: [String: JSONValue]?

    public init(code: JsBaoErrorCode, message: String? = nil, details: [String: JSONValue]? = nil) {
        self.code = code
        self.message = message ?? code.rawValue
        self.details = details
    }
}

extension JsBaoError: LocalizedError {
    public var errorDescription: String? { message }
}

/// Check if an error is a JsBaoError
public func isJsBaoError(_ error: Error) -> Bool {
    error is JsBaoError
}

/// Auth error codes. The first block is client-side (token lifecycle
/// inside the SDK); the second block mirrors the server's `AUTH_CODES`
/// (`src/auth/auth-codes.ts`) — server-returned codes that surface
/// in the JSON error body so apps can switch on them. Codes only the
/// admin console's sign-in and session routes return have no case.
public enum AuthCode: String, Sendable {
    // Client-side (SDK-generated)
    case tokenExpired = "TOKEN_EXPIRED"
    case tokenInvalid = "TOKEN_INVALID"
    case refreshFailed = "REFRESH_FAILED"
    case networkError = "NETWORK_ERROR"
    case unauthorized = "UNAUTHORIZED"
    // Server-returned (parsed from response body)
    case addedToWaitlist = "ADDED_TO_WAITLIST"
    case invitationRequired = "INVITATION_REQUIRED"
    case domainNotAllowed = "DOMAIN_NOT_ALLOWED"
    case invalidToken = "INVALID_TOKEN"
    /// Sign in with Apple or Google was refused because the provider
    /// reports the account's email as unverified. The user verifies the
    /// address with the provider, or signs in another way.
    case emailNotVerified = "EMAIL_NOT_VERIFIED"
    /// The email is reserved for test logins and cannot be given an
    /// admin role or invitation.
    case reservedEmailForAdmin = "RESERVED_EMAIL_FOR_ADMIN"
    /// The user's account in this app is disabled.
    case authUserDisabled = "AUTH_USER_DISABLED"
    /// The user's account is waiting to be deleted, so they cannot sign in.
    case authUserDeletionPending = "AUTH_USER_DELETION_PENDING"
    /// The app's Google sign-in is misconfigured: its client secret does
    /// not resolve to a stored app secret. An operator fix, not a user one.
    case googleOAuthMisconfigured = "GOOGLE_OAUTH_MISCONFIGURED"
    /// The Google sign-in attempt is unknown, expired or already used.
    /// Start a new sign-in.
    case googleSignInAttemptInvalid = "GOOGLE_SIGN_IN_ATTEMPT_INVALID"
    /// Too many requests; wait before trying again.
    case rateLimited = "RATE_LIMITED"
    /// Too many wrong one-time codes; request a new code.
    case otpMaxAttempts = "OTP_MAX_ATTEMPTS"
    case passkeyNotEnabled = "PASSKEY_NOT_ENABLED"
    /// A passkey start call named an `rpId` the app does not configure
    /// — the app asked for a relying party that isn't the
    /// server's, rather than the server failing to work out which one.
    case passkeyRpNotConfigured = "PASSKEY_RP_NOT_CONFIGURED"
    /// The passkey provider returned a credential it had not verified the
    /// user for, while the ceremony required verification. Ask the
    /// user to try again and complete Face ID / their passcode — a generic
    /// sign-in failure gives them nothing to act on.
    case passkeyUserVerificationFailed = "PASSKEY_USER_VERIFICATION_FAILED"
    case magicLinkNotEnabled = "MAGIC_LINK_NOT_ENABLED"
    case otpNotEnabled = "OTP_NOT_ENABLED"
    /// Native Sign in with Apple (`POST /auth/apple/callback`). The
    /// callback is a Swift-only surface — the JS client has no Apple path —
    /// so these mirror `AUTH_CODES` in `src/auth/auth-codes.ts` directly.
    /// `APPLE_IDENTITY_INVALID` (401) is the signature/claims/nonce
    /// rejection, `APPLE_IDENTITY_UNKNOWN` (401) means no user carries this
    /// Apple `sub` and Apple withheld the email, `APPLE_REQUEST_INVALID`
    /// (400) is a malformed body, and `APPLE_AUTH_NOT_CONFIGURED` (501)
    /// means the app has no `appleAudiences` or has Apple sign-in off.
    case appleIdentityInvalid = "APPLE_IDENTITY_INVALID"
    case appleIdentityUnknown = "APPLE_IDENTITY_UNKNOWN"
    case appleRequestInvalid = "APPLE_REQUEST_INVALID"
    case appleAuthNotConfigured = "APPLE_AUTH_NOT_CONFIGURED"
    case waitlistEntryUpdated = "WAITLIST_ENTRY_UPDATED"
    case inviteTokenInvalid = "INVITE_TOKEN_INVALID"
    case inviteTokenExpired = "INVITE_TOKEN_EXPIRED"
    case inviteAlreadyAccepted = "INVITE_ALREADY_ACCEPTED"
    case memberInvitationsDisabled = "MEMBER_INVITATIONS_DISABLED"
}

/// Authentication error
public struct AuthError: Error, Sendable {
    public let code: AuthCode?
    public let message: String

    public init(code: AuthCode? = nil, message: String) {
        self.code = code
        self.message = message
    }
}

extension AuthError: LocalizedError {
    public var errorDescription: String? { message }
}

/// HTTP response error
public struct HttpError: Error, Sendable {
    public let status: Int
    public let message: String
    public let body: String?
    /// The stable, machine-readable cause parsed from the JSON body's
    /// `"code"` field (e.g. `"INVITATION_REQUIRED"`). Mirrors js-bao's
    /// `JsBaoApiError.code`. Use `authCode` to get a typed `AuthCode` when
    /// the value matches a known case.
    ///
    /// Every 4xx/5xx response the platform produces carries one: the
    /// handler's own code where it has one, otherwise a status-derived
    /// default (`NOT_FOUND`, `ACCESS_DENIED`, `UNAUTHENTICATED`,
    /// `INTERNAL_ERROR`, …). Branch and localize on this; `message` and
    /// `serverMessage` may change without notice. `nil` means the response
    /// did NOT come from the platform's error path — an older server, or an
    /// intermediary that answered on its own (a proxy's HTML error page).
    public let serverCode: String?
    /// Human-readable message parsed from the body's `"error"`,
    /// `"message"`, or nested `"details.error"` field. Falls back to
    /// the generic `"HTTP <status>"` when the body isn't structured.
    public let serverMessage: String?

    public init(
        status: Int,
        message: String,
        body: String? = nil,
        serverCode: String? = nil,
        serverMessage: String? = nil
    ) {
        self.status = status
        self.message = message
        self.body = body
        self.serverCode = serverCode
        self.serverMessage = serverMessage
    }

    /// Typed view of `serverCode` when it matches a known `AuthCode`
    /// case. `nil` for codes the SDK doesn't know about yet — fall back
    /// to `serverCode` for raw-string comparison.
    public var authCode: AuthCode? {
        guard let code = serverCode else { return nil }
        return AuthCode(rawValue: code)
    }

    /// Parse a JSON error body into `(serverCode, serverMessage)`.
    /// Public because callers building errors outside `HttpClient`
    /// (rare — admin proxies, raw refresh path) need the same parser.
    public static func parseBody(_ body: String?) -> (code: String?, message: String?) {
        guard
            let body, !body.isEmpty,
            let data = body.data(using: .utf8),
            let parsed = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed),
            let dict = parsed as? [String: Any]
        else { return (nil, nil) }
        // #2652 — the per-resource access-rule surfaces answer with `errorCode`
        // (`PROMPT_ACCESS_DENIED`, `WORKFLOW_ACCESS_DENIED`,
        // `INTEGRATION_ACCESS_DENIED`) rather than `code`, so that spelling is
        // lifted onto `serverCode` too, mirroring the JS client's
        // `makeApiError`. `code` wins when a body carries both.
        let code = dict["code"] as? String
            ?? (dict["details"] as? [String: Any])?["code"] as? String
            ?? dict["errorCode"] as? String
        let message = dict["error"] as? String
            ?? dict["message"] as? String
            ?? (dict["details"] as? [String: Any])?["error"] as? String
        return (code, message)
    }

    /// Typed view of a sharing-limit refusal: the limit a share, grant or add
    /// would pass, its maximum for the app and the current count. Set when
    /// `serverCode` is `"SHARE_LIMIT"` and the body's `details` carry a string
    /// `limit` and integer `max` and `count`; `nil` for every other error.
    ///
    /// ```swift
    /// do {
    ///     _ = try await client.db3.permissions(db3Id).set(.user(userId, permission: "reader"))
    /// } catch let error as HttpError {
    ///     guard let limit = error.shareLimit else { throw error }
    ///     show("\(limit.limit): \(limit.count) of \(limit.max)")
    /// }
    /// ```
    public var shareLimit: ShareLimitDetails? {
        guard serverCode == JsBaoErrorCode.shareLimit.rawValue,
              let body, let data = body.data(using: .utf8),
              let envelope = try? JSONDecoder().decode(ShareLimitEnvelope.self, from: data)
        else { return nil }
        return envelope.details
    }
}

extension HttpError {
    /// Typed view of a `DB3_DIRECTORY_UNAVAILABLE` refusal of
    /// `client.db3.search(_:)`: why the app's db3 directory cannot answer, the
    /// seconds to wait before searching again, how current it was, and for
    /// `.shard` the shards that did not answer. Set when `serverCode` is
    /// `"DB3_DIRECTORY_UNAVAILABLE"` and the body's `details` carry a string
    /// `cause` and an integer `retryAfter`; `nil` for every other error.
    ///
    /// ```swift
    /// do {
    ///     _ = try await client.db3.search(Db3SearchOptions(text: "report"))
    /// } catch let error as HttpError {
    ///     guard let unavailable = error.db3DirectoryUnavailable else { throw error }
    ///     try await Task.sleep(nanoseconds: UInt64(unavailable.retryAfter) * 1_000_000_000)
    /// }
    /// ```
    public var db3DirectoryUnavailable: Db3DirectoryUnavailableDetails? {
        guard serverCode == JsBaoErrorCode.db3DirectoryUnavailable.rawValue,
              let body, let data = body.data(using: .utf8),
              let envelope = try? JSONDecoder().decode(Db3DirectoryUnavailableEnvelope.self, from: data)
        else { return nil }
        return envelope.details
    }
}

/// Why the app's db3 directory cannot answer, as a
/// `DB3_DIRECTORY_UNAVAILABLE` refusal's `details.cause` spells it. A cause
/// this client does not know (a newer server's) decodes as `.unknown` with
/// the server's string.
public enum Db3DirectoryUnavailableCause: RawRepresentable, Codable, Sendable, Hashable {
    /// The directory is being built (the app's first search starts it), or is not served for the app.
    case building
    /// Part of the directory is unreachable.
    case shard
    /// The directory is behind.
    case lag
    /// The directory did not answer.
    case applier
    /// The directory is not receiving changes.
    case queue
    /// A cause this client does not know, as the server sent it.
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "building": self = .building
        case "shard": self = .shard
        case "lag": self = .lag
        case "applier": self = .applier
        case "queue": self = .queue
        default: self = .unknown(rawValue)
        }
    }

    /// The wire string.
    public var rawValue: String {
        switch self {
        case .building: return "building"
        case .shard: return "shard"
        case .lag: return "lag"
        case .applier: return "applier"
        case .queue: return "queue"
        case .unknown(let value): return value
        }
    }

    public init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// The details of a `DB3_DIRECTORY_UNAVAILABLE` refusal
/// (`HttpError.db3DirectoryUnavailable`).
public struct Db3DirectoryUnavailableDetails: Sendable, Equatable, Decodable {
    /// Why the directory cannot answer.
    public let cause: Db3DirectoryUnavailableCause
    /// Seconds to wait before searching again (also the response's `Retry-After`).
    public let retryAfter: Int
    /// How current the directory was, or `nil` when it could not say.
    public let asOf: String?
    /// With `.shard`: the shards that did not answer, each as its number's text or `"collections"`.
    public let unreachableShards: [String]?

    /// Details naming the `cause`, `retryAfter`, `asOf` and `unreachableShards`.
    public init(cause: Db3DirectoryUnavailableCause, retryAfter: Int, asOf: String?, unreachableShards: [String]?) {
        self.cause = cause
        self.retryAfter = retryAfter
        self.asOf = asOf
        self.unreachableShards = unreachableShards
    }

    private enum CodingKeys: String, CodingKey { case cause, retryAfter, asOf, unreachableShards }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        cause = try container.decode(Db3DirectoryUnavailableCause.self, forKey: .cause)
        retryAfter = try container.decode(Int.self, forKey: .retryAfter)
        asOf = try container.decodeIfPresent(String.self, forKey: .asOf)
        if let shards = try container.decodeIfPresent([JSONValue].self, forKey: .unreachableShards) {
            unreachableShards = shards.compactMap { shard in
                if let text = shard.stringValue { return text }
                if case let .number(n) = shard { return n == n.rounded() ? String(Int(n)) : String(n) }
                return nil
            }
        } else {
            unreachableShards = nil
        }
    }
}

/// The part of a refusal body `HttpError.db3DirectoryUnavailable` reads.
private struct Db3DirectoryUnavailableEnvelope: Decodable {
    let details: Db3DirectoryUnavailableDetails
}

/// The name of a sharing limit, as a `SHARE_LIMIT` refusal's `details.limit`
/// spells it. The five limits are constants; a name this client does not know
/// (a newer server's) is carried as itself, so a `switch` needs a `default`.
public struct ShareLimitName: RawRepresentable, Sendable, Hashable, CustomStringConvertible {
    /// The limit's name, as the server spells it.
    public let rawValue: String

    /// The limit named `rawValue`, named by this client or not.
    public init(rawValue: String) { self.rawValue = rawValue }

    /// The raw value.
    public var description: String { rawValue }

    /// Users a db3 is shared with directly (default 1,000).
    public static let directSharesPerDb3 = ShareLimitName(rawValue: "directSharesPerDb3")
    /// Groups granted a db3 directly (default 300).
    public static let groupGrantsPerDb3 = ShareLimitName(rawValue: "groupGrantsPerDb3")
    /// Collections a db3 is in (default 100).
    public static let collectionsPerDb3 = ShareLimitName(rawValue: "collectionsPerDb3")
    /// Groups granted a collection (default 10).
    public static let groupsPerCollection = ShareLimitName(rawValue: "groupsPerCollection")
    /// Groups and collections a user is a member of (default 2,000).
    public static let membershipsPerUser = ShareLimitName(rawValue: "membershipsPerUser")
}

/// The details of a `SHARE_LIMIT` refusal (`HttpError.shareLimit`): which
/// limit, its maximum for the app, and the count it was refused at.
public struct ShareLimitDetails: Sendable, Equatable, Decodable {
    /// The limit the write would pass.
    public let limit: ShareLimitName
    /// The limit's maximum for this app.
    public let max: Int
    /// The current count.
    public let count: Int

    /// Details naming `limit`, its `max` and the current `count`.
    public init(limit: ShareLimitName, max: Int, count: Int) {
        self.limit = limit
        self.max = max
        self.count = count
    }

    private enum CodingKeys: String, CodingKey { case limit, max, count }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        limit = ShareLimitName(rawValue: try container.decode(String.self, forKey: .limit))
        max = try container.decode(Int.self, forKey: .max)
        count = try container.decode(Int.self, forKey: .count)
    }
}

/// The part of a refusal body `HttpError.shareLimit` reads.
private struct ShareLimitEnvelope: Decodable {
    let details: ShareLimitDetails
}

// MARK: - Client-side transport failures

/// `HttpError` is a struct, not an enum, so the transport layer's two
/// non-HTTP failure modes (a required body that arrived empty, and a body
/// that would not decode) are expressed as factory methods rather than new
/// cases. Both carry a **client-side sentinel** in `serverCode`: the server
/// sent no `code`, so the value identifies where the failure came from
/// without pretending it was reported by the server.
public extension HttpError {
    /// `serverCode` on the error thrown when a 2xx response carried no body
    /// but the call site required a value.
    static let emptyBodyCode = "CLIENT_EMPTY_RESPONSE_BODY"
    /// `serverCode` on the error thrown when a 2xx body could not be decoded
    /// into the expected type.
    static let decodingFailedCode = "CLIENT_DECODE_FAILED"

    /// A 2xx response with an empty body where the call site required a
    /// value. `status` is the real HTTP status of the (successful) response —
    /// see `Transport.request`; use `requestOptional` when "nothing" is a
    /// legitimate answer, or `send` for pure side effects.
    static func emptyBody(
        path: String,
        expected: Any.Type,
        status: Int = 200
    ) -> HttpError {
        HttpError(
            status: status,
            message: "Empty response body from \(path) (expected \(expected))",
            body: nil,
            serverCode: emptyBodyCode,
            serverMessage: nil
        )
    }

    /// Stands in for a response body that was withheld because the endpoint
    /// returns credentials — see `isCredentialBearingPath`.
    static let redactedBodyPlaceholder = "<redacted: credential-bearing response body>"

    /// A 2xx body that would not decode into the expected type. Carries the
    /// path and expected type so a decode failure is diagnosable without
    /// re-running the request; the raw body is preserved on `body` — except
    /// on the credential-bearing paths, where it is redacted.
    static func decodingFailure(
        path: String,
        expected: Any.Type,
        status: Int = 200,
        body: String?,
        underlying: Error
    ) -> HttpError {
        HttpError(
            status: status,
            message: "Failed to decode \(expected) from \(path): \(underlying)",
            body: redactedBody(body, path: path),
            serverCode: decodingFailedCode,
            serverMessage: nil
        )
    }

    /// The 2xx bodies of the auth and passkey endpoints carry a live access
    /// token. A decode failure is exactly the error an app forwards to a
    /// crash reporter, and `body` is a `public let` that
    /// `String(describing:)` prints — so on those paths the body is replaced
    /// by a placeholder, keeping only the structured `code`/`error` fields
    /// that make the failure diagnosable.
    static func redactedBody(_ body: String?, path: String) -> String? {
        guard let body = body, isCredentialBearingPath(path) else { return body }
        let parsed = parseBody(body)
        var kept: [String] = [redactedBodyPlaceholder]
        if let code = parsed.code { kept.append("code=\(code)") }
        if let message = parsed.message { kept.append("error=\(message)") }
        return kept.joined(separator: " ")
    }

    /// `true` for the paths whose success bodies contain an access token.
    /// Matched by substring, not prefix: the refresh-proxy paths arrive as
    /// absolute URLs (`https://proxy.example/auth/otp/verify`).
    static func isCredentialBearingPath(_ path: String) -> Bool {
        let lowered = path.lowercased()
        return lowered.contains("/auth/") || lowered.contains("/passkey/")
    }
}

// MARK: - Raw-bytes transfers

extension HttpError {
    /// The error for a refused RAW-BYTES transfer.
    ///
    /// Blob and avatar transfers read bytes rather than JSON, so they never
    /// reach the parse `HttpClient` applies to every failure on the typed
    /// spine. Each used to throw a fixed message with `serverCode == nil`,
    /// which left an app branching on the cause with nothing to branch on for
    /// a whole family of refusals the server had named. The bytes of a refused
    /// transfer ARE the error envelope: the human message stays exactly what
    /// the call site passes, and only the server's parsed cause is added.
    static func fromBytes(status: Int, message: String, body: Data?) -> HttpError {
        let text = body.flatMap { String(data: $0, encoding: .utf8) }
        let parsed = HttpError.parseBody(text)
        return HttpError(
            status: status,
            message: message,
            body: text,
            serverCode: parsed.code,
            serverMessage: parsed.message
        )
    }
}

extension HttpError: LocalizedError {
    public var errorDescription: String? {
        if let serverMessage, !serverMessage.isEmpty { return serverMessage }
        return "HTTP \(status): \(message)"
    }
}

// MARK: - WebSocketError

/// Errors thrown by the client's WebSocket connect and send paths. Public
/// because apps catch it; the `WebSocketManager` that raises it is
/// module-internal, so the error type lives here with the client's
/// other public errors rather than in `Internal/`.
public enum WebSocketError: Error, Sendable {
    case notConnected
    case connectionFailed(String)
    /// A transport-level failure, reduced to a `Sendable` value at the
    /// `URLSession` delegate boundary. `URLSession` hands the client a
    /// bare `Error`, which is not `Sendable` and so cannot travel on the
    /// manager's ordered delegate-event channel; the message and the
    /// `URLError` code are carried instead.
    ///
    /// `message` is the original error's `localizedDescription`, and
    /// `errorDescription` returns it **verbatim** — apps read it through
    /// `ConnectionErrorEvent.message`, and prefixing it here would change that
    /// text for every transport failure.
    case transportFailure(message: String, code: Int?)
}

extension WebSocketError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "WebSocket is not connected"
        case .connectionFailed(let reason):
            return "WebSocket connection failed: \(reason)"
        case .transportFailure(let message, _):
            return message
        }
    }
}

// MARK: - JsBaoNetworkError

/// A transport or token-refresh failure: the request could not be completed
/// against the server. Parity with the JS client's `JsBaoNetworkError`
/// (`src/client/errors.ts`).
///
/// **This does not mean the request never reached the server.** The client
/// raises it whenever the HTTP layer could not produce a usable response —
/// DNS/TLS/connection failures, timeouts, and (via `AuthController`) any
/// refresh failure other than an HTTP 401/403, which includes 5xx responses
/// and decode failures. Treat it as *retryable*, not as proof of no side
/// effect.
///
/// These used to surface as the raw `URLError` `URLSession` produced, so
/// apps had to catch a Foundation type to handle them. They are now normalized
/// through one internal helper, so `URLError` no longer escapes the client's
/// HTTP paths.
///
/// A cancelled request is **not** reported here: `URLError.cancelled` is
/// normalized to `CancellationError`, matching how the client already reports
/// cancellation elsewhere.
public struct JsBaoNetworkError: Error, Sendable, Equatable {
    /// The underlying failure's `localizedDescription`, verbatim — except on
    /// the refresh path, where a non-`LocalizedError` `HttpError` is spelled
    /// out as `"Token refresh failed: HTTP <status> …"` (see
    /// ``init(refreshFailure:)``).
    public let message: String
    /// The `URLError.Code` raw value when the failure came from `URLSession`,
    /// `nil` otherwise.
    public let urlErrorCode: Int?

    public init(message: String, urlErrorCode: Int? = nil) {
        self.message = message
        self.urlErrorCode = urlErrorCode
    }

    /// Whether the failure was a timeout. Computed from ``urlErrorCode``
    /// rather than stored, so it cannot contradict it.
    public var isTimeout: Bool {
        urlErrorCode == URLError.Code.timedOut.rawValue
    }
}

extension JsBaoNetworkError: LocalizedError {
    /// The underlying message verbatim — the client does not prefix it.
    public var errorDescription: String? { message }
}

extension JsBaoNetworkError {
    /// The client's ONE mapping from a transport `Error` to the message/code
    /// pair every network-failure surface reports. `WebSocketError
    /// .transportFailure` is built from this too, so the WS and HTTP paths
    /// cannot drift apart.
    init(transport error: Error) {
        self.init(
            message: error.localizedDescription,
            urlErrorCode: (error as? URLError)?.errorCode
        )
    }

    /// A failed token refresh, described in the same vocabulary.
    ///
    /// `HttpError` does not conform to `LocalizedError`, so its
    /// `localizedDescription` is Foundation's generic "operation couldn't be
    /// completed" text — useless for a 5xx refresh. Spell the status out
    /// instead; every other failure goes through ``init(transport:)``.
    init(refreshFailure error: Error) {
        if let already = error as? JsBaoNetworkError {
            self = already
        } else if let http = error as? HttpError {
            self.init(
                message: "Token refresh failed: HTTP \(http.status) "
                    + (http.serverMessage ?? http.message)
            )
        } else {
            self.init(transport: error)
        }
    }

    /// Normalize an error raised by a `URLSession` call into the client's own
    /// vocabulary. Errors the client already owns pass through untouched.
    ///
    /// - `URLError.cancelled` becomes `CancellationError`, so a cancelled task
    ///   is reported the same way everywhere in the client.
    /// - Any other `URLError` becomes a `JsBaoNetworkError`.
    /// - Anything else is returned as-is.
    static func normalizing(_ error: Error) -> Error {
        guard let urlError = error as? URLError else { return error }
        if urlError.code == .cancelled { return CancellationError() }
        return JsBaoNetworkError(transport: urlError)
    }
}

/// The one place the client calls `URLSession`'s async data methods.
///
/// Every HTTP path in the client goes through here so `URLError` is normalized
/// in exactly one place. Calling `URLSession.data(...)` directly
/// anywhere else re-introduces the raw-`URLError` leak this exists to close —
/// `TransportSpineTests` asserts that it doesn't happen.
enum NetworkSession {
    /// The session every default-parameter call runs on: `URLSessionConfiguration
    /// .default` with caching disabled and nothing else changed.
    ///
    /// It replaces `URLSession.shared`, which uses `URLCache.shared` —
    /// disk-backed on iOS and keyed by URL alone, ignoring `Authorization`.
    /// An authenticated response stored there is readable by a request
    /// carrying a different token or none, and survives app restarts
    /// unencrypted. The paths that ride this default are the client's
    /// most sensitive: blob bytes, the OAuth code exchange's access token, the
    /// refresh proxy, and oversized document updates.
    ///
    /// Built from `.default` rather than `.ephemeral` on purpose: the
    /// refresh-proxy flow keeps its refresh cookie in `HTTPCookieStorage
    /// .shared`, which an ephemeral configuration would replace with its own.
    static let uncached: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()

    /// `timing`, when given and the request is under the app API, times the
    /// call and emits its `requestTiming` event (#7028): it then runs as a
    /// data task whose delegate stamps the instant the response is handed
    /// over, and collects the body as `data(for:)` does. Any other call takes
    /// today's path.
    static func data(
        for request: URLRequest,
        using session: URLSession = NetworkSession.uncached,
        timing: RequestTiming? = nil
    ) async throws -> (Data, URLResponse) {
        if let probe = timing?.probe(for: request) {
            do {
                return try await probe.run(session.dataTask(with: request))
            } catch {
                probe.finish(error: error)
                throw JsBaoNetworkError.normalizing(error)
            }
        }
        do {
            return try await session.data(for: request)
        } catch {
            throw JsBaoNetworkError.normalizing(error)
        }
    }

    static func data(
        from url: URL,
        using session: URLSession = NetworkSession.uncached,
        timing: RequestTiming? = nil
    ) async throws -> (Data, URLResponse) {
        if timing != nil, timing?.timer.appApiPath(of: url) != nil {
            return try await data(for: URLRequest(url: url), using: session, timing: timing)
        }
        do {
            return try await session.data(from: url)
        } catch {
            throw JsBaoNetworkError.normalizing(error)
        }
    }

    /// Starts `request` and answers the response head with a byte stream for
    /// the body, so a caller can read the declared length before the body.
    /// An error raised while starting is normalized here; the caller
    /// normalizes errors raised while it iterates the stream.
    ///
    /// `timing` times the call as `data(for:using:timing:)` does; the
    /// duration ends when this returns.
    static func bytes(
        for request: URLRequest,
        using session: URLSession = NetworkSession.uncached,
        timing: RequestTiming? = nil
    ) async throws -> (URLSession.AsyncBytes, URLResponse) {
        let probe = timing?.probe(for: request)
        do {
            let answer = try await session.bytes(for: request)
            probe?.finish(response: answer.1)
            return answer
        } catch {
            probe?.finish(error: error)
            throw JsBaoNetworkError.normalizing(error)
        }
    }
}

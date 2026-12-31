# Primitive Swift Client (`JsBaoClient`)

A native Swift SDK for the [Primitive](https://primitive.dev) collaboration platform. Real-time document editing via Yjs CRDTs, offline-first persistence, authentication, blob management, and a full REST API surface — designed for iOS 16+ and macOS 13+.

**Toolchain floor: Swift 6.1 (Xcode 16.3) or newer.** `Package.swift` declares `swift-tools-version: 6.1`, so an older toolchain cannot resolve the package at all. The manifest went from 6.0 to 6.1 in #2966: `Target.directoryURL` is the only non-deprecated way for the codegen plugin to read a consuming target's source directory, and SwiftPM compiles that plugin inside every package that uses it, so the 6.0 spelling printed a deprecation warning on every consumer build.

This directory is the navigation guide for everything in `swift-client/`. Start here.

## Where to look

### "I'm trying to figure out if a JS client feature exists on Swift"

Known divergences from the JS client are tracked as GitHub issues (label `swift-client-parity`). The standing policy lives in the Parity policy section below.

### "I'm writing Swift code that uses JsBaoClient"

- [`overview.md`](overview.md) — orientation: what is this client, layer diagram, key types
- [`baomodels.md`](baomodels.md) — typed model authoring guide (`PrimitiveModel`, `TypedModel<T>`, `DynamicModel`)
- [`record-log.md`](record-log.md) — record-log documents (`documentFormat: 3`): the store, refusals, upserts, `confirm`, `syncState`, `transact`
- [`architecture.md`](architecture.md) — how internals fit together

### "I'm contributing to the Swift client"

- [`testing.md`](testing.md) — running tests against a live server
- [`yswift-fork.md`](yswift-fork.md) — why we fork yswift, what we patched
- Parity policy (below) — what to maintain alignment with on the JS side

## Documentation map

```
docs/
├── README.md                         ← you are here
├── overview.md                       ← layer diagram, key types, quick start
├── architecture.md                   ← module map, concurrency model
├── baomodels.md                      ← typed model authoring
├── record-log.md                     ← record-log documents (documentFormat: 3)
├── testing.md                        ← running the suite
└── yswift-fork.md                    ← CRDT layer fork rationale
```

## Quick start

```swift
import JsBaoClient

let client = JsBaoClient(options: JsBaoClientOptions(
    apiUrl: "https://your-api.example.com",
    wsUrl: "wss://your-api.example.com",
    appId: "your-app-id",
    token: userJwt
))

try await client.connect()

// Open a document for real-time editing
let doc = try await client.openDocument(docId: documentId)

// Most apps work through TypedModel<T> + codegen — define your schema in
// schema.toml, let swift-bao-codegen emit the record struct, then go through
// the typed wrapper:
//
//     let tasks = TypedModel<TaskRecord>(doc: doc)
//     try tasks.create(TaskRecord(id: "t1", title: "Write docs"))
//     for t in tasks.findAll() { print(t.title) }
//
// See baomodels.md (typed model authoring) and codegen.md (the schema.toml +
// build-plugin flow) for the full story. The legacy untyped BaoModel<T> API
// from earlier releases still ships, but new apps should start with TypedModel.

// For raw Y.Map access (e.g. text editors), use the YDocument API directly.
// IMPORTANT: inside an open transaction, use getOrInsertMap(named:transaction:),
// NOT the doc-level getOrCreateMap(named:). The latter re-acquires the
// underlying yrs lock and deadlocks the calling thread. See yswift-fork.md.
doc.transactSync { txn in
    let map: YMap<String> = doc.getOrInsertMap(named: "myData", transaction: txn)
    map.updateValue("world", forKey: "hello", transaction: txn)
}

// Listen for events. The payload type names its own event, so there is no
// separate event argument to get wrong.
for await event in client.stream(for: SyncEvent.self) {
    print("Document \(event.documentId) synced: \(event.synced)")
}

// For a callback instead of a loop — an ObservableObject wiring itself up, say
// — `observeOnMainActor` runs the handler on the main actor. Hold the returned
// EventSubscription for as long as you want the handler live.
syncSubscription = client.observeOnMainActor(SyncEvent.self) { event in
    print("Document \(event.documentId) synced: \(event.synced)")
}

// For one occurrence: `try await client.nextEvent(SyncEvent.self, timeout: 30)`.
```

## SwiftUI views (`JsBaoClientUI`)

The package's second library product, `JsBaoClientUI`, holds SwiftUI views over the client, so `JsBaoClient` itself never imports SwiftUI. `BlobImage` shows a db3 or bucket blob as `AsyncImage` shows a URL, loading through the blob object's `read(blobId:)` with the client's auth, local copy and offline behavior. The Swift template links the product; another app adds `.product(name: "JsBaoClientUI", package: "JsBaoClient")` to its target.

```swift
import JsBaoClientUI

BlobImage(client.db3.blobs(db3Id), blobId: blobId) { image in
    image.resizable().scaledToFit()
} placeholder: {
    ProgressView()
}
BlobImage(client.blobBuckets.blobs("avatars"), blobId: avatarId)
```

An app on an image library sends the object's `downloadRequest(blobId:)` (`client.db3.blobs(db3Id)` or `client.blobBuckets.blobs(bucket)`), which carries the user's `Authorization` header.

## Blobs

`client.db3.blobs(db3Id)` holds a database's files and `client.blobBuckets.blobs(bucket)` a bucket's, with the same methods: `upload`, `list`, `get`, `read`, `prefetch`, `delete`, `deleteBatch`, `getSignedUrls`, `downloadUrl`, `downloadRequest` and the upload queue (`uploadsAsync`, pause and resume). Create or change a bucket in config with `primitive config push` (to delete one, remove its TOML file and run `primitive config push --prune`) and read its settings with `primitive blob-buckets get`, or do either from a server function with `ctx.api.blobBuckets`; no app user's session can.

```swift
let avatars = client.blobBuckets.blobs("avatars")
let uploaded = try await avatars.upload(
    data: png, options: BucketBlobUploadOptions(filename: "me.png", contentType: "image/png", tags: ["profile"])
)
let bytes = try await avatars.read(blobId: uploaded.blobId)
let signed = try await avatars.getSignedUrls(blobIds: [uploaded.blobId], expiresInSeconds: 3600, disposition: .attachment)
```

- **Offline:** an upload made offline, or one that cannot reach the server, is stored and queued and answers `bytesTransferred == 0`; the queue is kept in the client's storage and sent after reconnecting, by this launch or the next. A refusal (400, 403, 404, 409, 413) throws and queues nothing, and a queued upload answered one is dropped with `willRetry: false`. A 409 means other bytes are already stored under the id: upload them under a new id.
- **Local copies:** `read` serves the copy on the device first; with none, offline, it throws `JsBaoError` `.offline`. A copy confirmed less than 30 minutes ago is served with no request. An older one is checked by the read that finds it while online: a `304` keeps it and restarts the 30 minutes, a `403` or `404` removes every copy of the blob and the read throws, a `200` replaces it; a check that cannot decide serves the copy as it is. A copy is served only to the user it was kept under, a blob over 10 MB is not kept, and a db3's copies go when the db3 is gone or evicted. Copies are kept in memory; queued uploads survive a restart.
- **Choosing a read path:** read and show blobs through the client. `read` keeps a copy on the device, so the blob is there offline, and `BlobImage` shows an image through `read`. `downloadRequest(blobId:)` builds an authenticated `URLRequest` for another library to send (an image or media library, a download task); it neither reads nor fills the client's copy, and what is cached is whatever that library caches. Hand out a signed URL only to something that has no session: a share or email link, another service, a player that cannot send auth headers. A blob loaded through one is not kept on the device and is not available offline.
- **Signed URLs:** `getSignedUrls(blobIds:expiresInSeconds:disposition:)` mints, in one request, a URL for each of up to 100 blobs that opens it with no token until `expiresAt`, as a link for a reader who holds no access; ids with no blob come back in `missing`. It is never queued (offline it throws `.offline`), and nothing it answers, nor a blob loaded through a URL, is kept on the device. The server's refusal comes back as `HttpError`: `400 SIGNED_URL_OPTIONS_INVALID` for more than 100 ids or an expiry outside 30 to 86,400 seconds, `403` for an id the caller may not share or read.
- **Metadata and signed lists:** `getMetadataBatch(blobIds:)` reads up to 100 blobs' metadata as a `BlobMetadataBatchResult` (`items`, `missing`), and `list(limit:cursor:signedUrls:expiresInSeconds:disposition:)` answers each item with `signedUrl` and `signedUrlExpiresAt`. Each is one request, never answered from the device and never queued (offline it throws `.offline`); the server's refusal comes back as `HttpError` (`400 METADATA_BATCH_OPTIONS_INVALID` or `SIGNED_URL_OPTIONS_INVALID`, `401`, `403`).
- **Signed uploads:** a server function mints a signed upload URL for a bucket or a database the app holds, and `client.blobBuckets.uploadSigned(url:data:contentType:)` (a bucket's URL) or `client.db3.uploadSigned(url:data:contentType:)` (a database's) sends the file in one request with no `Authorization` header, from a client with or without a session, and returns `BucketSignedUploadResult` or `Db3SignedUploadResult`. It is never queued: offline it throws `.offline` and sends nothing, so the URL stays usable. The bucket method throws `.invalidArgument` for a database's URL before sending. A refusal comes back as `HttpError` with the server's status and code (`409 SIGNED_UPLOAD_ALREADY_USED`, `415 SIGNED_UPLOAD_TYPE_MISMATCH`, …); a request that never reaches the server throws `JsBaoNetworkError`.
- **A change of user:** a `read` or `prefetch` belongs to the user signed in when it is called. Once another user is signed in, the read sends nothing and throws `JsBaoError` `.blobReadIdentityChanged`, and the prefetch stops; read again as the new user.
- **Choosing an id:** `BucketBlobUploadOptions(blobId:)` takes a ULID, checked on the device (`.invalidArgument` otherwise). The upload waits until this user's queued uploads from an earlier launch are restored; if they cannot be read, it throws `.unavailable` and stores nothing. While an upload of the id is queued here, the same bytes for the same bucket answer it again; another bucket, other bytes or another user throw `.invalidArgument` and leave the queued upload as it is.

## Sharing limits

A share, grant or add past one of the platform's sharing limits throws an `HttpError` with `status` 409 and `serverCode` `"SHARE_LIMIT"` (`JsBaoErrorCode.shareLimit`). Its `shareLimit` is a `ShareLimitDetails`: the limit's name (a `ShareLimitName`, such as `.directSharesPerDb3`), its `max` for the app and the `count` already there. It is `nil` on every other error. The [Sharing Limits](https://primitive-labs.github.io/primitive-docs-site/getting-started/sharing-limits.html) page of the Primitive docs lists the five limits.

```swift
do {
    _ = try await client.collections.addGroupMember(collectionId: id, groupId: groupId, role: .viewer)
} catch let error as HttpError {
    guard let limit = error.shareLimit else { throw error }
    show("\(limit.limit): \(limit.count) of \(limit.max)")
}
```

## Status

This client is at **v1**. All 19 JS sub-APIs exist on Swift with matching method sets; remaining behavioral divergences are tracked as GitHub issues (label `swift-client-parity`).

## The event surface

Events are delivered through typed payloads only. Each payload type names the
one event key it is delivered under, so there is no separate event argument to
get wrong:

- `client.stream(for:buffering:replayingLatest:)` — an `AsyncStream` of one
  payload type, for `for await` loops.
- `client.observeOnMainActor(_:handler:)` — a callback on the main actor. Hold
  the returned `EventSubscription` for as long as the handler should stay live.
- `client.nextEvent(_:timeout:where:)` — one occurrence, awaited.

`RequestTimingEvent` (`.requestTiming`) times every app-API request and the
socket requests the client waits on; `JsBaoClientOptions.performanceReporting`
(`.off` by default) reports slow calls and a 1% sample to the app's
performance records.

What is no longer there:

- The untyped surface — `client.events`, `on`, `onAny`, `emit(_:_:)` and the
  free `waitForEvent(emitter:...)` — was removed in #2367. The "batched
  breaking API cleanup (#2367)" entry in `../CHANGELOG.md` has the
  symbol-by-symbol replacement table.
- Every payload is a typed struct; there is no `[String: Any]` handler shape.
  The nine events that used to be bare dictionaries (`meUpdated`,
  `pendingCreateFailed`, `authRefreshDeferred`, the five `offlineAuth*` events
  and `blobsQueueDrained`) are typed payloads.
- The `.invitation` event and its `InvitationEvent` payload were removed in
  #2951, with the per-document invitation routes that were its only emitter.
  There is no replacement push event — the sharing system grants access
  immediately, so a subscriber has nothing left to wait for.

## Parity policy

The JS client (`src/client/`) and js-bao (`packages/js-bao/`) are the **source of truth**. The Swift client matches their names, shapes, and semantics:

1. **Don't add Swift-only public surface.** If a capability needs a new API, it lands on JS first (or simultaneously), then Swift mirrors it. If JS removes an API, the Swift gap auto-closes — don't implement it.
2. Anything touching **field encoding/decoding** (`DynamicModel`, `PrimitiveValue`), **TOML validation** (`TomlSchemaLoader`), or **operator translation** (`QueryTranslator`) must be checked against `packages/js-bao/src/` and pinned with a cross-platform test in `Tests/JsBaoClientTests/CrossPlatform/`. Ask: "does the JS side write the same bytes here?" A Swift write that JS can't decode is a P0.
3. New events, error codes, and TOML attributes land on **both sides in the same change**, with the shape decided together.
4. Known divergences are tracked as GitHub issues labeled `swift-client-parity` — file one when you find a new divergence, close it when the behavior converges. There is no parity doc to keep in sync; the issues and the cross-platform tests are the record.

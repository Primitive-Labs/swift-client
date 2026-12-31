# Changelog

## How this package is versioned

**There are no version numbers and no tags.** The Swift client is published by
branch, not by release: `scripts/publish-swift-packages.sh` pushes the built
tree to a branch of the `Primitive-Labs/swift-client` mirror, and apps depend
on that branch (`branch: "main"` for production, `branch: "alpha"` for the
alpha channel — issue #1934). There is no `Package.swift` version field, no git
tag, and therefore no older surface an app can pin to.

The practical consequence: **a breaking change reaches every app on its next
`swift package update`.** Breaking changes are recorded here so you can read
what moved before you take the update, but reading this file is the whole
mitigation — there is nothing to pin.

(Earlier revisions of this file claimed the package "is versioned by git tag …
so downstream apps can migrate when they bump the tag they pin". That was never
true: the mirror has no tags. Corrected in #2367.)

## Unreleased

### Added: `AuthCode.authUserDeletionPending`

A sign-in to an account that is waiting to be deleted is refused `401` with
`AUTH_USER_DELETION_PENDING`, and `HttpError.authCode` returns the new case. An
exhaustive `switch` over `AuthCode` must handle it.
### Deprecated: `appRole`

`appRole` on `UserProfile`, `BasicUserInfo` and `DocumentAccessResult` is
deprecated. It is always `"member"`: app users have no app roles. It will be
removed together with the other deprecated API; until then its type, the inits
and what decodes are unchanged. Use groups to tell users apart.

The `role` of a user row in a server function (`ctx.users` and
`ctx.api.users`) is deprecated too. It is always `"member"` for an app user,
and will be removed together with the other deprecated API.

### Fixed: a wipe with nobody signed in removes the user's data

After a launch whose session was refused, `logout` and `revokeOfflineGrant`
with `wipeLocal: true` left what the user had stored on the device.

What an app will notice:

- **`logout(wipeLocal: true)` with nobody signed in** deletes the documents and
  db3s of the last user signed in on the device, their local-only db3s
  included. With no record of who that was, it deletes nobody's.
- **`revokeOfflineGrant` with `wipeLocal: true` and nobody signed in** deletes
  the same for the user whose grant it removes. With no grant stored it deletes
  nothing. When the device does not say whose grant it is, it throws and
  removes nothing: call it again. A damaged grant, and one behind Face ID or
  Touch ID that an earlier version of the client stored, never say it: call it
  without `wipeLocal` to remove only the grant, or sign the user in first.
- **The call is for the user signed in, or the grant stored, when it is made.**
  When another user's grant is stored while it runs, it throws and removes
  nothing.
- **While the user is signed in, `revokeOfflineGrant` with `wipeLocal: true`
  also deletes the db3s that live only on this device and those the app is
  subscribed to.** Both were kept. Each subscription ends as evicted, with one
  `Db3EvictedEvent` per db3. In a session unlocked offline, which ends with the
  grant, subscriptions end with `DB3_DISPOSED`.
- **`client.auth.revokeOfflineGrant` honours `wipeLocal`.** It removed the
  grant and ignored the option.
- **A user who signs in while either call runs keeps what they stored.** A
  wiping logout could delete the incoming user's documents. The read cache,
  which the users of a device share, is still emptied. A wiping
  `revokeOfflineGrant` right after a change of user deletes the new user's
  data, never the previous user's.

### Deprecated: the calls on buckets themselves on `client.blobBuckets`

The server answers `createBucket`, `updateBucket`, `deleteBucket`,
`listBuckets` and `getBucket` `403` for every app user: only a console admin
or a server function manages buckets or reads their settings. The five calls
still compile and send the same requests, with a warning. Declare the bucket in
`primitive/<env>/blob-buckets/<key>.toml` and run `primitive config push`
(`--prune` to delete one whose file you removed), or call
`ctx.api.blobBuckets.createBucket`, `updateBucket` or `deleteBucket` from a
server function. Read a bucket's settings with
`ctx.api.blobBuckets.listBuckets` or `getBucket` from a server function, or
with `primitive blob-buckets list` or `get`. `blobs(_:)` and
`uploadSigned(url:data:contentType:)` are unchanged.

### Fixed: a db3 copy with no open session could read as live and take a write past its offline write deadline

After a user switch or sign-out in the same process, a db3 copy could rarely be
taken for one whose session was open. It then accepted a write past its offline
write deadline, and a device read could report `drift.live` as `true`. Such a
copy now refuses the write with `.documentOfflineWindowExpired` and reads as
not live. No code changes are needed.

### Fixed: `logout(wipeLocal: true)` deletes the user's db3s when another user signs in meanwhile

When another user signed in while `logout(wipeLocal: true)` was still running,
the wipe could find the first user's db3 store locked and leave it on the
device. It now waits for the store to close and deletes it. `destroy()` also
waits for a store that is still being opened or closed, and none is opened
after it. No code changes are needed.
### Added: `client.mcp` lists and revokes a member's MCP connections (beta)

`client.mcp.listConnections()` answers the signed-in member's own connections,
the outside assistants that may use the app's agents as them, newest first, as
`[McpConnectionInfo]`: the client's name and id, the agent, the scopes and
variables granted, when it was made, last used and expires.
`client.mcp.revokeConnection(connectionId:)` ends one, and its client is
refused from its next request. An `origin` this client does not know reads
`.unknown`.

### Fixed: `setShouldConnect(true)` with `autoNetwork: false` connects when a session arrives

A client built with `autoNetwork: false` that called `setShouldConnect(true)`
while it held no token (after an offline launch, or signed out) connects as soon
as a refresh or a sign-in brings one. It stayed disconnected until the app
called `setShouldConnect(true)` or `goOnline()` again. The request stands until
`setShouldConnect(false)`, `disconnect()` or `logout()`; a client that never
made it still opens no socket by itself.

### Fixed: another user signing in gets their own connection

A token for a different user applied before the WebSocket handshake finished
joined that handshake, so the client was connected as the previous user. The
pending handshake is now dropped and one is made with the new token; a
`connect()` waiting on the dropped one throws. The same holds for a socket that
stayed up after `updateToken(nil)`: the next user's token replaces it, where it
was sent on the previous user's socket and refused. While the network mode is
`.offline` the previous user's socket is closed and the new one waits for the
app to leave that mode.

### Fixed: `offlineGrantStatus` answers for the signed-in user's stored grant

After a relaunch while online, `offlineGrantStatus` (on the client and on
`auth`) gives the stored grant's `expiresAt`, `daysLeft` and `method`, with no
Face ID, Touch ID or PIN prompt. It gave only `available: true` until the grant
was unlocked. Read it once `waitForStorageReady()` returns.

What an app will notice:

- **`available` is `false` for a grant the signed-in user cannot use:** one
  past its expiry, one that belongs to another user, any grant after a sign-out
  that kept it, a PIN grant an earlier version stored without PIN
  protection, and a damaged one, once `unlockOffline` has refused it. It was `true` whenever the Keychain held a grant.
- **`isOfflineGrantAvailable()` answers the same as
  `offlineGrantStatus.available`.** To ask only whether a grant is stored on
  the device, also after a sign-out, call `auth.hasOfflineGrantStored()`, which
  answers as before.
- **A grant that outlived the app's data answers `available: false` until it is
  unlocked.** Deleting and reinstalling the app keeps the Keychain grant but
  not the record of whose it is. Enabling offline access again also restores
  the status.

### Fixed: a db3 you hold follows an access change made while the device was away

When a member's access to a db3 changes while their device is disconnected,
the document listing read at the next connect now gives the new level to the
copy on the device, whether or not the app is subscribed to it. A reader made a
writer can save at once, a writer made a reader has local saves refused with
`.writeAccessDenied`, and `PermissionEvent` and `client.db3.state(_:)` carry the
new level. The listing names a member's direct grant only, so when it names less
than the client knows, the client reads the db3's own level first: a member who
may write through a group keeps writing. Before, the copy kept its old level
until the app subscribed to the db3. The listing is now also read by a device
that holds only db3s. The client reads it at most once every five minutes.

### Fixed: `preferBiometric` with `allowPinFallback` falls back to the PIN

`enableOfflineAccess(options:)` with `preferBiometric` and `allowPinFallback`
both `true`, on a device with no usable biometrics (none enrolled, no
hardware, or the app was refused Face ID), stores a grant that only the
user's PIN opens (`method` `"pin"`), as the Kotlin and JavaScript clients do;
the PIN options were ignored. With no `pinProvider`, or an empty PIN, nothing
is requested or stored and the result is `enabled: false` with reason
`"pin_required"`. With usable biometrics the grant is biometric, as before, and
no PIN is asked. Pass a `pinProvider` to `unlockOffline(pinProvider:)` when you
enable with the fallback.

### Fixed: `preferBiometric` alone never replaces a grant it cannot protect

`enableOfflineAccess(options:)` with `preferBiometric` and no `allowPinFallback`,
on a device with no usable biometrics, answers `enabled: false` with reason
`"biometric_unavailable"`. It sends no request and leaves any stored grant
alone; before, it deleted the stored grant and then failed. Handle
`enabled: false`, or set `allowPinFallback` with a `pinProvider`.

### Fixed: `enableOfflineAccess` says which protection was stored

The result's `method` is `"signed"`, `"largeBlob"` (Face ID / Touch ID) or
`"pin"`; it was always `nil`.

### Fixed: a renewal never weakens the offline grant

`renewOfflineGrantOnline()` and `auth.renewOfflineGrant()` keep a Face ID /
Touch ID grant behind Face ID / Touch ID, whatever the options, and show no
prompt; with no options they replaced it with an unprotected grant. When
biometrics are no longer usable the renewal answers `false` and leaves the
stored grant; call `enableOfflineAccess(options:)` to store one with other
protection. A renewal also answers `false` when the grant is revoked or
replaced while it runs, by the same client or another client of the app in the
same process.

### Fixed: `retention.preserveOnSignOut` is honoured

A grant enabled with `OfflineRetentionOptions(preserveOnSignOut: false)` is
removed by every `logout()`; the option was ignored. With `true`, or no
`retention`, a plain `logout()` keeps the grant, as before. A renewal keeps the
policy unless its options state another.

### Fixed: no offline grant is stored for a user who changed meanwhile

When the user signs out or another signs in while `enableOfflineAccess` or
`renewOfflineGrantOnline` asks for the PIN or waits for the server, no grant is
stored for anyone: enabling throws `JsBaoError` `.unavailable` and renewing
answers `false`. The grant was stored for whoever was signed in at the end.

### Fixed: a sign-out during Face ID / Touch ID stops the unlock

`unlockOffline()` for a biometric grant answers `false` with
`OfflineAuthFailedEvent` reason `"interrupted"` when a sign-out, a sign-in or a
new token comes while the prompt is open, as PIN unlocks do. It signed the
grant's user in after the sign-out.
### Added: `DocumentAccessSource.collection` and `accessSourceId`

- For a member of a collection that holds a db3, `client.db3.get(_:)` answers
  `accessSource == .collection`. It answered `nil` before, so code that read
  `nil` for these members checks for `.collection`. A `switch` over
  `DocumentAccessSource` with no `default` needs the new case.
- `Db3Info` and `DocumentAccessResult`, the result of
  `client.db3.validateAccess(_:userId:)`, gain `accessSourceId`: the
  collection's id when the source is a collection, the group's id when it is a
  group, `nil` otherwise. `DocumentAccessResult.accessSource` is still a string
  (`"collection"`).

```swift
let info = try await client.db3.get(db3Id)
if info.accessSource == .collection, let collectionId = info.accessSourceId {
    print("shared through collection \(collectionId)")
}
```

### Breaking: `evictAllLocal()` removes synced database copies

`client.evictAllLocal()` removes the device's copies of synced databases, as the
JavaScript client's does; before, it left every one on the device. A copy the
client is subscribed to or holds open is kept, and so is a local-only database.
Each removed copy emits `Db3EvictedEvent` with `reason: .explicit`, and its
unsent writes are handed back as `DOCUMENT_STORE_PURGED`.

```swift
await client.evictAllLocal()
await client.evictAllLocal(options: EvictAllLocalOptions(onlySynced: true))
```

`onlySynced` also keeps a copy with unsent writes or still being created, and a
document with unsynced local changes. `evictAllLocal(force:)` is deprecated and
does the same as `evictAllLocal()`: `force`, which never did anything, is
ignored. Delete the argument.

A database the client is subscribed to keeps working through the call; before,
the call closed it on the device while its subscription stayed.
### Changed: `groups.delete(groupId:)` returns `GroupDeleteResult`

`client.groups.delete(groupId:)` returns `GroupDeleteResult` in place of
`SuccessResult`. It keeps `success` and adds `status`, which is `"deleting"`
while a large group's memberships and grants are still being removed in the
background and `nil` when they are already gone. The group grants nothing in
either case. Code that names the old type changes it to `GroupDeleteResult`.
The deprecated `delete(groupType:groupId:)` still returns `SuccessResult`.

### Added: PIN-protected offline grants and `unlockOffline(pinProvider:)`

`enableOfflineAccess(options:)` with `allowPinFallback: true` (and
`preferBiometric` false) and a `pinProvider` now stores a grant that only the
user's PIN unlocks: the provider is asked once, before the grant is
requested, and the grant is sealed under a key derived from the PIN, in the
format the JavaScript client writes and reads. The Keychain item and the
offline store's copy keep only `userId`, `appId`, `expiresAt` and `method` in
clear. With no `pinProvider`, or one that answers an empty PIN, nothing is
requested or stored and the result is `enabled: false` with reason
`"pin_required"`.

`JsBaoClient.unlockOffline(pinProvider:)` and `AuthAPI.unlockOffline(pinProvider:)`
unlock such a grant with its PIN. A wrong or empty PIN returns `false` with
`OfflineAuthFailedEvent` reason `"pin_incorrect"` and keeps the grant;
`unlockOffline()` with no PIN returns `false` with `"pin_required"`. Other new
reasons: `"invalid_grant"` (the stored grant cannot be read) and
`"interrupted"` (a sign-out, a token or a change of the stored grant came
while the PIN was asked). `renewOfflineGrantOnline(options:)` keeps the
protection: without `allowPinFallback` and a `pinProvider` it returns `false`
and keeps the stored PIN grant, and it does the same when the stored grant
cannot be read from the Keychain. A `pin` grant stored by an earlier build
without PIN protection is still refused with `"pin_unverified"`, and no
offline launch unlocks a PIN grant. `OfflineGrant` gains optional `ivB64`,
`ciphertextB64` and `pin` (`OfflineGrantPinParams`), and the public `AuthAPI`
initializer an optional last `unlockOfflineWithPin` closure; existing code
compiles unchanged.
### Fixed: a blob upload logs `blob_upload_started`

Each blob upload logs the `blob_upload_started` auto-event (feature `blobs`)
once, when its first attempt begins, with `documentId`, `blobId`, `attempts`
and `numBytes`, as the JavaScript client does. Before, only
`blob_upload_succeeded` and `blob_upload_failed` were logged. Set
`AnalyticsAutoEventsConfig.blobUploadsStart` to `false` to turn it off.

### Fixed: upload and sync auto-events carry `attempts` and stay their user's

`blob_upload_succeeded` and `blob_upload_failed` carry `attempts`, as the
JavaScript client's do. These two and `sync_error` are dropped when another
user signs in before the event is recorded; before, they could be logged as
that user's.

`BlobUploadCompletedEvent.attempts` counts the attempt that succeeded for an
upload that was retried, as it already did for one that was not: an upload
that failed once and then succeeded reports 2, not 1.
### Changed: `session_end` is filed under the feature `session`

The `session_end` analytics event the client logs for you has the feature
`session`, as the JavaScript client's does and as `user_active_daily` and
`user_returned` do. It was `_session`. Events already recorded keep the old
name, so a query that covers both filters on the action alone:
`primitive analytics events --where action=session_end`.

### Breaking: `BlobBucketInfo.convertedFromRuleSet` is removed

A bucket's info no longer has `convertedFromRuleSet`. A bucket's access is its
stored `preset` alone. A response that still carries the key (an older server)
decodes as before. Stop reading the property.

### Added: an event that starts a turn

`AgentSessionEvent` takes `startTurn`, `context`, `timezone` and `locale`
(defaulted initializer parameters, sent only when set): with
`startTurn: true` the agent takes its next turn with the event as its input,
run as you, with no message sent. `AgentSessionEventResult` adds `turnId` and
`queued`.

### Changed: each user's databases live in a store of their own on the device

Every user who signs in on a device now has a record-log store of their own,
a file beside the app's storage file, as the JavaScript client keeps a store
per user. Another user signing in opens their own store: the first user's
databases and unsent writes stay on the device, hidden from the new user, and
are sent when the first user signs in again (in the same process or after a
relaunch). Before, the sign-in reset the store and those writes were lost.

The store an earlier build kept in the app's file becomes the store of the
user it names as its owner, once, the first time the client needs a store;
nothing in it is reset or lost. A device-only database that an earlier
build's user switch kept for another user goes to that user's store in the
same step, so it stays theirs. `logout(wipeLocal: true)` deletes the
signing-out user's store only, and `logout()` and `revokeOfflineGrant()` leave
every store as before. With no user signed in or known offline there is no
store: opening a database then throws `FORMAT2_STORAGE_UNAVAILABLE` (reason
`no-user`).

### Added: `swift-bao-codegen` reads a db3 type's `text_index`

A db3 type file's `[models.<model>.text_index]` table is accepted and
generates nothing: the generated models are the ones the file without it
gives. A table js-bao's loader refuses (a field the model does not declare
as a string, a cleared field, `id`, an unknown key, a bad `on`,
`tokenizer`, `prefix` or `weights`, or a document schema with no `[type]`
table) is refused, naming `[models.<model>.text_index]`.

### Added: request timing and `performanceReporting`

Every request to the app API, and every channel subscribe, upload-URL request
and state-vector check the client waits on, emits `RequestTimingEvent`
(`.requestTiming`): the method and route, `durationMs` until the response was
handed to the client, `status` and `ok`, `serverMs` and `networkMs` from the
response's `Server-Timing` total, the `cf-ray` `requestId`, and `slow` (over
500 ms). A 401 that is refreshed and retried emits one event per attempt.

`JsBaoClientOptions.performanceReporting` (`PerformanceReporting`, `.off` by
default; `.on`, `true` or `.on(slowThresholdMs:sampleRate:)`) reports slow
calls and a 1% sample of the rest to `POST analytics/client-timings`, at most
once a minute, when the app enters the background, and on `disconnect()` and
`destroy()`. A call is reported only under the signed-in user whose
credentials it was sent with. An illegal threshold or sample rate stops
construction; `PerformanceReporting.resolved()` throws `.invalidArgument` for
it. With reporting off nothing is sent.
### Breaking: `notifications.send(params:)` is removed

`client.notifications.send(params:)` only worked for an app user holding the
admin role, and no app user holds it any more. Send a notification from a
server function with `ctx.api.notifications.send`. The server route is
unchanged, `SendNotificationParams` and `NotificationSendResponse` are still
public, and the inbox and push-device calls are unchanged.
### Added: an offline launch resumes the last signed-in user

A launch that cannot reach the server no longer starts signed out. The client
remembers the last user who signed in on the device, with or without
`persistJwtInStorage`, and a launch whose refresh fails on the network starts
as that user with no token: `userId` is set, `isAuthenticated()` is true,
`authState.offline` (and `AuthStateEvent.offline`) is true, and the user's
storage and stored db3s are bound and readable. When the server is reachable
again the client refreshes and continues as the same user with its local data
and unsent writes. Only a refresh the server answers 401, or `logout()`, ends
the identity; until the next sign-in no launch resumes that user or unlocks a
stored grant by itself.

The last user's stored offline grant is unlocked at such a launch when the new
`JsBaoClientOptions.autoUnlockOfflineOnInit` is `true` (the default); with
`false` the launch resumes from the last-user record alone, within 7 days of
the user's last time online. Only the last signed-in user's grant is ever
considered. The stored grant now keeps the server's signed `token`
(`OfflineGrant.token`).

### Changed: `AuthState.authenticated` and `isAuthenticated()` count an offline identity

`AuthState.authenticated`, `AuthStateEvent.authenticated` and
`isAuthenticated()` are true whenever a user is known, including a user known
offline with no token (after `unlockOffline()` or an offline launch). Read
`authState.offline` to tell that state from a sign-in with a token. Code that
used `authenticated` to mean "holds a token" should read
`client.auth.token != nil`. `unlockOffline()` now binds the user's storage
(the blob upload queue included) and stored db3s before it returns, and the
`.offline` mode it sets lasts only until reachability returns or a refresh
succeeds, when the mode it replaced is put back. `offlineGrantStatus` reports
a user resumed from the last-user record alone as no grant, and
`updateToken(nil)` ends an offline identity whatever `cause` it names.

### Changed: `unlockOffline()` refuses a PIN-fallback grant and another user's grant

A grant created with `allowPinFallback: true` is stored without PIN
protection, and no PIN can be verified, so `unlockOffline()` now returns
`false` for it with `OfflineAuthFailedEvent` reason `"pin_unverified"`, and an
offline launch never unlocks it. While a token for one user is held, unlocking
another user's grant returns `false` with reason `"user_mismatch"`. Neither
refusal changes the identity, the mode or the stored grant. A grant stored by
`enableOfflineAccess()` while nobody was signed in names no user, and neither
`unlockOffline()` nor an offline launch unlocks it. A grant's `expiresAt` is
now read with or without fractional seconds (the server writes milliseconds),
so an expired grant is no longer unlocked; a grant with no `expiresAt`, or one
that cannot be read, counts as expired (`OfflineAuthFailedEvent` reason
`"expired"`).

### Breaking: a database's link access is a share link

`client.db3.permissions(id).setLinkAccess(_:)` on a database with link access
off answers `link`, `<db3Id>.<key>`, and the database's id alone no longer
admits a member. Hand out the link; a member calls `client.db3.useLink(_:)`,
and the client then sends the key with every request for that database (its
`client.db3` calls, `client.db3.blobs(_:)` and the index-model download) and
every sync open, reconnects included. `client.db3.forgetLink(_:)` stops it; a
refused open forgets the key, and so does signing out. `rotateLink()` replaces
the link, `parseDb3Link(_:)` splits one, and `LinkAccessResult` gains `link`
and `linkKeyed`. A link shared earlier keeps admitting by id until its owner
rotates it.
### Added: `AuthCode` cases for every server code an app receives

`HttpError.authCode` and `AuthError.code` now return a typed case where they
returned `nil`: `.emailNotVerified` (Sign in with Apple or Google refused
because the provider reports the email as unverified), `.authUserDisabled`,
`.rateLimited`, `.otpMaxAttempts`, `.otpNotEnabled`,
`.googleSignInAttemptInvalid`, `.googleOAuthMisconfigured` and
`.reservedEmailForAdmin`. A `switch` over `AuthCode` with no `default` must
handle the new cases.

### Fixed: `AgentSessionView` opens a session in a known-types build

With `GeneratedModels.db3Types` registered from a build generated with
`--known-types-only`, opening an agent session's view threw
`.db3TypeUnknownToClient`, because no app can declare the type of a session's
database. A session's database now opens in every build with no
`allowUnknownType`, and listings no longer mark it `knownType == false`. A
database of an app type the build does not declare is still refused.

### Changed: no response model needs the deprecated group and collection fields

No Swift property changes type. Each response model below decodes a response
without its deprecated field, or with it `null`, and the property reads:

| Property | When the field is absent |
|---|---|
| `CollectionInfo.collectionType` | `"default"` |
| `CollectionInfo.permission` | the level for `role`, or `nil` with no `role` |
| `GroupInfo.groupType`, `CollectionGroupMemberAdd.groupType` | `""` |
| `permission` on `CollectionMemberEntry`, `DirectCollectionAdd`, `DeferredCollectionAdd`, `CollectionGroupMemberAdd` and `PendingCollectionInvitationEntry` | the level for `role`: `.reader` for viewer and contributor, `.readWrite` for editor, manager and owner |
| `DirectCollectionAdd.addedBy`, `CollectionGroupMemberAdd.addedBy` | `""` |
| `CollectionMemberEntry.addedBy`, `CollectionMemberEntry.groupType` | `nil` |

`""` reads the same as a sent empty string, so read `role` and `groupId`
rather than testing these properties.

### Changed (breaking): writes refused for the offline window are sent again

A db3 save the server refuses because the device was offline longer than
the window (`DOCUMENT_OFFLINE_WINDOW_EXPIRED`, `DOCUMENT_EPOCH_FROZEN`) no
longer reaches `db3:write-refused` or `document:write-refused`. The client
sends it again, in order, checking that nobody changed what it writes since
the device last synced, and the save's call returns once it applies. A save
another client's change reaches goes to the resolver registered with
`client.onStaleWriteConflict(_:)` (or `setStaleWriteResolver(_:)`), which
answers `.mine(saveId)`, `.theirs(saveId)` or `.merged(saveId, records)`.
With no resolver, the save's call throws `StaleWriteUnresolved` and the save
waits in `client.staleWriteConflicts(documentId:)` until
`client.resolveStaleWriteConflicts(documentId:_:)` answers it; `.theirs`
makes the call throw `StaleWriteDiscarded`. Each record in conflict carries
a `reason`: `changed`, `deleted`, `exists`, `unsupported` (the server is too
old for the check, or the check is too large) or `ambiguous` (an increment
that may have reached the server before the device went offline).

An evict without `force` refuses while a db3 has saves in the conflict list
or waiting behind one; signing out removes them.

To keep the previous behavior, pass `staleWrites: .refuse` to
`JsBaoClientOptions`: refused writes are handed back in `db3:write-refused`
with their code, as before.

### Added: `$notContains` in a db3's device queries; `$eqStrict` and point `$eq` in write conditions

A db3 query this client answers from its own copy now takes `$notContains`
(`f.tags.notContains("archived")`, or `["tags": ["$notContains": "archived"]]`)
in `find`, `count`, typed queries and `explain`, as the server's queries do:
it matches records whose set lacks the member, and records whose set is
absent, `null` or cleared, but no record holding a value that isn't a set.
It used to throw `Unsupported operator`.

A write's `condition` now takes `["done": ["$eqStrict": false]]` (a boolean
or a number, compared with its type, so `false` never matches `0`) and
`["at": ["$eq": ["lat": 1, "lng": 2]]]` (a point, compared by `lat` and
`lng`), as the JS client's do. In queries both answer as before: `$eqStrict`
throws `Unsupported operator`, and a point `$eq` matches no record.

### Changed: deprecation messages name the issue that removes them

The deprecation messages of the role-compatibility members (the typed group
calls, the collection `permission` fields and their kin) say they are removed
by #7034, the project that now removes the deprecated API, where they named
#4718. No member's deprecation changed.

### Deprecated: the group and collection document listings

`GroupsAPI.listDocuments(groupId:)` and `GroupsAPI.listDatabases(groupId:)`
are deprecated, as their by-type overloads already were: a group's databases
are listed by `GET groups/{groupId}/db3`. `CollectionsAPI.listDocuments(collectionId:options:)`
is deprecated: list a collection's databases with
`listDb3(collectionId:options:)`. `addDocument` and
`removeDocument` on `CollectionsAPI` are deprecated with no replacement. Each
still answers as before.
### Changed: the bucket blob object is production

`client.blobBuckets.blobs(_:)` and the `BucketBlobContext` members the JS
client ships as production are now `Stability: production` in Swift too:
`bucket`, `upload(data:options:)`, `uploadFile(data:options:)`, the three
`read(blobId:…)` overloads, `prefetch(blobIds:concurrency:)`,
`downloadUrl(blobId:disposition:)`, `downloadRequest(blobId:disposition:)`,
`uploadsAsync()`, `pauseUploadAsync(blobId:)`, `resumeUploadAsync(blobId:)`,
`pauseAllAsync()` and `resumeAllAsync()`. `getMetadataBatch`, `getSignedUrls`
and `evict` stay beta, as in JS. Signatures and behaviour are unchanged.

### Fixed: `TomlSchemaLoader` loads a type file that renames a field

`TomlSchemaLoader.load` now accepts `storedAs` on a field in strict mode and
applies it as a generated model does: the renamed field is keyed by its stored
name in `fields` and in unique constraints, `fieldNames` maps its current name
to the stored one, and `fieldNameTypes` names the file's db3 type. A misused
`storedAs` (not an identifier, reserved, `id`, or a name another field already
uses) throws `TomlSchemaLoaderError.invalidStoredAs` with js-bao's message,
strict or not. Before, strict mode refused any type file with a renamed field.
### Changed: blobs up to 100 MB, and `uploadSigned` sends the file's SHA-256

A database blob now takes up to 100 MB through `Db3BlobContext`, as a bucket
blob does. `uploadSigned(url:data:contentType:)` on `client.blobBuckets` and
`client.db3` now sends the base64 SHA-256 of the data in `X-Blob-Sha256`,
which a signed upload over 10 MB must carry; signatures and results are
unchanged. A blob over 10 MB is still read and not kept on the device.

### Added: blob reads that keep no copy, and `evict(blobIds:)`

`read(blobId:force:disposition:retainLocal:)` on `Db3BlobContext`,
`BucketBlobContext`, `DocumentBlobContext` and `AgentSessionAttachments` (each
`read` overload: bytes, `String`, `Decodable`) with `retainLocal: false`
returns the bytes and keeps no copy in memory. A copy already kept is still
used and is not removed; a call without `retainLocal` keeps its copy as before.

`evict(blobIds:)` (beta) on `Db3BlobContext`, `BucketBlobContext` and
`DocumentBlobContext` removes the named blobs' copies and returns
`BlobEvictResult` (`evicted`, how many ids had a copy removed). It sends no
request and works offline; a blob whose upload to the context is queued or in
flight keeps its copy. An id of exactly `.` or `..` throws `.invalidArgument`
before anything is removed. Like the rest of the documents family,
`DocumentBlobContext.evict(blobIds:)` is deprecated; use it on
`client.db3.blobs(_:)` instead.
### Added: `signedUpload` on `Db3BlobContext.upload`

A signed-in member uploads the one blob of a slot a server function minted
naming them as `uploader` with
`client.db3.blobs(db3Id).upload(data:options:signedUpload:)` (also
`uploadFile(data:options:signedUpload:)`; beta). `Db3SignedUploadSlot`
(`token`, `blobId`, optional `contentType` and `filename`) decodes straight
from the mint's answer. The member needs no write access to the database. The
upload goes through the upload queue under the slot's `blobId`, with the same
offline, retry, restart and event behavior as any db3 upload, and the slot's
`contentType` and `filename` replace the options'. A slot with an empty token
or blob id, a blob id that is not a ULID, or one held on the device for
another target or other bytes throws `JsBaoError` `.invalidArgument` before
anything is stored.

### Added: `lastErrorCode` on `BlobUploadFailedEvent`

`BlobUploadFailedEvent.lastErrorCode` is the server's error code for the
failure (for example `SIGNED_UPLOAD_EXPIRED`), on every failed event; `nil`
for a network failure.
### Added: `ModelStringSetField.notContains(_:)`

A string-set token builds `$notContains`: `f.tags.notContains("archived")`
matches records whose set lacks the member, and records with no set. The
server's queries and write conditions answer it; a query this client answers
from its own copy throws `Unsupported operator` for it for now. Nothing
existing changes.

### Added: `HttpError.shareLimit`

A share, grant or add refused at one of the platform's sharing limits throws an
`HttpError` whose `serverCode` is `"SHARE_LIMIT"`. Its new `shareLimit` is a
`ShareLimitDetails` (`limit`, `max`, `count`), `nil` on every other error.
`ShareLimitName` names the five limits and carries any other name as itself,
and `JsBaoErrorCode.shareLimit` names the code. Nothing existing changes.
### Breaking: the flat bucket blob calls are removed

A bucket's blobs are uploaded, read, listed, deleted and shared through the
object `client.blobBuckets.blobs(_:)` returns. The seven flat funcs on
`BlobBucketsAPI` that did the same are gone:

| Removed | Use instead |
| --- | --- |
| `upload(bucketIdOrKey:data:filename:contentType:tags:blobId:)` | `blobs(bucket).upload(data:options:)`, with `BucketBlobUploadOptions(filename:contentType:tags:blobId:)` |
| `download(bucketIdOrKey:blobId:)` | `blobs(bucket).read(blobId:)` |
| `list(bucketIdOrKey:cursor:limit:)` | `blobs(bucket).list(limit:cursor:)` |
| `getMetadata(bucketIdOrKey:blobId:)` | `blobs(bucket).get(blobId:)` |
| `delete(bucketIdOrKey:blobId:)` | `blobs(bucket).delete(blobId:)` |
| `delete(bucketIdOrKey:blobIds:)` | `blobs(bucket).deleteBatch(blobIds:)` |
| `getSignedUrl(bucketIdOrKey:blobId:expiresInSeconds:)` | `blobs(bucket).getSignedUrls(blobIds: [blobId], expiresInSeconds:)` |

`BlobSignedUrlResult`, which only `getSignedUrl` returned, is removed.
`BucketBlobInfo`, `BucketBlobListResult`, `BatchBlobDeleteResult` and
`BlobDeletedResult` stay. `BlobBucketsAPI(transport:)` and
`uploadSigned(url:data:contentType:)` are unchanged. The calls on buckets
themselves (`createBucket`, `listBuckets`, `getBucket`, `updateBucket`,
`deleteBucket`) stay but are deprecated, as "the calls on buckets themselves on
`client.blobBuckets`" above says.

What changes in the answers:

- `upload(data:options:)` returns `BlobUploadResult` (`blobId`, `numBytes`,
  `contentType`, `bytesTransferred`), not the stored `BucketBlobInfo`: call
  `get(blobId:)` for that. Offline it queues the upload and sends it once the
  network is back, where the flat call threw. A `blobId` that is not a ULID
  throws `JsBaoError` `.invalidArgument` before anything is sent.
- `read(blobId:)` serves a copy kept in this process before asking the
  server.
- `delete(blobId:)` returns `BlobDeleteResult`.
- `getSignedUrls` signs up to 100 ids in one call and returns
  `BlobSignedUrlsResult` (`items`, `missing`, `expiresAt`,
  `expiresInSeconds`). An id with no blob comes back in `missing` instead of
  throwing, and an expiry outside the allowed range is refused instead of
  clamped.

The flat calls were marked production. On the bucket object, `list`, `get`,
`delete` and `deleteBatch` are production, but `blobs(_:)`, `upload` and
`read` are beta.

```swift
let blobs = client.blobBuckets.blobs("avatars")
let uploaded = try await blobs.upload(data: png, options: BucketBlobUploadOptions(filename: "me.png", contentType: "image/png"))
let bytes = try await blobs.read(blobId: uploaded.blobId)
let signed = try await blobs.getSignedUrls(blobIds: [uploaded.blobId], expiresInSeconds: 600)
```

### Deprecated: `RuleSetsAPI` names no replacement file

No rule set is evaluated: a stored rule set decides no access. Every
`RuleSetsAPI` method stays deprecated, and its deprecation message now names
what to use instead: roles on groups and collections, a database type's
`create` setting, and a server function's `authorize`.

### Breaking: an `analytics` rule set is refused

`RuleSetsAPI.create(params:)` with resource type `analytics`, and
`update(ruleSetId:params:)` or `test(ruleSetId:data:)` of a stored analytics
rule set, throw with code `ANALYTICS_RULE_SET_RETIRED`. A stored one can still
be listed, read and deleted.
### Added: `uploadSigned` on `client.blobBuckets` and `client.db3`

An app uploads a file to a signed upload URL a server function minted with
`client.blobBuckets.uploadSigned(url:data:contentType:)` (a bucket's URL,
returns `BucketSignedUploadResult`) or
`client.db3.uploadSigned(url:data:contentType:)` (a database's URL, returns
`Db3SignedUploadResult`), both beta. Each sends one request with no
`Authorization` header, with or without a session. It is never queued:
offline it throws `JsBaoError` `.offline` and sends nothing, so the URL stays
usable. The bucket method throws `.invalidArgument` for a database's URL
before sending; a string that is not an absolute http(s) URL throws
`.invalidArgument` too. A refusal throws `HttpError` with the server's status
and code; a request that never reaches the server throws `JsBaoNetworkError`.

```swift
let uploaded = try await client.blobBuckets.uploadSigned(url: url, data: png)
```
### Added: the offline write deadline for db3 copies (beta); writes past it are refused by default

`Db3State.offlineWrites` and `Db3StoredEntry.offlineWrites`
(`Db3OfflineWrites`: `deadline`, `expired`) report, while the db3 is not
`live`, the time after which the server may refuse the copy's offline writes,
as the server last gave it to this device, kept across restarts.
`Db3WriteDeadlineEvent` (`.db3WriteDeadline`, and
`Db3SubscriptionEvent.writeDeadline` on the db3's subscriptions) fires once
with `.approaching` when the time left reaches
`JsBaoClientOptions.offlineWriteDeadlineLead` (default 24 hours) and once with
`.expired` when it passes.

**Behavior change:** past the deadline, a new write to a copy that is not live
throws `.documentOfflineWindowExpired` (`details["scope"]` `"local"`,
`details["deadline"]`) and changes nothing on the device, where it used to
apply and be handed back at reconnect. Pass `offlineWriteDeadline: .report`
to keep the earlier behavior. `Db3SubscriptionEvent` gains a case, so an
exhaustive `switch` over it needs a `.writeDeadline` arm or a `default`. The
client declares record wire version 6.

### Removed: resource metadata for users, groups and collections

`client.resourceMetadata.get`, `set`, `list`, `delete`, `getBatch` and
`resolve` compile in no variant: the routes they call answer `404`. Store
per-user data as user properties, and group or collection data in a db3
database keyed by the group or collection id. Database metadata stays, through
four new methods: `getForDatabase(databaseId:category:)`,
`setForDatabase(databaseId:category:data:)`, `listForDatabase(databaseId:)` and
`deleteForDatabase(databaseId:category:)`. `initialMetadata` on a group or
collection create is refused with `400 RESOURCE_METADATA_REMOVED`.
### Removed: the admin API's workflow and script history routes

The admin API no longer serves the history reads of retired workflows and
scripts: `GET /admin/api/apps/{appId}/workflows` and
`GET /admin/api/apps/{appId}/scripts` with their item and config reads,
`GET /admin/api/apps/{appId}/step-runs/{runId}`,
`GET /admin/api/apps/{appId}/users/{userId}/workflow-runs` and
`POST /admin/api/llm/generate-evaluator-workflow` answer `404`. Read a function
run's steps with `GET /admin/api/apps/{appId}/functions/{functionId}/runs/{runId}/steps`.
No client member changes: the client never called these routes.

### Added: `getMetadataBatch(blobIds:)` and `list` with signed URLs on `BucketBlobContext` and `Db3BlobContext` (beta)

`getMetadataBatch(blobIds:)` reads up to 100 blobs' metadata in one request and
returns `BlobMetadataBatchResult` (`items`, `missing`). A new overload
`list(limit:cursor:signedUrls:expiresInSeconds:disposition:)` returns each item
with `signedUrl` and `signedUrlExpiresAt`; `BucketBlobInfo` and `BlobInfo` gain
both as optional fields. The existing `list(limit:cursor:)` is unchanged. Both
calls are one request each and never queued (offline they throw `.offline`).

Show blobs in your app through `read` or `BlobImage`; hand out a signed URL
only as a link to something without a session.
### Fixed: `ready()` throws the server's refusal of a db3 created on the device

A `Db3Subscription`'s `ready()` on a db3 whose local-first `client.db3.create`
the server refused (`DB3_CREATE_ROLE_REQUIRED` for a member under
`untypedDb3Create = "admins"`, for one) waited out its `readyTimeout` and threw
`DB3_READY_TIMEOUT`. It now throws a `JsBaoError` with the refusal's code and
the db3 in `details["db3Id"]` as soon as the refusal arrives, and a `ready()`
on a subscription made after the refusal throws it at once.

### Fixed: a signed-out app no longer comes back signed in after a relaunch

An app terminated soon after `logout()` could relaunch signed in, restored from
a refresh cookie the device had not yet deleted. `logout()` now records the
sign-out on the device before anything else and deletes the app's refresh
cookie itself, whether or not the server could be reached. A launch that finds
the record starts signed out without trying the cookie, and a request answered
401 during that launch does not sign the app in either. A sign-out made before
the client's storage is ready is recorded once it is. A launch that cannot read
the record also starts signed out, and keeps the stored session for a later
launch that can. The next sign-in, a token passed to `updateToken`, or a token
passed to the constructor clears the record, and a sign-in made while a launch
is clearing the old session keeps its own. Nothing changes for an app that has
not signed out.

### Fixed: no analytics event goes out under the next user to sign in

`logout()` now sends the signed-out user's pending analytics events while the
socket is still up, waiting up to 2 seconds, and then empties the queue. Events
it cannot send are stored for that user and go out at their next sign-in;
`logout(wipeLocal: true)` deletes them instead. Remove any flush you run before
`logout()`: it is no longer needed. When another user's token replaces the
signed-in user's, or the token is cleared and someone else signs in, the
previous user's buffered events are dropped and never sent or stored under the
new user.

Unsent events are now stored per user. Events an earlier build stored in the
single shared row are not restored: they name no user the client can trust.

`logout()` also no longer logs "close sweep did not drain" for db3s it is
about to release; the warning names only documents that stay open after the
logout.
### Breaking: one `failure` object on an invoke result and a run result

An invoked function and a settled run now report how they ended through the
same value, `failure: FunctionFailure?` (`kind`, `code`, `message`), which the
server answers. `kind` is `"failed"`, `"timeout"`, `"terminated"` or
`"denied"`; `code` is a platform code or the code your handler passed to
`fail(code)`; a completed call has no failure. This is an accepted breaking
change: the old fields are removed with nothing kept beside them.

```swift
func describe(_ outcome: some FunctionOutcome) -> String {
    if outcome.failure?.kind == "timeout" { return "timed out" }
    if let failure = outcome.failure { return "\(failure.code ?? ""): \(failure.message ?? "")" }
    return outcome.status
}
```

- `FunctionInvokeResult`, `FunctionResult<Output>`, `FunctionRunStatus` and
  `FunctionRunResult<Output>` gain `failure`, lose `error` / `errorCode`, and
  conform to the new `FunctionOutcome` protocol.
- All four decode a JSON `null` output and an absent one as `nil`, so an empty
  completion reads `status == "completed"` with `output == nil`
  (`FunctionInvokeResult.output` was `.null`).
- `FunctionRunInfo` gains `failure` (present on a listed run) and loses
  `errorMessage` / `errorCode`; `FunctionStartResult` loses `error` and gains
  `failure`. `FunctionRunError` is removed.
- A handler's `fail("ORDER_LOCKED", "x")` now reads code `ORDER_LOCKED` and
  message `x` on a run too. A `fail` value that contains `:`, is over 128
  bytes, or is a platform code reads `FUNCTION_THREW` with
  `<value>: <message>` on both paths.
- A failed call whose function answered no code now reads code
  `FUNCTION_THREW` through invoke (it read no code).
- A plain throw whose message leads with `FUNCTION_TIMEOUT:` or an `ENGINE_*`
  code now reads `kind: "failed"`, code `FUNCTION_THREW` on a run, as it
  already did through invoke.
- A failed, timed-out or denied log record whose text was withheld reads
  a `failure` with only `kind` (its `errorCode` and `errorMessage` were both `null`).

| Old | New |
| --- | --- |
| invoke `result.error` / `result.errorCode` | `result.failure?.message` / `result.failure?.code` |
| run `status.error?.message` / `.code` | `status.failure?.message` / `.code` |
| run `status.error?.name`, `.details` | removed |
| `run.errorMessage` / `run.errorCode` on a status read's run block | `status.failure?.message` / `status.failure?.code` |
| `run.errorMessage` / `run.errorCode` on a listing | `run.failure?.message` / `run.failure?.code` |
| `FunctionInvokeResult.output == .null` for an empty completion | `output == nil` |
| `status == "timeout"` (invoke) or code `FUNCTION_TIMEOUT` (run) | `failure?.kind == "timeout"` on both |

Update the server before taking this client: against an older server
`failure` reads `nil`.

### Added: signed read URLs from the bucket and db3 blob contexts (beta)

`client.blobBuckets.blobs(_:).getSignedUrls(blobIds:expiresInSeconds:disposition:)`
and `client.db3.blobs(_:).getSignedUrls(blobIds:expiresInSeconds:disposition:)`
mint, in one request, a URL for each of up to 100 blobs that downloads it with
no token until it expires. They answer `BlobSignedUrlsResult` (`items:
[BlobSignedUrl]`, `missing`, `expiresAt`, `expiresInSeconds`), with `items` in
the order asked and the ids with no blob in `missing`; `expiresInSeconds` is
sent only when given (30 to 86,400; 300 by default), and so is `disposition`.
The server checks every value, and a refusal throws `HttpError` with its
status and `serverCode` (`SIGNED_URL_OPTIONS_INVALID`, `403`, `404`). The
device guards stay: a bucket or db3 id of exactly `.` or `..` throws
`.invalidArgument`, and a db3 that lives only on this device throws
`.db3LocalOnly`, before any request. Offline the call throws `.offline` and
queues nothing, and the client keeps neither the URLs nor a blob loaded
through one.

### Changed: collection and group responses decode without the deprecated compatibility fields

The client now decodes a collection or group response that omits a deprecated
compatibility field, or sends `null` for it, instead of throwing. Calls such as
`client.collections.list()`, `listMembers(collectionId:)`,
`addMember(collectionId:params:)` and `client.groups.get(groupId:)` keep
working when the server stops sending these fields. Every field keeps its name
and type, so an app compiles unchanged, and a field the server sends reads as
sent. An absent field reads:

- `collectionType`: `"default"`.
- `groupType` and `addedBy`: `""`.
- A collection `permission`: the level for the row's `role` (`.reader` for
  viewer and contributor, `.readWrite` for editor, manager and owner; `.reader`
  with no role). `CollectionInfo.permission` stays `nil` on a row with no
  `role`.

Read `role` in place of these fields: they go away with the compatibility
layer.

### Added: the collections a db3 is in, `client.db3.listCollections(_:options:)` (beta)

`client.db3.listCollections(db3Id, options: PaginationOptions(limit:cursor:))`
answers one page of the collections a db3 belongs to as a
`PaginatedResult<Db3CollectionInfo>` (`collectionId`, `name`, `addedAt`,
`addedBy`). An app owner or admin sees every collection; any other member sees
the ones they are a direct member of. A member's page can be short or empty
while `hasMore` is true, so follow `nextCursor` until `hasMore` is false. It
waits for a pending create of the db3 first, as the other `client.db3` server
calls do. Use it in place of the deprecated
`client.collections.listCollectionsForDocument(documentId:options:)` for a db3.
### Added: geo queries on the device

A db3's geo index placed `.device` or `.both` is built in this client's copy
from the records it holds and kept on every write, sync and restart; a
local-only db3 registers one with `kind: .geo` over a field its model declares
`geo`. `$geoWithin` (`{ box: { minLat, maxLat, minLng, maxLng } }` or
`{ center: { lat, lng }, radiusMeters }`) and `$geoNear`
(`{ field, point, k?, maxDistanceMeters?, filter? }`, each row with
`_distance` in meters, nearest first) answer from it, online or not, through a
model's `query`, `count` and `aggregate`, the model-free records and include
filters, with the server's ids and distances. A generated model's geo field
takes `geoWithin(box:)` and `geoWithin(center:radiusMeters:)` (with the new
`GeoBox`), and `ModelFilter.geoNear(_:point:k:maxDistanceMeters:filter:)`
builds the `$geoNear` filter. `Db3LocalIndex` gains `skipped: Int?`: on a built
geo index, the records of its model in this copy that hold no point; the
existing initializer is unchanged and a second one takes `skipped`. A geo
filter on a field with no geo index in the copy is refused
`.queryIndexNotOnDevice` naming the model and field, a declined one
`.db3IndexDeclinedOnDevice`, an unbuilt one `.db3IndexPlacementUnsupported`;
one that reads more than 200,000 index entries `.queryGeoBudgetExceeded`; a
read over more than one db3, and a geo filter in a write's `condition`, are
refused too. The store converts to storage version 12 at its first open, and a
geo index an earlier build of this client skipped is built at the db3's next
open.

### Added: geo indexes

`client.db3.indexes.register(db3Id, Db3IndexRegistration(model: "Place", field: "location", kind: .geo))`
registers an index on a geo field, `idx_geo_<model>_<field>`, placed `.both`
when `on` is `nil`. `Db3Index` gains `skipped: Int?`: on a geo index the
server keeps (`.server` or `.both`), the records whose field holds no point,
an empty field included; `nil` on a geo index placed `.device` and on every
other kind. A geo index covers one field the model declares `geo` and takes no
`unique` or `name` (`DB3_INDEX_INVALID`); placed on the server over more
records than it builds one over in a request, it is refused
`DB3_INDEX_TOO_LARGE`. Placed `.device` or `.both`, this client builds the
index in its own copy of the db3 (see "Added: geo queries on the device").

### Breaking: kinds, field types, error codes and value types become extensible, and geo fields

This is a one-time source change. From this release on, a new index kind, field
type, error code or value type is additive in Swift: code that compiles now
keeps compiling when the next one arrives.

Four enums are now `RawRepresentable` structs with a static constant for every
former case, under the same name and with the same raw value:
`Db3IndexKind`, `PrimitiveFieldType`, `JsBaoErrorCode` and
`TomlSchemaLoaderError`. A raw value this client does not name is kept as
itself: an index listing holding a kind this client does not know decodes, a
device builds nothing for such an index and lists it in
`client.db3.indexes.skipped(_:)`, and a room refusal with a code this client
does not name reaches your app with that code.

`PrimitiveValue` and `DocumentRecordValue` gain one case,
`.other(type: String, json: JSONValue)`: the value of a field type the other
cases do not name, as its type name and its JSON. A field of a type this
client does not know reads as `.other` holding the stored JSON. `JSONValue` is
now `Hashable`.

What to change in your code:

- A `switch` over one of these six types needs a `default`:

  ```swift
  switch error.code {
  case .db3GeoInvalid: showLocationHint()
  case .offline: retryLater()
  default: report(error.code.rawValue)
  }
  ```

- `init(rawValue:)` of the four structs no longer returns an optional, so
  `if let code = JsBaoErrorCode(rawValue: text)` no longer compiles: write
  `let code = JsBaoErrorCode(rawValue: text)` and compare it with the constants.
- `TomlSchemaLoaderError` has no payload cases. Its raw value is the former
  case's name and its payload is in `details`, keyed by the former labels
  (`error.details["typeName"]`), with a file read failure's cause in
  `underlying`. Replace `if case .unknownFieldType(let model, _, _) = error`
  with `if error == .unknownFieldType { error.details["model"] }`. Its
  `description` is the sentence it printed before.

Comparing with `==`, matching a constant with `case` or `if case`, and reading
`rawValue` and `allCases` compile unchanged. `allCases` lists the constants
this client knows. A value prints as its raw value, so `"\(error.code)"` is
now `DOCUMENT_ENTRY_INVALID` where it was `documentEntryInvalid`.

Geo fields: a db3 type file declares `type = "geo"`; the field holds `null` or
one point, `{ lat, lng }` in degrees. Write and read it as `GeoPoint`:
`DocumentRecordValue.geoPoint(_:)` and `PrimitiveValue.geoPoint(_:)` build the
value, and `geoPoint` on a value or a row's `JSONValue` reads it.
`swift-bao-codegen` declares a geo field as `GeoPoint` with a
`_GeoFieldToken` that takes `exists`. A value that is not a point, an
increment and a string-set change of the field are refused before anything is
sent with `.db3GeoInvalid`; also new are `.queryGeoBudgetExceeded` and
`.geoFieldDb3Only`, and `Db3IndexKind.geo` and `PrimitiveFieldType.geo`.
`TomlSchemaLoader` refuses a geo field outside a db3 type file
(`.geoFieldOutsideDb3Type`), an option a point does not take
(`.invalidGeoField`) and a unique constraint naming one
(`.geoInUniqueConstraint`). If a file also imports Firebase, which declares
its own `GeoPoint`, write `JsBaoClient.GeoPoint`.

The bundled SQLite (`JsBaoSQLite`) is built with `SQLITE_ENABLE_RTREE`; the
SQLite release and every other option are unchanged.

Adopt geo fields in an app only once every client it ships runs this release:
the Swift client on the mirror branch at or after this entry, and
js-bao-wss-client 3.5.1 or later. An earlier Swift client fails to decode an
index listing that holds a geo index and refuses a point as an object.

### Added: `client.collections.listDb3(collectionId:options:)`

Lists a collection's db3s a page at a time, as
`GET /collections/{collectionId}/db3` answers them: live db3s only, each a
`CollectionDb3Info` (the db3's row, decoded as `Db3Info` decodes it, plus the
caller's `permission`, `collectionId`, `addedAt` and `addedBy`). Page with
`PaginationOptions(limit:cursor:)` and follow `nextCursor` until `hasMore` is
false. A caller who may not see the collection gets `HttpError` 404. Mirrors
the JS client's `client.collections.listDb3`. `Db3Info` is unchanged.

### Added: a bucket's blobs as an object, `client.blobBuckets.blobs(_:)` (beta)

`client.blobBuckets.blobs(bucketIdOrKey)` returns a `BucketBlobContext` with
the methods of `client.db3.blobs(_:)`: `upload(data:options:)` and
`uploadFile` (`BucketBlobUploadOptions`: `filename`, `contentType`, `tags`,
`blobId`, `retainLocal`), `list(limit:cursor:)`, `get(blobId:)`, the three
`read` forms, `prefetch(blobIds:)`, `delete(blobId:)`, `deleteBatch(blobIds:)`,
`downloadUrl(blobId:disposition:)`, `downloadRequest(blobId:disposition:)` and
the upload queue (`uploadsAsync`, `pauseUploadAsync`, `resumeUploadAsync`,
`pauseAllAsync`, `resumeAllAsync`). Uploads join the client's queue: offline or
unreachable, an upload is stored, queued and answered with
`bytesTransferred == 0`, and the queue survives a restart. A `blobId` the
caller names is checked as a ULID on the device, waits for this user's stored
uploads to be restored (`.unavailable` when they cannot be read), and is
refused with `.invalidArgument` when it is already held here for another
target, other bytes or another user. As for db3 paths, a bucket or blob id
of exactly `.` or `..` throws `.invalidArgument` before any request
(`downloadUrl` answers an empty string for one): URL parsing would turn
`blob-buckets/<bucket>/blobs/..` into the route that deletes the bucket. The
flat calls on `client.blobBuckets` are unchanged.

### Added: `BlobImage` shows a bucket blob

`BlobImage(client.blobBuckets.blobs(bucket), blobId:)`, in the same three
forms as for a db3's blobs.

### Changed: db3 blob copies follow the cache rules

A db3 or bucket blob's local copy is now served only to the user it was kept
under (a second user in the same process downloads it again). A copy
confirmed less than 30 minutes ago is served with no request; an older one is
checked by the read that finds it while online: `304` keeps it, `403` or
`404` removes every copy of the blob and the read throws, `200` replaces it,
and a check that cannot decide (network error, `401`, `429`, `5xx`) serves the
copy as it is. While no session token is held an older copy is also served
as it is, with no request, because a bucket answers a request with no token
`403`. A blob over 10 MB is returned and not kept, and `prefetch` skips it. A
db3's copies are removed when the db3 is gone or evicted.

### Changed: a db3 blob upload answered 409 is not retried

A db3 blob upload answered `409` (other bytes are already stored under the
id) is now terminal, as a bucket upload's is: the first attempt throws the
`HttpError` and queues nothing, and a queued attempt is dropped with one
`blobs:upload-failed` event, `willRetry: false`. It used to be retried for
ever. Upload the bytes under a new id. Document blob uploads are unchanged.

### Changed: a db3 or bucket blob read belongs to the user who called it

A db3 or bucket `read` or `prefetch` belongs to the user signed in when it is
called. Once another user is signed in, `read` sends nothing and throws
`JsBaoError` `.blobReadIdentityChanged` (`BLOB_READ_IDENTITY_CHANGED`, the JS
client's code), and `prefetch` requests none of its remaining blobs. A
download already sent returns its bytes to its caller and keeps no copy. Before,
the read was sent with the new user's token. Read again as the new user.
### Added: a typed token for a `vector` field

A generated model's `fields` now carries a token for each `vector` field,
which takes `exists` and nothing else, as a JSON field's does:

```swift
let withEmbedding = try NoteRecord.query(where: NoteRecord.fields.embedding.exists())
```

It builds `["embedding": ["$exists": true]]`. Nearest-neighbour search is
still a `$near` filter, written with `ModelFilter(unchecked:)`. Regenerate your
models with `swift-bao-codegen` to get the token; models generated before keep
compiling.

### Added: agent session timings

`AgentSessionStepRecord` carries `dispatchMs`, `authorizeMs` and `handlerMs`,
which split a `tool_call` step's `durationMs` (a task tool's step carries
`dispatchMs` for its start), and `AgentSessionRecord` carries the create's
`createTotalMs`, `createResolveMs`, `createDb3Ms`, `createBindMs` and
`createRowsMs`. All are optional and `nil` on rows written before.
### Breaking: a batch read `query` takes a `projection`

`Db3BatchReadOperation.query` and `Db3BatchOperation.query` take
`projection: [String: Int]? = nil`, the fields each record answers: `1`s
answer only those fields plus `id` and `type`, `0`s every field but those.

```swift
let answer = try await client.db3.batchRead(db3Id, [
    .query(model: "Task", filter: ["done": false], projection: ["title": 1, "done": 1]),
])
```

A call that builds the op compiles unchanged. A `switch` that binds the
associated values of `Db3BatchReadOperation.query` now binds seven, the last
the projection: add a binding (`case let .query(model, filter, sort, limit,
cursor, include, _)`).
### Changed (breaking): db3 tags follow one rule, and db3 paths refuse `.` and `..` (beta)

A db3 tag is 1 to 48 characters, each one of `A-Z`, `a-z`, `0-9`, `_` and
`-`, taken exactly as given, and is not `__ROOT_TAG__`. `client.db3.create`
(both overloads, `localOnly: true` included) and `getOrCreateWithAlias` throw
`.invalidArgument` (`details["tag"]`) for any other tag before any request;
the server answers a db3 add or create carrying one `400 INVALID_TAG`. Tags a
db3 already carries still read, list and filter.

Every `client.db3` call, the db3 blob context and the index-model calls throw
`.invalidArgument` (`details["parameter"]`) when an id, name or key is exactly
`.` or `..`, before any request, queued upload or cache change: as a path
segment it would reach another route. `Db3BlobContext.downloadUrl(blobId:…)`
now `throws`, and `Db3BlobContext.prefetch(blobIds:concurrency:)` is now
`async throws`, so a call to either needs `try`.

Migration: add `try` before `downloadUrl` and before `prefetch` on a db3 blob
context; rename a tag that breaks the rule (remove it, then add the new one).
Document tags are unchanged.
### Fixed: every change of user rebinds the local storage

A process launched with one user's session, signed out and signed in as
another user, used to keep its storage bound to the first user, so every
`client.db3.subscribe(...).available()` of the new user waited until a
relaunch. The client now rebinds its user-scoped storage itself on every
token change that switches the user, as the JS client does: an interactive
sign-in (`otpVerify`, `magicLinkVerify`, passkey, OAuth and Apple sign-in,
`handleSignInCallback`), `updateToken(_:cause:)` and a sign-out alike.

- The interactive sign-ins return once the rebind ran, so a subscription made
  right after one is the new user's, also when the sign-in lands while the
  client is still starting.
- After `updateToken` of another user, a db3 subscription made right away is
  the new user's: it opens once the rebind ran. This holds also on a client
  started signed out, and while that client is still starting. The
  subscriptions made before the change end with `DB3_DISPOSED`
  (`identity-changed`), as before.
- A token cleared other than by `logout()` (`updateToken(nil)` whatever cause
  it names, a rejected refresh) releases the previous user's db3s, as
  `logout()` does.
- Users changing in quick succession (A, then B, then C) leave the storage
  bound to the latest user: the rebinds run in order, and an older one never
  binds its user over a newer one's.
- `rebindUserScopedStorage()` is no longer needed. Calling it is harmless: it
  waits for the rebind in progress and does nothing more.
### Added: delete or patch the db3 records matching a filter

`client.db3.deleteWhere(_:model:filter:limit:cursor:requestId:)` deletes the
records of one model that match a query filter, and
`client.db3.patchWhere(_:model:filter:data:limit:cursor:requestId:)` merges
one `data` object into them, in beta. Each call changes up to `limit` records
(1,000 by default and at most) in id order as one write, under the rules a
single write meets, and answers a `Db3WriteWhereResult` with `changed`,
`hasMore` and a `nextCursor` to pass back as `cursor`. A page whose write would
pass 1 MiB is cut short with `cutBy == "entryBytes"`, and one whose stored
records would pass 16 MiB with `cutBy == "rowBytes"`.

```swift
var cursor: String?
repeat {
    let page = try await client.db3.deleteWhere(db3Id, model: "Txn", filter: ["accountId": .string(accountId)], cursor: cursor)
    cursor = page.nextCursor
} while cursor != nil
```

### Breaking: a field with a default is non-optional in generated models

A `string`, `number`, `boolean`, `date` or `id` field that declares a literal
`default` is now a non-optional property, and every read answers the default
where the stored record has no value of the field's kind:

```toml
[models.institution.fields.disconnectPending]
type = "boolean"
default = false
```

```swift
let pending: Bool = institution.disconnectPending   // was Bool?
```

- `init?(record:)`, `init?(row:)` and `init(from:)` read the default when the
  record or the JSON lacks the field, holds `null`, or holds a value of another
  kind (`"5"` in a number field, `1` in a boolean field, a string that is not
  an ISO date in a date field). The kind is judged as stored, before any
  conversion, so a stored `1` in a boolean field that used to read `true` on
  a db3 now reads the default. On a Y.Map document a stored `0` or `1` in a
  boolean field still reads `false` or `true`, and any other number reads the
  default. A query row reads as its record does: a Y.Map row lists, under
  `_meta_stored`, a stored value its columns hold converted (another number
  in a boolean field, an epoch number in a date field). `init(from:)` no
  longer throws for such a field.
- The read stores nothing. A stored `null` stays `null`, and a filter on the
  default (`{ done: false }`) still does not match a record that only reads it.
- A field without a default, a generator default (`"$now"`), a string default
  that starts with `$` (an escaped `"$$..."` included), a string set's default
  and a JSON field keep their optional types and reads.
- A ref'd field with a default has a non-optional `<field>Raw`. Its typed
  accessor stays optional, and assigning `nil` to it leaves the value as it is.
- Both initializers keep the parameter as `T? = nil`. Leaving it out, or
  passing `nil`, stores the default, and a create saved from that value writes
  it.
- A `date` default is read whole, as the web client and the server read it:
  `"2026-04-05 13:14:15Z"` is that instant, no longer midnight, and a default
  with text after its date (`"2026-04-05 1:00 PM"`) is no date literal, so
  its field stays optional.

#### Migrating

- **Unwraps stop compiling.** `if let`, `guard let`, `!` and `?.` on such a
  property are compile errors, and `??` warns. Drop them:
  `institution.baseCurrency ?? "USD"` becomes `institution.baseCurrency`.
- **Assigning `nil` stops compiling.** A typed write can no longer store
  `null` in such a field. Write the default, or a value, instead. The
  record's `subscript` (`record["field"] = nil`) still stores `null`, which
  reads as the default.
- **A default the model supplied is never written over a record.** When a
  value was read without the field, decoded from JSON that lacked it, or built
  with the parameter left out, saving it over an existing record leaves that
  record's stored value as it was. The model lists such fields in
  `_suppliedDefaults`, and `primitiveValues()` leaves them out, a required
  field included, so `save(in:upsertOn:)` on a unique key the model supplied
  is refused as a missing key instead of matching the record that holds the
  default. Assigning the field makes the value yours. `markAllChanged()` is an explicit whole-record
  write, so it writes every field the value carries, a supplied default
  included.
- **Clear a field in two steps.** A build generated while a field had a
  default does not build records (`init?(record:)` and `init?(row:)` answer
  `nil`) from a db3 that holds a clear of that field. The server refuses a
  push that clears a field with a default (`cleared-field-defaulted`). Push
  the field without its `default`, ship the build generated from that, and
  only then clear it.

### Breaking: permission levels in results are enums

A result that carried a permission level as `String` now reads it as an enum
with the levels the server sends, and an `.unknown` case that keeps a level this
client does not know instead of failing the decode:

```swift
for grant in try await client.documents.listGroupPermissions(documentId: documentId) {
    switch grant.permission {
    case .readWrite: print("\(grant.groupId) can edit")
    case .reader: print("\(grant.groupId) can read")
    case .unknown(let level): print("\(grant.groupId) holds \(level)")
    }
}
```

- `DocumentGrantLevel` (`.readWrite`, `.reader`): `DocumentGroupPermissionEntry`,
  `DirectPermissionGrant`, `DeferredPermissionGrant`, `PendingInvitationEntry`,
  `DeferredDocumentGrant` and `DocumentAccessRequest.requestedPermission` /
  `grantedPermission`.
- `DocumentAccessLevel` (`.owner`, `.readWrite`, `.reader`):
  `GroupDocumentInfo.permission`, now optional because the server can send
  `null`; `DocumentInfo.permission`, `DocumentPermissionEntry.permission` and
  `DocumentAccessResult.permission` and `Db3Info.permission` (what `db3.get`
  and `db3.listMine` answer), which were `DocumentPermission` (so they no
  longer list `.admin`); and `CollectionDocumentInfo.permission`, as
  `CollectionDocumentPermission` is now an alias of `DocumentAccessLevel`.
- `DocumentLinkAccessLevel` (`.reader`, `.readWrite`) and the deprecated
  `CollectionPermission` (`.reader`, `.readWrite`) gain the `.unknown` case, so
  `DocumentInfo.linkAccess`, `LinkAccessResult.linkAccess` and the collection
  results that carry `CollectionPermission` keep an unknown level too. Their
  `init(rawValue:)` no longer returns an optional.
- `DatabaseAccessLevel` (`.owner`, `.manager`): `GroupDatabaseInfo.permission`.
- `CollectionAccessLevel` (`.reader`, `.readWrite`): the deprecated `permission`
  of `CollectionGroupPermissionInfo`, `CollectionMemberInfo`,
  `CollectionGroupMemberAdd` and `CollectionMemberEntry`.

Read `.rawValue` for the wire string. `DocumentPermission.admin` and
`Db3Permission.admin` are deprecated: no answer or event sends `admin`, and a
db3 whose cached level is `admin` reports `.owner`.
### Added: a db3 JSON field can be a list (beta)

A db3 field may `ref` a `schemas/` list def (`type = "array"`), and the record
stores the array itself as canonical JSON text (`["a","b"]`), with no wrapper
object. `primitive functions codegen --lang swift` declares the def's type as a
Swift array (`[String]`, or `[Address]` for items that ref an object def), and
`swift-bao-codegen` types the model's property by it. A save validates the
value against the def and throws `Db3JSONValueError` with kind `.schema` at
the item's path (`value[1]`) when it does not match; a list def's binding
refuses a value whose root is not an array with kind `.root`. Stored text
whose root is not the def's kind reads `nil`, is logged once, and stays in
`<field>Raw`. An app build older than this release reads a list field as
`nil`.

### Added: a db3 JSON field can be a map with typed values (beta)

A `schemas/` def a db3 field refs may give `additionalProperties` a schema,
such as `additionalProperties = { type = "number" }`. `primitive functions
codegen --lang swift` declares the def's type as a dictionary
(`[String: Double]`), or, beside declared `properties`, as a struct whose
catch-all holds values of that type; a key `required` names that
`properties` does not declare is a stored property of the value type. A save
validates every undeclared key's value against the schema and throws
`Db3JSONValueError` with kind `.schema` at `value.<key>` when it does not
match.
### Added: db3 blob batch delete and uploader in metadata (beta)

`client.db3.blobs(db3Id).deleteBatch(blobIds:)` deletes up to 500 of a db3's
blobs in one request and returns the new `Db3BlobBatchDeleteResult`
(`deleted`, `blobIds`, `db3Id`). An id that is not a blob of the db3 is skipped
and counted. Once the server accepts, a named upload queued for this db3 is
cancelled and this db3's local copy of each id goes; a refused batch throws and
changes nothing on the device.

`client.db3.blobs(db3Id).delete(blobId:)` now cancels only an upload of the id
queued for this db3, as the batch does. An upload of the id queued for another
db3 stays queued; before, it was cancelled too.

`BlobInfo` gains three optional fields: `createdBy` (the uploading member's
user id; `nil` for a signed upload and for a document blob), `etag` (the tag
the blob's download answers; `nil` for a document blob) and `status`.
### Added: `client.db3.parallel(_:)` sends several db3 requests in one call (beta)

`client.db3.parallel(_:)` sends up to 10 `.batch` and `.batchRead` requests,
each on a different db3, in one round trip. They are separate requests, not one
bigger batch: nothing is atomic or ordered between them, and each is authorized
and answered as its single call is. Each result carries its `status` and its
`answer`: `.batch`, `.batchRead`, or `.refused` with the error envelope, in its
place.

```swift
let response = try await client.db3.parallel([
    .batchRead(projects, [.query(model: "Project", limit: 20)]),
    .batch(me, [.create(model: "Visit", data: ["at": 1])]),
])
```

### Changed: `appVersion.onStatusChange` also fires on a policy change

The handler is now called whenever what the client reports changes: the
status, this platform's policy entry, or a server refusal. A raised `latest`
that keeps the status at `updateAvailable` now reaches the handler with
`.updateAvailable`, so a dismissed banner can come back for the newer version;
read `getPolicy()` in the handler for the entry. A handler that assumed each
call carries a different status from the last one should compare for itself.

After a server refusal that comes within 60 seconds of the previous one, the
client now waits 1 second before it refetches the policy (it was 5), doubling
to at most 60. After 60 seconds with no refusal, the next refusal refetches at
once.

### Added: typed local-only databases

- A db3 type whose file says `[type] allowLocalOnly = true` can type a db3
  that lives only on this device:
  `client.db3.create(title:type:localOnly: true)`. `swift-bao-codegen`
  embeds the type's declarations and their hash in
  `GeneratedModels.db3Types` (a new `PrimitiveDb3Types.LocalOnlyDeclarations`
  and a `DeclaredType(name:archived:localOnly:)` initializer), and
  `register(on:)` registers them. Nothing is sent; the answer and
  `stored()` carry `type`. A type the build carries no such declarations
  for is still refused `.localOnlyUnsupportedOption`; in a
  `--known-types-only` build an unknown or archived type is refused
  `.invalidArgument` (`unknown-type`) first. Codegen stops on an opted-in
  type file that declares a trigger, `autoPopulatedFields` or `timestamps`.
- Its writes, through generated models, transactions and `DocumentRecords`
  alike, are judged on the device by the declarations it holds, with the
  server's codes, at the commit; its constraints and declared indexes come
  from them.
- When a newer build opens it, the newer declarations are installed if they
  only add and its records pass them. Otherwise nothing is installed and
  `client.db3.state(id).error` is `DB3_TYPE_REFUSED` with `reasons`. An
  older build keeps the installed declarations. A build whose declarations
  diverged from them can read the db3, but its writes are refused
  `.db3TypeRefused` (`details["diverged"]`); so is every write to a copy
  whose declarations cannot be read (`details["unreadable"]`), until a build
  that declares its type opens it.
- When another client of the same store installs newer declarations, an
  already-open client judges its next write by them at the commit, and its
  next read leaves out the fields they clear. A write condition reads a
  cleared field as unset. No index of any kind is registered over a field
  the installed declarations clear (`.db3IndexInvalid`), and the db3's index
  list changes only in the same store transaction as the declarations it
  follows, so another client's install is never undone by an index change
  made under older ones.
- In a `knownTypesOnly` build, a typed local-only db3 whose type the build
  was not generated with is refused `DB3_TYPE_UNKNOWN_TO_CLIENT`, as a
  synced one is; `allowUnknownType` on subscribe opens it under its
  installed declarations.
- `JsBaoErrorCode` gains `.db3TypeRefused`; `Db3StateError` gains `reasons`
  (`[Db3TypeRefusalReason]`) and an initializer that takes them.
### Changed: a db3 batch carries up to 1000 operations

`client.db3.batch` and `batchRead` now take up to 1000 operations in one call,
where they took 100; past that the server refuses the call with
`BATCH_TOO_LARGE`. The writes between two reads are still one entry of at most
1 MiB of JSON, so a batch of larger records is refused first for its bytes,
with `DOCUMENT_ENTRY_TOO_LARGE` (413).

### Added: typed filters, sorts and aggregate rows on generated models

A model `swift-bao-codegen` writes now has `fields`, one token per field, and
conforms to `TypedQueryModel`, which adds labelled reads checked against the
model's fields:

```swift
let f = TaskRecord.fields
let due = try TaskRecord.query(
    where: .and([f.done.eq(false), f.dueDate.lt("2026-07-01")]),
    sort: [.asc(f.dueDate), .desc(f.priority)]
)
let category = f.category.group, hours = f.hours.sum()
for row in try TaskRecord.aggregate(groupBy: [category], operations: [hours]) {
    _ = (row[category], row[hours]) // String?, Double?
}
```

`query(where:)`, `queryPaged(where:)`, `queryOne(where:)`, `count(where:)` and
`aggregate(groupBy:operations:)` build the same `DocumentFilter`, `sortOrder`
and `AggregateOptions` the hand-written forms do. A field the model does not
have, an operand of the wrong type or an operator the field's kind does not
take fails to compile. A string set token matches members: `contains`, `all`
and `size`, a count or comparisons (`f.tags.size(.gte(1), .lt(3))`).
`ModelFilter(unchecked:)` wraps a `DocumentFilter` the tokens cannot say. The `DocumentFilter` reads and `aggregate(_:)` are
unchanged, and models generated before this change keep compiling. Regenerate
with this package's `swift-bao-codegen` to get the tokens.

A model named like a token type (`ModelIdField`) still generates and compiles.
`swift-bao-codegen` now refuses a model whose Swift name is `TypedQueryModel`,
`PrimitiveModel` or `PrimitiveRowDecodable`: those are protocols every
generated model conforms to, so the model would shadow them. Such a model
already failed to compile under the last two names. Rename it with
`class_name`.

### Breaking: bucket blobs take the database-blob upload and download contract

`BlobBucketsAPI.upload` takes `blobId: String? = nil` and stores the blob under
that id, a ULID, or one it mints. It sends the bytes' size and SHA-256, so
uploading the same bytes under an id again stores nothing new and answers
`bytesTransferred == 0`; other bytes under the id throw `HttpError` 409, and an
id that is not a ULID 400.

```swift
let info = try await client.blobBuckets.upload(
    bucketIdOrKey: "avatars", data: data, filename: "alice.jpg",
    contentType: "image/jpeg", blobId: blobId
)
```

`BucketBlobInfo.uploaded` is now `BucketBlobInfo.createdAt`, and the upload's
answer carries `bytesTransferred`. `getMetadata` and `download` keep their
signatures. A bucket download is inline only for images other than SVG, audio
and video, and a signed URL opens only the blob it was minted for.
### Changed: a run's `slice.lastResetCause` can read `"storage-reset"`

When the task runtime's own storage is reset under a run, so that a step is
rejected before its body runs, the platform now counts it as a reset and keeps the run open for the runtime to resume, rather
than settling it `failed`. The run's `slice.resets` counts it and
`slice.lastResetCause` reads `"storage-reset"`. The field stays a plain string.

### Breaking: a blob bucket's access is one of four presets

A bucket no longer takes a rule set. `BlobBucketPreset` has no `.custom` case,
and `BlobBucketInfo`, `CreateBlobBucketParams` and `UpdateBlobBucketParams`
have no `ruleSetId` (the `ruleSetId:` initializer arguments are gone). The
server refuses a create or update that sends a rule set with a 400 naming the
presets.

`BlobBucketInfo.convertedFromRuleSet` is `true` for a bucket that had a rule
set; it is served as `.adminOnly` until `updateBucket` names a preset, which
clears the mark. For access a preset cannot express, make the bucket
`.adminOnly` and have a server function return read URLs from
`ctx.api.blobBuckets.getSignedUrls`.
### Fixed: a sent message no longer shows twice in an agent session view

`view.messages` used to hold a sent message twice, its `.pending` entry and its
synced row, from the moment the row synced until `send` returned. Now the
pending entry leaves in the same change that brings the row in, so every change
notification shows one entry per send. Another member's row with the same
`clientMessageId` still never removes your entry.
A send refused as a reuse of a `clientMessageId` (`AGENT_CLIENT_ID_CONFLICT`)
stays `failed`, even when the earlier message's row syncs around the refusal.
### Added: known db3 types (beta)

`swift-bao-codegen --known-types-only` adds `GeneratedModels.db3Types`, which
`GeneratedModels.register(on:)` registers through the new
`JsBaoClient.registerDb3Types(_:)` (a `PrimitiveDb3Types`). The client then
refuses to create a db3 of a type the build was not generated with, or one
archived in it (`.invalidArgument`, `details["reason"]` `unknown-type`), and to
open one (`.db3TypeUnknownToClient`). A new `create(…, allowUnknownType:)`
overload and an `allowUnknownType` property on
`Db3GetOrCreateWithAliasOptions` and `Db3SubscribeOptions` let a db3 through.
`Db3StoredEntry` and `listMine` rows of such a type carry `knownType == false`.
Nothing changes without the flag; no existing initializer or method changed.

The SwiftPM codegen plugin passes the flag when the target's `bao-codegen.json`
says `"knownTypesOnly": true` beside its `input` or `inputs`; a value other
than `true` or `false` fails the build naming the file. A stored copy of an
unknown type that the client bound from the device before
`registerDb3Types(_:)` ran is unbound when it runs, so it is not readable
under the registered build.

### Breaking: an illegal app version stops construction

`JsBaoClient(options:)` now reads the app's version from the bundle's
`CFBundleShortVersionString` and its platform from the OS (`ios` or `macos`),
and stops with a precondition failure, naming the value, when either is not
legal. A version is one to three dot-separated numbers of one to six digits,
such as `1.4` or `2.0.1`; a platform is a lowercase letter followed by up to 31
lowercase letters, digits or hyphens. A bundle whose
`CFBundleShortVersionString` is present but empty, or reads like `1.0-beta`,
stops here after the update. A bundle with no `CFBundleShortVersionString` at
all reports no version.

Fix: set `MARKETING_VERSION` to a legal version, or pass one as
`JsBaoClientOptions(appVersion:)`, which replaces the bundle's and skips its
check. The `appVersion` and `platform` options are checked the same way. The
initialiser's signature does not change.

### Added: `client.appVersion` (beta)

`client.appVersion` reports the version and platform this copy of the app
sends, and its status against the app's version policy (`[clients.<platform>]`
in `app.toml`): `getStatus()`, `getPolicy()`, `refresh()` and
`onStatusChange(_:)`, with the new `AppVersionStatus` and
`ClientPlatformVersions` types. Nothing is fetched until the first ask; after
it, the client refetches shortly after a reconnect (a random wait of up to 30
seconds, so clients that reconnect together do not all fetch at once), on
return to the foreground and hourly, and keeps the last policy for offline use. Every app-API request carries the
`X-Primitive-App-Version` and `X-Primitive-App-Platform` headers, the socket
URL carries the same two names, and analytics events carry the version as
`app_version` (`setAnalyticsAppVersionOverrideAsync` still wins). An HTTP 426
with code `CLIENT_UPDATE_REQUIRED`, or a socket close with code 4426, sets
`updateRequired` at once and holds the client's own reconnects until a later
fetch moves the status; `connect()`, `setShouldConnect(true)` and
`forceReconnectAsync()` still connect.

### Added: `JsBaoClient.resolveBackend` (beta)

`JsBaoClient.resolveBackend(options:timeout:)` reads the app's backend overrides
(`[[clients.<platform>.backendOverrides]]` in `app.toml`) before a client
exists and answers a `ResolvedBackend`: the `appId`, `apiUrl` and `wsUrl` to
construct the client with, whether they came from an override (`overridden`),
and whether the decision came from a fresh read, the stored policy or the
build's own values (`source`: `.fresh`, `.stored`, `.build`).

```swift
let backend = await JsBaoClient.resolveBackend(options: options)
let client = JsBaoClient(options: backend.applied(to: options))
```

- Pass the build's own options. The call sends one unauthenticated request to
  the home app's `settings/client-versions`, never throws, and waits at most
  `timeout` seconds (10 by default).
- `applied(to:)` replaces the three backend values and keeps every other
  option, except that an overridden answer drops `token`: sessions do not
  follow an override. With an explicit `.sqlite(directory: path)`, an
  overridden answer also gets a SQLite file of its own,
  `<path>.<target app id>.sqlite`, because one file holds one session whatever
  the app id. Every character of the app id other than a lower-case letter, a
  digit, `-` or `_` is percent-encoded in that name, so two app ids that differ
  only in letter case never share a file. The default `.sqlite()` is one file per app id, except that a
  target app id that is not a plain name (letters, digits, `-`, `_`) or is the
  home app's in other letter case, such as `./<home id>`, gets
  `<home database file>.<target app id>.sqlite`, so it can never open the home
  app's file. A session the target app's store already holds is
  restored as usual; otherwise sign in, or, after
  `await client.waitForStorageReady()`, call `client.updateToken(_:)` with a
  token for the target app (a token given before the stored session is
  restored can be replaced by it).
- The resolver keeps the home policy and the targets this copy was sent to in
  `<database file>.backend-resolver.json` beside the client's SQLite file
  (nothing with `.memory` storage). The client never reads that file.
- Each call logs one line at every `logLevel` but `.none`:
  `[resolveBackend] home=<id> version=<v> platform=<p> appId=<id> apiUrl=<url> overridden=<bool> source=<fresh|stored|build>`.
- Write an override `apiUrl` in canonical form, root slash included:
  `apiUrl = "https://api.example.com/"`. `primitive config push` and
  `PUT settings` refuse any other spelling and name the form to write. The
  answer's `apiUrl` drops trailing slashes, and its `wsUrl` is that URL with
  `wss` for `https` (or `ws` for `http`).

A platform whose `[clients.<platform>]` table holds only `backendOverrides` now
reads as no table in `client.appVersion` (`.unknown`, `getPolicy()` returns
`nil`), and adding, changing or removing an override never calls a status
listener.

### Added: `client.db3.cancelPendingCreate(_:evictLocal:)` (beta)

`client.db3.cancelPendingCreate(db3Id, evictLocal:)` cancels a db3's pending
create on this device: the db3 is no longer pending, and neither a retry nor a
reconnect commits it. Nothing is sent, so it works offline, and a db3 already
on the server is left as it is. Use it in place of the deprecated
`client.cancelPendingCreate(_:evictLocal:)`.

### Added: `client.db3.commitCreate(_:)` (beta)

`client.db3.commitCreate(db3Id)` commits a db3's pending create now and
answers a `Db3CommitResult`: `created` once the server has it, `refused` with
the server's `reason` for a refusal, or `reason` `"not_pending"` when nothing
is pending, with nothing sent. A refused create is tried again, and a commit
already out is joined; a transient failure throws and the client keeps
retrying. Use it in place of the deprecated
`client.commitOfflineCreate(documentId:onExists:)`.

Both members wait for the client's storage setup before they decide, so a
pending create stored in an earlier session counts right after start-up: it is
cancelled, or committed, never answered as not pending.

### Deprecated: the client members that work only on a document

Every `JsBaoClient` member that works only on a (non-db3) document is now
`@available(*, deprecated)`, and its message names the member to use instead,
or says why none applies. Each keeps working until a later removal project:

- `openDocument(_:options:)`, `startNetworkSync(documentId:)`,
  `waitForInitialSync(documentId:timeout:pollInterval:)`:
  `client.db3.subscribe(_:options:)`;
- `openDocumentByAlias(_:options:)`: `client.db3.aliases`, then
  `client.db3.subscribe(_:options:)`;
- `closeDocument(_:options:)`: `client.db3.unsubscribe(_:)`;
- `createDocument(options:)`: `client.db3.create(title:)`;
- `isSynced(_:)`, `isDocumentOpen(_:)`, `isPendingCreate(_:)`,
  `isLocalOnly(_:)`, `hasLocalCopy(_:)`, `getOfflineInfo(_:)`,
  `isDocumentReadOnly(_:)`, `getDocumentPermission(_:)`:
  `client.db3.state(_:)`;
- `listOpenDocuments()`, `listLocalDocuments()`, `listPendingCreates()`:
  `client.db3.stored()`;
- `evictLocalDocument(_:)`: `client.db3.evict(_:options:)`;
- `getDocumentSchema(documentId:modelNames:)`: `client.db3.schema(_:)`;
- `addDocumentModelMapping(modelName:documentId:)`:
  `client.setModelDefaultDb3(_:_:)`;
- `setDefaultDocumentId(_:)`: `client.setDefaultDb3(_:)`;
- `cancelPendingCreate(_:evictLocal:)`: `client.db3.cancelPendingCreate`;
- `commitOfflineCreate(documentId:onExists:)`: `client.db3.commitCreate(_:)`;
- with no db3 counterpart: `getDoc(_:)`, `transactAndSync(_:_:)`,
  `transactAndSyncAsync(_:_:)`, `getDocHash(documentId:)`, `rootDocId`,
  `isRootDocument(_:)`, `markMetadataDeleted(_:)`, `syncMetadata(options:)`,
  `getAwarenessStates(documentId:)` and `document(_:)`.

`clearDocumentModelMapping(modelName:)`, `getDocumentModelMapping(modelName:)`,
`clearDefaultDocumentId()` and `defaultDocumentId` stay: a db3 app still uses
them for the defaults `setModelDefaultDb3` and `setDefaultDb3` set.
### Added: renaming a db3 field (`storedAs`)

A db3 type field renamed by changing its key keeps its records when the new
table names the old name in `storedAs = "<old name>"`. A device keeps reading
and writing the stored name through its generated models, so a build from
before the rename keeps working.

`swift-bao-codegen` generates from a renamed type: the property takes the
current name, `CodingKeys` and the generated runtime keys take the stored
name, and `primitiveSchema` carries `fieldNames` and `fieldNameTypes`
(`PrimitiveSchema` gains both through a new initializer; the four-argument one
is unchanged). `client.db3.records(id)` takes and
answers the current name for a model the client registered, on a db3 of one of
those types; elsewhere it keeps stored names. Through a generated model, a
write's `condition` takes the current name, `upsert(on:)` names a unique
constraint first and otherwise a field, and `increment` answers each value
under the current name.
### Added: the code of a create the caller's role may not make

`JsBaoErrorCode` takes `.db3CreateRoleRequired` (`"DB3_CREATE_ROLE_REQUIRED"`).
A db3 type whose file says `create = "admins"` is created only by app admins
and owners, and with `[app] untypedDb3Create = "admins"` the same holds for
db3s with no type. A member's `client.db3.create(title:type:)` returns at once,
then the refusal arrives as `Db3CreateFailedEvent` with the db3's `id`, the
code and the `type` (`nil` for an untyped db3); rows saved on the device stay
readable. `client.db3.getOrCreateWithAlias` whose alias names nothing throws
the code. Server functions create for members as before, and local-only
creates are never judged.

### Added: db3 JSON fields (beta)

A db3 field whose `ref` names a `schemas/` object def is a JSON field: the
record stores the value as canonical JSON text in a `string` field, and the
model `swift-bao-codegen` writes reads and writes it as the def's Swift type.
`primitive functions codegen --lang swift` declares, in
`Primitive.generated.swift`, a `Db3JSON_<file>_<Name>` alias of the def's type
and a `Db3JSONDef_<file>_<Name>` enum conforming to the new `Db3JSONDef`
protocol, which carries the def's id and compiled schema. The model's property
is `Db3JSON_<file>_<Name>?` (Optional even when the field is `required`, which
the save checks), and `<field>Raw` holds the stored text.

Every save encodes an assigned value, validates it against the def and throws
the new `Db3JSONValueError` (`code` `DB3_JSON_INVALID`, `model`, `field`,
`def`, `path`, `reason`, `kind`) without writing anything when it does not
match or JSON cannot hold it exactly: an integer above 2^53 in magnitude is
refused, never rounded. Stored text that does not decode reads `nil`, is logged
once per model and field, stays in `<field>Raw`, and is not overwritten by a
save that did not assign the field. The model stays `Equatable`, `Hashable` and
`Codable`; its hash combines only whether a JSON field holds a value.
### Added: retiring a db3 field (deprecated, cleared, removedFields)

`swift-bao-codegen` and `TomlSchemaLoader` take a db3 type field's
`deprecated = true` and `cleared = true` and a model's `removedFields` in
strict mode. A deprecated field is generated `@available(*, deprecated)`; a
cleared or removed field is not generated and is no field of the loaded
schema. A model generated while a field was `required` returns `nil` from
`init?(record:)` for a record without it, so make the field optional and
ship that build before clearing it.

A device that holds a db3 type revision clearing a field leaves the field
out of every local read: `db3.records` `get`, `query` and `count`, model
reads and queries, include legs and change notices. Local filters, sorts and
aggregates read it as unset, a value the device's copy kept from before the
clear included; over several db3s, only on the rows of the db3s that clear
it. A type entry stored by an earlier version asks the room for the type's
declarations once on its next open.
### Added: `client.db3.permissions(_:).setPublicAccess(_:)` marks a db3 public (beta)

An app owner or admin calls `setPublicAccess(.reader)` to let server functions
serve the db3 to callers who are not signed in, and `setPublicAccess(nil)` to
clear it. It answers `Db3PublicAccessChange` (`id`, `level`, `changed`,
`signedOutAccess`); `signedOutAccess` reports whether the app's setting is on,
which public access needs to take effect. A member, the db3's owner included,
is refused 403. `Db3Info` gains the optional `publicAccess`,
`publicAccessUpdatedBy` and `publicAccessUpdatedAt`, which `client.db3.get(_:)`
answers to a caller who manages the db3's sharing while it is public.

### Added: empty a db3 model in one call (experimental)

`client.db3.clearModel(_:model:drop:)` removes every record of a model in one
operation: the server writes one log entry, not one per record, and every
device holding the db3 removes the model's rows from that one entry. With
`drop: true` the model itself goes too (an untyped db3 only). On a db3 this
client has open and syncing, the call returns once this device has applied
the clear; if that has not happened 10 seconds after the server answered, it
throws `Db3ClearError.clearApplyPending` carrying the server's answer (the
server did clear the model: do not retry). A record another device created
offline before it applied the clear is discarded when it syncs. The client now
declares wire version 5, and the local store keeps the highest clear it
applied (storage version 11); a store opened by an earlier build is brought
forward at open.
### Added: the code of a create of an archived db3 type

`JsBaoErrorCode` gains `.db3TypeArchived` (`DB3_TYPE_ARCHIVED`). An app
archives a db3 type with `archived = true` in its `db3-types/<name>.toml` (or
`primitive db3-types archive <name>`); the type then takes no new db3s, and
existing db3s of it keep working. A local-first `db3.create(title:type:)`
returns at once and the refusal arrives as `Db3CreateFailedEvent` with
`code` `DB3_TYPE_ARCHIVED`, the db3's `id` and the `type`; a sync-off or
custodian-naming create, `getOrCreateWithAlias` whose alias names nothing,
and `setType` on an untyped db3 throw `HttpError` with that `serverCode`. An
exhaustive `switch` over `JsBaoErrorCode` needs a branch for it.
### Deprecated: `client.resourceMetadata`

`client.resourceMetadata` and every `ResourceMetadataAPI` method (`get`,
`set`, `getBatch`, `list`, `resolve`, `delete`) are deprecated, and stay
experimental. Keep per-user data in user properties, and group or collection
data in a db3 keyed by the group or collection id. Every call keeps working.

### Added: the codes of a db3 type change that would drop stored data

`JsBaoErrorCode` gains `.db3TypeNotAppendOnly` (`DB3_TYPE_NOT_APPEND_ONLY`)
and `.db3TypeFieldRemovalNotEnabled` (`DB3_TYPE_FIELD_REMOVAL_NOT_ENABLED`):
a type write to a type at least one db3 is of is refused with the first when
it would make stored records unreadable, `details["reasons"]` listing each
change, and with the second when it asks for `allowFieldRemoval` on an app
whose stored settings do not enable it. An exhaustive `switch` over
`JsBaoErrorCode` needs a branch for each.
### Added: a db3 field's enum can be enforced

A db3 type field with `enforce_enum = true` beside its `enum` refuses any
write whose value is outside the set. A save, and a model-free
`client.db3.records(_:)` put or patch, on a synced db3 of that type throws
`JsBaoError` with the new code `.db3ValueNotInEnum`
(`details["scope"] == "local"`) before anything commits, in the server's own
words (a value is a member only when its code units match one, as on the
server: a canonically equivalent spelling is not), and a write the server
refuses is handed back under the same code.
`TomlSchemaLoader` and `swift-bao-codegen` take `enforce_enum = true` or
`false` and refuse any other value; `TomlSchemaLoader` in strict mode now also
takes `enum`, as the codegen does. Generated models are unchanged. The client
now declares wire version 4; a server at version 3 still serves it.

`JsBaoErrorCode`, `TomlSchemaLoaderError` (`.invalidEnforceEnum`) and the
codegen's error type each gain a case: an exhaustive `switch` over one needs a
branch for it.
### Added: `client.db3.update(_:title:)` renames a db3 (beta)

`client.db3.update(db3Id, title:)` sets a db3's title and answers the db3 as
`client.db3.get` does. Its owner, a `read-write` grant or link, and an app
owner or admin may rename it; anyone else gets `HttpError` 403
`DOC_ACCESS_DENIED`. A db3 that lives only on the device is renamed there with
nothing sent. `Db3StoredEntry` now carries `title`, the title the device last
heard, or `nil`. Use it in place of the deprecated
`client.documents.update(documentId:data:)` with a title.

### Changed behaviour: a read-only write refused on the device throws `.writeAccessDenied`

A commit to a db3 the user may only read, through a model or
`db3.records(_:)`, now throws `JsBaoError` with code `.writeAccessDenied`
(`WRITE_ACCESS_DENIED`), the code the server's refusal of the same write
carries. It threw `.accessDenied` before: an app matching `.accessDenied` on a
save must match `.writeAccessDenied`. Nothing is committed, and no
write-refused event fires for it.

### Fixed: a member granted again right after losing access stays subscribed

A readable level heard for a db3 while the client's open of it was unanswered
outlives the database's refusal of that open: the subscription stays out of
`.gone`, a pending `ready()` keeps waiting, and the client asks the database
again (at once, then once more about a second later). A `deleted` frame heard
after the grant still wins.
### Breaking: the production branch has no experimental members

The `main` branch of the mirror compiles without `client.notifications`,
`client.resourceMetadata` and `ruleSets.debug(data:)`: they sit behind the
`PRIMITIVE_EXPERIMENTAL_APIS` compile condition, which that branch's manifest
turns off, and so do every `NotificationsAPI` and `ResourceMetadataAPI` method,
push-device registration included. The two types themselves, the payload types
and the `.notification` event stay. Production does not serve those
routes. An app that uses them works only outside production: depend on
`branch: "alpha"`, which keeps them.

### Changed: generated models type their upsert names

A generated model whose schema declares a unique field or constraint gets the
nested `UniqueField` and `UniqueConstraint` enums and the `save(in:upsertOn:)`
and `upsertByUnique` overloads that take them, as in `upsertOn: .email`. The
`String` forms stay.

`UniqueField` and `UniqueConstraint` are now reserved field names, because a
field with either name makes the struct's uses of it ambiguous: the codegen
plugin refuses such a schema with `Field '<name>' is reserved (<reason>)`.
Rename the field and regenerate.

### Changed: Swift markings now match the JS client

- `ruleSets` and every `RuleSetsAPI` method are deprecated, as in JS: rule sets
  are app configuration, authored in `rule-sets/<name>.toml` and applied with
  `primitive config push`.
- `databaseTypeConfigs` is deprecated with the databases family.
- `AgentSessionView` and `AgentSessionList` properties are marked beta, like
  their methods. `createDocument` and `commitOfflineCreate` are marked beta.

Nothing changes at run time; uses of the newly deprecated members now warn.
### Changed: the bundled SQLite compiles without its 190 C warnings

A clean build of an app on the client no longer prints
`-Wambiguous-macro`, `-Wshorten-64-to-32` or `-Wlogical-op-parentheses`
warnings from `Vendor/JsBaoSQLite`. The modules conflict behind the first is
removed (the target compiles with `-fno-modules`); the other two are
suppressed for that target only. Warnings from Swift code, yours and the
client's, are reported as before. Nothing to change in your app.

### Changed: push tokens are experimental with the rest of notifications

`notifications.registerDevice(params:)`, `listDevices()` and
`unregisterDevice(token:)` call `me/push-tokens`, which is now labelled
experimental with the notifications family instead of production under `me`,
so their `- Stability:` lines say experimental. Experimental routes are not
served in production, so these calls answer 404 there, as the rest of
`notifications` already did.

### Changed: db3 members are beta and documents members are deprecated

Every db3 member now says `- Stability: beta`, including the fields of the
index, subscription and stored-entry types (`Db3Index`, `Db3LocalIndex`,
`Db3Subscription`, `Db3StoredEntry` and the rest), `Db3BlobContext.db3Id`,
`Db3PermissionsAPI.db3Id` and both `db3.listMine` overloads. They read as
production before because they carried no marking. Every documents member is
deprecated with the documents family: `client.documents`,
`DocumentsAPI.aliases`, `ingests` and `uploadConcurrency`,
`DocumentContext.documentId` and `doc`, and the fields of
`DocumentSchemaAnswer`. Nothing changes at run time; uses of the newly
deprecated members now warn. Build on db3 (`client.db3`).

### Added: revoke one pending invitation on its resource

`documents.revokePendingInvitation(documentId:invitationId:)` (deprecated with
the documents family), `db3.permissions(_:).revokePendingInvitation(_:)`
(beta), `groups.revokePendingInvitation(groupId:invitationId:)` and
`collections.revokePendingInvitation(collectionId:invitationId:)` cancel a
share made by email before the invitee signed up, keyed by the `invitationId`
each resource's `listPendingInvitations` returns, and answer a
`PendingInvitationRevokeResult`. The invitation and its grants on other
resources stay. `invitations.listDeferredGrants` and `revokeDeferredGrant` are
deprecated: the deferred-grants routes they call are.

### Changed: sign-in settings are read from `GET settings/sign-in`

`auth.getAuthConfig()`, `auth.getAppConfig()`, `checkOAuthAvailable()` and
`signInWithGoogle` / `startOAuthFlow` now read the app's sign-in settings
from the public `GET /app/{appId}/api/settings/sign-in`, which answers the
same body as the deprecated `GET oauth-config`. Signatures and results are
unchanged, and the read still skips the token refresh. This client needs a
server that serves the route: against one that does not, `getAuthConfig()`
throws `HttpError` 404 and `checkOAuthAvailable()` answers `false`.

### Added: `client.db3.aliases`; `documents.aliases` deprecated

`client.db3.aliases.set(_:)`, `resolve(_:)` and `delete(_:)` (beta) bind a
user's key to a db3, read the db3's row back as a `Db3AliasResolution` (`nil`
when the key names nothing) and remove the key. `set` on a db3 that lives only
on this device throws `.db3LocalOnly` before any request; a document that is
not a db3 is refused `HttpError` 409 `NOT_A_DB3`.
`DocumentAliasesAPI.set(_:)`, `resolve(_:)` and `delete(_:)` are deprecated in
their favour, and keep working.

### Every public method states its stability; the documents family is deprecated

Each public method and sub-API accessor now ends its doc comment with
`- Stability: production`, `beta` or `experimental`, so Quick Help shows how
settled it is. `beta` members (`client.db3`, `client.agents`, channel
subscriptions) may still change shape. `experimental` members
(`client.notifications`' inbox, `client.resourceMetadata`,
`client.ruleSets.debug`) are the ones a later release leaves out of production
builds.

These members are now deprecated, with db3 (`client.db3`) as the successor:

- every method of `client.documents`, its blob, ingest and context types
  (`DocumentBlobContext`, `DocumentIngestsAPI`, `DocumentContext`) and
  `client.documents.aliases.listForDocument(documentId:)`;
- every method of `client.databaseTypeConfigs`;
- `client.collections.listCollectionsForDocument(documentId:options:)`, and
  `client.collections.listAll(limit:cursor:)`, which has no successor;
- the document-protocol members of `JsBaoClient`: `checkStateVector`,
  `waitForInSync`, `waitForWriteConfirmation`, `setAwareness` and
  `removeAwareness`.

Calling one produces a compiler warning naming the successor. Nothing is
removed and nothing behaves differently: every deprecated method keeps working
until a later removal release.

Three db3 members (beta) answer what their documents counterparts answer, so
replacing the call is the whole migration:

- `client.db3.records(_:)` returns the same `DocumentRecords` handle as
  `client.documents.records(_:)`;
- `client.db3.schema(_:)` returns the same `DocumentSchemaAnswer` as
  `client.documents.schema(_:)`;
- `client.db3.validateAccess(_:userId:)` returns the same
  `DocumentAccessResult` as `client.documents.validateAccess(documentId:userId:)`.

```swift
let records = client.db3.records(db3Id)
try records.put("Note", ["title": "Groceries"])
let schema = try await client.db3.schema(db3Id)
let access = try await client.db3.validateAccess(db3Id, userId: memberId)
```
### Added: shared enums in db3 type fields

`swift-bao-codegen` reads the `schemas/` directory beside the `db3-types/` it
is given, and expands a field's `ref = "<Name>"` (or `"<file>.<Name>"`,
`"schemas.<file>.<Name>"`) to the `enum` of the string enum def it names, so
the generated struct matches the type `config push` stores. A ref that names no
plain string enum fails codegen naming the file, model, field and ref.

### Changed: `.connected` means user events reach the client

The client now reports `.connected` (`StatusChangedEvent`, `isConnected`,
`connect()` returning) when the server's new `ready` frame arrives, not when
the socket opens: from then on the server delivers the user's events
(notifications, document metadata, agent sessions, access requests) to this
client, so an app that lists on `.connected` and applies the events misses
none. The work the client does on connect (re-subscribing channels and open
documents) starts then. A socket that opens and hears no `ready` within
`SyncConfig.handshakeTimeout` is closed and retried, and a token for another
user applied while the socket waits for `ready` rebuilds the connection as
that user. The client needs a server that sends `ready`.

### User properties on `me` and `users`

`UserProfile`, `BasicUserInfo`, `BatchUserProfile` and `UserLookupSummary`
gain `properties: [String: JSONValue]`: the user's properties the app's
`user-properties.toml` lets a client read, with the schema's defaults
applied. On another user that is the fields whose `client` is `members` or
`self-write-members`; on the caller's own row also `self` and `self-write`.
An app with no schema answers `[:]`, and an answer cached before this release
decodes to `[:]`.

`UpdateMeParams(properties: ["theme": .string("dark"), "nickname": .null])`
sets the caller's own `self-write` and `self-write-members` fields through
`me.update(params:)` as a merge patch: `.null` clears a field so its default
shows again, and a stringset is replaced whole. Naming any other field throws
`HttpError` with status 403 and `serverCode`
`USER_PROPERTY_NOT_CLIENT_WRITABLE`, and nothing in the update is written.
`BasicUserInfo(...)`, `BatchUserProfile(...)` and `UpdateMeParams(...)` keep
their existing initializers; `properties` is a trailing parameter with a
default.
### Added: access-request events

The client now emits the server's access-request frames as typed events:
`Db3AccessRequestCreatedEvent` and `Db3AccessRequestResolvedEvent` for a db3,
and `DocumentAccessRequestCreatedEvent` and
`DocumentAccessRequestResolvedEvent` for any document (a db3 sends both
pairs), under four new `JsBaoEvent` cases named like the JS events
(`.db3AccessRequestCreated` is `"db3:access-request-created"`, and so on).
Owners hear `created`; the requester and every owner hear `resolved`, whoever
resolved it. A frame missing a required field is dropped with a warning.
Nothing is replayed after a reconnect, so list the requests on each
`StatusChangedEvent` with `.connected` and apply the events from there.
`AccessRequestDocumentSummary` is now `Equatable`.

### What a device skipped, and a read explained on the device

`client.db3.indexes.skipped(_:)` lists the entries of a db3's index list this
device's copy built nothing for, as a new `[Db3SkippedIndex]` (`name`,
`model`, `fields`, `kind`, `on`, `reason`): an index placed on the server
only, and one the device can't build (an index on `id`, which the primary key
serves, a name that isn't an identifier, a member or vector index over more
than one field, text options it can't read). It reads the device's copy, so
it answers offline and sends nothing. `local(_:)`, `Db3LocalIndex` and
`Db3LocalIndexStatus` are unchanged: a `switch` over its four cases still
compiles.

`client.documents.records(id).explain(_:_:)` explains a read of the device's
copy in the shape the server's explain answers (`Db3Explain`, with
`Db3ExplainedStatement`s and `Db3ExplainCost`): the indexes it used by their
names in the db3's index list, the models it scanned, each statement's plan,
and `answered`; `cost` is `nil` on a device. `Db3ExplainRequest(op:filter:
options:include:aggregate:index:setFields:)` describes the read; `index`
forces it through a field or member index, or `"none"`. A force that can't
serve the read throws the new `JsBaoErrorCode.db3IndexCannotServe` with
`details["reason"]`; an unknown name `.db3IndexNotFound`.

The store moves to storage version 10 (a table of skipped entries); a store
of an earlier build gains it when it is next opened, and nothing is
downloaded again.
### Changed: `ttl: 0` is refused

`client.db3.setRetentionPolicy(_:)` throws `JsBaoError` `.invalidArgument`
when the policy's `ttl` is `0`, a negative or not finite, and the policy stays
as it was. Assigning such a policy to `client.retentionPolicy` is refused the
same way: the policy is unchanged, no enforcement runs, and one error line is
logged. `0` used to evict every db3 copy and local document with a recorded
last use, while the web client read it as no TTL. Pass `nil` for no TTL; any
positive `ttl`, a fraction of a second included, is accepted as before.

### Breaking: `maxDocs: 0` is refused, and `client.db3.setRetentionPolicy` throws

`client.db3.setRetentionPolicy(_:)` is now `throws`; add `try` at each call. It throws `JsBaoError` `.invalidArgument` when `maxDocs` is `0`
or a negative, and the policy stays as it was. Assigning such a policy to
`client.retentionPolicy` is refused the same way: the policy is unchanged,
no enforcement runs, and one error line is logged. `0` used to evict every
copy and every local document the policy may remove, while the web client
read it as no cap. Pass `nil` for no cap.
### Vector search on the device — `$near`, with one shared approximate model per database

A db3 `vector` index now builds on the device, and `$near` answers the `k`
records nearest a query vector there, nearest first, each raw row carrying
its exact `_distance` (`client.codegen.query`/`queryPaged`, `PrimitiveRow.raw`,
the model-free records); `count` and `aggregate` keep a `$near`'s rows. It
answers exactly from the first record. An index registered with
`Db3VectorIndexOptions(index: .ann())` answers from an approximate index once
the device has the database's model and has filled the index, reranked on
the full vectors, and exactly until then; no query waits. One device that
holds at least 1,000 records trains the model in the background and uploads
it, and every other device — Swift or JavaScript — fetches and uses it. A db3
that lives only on this device registers `kind: .vector` on a field its model
declares a vector, and trains and keeps its own model.

New and changed:

- `Db3IndexesAPI.fetchModel(_:name:)` (answers `Db3IndexModel`),
  `uploadModel(_:name:bytes:upload:)` (takes `Db3IndexModelUpload`, answers
  the `Db3Index`) and `deleteModel(_:name:)` (answers
  `Db3IndexModelDeletion`, the index's new revision); a db3 that lives only
  on this device refuses all three `.db3LocalOnly`. After an upload or a
  delete, a db3 this client holds open reads its index list again before
  the call returns, as `register` and `drop` do.
- `Db3Index` gains `vector` (`Db3VectorIndex`: `distance`, `index`, `dims`,
  `element`), `generation`, `revision` and `annModel` (`Db3IndexAnnModel`:
  `revision`, `trainedAt`, `rows`, `bytes`, `format`); each is `nil` for
  other kinds.
- `Db3LocalIndex` gains `mode` (`Db3LocalIndexMode`: `.exact` or `.ann`) for
  a vector index; its initializer's new `mode:` parameter is defaulted.
- `Db3VectorIndexOptions.Distance`, `.Quantizer` and `.Mode` are `Codable`.
- `JsBaoErrorCode` gains `.db3IndexModelExists`, `.db3IndexGenerationStale`,
  `.db3IndexModelStale`, `.db3IndexModelNotFound`, `.db3IndexModelTooLarge`
  and `.db3IndexModelInvalid`, the codes of the model routes' refusals.
- `Format2SqlValue` gains `.blob(Data)`: a `switch` over it that has no
  `default` needs a case for it.
- The bundled SQLite (`JsBaoSQLite`) includes the read-only `dbstat` virtual
  table, for measuring what a store file holds.
- The device store moves to storage version 9, adding the column that names
  a vector index's table; a store from version 8 converts at its first open.
### Batches of records: `client.db3.batch` and `client.db3.batchRead`

`client.db3.batch(db3Id, operations, options:)` applies creates, patches,
deletes, upserts and increments across models in one request, with reads
among them (`.query`, `.count`, `.aggregate`): in order, in one transaction,
at most 100 operations, each read answered in the result's `reads` against
the writes before it. `client.db3.batchRead(db3Id, reads, atomic:)` answers
several reads from one state of the db3 and needs read access only. Each
read result decodes its answer as `.query` (with its next and previous
cursors), `.count`, `.aggregate`, or, with `atomic: false`,
`.refused(code:status:error:)`. A batch's increments answer each field's
value after it, in `incremented` and in each applied increment's `values`;
what the db3's hook rules wrote rides in `appliedFields` on each created,
changed and upserted record and on each applied write's result. Both wait for a pending create of the db3, as the other `client.db3` calls
do.
### Fixed: offline, a db3's copy no longer takes other writers' changes (#5447)

Once `setNetworkMode(.offline)` returns, changes other writers make to an open
db3 no longer reach the device's copy until the client is online again, as in
the JavaScript client. They apply in order when networking returns. A write
made offline starts from the copy as it was when the client went offline: an
offline replace of a string set keeps a member another writer added
meanwhile.

### A database download writes each chunk in a few statements

A db3 download writes each chunk into the device's copy in a few SQL
statements instead of three per row: a 40,000-row chunk takes under half
the time it did. The copy that results is the same row for row; nothing is
downloaded again and the device storage is unchanged.

### A device's indexes — live index lists, failed builds and `deviceIndexes`

An index registered or dropped on a db3 reaches every device holding it open
within moments, without a resubscribe. A device that cannot build an index
(its storage is full, say) keeps syncing: the index stays unbuilt, queries it
would speed up scan, and each later sync retries. New
`client.db3.indexes.local(_:)` lists the indexes placed on devices as
`Db3LocalIndex` values with their `Db3LocalIndexStatus` here (`.built`,
`.building`, `.unbuilt`, `.declined`, with a `reason`), and `Db3State.indexes`
carries the same list. `client.db3.indexes.decline(_:name:)` drops one from
this device's copy and keeps it declined across restarts, evicts and
re-registration until `accept(_:name:)` or `client.db3.delete`; nothing is
sent. A device `$search` needing a declined text index throws
`JsBaoErrorCode.db3IndexDeclinedOnDevice` with `details` `model`, `index` and
`kind`. The new `JsBaoClientOptions.deviceIndexes` (`.all`, the default,
`.none`, or `.kinds([...])`) says which indexes a device builds when it has
not already. Opening a store from an earlier build adds the device's index
list in place; nothing is downloaded again.
### An interrupted database download continues where it stopped

A db3's download that is cut short — the app quitting, a dropped connection —
continues at the next subscribe from the chunks already on the device. The
database offers that same download again while it still keeps it, even when
other imports landed meanwhile or many rows changed since; once it no longer
does, the device syncs as before. `state.progress` starts at the chunks already downloaded. Two
clients over one store never download it at once: the later one continues the
download and the earlier one waits for it.

### Show a db3 blob as an image: `BlobImage` and `downloadRequest`

A new product, `JsBaoClientUI`, holds the client's SwiftUI views. Its
`BlobImage` shows a db3 blob as `AsyncImage` shows a URL:
`BlobImage(client.db3.blobs(db3Id), blobId:)`, the
`content:placeholder:` form, or `content:` over `BlobImagePhase`. It loads
through `blobs.read(blobId:)`, so it carries the user's auth, shows the
local copy without a request, and fails `JsBaoError` `.offline` while the
client is offline with no local copy. Add
`.product(name: "JsBaoClientUI", package: "JsBaoClient")` to the target and
`import JsBaoClientUI`.

`Db3BlobContext.downloadRequest(blobId:disposition:attachmentFilename:)`
answers a `URLRequest` for the blob's download URL carrying
`Authorization: Bearer` with the token in force, for an image library
(Kingfisher, Nuke) to send. `downloadUrl` itself carries no credentials: an
`AsyncImage` of it is refused `401`.

### Fixed: a `wipeLocal` logout no longer deletes other users' document content (#5366)

`logout(wipeLocal: true)` deleted the local content of every document on the
device, whoever stored it. After user B's wipe, user A's pending create was
still listed but empty, so content A never synced was lost, and documents A
had synced were downloaded again. The wipe now removes the signed-out user's
content only:

- A document another user on the device has stored keeps its content, so that
  user reopens their pending creates and synced documents as they left them.
- Everything else goes: the content of every document only the signed-out
  user stored, and content no user's local metadata lists.
- If the client cannot read which documents the other users stored, the wipe
  removes no document content rather than guess.

### Fixed: one user's local document metadata no longer loads for another user on the same device (#4829)

The client keeps one SQLite file per app, and every user who signed in on a
device shared its document metadata rows. After user A signed out with a
pending create, user B's `documents.listPendingCreates()` listed it,
`getPendingCreate` answered for it, and the client retried its commit under
B's token. Local metadata is now kept per app and per user:

- A signed-in user's `listPendingCreates()`, `getPendingCreate(documentId:)`,
  `isPendingCreate` and `getLocalMetadata` answer from that user's rows only,
  and another user's pending creates are never retried or committed under
  them. A user who signs back in, in the same process or after a relaunch,
  finds their own rows again.
- Rows written by an earlier build carry no owner, so no user loads them:
  pending creates still uncommitted when the app updates are no longer
  listed. They stay on disk until a `logout(wipeLocal: true)` clears them.
- `logout(wipeLocal: true)` clears the signed-out user's metadata, the rows
  from an earlier build and the signed-out user's local document content.
  Other users' metadata stays.
- A `documents.create` made while the client is still starting up, before the
  signed-in user is bound, is stored under that user once the bind finishes.
### Vector fields

A db3 model field can be `.vector` with `dims` and `element` (`VectorElement`:
`.f32`, `.f16`, `.i8`): `FieldDescriptor(type: .vector, dims: 768, element:
.f16)`, or `type = "vector"` with `dims` and `element` in a db3 type file,
which `TomlSchemaLoader` and `swift-bao-codegen` read (generated models type
it `[Float]`). A save writes `PrimitiveValue.vector([Float])` as the standard
base64 of the field's encoding — the db3 type's when the room sent it — and
reads answer it decoded: an array of numbers in a row
(`JSONValue.floatArrayValue`), `.vector` from a record. `VectorCodec`
(`encode(_:encoding:)`, `decode(_:encoding:)`, `bytes(_:)`) converts, byte
for byte as the JS client and the functions SDK do. The model-free records
take `DocumentRecordValue.vector([Float])` for a field the type or a
registered model declares a vector. A value that does not fit is refused
before anything commits with `JsBaoErrorCode.db3VectorInvalid`
(`DB3_VECTOR_INVALID`); a model declaring a vector field saves only to a db3
(`.invalidArgument` on a format-1 document). `Db3IndexRegistration(model:
field: kind: .vector, vector: Db3VectorIndexOptions(...))` registers a vector
index. `$near` in a device read is refused `.queryIndexNotOnDevice`, and the
server's records routes answer it `QUERY_INDEX_NOT_ON_SERVER`
(`.queryIndexNotOnServer`).

**Source-breaking:** `PrimitiveFieldType` gains `.vector` and `PrimitiveValue`
gains `.vector([Float])`; an exhaustive `switch` over either needs the new
case.
### How far behind a device's copy is, and `maxDrift`

A device page's `PagedQueryResult` carries `drift`: by db3 id, a `Db3Drift`
of `entriesBehind` (changes the server had that the copy hadn't applied, as
of `asOf`, when the device last heard the server's position), `live` and
`pendingWrites`. `Db3State.drift` reports the same, kept on the device so it
survives going offline and a relaunch. `QueryOptions.maxDrift`
(`Db3MaxDrift(entries:age:)`, `age` in seconds) on model queries and counts
(generated models' and `DynamicModel`'s `count` take a trailing `options:`),
and `documents.records(id).query` and `count(_:_:maxDrift:)`, refuses a copy
further behind with `JsBaoErrorCode.db3DriftExceeded` (`details` carry
`db3Id`, `drift` and `maxDrift`); it never waits. A synced db3 that has not
heard the server's position yet has no `drift` and refuses every `maxDrift`;
a local-only db3 has none and passes every one. Generated models' paged
queries and `hasManyThrough` pages forward `drift`, and their `count`
forwards its options; regenerate them. Each new
member is added with a default, so existing code compiles unchanged.
### The bundled SQLite is 3.54.1, with vec1

The client's own SQLite moves from 3.53.4 to 3.54.1, the release the JS
client's sqlite-wasm carries, and now includes SQLite's vec1 extension (0.8),
set up on every connection the library opens. The compiled SQLite library
grows by about 0.57 MB. Store files written by the earlier build open as they
are, and nothing in the client's API changes.

### Text search and member indexes on the device

A db3's copy on this device builds the text indexes the room places on the
device (`kind: .text`, `on: .device`), and the member indexes placed `.device`
or `.both`, and keeps them on every write. `$search` in a query filter finds
records by their words: a string, or `["query": …, "mode": "all" | "any",
"prefix": true, "fields": […]]`, with double-quoted phrases. Results come best
first; each raw row (`client.codegen.query`, `PrimitiveRow.raw`) carries its
`_score`, and `sort` may name `_score`. Register one with
`Db3IndexRegistration(model:fields:kind: .text, on: .device, text:
Db3TextIndexOptions(tokenizer:prefix:weights:))`; `Db3Index.text` lists its
options (`Db3TextIndex`). A local-only db3 takes a text index too. A `$search`
on a model with no text index on the device is refused
`JsBaoErrorCode.queryIndexNotOnDevice`; `.queryIndexNotOnServer` names the
server's refusal. The bundled SQLite now includes FTS5, which adds about
0.8 MB to the compiled SQLite library. Opening a store from an earlier build converts its
index cache in place at the first open; nothing is downloaded again. The device
keeps a text index in the same form as the JS client and the server, so a
`$search` ranks the same wherever it answers, with the same `_score`, after
any creates, patches and deletes; a store from an earlier unreleased build
rebuilds its text tables once, from the rows it holds, at its next index sync.

### An index's kind and where it lives

`Db3IndexRegistration` takes optional trailing `kind:` and `on:`
parameters: `.both` (the default) builds the index on the server and on
every device holding a synced copy, `.server` on the server only, and
`.device` on the devices only. `Db3Index` lists its `kind` (`Db3IndexKind`:
`.scalar`, or `.members` for a member index) and its `on`
(`Db3IndexPlacement`). A member index lives on the server, and a local-only
db3 keeps every index on the device. To move an index, drop it and register
it again: the same fields registered with another `on` are refused
`DB3_INDEX_EXISTS`, with `details.on`. A `unique` index on the device alone
is refused `DB3_INDEX_INVALID`, a kind and placement no side builds
`DB3_INDEX_PLACEMENT_UNSUPPORTED` (`JsBaoErrorCode.db3IndexPlacementUnsupported`),
and `.server` or `.both` on a local-only db3 `DB3_LOCAL_ONLY`. A
registration without `on` works as before.
### An untyped db3 is declared only the models it uses

A db3 without a type takes its indexes and unique constraints from the
model declarations of the clients that write it. The client now declares to
such a db3 only the models it uses there, instead of every registered model:

- the models whose records the device's copy holds, or whose writes are
  still unconfirmed;
- a model written there for the first time, declared just before that write,
  so its unique constraint holds from the first record;
- the models bound to it with the new `client.setModelDefaultDb3(model, id)`,
  and, when it is the client's default db3 (`client.setDefaultDb3(id)`),
  every model bound to no db3.

A model used only in other db3s, `client.registerModels` additions included,
no longer reaches this db3's declaration or its schema. An empty db3 with
nothing bound declares no model at open. To have a model's indexes and unique
constraints in force before its first record, bind it with
`setModelDefaultDb3` before you subscribe.

- `client.setModelDefaultDb3(_:_:)` records the binding without checking the
  db3: it need not be open, bound or held on this device.
  `getDocumentModelMapping(modelName:)` reads it back and
  `clearDocumentModelMapping(modelName:)` removes it. No save reads it; every
  save still names its db3.
- A model bound while its db3 is open is declared at the db3's next open (or
  at its first write); a bound model registered while the db3 is open is
  declared at once.

### Local-only databases

`client.db3.create(title:localOnly: true)` keeps a db3 on this device only:
nothing of it is ever sent to the server, in this session or a later one. It
returns at once with `localOnly == true` and `sync == false`, and
`Db3CreatedEvent` fires once.

- Saves, queries, aggregates, upserts, increments, conditions,
  `confirm: true`, live updates and `client.db3.indexes` work on it as on a
  synced db3. Each write is judged on the device with the codes the server
  uses (`.documentConstraintViolated` with the conflicting record,
  `.db3ConditionNotMet` with `current`, `.db3RecordNotFound`) and accepted at
  once, so `pendingWrites` stays 0. A subscription is `live` at once. It
  survives restarts for the same user; another user signing in on the device
  does not see it.
- `Db3Info`, `Db3State` and `Db3StoredEntry` gain `localOnly`.
- `client.db3.delete(_:)` removes it with nothing sent, and
  `logout(wipeLocal: true)` removes it with everything else.
  `client.db3.evict(_:)` and `client.documents.evict(documentId:)` throw
  `.db3LocalOnly`; `client.evictLocalDocument(_:)`, `evictAllLocal()`,
  `documents.evictAll()` and the retention policy keep it, and it counts
  toward no `maxDocs` cap.
- Every call that would ask the server about it — the `client.db3` server
  calls, `blobs(_:)`, `ingests`, and the `client.documents` calls naming it —
  throws the new `.db3LocalOnly` before any request. `create` refuses
  `localOnly` with `type`, `sync: false` or `custodian`
  (`.localOnlyUnsupportedOption`). The `.db3Index…` codes join
  `JsBaoErrorCode` for its device-side index refusals.
- The local store moves to storage version 5 at its next open: each db3's
  state gains the local-only mark, and every db3 already stored reads synced.

### A member index for a db3's string set field

`client.db3.indexes.register(db3Id, Db3IndexRegistration(model:field:members: true))`
registers a member index on a string set field, named
`idx_members_<model>_<field>`. The db3 then answers `$contains`, any-of,
membership groups and unfiltered facets on the field from the index, so a
selective `$contains` on a large db3 answers in milliseconds, with the same
results. It costs one stored row per member and a little time on each write
that changes the set, and it is built from the existing records in the
registration's one request (about 1,000,000 records). `Db3Index.members` is
`true` on it and `false` on every other index. `members: true` on a field
holding single values is refused `.db3IndexNotSetField`. A synced db3's copy
on a device builds nothing for a member index. A local-only db3 builds it on
the device, by the same rules and names, keeps it on every write and across
restarts, and answers the same reads from it.

### The db3 copies on this device take less space

The local store keeps each db3 record as SQLite JSONB without its `id`, which
the record's key already holds: the harness's 100,000 IMDb rows take 86% of
the pages they took before. The first open after the update converts the
copies already on the device, one db3 at a time, and an interrupted conversion
continues at the next open. Reads answer every row with its `id`, as before.

`$startsWith`, `$endsWith` and `$containsText` on `id` and `type` now match on
the record's key and model; on `type` they matched nothing before.

A build from before this change reads a converted copy wrongly until this
build opens it again.

### A re-grant reopens a refused db3

When the server grants this user a readable level again on a db3 the room
refused (`.gone`, `DB3_ACCESS_REFUSED`), the client asks the room again at once
for a db3 it holds open: a subscription that was `.live`, one whose `ready()`
is still waiting, or a document door. The same `Db3Subscription` goes `.live`
with the new permission, with no new `Db3GoneEvent`, and writes made afterwards
land. A re-grant at the level the client had before the revocation counts too.
Re-granted `reader`, saves are refused on the device from the moment `.live` is
reported. A refused copy nothing holds open reports the grant's level from
`client.db3.state(id)`, and its next `subscribe` asks the room. A grant heard
while offline takes effect when networking returns.

### A registered index reaches this device

`client.db3.indexes.register` and `drop` on a db3 this client has subscribed
now change the local copy before they return, so a query on the field right
after uses the index. After a subscribe, `ready()` returns only once the copy
holds the database's index list (including an index the room created for this
open's model declarations); `available()` does not wait for it. A failed list
read is retried on a backoff while connected, and again when the socket opens
or networking returns; `ready()` stays bounded by its `readyTimeout`.

### Fixed: a db3 already gone that is then deleted emits a second gone event

A db3 gone for `.permission` or `.syncOff` that is then deleted emits
`Db3GoneEvent(reason: .deleted)` (`DB3_DELETED`) once more, at the latest on
the client's next subscribe; a waiting `ready()` throws `.db3Deleted`. A db3
already gone for `.deleted` or `.clientOutdated` emits nothing more.

### Fixed: `maxDocs` counts the db3 copies stored on this device

- `client.db3.setRetentionPolicy(RetentionPolicy(maxDocs:))` keeps at most
  `maxDocs` of the copies `client.db3.stored()` lists, subscribed ones
  included, and evicts the least recently used first. A copy's last use is the
  later of its last open and the end of its last subscription (a `dispose()`,
  a logout, another user's sign-in, `destroy()`).
- A db3 the client only knows of, with no copy here, and a format-1 document
  no longer take a slot, so the policy no longer keeps too few copies, and
  `Db3EvictedEvent` no longer fires for a db3 that had no copy here.
- A subscribed copy, one held open, a pending create and one with unsent
  writes are never evicted and still count, so the device may keep more than
  `maxDocs`. `maxDocs: nil` is no cap; `0` evicts every copy the policy may.
- `ttl` applies to the stored copies by their last use; `maxBytes` never
  removes a db3 copy. Format-1 documents are evicted exactly as before.

### A grant change on an open db3 reaches its state

A permission heard for a bound db3 (`reader` ↔ `read-write`, with no write of
this client's) now emits a `Db3StateEvent` with the new `permission`, and
`client.db3.state(id)` answers it. The phase stays `.live`.

### Added: `swift-bao-codegen` over every db3 type file

`--input` repeats and takes a directory, so one run generates the models of
every kind of db3 an app opens. A directory contributes each `*.toml` directly
inside it, in name order:

```bash
swift-bao-codegen --input primitive/dev/db3-types --output Sources/App/Models
```

Every model gets one struct and `GeneratedModels.swift` registers them all.
Each struct's header names the file that declared it; the barrel's names every
input. A model two files declare must be declared the same way in both, or the
run exits 1 naming both files and the fields that differ.

`bao-codegen.json` takes the same list as `inputs`, files or directories
resolved against the target directory, and the plugin generates them in one
build command:

```json
{ "inputs": ["../../primitive/dev/db3-types"] }
```

A directory that holds no type file yet still gets an empty
`GeneratedModels.swift`, so `GeneratedModels.all` compiles from the start.

`{ "input": "<file>" }` works as before. A model in a db3 type file (a TOML
document with a `[type]` table) needs no `id` field: it gets the `id` a
declared `type = "id", auto_assign = true` gives, so the struct has `id`, the
auto-id initializer mints one, and it compiles. A schema with no `[type]` table
generates exactly as before.

### `permission` on `client.db3.getOrCreateWithAlias`

`Db3GetOrCreateWithAliasOptions` gains `permission: Db3AliasPermission?`
(`.owner`, the default, `.readWrite` or `.reader`): the alias user's level on
a db3 the call creates, with no owner row for a level other than `.owner`.
An app owner or admin passes it to make a per-user db3 the user can only
read; a member passing a level other than `.owner` gets `HttpError` 403.

```swift
let inbox = try await client.db3.getOrCreateWithAlias(
    Db3GetOrCreateWithAliasOptions(
        alias: AliasRef(scope: .user, aliasKey: "inbox", userId: memberId), title: "Inbox", permission: .reader
    )
)
```

A `.reader` db3 you create for yourself is read-only on this device at once:
`Db3State.permission` is `.reader`, and a save throws `.accessDenied` before
any subscribe, sending nothing. A db3 a create makes for another user, or one
`create(title:custodian: "app")` makes, is no longer stored on the creating
device (`stored()` does not list it); subscribe to it as any db3 you can read.

The options' initializer gains a trailing defaulted `permission:` parameter.
Every call compiles unchanged; a reference to the initializer as a function
value (`Db3GetOrCreateWithAliasOptions.init(alias:title:tags:metadata:type:)`)
must add `permission:` to its labels.

### A db3 is `available` only once a query answers it

Once `try await subscription.available()` returns, a model query scoped to
the db3 answers its rows: after a relaunch, a sign-in and another account's
session too, not only right after a create. `Db3State.resident` (and
`Db3StoredEntry.resident`) is now `true` only for a store bound to this client
with its models attached; a copy the device holds but has not bound yet reads
`resident: false` until a subscribe or the start-up bind binds it. A held
copy is a db3 even with no metadata row, so an offline subscribe over it
binds it.

A sign-out (`logout()`) or another user's sign-in (`updateToken(_:)`, then
`rebindUserScopedStorage()`) now closes every open db3 of the previous user
before anything opens for the next one: a subscribe made during the switch
opens after it, under the new user, and its `ready()` settles. Nothing is
sent for the previous user's db3s under the new user's token, and a db3 got
by an existing alias reconnects with `record.open` from the start.

A `DB3_DISPOSED` error now says why the subscription ended in
`details["reason"]`, with the web client's strings: `disposed`, `destroyed`,
`closed`, `evicted` or `identity-changed`.

### `client.db3.listMine` lists held, shared and app db3s

`listMine(_ options: Db3ListMineOptions = Db3ListMineOptions())` reads the
db3s you hold, those shared with you and those granted to the app, in that
order, one request per page, as the JS client does. Each `Db3Info` names its
listing as `via` (`.held`, `.shared`, `.app`) and a shared row carries
`grantedBy`. `Db3ListMineOptions(via:limit:cursor:)` reads only some listings;
a cursor this call did not issue throws `.invalidArgument`. A db3 whose sync is
off is not listed.

```swift
var page = try await client.db3.listMine()
while page.hasMore {
    page = try await client.db3.listMine(Db3ListMineOptions(cursor: page.nextCursor))
}
```

- The bare `client.db3.listMine()` is now the full form. `listMine(options:)`
  keeps its signature and its held-only answer for a server cursor, and
  continues a cursor the full form issued, so an existing paging loop pages
  through all three listings.
- `Db3Info` gains `via` and `grantedBy` (`nil` from every other call), as
  trailing defaulted parameters of its initializer.

### `client.db3.subscribe` settles at once when the server refuses the db3

A subscribe to a db3 this device has never held throws from `available()` and
`ready()` within a few seconds when the server refuses it: `.db3AccessRefused`
for no access (403), `.notFound` for no such db3 (404), and the `HttpError`
for any other 4xx but 401 and 429. `Db3ErrorEvent` carries the code. Offline,
a 5xx, 429 and 401 still retry as before.

### Setting a generated model's field to `nil` clears it on a db3

`model.closedAt = nil` followed by a save now stores null on a db3, as the web
client's `undefined` does; a string set loses every member. A cleared
required field is refused `requiredFieldMissing`, and a unique constraint
over a cleared field no longer holds its old value. Saves into a format-1
document are unchanged.

### Added: a deleted db3 is gone for `.deleted`

- `Db3GoneEvent.Reason` gains `.deleted` (code `DB3_DELETED`) and
  `JsBaoErrorCode` gains `.db3Deleted`: a client subscribed to a db3 that is
  deleted hears `Db3GoneEvent(reason: .deleted)` once, and `ready()` throws
  `.db3Deleted`. A revoked grant still reports `.permission`. An exhaustive
  `switch` over either enum needs the new case.

### Agent session records gain `deletingAt` and `configId`

An agent session's db3 is now at type generation 3, so a session can be
rebuilt from it when the platform loses the session's own state. Two optional
properties join the records the view reads, and nothing else changes:

- `AgentSessionRecord.deletingAt` — set while a session's delete is under way.
- `AgentSessionTurnRecord.configId` — the agent config the turn was pinned to.

`AgentSessionModels.schemaVersion` is 3.

### Changed: a db3 applies what the room allows on the device

- A permission heard for a bound db3 (a `permission` frame, or a
  `docMetadata` frame carrying one) applies before its `PermissionEvent`:
  after `.reader`, `codegen.save` and `documents.records(id).put` throw
  `.accessDenied` and commit nothing; after `.readWrite`, `.admin` or
  `.owner`, saves land again with no resubscribe.
- Once the device has opened a typed db3, a model save, increment or
  `transact` that breaks the type's declarations throws before anything is
  sent, with the room's code and message: `.documentEntryInvalid` for a value
  its field's declared kind does not take (`""` for a `.date`),
  `.db3ModelNotDeclared` for a model the type does not declare. Each is
  reported as a `Db3WriteRefusedEvent` with `scope: "local"`.
- The client sends no `record.declare` to a typed db3, so the room's
  `DB3_DECLARATION_REFUSED_TYPED` and the error-level log line about it no
  longer appear. A db3 created here with a `type` declares nothing on its
  first open.

### Breaking: an agent session is its own db3, and the view reads it

- A session's conversation is a db3 whose id is the session's. `open(sessionId:)`
  runs `get`, subscribes to that db3 and reads it by model name from its local
  copy; it opens no document, registers no model and makes no `documents`
  request. `close()` gives the view's subscription up and keeps the copy.
- Removed: `AgentSessionInfo.documentId`, `AgentSessionListItem.documentId`
  and `AgentSessionDeleteResult.documentId` (the delete answers
  `{ deleted, sessionId }`), `client.agents.sessions.inspect`,
  `AgentSessionInspectAPI`, `AgentSessionStorage`, `AgentSessionView.documentId`,
  `OpenAgentSessionOptions.open`, `AgentSessionModels.schemas` and
  `JsBaoErrorCode.agentSessionModelNameTaken`.
- The format-1 models are gone: `PrimitiveSession`, `PrimitiveMessage`,
  `PrimitivePart`, `PrimitiveStep`, their `Primitive*PartContent` types and
  their vocabularies. The records of the session's seven models replace them:
  `AgentSessionRecord`, `AgentSessionMemberRecord`, `AgentSessionTurnRecord`,
  `AgentSessionMessageRecord`, `AgentSessionPartRecord` (its `content` by kind),
  `AgentSessionToolCallRecord` and `AgentSessionStepRecord`, each with
  `init?(row:)` and the row it was read from, and their open enums
  (`AgentSessionStatus`, `AgentSessionTurnStatus`, `AgentSessionPartKind`,
  `AgentSessionTextState`, `AgentSessionToolCallState`,
  `AgentSessionAuthorKind`, `AgentSessionStepKind`, `AgentSessionStepStatus`;
  a member's role is `AgentSessionRole`). `AgentSessionModels` keeps
  `schemaVersion` (now 2) and adds `modelNames`.
- Retyped: `AgentSessionInfo.status` and `AgentSessionListItem.status` are
  `AgentSessionStatus`; `AgentCallAnswerResult.state` is
  `AgentSessionToolCallState`; `view.session` is `AgentSessionRecord?` and
  `view.status` `AgentSessionStatus?`; a synced message's `message` is an
  `AgentSessionMessageRecord`, its `parts` `[AgentSessionViewPart]` (its `Part`
  records and its calls in one list by `seq`, a call as `.toolCall`) and its
  `steps` `[AgentSessionStepRecord]`, and it gains `turn`;
  `presentations(of:names:)` takes a synced message; `artifact(of:)` takes an
  `AgentSessionToolCallRecord` and reads a stored artifact through the
  session's attachment route; `AgentPresentation.part` and `call(_:)` answer
  call records.
- Added: `view.members` (the `Member` rows, in the order added) and `view.gone`
  (`Db3GoneEvent?`). `view.queue` is read from the messages' `queueSeq`.
- A member removed while the view is open loses the session: running client
  tools stop, the view empties, the subscription ends, the local copy is
  evicted and `gone` reports `.permission`. A removal that lands while `open`
  waits for the db3 makes `open` throw `DB3_ACCESS_REFUSED` and evicts the
  copy. A removal that lands after the db3 is ready, while `open` is still
  starting the view, gives you a view that has already lost the session.
  `loadOlder()` returns `{ loaded: 0, hasOlder: false }` when the session is
  lost during its read. `.syncOff` and `.clientOutdated` set `gone` and keep
  the copy.
- Client tools run only when the active turn's `Turn` row names you as its
  initiator, over the turn's `ToolCall` rows; a call whose answer failed to go
  out runs again once the db3 is live after a reconnect.
- `client.agents.sessions.watch` no longer calls an `onChange` listener for
  the first page: the page is already in `items` when `watch` returns.

### Breaking: `client.db3.create` returns before the server answers

A create of a db3 you hold, with sync on and no `custodian`, now returns at
once with networking on too: the db3 is created on the device and committed
with `POST db3` in the background, retried with backoff. `Db3CreatedEvent`
fires once the server has it. A refusal only the server can decide
(`DB3_TYPE_NOT_FOUND`, `DB3_TYPE_REFUSED`, a quota, a taken id) no longer
throws: it arrives as `Db3CreateFailedEvent` with the db3's `id`, and its
records stay on the device.

```swift
let db = try await client.db3.create(title: "Orders", type: "orders")
let answer = try await client.documents.commitOfflineCreate(documentId: db.id)
if answer.refused == true { print(answer.reason ?? "") }
```

- `commitOfflineCreate(documentId:)` on a db3 create waits for the server's
  answer, joining a commit already out, instead of answering
  `["scheduled": true]`: `["created": true]`, `["refused": true, "reason":
  …]`, or `["created": false, "reason": "not_pending"]` once the commit had
  landed (it no longer throws `.invalidArgument` for that db3). A failure the
  client keeps retrying throws.
- `CommitOfflineCreateResult.refused`, filled by
  `documents.commitOfflineCreate`; the initializer's `refused:` parameter
  defaults to `nil`.
- Every `client.db3` call that asks the server about a db3 by its id (`get`,
  the sync, type, app-access and custody calls, `permissions(_:)`, `indexes`
  and `ingests`) waits for that db3's pending create to commit first. It
  throws the create's refusal (`HttpError`, `details.db3Id` in its body), or
  `JsBaoError(.pendingCreate)` (`details["db3Id"]`) offline or after 30
  seconds. `subscribe(_:)`, `state(_:)`, `evict(_:)`, `blobs(_:)` and
  `delete(_:)` do not wait.
- An upload through `blobs(_:)` made before the create has committed stays
  queued (`bytesTransferred` 0) and is sent once the server has the db3,
  instead of being refused 404 and dropped.
- Sync-off and custodian-naming creates, and `getOrCreateWithAlias`, still
  wait for the server and throw on a refusal. A `Db3API` with no wired client
  keeps sending the create itself.

### Breaking: an emailed sign-in link lands on the app's callback by default

- `client.auth.emailSignInRequest(email:)` with no `redirectUri` (nil or
  empty) now asks for a link to `options.auth.oauthRedirectUri` when set, else
  to `links.appBaseURL`'s origin + `/oauth/callback` when `appBaseURL` is set,
  where it sent a code-only email. The public `AuthController` call does the
  same. Add that URL to `[auth].emailRedirectUris` and run
  `primitive config push`, or pass `target: .codeOnly`. An app with neither
  configured, or one that passes a `redirectUri`, is unaffected.

### Added: sign-in helpers on `client.auth`

- `emailSignInRequest(email:target:)` with `EmailSignInTarget`
  (`.automatic`, `.codeOnly`, `.uri(_:)`), and `emailSignInLinkTarget(_:)`,
  which returns the target a request would carry without sending it.
- `handleSignInCallback(_:inviteToken:)` finishes a sign-in from an emailed
  link (`magic_token`) or an OAuth redirect (`code` + `state`) and returns a
  `SignInCallbackResult`. A URL off `links.appBaseURL`'s origin or the scheme
  `oauthRedirectUri` registers, off the callback path, or outside the grammar
  throws `AuthError` with code `.invalidToken` before any request.
- `AuthConfig.oauthRedirectUri`.

### Breaking: `client.locks` and `.lockTimeout` are removed

- Named locks are server-function-only. `client.locks`, `LocksAPI`, the lock
  types (`LockHandle`, `LockContention`, `LockAcquireResponse`,
  `LockReleaseResult`, `LockRenewResult`, `LockStatus`, `LockListEntry`,
  `LockListResult`) and `JsBaoErrorCode.lockTimeout` are gone, and a direct
  call to `locks/acquire`, `locks/renew` or `locks/release` is refused 403
  `FUNCTION_ROUTE_FUNCTION_ONLY`.
- Take the lock in a server function with `ctx.locks.withLock`, decide who may
  lock which key in its `authorize`, and call it from the app with
  `client.functions.invoke`. A `withLock` that cannot take the key in time
  throws an error whose `code` is `LOCK_TIMEOUT`.
- App admins inspect and free locks with `primitive locks list`,
  `locks status <key>` and `locks force-release <key>`.

### Breaking: the server assigns every group's id

- `CreateGroupParams` loses `groupId` and its initializer parameter: a
  group's id is always a ULID the server assigns. Read it from the returned
  `GroupInfo.groupId` and keep it. A call that passed `groupId:` no longer
  compiles; drop the argument.
- A create whose body still sends `groupId` — from a server function or the
  admin API — is refused with a 400 whose code is `GROUP_ID_NOT_ACCEPTED`.
  Groups that already hold a chosen id keep answering by it.

### Added: db3 write guards and counters on generated models

Every generated model gains `save(in:options:)`, `delete(in:options:)` and
`static increment(id:fields:in:options:)`, taking `Db3WriteOptions`
(`condition`, `ifNotExists`, `confirm`):

```swift
task = try await task.save(in: db3Id, options: Db3WriteOptions(condition: ["category": "open"], confirm: true))
let values = try await Post.increment(id: postId, fields: ["views": 1], in: db3Id)
```

A failed guard is refused `.db3ConditionNotMet` with the record's current row
under `details["current"]`; an increment of a record this device does not hold
is refused `.db3RecordNotFound`. `client.codegen` gains the methods they call:
`save(_:id:values:in:changedFields:options:)`, `delete(_:id:in:options:)` and
`increment(_:id:fields:in:options:)`. The generated members name the options
type `JsBaoClient.Db3WriteOptions`, a new public alias (with
`CodegenAPI.WriteOptions`), so a model named `Db3WriteOptions` does not shadow
it. A field named `increment` stays allowed. Models regenerate at build; no
existing type or method changes.

### Added: sharing and blobs in `client.db3`

`client.db3.permissions(_:)` (`Db3PermissionsAPI`) is a db3's sharing over
its own routes, with the `client.documents` sharing types: `list()`,
`set(_:)`, `remove(_:)`, `listPendingInvitations()`,
`listGroups(includeSystem:)`, `grantGroup(_:)`, `revokeGroup(_:)`,
`getLinkAccess()`, `setLinkAccess(_:)`, `clearLinkAccess()`,
`requestAccess(_:)`, `listAccessRequests()`,
`approveAccessRequest(_:options:)` and `denyAccessRequest(_:options:)`.
Removing your own grant keeps the db3's copy on the device readable (the
next subscribe is refused); `listGroups()` filters nothing on the client; an
empty user id or email throws `.invalidArgument` before any request. A
grant-adding call on a sync-off db3 is refused `DB3_SYNC_OFF_NO_SHARING`.

`client.db3.blobs(_:)` (`Db3BlobContext`) is a db3's blobs, with the method
set of `DocumentBlobContext`. Its uploads follow the JS client's offline
contract: while the client is offline `upload` stores and queues the bytes,
sends nothing and answers `bytesTransferred == 0`; an upload that cannot
reach the server answers the same instead of throwing, and is sent once the
client is online, by the next client over the same storage too. A refusal,
`NOT_A_DB3` included, throws and queues nothing. With no local copy, `read`
throws `JsBaoError` `.offline` while the client is offline. Its local copies
and queue verbs are its own; the app-wide `client.documents` queue verbs
still reach every upload of an id.

A document that is not a db3 is refused `HttpError` 409 `NOT_A_DB3` by every
call of both. No existing type or method changes, and `client.documents`
blobs behave as before.

### Added: `client.db3.create` works with networking stopped

A create of a db3 you hold, with sync on and no `custodian`, mints its id on
the device. Online it still waits for the server and sends that id in
`POST db3`. With networking stopped, or when the request cannot reach the
server, it returns at once with the db3 created on the device: models save and
query, and `state.pendingCreate` is `true` until the create is saved on
reconnect, retried with backoff.

- `Db3CreatedEvent` (`.db3Created`) and `Db3CreateFailedEvent`
  (`.db3CreateFailed`), which `client.db3.create` and `getOrCreateWithAlias`
  emit. A refused deferred create keeps its records and carries its `id`;
  `commitOfflineCreate(documentId:)` tries again, as a fresh round retried
  with backoff (it answers `["scheduled": true]`; the events report the
  outcome).
- `Db3State.pendingCreate` (its initializer parameter defaults to `false`);
  `LocalMetadataEntry.db3Create`, `db3Type` and `commitRefused`, and
  `CommitError.code`, all optional, so stored rows decode as before.

### Added: bulk loads in `client.db3`

`client.db3.ingests` (`Db3IngestsAPI`) is the `client.documents.ingests`
bulk load over a db3's own routes: `buildChunks(rows:options:)`,
`create(db3Id:options:)`, `uploadChunk(db3Id:sessionId:chunk:)`,
`commit(db3Id:sessionId:)`, `abort(db3Id:sessionId:)`,
`get(db3Id:sessionId:)` and `list(db3Id:limit:cursor:)`, with the same
`DocumentIngest*` types, chunks and multipart body. A document that is not a
db3 is refused `HttpError` 409 `NOT_A_DB3`. No existing type or method changes.

### Added: `DocumentAccessSource.resource`

- A member of the platform resource that holds a db3, such as an agent
  session, reads it as a `reader`, and `client.db3.get(_:)` answers
  `accessSource == .resource`. `Db3Info.custodian` can name that resource
  (`agentSession:<sessionId>`). A `switch` over `DocumentAccessSource` with no
  `default` needs the new case.

### Breaking: groups and collections have roles; the type-config namespaces are gone

Groups and collections now have fixed roles, one custodian, and groups are
addressed by `groupId` alone. The client follows the server and the JS client.

- **Removed:** `client.groupTypeConfigs` and `client.collectionTypeConfigs`,
  with `GroupTypeConfigsAPI`, `CollectionTypeConfigsAPI` and their types
  (`GroupTypeConfigInfo`, `CreateGroupTypeConfigParams`,
  `UpdateGroupTypeConfigParams`, `CollectionTypeConfigInfo`,
  `CreateCollectionTypeConfigParams`, `UpdateCollectionTypeConfigParams`).
  Their routes were already gone, so every call answered 404.
  `client.databaseTypeConfigs` is unchanged.
- **Groups:** every per-group call takes `groupId:` alone
  (`get(groupId:)`, `update(groupId:params:)`, `listMembers(groupId:…)`, …).
  New `transfer(groupId:to:)` (`to` is `"user:<userId>"`) and
  `setMemberRole(groupId:userId:role:)`. `GroupInfo` carries `custodian` and
  `settings` (`ResourceSettings`, `memberList: .members | .managers`), member
  and membership rows carry `role`, and `.userId(_:role:)` / `.email(_:role:)`
  add with a `GroupRole`. `UpdateGroupParams` takes `settings`.
- **Collections:** `listMembers(collectionId:)` answers users and groups as
  principals (`CollectionMemberEntry`) with a `CollectionRole`.
  `addMember` takes `.user(_:role:…)` / `.email(_:role:…)`; new
  `addGroupMember(collectionId:groupId:role:)`,
  `setMemberRole(collectionId:principal:role:)`,
  `removeMember(collectionId:principal:)` (a user's id, or `group:<groupId>`),
  `transfer(collectionId:to:)` and `resolveRole(collectionId:userId:)`.
  `CollectionInfo` carries `custodian`, `settings` and `role`;
  `CreateCollectionParams` and `UpdateCollectionParams` take `settings`.
- **Documents:** `GrantGroupPermissionParams(groupId:permission:)` and
  `revokeGroupPermission(documentId:groupId:)` name a group by id.
- **Deprecated, removed by #4718** (each still works and its warning names
  the replacement): the `groupType:` labels on every group call,
  `groups.create(params:)` and `CreateGroupParams` (the server refuses every
  session's group create: create from a server function or the admin API),
  `ListGroupsOptions.type` and `init(type:…)`; `collections.getAccess`,
  `grantGroupPermission`, `revokeGroupPermission`,
  `removeMember(collectionId:userId:)`, the `permission:` factories and init,
  `CollectionPermission`, `GrantCollectionGroupPermissionParams`, and the
  compatibility fields `collectionType`, `permission`, member-row `addedBy`
  and grant-row `groupType`; `CreateCollectionParams.collectionType` and its
  init; `GrantGroupPermissionParams.groupType`, its typed init and the typed
  `revokeGroupPermission(documentId:groupType:groupId:)`.

### Added: create and manage a db3 from `client.db3`

```swift
let orders = try await client.db3.create(title: "Orders", type: "orders")
// Resident at once: its models save and query here before any subscribe.
let sub = try client.db3.subscribe(orders.id)   // the first subscribe sends those writes
try await sub.ready()
```

- `client.db3.create(title:type:sync:custodian:tags:metadata:)` creates a db3
  on the server and answers its `Db3Info`. A synced db3 is on the device from
  the answer on: `stored()` lists it, its models save and query before any
  subscribe, and the first subscribe sends those writes. A sync-off db3
  (`sync: false`, an app owner or admin only) is never stored on a device.
- `get(_:)`, `delete(_:)`, `listMine(options:)`,
  `getOrCreateWithAlias(_:)`, `getSync(_:)`/`setSync(_:sync:)`,
  `getType(_:)`/`setType(_:type:)`, `getAppAccess(_:)`/`setAppAccess(_:level:)`,
  `transfer(_:to:)` and `setOwnerRow(_:present:)`, with their answer types
  (`Db3Info`, `Db3GetOrCreateWithAliasOptions`/`Result`, `Db3SyncState`/`Change`,
  `Db3TypeState`/`Change`, `Db3TypeRevision`, `Db3InstalledType`,
  `Db3AppAccessLevel`, `Db3AppAccess`/`Change`, `Db3OwnerRowChange`). A refusal
  throws the route's `HttpError`, its `serverCode` naming why.
- A db3 whose sync is turned off is gone with `Db3GoneEvent.Reason.syncOff`
  (`DB3_SYNC_OFF`): `ready()` throws `.db3SyncOff`, its rows stay readable, new
  writes are refused, and once the sync is on again a subscribe opens it as
  before. `Db3GoneEvent.Reason` gains `.syncOff`: a `switch` over it with no
  `default` needs the new case.
- `DocumentAccessSource` gains `.app` (a db3's app access), and an
  `accessSource` this client does not know decodes as `nil` instead of failing
  the whole `DocumentInfo` or `Db3Info`. A `switch` over `DocumentAccessSource`
  with no `default` needs the new case.

### Added: typed db3s

- `JsBaoErrorCode` gains `.db3DeclarationRefusedTyped`
  (`DB3_DECLARATION_REFUSED_TYPED`) and `.db3ModelNotDeclared`
  (`DB3_MODEL_NOT_DECLARED`), the JS client's strings.
- On a db3 with a type, the room's refusal of the client's declaration is taken
  as acknowledged, so the db3 opens as any other; a write to a model the type
  does not declare is handed back with `.db3ModelNotDeclared`.

### Added: increments, write guards and the format-1 warning

- `DynamicModel.increment(id:fields:options:)` adds to numeric fields of a
  db3 record, synchronously inside `transact` and `async` (with `confirm` or
  a `condition`, the platform's values) outside it.
- `save(id:values:changedFields:options:)` and `delete(id:options:)` take a
  `Db3WriteOptions` with `condition`, `ifNotExists` (save only) and
  `confirm`. A refused guard is handed back as `.db3ConditionNotMet` with
  `details["current"]`, and `DocumentWriteRefusedEvent.current` carries the
  record.
- New error codes `.db3ConditionNotMet`, `.db3RecordNotFound`,
  `.db3ClientOutdated` and `.db3SyncOff` (the JS client's strings), and
  `Db3GoneEvent.Reason.clientOutdated`.
- Saving a model into a format-1 document logs a deprecation warning, once
  per model per document.
- `RecordLogWriteKind` gains `.increment` and `Db3GoneEvent.Reason` gains
  `.clientOutdated`: a `switch` over either with no `default` needs the new
  case.

### The `denied` function run status

A webhook or cron fire of a function whose `authorize` denied it now leaves a
run that settled `denied`, before its handler ran; the deny's code leads the
run's error message. `FunctionRunStatus.terminalStatuses` and `statusValues`
include it, so `functions.waitFor` returns such a run instead of refusing its
status.

### Breaking: a db3 is queried as the room queries it

On a format-3 document (a db3), `query`, `queryPaged`, `count` and
`aggregate` on a generated model, a `DynamicModel` or the cross-document
store, and `client.documents.records(id).query` and `count`, now answer from
the document's own rows with the room's statement and its limits:

- The stored JSON type decides a comparison: `["n": 5]` no longer matches a
  stored `"5"`, `["b": true]` matches a stored `true` or `1`, and a field
  answers as stored. `["f": nil]` matches a field that is absent or null,
  `["f": ["$eq": nil]]` matches nothing, and nulls sort first ascending and
  last descending.
- A page answers 100 records when no `limit` is sent and at most 10,000; a
  `limit` outside 1 to 10,000 throws `.invalidArgument`. A page ends before
  the record that would take it past 8 MiB of JSON, with `hasMore` set. Read
  every row by following `nextCursor`. A cursor carries the document, so a
  cursor from the JS client pages a Swift query and the reverse; a cursor
  minted before this update is refused.
- An include resolves within each parent's own document, and a `hasMany`
  leg is attached whole. An include nesting a fourth level, or an invalid
  one, throws `.invalidArgument` (`Invalid include: <reason>`). A `hasMany`
  leg reading more than 1,000 related rows for the page, a page whose
  `_related` passes 8 MiB, and an aggregate whose rows pass 8 MiB throw the
  new `.db3PageTooLarge` (`DB3_PAGE_TOO_LARGE`).
- An aggregate groups a declared string-set field as a facet (one row per
  member) and sums, averages and compares the stored values.
- The store's indexes come from the room's index list (`db3/:id/indexes`),
  read when the document opens and when the room acknowledges a declaration,
  not from the model's `indexed` and `unique` fields directly.
- The client runs its own SQLite, 3.53.4, the release the JS client's
  sqlite-wasm carries, so every OS answers the same SQL. A package that opens
  the client's database file links the `JsBaoSQLite` product of this package,
  not the OS's `SQLite3`.
- The first open after the update migrates the local store once (storage
  version 2): the tables a db3's models were projected into are dropped. No
  record is touched.

Format-1 documents are unchanged.

### `client.db3`: subscribe to a db3 and read its copy on this device

`client.db3.subscribe(id)` keeps a db3 up to date with its room while any
subscription is held, and answers a `Db3Subscription` at once: `available()`
returns as soon as a readable copy is on the device, `ready()` once it is up
to date (it throws `DB3_READY_TIMEOUT` after `readyTimeout`, default 30 s,
with no progress, `DB3_ACCESS_REFUSED`, `DB3_DISPOSED` or `NOT_A_DB3`),
`state` is its `Db3State`, and `stream()` / `observe(_:)` deliver its own
events. `dispose()` gives it up; the last one stops the room's updates and
the copy stays readable. Also on `client.db3`: `unsubscribe`, `refresh`,
`evict` (`DB3_PENDING_WRITES` without `force`), `stored()`, `state`,
`setRetentionPolicy`, and `indexes` (`list`, `register`, `drop`). The client
emits `Db3StateEvent`, `Db3ReadyEvent`, `Db3RowsEvent`,
`Db3WriteRefusedEvent`, `Db3EvictedEvent`, `Db3GoneEvent` and `Db3ErrorEvent`
under the JS client's `db3:*` keys.

A db3 this device holds is resident: bound when storage is ready, after a
sign-in, and at its create, it answers queries and takes writes while
unsubscribed, and its writes are sent at the next subscribe.
`QueryOptions(db3:)` and `AggregateOptions(db3:)` scope a read to db3s, and
`client.setDefaultDb3(_:)` records one as the default document.

Breaking, on a db3 only:

- `closeDocument` / `documents.close` keep the db3's copy readable: the
  model API and `documents.records(id)` still answer after the close, and the
  close ends this client's subscriptions to it. A close that evicts
  (`evictLocal`, or an open with `retainLocal: false`) removes it as before.
  `openDocument` / `documents.open` and the closes log one warning per client
  naming the `client.db3` form.
- A db3 whose first load has not completed here is left out of an unscoped
  read, and naming it (`QueryOptions(db3:)`, `save(in:)`,
  `setDefaultDb3`, a `documents.records(id)` read) throws the new
  `DB3_NOT_RESIDENT`; a `documents.records(id)` write to it is queued.
- A db3 whose access was revoked, or which a listing or a metadata sync no
  longer reports, stays on the device: it turns `.gone`, its rows stay
  readable, new writes throw `WRITE_ACCESS_DENIED`, and unsent writes are
  kept. `client.db3.evict` removes it. `documents.evict` counts its unsent
  writes as unsynced changes.
- A logout, with or without a wipe, ends every subscription and takes every
  db3 out of reads and writes; the same user's next sign-in brings them back.

### Blob uploads survive a restart

A queued or in-flight upload, document or session, now outlives the process.
With `storageConfig: .sqlite(...)` (the default database included), the
upload's record and bytes are written to the client's database before its
first PUT, and the next `JsBaoClient` for the same app and user restores it
once `waitForStorageReady()` returns: it is listed in `uploadsAsync()` /
`view.attachments.uploads()`, retried on its existing backoff, and pause,
resume, cancel and the `blobs:upload-*` events work on it as on any upload.
A paused upload stays paused and a refused session upload stays `.failed`
until resumed. Nothing is restored for another app or another user; the
owner gets it back at their next sign-in. `.memory` storage keeps the queue
in memory only, as before. No API changes.

**Behaviour change:** a document upload queued while a user is signed in now
belongs to that user, as session uploads already did. It is listed, retried,
paused and cancelled only while that user is signed in, each attempt
(the first PUT inside `upload` included) sends that user's token, and it
resumes when they sign in again. A 401 answered after the client refreshed
that user's token is sent once more with the new one. Before, an upload ran
under whichever token was signed in when it was sent. An upload queued with
nobody signed in is unchanged. `destroy()` now ends a pending
`view.attachments.waitUntilUploaded`, and a send waiting on an upload, with
`.unavailable`; the upload itself stays stored for the next launch.

### Format-3 documents: records of any model, with no generated model

`client.documents.records(documentId)` reads and writes the records of an
open format-3 document by model name, whether or not a model declares them,
and `client.documents.schema(documentId)` answers what the document holds:

```swift
let records = client.documents.records(documentId)
let note = try records.put("Note", ["title": "Groceries", "n": 1, "tags": ["home"]])
try records.patch("Note", id: note["id"]!.stringValue!, ["tags": .setChange(add: ["weekly"])])
let page = try records.query("Note", ["tags": ["$contains": "home"]], options: QueryOptions(limit: 20))
let stop = try records.subscribe("Note") { print("notes changed") }
```

- `DocumentRecords`: `put`, `patch`, `delete` (each also with `confirm:`),
  `get`, `query`, `count` and `subscribe`. Reads answer from the local copy,
  offline too; a query takes the model API's filter grammar on any field.
- `DocumentRecordValue`: a string, a number, a boolean, `nil`, a string set
  (an array literal), or `.setChange(add:remove:clear:)`.
- A document that is not open throws `.notFound`; one that is not format 3
  throws `.documentFormatMismatch`. A write the room would refuse throws
  `.documentEntryInvalid` before it is sent and arrives as a
  `DocumentWriteRefusedEvent`.
- Generated models on a format-3 document: a field whose stored value does
  not fit its declared type reads as missing from `find`; `query` answers it
  as stored (see "a db3 is queried as the room queries it"). A save that names a string set without changing it sends it as an
  empty change, and an object or a non-string array in a field is refused
  before it is sent, as the room refuses it.

### Agent sessions: files, waiting sends and session-gone, by `sessionId` alone

A session view now carries the session's files, so an app needs no document
ID to upload, send or read them:

```swift
let view = try await client.agents.sessions.open(sessionId: sessionId)
let file = try await view.attachments.upload(
    png, options: AgentSessionAttachmentUploadOptions(filename: "chart.png", contentType: "image/png")
)
try await view.send(text: "What does this show?", files: [AgentSessionFileRef(blobId: file.blobId)])
```

- `view.attachments` (`AgentSessionAttachments`): `upload`, `uploads`,
  `pause`, `resume`, `cancel`, `waitUntilUploaded` and `read`. An upload is
  queued and retried, also after `view.close()` and across a restart; it
  belongs to the signed-in user who made it and is never sent with another
  user's token. When another user signs in or the token is cleared, waits
  on it throw `.agentSessionUploadIdentityChanged`, and it resumes when its
  user signs in again. A refused upload stays in `uploads()` as `.failed`, with its
  bytes, until `resume` retries it or `cancel` drops it.
- A send that names an upload still queued waits for it. **Source change:**
  `AgentSessionPendingMessage.State` gains `case waiting`, so an exhaustive
  `switch` over it needs one more case.
- `view.artifact(of:)` shares one download among concurrent calls for the
  same artifact.
- Once the client sees a session is gone (its own `delete`, or a session call
  answered `AGENT_SESSION_NOT_FOUND`), the session's queued uploads and the
  messages waiting on them fail with that error.
- `client.agents.sessions.inspect.storage(_:)` answers the backing document
  for diagnostics; `uploadAttachment`, `downloadAttachment` and
  `attachmentHeaders` are the one-request calls.
- `AgentSessionInfo.documentId`, `AgentSessionListItem.documentId` and
  `AgentSessionView.documentId` are deprecated: use `sessionId` and the calls
  above.

### Breaking: function runs are read and stopped on `functions` routes

`FunctionsAPI.getStatus(runId:)`, `waitFor` and `terminate` now call
`GET functions/runs/{runId}/status` and
`POST functions/{functionKey}/instances/{runKey}/terminate`. The server no
longer serves the `workflows/runs/...` and `workflows/{key}/instances/...`
routes earlier builds called, so an app on an earlier build gets `.notFound`
from each of these methods until it takes this update. The methods take and
return what they did before.

| Before | Now |
| --- | --- |
| `GET workflows/runs/{runId}/status` | `GET functions/runs/{runId}/status` |
| `GET workflows/{key}/instances/{runKey}/status` | `GET functions/{functionKey}/instances/{runKey}/status` |
| `POST workflows/{key}/instances/{runKey}/terminate` | `POST functions/{functionKey}/instances/{runKey}/terminate` |
| `GET workflows/runs`, `GET workflows/runs/{runId}/steps` | `client.functions.listRuns`, `client.functions.listRunSteps` |
| `mode` in the body of `POST functions/{key}` | `client.functions.start` (a body carrying `mode` is refused 400 `RETIRED_REQUEST_KEY`) |

### Breaking: `client.workflows` and `client.cronTriggers` are removed

The server no longer runs DSL workflows or standalone cron triggers, so the
client no longer has `client.workflows` or `client.cronTriggers`. Call a server
function with `client.functions` instead, and schedule one by declaring
`[[function.triggers.cron]]` in its config. `functions.waitFor` now throws
`.functionWaitTimeout` (`FUNCTION_WAIT_TIMEOUT`) when its timeout passes.

| Before | Now |
| --- | --- |
| `client.workflows.start` | `client.functions.start` |
| `client.workflows.getStatus`, `waitFor`, `terminate` | `client.functions.getStatus(runId:)`, `waitFor`, `terminate` |
| `client.workflows.listRuns`, `listStepRuns` | `client.functions.listRuns`, `listRunSteps` |
| `client.workflows.define` and the apply trio | A function writes the document itself; nothing to apply |
| `client.cronTriggers.*` | `[[function.triggers.cron]]` in the function's config |
| The `.workflowStatus` and `.workflowStarted` events | Poll with `client.functions.getStatus` or `waitFor` |
| `WorkflowStatusResult`, `WorkflowRunInfo`, `WorkflowRunError`, `WaitForWorkflowResult` and the other workflow types | `FunctionRunStatus`, `FunctionRunInfo`, `FunctionRunError`, `FunctionRunResult` |
| `WorkflowSliceInfo` | `FunctionRunSlice` |
| `StartWorkflowOptions`, `TerminateWorkflowOptions`, `ListWorkflowRunsOptions` | The `client.functions` method parameters, `FunctionRunRef` |
| `CronTriggersAPI` and its types | None |
| `.workflowWaitTimeout` | `.functionWaitTimeout` |
| `.workflowApplyNotConfirmed` | None: nothing the client calls returns it |
| `.functionModeMismatch` | None: `invoke` returns the server's answer as it came, and a `start` answer with no run id is a decode failure |

### Breaking: an output-schema refusal is `FUNCTION_OUTPUT_INVALID` on every run

A run whose output its function's `outputSchema` refuses reports
`FUNCTION_OUTPUT_INVALID` in `FunctionRunError.code` and
`FunctionRunInfo.errorCode`, whether it was invoked or started; a run that
failed this way before the change reads back the same way. Code that compared
against `"OUTPUT_SCHEMA_VIOLATION"` compares against
`"FUNCTION_OUTPUT_INVALID"`.

### A function run says which runtime it ran on

`FunctionRunInfo.runtime` is `"request"` for a run that answered within one
request (a webhook fire) and `"task"` for a started run. It is on the `run`
block of `functions.getStatus` and `functions.waitFor` and on every item of
`functions.listRuns`, and `nil` when the server did not report it.

### Opening a large document with no local copy is faster

A client that opens a large record-log document it holds no copy of (a new
device, or after its local copy was evicted) now receives the catch-up as a stream of
pages after one request, instead of asking for each page in turn, so its time
no longer grows with one round trip per page. When the document has no segment
that covers the client, the server builds one and the open waits briefly for
it, reporting progress, then downloads it; segments are also built a few
seconds after a large change. The rows the client ends with are unchanged.
The JS client behaves the same way. There is nothing to configure.

### A client that holds a segment downloads only what changed

A large document's next segment reuses the parts of the previous one that no
write has touched. A client that received the previous segment, and is pointed
at the next one, keeps the rows it already holds for those parts and downloads
only the parts that changed and the writes since; it ends with the same rows as
before. When its rows for a part do not match what the segment lists (another
client of the same store changed them, or a receipt was interrupted), it
downloads that part. There is nothing to configure.

### Record-log saves made offline are acknowledged sooner after a reconnect

A client reconnecting to a record-log document with saves made offline now
sends them right behind its open, instead of waiting for the room to answer
the open first, so they are acknowledged one round trip sooner. A reconnect
with nothing pending sends what it did before, and the JS client behaves the
same way. The ordering, refusals and hand-backs of those saves are unchanged.
A reconnect right after the client switched writer ids (an earlier session's
saves sent first, or a restored local store) waits for the open as before,
also when the document was closed and opened again in between.
There is nothing to configure.

### Fixed: a created document no longer stays a pending create after its commit

The server answers a create and tells the creating client about the new
document at the same moment. When the two landed together, the metadata
merge for the server's notice could put back the `pendingCreate: true` the
commit had just cleared, and nothing retried it: the document stayed a
pending create for the rest of the session. The merge and the commit no
longer overwrite each other.

### Presentations from an agent session

`view.presentations(of:names:)` answers the presentations an agent message
carries — calls to tools declared `runs = "presentation"` that are
`output-available` — as `AgentPresentation` values with `name`, `input`,
`part`, and `call(_:)`, which resolves a call number the input names to that
call's part in the view's window. Pass the generated
`<Agent>Agent.presentationNames`, and decode one with the generated
`<Agent>AgentPresentation(_:)`. `PrimitiveToolCallPartContent` carries
`callNumber`, the call's number in its turn.

### Breaking: a field named after a generated model's member is refused (#4505)

A model field can no longer take a name the generated model already uses on
either client: `related`, `CodingKeys`, `discardChanges`, `markAllChanged`,
`primitiveValues` and `hashValue` on the Swift struct, and `syncState`,
`save`, `delete`, `isDirty`, `toJSON`, `constructor` and the rest of
`BaseModel`'s members on the JavaScript client — the full list is
`packages/js-bao/src/utils/reservedFieldNames.json`, rendered into the client
as `ReservedFieldNames`, and the Reserved Field Names section of the documents
and databases pages lists every one. The Swift codegen plugin now refuses such
a schema with js-bao's sentence,
`[models.<model>.fields.<field>]: Field '<name>' is reserved (<reason>)`, as it
does `type` and `_`-prefixed names, and exits before writing any file; the
record-log pre-check refuses the field with `.documentEntryInvalid`. Matching is
exact: `Save` and `syncStatus` are fine, and `id` stays allowed.

Stored schemas and records still load; the refusal appears at the next
codegen, push or record write. A Swift-only app may hold a field the Swift
struct compiled with — `syncState`, `save`, `delete`, … — that is reserved
only because the JavaScript model breaks on it: it is refused too, so a schema
written for one platform builds on the other. Rename the field and regenerate.

### Your own record-log saves come back smaller

A client writing to a record-log document no longer downloads each of its own
saves back in full. It asks the room for compact acknowledgements when it opens
the document, and for a save the room applied exactly as written the
acknowledgement carries only its log number, epoch, writer and sequence number;
the client derives the row from the save it already holds. A save the room
changed — a field another writer set later, an upsert that resolved to an
existing record — is still acknowledged in full. Rows, sync states and events
are the same as before, and there is nothing to configure. A room that predates
the change ignores the request and keeps acknowledging in full.

### Bulk loads from Swift: `client.documents.ingests`

`client.documents.ingests` drives a bulk load into a record-log document:
`buildChunks(rows:options:)` turns `DocumentIngestRow`s into upload-ready
`DocumentIngestChunk`s (for the same rows, the same decompressed text,
`rows`, `rawBytes`, `firstId`, `lastId` and `index` as the JS client's chunks;
the gzip bytes, and so `bytes` and `sha256`, are each platform's own, and a
chunk whose compressed size passes 8 MiB is split by the platform's compressor,
which can cut it differently), `create(documentId:options:)` opens a session with
`DocumentIngestCreateOptions(mode:models:reserveEpoch:)` (no body when none is
set), and `uploadChunk`, `commit`, `get`, `list` and `abort` drive it.
A refusal throws `HttpError` with the server's code (`INGEST_OPTION_INVALID`,
`INGEST_SESSION_NOT_ABORTABLE`, …); the builder throws `JsBaoError`
`.invalidArgument` for a row or an artifact the platform would refuse.

### Added: a client tool call's wait is a `client_call` step (#4467)

An agent session's steps gain `PrimitiveStepKind.clientCall`: one step per
client tool call the turn waited on, from the call being written until its
answer arrived, with `PrimitiveStep.resolvedByUserId` naming the member whose
answer or cancel made it final. A call that ends unanswered has its step
`failed` with how it ended (`AGENT_CALL_CANCELLED`, `AGENT_CALL_SUPERSEDED`,
`AGENT_CALL_EXPIRED` or the failed turn's code). An earlier client reads the
kind as `.unknown("client_call")`.

### Bursts of record-log saves leave in a few frames

A client now keeps one `record.entries` frame in flight per record-log
document instead of 8 entries. Saves made while it is out leave together as the
next frame, up to 64 entries, so a burst of 200 saves is acknowledged in a few
round trips instead of 25. A lone save leaves as before. Nothing public
changed.

### Session views read a tool call's artifact

`view.artifact(of: part)` answers a tool call's artifact as a `JSONValue`, the
same value whether the server stored it on the part or, being large, as a blob
on the session's document. The blob is downloaded only when `artifact(of:)` is
called; opening, refreshing and `loadOlder()` never read one. It answers `nil`
for a part that is not a tool call or a call with no artifact, and throws the
blob read's error for a failed download and a `DecodingError` for a blob that
is not JSON.

### Breaking: large documents (`documentFormat: 2`) are removed

The platform no longer serves large documents, and the Swift client no longer
holds their code. A create that asks for one — `documents.create`,
`createDocument`, `createWithAlias` and `getOrCreateWithAlias` with
`documentFormat: 2` — throws `JsBaoError(.documentFormatUnsupported)` before
any request. An open whose format resolves to 2, from the local row or from the
server, throws the same code before any frame is sent; the document is left
closed and whatever an older build stored for it stays on the device until
`logout(wipeLocal: true)`. Use `documentFormat: 3` (record-log documents) for
large data; an export of a large document made by an earlier release loads
into a record-log document with
`primitive documents ingest <document-id> --input <export-dir>`.

Removed:

- `JsBaoClientOptions.largeDocumentStorage` and `LargeDocumentStorageOptions`.
- `JsBaoErrorCode.clientUpgradeRequired`, `.format2ReloadRequired`,
  `.format2FoldBroken` and `.format2SnapshotLoadIncomplete`.
- The `.documentSnapshotLoad` and `.documentOfflineWritesResolved` events with
  `DocumentSnapshotLoadEvent` and `DocumentOfflineWritesResolvedEvent`.
- Every public large-document type: `Format2RecordStore`, `Format2Coordinator`,
  `Format2DocumentBinding`, `Format2Transport`, `Format2QueryProjection`,
  `Format2Observer`, `Format2WritePath`, `Format2SnapshotLoader`,
  `Format2StorageCapability`, `OverlayDocument`, `OverlayMutation`,
  `OverlayKeys`, `SnapshotManifest`, `SnapshotChunkReader` and the types they
  carried.
- `DocumentManager.sendLocalUpdate(documentId:update:mergedUpdateCount:claiming:)`
  loses `claiming:`.

`syncStep1` no longer carries `formats` or `manifestVersion`. Kept under their
names, because the record-log store runs on them: `Format2SqlHost`,
`Format2SqlConnection`, `Format2SqlValue`, `Format2Storage`,
`.format2StorageUnavailable`, `.format2QueryScope` and
`.format2ModelNotHydrated`. A refusal frame from the room
(`DOCUMENT_FORMAT_UNSUPPORTED`) now closes the document under the app, as a
format mismatch does.

### Record-log documents receive bulk loads and checkpoint segments as chunks

A `documentFormat: 3` document's bulk loads and the room's checkpoint segment
now reach the Swift client as compressed chunks read through a short-lived
grant, live and on reconnect, rather than as rows over the socket. Listeners
hear a load once per chunk. A save to a record-log document with a field named
`type` or starting with `_` now throws `.documentEntryInvalid` locally ("Field
'…' is reserved … Rename the field."), as the room refuses it. Nothing to
change in apps; give each `JsBaoClient` its own storage directory.

### Breaking: `client.databases` is removed; reach records through a server function

The client's direct database surface is gone: `client.databases` (database
lifecycle, the `DoDb` records handle from `connect`, permissions, group
permissions, operation CRUD and change subscriptions), with `DatabasesAPI`,
`DoDb` and its types, `DatabaseInfo`, `CreateDatabaseParams`,
`UpdateDatabaseParams`, `DatabaseOperationInfo`, `DatabaseChangeEvent` and
`DatabaseSubscribeOptions`. Every `databases/*` route now answers only an app
admin or owner, so an app's own code reads and writes its records in a server
function, which runs with the app's authority. `client.databaseTypeConfigs`
stays for admin tooling; its `metadataAccess` key and the deprecated
initializers that took it are removed, and the server refuses the key.

| Before | Now |
| --- | --- |
| `client.databases.connect(databaseId:)` then `query`, `save`, `count`, `aggregate` on the `DoDb` handle | a server function: `ctx.db(id, "<type>").model("<Model>").query(...)` / `.save(...)`, invoked with `client.functions.invoke` or the generated `<Key>Function` invoker |
| `client.databases.create`, `get`, `list`, `update`, `delete`, `addManager`, `removeManager` | `ctx.api.databases.*` in a server function, or the admin console and `primitive databases` |
| `client.databases.subscribe(...)` | a server function that writes and then publishes with `ctx.channels.publish`; the app joins the channel with `client.subscribeToChannel` |
| `client.databases.createOperation`, `getOperation`, `updateOperation`, `deleteOperation` | the operation's logic as a server function |
| `metadataAccess` on `CreateDatabaseTypeConfigParams`, `UpdateDatabaseTypeConfigParams`, `DatabaseTypeConfigInfo` (`celContextAccess` in the type's TOML), and the type's `defaultAccess` | the function's own `access` gate, and resource metadata categories read as `md.self.<category>.<key>`; `config push` and the type-config routes refuse all three keys by name |

The `db.*` WebSocket frames are retired with subscriptions, so the client
neither routes them nor re-subscribes on reconnect.

### Added: record-log documents (`documentFormat: 3`)

A Swift app can create, open and use a record-log document through the same
model facade as any document (`docs/record-log.md`). Additive only — nothing
existing changes shape:

- `CreateDocumentOptions.documentFormat` accepts `3`; the open resolves a
  document's format before the handshake, through the documents API when this
  device never saw it.
- `DocumentWriteRefusedEvent` gains `writes` (every handed-back write with its
  values) and `conflictingRecord`, both `nil` for a format-2 refusal; the
  existing four-parameter initializer is unchanged, and a second one takes
  both.
- `JsBaoErrorCode` gains, appended: `documentFormatUnsupported`,
  `documentConstraintViolated`, `documentEpochFrozen`, `documentStorePurged`,
  `documentEpochBudget`, `documentEntryTooLarge`, `documentEntryInvalid`,
  `documentEpochNotOpen`, `writeAccessDenied` — the JS client's strings.
- `DynamicModel.save(id:values:changedFields:confirm:)` and
  `CodegenAPI.save(_:id:values:in:changedFields:confirm:)` (async): with
  `confirm: true` on a record-log document, return once the room has
  acknowledged the save.
- `PrimitiveRecord.syncState` (`pending`, `confirmed`, `refused`, or `nil` off
  format 3) and `PrimitiveRecord.recordLogSeq`.
- `transact` on a record-log document lands its saves as one entry.
- A record-log document's store commits saves issued together in one group at
  `synchronous=NORMAL`: an app or process crash loses nothing; an OS crash or
  power loss may lose the last few commits. Format-1 storage keeps the
  provider's own setting.

### Added: a local `aggregate` groups a date field by month, quarter or year (#4266)

`AggregateGroupBy.datePeriod(field:period:)`, with `DatePeriod` `.month`,
`.quarter` or `.year`, buckets a `.date` (or `.string`) field by calendar
period, beside any other `groupBy` levels. Its key in `group` is
`<field>_<period>` and its value `YYYY-MM`, `YYYY-Qn` or `YYYY`, read from the
stored text with no time-zone conversion — the same buckets js-bao answers for
the same stored strings. A missing or non-date value is `.null`. A field of
another type throws `JsBaoError(.invalidArgument)` before anything is read.

```swift
let monthly = try Transaction.aggregate(AggregateOptions(
  groupBy: ["categoryId", .datePeriod(field: "date", period: .month)],
  operations: [AggregateOperation(type: .sum, field: "amount"), AggregateOperation(type: .count)],
  filter: ["date": ["$gte": "2025-11-01", "$lte": "2026-10-31"]]
))
// [["group": ["categoryId": "food", "date_month": "2025-11"], "sum_amount": -50, "count": 2], ...]
```

An exhaustive `switch` over `AggregateGroupBy` in app code needs the new case.

### Breaking: a local `aggregate` answers rows with a `group` (#4347)

`aggregate` on a model (`DynamicModel`, `MultiDocModel`, a generated
model's static `aggregate`) now answers the rows the JavaScript client
answers: each row holds the `groupBy` values under `group`, and every
operation's value beside it.

```swift
// before: ["category": "work", "count": 8]
// after:  ["group": ["category": "work"], "count": 8]
```

- **Migrate:** read a group value as `row["group"]?["category"]` where you
  read `row["category"]`. Operation values stay where they were
  (`row["count"]`, `row["sum_estimatedHours"]`). An aggregate with no
  `groupBy` is one row whose `group` is empty.
- A membership key is written raw: `contains: "a-b"` is `has_tags_a-b`, no
  longer `has_tags_a_b`.
- Two `groupBy` entries that would share a key in `group` (the same field
  twice, two identical memberships, or a field named like a membership key)
  throw `JsBaoError(.invalidArgument)` with
  `Ambiguous aggregation group keys: '<key>' names more than one groupBy level`.
  A repeated membership used to come back as `has_<field>_<value>_1`.
- A `groupBy` field named like an operation key (`count`, `sum_amount`) keeps
  both values: the group value under `group`, the operation's beside it.
- An operation with no value to report is present as `null` rather than
  missing from the row.
- `group` is the row's own key, so an operation whose `outputField` is
  `group` throws `JsBaoError(.invalidArgument)` before anything is read; give
  it another name.

### Breaking: a registered `aggregate` operation's result is rows (#4265)

`DBAggregateResult.result` is now `[[String: JSONValue]]`: one row per group,
each with a `group` object holding the `groupBy` values and every operation's
value beside it (`count`, `<op>_<field>`). `DoDb.aggregate` still returns a
`JSONValue`, now an array of those rows.

### Added: agent session lists and open views stay live (#4380)

`client.agents.sessions.watch(options:)` answers an `AgentSessionList`: the
first page of `list`, kept current as sessions change — new activity and the
unread dot, a read mark from the user's other devices, a rename, a status
change, a member change, a removal or a delete — without polling and without
opening any document. `items` (`AgentSessionWatchedItem`: the list item, read
through directly, and the `members` once a change has named them) are
ordered by last activity, newest first; `loadMore()` reads the next page,
`refresh()` reads the loaded pages again (the list does this itself after
every reconnect, merging each field with what the changes already said),
`onChange` hears every change and `close()` stops it. A `userId` in
`WatchAgentSessionsOptions` throws `.invalidArgument` before any request.

An open view's `info` now follows the same changes (title, last activity,
`hasUnread`, members and status) and is read again after a reconnect;
`AgentSessionInfo`'s `title`, `scope`, `lastActivityAt`, `members` and
`status` are `internal(set) var` for it. `OpenAgentSessionOptions(markRead:
.whileOpen)` marks the session read once it is open and again whenever new
activity arrives while it is open.

`AgentSessionListItem` gains `status: PrimitiveSessionStatus?`, decoded open
and `nil` for an entry written before it was listed, and each change is the
`.agentSessionChanged` event (`AgentSessionChangedEvent`, streamed by
`client.stream(for:)`); a frame that does not decode is dropped with a
warning.

### Added: agent sessions show unseen activity in the list (#4256)

`AgentSessionListItem` and `AgentSessionInfo` carry `hasUnread` and
`lastReadAt`: whether the user has activity in the session they have not
marked read (an agent's answer or pause, a turn's end, or another member's
message or event) and when they last marked it. Mark a session read with
`client.agents.sessions.markRead(sessionId:)`, or `view.markRead()` on an
open session, which also updates the view's `info`. The mark is stored on the
server, so it holds on every device; the user's own messages, events and
cancels never make a session unread for them. `hasUnread` decodes as `false`
when a server does not send it.

### Breaking: `DeferredGrantListResult` drops the `grants` alias (#4282)

#3985 removed the legacy list-envelope keys but missed this page type. The
deprecated `grants` property and the `init(grants:nextCursor:hasMore:)`
initializer are gone, and the decoder reads only `items`, `hasMore` and
`nextCursor`. The server has sent only `items` since #3985, so `grants` was
already an alias of `items`, not a key on the wire.

Migration: read `page.items` where you read `page.grants`, and build pages
with `init(items:nextCursor:hasMore:)`.

### Breaking: `runSync`, `client.prompts`, `client.integrations` and the operation execute methods are removed (#3188)

The client methods that called a member route for a one-request workflow run,
a prompt, an integration or a registered database operation are gone with
those routes. Each piece of work now runs inside a server function the app
calls with `client.functions.invoke`:

| Removed | Use instead |
|---|---|
| `client.workflows.runSync(...)` (both overloads), `RunSyncWorkflowResult`, `RunSyncResult<Output>` | `client.functions.invoke(...)` for a result in one request, or `client.workflows.start(...)` and `client.workflows.waitFor(runId:)` for a workflow run |
| `client.prompts.execute(...)`, `PromptsAPI` and its option and result types | `ctx.prompts.run(...)` inside a function |
| `client.integrations.call(...)`, `IntegrationsAPI` and its request and response types | `ctx.integrations.call(...)` inside a function |
| `client.databases.executeOperation(...)` (both overloads), `ExecuteOperationOptions` | `ctx.db(...)` inside a function |
| `client.databases.executeBatch(...)`, `client.databases.importRows(...)`, `client.databases.importCsv(...)`, `DatabaseBatchOperation`, `DatabaseBatchResult`, `CsvImportOptions`, `CsvImportResult` | write the rows from a function, or `primitive databases import-csv` |
| `client.databases.listOperations(databaseId:)` | `primitive databases operations list` (owner or admin) |

`createOperation`, `getOperation`, `updateOperation`, `deleteOperation` and
`DatabaseOperationInfo` stay unchanged for now; they are removed together with
database operations in a later release. The generated
`workflows codegen --lang swift` invokers no longer carry `runSync`, and the
generated `databases codegen --lang swift` files no longer carry an `Ops`
factory.

### Run an agent's client tools with `view.handleClientTools` (#4263)

Register an `AgentClientToolHandler` per client tool on an `AgentSessionView`,
and the view answers the tool's calls for you: when the active turn is the
current user's, each call of a named tool that waits for its result runs its
handler, and the handler's `AgentClientToolResult` answers it. Calls already
waiting when you register, or found again when the session's document
re-syncs after a reconnect, run too. Build a handler untyped over `JSONValue`,
or with `AgentClientToolHandler.typed` over the generated
`<Base>Tool<Name>Input` / `Output` types; an input that does not decode or an
output that does not encode answers the call with the error.

A thrown error answers the call with its message. A lost race is silent; any
other failed answer reaches `HandleClientToolsOptions.onError`, with the
server's `code` for a refusal and none for an offline or network failure,
which runs again on the next refresh or re-sync. `runningClientToolCalls`
lists the calls a handler is running now. `close()` cancels running handlers
and sends no answer after it.

### Fixed: a large document keeps writing when its epoch moves during a write (#4228)

When the server refused a write it could not integrate just after it sealed
the document's epoch, its `epoch.resync` named the epoch the seal opened, and
the client stopped the document with `FORMAT2_RELOAD_REQUIRED` (plan
`epoch.resync`). The client now asks the server for the document's epochs
again and catches up onto that epoch, as it does when a seal leaves it behind,
then goes on writing with no reload. When the sealed epoch was a bulk load, its
unacknowledged writes wait for the new base instead of being sent across it.

### A large document's string sets are read sorted, and keep every spelling (#3881)

A `stringset` field is a set, and a large document now returns its values in
one order: sorted by Unicode code point (`"Z"` before `"a"`), each value once.
The folded record and `members(model:recordId:field:)` answer that order,
which is the order the server and the JS client return. Two values Swift
`String` calls equal but that are spelled with different code points (`"é"`
as one code point, or as `e` plus a combining accent) stay two values through
an arriving update, a snapshot load and the fold, as they are everywhere else;
removing one leaves the other. A local store written before this release reads
sorted without being rewritten. `OverlayRecordEntry.stringSets` and
`OverlayMutation.stringSetDeltas` key members by `ByteKey`, which now orders
by bytes and can be written as a string literal.

### `client.agents.sessions`: agent sessions from Swift (#3810)

The Swift client carries the agent sessions surface the JS client has, one
operation for one: `list`, `get`, `rename`, `delete`, `addMember`,
`removeMember`, `send` (with file blobs and the turn-context keys `context`,
`timezone` and `locale`), `answer`, `cancel`, `recordEvent`, and `open`, which
answers a live `AgentSessionView`:

```swift
let view = try await client.agents.sessions.open(sessionId: sessionId)
let stop = view.onChange { render(view.messages) }
try await view.send(text: "Plan my week")
```

A refusal throws `HttpError` with the server's code on `serverCode`
(`AGENT_SESSION_NOT_FOUND`, `AGENT_SESSION_PARTICIPANT_ONLY`, …). Two
client-side codes join `JsBaoErrorCode`: `.agentSessionNoActiveTurn` and
`.agentSessionModelNameTaken`. Read a part through its typed `content`; the AI
SDK `uiMessages()` adapter is the JS client's only.

### `me.update` accepts only `http:` and `https:` avatar URLs (#4156)

`client.me.update(params:)` now throws a 400 when the avatar URL is not an
`http:` or `https:` URL, with the message `avatarUrl must be an http or https
URL`. A `javascript:` or `data:` URL used to be stored; it is refused and
nothing is written. `avatarUrl: .clear` still removes the avatar, and an
uploaded avatar (`uploadAvatar(imageData:contentType:)`) is unaffected. The
admin and server-function profile writes apply the same rule.

### Breaking: `validateAccess` no longer answers `DOCUMENT_DELETED` (#4159)

`documents.validateAccess(documentId:userId:)` on a document the server does
not hold — one that was deleted, one that never existed, or one in another
app — now throws an `HttpError` with status 404 and `serverCode` `NOT_FOUND`,
the answer every other document route gives. The old `DOCUMENT_DELETED` code
is gone; an app that matched on it should match on `NOT_FOUND` (or on status
404).

`validateAccess` on a document just made with `documents.create`, whose
create has not reached the server yet, no longer reports it missing. Online,
the call waits for the commit and then answers, so the creator gets
`hasAccess == true` and `permission == .owner`. Offline, when the client goes
offline during the wait, or when the commit has not landed within 30 seconds,
it throws `JsBaoError` with code `.pendingCreate` and
`details["documentId"]`.

A create committed over HTTP now emits `PendingCreateCommittedEvent` even when
the document is not open, as the JS client does; before, only the WebSocket
confirmation emitted it.

### Fixed: an open that waits on the network always settles inside `availabilityWait`, and `setLogLevel` traces it (#4191)

An `openDocument` that has to wait for the server (no local copy, or
`waitForLoad: .network`) now resolves or throws `.networkTimeout` within
`availabilityWait` of starting that wait, whatever is still in flight. The
budget used to start only once the open's first `syncStep1` send returned, so
an open whose send was held up neither resolved nor threw; and a
`syncComplete` that arrived while that send was in flight was missed, leaving
the open to wait out its whole budget for a document that had already synced.

`client.setLogLevel(_:)` now changes every component logger, not only the
client's root one, so a runtime `setLogLevel(.debug)` reaches the document,
HTTP and documents-API lines it used to leave silent. With debug on, an open
logs an `[open]` trace: its start, the local open (origin, local data, whether
it waits), the network wait and its budget, each `syncStep2` download (start,
end, byte count) and apply, and the event that resolved or failed it. A large
document adds its handshake plan and each fold (`[format2] folded`). The
`.networkTimeout` warning now says how far the handshake got. The
`EventEmitter` log category is now `JsBaoClient:EventEmitter`.

### List a user's function runs and a run's steps from `client.functions` (#4145)

`client.functions.listRuns(options:)` answers one page of the function runs the
signed-in user started, as `FunctionRunPage` (`items: [FunctionRunInfo]`,
`hasMore`, `nextCursor`, `scanned`). `FunctionRunListOptions` filters by
`functionKey`, `contextDocId` and `status` (they combine) and pages with
`limit`, `cursor` and `forward`:

```swift
let page = try await client.functions.listRuns(
    options: FunctionRunListOptions(contextDocId: documentId, status: "running")
)
```

`client.functions.listRunSteps(runId:)` answers the run's recorded steps,
oldest first, as `FunctionRunSteps` (`items: [FunctionStepRun]`). A run id that
does not exist or that another user started throws `.notFound`; an empty one
throws `.invalidArgument`.

Both read the new `GET functions/runs` routes and reference no workflow type,
so an app can move off the deprecated `workflows.listRuns` /
`workflows.listStepRuns` now. An item the client cannot decode is dropped
rather than failing the page.

### Breaking: the email sign-in request aliases are removed (#3993)

Email sign-in starts with one call, `auth.emailSignInRequest(email:redirectUri:)`
(or `emailSignInRequest(_: EmailSignInRequestParams)`), which returns
`EmailSignInRequestResult`. It sends one email carrying a 6-digit code and,
when the redirect target is on the app's allow-list, a sign-in link; finish
with `otpVerify` or `magicLinkVerify` as before.

- Removed: `auth.magicLinkRequest`, `auth.otpRequest`, `client.magicLinkRequest`,
  `client.otpRequest`, `MagicLinkRequestParams`, `MagicLinkRequestResult` and
  `OtpRequestResult`. Call `auth.emailSignInRequest(email:redirectUri:)`, with
  a `redirectUri` for an email that carries a link and without one for a
  code-only email.
- Removed: `AuthConfigInfo.magicLinkEnabled` and `AuthConfigInfo.otpEnabled`.
  Read `AuthConfigInfo.emailSignInEnabled`, which now decodes from its own key
  alone (absent reads `false`).
- Renamed: `AppConfigInfo.magicLinkEnabled` is `AppConfigInfo.emailSignInEnabled`,
  including the memberwise initializer's parameter.
- Removed: the `magicLinkRequest:` and `otpRequest:` parameters of
  `AuthAPI.init`. Wire `emailSignInRequest:` instead.

The server no longer serves `POST /auth/magic-link/request` or
`POST /auth/otp/request`, so an older client calling either method gets a 404.

### `HttpClient`'s untyped `request` / `requestRaw` are removed (#4005)

`HttpClient.request(method: String, path:, data: Any?) -> Any?` and
`requestRaw(method: String, path:, data: Any?)` were the last `Any` methods on
the public `HttpClient` class, left over when #2367 removed the client-level
untyped entry points. No app could call them: `HttpClientConfig`'s initializer
is internal, so an `HttpClient` exists only inside `JsBaoClient`. Document
metadata sync and the offline-create commit now read the server's answer
through the typed `Transport` helpers.

One visible difference: a 2xx answer to `syncMetadata` or to a pending-create
commit whose body is not JSON used to be ignored silently. It now fails the
call with an `HttpError` (decoding failure), as it does in the JS client. A
single-document sync that fails this way keeps the local row; only a 404 or
403 evicts.

### Breaking: the database CEL context is removed (#3991)

The per-database `metadata`/`celContext` dict is gone. `DatabaseInfo` no
longer has `metadata` or `celContext`; `CreateDatabaseParams` keeps only its
plain initializer (`title`, `databaseType`, `initialMetadata`); and
`DatabasesAPI` loses `getCelContext`, `updateCelContext`, `getMetadata` and
`updateMetadata`, with the `CelContextResult` type. The server no longer
serves `databases/{databaseId}/metadata`, answers `400` to a create that sends
`metadata` or `celContext`, and refuses a rule naming `database.metadata` or
`database.celContext` when it is saved. The CEL `database` object exposes only
`id`.

Migration: keep per-database values in a resource metadata category. Stamp
them at create with `initialMetadata` (`["settings": ["teamId": .string("t1")]]`),
change them at `resources/database/{databaseId}/metadata/{category}`, and read
them from rules as `md.self.<category>.<key>`.

### Breaking: blob buckets drop `accessPolicy` (#3996)

A bucket's access is `preset` (or a `ruleSetId` for a custom bucket). The
`BlobBucketAccessPolicy` enum and `BlobBucketInfo.accessPolicy` are removed,
and the `accessPolicy:` label is gone from `CreateBlobBucketParams.init` and
`UpdateBlobBucketParams.init`, so a call that passes it no longer compiles.
Read `bucket.preset` and pass `preset:` with the mapped value: `.publicRead` →
`.publicAccess`, `.authenticated` → `.authenticated`, `.ownerOnly` →
`.adminOnly` (it always meant app admins; `.personalUploads` is the preset for
uploader-scoped access). The server refuses a body that still carries
`accessPolicy` with 400 `RETIRED_REQUEST_KEY`. `BlobBucketInfo` now uses
synthesized `Decodable`, so a response from an older server that still
carries the key still decodes.

### A stalled task run ends with `FUNCTION_STALLED`, and its slice shows its last progress (#3766)

The platform now ends a task run whose engine reports it running but which has
shown no progress for 30 minutes past its open step's own timeout and next
retry delay. The run reads `failed` with error code `FUNCTION_STALLED`. A
sleep, a wait, a retry delay and a long step within its own `timeout` never
count.

`FunctionRunSlice` gains four optional properties, `nil` when unknown:
`lastProgressAt`, the newest instant the platform saw the run do anything;
`openStep` and `openStepStartedAt`, the step it is inside; and `parkedAt`, when
it began waiting. The memberwise initializer takes them as trailing defaulted
parameters, so existing calls compile unchanged.

### Breaking: `AnalyticsEventInput.user_created_at_epoch_s` is removed (#4003)

The field was deprecated in the 2026-09-30 release. The server records when
the user joined the app and ignored the value, so the stored property and the
`user_created_at_epoch_s:` initializer parameter are gone, and neither
`asJSONObject()` nor `asDictionary()` emits the key. Delete the argument from
any `AnalyticsEventInput(...)` call.

The other JS removals in this release have no Swift counterpart: `waitForSync`
was already removed (#2367), and the rest never existed here.

### Breaking: page types carry `nextCursor` only (#3985)

Every list endpoint answers `{ items, hasMore, nextCursor? }`; the server no
longer sends a `cursor` alias of `nextCursor` or a `documents` key beside
`items`. The page types follow: the deprecated `cursor` property and the
`cursor:` initializer parameter are gone from `PaginatedResult`,
`DocumentListPage`, `SharedDocumentListResult`, `DocumentBlobListResult`,
`BucketBlobListResult`, `InvitationListResult` and `ListWorkflowRunsResult`,
and their decoders read only `items`, `hasMore` and `nextCursor`.
`NotificationListResult` replaces `cursor` with `hasMore` and `nextCursor`.

Migration: read `page.nextCursor` where you read `page.cursor`, and build
pages with `nextCursor:`. The request parameter is still named `cursor`.

### HTTP calls throw `.offline` while networking is off (#4025)

An HTTP call made while the client may not use the network now throws
`JsBaoError` with code `.offline` and does not attempt the request. That is
the case when the app pinned `.offline`, and in `.auto` when no network is
reachable. Before, the request went out anyway: it failed in transit with
`JsBaoNetworkError`, or, with the mode pinned `.offline` and a network
available, it succeeded. The JS client already behaved this way (`OFFLINE`).

This covers every namespace (`client.documents`, `client.me`,
`client.databases`, …) and `client.request`, `requestJSON` and `requestData`.
The error's `details` carry `method` and `path`. A request that is attempted
and fails in transit still throws `JsBaoNetworkError`. Calls in `client.auth`
and the blob manager's queued uploads and downloads are not gated.

If you catch `JsBaoNetworkError` to detect "no network", also catch
`JsBaoError` with code `.offline`.

### Breaking: collection `contextId` is removed (#3926)

`CollectionInfo.contextId`, `CreateCollectionParams.contextId` and the
deprecated `CreateCollectionParams(…, contextId:)` initializer are gone. The
server no longer returns the field and refuses a create that sends it.

Migration: bind the collection with a resource metadata category instead —
declare the category, list it in the collection type config's
`metadataManifest`, pass it as `initialMetadata` when you create the collection,
and read it in rules as `md.self.<category>.<key>`. Copy the value of any
existing collection into that category before the release that removes the
field is deployed; the collections docs ("Migrating off `contextId`") give the
recipe.

### The blocking `locks.acquire` waits server-side (#3930)

`acquire(key:ttl:timeout:owner:)` now asks the server to wait for the key on
every poll (`waitMs`, at most 30 s and never more than the time left), so a
release is noticed within a second and a wait costs one acquire attempt per
half-minute rather than one per poll. The signature, the backoff after an
early answer, the 429 handling and the `.lockTimeout` error are unchanged, and
`tryAcquire` sends exactly the body it did. Additive: nothing to migrate.

### Breaking: the direct LLM and Gemini sub-APIs are removed (#3857)

All LLM access goes through prompts. `client.llm` and `client.gemini` are gone,
with `LlmAPI`, `GeminiAPI` and their types (`ChatMessage` and the `Gemini*`
request and response types), and `JsBaoErrorCode.geminiError`. The server no
longer serves the `llm/*` and `gemini/*` app routes they called.

`client.llmAnalyticsContext` and `client.geminiAnalyticsContext` go with them:
they existed only so those two sub-APIs could log. The public
`AnalyticsContext` type stays, and is still constructible for your own feature
code; `client.analytics` is unchanged.

Migration: define a prompt and run it — `client.prompts` from the app, or
`ctx.prompts.run` from a server function. A prompt carries its own access rule,
model and analytics.

### The alias creates take `documentFormat`, `tags` and `metadata` (#3757)

`CreateWithAliasOptions` carried only `title` and `alias`, and
`GetOrCreateWithAliasOptions` only `alias`, `title` and `tags` — so a Swift app
that creates every document as a large document could not make a tagged large
document behind an alias in one call. Doing it by hand (resolve the alias, create,
write the tags) reopens the race the idempotent route exists to close.

- `CreateWithAliasOptions` gains `tags`, `metadata` and `documentFormat`;
  `GetOrCreateWithAliasOptions` gains `documentFormat` and `metadata`. Every new
  parameter is defaulted, so **existing initializer calls compile unchanged**,
  and each is encoded only when set — an empty `tags` is not sent as a key, which
  matches the JS client.
- `CreateWithAliasResult` and `GetOrCreateWithAliasResult` gain
  `documentFormat`, `tags` and `metadata`, all optional. A response that carries
  none of them still decodes, as every response before this one did.
- On `getOrCreateWithAlias` a stated `documentFormat` is also a statement about
  the document the alias already names: a stored format that differs fails with
  `HttpError.serverCode == "DOCUMENT_FORMAT_MISMATCH"` and creates nothing, one
  that agrees is echoed. State no format and an existing binding is answered
  exactly as before. A new server code needs no enum case — branch on
  `serverCode`.
- **`CreateDocumentOptions` no longer encodes `localOnly`.** It is a client-side
  flag the server never read, and the wired create path never sent it; only the
  isolated `DocumentsAPI.create` fallback did, because the property is a
  non-optional `Bool`. All three server create routes now refuse a top-level body
  key they do not read (`VALIDATION_FAILED`), so that body would have been
  refused for a flag that meant nothing to the server. The property itself is
  unchanged and `documents.open`'s local-only rules read it as before; only the
  encoding moved. If you build a `POST /documents` body by hand, send only keys
  the route reads.
- See `docs/large-documents.md` for the copyable alias create.

### A document the platform serves in another format is refused, not mis-served (#3764)

The client records a document's format on its local row at create time and binds
by it; the platform resolves the format independently. Neither side told the
other, so a believed-large document served ordinary frames recorded
`noteHandshakeWithoutEpochInfo` and carried on — the app saw a document that
looked empty, with nothing to search the code for.

- **`syncStep1` carries `documentFormat`** when the local row names one, beside
  `formats` and `manifestVersion`. Absent when nothing knows, in which case the
  handshake is byte for byte what it was.
- **`JsBaoErrorCode.documentFormatMismatch`** (`DOCUMENT_FORMAT_MISMATCH`, the
  JavaScript client's string) is thrown by a waiting `openDocument`, with
  `documentId`, `declared` and `actual` in `details`. The socket is NOT closed —
  unlike `clientUpgradeRequired`, this refusal is about one document — so the
  reconnect policy is untouched and no close code is involved.
- **`DocumentFormatMismatchEvent`** (`document:format-mismatch`, the JavaScript
  client's event by that name) carries `documentId`, `declared`, `actual` and the
  error, whether or not an open was waiting. A document with no open waiting is
  CLOSED under the app when it fires, with its store, its rows and its
  unacknowledged writes intact.
- **Diagnose before you act.** Read `declared`, `actual` and the server's
  `Document format disagreement` line. Evicting the document clears a stale local
  row and HIDES a format the platform has mis-pinned, whose next open would then
  declare nothing.

The refusal lasts one open cycle. While it stands the document sends no
handshake and no queued update, and `openDocument` throws the same error rather
than waiting out its availability budget for a handshake this client will not
send; `closeDocument` and `documents.evict` end the refusal, and the next open
asks the platform afresh. The teardown evicts nothing whichever route it takes —
including for a document opened with `retainLocal: false`, which evicts at close
every other way it can be closed.

The behaviour an existing app can notice: an `openDocument` that used to be
served a document in the wrong shape now throws, and a document already open can
be closed under the app. Both are the point — the alternative is reading the
wrong document silently.

### `AggregateOptions` takes `documents` (#3760)

`query` and `count` have always taken a several-document scope; `aggregate`
did not, so a model with members in both an ordinary and a large document
could be refused with `FORMAT2_QUERY_SCOPE` and had no way to be scoped —
and the documents page told you to use a `QueryOptions(documents:)` that
`aggregate` does not take.

- `AggregateOptions.documents: [String]?`, appended last in the struct and its
  `init` with a default of `nil`, so every existing call site compiles
  unchanged. It means what `QueryOptions.documents` means: a list, with an
  explicit empty list matching nothing.
- On a model bound to ONE document the option NARROWS rather than replaces.
  `BaoModelQueryEngine.aggregate` combines it with `scopedToDocId` as `query`
  and `count` combine theirs, instead of selecting between them: a member of
  document A asked for `[B]` now answers no groups, where before it answered
  B's rows while the same option on `query` answered none.
- The format-2 delegate narrows by the caller's value instead of overwriting
  it, for `query`, `queryPaged` and `aggregate` alike. A read on a member of A
  that named another document was answered with A's rows; it answers nothing
  now. Apps that passed `documents` to a member bound to one document — rather
  than to the shared `MultiDocModel` facade, which is what the option is for —
  will see that change.

### Reopening a large document no longer folds its whole overlay (#3782)

A large document bound at open caught every registered model up by folding
its WHOLE current-epoch overlay into the local store, on every open — for a
document that has never rotated, the document. The store now keeps
`_epoch.folded_state`, the overlay's state vector at the last fold and the
models it covered, in the form the JavaScript client writes, and every fold
stamps it in its own transaction.

- An open whose overlay is unchanged since the last fold folds nothing, and
  registering the models it covers folds nothing either. A model the stamp
  never covered is caught up on its own; an overlay that moved (the window a
  crash can leave between the document's persist and its fold) is caught up
  whole, as before.
- An existing database gains the column on its first open with this build
  and keeps every row; that first open folds the whole overlay once.
- Nothing an app calls changed.

### `DocumentWriteRefusedEvent` now fires for EVERY refused write (#3758)

Past a large document's offline write window, the verbs that cannot throw —
`delete(id:)`, a `PrimitiveRecord` field setter, an explicit clear — emitted
`DocumentWriteRefusedEvent` and the ones that can throw were silent on that
channel. The JavaScript client, where every verb throws, had no such channel
at all, so one rule had two designs and an app running both clients handled
the refusal twice.

One rule now, on both clients: **every** local write the window refuses raises
`DocumentWriteRefusedEvent` (`document:write-refused`), and a verb that can
throw throws the same error as well.

- `create`, `update`, `save`, `upsert`, `addStringsetMember` and
  `removeStringsetMember` now raise the event in addition to throwing
  `JsBaoError(.documentOfflineWindowExpired)`. **An app already subscribed to
  `DocumentWriteRefusedEvent` will start hearing about writes it also catches
  at the call site** — that is the one behaviour an existing app can notice.
  The payload, the error and the thrown code are unchanged.
- The refusal is captured at the write path's gate, the single boundary every
  door runs through, so it is reported exactly once per refused write.
  `Format2ModelDelegate.quietly` no longer reports; it only swallows.
- The event is delivered after the document's outermost operation has released
  its lock, never under it, so a handler may read any document — including the
  refusing one. Subscribers run synchronously inside `emit`, so before this a
  report delivered at the gate would have run application code under the
  document's lock.

Ordinary (format 1) documents are unchanged: they have no offline window and
raise nothing.

### Fixed: a large document can no longer be created local-only (#3759)

`createDocument(CreateDocumentOptions(localOnly: true, documentFormat: 2))`
used to succeed. It wrote a local metadata row naming both, never committed
it, and the failure surfaced later at open — far from the call that caused it.
A large document's records live in a store the server's room opens, which a
local-only document never reaches, so the combination is not a document that
syncs late: it is one that can never work.

**A create that used to succeed now throws.** The combination raises
`JsBaoError(code: .localOnlyUnsupportedOption)` — `LOCAL_ONLY_UNSUPPORTED_OPTION`
on the wire, the code and the message the JavaScript client has always used —
before any local state is written: no metadata row, no pending create, no
local-only classification, no `DocumentMetadataChangedEvent`. Every door
refuses it the same way: `client.createDocument`, `client.documents.create`,
`DocumentManager.createLocalDocument`, and `DocumentsAPI.create` constructed
without an owning client, which used to post the option to a server that does
not read it.

If you have an app passing both, drop `localOnly` to keep the large document
or drop `documentFormat` to keep the local-only one. Everything else is
unchanged: `localOnly: true` on its own, `localOnly: true` with
`documentFormat: 1`, and `documentFormat: 2` on a document that syncs all
create exactly as before. See `docs/large-documents.md`.

### Fixed: `functions.waitFor` no longer calls a live run missing (#3661)

`waitFor(runId:)` called straight after `functions.start` could throw
`.notFound` — `Function run <id> not found` — within a second, for a run that
was `running` and went on to complete. The wait ended on the first 404, and the
run-status route answers 404 both for a run id that names no run and for a
live, unsettled run whose instance the platform cannot see yet, which is what a
run that has just started looks like.

The wait now tells the two apart by the body the route sent. A run the platform
can see and cannot probe is polled to your own `FunctionWaitOptions.timeout`,
and a run id that resolves to nothing is retried for three seconds — long
enough for an eventually consistent read to catch up with a run that has just
been created — before the same `.notFound` it always threw. A wait that ends
while its last read was a not-found reports that `.notFound` rather than
`.workflowWaitTimeout`; a run that is merely slow still raises the timeout.

`functions.getStatus` is unchanged: one read, reporting what it read. Its
thrown `JsBaoError` now carries `details["reason"]` — `"instance-unseen"` or
`"no-run"` — beside the unchanged code and message, and
`FunctionRunStatusClassifier` is the same reading as a public type.

### A unique constraint fires only for a row the query can read (#3252)

**Behavior change, no API change.** The `_uniqueIdx_*` maps are a cache over
the records, not the record store, and on a fresh replica the two can disagree:
an index entry can name a record whose structs have not landed yet, or one a
field change or delete left behind. `Model.query()` then returned no row for a
value while `save(in:)` was refused with `UniqueConstraintViolationError` for
exactly that value — the index knew a row nothing else could read.

An index entry now counts only when its owner is *readable*: the record exists
in the document and its stored fields still build the claimed key. A stale
entry is a miss for `save(in:)`, `create`, `update`, `save(in:upsertOn:)`,
`upsertByUnique` (including the cross-document search behind the generated
`upsertByUnique(in:)`) and `findByUnique`; the write lands and rewrites the
entry to the record that holds the value. When the constraint does fire, the
record the error cites is one `query` on the constraint field and `find` return
— the violation path writes that row to the query mirror again before throwing.

The reverse holds too: a row `query` returns for the value is a match even
when the index does not name it — a stale entry pointing elsewhere, or a
record written before index maintenance. Every lookup above falls back to the
query mirror on an index miss (as js-bao's `save()` already did) and accepts a
mirror row only if the record store still holds it with that value, so a stale
entry cannot let a duplicate in beside a readable row, and `upsertByUnique` /
`save(in:upsertOn:)` merge into that row rather than inserting beside it.

Unchanged: a readable owner still refuses the write, and two records that end
up holding one value after a merge are still reconciled to the larger id.

### `DocumentContext.close` reports whether the local data was evicted (#3589)

**Additive, source-compatible.** `DocumentContext.close(options:)` returned
`Void` and discarded the `CloseDocumentResult` its own callee produced, so a
caller holding a per-document handle could not tell an `evictLocal: true`
close that kept the local data from one that evicted it. It now returns
`CloseDocumentResult`, forwarding whatever `client.closeDocument` decided —
`evicted: false` while the server is still missing this client's writes
(#961, #2668), and `evicted: false` when the handle's client is already gone,
the nil handling `DocumentsAPI.close` uses. The method is
`@discardableResult`, so an existing `await ctx.close()` keeps compiling
unchanged and takes no `[#no-usage]` warning. The two Swift paths beside it —
`client.closeDocument` and `documents.close` — already reported this; the
handle was the one that did not.

`client.closeDocument` itself got its `@discardableResult` back in the same
change. The attribute had been separated from its declaration by a helper
inserted between them (#3437), so it bound to that `Void` helper instead and
every caller ignoring the close result took a `[#no-usage]` warning. Nothing
about the method changed; discarding its result is legal again.

### A slice says how often the platform reset the run: `resets`, `lastResetAt`, `lastResetCause` (#3566)

**Additive.** A platform deploy resets the engine's Durable Object under every
executing slice, and an isolate eviction does the same. The engine re-runs the
interrupted step as a further attempt, so a run that was reset and then
finished reads `completed` with no failure and no error code — the reset left
no trace a caller could see. `FunctionRunSlice` (and the workflow surface's
`WorkflowSliceInfo`, its alias) now carries three fields that record it:

- `resets` (`Int`) — how many of this run's slices the platform tore down and
  restarted. `0` for a run nothing reset, and for a server that predates the
  field: the server defaults all three columns in one place, so a task run
  started before they existed reads a zero count rather than losing the whole
  slice block.
- `lastResetAt` (`Int?`) — when the most recent reset was counted, epoch ms;
  `nil` until there is one.
- `lastResetCause` (`String?`) — `"code-updated"` when the platform build
  changed underneath the run, `"evicted"` when the runtime said the isolate
  was reset, `"unknown"` when the platform saw a teardown it could not
  attribute. A plain `String`, so a server-added spelling never turns a status
  read into a decode failure.

The same block reaches the status route, the admin runs list and the admin
single-run read, so what the client decodes is what `primitive functions runs`
prints.

### Breaking: `client.functions` answers a function-native run status (#3565)

`functions.getStatus`, `functions.waitFor` and `functions.terminate` answered
the WORKFLOW status types, so a caller polling a function run read a
`skipReason` and a `run.workflowId` the server can never set for a function,
and a missing run reported itself as a missing WORKFLOW run. They now answer
`FunctionRunStatus` and, on the typed overloads, `FunctionRunResult<Output>`.
`FunctionsAPI` holds no `WorkflowsAPI` and posts the two control routes itself.

Nothing on `client.workflows` moves, and no route or published schema moves.
There is no compatibility shim: reading this file is the whole mitigation for
a break on this package (see the note above), and a deprecated overload would
be a second way to say one thing.

| Before | Now |
|---|---|
| `status.failure?.message` | `status.error?.message` |
| `status.failure?.details?["code"]` | `status.error?.code` |
| `status.failure?.name` | `status.error?.name` — **absent** for a failure read off the persisted row (the platform keeps only the message there and labels it `WorkflowError`, which this client drops) |
| `status.error` (the message as a `String?`) | `status.error` IS the structured `FunctionRunError` |
| `status.skipReason` | gone — a function run never declares a lock |
| `status.run?.workflowId` / `workflowKey` / `revisionId` / `failedStepId` / `failedStepKind` / `failedStepErrorTitle` | gone — the server never set them for a function row |
| `WorkflowStatusResult` / `WorkflowStatus<Output>` | `FunctionRunStatus` / `FunctionRunResult<Output>` |
| `WaitForWorkflowResult` / `WaitForResult<Output>` | `FunctionRunStatus` / `FunctionRunResult<Output>` |
| `WaitForWorkflowOptions(timeout:)` | `FunctionWaitOptions(timeout:)` |
| `FunctionsAPI(transport:workflows:)` | `FunctionsAPI(transport:)` |
| `WaitForWorkflowResult.terminalStatuses.contains(status)` | `status.isTerminal` |

New and additive on the same type: `run?.functionId`, `functionKey`,
`executionPrincipal`, `parentFunctionKey`, `parentRunId`, `nestDepth`,
`errorCode`; `outputTruncated`; `slice` as `FunctionRunSlice`.

`waitFor` settles on exactly `completed`, `failed` and `terminated`. A run
reporting `missing` throws `.notFound`; a run reporting one of the DSL-only
states — reachable only by handing the method a DSL run id, which is not
refused — throws `.invalidArgument` naming the status. Every message these
three methods mint is function-worded; the thrown CODES are unchanged.

`terminate` now tells two 404s apart. A run it cannot find is `.notFound`
naming the function key and the run key; a run that EXISTS and that the engine
could not stop is `.unavailable`, carrying the engine's own diagnostic verbatim
after the message. Only the second means "try again".

The generated per-key Swift invokers answer `FunctionRunResult<<Key>Output>`
from `getStatus`, `waitFor` and `terminate`, and take
`FunctionWaitOptions? = nil`. Re-run `primitive functions codegen`.

### Fixed: a `number` field past 2^53 reached the CRDT wrong, and past 2^63 aborted the process (#3456)

Saving a record whose `number` field held a finite `Double` at or above `2^63`
— any `UInt64` in the top half of its range, so roughly half of
`UInt64.random(in: 1...UInt64.max)` — crashed the app with `EXC_CRASH
(SIGABRT)` and a Rust panic inside the CRDT write. There was no Swift error to
catch: the abort came from `Any::from_json(...).unwrap()` in yniffi, whose
parser reads a bare integer literal as an `i64` and rejects anything past its
range (`Value 13000000000000000000 out of range for i64`). ECMA-262 prints full
digits up to 1e21, so the whole band `[2^63, 1e21)` arrived as such a literal.

The band just below had a quieter version of the same defect. `Any::try_from`
turns an integer literal into an `Any::Number(f64)` only up to
`F64_MAX_SAFE_INTEGER` (`2^53 - 1`) and into an `Any::BigInt(i64)` above it,
which yrs encodes as lib0 type 122 and yjs's `readAny` decodes as a JS
`bigint`. Every Swift write of an integer in `(2^53, 2^63)` therefore reached
JS clients and the server's document projection as a `bigint` — a type nothing
there expects, since `JSON.stringify` throws on one and no
`typeof value === "number"` check matches it — where a JS client writing the
same number sends a float64.

Nothing to change in an app. The encoder now sends every bare integer literal
above `Number.MAX_SAFE_INTEGER` in `<significand>e<exponent>` form —
`13000000000000000000` goes as `13e18` — which takes the parser's float branch,
and the value lands as the same `f64` a JS client writing that number produces.
Integers within the safe band, fractional values and values from `1e+21` up
keep their exact previous bytes, as do the unique-index keys — those are Y.Map
keys, never parsed as JSON, and they stay byte-identical to js-bao's
`String(value)` so a Swift-written index entry still collides with a JS-written
one. Non-finite values (`NaN`, `±Infinity`) are still skipped on write,
unchanged.

The significand is chosen, not just printed, because that float branch is not
correctly rounded: it reads the digits into a `u64` and computes
`significand as f64 * 10^exponent`, so a significand past `2^53` is rounded
before the scaling. The obvious encoding — the JS digits with `.0` appended —
lands on the wrong `Double` for a minority of the band
(`70338045433163640.0` stores `70338045433163632`), which would both change a
value the app never wrote and leave the unique-index key, built from the value
the app DID write, describing something the record does not hold. The encoder
instead picks the shortest significand the parser's own arithmetic reproduces
exactly, so a saved number reads back bit for bit.

Above `2^64` about one `Double` in 1500 is out of that parser's reach
altogether. Saving one now throws a `JsBaoError` (`.invalidArgument`) naming
the field, before anything is written — the alternative the issue asks for,
instead of the process abort it used to be. Round the value, or store exact
integers past `2^53` in a `string` field, as you would in JS.

### Fixed: a session could be left signed in to a socket that would not open (#3437)

A reconnect the client asked for itself is no longer read as the server
refusing its token. The socket rebuild that a raised receive limit forces
(#3436 — `URLSessionWebSocketTask.maximumMessageSize` is only honoured before a
task is resumed) could land on a connection whose handshake had not completed
yet, which looks exactly like a rejected upgrade. The auth recovery then
refreshed a token nobody had rejected, and a client holding a fixed token — one
constructed with a JWT, or one that hydrated a persisted JWT with no refresh
token beside it — got a 401 and stopped reconnecting altogether.

Nothing to change in an app: the transport now tells the recovery policy which
closes are its own, and a close this client made is skipped whatever the
handshake state. A close the SERVER makes is judged exactly as before.

### Large documents reload from a base, cross a bulk load, and fit the device (#3437, phase C)

**Additive on every signature.** Phases A and B made a rotation a non-event.
This closes the three states that were still a dead end.

- **A refused chain reloads instead of stopping.** When the sealed chain
  between this client and the room cannot be trusted and the room has a base
  past everything this client has crossed, the document is rebuilt from it: the
  merged view AND its query tables are discarded, the base is loaded whole, and
  every sealed overlay from the base's epoch through the room's is applied
  above it. A base announced while the room kept rotating is short of the
  document without them. Only with no base on offer is the document stopped,
  and a later `snapshot.ready` is the retry.
- **A dropped delete asks for a base rather than half-applying.** When a
  replay's resolution would drop a delete, the record has to be there again —
  which a merged view the delete has already been folded into cannot manage. The
  judgement says so, nothing is forgotten, and the reload is what carries the
  verdict out.
- **A bulk load is followed, not refused.** A seal carrying `baseDiscontinuity`
  is recorded durably before the move; the move defers its carry and withholds
  the owed sequences, so nothing gets acknowledged before anything has judged
  it. Reads keep answering and local writes keep committing meanwhile. When the
  base the ingest produced is announced the document rebuilds from it and judges
  the deferred writes by PRESENCE — the only fact a replaced range leaves —
  surfacing each as a `bulkIngest` notice on the usual event. A relaunch in
  between keeps those writes off the overlay until the rebuild has judged them.
- **The device's room is measured before the first chunk.** A base load reads
  the capacity the system will give important data on the volume the client's
  database is on and plans against it: everything fits (or nothing is reported)
  → whole; not everything but your configured models do → those, with a log line
  naming what was left behind; not even those → `.format2StorageUnavailable`
  with reason `over-quota`, before a byte is fetched. The cap is durable across
  a relaunch and across a reload, and a model this device does not hold refuses
  every read by name rather than answering from a fragment.
- `JsBaoClientOptions.largeDocumentStorage` (`LargeDocumentStorageOptions`)
  mirrors js-bao's option: `capability` overrides the probe, `models` names what
  is worth keeping. Both optional; an app that configures neither gets the
  probe and a refusal where a cap had nothing to cap to.
- `Format2QueryProjection` marks and rows are now taken with the merged view
  when it is discarded, so `query`, `count`, `aggregate` and the stringset index
  can no longer show a record the replacement base does not carry after
  `find(id:)` reports it gone.

Still owed and recorded under principle 11: Swift ingest and inspection verbs,
and web-admin views. An operator drives a bulk load and inspects snapshot
builds from the CLI.

### Large documents catch up over the sealed chain and judge what was written offline (#3437, phase B)

**Additive on every signature.** Phase A made a rotation a non-event for a
client that was CONNECTED. This does the same for one that was away.

- **A client behind the room catches up instead of stopping.** The overlays
  sealed between the epoch it holds and the one the room is on are applied
  oldest first — bounded, rotation-sized artifacts, no base over the wire —
  and then the document moves. A cold client whose base was cut below the
  room's epoch applies the same chain above the base. A chain that cannot be
  trusted (a gap, a pruned archive) or cannot be read twice still stops the
  document, with `details.plan` naming why.
- **Nothing the room sends for its current epoch reaches a held overlay.**
  While a document is behind the room its inbound frames are dropped and its
  outbound queue is held: the overlay belongs to an epoch the room has
  archived, and the move reads this client's owed values off it. The frames
  come back with the fresh overlay's resync; the writes commit locally as
  before.
- **An offline write is judged, not replayed blind.** A returning client's
  unacknowledged writes are weighed against the sealed overlays it just
  applied: clearly older than the online write they raced, they are DROPPED;
  ambiguous, they stand and are reported; onto a record deleted meanwhile,
  dropped whatever the clock says; with no chain to check, kept as
  `unverifiable`. Nothing is dropped on a clock with no measured server
  offset.
- `DocumentOfflineWritesResolvedEvent` (`documentOfflineWritesResolved`, the
  JS client's own key) carries what did not simply apply — `documentId`,
  `epoch` and `notices`. Silence means every offline write replayed cleanly:
  the event carries notices or it is not sent.
- While a judgement is owed those sequences are withheld from every claim, so
  the room cannot acknowledge a write whose content no frame carries; and the
  debt is durable, so a relaunch in that window keeps the writes off the
  overlay until the chain has been re-read and judged.

### Large documents follow a seal, replay a relaunch's writes, and go read-only past the offline window (#3437, phase A)

**Additive on every signature, with two behaviours an existing app can
notice** — both listed below. A large document used to STOP the moment its
room rotated: reads kept answering, the pending log was kept, but writes were
refused with `FORMAT2_RELOAD_REQUIRED` until the next open reloaded from a
covering base. It follows the rotation now.

- **A seal is followed, not a stop.** The client moves onto a fresh epoch
  overlay carrying exactly the writes the server has not acknowledged, and
  goes on writing. An acknowledged write does not travel: it is already in the
  server's records table and in this client's merged view, and re-sending it
  would re-seed the new epoch, which is what rotation exists to prevent.
- **A relaunch replays what the previous instance owed.** The client id is
  minted per `JsBaoClient` instance, so the previous instance's unacknowledged
  writes were invisible to the next one — never carried, never replayed, never
  acknowledged. They are adopted at the bind now, classified key by key
  against what the overlay held when they were written, and the ones still
  owed are put back and claimed on the join.
- **Past the offline write window a document is READ-ONLY.** The window is the
  server's number, delivered on `epoch.info` and persisted locally: 7 days by
  default, clamped to 1–14 — the same range overlay retention prunes archives
  by, which is what an offline write is replayed across. (#3436 stored 30 days
  unclamped, so a Swift app went on accepting writes for three weeks after the
  server could no longer place them.) Reads keep answering, and a sync
  restores writes at once.
- `JsBaoErrorCode.documentOfflineWindowExpired`
  (`DOCUMENT_OFFLINE_WINDOW_EXPIRED`, the JS client's own string).
  `Model.create`, `update`, `save`, `addStringsetMember` and
  `removeStringsetMember` throw it, with `lastSyncAt`, `windowDays` and
  `overdueMs` in `details`.
- `DocumentWriteRefusedEvent` (`document:write-refused`), the channel for the
  mutations that CANNOT throw.

**Two behaviours to know about before you take this update:**

1. **The `YDocument` an app holds for a large document is replaced at a
   rotation.** For a large document that handle IS the current epoch's
   overlay, not the document, so following a seal means putting a fresh one in
   its place. Writes on a handle kept from before a move are not forwarded.
   Read a large document's records through the model facade (`Note.find(id:)`,
   `Note.query(...)`), which follows the replacement; the raw handle is not a
   stable way to reach them.
2. **A non-throwing mutation past the offline window now does nothing.**
   `Model.delete(id:)`, a `PrimitiveRecord` field assignment
   (`record["title"] = .string("x")`) and an explicit clear
   (`record["title"] = nil`) are declared without `throws` and cannot report a
   refusal, so they emit `DocumentWriteRefusedEvent` and log one warn line
   instead. Before this there was no refusal at all. Subscribe if your app
   needs to know:

   ```swift
   subscription = client.observeOnMainActor(DocumentWriteRefusedEvent.self) { event in
       // event.error.code == .documentOfflineWindowExpired
       banner.show("\(event.model) \(event.recordId) was not saved: \(event.error.message)")
   }
   ```

Still owed by the rest of #3437: applying the sealed overlay chain for a
client behind the room, recency-aware offline replay and its
`DocumentOfflineWritesResolvedEvent`, the `baseDiscontinuity` reload, and the
on-device storage cap. Still deferred under principle 11: Swift ingest and
inspection verbs, and web-admin views, which stay CLI-only.

### Large documents open on Swift (#3436)

**Additive.** A large document (`documentFormat: 2`) could not be opened from
Swift at all: the client did not declare the formats it reads, so a room
hosting one closed the socket with `CLIENT_UPGRADE_REQUIRED` (4426) and the
client reconnected forever. It now opens one, holds it, writes to it and
streams in its base snapshot. An ordinary document is untouched: a client that
never opens a large document builds none of this — no record store, no
observer, no extra table in its database.

See [`docs/large-documents.md`](docs/large-documents.md) for the whole surface.
In brief:

- `CreateDocumentOptions.documentFormat` and `DocumentInfo.documentFormat`.
- Every `syncStep1` declares `formats: [1, 2]` and `manifestVersion: 3`; a 4426
  close emits `ConnectionErrorEvent(messageType: "syncStep1")`, fails the
  waiting `openDocument` with `.clientUpgradeRequired`, and is never
  reconnected on.
- A large document's records live in the client's SQLite store, with the same
  overlay fold the server and the JS client use — held to them by a parity
  check that runs both implementations over the same input.
- The resumable, digest-checked cold load of a base snapshot, reported through
  the new `DocumentSnapshotLoadEvent` (`document:snapshot-load`).
- Nine new `JsBaoErrorCode` cases, spelled as the JS client spells them:
  `clientUpgradeRequired`, `format2StorageUnavailable`, `format2ReloadRequired`,
  `format2QueryScope`, `format2ModelNotHydrated`, `format2FoldBroken`,
  `snapshotManifestInvalid`, `snapshotManifestUnsupported`,
  `format2SnapshotLoadIncomplete`.
- A large document needs `.sqlite` storage: opening one on a `.memory` client
  throws `.format2StorageUnavailable` before any frame goes out.

Deferred to #3437, whose phase A has since landed the epoch handoff for a
CONNECTED client, pending-op adoption and the read-only window (see the entry
above): what remains there is the sealed chain for a client BEHIND the room,
offline replay, the `baseDiscontinuity` reload and the device storage cap.
Deferred under principle 11: Swift ingest and inspection verbs, which stay
CLI-only.

### `WorkflowStatusResult` carries the task run's slice block: `WorkflowSliceInfo` (#3388)

**Additive.** `functions.getStatus`, `workflows.getStatus` and both clients'
`terminate` now decode a `slice` field alongside `status` and `run`: the
current slice's id, when it started and settled, how it settled, and the
credential-refresh bookkeeping `primitive functions runs` already showed as
its `REFRESHES` column.

- `WorkflowStatusResult.slice` and the typed `WorkflowStatus<Output>.slice`,
  both `WorkflowSliceInfo?`. `nil` for a request invocation and for a DSL
  workflow run — neither carries a `slice` key on the wire — not "this run
  never refreshed".
- `WorkflowSliceInfo`: `sliceId` (the one field the server always fills),
  `startedAt`, `ceilingAt` (this slice's own 12-hour bound, not a deadline for
  the run — a run that hibernates and wakes continues in a later slice with a
  fresh ceiling), `settledAt`, `settledStatus` (`"completed"` / `"failed"` /
  `"cpu-yield"` / … as a plain `String`, so a server-added spelling never
  turns a status read into a decode failure), `lastRefreshAt`, `refreshCount`.
  Timestamps are epoch milliseconds, matching the route rather than the
  ISO-8601 strings a run record carries.
- A `slice` block this client cannot read — the wrong shape, a non-numeric
  timestamp — is dropped rather than invented: the field reads `nil`, the
  rest of the status decodes normally, and no zero refresh count is
  fabricated.

### A stalled document keeps retrying, and the app hears about it (#3390)

**Additive.** A document whose `syncComplete` never arrived could stop
converging: the watchdog re-sent `syncStep1` once, and when that single
attempt could not start a cycle — the transport down, a claim from an earlier
cycle still held, the send throwing — nothing was left armed. The document
rendered stale state until the process restarted, and nothing reached the app.

- The retry now re-arms itself whenever its attempt did not put a cycle in
  flight, while the document is open and unsynced, at the same capped backoff
  (2s → 15s). An open document keeps trying until it syncs.
- Missing the handshake budget (`SyncConfig.handshakeTimeout`) now emits
  `DocumentSyncStateChangedEvent(documentId:state:)` with `state == "error"`,
  repeated at the backoff cadence while the document stays unsynced. A
  document that recovers emits `"synced"` once, so an app that surfaced the
  error can clear it. A `syncComplete` that only triggers the #2664
  stale-state reset is not the recovery — the document is wiped and re-synced
  — so `"synced"` waits for the re-sync that actually completes.
- After three consecutive handshake-budget timeouts on a socket the client
  still reads as open, the client rebuilds the connection itself — retrying
  converges on nothing on a half-open socket that carries no answers. The
  rebuild is bounded: once per stalled document (until it syncs or closes) and
  once per connection.
- Nothing else changes for an app that does not subscribe: the events are
  additive and `BaoDataLoader`'s `.onDocumentSyncStateChanged` trigger already
  reloads only on `"synced"`.

The two stalls in the field report themselves were server-side, and fixed
on the server in the same change; both clients are affected equally, and the
client keeps one connection id for the life of its process, which is why a
socket bounce did not (and could not) recover the first:

- A sync-in-progress marker the document worker keeps per connection
  survived an eviction mid-sync and silenced every later `syncStep1` from
  that connection — no `syncComplete`, ever, until a process restart gave the
  client a new connection id. The server now treats a marker older than any
  real sync as abandoned.
- After a reconnect, the connection worker never recreated the row that fans
  peers' writes out to the connection: the sync cycle still completed
  (`isSynced` true) while every later peer write was missed, and a bounce
  converged for seconds. The server now recreates it on every `syncStep1`.
- The access-denied `error` frame now names `documentId` and `messageType`,
  so `ConnectionErrorEvent.documentId` is set for a refused document.

### Server functions: `client.functions`, channels and direct messages (#3278)

**Additive.** The Swift client gains the server-functions surface the
JavaScript client already had, so a Swift app can invoke a request function,
start a task and poll its run, join a channel, and receive direct messages.

- `client.functions` (`FunctionsAPI`) mirrors JS `client.functions`:
  `invoke` (request functions), `start` (task functions), `getStatus`,
  `waitFor`, `terminate`. `invoke` and `start` shipped here with an untyped
  and a typed `Encodable` / `Decodable` overload each, for lack of anything
  yet to bind the typed one to; #3344 below removes the untyped overload once
  codegen supplies that binding. A settled invocation never throws — read
  `status` (`completed` / `failed` / `timeout`); only a platform refusal
  throws, as an `HttpError` carrying the server's `errorCode` on
  `serverCode`. `waitFor` polls with a 0.4 s→5 s backoff and a 15-minute
  default timeout. The typed `input` is sent as whatever JSON value it
  encodes to — object, array or scalar — so a function whose schema declares
  a non-object root receives exactly that. Calling `invoke` on a task
  function, or `start` on a request function, throws
  `JsBaoError(.functionModeMismatch)`.
- `subscribeToChannel(_:grant:)` / `unsubscribeFromChannel(_:)` join and leave
  a channel a function authorized; frames arrive as the new `.channelMessage`
  and `.directMessage` events, and a reconnect re-presents held grants (a
  refused re-presentation surfaces as `.channelSubscribeFailed`).
- Added `JsBaoErrorCode.functionModeMismatch` (`FUNCTION_MODE_MISMATCH`) and
  `.channelSubscribeFailed` (`CHANNEL_SUBSCRIBE_FAILED`); the `ChannelMessageEvent`,
  `ChannelSubscribeFailedEvent` and `DirectMessageEvent` payloads; and the
  `FunctionInvokeResult`, `FunctionResult<Output>`, `FunctionStartResult`,
  `FunctionInvokeLimits`, `FunctionRunRef` and `ChannelSubscription` types.

Generated per-key Swift types for a function's declared schema are not part of
this change; see #3344 below.

### `client.functions` is typed-only: `invoke` and `start` lose their untyped overload (#3344)

**Breaking.** #3278 above shipped `invoke` and `start` each with an untyped
`[String: Any]` overload beside the typed `Encodable` / `Decodable` one, for
lack of anything yet to bind the typed overload to. `primitive functions
codegen --lang swift` now generates that binding, and the untyped overload —
the only way to call either method without a generated type — is gone with
the reason for it.

| Before | Now |
|---|---|
| `client.functions.invoke(key, input: ["name": "Ada"])` | A generated per-key invoker, or the typed generic with the witness below |
| `client.functions.start(key, input: [...])` | Same |

**Action required.** Regenerate: `primitive functions codegen --lang swift`
emits one `<key>.generated.swift` per `functions/<key>.toml` under
`functions/generated/` — `<Key>Input` / `<Key>Output` as `Codable` types from
the declared schemas (a function with no declared schema gets `typealias
<Key>Input = JSONValue` rather than an empty struct), and a `<Key>Function`
reached through a `<key>(client)` factory, bound over the generic overloads
this entry leaves. The Swift app template already runs it from
`scripts/codegen.sh` on every build path.

- A caller with a generated type calls the per-key invoker:
  `greet(client).invoke(input: GreetInput(name: "Ada"))`,
  `orderSync(client).start(input: nil, contextDocId: docId)`. The invoker
  binds that function's own `<Key>Input` / `<Key>Output`, so a wrong input
  shape is a compile error instead of a `400`. The verb set is not narrowed
  by mode: since #3482 made the ROUTE the runtime selector, every invoker
  carries `invoke` plus the four task verbs, and calling the one the
  function's mode does not support still throws
  `JsBaoError(.functionModeMismatch)` at runtime.
- A caller with no declared schema, or one that is genuinely dynamic, names
  the witness instead: `client.functions.invoke(key, input: nil as
  JSONValue?)` bound `as FunctionResult<JSONValue>`; `start` the same way.

### `documents.create` no longer opens the document (#3200)

**Breaking.** `documents.create(options:)` / `JsBaoClient.createDocument` is now
metadata-only, matching the JavaScript client: it writes the new document's
local metadata row and schedules the background server commit, but it does not
build a `YDocument`, does not register the document as open, and does not
connect it to the model stores.

What this removes is the "immediately writable" contract of #852/#1108. It
removes a capability that never worked: a created document had no per-document
update observer, so a write made before an explicit open was applied locally,
was readable back through `Model.query()`, and **never reached the server** —
while the client reported `isSynced: true`. On the next launch the document
reconciled against server state and those rows were gone. The JavaScript client
throws for the same write; Swift now does too.

**Action required.** Open the document after creating it:

```swift
let result = try await client.documents.create(
    options: CreateDocumentOptions(title: "New Project", tags: ["workspace"])
)
let documentId = result.metadata?["documentId"]?.stringValue ?? ""
_ = try await client.documents.open(documentId)   // ← now required
try Household(name: "T", baseCurrency: "USD").save(in: documentId)
```

- A write to a document that is not open throws the error it always threw for a
  closed document: `JsBaoError(code: .notFound, "Document `<id>` is not open.
  Open it (client.openDocument) before writing `<Model>` records.")` from the
  generated `save`/`upsert`/`upsertByUnique`/`delete`, and
  `JsBaoError(code: .notFound, "Document `<id>` is not open")` from
  `transactAndSync` / `transactAndSyncAsync`.
- `getDoc(documentId)` returns `nil` until the document is opened.
- `localOnly` documents are opened the same way; the recommended options are
  `OpenDocumentOptions(waitForLoad: .local, enableNetworkSync: false)`, the
  shape the published local-only example already uses. Their content still
  never goes on the wire (#2691).
- Opening a just-created document does **not** wait on the network: a pending
  create and a `localOnly` document now count as locally available in the
  open's early-resolve decision, so a default-options open resolves locally,
  offline included, instead of spending the availability budget.
- `DocumentManager.createLocalDocument` (public on an `Internal/` type) returns
  the written `LocalMetadataEntry` instead of a `YDocument`.

Two behaviour changes ride with it, on documents that are already open:

- **A confirmed `localOnly` document no longer reports unsynced changes it can
  never clear.** `hasUnsyncedLocalChanges` used to answer `true` for any open
  document whose initial sync had not completed — which, for a document opened
  with `enableNetworkSync: false`, is forever. So `documents.evict` refused it
  without `force` and `evictAll(onlySynced:)` skipped it every time. A document
  whose `localOnly` classification is confirmed is now exempt from that clause
  (the JavaScript client's guard is its outbound flag map alone), so with
  nothing queued it reports no unsynced changes and evicts normally. A document
  whose classification is still pending keeps the conservative guard.
- **A wrapped transaction is sent once, not twice.** `transactAndSync` and
  `transactAndSyncAsync` used to compute their own diff and enqueue it on top of
  the per-document update observer's copy of the same write. The observer is now
  the single owner of outbound forwarding — and it is installed before the
  document is reachable, so a write made from a `DocumentOpenedEvent` handler is
  forwarded like any other. Both wrappers keep their signatures and their
  not-open guard; writing through `doc.transactSync` directly is forwarded just
  as well.

### `$ne` and `$nin` now match records where the field is absent (#3166)

**Breaking change on the query surface, on every client and on the server.**
`$ne` and `$nin` used to compile to `col != ?` / `col NOT IN (…)`, which SQLite
evaluates as UNKNOWN when the column is NULL, so a record that never wrote the
field was silently excluded. `{deleted: {$ne: true}}` — the "false or not set"
predicate every soft-delete list needs — returned nothing against a model whose
records never carried `deleted`, and the empty list read as data loss.

They now **match records where the field is absent**, following MongoDB (and
matching js-bao, which changed in the same release):

- `$ne: <value>` → the field is missing, null, or holds a different value.
- `$ne: nil` → the field is present and non-null (unchanged in Swift).
- `$nin: [values]` → the field is missing or holds none of the values.
- `$nin` containing `nil` → the field is present, non-null, and not in the rest
  of the list (previously the NULL entry made the filter match nothing).

Unchanged: equality with a value, `$eq`, the comparison operators and `$in`
still **match only records that carry the field**; `$exists` is unchanged.

**Action required.** Any filter that used a negative operator to *exclude*
records by a possibly-absent field now matches those records too. To keep the
old result set, exclude the missing case with a `nil` entry in `$nin`:
`["deleted": ["$nin": [nil, true]]]` matches only records carrying a non-null
value other than the excluded one, identically on every path. `$exists: true`
alongside the negative operator is not equivalent — the server counts an
explicitly stored JSON null as present, so `["$ne": true, "$exists": true]`
still matches a null-valued record there, which the old filter excluded.

Note on presence tests: `$exists` handles an *explicitly stored* null
differently per path. The server counts a stored JSON null as present; the
Swift and browser replicas keep each field in a typed column where a stored
null is indistinguishable from an absent field, so `$exists: false` matches it
there. Absent fields behave identically everywhere.
### The client never caches an HTTP response (#3170)

**Behavior change, no API change.** Every session the client builds now sets
`urlCache = nil` and `requestCachePolicy = .reloadIgnoringLocalCacheData`, and
every request it builds carries that same cache policy.

`URLCache` keys entries by URL alone — it ignores `Authorization` — and the
cache backing `URLSessionConfiguration.default` / `URLSession.shared` is
disk-backed on iOS. Authenticated responses (document metadata, permission
grants, user records, blob bytes, the OAuth exchange's access token) were
therefore persisted unencrypted where a request carrying a different token, or
none, could read them.

Two consequences for apps:

- **An app-supplied `sessionConfiguration` is overridden.** If you passed a
  configuration that deliberately carried a `URLCache`, the client no longer
  uses it: `HttpClient.init` clears the cache and forces the policy on
  whatever configuration you supply. `/app/{appId}/api/*` responses now
  default to `Cache-Control: no-store` on the server unless the handler sets
  its own directive — `GET /avatars/:userId` deliberately keeps serving its
  world-readable bytes with `public, max-age=31536000, immutable` — and this
  override is what protects apps running against workers older than that.
  Cookie handling is untouched — the sessions are still built from
  `URLSessionConfiguration.default`, so the refresh-proxy flow keeps using
  `HTTPCookieStorage.shared`.
- **Authenticated blob responses are no longer storable by intermediary
  caches** for revalidation reuse, because they now carry
  `Cache-Control: no-store`. Their `ETag` is unchanged and a conditional
  request with `If-None-Match` still answers 304, so application-managed
  conditional fetching works exactly as before; what disappears is automatic
  reuse of a stored body, which was the exposure.

Entries an older client version already wrote into the host app's
`URLCache.shared` are deliberately left alone — the cache belongs to the app,
and the client no longer reads, writes or purges anything there.

### The package moves to `swift-tools-version: 6.1` (#2966)

**Action required if you build on a toolchain older than Swift 6.1
(Xcode 16.3).** SwiftPM refuses to resolve a package whose tools version is
newer than the toolchain, so the client no longer builds on Swift 6.0. Nothing
in the API changed.

The reason is the codegen plugin. `JsBaoCodegenPlugin` read the consuming
target's source directory as `target.directory.string`, and PackagePlugin has
deprecated `Path` in favour of `URL`, so every build of every package that uses
the plugin printed:

```
warning: 'string' is deprecated: Use `URL` type instead of `Path`.
```

The replacement, `Target.directoryURL`, is unavailable before PackageDescription
6.1 ("'directoryURL' was introduced in PackageDescription 6.1"), and the only
other route at 6.0 went back through the deprecated `Path`. Silencing the
diagnostic was not an option — the plugin compiles in the consumer's package,
where the warning is theirs, not ours.

A package that depends on the client can stay at its own tools version:
`swift-tools-version: 6.0` app manifests resolve and build against a 6.1
dependency as long as the toolchain is 6.1 or newer.

### `DocumentPermissionEntry.name` is now optional (#2980)

**Breaking.** The server omits `name` from a permission entry when the user
has none — a user provisioned through the email-code sign-in flow gets no
name — so the required `String` made `documents.getPermissions(documentId:)`
throw `keyNotFound("name")` and lose the whole listing whenever any permittee
lacked one. The field is now `String?`, matching what the server has always
sent (and the JS client's `name?: string`). Code that read `entry.name`
non-optionally must unwrap; display code should fall back to `entry.email`.

### Type configs carry `metadataManifest` (#2926)

The declared-access manifest the JS client has always carried on both
type-config surfaces was missing from Swift, so an app could read the
deprecation message on `celContext` / `metadataAccess` pointing at metadata
categories but could not declare one. Purely additive:
`CollectionTypeConfigInfo` / `DatabaseTypeConfigInfo` now decode
`metadataManifest`, the two `Create…Params` take an optional manifest, and the
two `Update…Params` take `Updatable<DeclaredMetadataManifest>` (`.value` to
replace, `.clear` to null it out, omit to leave alone).

```swift
try await client.databaseTypeConfigs.update(
    databaseType: "userDB",
    params: UpdateDatabaseTypeConfigParams(
        metadataManifest: .value(
            DeclaredMetadataManifest(
                // A `from`/`via` hop reads `via`'s category off its source
                // node, so that category must be declared there too — hence
                // `membership` on `self` alongside `billing`.
                selfCategories: .init(categories: ["billing", "membership"]),
                paths: ["org": .from(
                    from: "self", via: "membership.orgId",
                    type: "group", categories: ["plan"]
                )]
            )
        )
    )
)
```

Two spellings differ from JS, both to dodge Swift language rules: the manifest's
`self` field is `selfCategories` (a property named `self` would collide with the
`x.self` identity expression) and encodes as `self` on the wire, and a path is
an enum — `.from(from:via:type:categories:)` or `.rootFrom(rootFrom:type:categories:)` —
so the shapes the server rejects with a 400 are compile errors, which is what
JS's `never`-keyed union does there.

### The codegen plugin can read a schema outside the target: `bao-codegen.json` (#2889)

`JsBaoCodegenPlugin` used to find its input only by scanning the target's own
source files for `*schema.toml` / `models.toml`, so an app with a web client
and a Swift client in sibling directories could not share the one `models.toml`
they must share — the wire field names live in its keys — except through a
symlink, which doesn't survive a checkout on a filesystem without symlinks.

Additive: nothing changes for a target without the file. To name a schema
anywhere, add `bao-codegen.json` at the root of the target's source directory:

```json
{ "input": "../../models/models.toml" }
```

Relative paths resolve against the target directory (absolute paths are used
as-is), the config replaces the scan when present, and exactly one `input` is
supported — every schema in a target shares one `GeneratedModels` directory,
whose barrel and stale-file sweep cannot host two. A config that is malformed,
names no usable `input`, or resolves to a path that is not a file fails the
build naming the file and the value; it never falls back to the scan. Add
`exclude: ["bao-codegen.json"]` to the target to silence SwiftPM's
unhandled-file warning. See `docs/codegen.md`.

### Cron triggers report one `status`; `CronTriggerState`, `pause` and `resume` are gone (#2803)

A cron trigger used to answer "is this running?" in two places: `state`
(`active | paused | error_paused | archived`), which mixed availability with
delete lifecycle, and a separate server-owned flag the API set when you paused
one. The platform now has a single server-owned availability field on every
object that exposes an endpoint or fires on its own, and cron triggers decode
it like everything else.

**This breaks decoding.** `CronTriggerInfo` is `Decodable` with no defaults, so
a build that expects `state` fails on the first cron response it reads — a
`list` or a `get`, not just a write. There is nothing to pin: take the update
and change the three names below.

| before | now |
|---|---|
| `CronTriggerInfo.state: CronTriggerState` | `CronTriggerInfo.status: ObjectStatus` |
| `CronTriggerState.paused` / `.errorPaused` | `ObjectStatus.inactive` (read `lastError` for why) |
| `CronTriggerState.active` / `.archived` | `ObjectStatus.active` / `.archived` |
| `cronTriggers.pause(triggerId:)` | `cronTriggers.disable(triggerId:)` |
| `cronTriggers.resume(triggerId:)` | `cronTriggers.enable(triggerId:)` |
| `UpdateCronTriggerParams.state` | removed — availability is not a configuration edit |

`ObjectStatus` is shared, not cron-specific: the same three cases describe
every object the platform can take out of service, and `archived` appears only
where a delete writes a tombstone.

Two behavior changes ride along. A trigger the platform stopped after a failed
fire is `.inactive` with `lastError` set, where it used to be `.errorPaused`;
`enable` clears both and reschedules it. And `update` no longer accepts
availability in any spelling — it returns `400` naming the verb pair — so an
app that paused a trigger by writing `state` calls `disable(triggerId:)`
instead.

The generated typed workflow helpers follow the same removal: the
`<workflow>.cronTriggers.update(...)` a `primitive workflows codegen --lang
swift` run emits no longer takes a `state:` argument, so regenerate the files
alongside the update and call `client.cronTriggers.disable(triggerId:)` /
`.enable(triggerId:)` for availability.

### Connecting reconciles the whole document scope, so eviction no longer depends on `documents.list()` (#2852)

The eviction #2827 added is reachable only by calling `documents.list()` — the
method both clients are steering apps away from. `me.ownedDocuments(...)` and
`me.sharedDocuments(...)` are strict subsets of the cached scope, so they merge
only (a subset's absences prove nothing, and that stays true). An app built on
those surfaces therefore had no eviction path at all: the `meta` rows and
`yjs_docs` snapshots of documents deleted server-side accumulated for as long as
it kept launching.

The reconciliation now runs on its own schedule instead. Every socket connect
walks the scope — the same walk `documents.list()` uses, with nothing seen, so
every cached document is a candidate — and evicts what the walk did not find. No
listing call is involved, so it costs nothing per list.

The bounds are the walk's, unchanged: only a walk followed to the end of the
scope through the paged `{ items, hasMore, nextCursor }` envelope evicts
anything; only the documents cached, unchanged, before it started may be
evicted; and it waits for the persisted `meta` rows to be read back first.

What this means for an app:

- **Local data can disappear shortly after connecting**, not only after a
  `documents.list()` call. Subscribe to `DocumentMetadataChangedEvent` and tear
  down a document you see `deleted` for.
- **One walk per five minutes at most**, shared between concurrent connects, so
  a reconnect storm does not pay for it repeatedly. Signing a different user in
  re-arms it: the next connect walks that user's scope rather than skipping on
  the window the previous session spent. That covers signing out and back in as
  somebody else, and a walk the account switch overtakes is detached — it
  neither merges the previous account's documents into this one's cache nor
  starts this one's window.
- **Nothing cached, no request.** A fresh install pays nothing.
- The JS client does the same at its socket open (`JsBaoClient.ts`,
  `reconcileDocumentScope`).

### `documents.list()` reconciles the local cache, and can now evict (#2827)

`documents.list()` used to hand back the server's rows and forget them. The
local metadata cache was never compared against that listing, so a document
deleted server-side (or one whose access was revoked) kept its `meta` row and
its `yjs_docs` CRDT snapshot on the device forever — the reporting app carried a
7.1 MB snapshot of a document deleted four days earlier.

The listing is now written back into the local cache, and a call that asks about
the whole scope (no `limit`, `cursor`, `tag`, `forward`, and not `listPage`) can
evict: a cached document the server no longer has is removed — metadata row
*and* CRDT snapshot — and delivers a `DocumentMetadataChangedEvent` with
`action: "deleted"` and `metadata: nil`, so open state can be torn down.

Eviction never runs against the response the caller got. The unpaged
`GET /documents` is a bare array with no cursor, silently truncated at the
server's 100-row default query limit, so a truncated listing and a complete one
are the same bytes — deleting what it omits would wipe local data for anyone
with more than 100 documents. Instead the client walks the scope itself through
the paged `{ items, hasMore, nextCursor }` form, follows the cursor to
exhaustion, and reconciles that union. A walk that cannot be finished — a failed
request, a server that ignores `limit` and answers with a bare array, a cursor
that stops advancing, a page that says more rows remain but hands back no
cursor, a body that never mentions `items` at all — evicts nothing.

Two further bounds keep the walk from deleting a document that is still there:

- It may only evict the documents that were cached, unchanged, when it started.
  The walk spans several round trips, and a document granted, created, or
  re-confirmed by the server while it runs can be missing from the union simply
  because its page had already gone by.
- It waits for the client's storage init to finish first. Until the persisted
  `meta` rows are read back, the local cache looks empty, so a `documents.list()`
  issued at launch would find nothing to evict and the server-deleted row would
  be restored from disk a moment later.

(The JS client reconciles its first unpaged response directly
(`src/client/api/documentsApi.ts`), which has the same truncation defect; the
rule here is deliberately stricter rather than a faithful port. The same guard
should land in `src/client` — tracked as separate work, not in this change.)

What this means for an app:

- **Local data can now disappear on a `documents.list()` call.** Subscribe to
  `DocumentMetadataChangedEvent` and close/tear down a document you see
  `deleted` for; reading a `YDocument` you still hold open after that gives you
  an in-memory document with no local persistence behind it.
- **A slice never evicts.** `limit`, `cursor`, `tag`, `forward`, and the
  page-returning `listPage(...)` are subsets of the scope, so they merge only —
  same rule the JS client applies (`isPaged`), and they never trigger a walk.
- **The extra requests are only paid when something could be evicted.** When the
  listing already accounts for every cached document — the usual case for an app
  whose documents fit in one response — no walk is issued at all.
- **The app root is safe.** The default listing filters the root out of its own
  result; it is retained in the cache, not deleted.
- `me.ownedDocuments(...)` is unchanged: it is owner-only, so its response is a
  subset and stays merge-only (as in the JS client, issue #628).

### A `boolean` field holding `0`/`1` no longer NULLs the field — or the row (#2825)

`PrimitiveValue.decode(yrsString:as:)` accepted only the literal `"true"` /
`"false"` for a `boolean` field. A CRDT value of the NUMBER `0`/`1` — which any
workflow write can produce today (#2823, #2824) — decoded to `nil`, so the field
never reached the SQLite mirror row, the generated `init?(row:)` required-field
guard failed, and `Model.query()` dropped the whole record. Rows the engine
still held simply weren't in the app, with no error and no log. The decode now
reads a number the same way the row-side `rowBoolValue` always has: `0` is
`false`, any other finite number is `true`. Non-numeric values (`"yes"`, a
quoted `"false"`) are still undecodable.

Dropping a row is also no longer silent. `query` / `queryPaged` / `queryOne` /
`findByUnique` decode through the new `PrimitiveRowDecoder`, which logs each
skipped row at `.warn` with the model, the row id and the unreadable field(s),
and reports it to an optional app hook:

```swift
PrimitiveRowDecoder.onDecodeFailure = { error in
    Analytics.breadcrumb(error.localizedDescription)
}
```

`PrimitiveDecodeError` gained a `fields` array naming those fields, and the
`find` / `findAll` errors carry it too. Additive: generated code is re-emitted
on the next build, and no existing signature changed.

### `AuthFailedEvent.reason` on a rejected refresh matches the JS client (#2723)

A refresh the server rejects used to deliver `reason: "invalid_token"` whatever
drove it. The JS client — the reference — reports a different value per cause,
and it always did; this client simply had its own vocabulary. An app that
switches on `reason` needs to read the new values:

| what drove the refresh                    | before          | now                          |
|-------------------------------------------|-----------------|------------------------------|
| the 401 retry on an authenticated request | `invalid_token` | `refresh_failed`, no message |
| a manual or background refresh            | `invalid_token` | the refresh cause, e.g. `networkMode:online` |
| the launch-time refresh                   | (no event)      | (no event, unchanged)        |

`message` changes with it: the request-path event carries none, and the others
carry `"Authentication refresh failed"` rather than the HTTP status text. The
diagnostic detail moves to the log, where JS keeps it.

Since the reason on that middle row IS the cause, the two entry points into the
online-auth handoff no longer share one: the user pinning online
(`goOnline()` / `setNetworkMode(.online)`) refreshes with cause
`networkMode:online` as before, while an automatic restore — reachability
returning, or re-entering `.auto` while reachable — now refreshes with
`auto-network:online`, the name JS gives that path. An app that distinguishes
"I asked to go online" from "the network came back" reads it off `reason`.

Which events fire is unchanged — one per rejection, none at launch — so an app
that only observes `authFailed` sees no difference. Sign-out is untouched: a
rejected refresh still ends the session (#2655).

### Disconnect now resets sync state and presence; `connect()` no longer overrides `disconnect()` (#2663)

The client's disconnect handling now matches the JS client's, which is the
reference. Four changes, all observable from an app:

- **Open documents go unsynced on a disconnect.** On a transport `connecting`,
  on a close, and at the initiation of a deliberate `disconnect()`, every open
  document's sync state is set to `false` and a `SyncEvent(synced: false)` is
  delivered for it; the reconnect delivers `synced: true` again. Previously
  `isSynced(_:)` kept reporting `true` while offline and no event fired, so a
  "synced" badge stayed lit with the network down.
- **Remote presence is cleared on a close**, with an `AwarenessEvent` whose
  `removed` lists the departed client IDs. Previously peer cursors stayed on
  screen until the document was closed.
- **One `.disconnected` status per close.** The client's close handler no
  longer emits its own on top of the transport manager's, so subscribers see
  one per close instead of two — plus one at the initiation of a deliberate
  `disconnect()`, which previously reported nothing until the socket actually
  closed (up to 500ms later).
- **`connect()` returns without doing anything while `shouldConnect` is
  false** — that is, after a `disconnect()` or a `logout()`. An explicit
  disconnect means "stay down". Use `setShouldConnect(true)` (or
  `forceReconnectAsync()`) to come back up; a sign-in after a logout re-arms
  the connection on its own, as it does in JS.

**What to change in your app:** if you reconnect with `try await
client.connect()` after calling `disconnect()`, switch that call to `await
client.setShouldConnect(true)`. Code that only ever calls `connect()` at
startup is unaffected. If you drove a "synced" indicator off `isSynced(_:)` and
worked around it sticking at `true`, you can drop the workaround.

### The query row currency is `[String: JSONValue]` (#2546)

The split-out remainder of the #2367 batch below. A query row was
`[String: Any]`; it is now `[String: JSONValue]`, so `PrimitiveRow` is
`Sendable` by checked conformance instead of by a written safety argument, and
a row value is read by accessor rather than by cast.

What moved: `PrimitiveRow.raw` and its `subscript` / `one` / `many`,
`PrimitiveRowDecodable.init?(row:)`, `DocumentFilter`,
`IncludeTarget.query(_:options:)`, and the `DynamicModel` / `MultiDocModel` /
`client.codegen` row returns (`query`, `queryPaged`, `find`, `findByUnique`,
`queryOne`, `aggregate`, the relationship traversals).

**Regenerate your models first** — the emitter writes the row reads, so codegen
output changes. For most apps that is the whole migration. After that:

```swift
let title = row["title"]?.stringValue        // was: row["title"] as? String
let priority = row["priority"]?.numberValue  // was: as? Double
let done = row["done"]?.rowBoolValue         // was: as? Bool
let tags = row["tags"]?.stringArrayValue     // was: as? [String]
```

Every row number is a `.number(Double)`, including a SQLite INTEGER column;
booleans are stored as INTEGER, which is why they read through `rowBoolValue`.
Filter literals bind unchanged (`["priority": ["$gte": 4]]`); a filter value
held in a variable needs its case spelled out
(`["authorId": .string(authorId)]`). `JSONValue.toAny()` is public now for
boundaries that still need the loose `Any` graph.

### The batched breaking API cleanup (#2367)

One deliberate source break covering everything that had been queued behind
"the next major". Since there is no version to sit on (see above), the point of
batching is to make the number of unavoidable breaks **exactly one**, not to
let anyone migrate on their own schedule.

The headlines, then the full symbol-by-symbol table:

- **Every symbol marked for removal in the next major was removed.** All 61
  `next major` markers, and 76 of the 96 `@available(*, deprecated)`
  declarations went with them: the untyped `EventEmitter` surface and
  `client.events`, `makeRequest` / `makeRawRequest`, the sync/async twins, the
  legacy closure-taking `init`s and `ClosureTransport`, `QueryOptions.offset`,
  the never-emitted `.auth` / `.blobsUploadQueued` cases and the Swift-only
  `.remoteUpdate` event, the six dead list-option fields from #2360 (five on
  `ListDocumentsOptions`, plus `MeOwnedDocumentsOptions.returnPage`), the #619
  per-document invitation verbs, the legacy `databases` permission /
  import-bulk verbs, and `waitForSync`.

  **20 deprecation warnings still exist**, and your build will still emit them.
  18 describe **server-side** deprecations that were never queued behind this
  batch (the metadata-category surface, the direct LLM/Gemini APIs) — those
  still work. The other two are client-side and stay deprecated because their
  replacement already shipped: `documents.list(...)` and `documents.listPage(...)`
  point at `client.me.ownedDocuments(...)` / `client.me.sharedDocuments(...)`.
- **No sub-API is an implicitly-unwrapped optional any more.** `client.documents`
  and its 25 siblings used to be typed `DocumentsAPI!`. Reads are unchanged.
- **`get*()` accessors became properties**, and the millisecond `Int` input
  parameters became `TimeInterval` **in seconds** — `waitForInitialSync(timeoutMs: 10_000)`
  is now `waitForInitialSync(timeout: 10)`. Response and telemetry `*Ms` fields
  are untouched, and the request bodies keep their `ttlMs` / `timeoutMs` JSON
  keys. `TimeInterval` can express values the old `Int` could not, so the
  conversion saturates rather than trapping: negatives and `.nan` floor to `0`,
  and `.infinity` (or anything above ~292 years) clamps to the maximum
  representable millisecond count.
- **The event / awareness / analytics payloads are `[String: JSONValue]`**, not
  `[String: Any]`, which makes several `@unchecked Sendable` conformances real.
- **`databases.subscribe` returns an `EventSubscription`**, not a discardable
  closure. Hold the handle: releasing it unsubscribes.
- **`JsBaoNetworkError` is public** and replaces the raw `URLError` that used to
  escape the HTTP paths. It also replaces the `HttpError(status: 401)` a
  *failed token refresh* used to raise: when a request's 401 triggers a refresh
  and that refresh times out, returns 5xx, or fails to decode, the underlying
  failure is now rethrown as a retryable `JsBaoNetworkError` instead of reading
  as invalid credentials. A refresh the server rejects with 401/403 still
  throws `HttpError(status: 401, message: "Invalid credentials")`.
- **`RefreshOutcome` changed shape** to carry that failure. It is no longer a
  `String`-raw-valued enum — `rawValue` and `init(rawValue:)` are gone — and
  `.network` now has an associated value: `case network(JsBaoNetworkError?)`.
  A comparison spelled `outcome == .network` no longer compiles; match it with
  `if case .network = outcome` (or bind the error). The other cases are
  unchanged and the enum is still `Equatable`.
- **The codegen-backing `*Shared` methods moved to `client.codegen`** and
  dropped the suffix.

#### Every removed symbol and its replacement

| Removed | Use instead |
| --- | --- |
| `client.events`, `emitter.on(_:)`, `emitter.onAny(_:)`, `emitter.emit(_:)` (untyped forms) | The typed subscriptions: `client.observeOnMainActor(SomeEvent.self) { event in … }`, or `client.stream(for: SomeEvent.self)` off the main actor |
| `RemoteUpdateEvent` / the `.remoteUpdate` event | It had no JS twin. Use `DocumentSyncStateChangedEvent` (`state == "synced"`), or observe the `Y.Doc` directly |
| The `.auth` and `.blobsUploadQueued` event cases | Never emitted. Delete the handler |
| `client.makeRequest(...)`, `client.makeRawRequest(...)` | The typed sub-APIs, or `Transport.request` / `requestJSON` / `requestData` |
| The closure-taking `init`s and `ClosureTransport` | The designated `JsBaoClient(options:)` initializers |
| `client.waitForSync(...)` | `client.waitForInitialSync(documentId:timeout:pollInterval:)` |
| `QueryOptions.offset` | Cursor pagination — `QueryOptions(limit:cursor:direction:)` |
| The synchronous analytics verbs (`logAnalyticsEvent`, `flushAnalytics`, `setAnalyticsPlanOverride`, `setAnalyticsAppVersionOverride`) | Their `…Async` twins, or the typed `client.analytics` namespace |
| `client.forceReconnect()` | `client.forceReconnectAsync()` |
| `client.setBlobUploadConcurrency(_:)` | `client.setBlobUploadConcurrencyAsync(_:)` |
| `client.getBlobManager()` | `client.documents` for the app-wide upload-queue verbs, `client.document(id).blobs()` for the per-document ones |
| `documents.sendInvitation` / `updateInvitation` | `documents.updatePermissions(documentId:params:)` with `.email(...)` — it is idempotent |
| `documents.listInvitations` | `documents.listPendingInvitations(documentId:)` |
| `documents.getInvitation` | `client.invitations.get(invitationId:)`, or `listPendingInvitations` filtered by email |
| `documents.deleteInvitation` | `documents.removePermission(documentId:_:)` with `.email(...)`, or `client.invitations.delete(invitationId:)` |
| `documents.acceptInvitation` | Email-matched shares resolve themselves; cross-identity uses `client.invitations.accept(inviteToken:)` |
| `documents.declineInvitation` | No replacement — pending invitations expire on their own; self-remove with `removePermission(documentId:_:)` after acceptance |
| `databases.grantPermission` / `revokePermission` | `databases.addManager(databaseId:params:)` / `databases.removeManager(databaseId:userId:)` |
| `databases.importBulk` | `databases.executeBatch(databaseId:operationName:batch:)` |
| `ListDocumentsOptions.refreshFromServer` / `.localOnly` / `.serverTimeoutMs` / `.waitForLoad` / `.returnPage` | They were declared and never read. Use `me.ownedDocuments(...)`, which implements all of them. Two of the five change type on the way over: `waitForLoad` was `String?` and is `WaitForLoadMode?` on `MeOwnedDocumentsOptions` (`"network"` → `.network`), and `serverTimeoutMs: Int?` in milliseconds is `serverTimeout: TimeInterval?` in seconds |
| `documents.list` / `documents.listPage` / `ListDocumentsOptions` | Removed outright, along with the `GET /documents` route that backed them. `me.ownedDocuments(...)` for owned documents, `me.sharedDocuments(...)` for shared ones |
| `me.pendingDocumentInvitations()` and `PendingDocumentInvitation` | Removed with the per-document invitation model. `documents.listPendingInvitations(documentId:)` lists a document's outstanding deferred grants |
| The `.invitation` event and `InvitationEvent` | Removed — nothing emits it now that the per-document invitation routes are gone. There is no replacement push |
| `MeOwnedDocumentsOptions.returnPage` | `me.ownedDocumentsPage(...)` |

The `get*()` accessors that became properties: `userId`, `authState`,
`networkMode`, `networkStatus`, `apiUrl`, `appId`, `globalAdminAppId`,
`rootDocId`, `defaultDocumentId`, `retentionPolicy`, `offlineGrantStatus`,
`offlineIdentity`, `jwtPayload`, `authPersistenceInfo`,
`llmAnalyticsContext`, `geminiAnalyticsContext`, `token`, `doc` — on
`JsBaoClient`, `AuthAPI` and `DocumentContext`. `networkMode` and
`retentionPolicy` are settable properties rather than `set*()` methods; two
more became `async` properties (`client.blobUploadConcurrency`,
`client.documents.uploadConcurrency`). The four accessors that perform an
HTTP round trip stayed **functions**, since a property that makes a network
call hides its cost: `client.auth.getAuthConfig()`,
`client.auth.getAppConfig()`, `client.documents.getRoot()`,
`client.session.get()` — the untyped `client.getAuthConfig()` /
`client.getAppConfig()` on the client itself are gone, replaced by the typed
`client.auth` twins.

The `TimeInterval`-in-seconds change reaches `waitForInitialSync`,
`waitForInSync`, `waitForWriteConfirmation`, `checkStateVector` (and their
`documents` twins), `auth.waitForUserId` (whose default also moved from 5
seconds to 10), `locks.tryAcquire` / `acquire` / `renew`, both
`workflows.runSync` overloads, and the option fields on `SyncConfig`,
`CommitRetryBackoff`, `AnalyticsAutoEventsConfig`, `RetentionPolicy.ttl`,
`MeOwnedDocumentsOptions.serverTimeout`, `refreshIfOlderThan`,
`OpenDocumentOptions.availabilityWait`, and `WaitForWorkflowOptions.timeout` —
plus each generated workflow invoker's `runSync(input:timeout:)`. Not
affected: `*Ms` fields on responses and telemetry (decoded from the wire),
`StorageProvider.updatedAtMs` (persisted), and the `ttlMs` / `timeoutMs` JSON
keys request bodies still send over the wire.

#### Two breaks this batch does NOT close

**Workflow `input` / `meta` on the positional call forms.** The batch split
this surface rather than moving all of it, so be precise about which call site
you have:

| Call site | Currency now |
| --- | --- |
| `workflows.start(workflowKey:input:options:)` — the `input` parameter | still `[String: Any]` |
| `workflows.start(workflowKey:input:runKey:contextDocId:meta:forceRerun:)` — the generic `Encodable` form, `meta` | still `[String: Any]` |
| `workflows.runSync(workflowKey:input:…:meta:…)` — both overloads | still `[String: Any]` |
| `StartWorkflowOptions.input` / `.meta` | **now `[String: JSONValue]`** |

The options struct moved because its `@unchecked Sendable` conformance was
false while it held `[String: Any]`, and this batch was making those
conformances real. The positional parameters did not, because `JSONValue` has a
single `.number(Double)` case and retyping them would silently lose integer
exactness past 2^53.

The consequence is worth stating plainly: **the same logical field now has two
fidelities depending on which form you call.** Every form that takes `meta`
positionally — both `runSync` overloads and the generic `Encodable` `start` —
serializes an `Int64` exactly, because those values reach `JSONSerialization`
without passing through `JSONValue`. `start(StartWorkflowOptions(meta:))` does
route through `JSONValue`, so an integer past 2^53 loses its low bits there.
If you pass large integer IDs in `input` or `meta`, use one of the positional
forms until `JSONValue` gains an integer case. Finishing the job — retyping the
positional parameters too — is the **known future break** this migration does
not cover.

**The query/storage row currency** was in this batch's original scope and was
split into **issue #2546** rather than landed on top of a migration that
already touches every generated artifact. It has since landed — see "The query
row currency is `[String: JSONValue]`" below. `DatabaseChangeEvent.data` /
`.previousData` stay `Any?`: they are the DoDb subscription payload, a separate
surface, tracked in **#2579**.
### A refresh-time network outage is no longer reported as a 401 (#2366)

When a request got a 401 and the token refresh that followed could not reach
the server, the client threw `HttpError(status: 401, message: "Refresh
deferred due to network failure")`. A transient outage was therefore
indistinguishable from an expired session — and `BlobManager` treats a 401 as
a permanent rejection, so an upload caught by a network blip had its retained
bytes evicted and reported a terminal `willRetry: false` instead of being
requeued. The blob was lost.

That branch now throws the retryable `JsBaoNetworkError` (public since the
#2367 batch above) instead of a synthetic 401, so blob uploads requeue and
retry. This matches the JS client, which throws `JsBaoNetworkError` on the
same branch.

Migration: app code that inspects the status of a failed request and treats a
401 as "signed out" no longer sees a 401 for this case — which is the point.
A refresh the server actually *rejects* (401/403) is unchanged: it still
throws `HttpError(status: 401, message: "Invalid credentials")`, and that is
the case to sign out on.

**No new public API beyond #2367's.** This fix originally shipped the failure
under a module-internal representation so it would not add a public symbol
outside #2367's single breaking batch; with that batch landed, the failure is
spelled with #2367's public `JsBaoNetworkError` and the internal representation
is gone.
### Cached reads never wait on the network; the reconnect ceiling defaults to 5 minutes (#2364)

Two behavior changes that bring the Swift client onto js-bao's defaults. This
fix changes no signatures itself (the `refreshIfOlderThan` / `serverTimeout`
spellings come from the #2367 batch above), so there is nothing to migrate —
but both changes are observable at runtime.

**A cache hit returns immediately, and any refresh runs behind it.** When a
cached entry was older than `refreshIfOlderThan`, the Swift cache used to
fall through to an *awaited* network fetch, so every expiry of the shared
5-minute `me.get()` / `users.getBasic()` TTL blocked the caller on a round
trip. It now returns the cached value straight away and refreshes in the
background, so the *next* read is current — which is what js-bao has always
done. `refreshNetwork: true` changed the same way: it forces the background
refresh regardless of age rather than bypassing the cache and waiting.

If a call site needs to wait for fresh server data, ask for it explicitly:

```swift
let profile = try await client.me.get(
    options: FetchCachedOptions(waitForLoad: .network))
```

`waitForLoad: .network` is unchanged — it still skips the cache and awaits the
server. A cache *miss* also still awaits, because there is nothing to serve —
and so does a due entry that cached "no such record" (an empty 2xx body, stored
as JSON `null`), for the same reason.

**`maxReconnectDelay` now defaults to 300 seconds**, up from 30, matching
js-bao's `300_000` ms. Both clients use the same backoff formula, so the old
default made a Swift app retry roughly ten times as often — forever — against a
server that is down. Apps that want a tighter ceiling can still pass one:

```swift
JsBaoClientOptions(apiUrl: …, wsUrl: …, appId: …, maxReconnectDelay: 30)
```

### `me.ownedDocuments` is local-first by default; five `ListDocumentsOptions` fields are deprecated (#2360)

**Freshness change — read this if you call `me.ownedDocuments(...)` /
`me.ownedDocumentsPage(...)`.** `MeOwnedDocumentsOptions.waitForLoad` and
`.serverTimeoutMs` were declared and never read: every online call blocked on
the server. They now work, and the default `waitForLoad`
(`.localIfAvailableElseNetwork`) means what it means in js-bao — **when the
local metadata cache has owner rows, the call returns them immediately and
refreshes from the server in the background** (one bounded fetch, merged into
the cache, so the next call is fresh). A call with an empty local cache still
blocks on the server.

If a call site needs the old "always wait for the server" behavior, pass
`waitForLoad: .network`:

```swift
let docs = try await client.me.ownedDocuments(
    options: MeOwnedDocumentsOptions(waitForLoad: .network))
```

The rest of the resolution order:

| Option | Behavior |
| --- | --- |
| `localOnly: true`, `refreshFromServer: false`, `waitForLoad: .local` | local cache rows only, no HTTP request, `cursor == nil` |
| offline, `waitForLoad: .network` | throws `JsBaoError(code: .listUnavailableOffline)` |
| offline, any other mode | local cache rows |
| `serverTimeout` (a `TimeInterval` in **seconds**, default 10 — renamed from `serverTimeoutMs` in #2367) | bounds every server fetch; exceeding it throws `JsBaoError(code: .listTimeout)`. `0` means unbounded |

`limit` / `cursor` are ignored on local paths — the cache isn't paginated —
and the returned `cursor` is `nil` there. Because of that,
`ownedDocumentsPage(...)` is excluded from the local-first short-circuit: under
the default `waitForLoad` the paged form always fetches from the server, so a
paginating caller gets a real page and a real cursor instead of a `nil` cursor
it would read as "no more pages" (js-bao gates the same branch on
`!returnPage`). The cache-only modes still answer the paged form locally, with
`cursor == nil`. A server-fetched page is also returned as-is rather than
merged with the local-only rows, so a page never exceeds `limit` and a cursor
walk doesn't see the same local rows repeated on every page (js-bao returns its
page before the same merge). The flat `ownedDocuments(...)` keeps the merge.

One deliberate divergence from js-bao: `waitForLoad: .local` returns local rows
and does **not** fire a background refresh, where js-bao's `"local"` does. Only
`localOnly` / `refreshFromServer: false` suppress the refresh in js-bao. This is
what the approved plan for #2360 specifies — `.local` in Swift means "no network
at all".

**The app root document is filtered the same way on every path.** Local rows
and server rows alike drop the root unless `includeRoot: true` is passed,
matched by id (`getRootDocId()`) or the `__ROOT_TAG__` sentinel rather than by
permission — the root's permission is `read-write`, never `owner`. And
`includeRoot: true` against a local cache that doesn't hold the root falls
through to the server rather than answering without it (js-bao parity).

**Deprecations (removed since — see #2367 above).** `documents.list(...)` is a
blocking server fetch and never implemented the local-first half of
`ListDocumentsOptions`, so `refreshFromServer`, `localOnly`, `serverTimeoutMs`,
`waitForLoad` and `returnPage` carried a deprecation warning naming the
replacement, as did `MeOwnedDocumentsOptions.returnPage` (use
`ownedDocumentsPage(...)`). All six were **removed** in #2367; they no longer
compile.

**Fixed:** `documents.listGroupPermissions(documentId:includeSystem: true)` now
sends `?includeSystem=true`. It previously filtered client-side only, and the
server had already stripped the `_`-prefixed system groups — so the flag could
not return a system group at any input.

### Workflow run status comes from the server, unreconciled by the client (#2348)

The server now returns one canonical, already-reconciled run status in
`status.status`, from exactly this vocabulary:

`queued` | `running` | `apply_pending` | `apply_claimed` | `completed` |
`failed` | `terminated` | `missing`

Raw Cloudflare spellings (`complete`, `errored`) no longer reach the wire, and a
terminal run is never rolled back to `running`. The client's own reconciliation
is therefore gone:

- `workflows.getStatus` (and the runId-keyed status fetch behind `waitFor`)
  report the server's `status` verbatim. They no longer map `complete` →
  `completed` / `errored` → `failed`, and no longer fall back to `run.status`
  when the top-level status looks non-terminal.
- `workflows.waitFor` settles only on a server-declared terminal status
  (`completed`, `failed`, `terminated`, `apply_pending`, `apply_claimed`). A run
  row with `endedAt` set but a non-terminal status no longer settles the wait,
  and a terminal state is no longer guessed from `run.errorMessage`.

The `workflowStatus` WebSocket frame still maps `needsApply == true` to
`apply_pending` — the frame is the one surface where the apply state is only
recoverable from that flag.

Apps talking to an up-to-date server see no behavior change. An app that pins a
new client tag against an older server would see the raw statuses that server
sends, since nothing rewrites them anymore.

### `WebSocketManager` is an `actor`; `client.forceReconnect()` is deprecated (#2171)

The WebSocket transport and its reconnect state machine no longer run behind an
`NSLock`. `WebSocketManager` is a Swift `actor`, and every `URLSession` delegate
callback plus the receive loop's failure path now enters through one unbounded,
FIFO `AsyncStream` consumed by a single pump task — so the callback ordering a
class got from `URLSession`'s serial delegate queue is preserved by
construction rather than by convention.

The manager, its delegate protocol and the client's conformance methods went
module-internal in #2363, so almost all of this is invisible to apps. **Two
public changes:**

| Deprecated (still works) | Twin |
| --- | --- |
| `client.forceReconnect()` | `await client.forceReconnectAsync()` |

The synchronous spelling can only *start* the reconnect and return, so an
`isConnected` read immediately after it may still observe the old socket. The
twin returns once the reconnect has been initiated. This rides the existing
next-major window — see the policy section below; `forceReconnect` is class 1
(caller-observable ordering).

`WebSocketError` gains a `.transportFailure(message:code:)` case. It carries the
`Sendable` reduction of the `URLSession` error across the delegate boundary, and
its `errorDescription` returns the original `localizedDescription` **verbatim**,
so `ConnectionErrorEvent.message` reads exactly as it did before. An exhaustive
`switch` over `WebSocketError` needs a new case; a `catch`/`default` does not.

**`try await client.connect()` now throws that reduction instead of the original
`URLError`.** Before this release a transport failure resumed the connect call
with the `URLError` `URLSession` reported; it now resumes with
`WebSocketError.transportFailure(message:code:)`. Nothing about this is caught
by the compiler and the text is unchanged (`localizedDescription` is verbatim,
so logs read identically), so a `catch` that matched on the error's *type* stops
matching silently:

```swift
// Before — no longer entered.
do { try await client.connect() }
catch let error as URLError where error.code == .notConnectedToInternet { … }

// After — the URLError code rides along in the `code` payload.
do { try await client.connect() }
catch let error as WebSocketError {
    if case .transportFailure(_, let code) = error,
       code == URLError.notConnectedToInternet.rawValue { … }
}
```

`(error as NSError).domain` / `.code` shift the same way.

**Not changed:** `client.isConnected` and the manager's four synchronous reads
(`isConnected`, `isConnecting`, `connectionStatus`, `isSocketOpen`) stay
synchronous **permanently**, backed by a `nonisolated` snapshot box (sponsor
decision, 2026-08-02). They keep their exact values and their SwiftUI-callable
shape; undeprecated `…Async` twins sit beside them for callers that would rather
take an actor hop for a strictly-current read. `isSocketOpen` still reads the
socket's live `state`, not a cached boolean.

### The whole package builds in the Swift 6 language mode (#2310)

#1946 put the `JsBaoClient` target in the `.v6` language mode with a per-target
setting and pinned the package default at `[.v5]` so nothing else moved. That
pin is gone: the package now declares `swiftLanguageModes: [.v6]`, and
`SwiftBaoCodegen`, `JsBaoCodegenPlugin`, `JsBaoClientTests`,
`SwiftBaoCodegenTests` and `E2EMiniApp` build in Swift 6 mode with it. There is
no per-target opt-in left in the manifest, so a target added later inherits the
mode instead of silently landing in Swift 5.

Measured before committing to the shape: `SwiftBaoCodegen`,
`SwiftBaoCodegenTests` and `E2EMiniApp` were already clean at `.v6`;
`JsBaoClientTests` had 91 error sites. Those were test-side fixes only — no
library source and no public API changed:

- raw `NSLock.lock()`/`unlock()` inside `async` helpers → scoped `withLock`;
- `DispatchSemaphore.wait` / `Thread.sleep` inside a `Task` → an async wait and
  `Task.sleep`;
- locals mutated from a `@Sendable` callback, and `NSCountedSet` captured by
  one, → the shared `LockedBox` / `FireCounter` containment boxes in
  `Tests/JsBaoClientTests/Helpers/SendableBoxes.swift`;
- lock-guarded `static var` in the `URLProtocol` test stubs → one `LockedBox`
  per stub (a `static var` is global shared mutable state under `.v6` however
  carefully it is locked);
- `YDocument` crossing a `TaskGroup` boundary → the library's own
  `ConfinedYDocument` holder — including the two GCD-based deadlock regression
  markers and the shared watchdog in `Helpers/DeadlockWatchdog.swift`, which
  were the last warning-level sites left in the test target.

The app-layer packages moved with it (`swift-tools-version: 5.9` → `6.0` plus
the same `swiftLanguageModes: [.v6]` pin): `packages/swift-primitive-app`, the
iOS starter template, and the demo. `PrimitiveApp` measured 41 error sites, all
in the DEBUG-only inspector: its HTTP server and response writer are now
`Sendable` (their one mutable property each is lock-guarded, the shape
`SSEChannel` already used), and every route serializes its payload on the main
actor so the value crossing back to the request's `Task` is `Data` rather than
a `[String: Any]`. **An app scaffolded from the template now compiles in the
Swift 6 language mode by default, on both of its build paths** — the SPM pin in
`Package.swift` and `SWIFT_VERSION: "6.0"` in `project.yml`, which is what the
Xcode build (`./run-ios.sh`) reads. Change both if you would rather start in
Swift 5 mode; changing one leaves Xcode and `swift build` disagreeing about the
same source file. The docs example compile harness moved with them, so
documented snippets are graded in the mode the template ships.

`scripts/v6-sendable-gate.sh` moved with the pin: it now asserts the
package-level mode is `[.v6]` and that no target overrides it back — checked
across every target in the manifest, and covering the `-swift-version` unsafe
flag as well as the `swiftLanguageMode` setting — instead of asserting the old
target-scoped shape.

One non-concurrency change to watch for if you flip your own package: under the
Swift 6 language mode `#file` is the *concise* `<module>/<file>` form, not the
full source path. Anything that builds a filesystem path out of `#file` starts
resolving against the working directory instead of the source tree — use
`#filePath` there. That is what it did to this package's cross-platform test
harness locator, where the symptom was silent skips rather than a failure.

**Your app still does not have to adopt the Swift 6 language mode** — the mode
is per-target, so a Swift 5 package can depend on this one. The toolchain floor
is unchanged from #1946 (`swift-tools-version: 6.0`).

### Policy — when a synchronous public member gets an `async` twin (#2244)

The rule the actorization epic (#1993, #1994) has been applying, written down
so it stops being re-decided per phase. **Two classes, and every member falls in
one of them:**

1. **Deprecate + add an `async` twin** when a caller can observe the difference:
   the member returns a result, or it is ordered against another call the caller
   can make. The synchronous form keeps working for one release and is removed
   in the next major. `client.flushAnalytics()`, `client.analytics.logEvent(_:)`,
   `client.setBlobUploadConcurrency(_:)` and — new in this release —
   `AnalyticsContext.logEvent(_:)` are all in this class.
2. **Permanent, documented carve-out** when the member is a pure hand-off with
   no caller-observable ordering **and** making it `async` would break a
   correctness property. A carve-out names its reason here and in the type's
   docstring; it carries no deprecation and gets no twin.

The carve-outs, with their reasons:

| Member | Why it stays synchronous |
| --- | --- |
| `WebSocketManagerDelegate`'s synchronous methods (`webSocketManagerOnStatusChange`, `webSocketManagerOnConnected`, `webSocketManagerShouldReconnect(code:reason:)`, …) | They are called from `URLSession`'s socket callbacks and their answers gate the very next step of the connection. An `async` delegate method would let the socket advance past a `shouldReconnect` decision that has not been made yet. |
| `WebSocketManager`'s four transport reads (`isConnected`, `isConnecting`, `connectionStatus`, `isSocketOpen`) and the `client.isConnected` facade over them | Pure status reads with no result about a pending mutation. They serve from a `nonisolated` snapshot box written from inside the actor on every transition, so the values are identical to the lock version's — including the same snapshot-only caveat the class already documented. They are read from SwiftUI `body`, from `DebugInspector`, and through `DatabasesAPI`'s `isWebSocketOpen: () -> Bool` closure, none of which can `await`. Undeprecated `…Async` twins exist for callers that want a strictly-current read. |
| `BlobManager.downloadUrl` | Reads only the API-URL and app-ID closures, so it is `nonisolated`. It is the blob member most likely to be called straight from a SwiftUI `body` (it feeds an `AsyncImage` URL), where `async` is not available. |
| `AnalyticsQueue.prepared(_:)` | Lowering an event on the caller's thread is the *point*: it is where the `Any` graph stops and where the event's timestamp is taken. Hopping first would stamp the wrong instant. |
| `EventEmitter` subscription and emit | Callbacks run inside `emit` by contract, and `observeOnMainActor`'s hop is enqueued synchronously inside it so cross-event order holds. `async` would replace that ordering with the scheduler's. |

Twins carry a distinct name (`…Async`) rather than being `async` overloads:
Swift prefers the `async` overload in an asynchronous context, so a same-name
twin turns every existing un-`await`ed call inside an `async` function into a
compile error — the source break the window exists to avoid.

### `AnalyticsContext` gains `logEventAsync(_:)`; its synchronous `logEvent` is deprecated (#2244, consolidating #2272)

The handle returned by `client.getLlmAnalyticsContext()` /
`getGeminiAnalyticsContext()` was the last analytics entry point left out of the
Phase D3 window (#1993): its `logEvent` handed the work to an unstructured task
with no twin to await and no compiler nudge, while the same app's
`client.analytics.logEvent` had both. It now matches the rest of the surface.

| Deprecated (still works) | Twin |
| --- | --- |
| `context.logEvent(_:)` | `await context.logEventAsync(_:)` |

The deprecation rides the existing Phase D/E next-major window — no new window,
no separate migration note. What the twin adds is the same thing it adds
elsewhere: it returns once the event has reached the analytics buffer, so it is
ordered against a following flush.

`AnalyticsContext.init` takes an optional `logEventAsync:` closure between the
existing `logEvent:` and `isEnabled:` parameters. It is defaulted, so a
hand-constructed context keeps compiling unchanged; such a context's
`logEventAsync` falls back to the synchronous closure, calling it exactly once.

Also fixed here, in the same family: the `logAnalytics` closures the client
hands `LlmAPI` and `GeminiAPI` passed the event straight to the actor, so
`ingest` stamped its `timestamp` whenever the unstructured task happened to run
rather than when the call site logged it. They now lower the event with
`prepared(_:)` on the caller's thread, the way `getLlmAnalyticsContext()`
already did.

### `observeOnMainActor(_:withDelivery:)` reports when the client emitted (#2244)

New, additive. `observeOnMainActor(_:handler:)` delivers one main-actor hop
after the emit, so a handler that takes its own `Date()` measures that hop along
with the client's work. Anything building a timeline — a debug inspector, a
latency report — wants the emit's own instant instead. It can have it now:

```swift
subscription = client.observeOnMainActor(DocumentLoadedEvent.self, withDelivery: { event, delivery in
    rows.append(Row(at: delivery.emittedAt, order: delivery.sequence, id: event.documentId))
})
```

`EventDelivery` carries two fields, both captured inside the emit before any
handler or stream sees the payload:

- `emittedAt` — the wall-clock instant of the emit. Wall clock, so it can be
  compared with timestamps from outside the process, which also means it can
  move backwards if the system clock is adjusted between two emits.
- `sequence` — position in this emitter's **emit** order, from 1, increasing by
  one per emit across all event keys. Emit order, never delivery order: a
  handler that emits a second event synchronously gives that nested event a
  *higher* sequence even though the nested delivery finishes first. Sort a
  timeline on `sequence` and it cannot invert — including when the system clock
  moves backwards between two emits, which `emittedAt` alone cannot survive.
  The count is per emitter, so per client — two `JsBaoClient` instances in one
  process count independently and their sequences must not be compared.

Nothing changes for existing code. `observeOnMainActor(_:handler:)` keeps its
signature and is now written as a wrapper over the metadata form, so the two
share one delivery path — same main-actor isolation, same emit ordering, same
cancellation. A distinct argument label rather than an overload of the same
name, because two same-arity `observeOnMainActor` overloads would make a call
site whose closure takes anonymous parameters ambiguous.

`stream(for:)` gets no metadata in this pass. Delivering it there would first
need an answer for `replayingLatest:` — whether a replayed value reports its
original emit instant or the replay's — and there is no consumer waiting on it.

Cost: one wall-clock read, one counter increment and one struct initialization
per emit, inside the critical section the emit already entered. No new lock
acquisition and nothing per subscriber. Measured at ~25 ns per emit on an
Apple-silicon debug build.

### The WebSocket plumbing and the logger are internal (#2363)

`WebSocketManagerDelegate`, `WebSocketManager`, `Logger` and `createLogger` were
`public` by accident — they live in `Internal/` and nothing outside the module
implements or calls them. Because the delegate protocol was public,
`JsBaoClient`'s conformance also put its 13 `webSocketManagerOn*` /
`webSocketManagerBuild*` methods on the client's public API, where app code
could read the bearer token out of
`webSocketManagerBuildConnectionRequest(connectionId:)`'s `?token=` URL or call
the `On*` methods to inject connection-lifecycle events the app's own observers
treat as real. All of these are now `internal`.

Two types that *are* public API kept their access and moved out of `Internal/`:
`LogLevel` (now `Types/LogLevel.swift`) and `WebSocketError` (now in
`Types/Errors.swift`, with the client's other public errors). Nothing about
either declaration changed.

**Migration.** Nothing to do unless your app referenced one of the internal
symbols above, which it should not have. Two consequences worth naming:

- `WorkflowsAPI`'s two public initializers no longer take `logger:` — the
  parameter's type is now internal. Drop the argument; an internal overload
  carries the logger inside the module. Set the client's log level with
  `JsBaoClientOptions.logLevel` or `client.setLogLevel(_:)` as before.
- The initializers of the `Internal/` helpers (`AnalyticsQueue`, `AuthController`,
  `BlobManager`, `DocumentManager`, `HttpClientConfig`) are internal too, since
  each takes the now-internal `Logger`. Those types were never meant to be
  constructed from an app.

Unrelated to the `?token=` handshake itself: the WS URL still carries the token
as a query parameter for protocol compatibility with the JS client. Moving to an
Authorization header needs a coordinated server change and is tracked separately.

### Fixed — `databases.executeOperation(timing:)` now actually asks for timings (#2359)

`timing` was encoded as a field in the request body. The server reads the flag
from the `X-Timing` request header, so it never saw it and the response carried
no `_timing` block — the option did nothing. It is sent as `X-Timing: true` now
(and left out of the body, which is where the JS client has always put it), so
`timing: true` returns the per-phase breakdown the docs describe.

No source change is needed in your app: `ExecuteOperationOptions.timing` and
the `timing:` argument on the typed `executeOperation<Params, Output>` overload
keep the same shape. Only the wire changes — a request that used to carry a
`timing` body field the server ignored now carries the header instead.

One caveat if you are still on the deprecated closure init: `DatabasesAPI(makeRequest:)`
cannot carry request headers, so `executeOperation` with `timing: true` now
throws `CLIENT_LEGACY_TRANSPORT_UNSUPPORTED_OPTIONS` from the adapter instead of
silently returning an untimed result. Move to `init(transport:)` (what
`JsBaoClient` already does for you), or drop the `timing` flag. No other
`executeOperation` call shape is affected, and instances built from a
`JsBaoClient` never hit this path.

### Fixed — `documents.validateAccess` and `documents.getRoot` called routes the server doesn't have (#2358)

Both calls always failed with an HTTP 404:

- `validateAccess(documentId:)` sent `GET /documents/{id}/access`. It now sends
  `POST /documents/{id}/validate-access`, the route the server registers and the
  one js-bao uses.
- `getRoot()` sent `GET /documents/root`, which the server resolved as a document
  whose id is the literal string `"root"`. It now resolves the root document id
  from the JWT via `client.getRootDocId()` and fetches that document, matching
  js-bao. When the token carries no `rootDocId` it throws
  `JsBaoError(code: .notFound)` locally instead of issuing a doomed request, and
  on a `DocumentsAPI` with no wired client it throws `JsBaoError(code: .unavailable)`
  — the same guard `openRoot()` already had.

### Requires a Swift 6 toolchain — the package manifest is at tools-version 6.0 (#1946, Phase F)

`Package.swift` moves from `swift-tools-version: 5.9` to `6.0`, and the
`JsBaoClient` target opts into the Swift 6 language mode
(`swiftSettings: [.swiftLanguageMode(.v6)]`). **Resolving this package now needs
Swift 6.0 or later (Xcode 16+)** — that is the floor the manifest imposes, and
it is the only thing this change asks of a downstream app.

The toolchain the package is actually built and tested against is **Swift 6.3
(Xcode 26)**. Toolchains between 6.0 and 6.3 satisfy the manifest but are not
part of our verification. The target builds warning-free under 6.3 — the 11
warning-level `#SendableClosureCaptures` diagnostics this entry used to caveat
were cleared in #2318, so there is no diagnostic left for an older 6.x to grade
as an error.

No public API shape changes. The `Sendable` conformances the mode enforces were
all added by the earlier phases of this epic (#1988, #1991, #1992, #1993,
#1994), each recorded in its own entry below; this entry is the mode itself
becoming the compiler's job rather than a gate script's.

**Your app does not have to adopt the Swift 6 language mode.** The language mode
is per-target: a package in Swift 5 mode can depend on a target in Swift 6 mode.
(The rest of this package followed in #2310 — see the entry above.)

### Breaking — `BlobManager` is an actor; the synchronous blob-queue surface is deprecated or removed (#2172)

`BlobManager` was `final class` + `NSLock` + `@unchecked Sendable`; it is an
`actor` now, with no lock and no `Sendable` opt-out left. This is the Phase D
follow-up split out of #1993, and it follows the same Fork 1 Option C policy the
`AnalyticsQueue` entry below established — with one addition, because the blob
surface has synchronous *reads* and synchronous *result-returning mutators*
that a deprecated shim cannot answer honestly.

**`downloadUrl` is unaffected and stays synchronous permanently.** It reads only
the API-URL and app-ID closures, so it is `nonisolated`. That is deliberate: it
is the blob member most likely to be called straight from a SwiftUI `body`
(it feeds an `AsyncImage` URL), and it carries no deprecation and no twin.
`upload`, `uploadFile`, `list`, `get`, `read`, `prefetch` and `delete` were
already `async` and are unchanged.

**Three void-returning verbs keep working, deprecated, beside an `Async`
twin** — six spellings between the client-wide, app-wide and per-document
forms. They are removed in the next major release.

| Deprecated (still works) | Twin |
| --- | --- |
| `client.setBlobUploadConcurrency(_:)` | `await client.setBlobUploadConcurrencyAsync(_:)` |
| `client.documents.pauseAllUploads(documentId:)` | `await client.documents.pauseAllUploadsAsync(documentId:)` |
| `client.documents.resumeAllUploads(documentId:)` | `await client.documents.resumeAllUploadsAsync(documentId:)` |
| `client.documents.setUploadConcurrency(_:)` | `await client.documents.setUploadConcurrencyAsync(_:)` |
| `client.document(id).blobs().pauseAll()` | `await client.document(id).blobs().pauseAllAsync()` |
| `client.document(id).blobs().resumeAll()` | `await client.document(id).blobs().resumeAllAsync()` |

While you stay on the deprecated forms the work is handed to an unstructured
task, so it is not ordered against **anything** that follows it — not a read,
and not another deprecated call:

- A following read may not see it: an `uploadsAsync()` issued straight after
  `pauseAll()` may not see the pause yet.
- **Two deprecated calls are not ordered against each other.** Swift makes no
  FIFO guarantee for two independent tasks reaching the same actor, so
  `pauseAll()` followed by `resumeAll()` can apply in either order. If the
  resume lands first it finds nothing paused and does nothing, then the pause
  applies — leaving every upload for the document paused, with no
  `blobs:upload-resumed` event and no armed retry timer. `setUploadConcurrency(1)`
  then `setUploadConcurrency(5)` can likewise settle on 1.

Use the twins whenever ordering matters. `await` makes both hazards go away.

**The reads and the result-returning mutators cannot survive the window, so they
become `@available(*, unavailable, renamed:)` stubs.** The call is a compile
error with a one-click rename fix-it in Xcode rather than "no such member". A
synchronous read would have to answer from a published mirror of the queue — a
second source of truth — and a synchronous `pauseUpload` would have to return a
`Bool` describing the queue *before* the mutation it just scheduled. Neither is
honest, so neither ships.

| Removed (compile error + rename fix-it) | Use |
| --- | --- |
| `client.getBlobUploadConcurrency()` | `await client.getBlobUploadConcurrencyAsync()` |
| `client.documents.uploads(documentId:)` | `await client.documents.uploadsAsync(documentId:)` |
| `client.documents.getUploadConcurrency()` | `await client.documents.getUploadConcurrencyAsync()` |
| `client.documents.pauseUpload(blobId:documentId:)` | `await client.documents.pauseUploadAsync(blobId:documentId:)` |
| `client.documents.resumeUpload(blobId:documentId:)` | `await client.documents.resumeUploadAsync(blobId:documentId:)` |
| `client.document(id).blobs().uploads()` | `await client.document(id).blobs().uploadsAsync()` |
| `client.document(id).blobs().pauseUpload(blobId:)` | `await client.document(id).blobs().pauseUploadAsync(blobId:)` |
| `client.document(id).blobs().resumeUpload(blobId:)` | `await client.document(id).blobs().resumeUploadAsync(blobId:)` |

The twins carry a distinct name rather than being `async` overloads of the same
one for the reason the D3 entry gives: Swift prefers the `async` overload in an
asynchronous context, so a same-name twin turns every existing un-`await`ed call
into a compile error.

**If you hold a `BlobManager` directly, every member in the table below is
`async` now.** (`downloadUrl` is the exception — it is `nonisolated`, so it
stays synchronous there too.) That is a source break in the same shape as
`AnalyticsQueue`'s below, and it is separate from the accessor's deprecation —
`client.getBlobManager()` returns an `actor`, so calls through it are `await`ed
regardless of what the accessor is annotated with:

| Was | Now |
| --- | --- |
| `manager.listUploads(documentId:)` | `await manager.listUploads(documentId:)` |
| `manager.pauseUpload(_:documentId:)` / `resumeUpload(_:documentId:)` | `await manager.pauseUpload(_:documentId:)` / `await manager.resumeUpload(_:documentId:)` |
| `manager.pauseAll(documentId:)` / `resumeAll(documentId:)` | `await manager.pauseAll(documentId:)` / `await manager.resumeAll(documentId:)` |
| `manager.setUploadConcurrency(_:)` / `getUploadConcurrency()` | `await manager.setUploadConcurrency(_:)` / `await manager.getUploadConcurrency()` |
| `manager.clearCache()` | `await manager.clearCache()` |

`clearCache()` gets no twin at all: a direct manager holder is taking the
all-members-async break anyway, and the facade path
(`client.evictAllLocal()`) was already `async`.

Two more changes:

- **`client.getBlobManager()` is deprecated.** Everything it was used to reach is
  already on `client.documents` (the app-wide queue verbs) and
  `client.document(id).blobs()` (the per-document ones). Removed in the next major
  release; no new namespace is added in this window.
- **`BlobManager`'s initializer takes its collaborators.** It was six
  post-construction `var` setters plus an emitter; an actor has no synchronous
  setter, so they are `init` parameters (all defaulted). Only `JsBaoClient` ever
  constructed one. The dead `getCurrentUserId` dependency is gone — it was
  assigned and never read.

### `DatabaseSubscriptionRegistry` loses two unused methods (#1993, Phase D4)

`has(databaseId:subscriptionKey:)` and `clear()` are removed. Both were
`internal` with no caller anywhere in the client or its tests. The registry
itself stays a `final class` + `NSLock` deliberately — it does no I/O, so an
actor would buy nothing and would cost `databases.subscribe(...)` its
synchronous shape. Its `@unchecked Sendable` conformance and `AuthController`'s
now carry written safety arguments naming the state each lock confines.

### Breaking — `AnalyticsQueue` is an actor; the synchronous analytics surface is deprecated (#1993, Phase D3)

`AnalyticsQueue` was `final class` + `NSLock` + `@unchecked Sendable`; it is an
`actor` now, with no lock and no `Sendable` opt-out left.

**Two things break: `AnalyticsAPI`'s initializer** (see the bottom of this
entry) **and `AnalyticsQueue`'s own members** (table below). Only `JsBaoClient`
ever constructed an `AnalyticsAPI`, and the queue is normally reached through
`client.analytics` rather than directly, so unless you hold one of these two
types by hand neither reaches you.

`AnalyticsQueue` is `public`, so its conversion is a source break in the same
shape as `OfflineStore`/`KvCache` in the D2 entry below:

| Was | Now |
| --- | --- |
| `queue.logEvent(["action": "x"])` (`[String: Any]`) | removed — use `logEvent(AnalyticsEventInput)`, `logEvent([String: JSONValue])` or `logEvent(PreparedEvent)` |
| `queue.destroy()` | `await queue.destroy()` |
| `queue.flush()` | `await queue.flush()` |
| `queue.setPlanOverride(p)` | `await queue.setPlanOverride(p)` |
| `queue.setAppVersionOverride(v)` | `await queue.setAppVersionOverride(v)` |
| `queue.persistBuffer()` / `queue.restoreBuffer()` | `await queue.persistBuffer()` / `await queue.restoreBuffer()` |

These get no deprecated synchronous twin, for the reason the D2 entry gives:
a synchronous member on an actor has to read a lock-guarded mirror, which for a
mutating member means the write lands somewhere the actor cannot see.

**Nothing you call on `JsBaoClient` or `client.analytics` stops compiling.**
Every synchronous member on those two surfaces survives the deprecation window
and is removed in the next major release. Each gained an `Async` twin:

| Deprecated (still works) | Twin |
| --- | --- |
| `client.logAnalyticsEvent(_:)` | `await client.logAnalyticsEventAsync(_:)` |
| `client.flushAnalytics()` | `await client.flushAnalyticsAsync()` |
| `client.setAnalyticsPlanOverride(_:)` | `await client.setAnalyticsPlanOverrideAsync(_:)` |
| `client.setAnalyticsAppVersionOverride(_:)` | `await client.setAnalyticsAppVersionOverrideAsync(_:)` |
| `client.analytics.logEvent(_:)` | `await client.analytics.logEventAsync(_:)` |
| `client.analytics.logSnapshot(context:)` | `await client.analytics.logSnapshotAsync(context:)` |
| `client.analytics.flush()` | `await client.analytics.flushAsync()` |
| `client.analytics.setPlanOverride(_:)` | `await client.analytics.setPlanOverrideAsync(_:)` |
| `client.analytics.setAppVersionOverride(_:)` | `await client.analytics.setAppVersionOverrideAsync(_:)` |

Two reasons the twins carry a distinct name rather than being `async` overloads
of the same one. Swift **prefers** the `async` overload in an asynchronous
context, so a same-name twin would turn every existing un-`await`ed call inside
an `async` function into a compile error — the source break the window exists to
avoid (verified by compile probe on Swift 6.3.1). And `flushAsync()` genuinely
differs from `flush()`: it returns only once the batch has reached the socket,
where the synchronous one returns as soon as the send is scheduled.

**What differs while you stay on the synchronous members.** They hand the work
to an unstructured task, so two consecutive calls are not ordered against each
other: an event logged immediately before a `flush()` may miss *that* batch. It
is not lost — it goes out with the next one — but if you need the ordering, use
the twins, which do the work on your task. The event's `timestamp` is stamped
when you call, either way.

Two more changes:

- **`AnalyticsAPI`'s initializer takes the queue.** It was five injected
  closures; it is `AnalyticsAPI(queue:resolveUserUlid:)` now. The closures could
  not carry the `async` twins, and a facade that silently dropped half its
  surface would be worse than a compile error. Only `JsBaoClient` ever
  constructed one.
- **`AnalyticsEventInput.asJSONObject()`** is the queue's entry shape now
  (`asDictionary()` is still there for callers on the `Any` graph). Related:
  `JSONValue(jsonAny:subject:)` and `JSONValue.typedRow(from:subject:)` lower an
  `Any` graph structurally, without a `JSONSerialization` round trip.

### Breaking — `OfflineStore` and `KvCache` are actors (#1993, Phase D2)

Both types were `final class` + `NSLock` + `@unchecked Sendable`; both are
`actor`s now, with no lock and no `Sendable` opt-out left. Every member that was
synchronous is actor-isolated, so a caller reaching one of these types directly
adds `await`:

| Was | Now |
| --- | --- |
| `offlineStore.setStorageProvider(p)` | `await offlineStore.setStorageProvider(p)` |
| `offlineStore.setAuthStorageProvider(p)` | `await offlineStore.setAuthStorageProvider(p)` |
| `offlineStore.getStorageProvider()` | `await offlineStore.getStorageProvider()` |
| `kvCache.setStorageProvider(p)` | `await kvCache.setStorageProvider(p)` |
| `kvCache.setUserId(id)` | `await kvCache.setUserId(id)` |

These five members get no deprecated synchronous twin. A synchronous member on
an actor has to read a lock-guarded mirror of the actor's state, which for a
*setter* means the write lands somewhere the actor does not see — a correctness
hazard rather than a compatibility win. And a same-name `async` twin does not
buy source compatibility either: in an asynchronous context Swift prefers the
`async` overload, so an existing un-`await`ed call becomes a compile error
whether or not the synchronous original survives (verified by compile probe on
Swift 6.3.1). Neither type is reachable from `JsBaoClient`'s public surface, and
nothing in the Primitive app layer touches them.

Three related changes:

- **`KvCache.setEmitter` is removed.** The emitter is supplied at construction:
  `KvCache(emit:)`, in both its typed and deprecated-untyped forms. Setting it
  afterwards would be a synchronous mutation of actor state, which is exactly
  what the conversion removes.
- **`CacheFacade`'s initializers no longer take `emit:`.** The facade used to
  forward the closure into `KvCache` after the fact and cannot any more. A
  parameter that quietly dropped the caller's closure would be worse than no
  parameter, so it is gone rather than deprecated. Supply the emitter where the
  `KvCache` is constructed.
- **`OfflineStore`'s analytics payload is typed.**
  `persistAnalyticsQueue(appId:userId:events:)` takes `[[String: JSONValue]]`
  and `loadAnalyticsQueue(appId:userId:)` returns it, instead of
  `[[String: Any]]` — an `Any` cannot cross the new isolation boundary. The
  persisted JSON on disk is unchanged, so a queue written by an earlier build
  still restores.

### The cache's value type is `JSONValue`, and its fetcher is `@Sendable` (#1993, Phase D1)

`KvCache` and `CacheFacade` carry cached values as `JSONValue` rather than
`Any`. The generic `fetchCached<T>` / `fetchHttp<T>` signatures are unchanged
apart from their fetcher closure, which is now `@Sendable` — it has always run
inside the in-flight-dedup `Task`, that just wasn't stated in the type. A
closure literal needs no edit; a closure capturing non-`Sendable` state gets a
warning today (an error once the package moves to Swift 6).

Four behavior notes:

- Values that are not JSON-representable are now rejected with
  `JsBaoError(.invalidArgument)` instead of being cached as their
  `String(describing:)` text. In practice this only ever "worked" until the
  process restarted — the persistent tier has always stored JSON.
- A `Codable` model cached directly now survives the persistent tier too; it
  previously round-tripped only while it stayed in memory. It is materialized
  by decoding the cached JSON, and the decode is accepted only if it read at
  least one key that was actually in the entry — an all-optional model read
  from an entry of a different shape reads back as `nil` (the same answer the
  pre-#1993 dynamic cast gave, so a caller treating `nil` as "not cached"
  refetches as before) rather than as a model with every field `nil`.
- **Integers are exact only to 2^53.** `JSONValue` has one numeric case,
  `.number(Double)`, so `1234567890123456789` cached and read back is
  `1234567890123456768`, with nothing thrown. Before this change the memory
  tier handed your own fetcher's value straight back, so an `Int` survived
  until the process restarted. Cache a wider integer as a `String`. (An
  `Int64` field on a `Codable` model does not help here: a model cached
  through `KvCache` is lowered to `JSONValue` on the way in.)
- **`CacheUpdatedEvent.value` carries the JSON graph now**, not the value your
  fetcher returned. The payload is typed `Any?`, so `event.value as? MyModel`
  in a `.cacheUpdated` subscriber compiles and returns `nil` at runtime; read
  it as `[String: Any]` (or re-decode it) instead. This only affects callers
  who pass their own typed fetcher to `CacheFacade.fetchCached` *and*
  subscribe to `.cacheUpdated` — the client's own cache users were already on
  the graph.

On-disk cache entries written by earlier builds still load: every entry an
earlier build could write is a valid JSON object or array, and those decode
unchanged. (An earlier draft of this entry credited compatibility to a
non-JSON `String(describing:)` fallback; that fallback could not in fact
produce an on-disk entry, because `JSONSerialization` raises rather than throws
for a scalar top level. The loader is nonetheless still forgiving: stored text
that is not valid JSON at all reads back as a string, and a bare JSON scalar
such as `42` or `true` reads back as `.number` / `.bool` rather than as the
text of the entry.)

### Breaking — the untyped event surface is deprecated; events are `AsyncStream`s now (#1994)

`client.events` and everything reached through it — `on(_:handler:)`,
`onAny(_:handler:)`, `emit(_:_:)`, and the free
`waitForEvent(emitter:event:timeout:predicate:)` — are `@available(*,
deprecated)` and are **removed in the next major release**. They keep working,
with the delivery they have always had (synchronous, inside `emit`, in
registration order), for the whole window.

Three replacements, all on `JsBaoClient`. Each derives the event key from the
payload type, so a mis-annotated handler is now a compile error rather than a
handler that silently never fires:

```swift
// every occurrence — the subscription lives as long as the loop
.task {
    for await status in client.stream(for: StatusChangedEvent.self) {
        isConnected = status.status == .connected
    }
}

// a callback that runs on the main actor; hold the subscription or it cancels
statusSubscription = client.observeOnMainActor(StatusChangedEvent.self) { event in
    isConnected = event.status == .connected
}

// one occurrence
let loaded = try await client.nextEvent(DocumentLoadedEvent.self, timeout: 30) {
    $0.documentId == docId
}
```

Migration, by shape:

| Before | After |
| --- | --- |
| `client.events.on(.status) { (e: StatusChangedEvent) in … }` | `for await e in client.stream(for: StatusChangedEvent.self)`, or `client.observeOnMainActor(StatusChangedEvent.self) { e in … }` |
| `client.events.onAny(.status) { payload in … }` | `client.stream(for: StatusChangedEvent.self)` — the payload arrives typed |
| `try await waitForEvent(emitter: client.events, event: .sync)` | `try await client.nextEvent(SyncEvent.self)` |

Notes:

- `stream(for:)` takes `buffering:` (default `.unbounded`, which never drops;
  pass `.bufferingNewest(1)` for high-frequency events where only the latest
  value matters) and `replayingLatest:` (default off; the last value is retained
  only for `StatusChangedEvent`, `NetworkModeEvent` and `AuthStateEvent`).
- Ordering is per-stream FIFO. Two streams have no order relative to each other
  — a change from `on()`, where every callback ran inside one `emit`. Use one
  `observeOnMainActor` per event, or await both in a single task, when you need
  cross-event order: `observeOnMainActor` handlers on one client run in emit
  order, including across event types.
- A stream's subscription lives as long as the stream value, which is
  `AsyncStream`'s own rule. `for await e in client.stream(for: …)` unsubscribes
  when the loop ends because the stream is a temporary the loop owns; if you
  instead store it (`let events = client.stream(for: …)`), breaking out of the
  loop leaves `events` subscribed and buffering until that variable is released.
- `nextEvent` throws `JsBaoError(code: .unavailable)` on timeout and
  `CancellationError` if the calling task is cancelled.
- `observeOnMainActor` is deliberately **not** `@discardableResult`: dropping the
  returned `EventSubscription` cancels the subscription. Cancelling on the main
  actor is immediate — a handler cannot run for an event emitted before the
  cancel.

### Breaking — nine events changed from `[String: Any]` to typed payloads (#1994)

`meUpdated`, `pendingCreateFailed`, `authRefreshDeferred`, the five
`offlineAuth*` events and `blobsQueueDrained` are typed structs now
(`MeUpdatedEvent`, `PendingCreateFailedEvent`, …). A handler still annotated
`[String: Any]` keeps receiving the pre-conversion dictionary, key for key, for
the whole deprecation window — so existing `on`/`onAny` subscribers do not break
before the removal.

`MeUpdatedEvent` mirrors the JS payload: `value` is the me record, plus
`source` and `updatedAt`. The legacy dictionary is still the whole
`{"type": "meUpdated", "value": …}` WebSocket frame, which is what the
pre-conversion emit delivered.

### Breaking — `CacheFacade`'s `emit:` parameter is typed (#1994)

`CacheFacade.init(kvCache:getNetworkMode:transport:emit:)` and
`KvCache.init(emit:)` / `setEmitter(_:)` take
`@Sendable (any JsBaoEventPayload) -> Void` instead of
`@Sendable (JsBaoEvent, Any) -> Void`. Deprecated overloads taking the old
closure shape ship alongside, so an existing call site warns rather than fails
to compile.

Superseded later in this same unreleased window by the #1993 Phase D2 entry
above: `CacheFacade` no longer takes `emit:` at all, and `KvCache.setEmitter`
is gone — the emitter reaches the cache through `KvCache.init(emit:)`, in both
its typed and deprecated-untyped forms.

### Breaking — paginated query results carry `PrimitiveRow` instead of `[String: Any]` (#1992)

Every untyped paginated query now returns `PagedQueryResult<PrimitiveRow>`
rather than `PagedQueryResult<[String: Any]>`:

- `DynamicModel.queryPaged(_:options:)` and `queryPaged(_:options:include:)`
- `BaoModelQueryEngine.queryPaged(modelName:…)`
- `JsBaoClient.queryPagedShared(_:filter:options:)` (and the `include:` overload)
- `JsBaoClient.hasManyThroughShared(…, limit:…)`

`PrimitiveRow` is the shared row bag — the type `RelatedRecords` was
generalized into (`RelatedRecords` is now a spelling of `PrimitiveRow`, so
generated models and existing `_related` code are unchanged). It is
`@unchecked Sendable` with a written safety argument, which is what makes a
page of untyped rows able to cross an isolation boundary at all.

**Migrating:** field reads are unchanged — `row["title"] as? String` works on
the bag exactly as it did on the dictionary, and generated
`compactMap { Model(row: $0) }` call sites bind unchanged. Only code that
*named* the type has to change:

```swift
// before
let page: PagedQueryResult<[String: Any]> = try model.queryPaged(nil)
let dicts: [[String: Any]] = page.data

// after
let page: PagedQueryResult<PrimitiveRow> = try model.queryPaged(nil)
let dicts: [[String: Any]] = page.data.map(\.raw)
```

**`PrimitiveRow` compares equal and hashes identically regardless of content.**
This is deliberate — it is inherited from `RelatedRecords`, and it is what
keeps a generated model's synthesized `==` from varying with whether an
include was requested — but it is a sharp edge now that the same type is the
element of every paginated result:

```swift
XCTAssertEqual(pageA.data, pageB.data)  // passes for ANY two same-length pages
Set(page.data)                          // collapses to one element
page.data.contains(row)                 // true for any non-empty page
page.data.firstIndex(of: row)           // always 0
```

Compare fields out of `raw` instead (`page.data.map(\.raw) as NSArray`, or an
explicit per-field check), and don't use rows as `Set` members or `Dictionary`
keys.

The **unpaginated** `query` / `queryShared` / `findAll` returns are unchanged
(`[[String: Any]]`) — they make no `Sendable` claim, so there was nothing to
make honest.

Also in #1992: `DynamicModel.subscribe`, `MultiDocModel.subscribe` and
`JsBaoClient.subscribeShared` now take (and return) `@Sendable` closures.
Callbacks run on whichever thread committed the change, so this states a
requirement that was always in force. Under Swift 5 language mode a
non-`@Sendable` callback is a warning, not an error.

The requirement is carried all the way to app code, not just the client
boundary: **codegen now emits**

```swift
static func subscribe(_ callback: @escaping @Sendable () -> Void) -> @Sendable () -> Void
```

so regenerate your models when you bump the tag. `swift-primitive-app`'s
`ModelSubscribable.subscribe` and `LoaderTrigger.onModel(subscribe:)` widen to
match, which keeps `.onModel(subscribe: MyRecord.subscribe)` and
`extension DynamicModel: ModelSubscribable {}` binding. A callback of your own
that captures thread-bound state now has to say so.

`OpenDocumentResult` gains `confinedDoc` (a `ConfinedYDocument`) and is now
plainly `Sendable`; `.doc` still works and returns the same live document.

### Breaking — the untyped `Any` HTTP surface is deprecated, and part of it changes shape now (#1991)

Every API class in the client used to be built on one injected closure —
`makeRequest(_ method: String, _ path: String, _ data: Any?) async throws -> Any`
— so request bodies were `[String: Any]` dictionaries and responses were
`JSONSerialization` graphs that each call site cast by hand. That closure is
replaced by a typed `Transport`: bodies are `Encodable`, responses are
`Decodable`, and dynamic payloads use `JSONValue`.

Most apps are unaffected: the documented `client.auth.*`, `client.documents.*`,
`client.databases.*`, … signatures are unchanged, and the old initializers and
methods still compile.

**What is deprecated (still works, removed in the next major):**

- `client.makeRequest(_:_:_:)` — use `client.request(method:path:body:)` for a
  typed response, or `client.requestJSON(method:path:)` when the shape is
  genuinely dynamic.
- `client.makeRawRequest(_:_:_:headers:)` — use
  `client.requestData(method:path:body:options:)`.
- Every API class's closure-taking init — use `init(transport:)`. Most take
  `init(makeRequest:)`; `IntegrationsAPI`'s is `init(makeRawRequest:)`, and
  `MeAPI` / `BlobBucketsAPI` take both. "Still works" is conditional for the
  two that need raw bytes: a `BlobBucketsAPI(makeRequest:)` or
  `MeAPI(makeRequest:)` built without the matching `makeRawRequest` closure
  now throws `CLIENT_LEGACY_TRANSPORT_UNSUPPORTED_OPTIONS` at runtime from
  `upload` / `download` / `uploadAvatar`, where it previously threw a
  `JsBaoError(.unavailable)`.

The new escape hatches:

```swift
// Typed — decode straight into your own type.
struct Health: Decodable { let ok: Bool }
let health: Health = try await client.request(method: .get, path: "/health")

// Dynamic — a Codable, Sendable JSONValue instead of an Any graph.
let me = try await client.requestJSON(method: .get, path: "/me")
let userId = me?["userId"]?.stringValue

// Bytes — untouched, with the status, no throw on non-2xx.
let (bytes, status) = try await client.requestData(method: .get, path: "/blobs/\(id)")
```

**Bug fix on the deprecated path:** `makeRawRequest` used to rebuild the
response from decoded text (`(response.text ?? "").data(using: .utf8)`), which
corrupted any download that was not valid UTF-8. It now returns the response
bytes untouched, like `requestData`. Binary blob downloads that came back
corrupted are fixed; code that relied on the corrupted bytes is not.

**Source breaks in this release** — these are compile errors, not
deprecations, and are why this change belongs to a major:

1. **`AuthController` is `public`, and its methods changed.** They now return
   the typed DTOs instead of `[String: Any]`. Construction is *not* affected:
   the `public init(appId:apiUrl:logger:offlineStore:emitter:refreshProxy:persistConfig:)`
   is unchanged. The transport is now injected afterwards with the new
   `public func setTransport(_:)`, which may be called **once** — a second
   call trips a `precondition` (a runtime abort, not a compile error). The
   `var makeRequest` it replaces was `internal`, so its removal is invisible
   to consumers. Most apps never touch any of this — it is internal plumbing
   behind `client.auth` — but the methods are public API, so the break is
   real.
2. **`AuthAPI`'s closure-taking `public init` changed signature.** It now takes
   typed closures. `client.auth` itself is unchanged.
3. **Five top-level `JsBaoClient` methods return typed DTOs instead of
   `[String: Any]`:**

   | Method | Was | Now |
   |---|---|---|
   | `handleOAuthCallback` | `[String: Any]` | `OAuthCallbackResult` |
   | `magicLinkVerify` | `[String: Any]` | `MagicLinkVerifyResult` |
   | `otpVerify` | `[String: Any]` | `OtpVerifyResult` |
   | `enableOfflineAccess` | `[String: Any]` | `EnableOfflineAccessResult` |
   | `handleAppleCallback` | `[String: Any]` | `OAuthCallbackResult` |

   The first four are `public`; `JsBaoClient.handleAppleCallback` is
   `internal` (the public Apple entry point is
   `signInWithApple(presentationAnchor:)`, which is unchanged), so it breaks
   nothing on its own — but its `public` counterpart
   `AuthController.handleAppleCallback` changed the same way, which break 1
   covers.

   Read fields off the returned struct instead of subscripting a dictionary.
   **`magicLinkVerify` and `otpVerify` no longer expose the raw `token`.** The
   client applies it internally as before, so sign-in works unchanged; call
   `client.auth.getToken()` if you need the token itself.

4. **Two public `AuthController` passkey methods changed a *parameter* type**,
   not just a return type:

   ```swift
   // was
   public func passkeyAuthFinish(credential: [String: Any], challengeToken: String) async throws -> [String: Any]
   public func passkeyRegisterFinish(credential: [String: Any], challengeToken: String, deviceName: String?, inviteToken: String?) async throws -> [String: Any]

   // now
   public func passkeyAuthFinish(credential: JSONValue, challengeToken: String) async throws -> PasskeySignInResult
   public func passkeyRegisterFinish(credential: JSONValue, challengeToken: String, deviceName: String?, inviteToken: String?) async throws -> PasskeyRegistrationResult
   ```

   This needs the *opposite* repair from the advice above: the return value is
   read off a struct, but the argument must now be **constructed**. Convert
   the WebAuthn dictionary you hold before the call:

   ```swift
   let credential = try JSONDecoder().decode(
       JSONValue.self,
       from: JSONSerialization.data(withJSONObject: credentialDictionary)
   )
   // or, from a Codable credential model:
   let credential = try JSONValue(encoding: myCredentialModel)
   ```

   Callers of `client.auth.passkeyAuthFinish` / `passkeyRegisterFinish` are
   **not** affected — those wrappers still take `[String: Any]` and do the
   conversion internally — and neither are the native entry points
   (`signInWithPasskey` / `registerPasskey`).

   Counting these two, ten methods change shape in this release, not the
   four in the table above.

**Numeric precision, worth knowing before you use `JSONValue`:** it has a
single `.number(Double)` case, matching JavaScript's `number` (which is what
the servers and the JS client speak). Integers are exact to 2^53. Dynamic
payloads — `DoDb` record fields, document `metadata` — that need larger exact
integers should carry them as strings, or be modeled with a typed `Codable`
struct using `Int64`, which decodes from the wire bytes and never passes
through `JSONValue`. Workflow `input`/`meta` are exempt: `workflows.start` and
`workflows.runSync` serialize the caller's dictionary straight to the request
bytes, so an `Int64` there goes out exactly as it did before.

### Breaking — generated model reads are now synchronous (#1156)

The generated cross-document model facade previously split its static reads
into two conventions: `find` and `findAll` were `async throws` while
`query`, `queryOne`, `count`, `aggregate`, `findByUnique`, and `queryPaged`
were synchronous `throws`. The generated relationship instance accessors
(`task()`, `profile()`, `viaJoin()`, etc.) were likewise `async throws`.

All of these now emit **synchronous `throws`**. None of them ever suspended —
every method delegates to a synchronous in-process CRDT read — so the `async`
was cosmetic. Decode-loudness is unchanged: `find`/`findAll` still throw
`PrimitiveDecodeError` when a stored row no longer decodes as the typed model.

**Migration:** drop `await` from calls to these methods. Because the methods
were never truly suspending, a stale `await` produces a "no `async` operations
occur within `await`" warning rather than a hard error, so existing call sites
keep compiling until updated.

```swift
// Before
let note = try await Note.find(id)
let all  = try await Note.findAll()
let author = try await post.author()

// After
let note = try Note.find(id)
let all  = try Note.findAll()
let author = try post.author()
```

Synchronous SwiftUI `body` / computed-property contexts can now read a model
inline without a `Task { }` wrapper.

This deliberately reverses #992's JS call-shape parity for `find`/`findAll`:
the Swift facade reads an in-process synchronous store, so a synchronous API is
the truthful shape. The internal `DynamicModel` / `MultiDocModel` `find(id:)`
method is unrelated and unchanged.

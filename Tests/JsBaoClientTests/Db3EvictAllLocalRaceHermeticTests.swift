import XCTest
@testable import JsBaoClient

/// #7623 — what changes while `client.evictAllLocal()` removes a db3 copy:
///
/// - another user signing in while the copy is unbound stops the pass, with
///   nothing purged and nothing forgotten, and a purge asked for the previous
///   user never reaches the next user's store;
/// - a subscription made once the removal began is not ended: it opens when
///   the copy is gone, and is told of no copy before that;
/// - a document door waits for a removal under way, and one opening the db3
///   keeps its copy.
final class Db3EvictAllLocalRaceHermeticTests: XCTestCase {

    private static let id = "01JD7623EVALLRACEXXXXXXXXX"

    /// One stored, bound, idle copy of `user`'s. `onUnbind` runs inside its unbind.
    private final class World: @unchecked Sendable {
        private let lock = NSLock()
        private var _user = "a"
        private var stored = true
        private var bound = true
        private var opened = false
        private var _steps: [String] = []
        private var _onUnbind: (@Sendable () async -> Void)?

        var user: String {
            get { lock.withLock { _user } }
            set { lock.withLock { _user = newValue } }
        }
        var steps: [String] { lock.withLock { _steps } }
        var onUnbind: (@Sendable () async -> Void)? {
            get { lock.withLock { _onUnbind } }
            set { lock.withLock { _onUnbind = newValue } }
        }
        func step(_ name: String) { lock.withLock { _steps.append(name) } }

        func deps() -> Db3LifecycleDeps {
            Db3LifecycleDeps(
                emit: { [self] payload in if payload is Db3EvictedEvent { step("evicted") } },
                socketUp: { true },
                resolveFormat: { _ in 3 },
                open: { [self] _ in
                    lock.withLock {
                        _steps.append("open")
                        (stored, bound, opened) = (true, true, true)
                    }
                },
                close: { [self] _ in lock.withLock { opened = false } },
                unbind: { [self] _ in
                    step("unbind")
                    await onUnbind?()
                    lock.withLock { bound = false }
                },
                isOpen: { [self] _ in lock.withLock { opened } },
                isBound: { [self] _ in lock.withLock { bound } },
                syncMarks: { [self] _ in
                    lock.withLock {
                        bound ? Db3SyncMarks(cursor: 2, permission: nil, lastCatchUpAt: 1_000, replacing: false, staged: false) : nil
                    }
                },
                storedState: { [self] _ in
                    lock.withLock { stored ? RecordLogStoredState(cursor: 2, rows: 1, writers: [], replacing: false, lastCatchUpAt: 1_000) : nil }
                },
                storedIds: { [self] in lock.withLock { stored ? [Db3EvictAllLocalRaceHermeticTests.id] : [] } },
                user: { [self] in user },
                purgeOf: { [self] _, _, user in
                    lock.withLock {
                        _steps.append("purge \(user ?? "nobody")")
                        stored = false
                    }
                    return Db3PurgeOutcome(purged: true)
                },
                forgetPurged: { [self] _, _ in step("forget") }
            )
        }
    }

    func testAnotherUserSigningInDuringTheUnbindStopsItBeforeAnythingIsPurged() async throws {
        let world = World()
        let lifecycle = Db3Lifecycle(deps: world.deps())
        world.onUnbind = { world.user = "b" }

        let kept = try await lifecycle.evictAllStored(force: true)

        XCTAssertNil(kept, "it stopped")
        XCTAssertEqual(world.steps, ["unbind"])
    }

    func testASubscriptionMadeDuringTheRemovalOpensOnceTheCopyIsGone() async throws {
        let world = World()
        let lifecycle = Db3Lifecycle(deps: world.deps())
        let late = LockedBox<Db3Subscription?>(nil)
        let early = LockedBox<Bool>(false)
        world.onUnbind = {
            let subscription = try? lifecycle.subscribe(Self.id, options: Db3SubscribeOptions(readyTimeout: .infinity))
            late.value = subscription
            try? await Task.sleep(nanoseconds: 100_000_000)
            early.value = subscription?.availableResult != nil || world.steps.contains("open")
        }

        let kept = try await lifecycle.evictAllStored(force: true)

        XCTAssertEqual(kept, [Self.id], "the subscription holds it now")
        XCTAssertFalse(early.value, "it was answered from, or opened onto, the copy being removed")
        let subscription = try XCTUnwrap(late.value)
        try await settles(within: 5, "available()") { try await subscription.available() }
        XCTAssertTrue(subscription.state.subscribed)
        XCTAssertEqual(world.steps, ["unbind", "purge a", "forget", "evicted", "open"])
        subscription.dispose()
    }

    func testADocumentDoorWaitsForTheRemovalUnderWay() async throws {
        let world = World()
        let lifecycle = Db3Lifecycle(deps: world.deps())
        let door = LockedBox<Task<Void, Never>?>(nil)
        world.onUnbind = {
            door.value = Task {
                await lifecycle.beginDoorOpen(Self.id)
                world.step("door")
                lifecycle.endDoorOpen(Self.id)
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        _ = try await lifecycle.evictAllStored(force: true)
        await door.value?.value

        XCTAssertEqual(world.steps, ["unbind", "purge a", "forget", "evicted", "door"])
    }

    func testADb3ADocumentDoorIsOpeningIsKept() async throws {
        let world = World()
        let lifecycle = Db3Lifecycle(deps: world.deps())
        await lifecycle.beginDoorOpen(Self.id)
        let kept = try await lifecycle.evictAllStored(force: true)
        XCTAssertEqual(kept, [Self.id])
        XCTAssertEqual(world.steps, [])

        lifecycle.endDoorOpen(Self.id)
        let left = try await lifecycle.evictAllStored(force: true)
        XCTAssertEqual(left, [])
        XCTAssertEqual(world.steps, ["unbind", "purge a", "forget", "evicted"])
    }

    @available(*, deprecated)
    func testAPurgeForThePreviousUserLeavesTheNextUsersCopy() async throws {
        let world = Db3LocalOnlyWorld()
        let client = try await world.client(userId: "user-b", directory: world.directory())
        let info = try await Db3API(
            lifecycle: client._db3Lifecycle, transport: RecordingTransport(status: 500, json: "{}"), client: client
        ).create(title: "Draft")
        _ = try world.notes(client, info.id).save(id: "n1", values: ["slug": .string("a")])

        let others = await client.db3Purge(info.id, force: true, of: "user-a")

        XCTAssertFalse(others.purged)
        let stored = try await client.db3.stored()
        XCTAssertEqual(stored.map(\.id), [info.id])
        XCTAssertEqual(stored.first?.rows, 1)
        XCTAssertEqual(stored.first?.pendingWrites, 1)
        await world.tearDown()
    }
}

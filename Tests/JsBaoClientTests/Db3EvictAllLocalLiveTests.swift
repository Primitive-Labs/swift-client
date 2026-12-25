import XCTest
@testable import JsBaoClient

/// #7623 — `client.evictAllLocal()` over the db3 copies stored on this
/// device, against the dev server, as the JS client's:
///
/// - a synced copy this client is not subscribed to leaves the device, with
///   one `Db3EvictedEvent` (`explicit`), and its next subscribe loads it again
///   from the server;
/// - a copy it is subscribed to stays, its row, its rows and its subscription
///   intact, and it goes on receiving the room's writes;
/// - a copy a document door holds open stays too;
/// - with `onlySynced` a copy holding a write the room has not judged stays
///   with it, and the write is sent at the next subscribe; without it the copy
///   goes and the write is handed back.
@available(*, deprecated)
final class Db3EvictAllLocalLiveTests: XCTestCase {

    private var ctx: TestContext!
    private var live: RecordLogLiveApp!

    private static let note = PrimitiveSchema(
        name: "Note", fields: ["id": FieldDescriptor(type: .id), "title": FieldDescriptor(type: .string)]
    )

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        let app = try await ctx.createTestApp(name: "swift-evict-all-7623")
        live = try RecordLogLiveApp(ctx: ctx, app: app)
    }

    override func tearDown() async throws {
        await live?.destroy()
        await ctx?.cleanup()
    }

    private func evictions(_ client: JsBaoClient) -> (ThreadSafeBox<[Db3EvictedEvent]>, EventSubscription) {
        let seen = ThreadSafeBox<[Db3EvictedEvent]>([])
        return (seen, client.eventEmitter.subscribe(Db3EvictedEvent.self) { event in seen.mutate { $0.append(event) } })
    }

    func testAnIdleCopyGoesASubscribedOneStaysAndTheNextSubscribeLoadsAgain() async throws {
        let idle = try await live.db3Written(3, model: "Note")
        let held = try await live.db3Written(2, model: "Note")
        let x = try await live.client("x", models: [Self.note])
        try await live.residentOn(x, idle)
        let handle = try x.db3.subscribe(held)
        try await handle.ready()
        let handleEvicted = LockedBox(false)
        let watching = handle.observe { event in if case .evicted = event { handleEvicted.value = true } }
        defer { watching.cancel() }
        let before = try await x.db3.stored().map(\.id)
        XCTAssertEqual(before, [idle, held].sorted())
        let title = x.documentManager.getLocalMetadata(held)?.title
        let (evicted, heard) = evictions(x)
        defer { heard.cancel() }

        await x.evictAllLocal()

        XCTAssertEqual(evicted.value, [Db3EvictedEvent(id: idle, reason: .explicit)])
        let after = try await x.db3.stored().map(\.id)
        XCTAssertEqual(after, [held])
        let gone = try await x.db3.state(idle)
        XCTAssertFalse(gone.resident)
        XCTAssertEqual(gone.rows, 0)
        XCTAssertNil(x.documentManager.getLocalMetadata(idle), "its metadata row went with it")

        XCTAssertFalse(handleEvicted.value)
        XCTAssertTrue(handle.state.subscribed)
        XCTAssertTrue(x.documentManager.isOpen(held), "still open on the socket")
        XCTAssertNotNil(x.documentManager.getLocalMetadata(held), "its metadata row stayed")
        XCTAssertEqual(x.documentManager.getLocalMetadata(held)?.title, title)
        XCTAssertEqual(try x.db3.records(held).count("Note"), 2)
        // Still live: a write to it is judged by the room.
        try await x.codegen.save(Self.note, id: RecordLogLiveApp.ulid(), values: ["title": .string("after")], in: held, confirm: true)
        XCTAssertEqual(try x.db3.records(held).count("Note"), 3)
        handle.dispose()

        try await live.residentOn(x, idle)
        XCTAssertEqual(try x.db3.records(idle).count("Note"), 3, "loaded again from the server")
    }

    func testACopyADocumentDoorHoldsOpenStays() async throws {
        let id = try await live.db3Written(2, model: "Note")
        let x = try await live.client("x", models: [Self.note])
        try await live.open(x, id)
        let (evicted, heard) = evictions(x)
        defer { heard.cancel() }

        await x.evictAllLocal()

        XCTAssertEqual(evicted.value, [])
        XCTAssertTrue(x.documentManager.isOpen(id))
        let stored = try await x.db3.stored()
        XCTAssertEqual(stored.map(\.id), [id])
        XCTAssertEqual(stored.first?.rows, 2)
    }

    /// Two idle copies, the second holding one write made while offline.
    private func cleanAndDirty(_ x: JsBaoClient) async throws -> (clean: String, dirty: String) {
        let clean = try await live.db3Written(1, model: "Note")
        let dirty = try await live.db3Written(1, model: "Note")
        try await live.residentOn(x, clean)
        try await live.residentOn(x, dirty)
        x.setNetworkMode(.offline)
        try x.codegen.save(Self.note, id: RecordLogLiveApp.ulid(), values: ["title": .string("unsent")], in: dirty)
        let pending = try await x.db3.state(dirty).pendingWrites
        XCTAssertEqual(pending, 1)
        return (clean, dirty)
    }

    func testOnlySyncedKeepsACopyWithAnUnsentWriteWhichIsSentLater() async throws {
        let x = try await live.client("x", models: [Self.note])
        let (clean, dirty) = try await cleanAndDirty(x)
        let (evicted, heard) = evictions(x)
        defer { heard.cancel() }

        await x.evictAllLocal(options: EvictAllLocalOptions(onlySynced: true))

        XCTAssertEqual(evicted.value, [Db3EvictedEvent(id: clean, reason: .explicit)])
        let stored = try await x.db3.stored()
        XCTAssertEqual(stored.map(\.id), [dirty])
        XCTAssertEqual(stored.first?.pendingWrites, 1)
        XCTAssertEqual(stored.first?.rows, 2)

        x.setNetworkMode(.auto)
        let handle = try x.db3.subscribe(dirty)
        try await handle.ready()
        try await eventually(timeout: 15, description: "the kept write to reach the room") {
            try await self.live.roomRows(dirty, "Note").count == 2
        }
        handle.dispose()
    }

    func testTheDefaultFormDropsAnUnsentWriteAndHandsItBack() async throws {
        let x = try await live.client("x", models: [Self.note])
        let (clean, dirty) = try await cleanAndDirty(x)
        let (evicted, heard) = evictions(x)
        defer { heard.cancel() }
        let refused = ThreadSafeBox<[Db3WriteRefusedEvent]>([])
        let refusals = x.eventEmitter.subscribe(Db3WriteRefusedEvent.self) { event in refused.mutate { $0.append(event) } }
        defer { refusals.cancel() }

        await x.evictAllLocal(options: EvictAllLocalOptions())

        XCTAssertEqual(Set(evicted.value.map(\.id)), [clean, dirty])
        XCTAssertEqual(refused.value.map(\.error.code), [.documentStorePurged])
        let stored = try await x.db3.stored()
        XCTAssertEqual(stored, [])
    }
}

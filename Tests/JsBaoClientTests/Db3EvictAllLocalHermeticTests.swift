import XCTest
@testable import JsBaoClient

/// #7623 — `client.evictAllLocal(options:)` with no server.
///
/// - `onlySynced` keeps a db3 still being created, its row, its records and
///   its pending create; the default form removes it and the create is never sent.
/// - `onlySynced` keeps a format-1 document with local changes, and removes
///   one with none.
/// - A db3 that lives only on this device stays in both forms, and is still
///   there after a restart.
/// - The deprecated `evictAllLocal(force:)` is the default form, whatever `force` is.
@available(*, deprecated)
final class Db3EvictAllLocalHermeticTests: XCTestCase {

    private let world = Db3LocalOnlyWorld()

    override func tearDown() async throws {
        await world.tearDown()
        try await super.tearDown()
    }

    /// A db3 created with networking stopped: a pending create holding one record.
    private func pendingCreate(_ client: JsBaoClient) async throws -> String {
        let info = try await Db3API(
            lifecycle: client._db3Lifecycle, transport: RecordingTransport(status: 500, json: "{}"), client: client
        ).create(title: "Draft")
        _ = try world.notes(client, info.id).save(id: "n1", values: ["slug": .string("a")])
        let state = try await client.db3.state(info.id)
        XCTAssertTrue(state.pendingCreate)
        return info.id
    }

    private func evictions(_ client: JsBaoClient) -> (LockedBox<[Db3EvictedEvent]>, EventSubscription) {
        let seen = LockedBox<[Db3EvictedEvent]>([])
        return (seen, client.eventEmitter.subscribe(Db3EvictedEvent.self) { event in seen.withValue { $0.append(event) } })
    }

    func testOnlySyncedKeepsAPendingCreateAndTheDefaultFormRemovesIt() async throws {
        let client = try await world.client(directory: world.directory())
        let id = try await pendingCreate(client)
        let (evicted, heard) = evictions(client)
        defer { heard.cancel() }

        await client.evictAllLocal(options: EvictAllLocalOptions(onlySynced: true))

        XCTAssertEqual(evicted.value, [])
        let kept = try await client.db3.stored()
        XCTAssertEqual(kept.map(\.id), [id])
        XCTAssertEqual(kept.first?.rows, 1)
        XCTAssertEqual(kept.first?.title, "Draft")
        XCTAssertTrue(client.documentManager.isPendingCreate(id), "its create is still to be sent")

        await client.evictAllLocal()

        XCTAssertEqual(evicted.value, [Db3EvictedEvent(id: id, reason: .explicit)])
        let left = try await client.db3.stored()
        XCTAssertEqual(left, [])
        XCTAssertFalse(client.documentManager.isPendingCreate(id), "its create is never sent")
        XCTAssertNil(client.documentManager.getLocalMetadata(id))
    }

    func testOnlySyncedKeepsAFormatOneDocumentWithLocalChanges() async throws {
        let client = try await world.client(directory: world.directory())
        await client.documentManager.handleServerDocuments([
            ["documentId": "clean", "title": "clean"], ["documentId": "dirty", "title": "dirty"],
        ])
        client.documentManager.markUnsyncedLocalChanges("dirty", true)

        await client.evictAllLocal(options: EvictAllLocalOptions(onlySynced: true))
        XCTAssertEqual(Set(client.documentManager.getMetadataIndex().keys), ["dirty"])

        await client.evictAllLocal()
        XCTAssertEqual(Set(client.documentManager.getMetadataIndex().keys), [])
    }

    func testALocalOnlyDb3SurvivesBothFormsAndARestart() async throws {
        let directory = world.directory()
        let client = try await world.client(directory: directory)
        let info = try await world.createLocalOnly(client, transport: RecordingTransport(status: 500, json: "{}"))
        _ = try world.notes(client, info.id).save(id: "n1", values: ["slug": .string("a")])
        _ = try await pendingCreate(client)

        await client.evictAllLocal(options: EvictAllLocalOptions(onlySynced: true))
        await client.evictAllLocal()
        await world.destroy(client)

        let again = try await world.client(directory: directory)
        let stored = try await again.db3.stored()
        XCTAssertEqual(stored.map(\.id), [info.id])
        XCTAssertEqual(stored.first?.localOnly, true)
        XCTAssertEqual(stored.first?.title, "Mine")
        XCTAssertEqual(stored.first?.rows, 1)
    }

    func testTheDeprecatedForceFormIsTheDefaultFormWhateverForceIs() async throws {
        for force in [false, true] {
            let client = try await world.client(directory: world.directory())
            let mine = try await world.createLocalOnly(client, transport: RecordingTransport(status: 500, json: "{}"))
            let id = try await pendingCreate(client)
            let (evicted, heard) = evictions(client)
            defer { heard.cancel() }

            await client.evictAllLocal(force: force)

            XCTAssertEqual(evicted.value, [Db3EvictedEvent(id: id, reason: .explicit)], "force: \(force)")
            let left = try await client.db3.stored()
            XCTAssertEqual(left.map(\.id), [mine.id], "force: \(force)")
            XCTAssertFalse(client.documentManager.isPendingCreate(id), "force: \(force)")
        }
    }

    func testTheDefaultOptionsKeepNothingForBeingUnsynced() {
        XCTAssertFalse(EvictAllLocalOptions().onlySynced)
    }
}

import XCTest
@testable import JsBaoClient

/// A closed offline store stays closed (#6688).
///
/// `closeStorage` is the last thing `JsBaoClient.destroy()` does to storage.
/// Work still in flight when it runs (a db3 commit's failure record, a JWT
/// write) used to call `initialize` on the closed provider and open the
/// SQLite file again, so the next client on the same file met a second
/// connection and `database is locked`. Once closed, nothing the store is
/// asked to do opens the file again.
///
/// Hermetic: SQLite files in a temporary directory, with no server.
final class OfflineStoreClosedHermeticTests: XCTestCase {

    private var directories: [String] = []

    override func tearDown() async throws {
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        try await super.tearDown()
    }

    private func path() throws -> String {
        let directory = NSTemporaryDirectory() + "/offline-store-closed-6688-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        return directory + "/store.sqlite"
    }

    private static func entry(_ id: String) -> LocalMetadataEntry {
        LocalMetadataEntry(documentId: id, title: "Late")
    }

    func testNothingAskedOfAClosedStoreOpensItsFileAgain() async throws {
        let provider = SQLiteStorageProvider(path: try path())
        let store = OfflineStore()
        await store.setStorageProvider(provider)
        await store.setAuthStorageProvider(provider)
        try await store.putMetadata(appId: "app-1", userId: "u-a", record: Self.entry("doc-1"))
        XCTAssertTrue(provider.isReady())

        await store.closeStorage()
        XCTAssertFalse(provider.isReady())

        try? await store.putMetadata(appId: "app-1", userId: "u-a", record: Self.entry("doc-2"))
        XCTAssertFalse(provider.isReady(), "a late metadata write")
        _ = try? await store.loadAllMetadata(appId: "app-1", userId: "u-a")
        XCTAssertFalse(provider.isReady(), "a late metadata read")
        try? await store.ensureMetadataDb(appId: "app-1", userId: "u-b")
        XCTAssertFalse(provider.isReady(), "a bind for another user")
        try? await store.persistJwt(
            appId: "app-1", namespace: "default",
            record: PersistedJwtRecord(key: "session", token: "t", expiresAt: nil, storedAt: nil, userId: "u-a", version: nil)
        )
        XCTAssertFalse(provider.isReady(), "a late JWT write")
        _ = try? await store.loadSignedOutRecord(appId: "app-1", namespace: "default")
        XCTAssertFalse(provider.isReady(), "a late signed-out record read")
        await store.persistClientVersions(appId: "app-1", record: ClientVersionPolicyRecord(clients: [:]))
        XCTAssertFalse(provider.isReady(), "a late version policy write")
    }

    func testAProviderBoundAfterTheCloseIsNotTaken() async throws {
        let store = OfflineStore()
        await store.setStorageProvider(SQLiteStorageProvider(path: try path()))
        await store.closeStorage()

        let late = SQLiteStorageProvider(path: try path())
        await store.setStorageProvider(late)
        await store.setAuthStorageProvider(late)
        try? await store.putMetadata(appId: "app-1", userId: "u-a", record: Self.entry("doc-1"))
        XCTAssertFalse(late.isReady(), "a provider bound after the close is never opened")
        let bound = await store.getStorageProvider()
        XCTAssertNil(bound)
    }

    func testADestroyedClientsLateWriteLeavesItsStoreClosedForTheNextLaunch() async throws {
        let path = try path()
        func launch() async -> JsBaoClient {
            let client = JsBaoClient(options: JsBaoClientOptions(
                apiUrl: "http://127.0.0.1:1",
                wsUrl: "ws://127.0.0.1:1",
                appId: "offline-store-closed-6688",
                token: makeTestJwt(userId: "user-a"),
                logLevel: .none,
                storageConfig: .sqlite(directory: path),
                autoNetwork: false
            ))
            _ = await client.waitForStorageReady()
            return client
        }
        let first = await launch()
        let bound = await first.offlineStore.getStorageProvider()
        let provider = try XCTUnwrap(bound)
        await first.destroy()
        XCTAssertFalse(provider.isReady())

        // What a commit still in flight at the destroy writes when it fails.
        try? await first.offlineStore.putMetadata(
            appId: "offline-store-closed-6688", userId: "user-a", record: Self.entry("doc-1")
        )
        XCTAssertFalse(provider.isReady(), "the destroyed client did not open its file again")

        let second = await launch()
        try await second.offlineStore.putMetadata(
            appId: "offline-store-closed-6688", userId: "user-a", record: Self.entry("doc-2")
        )
        let rows = try await second.offlineStore.loadAllMetadata(appId: "offline-store-closed-6688", userId: "user-a")
        XCTAssertEqual(rows.map(\.documentId), ["doc-2"], "the late write reached nothing")
        await second.destroy()
    }
}

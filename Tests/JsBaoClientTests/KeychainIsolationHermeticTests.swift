import Security
import XCTest
@testable import JsBaoClient

/// A client the tests build with no keychain of its own keeps its offline
/// grant in the test process's throwaway keychain, so no test reads or writes
/// the login keychain (#7323). An item an earlier build of the test binary
/// left there (`com.primitive.test-app.offline`) is not on the next build's
/// access list, and touching it raised a modal password prompt that hung an
/// unattended worker's run.
final class KeychainIsolationHermeticTests: XCTestCase {
    private var stores: [ThrowawayGrantKeychain] = []

    override func tearDown() {
        for store in stores { try? store.delete(key: "grant") }
        stores.removeAll()
        super.tearDown()
    }

    private func makeController(appId: String) -> AuthController {
        AuthController(
            appId: appId,
            apiUrl: "http://127.0.0.1:9",
            logger: Logger(level: .error),
            offlineStore: OfflineStore(),
            emitter: EventEmitter(),
            refreshProxy: nil,
            persistConfig: AuthConfig(persistJwtInStorage: false, storageKeyPrefix: "kc-7323"),
            autoUnlockOfflineOnInit: false
        )
    }

    /// A grant already in the throwaway keychain under the service the
    /// controller for `appId` uses.
    private func seededStore(appId: String) throws -> ThrowawayGrantKeychain {
        let store = ThrowawayGrantKeychain(service: "com.primitive.\(appId).offline")
        stores.append(store)
        try store.save(key: "grant", data: Data(#"{"userId":"u-7323"}"#.utf8), requireBiometric: false)
        return store
    }

    private func uniqueAppId() -> String { "kc-7323-\(UUID().uuidString.prefix(8).lowercased())" }

    func testAControllerBuiltWithNoKeychainReadsItsGrantFromTheThrowawayKeychain() throws {
        let appId = uniqueAppId()
        _ = try seededStore(appId: appId)
        XCTAssertTrue(makeController(appId: appId).isOfflineGrantAvailable(), "the grant is read from the throwaway keychain")
    }

    func testRevokingAGrantRemovesItFromTheThrowawayKeychain() async throws {
        let appId = uniqueAppId()
        let store = try seededStore(appId: appId)
        try await makeController(appId: appId).revokeOfflineGrant()
        XCTAssertFalse(store.exists(key: "grant"), "revoking deletes the throwaway keychain's item")
    }

    func testTheThrowawayKeychainIsATemporaryFileOffTheUserSearchList() {
        let path = ThrowawayKeychain.shared.path
        XCTAssertTrue(path.hasPrefix(NSTemporaryDirectory()), path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path), path)
        XCTAssertFalse(ThrowawayKeychain.userSearchListPaths().contains(path), "the user's search list is not changed")
    }

    func testAGrantsLifeInATestLeavesTheLoginKeychainItemListUnchanged() async throws {
        let before = ThrowawayKeychain.loginKeychainServices(prefix: "com.primitive.")
        let appId = uniqueAppId()
        let store = try seededStore(appId: appId)
        let controller = makeController(appId: appId)
        XCTAssertTrue(controller.isOfflineGrantAvailable(), "the grant is read from the throwaway keychain")
        try await controller.revokeOfflineGrant()
        XCTAssertFalse(store.exists(key: "grant"), "revoking deletes the throwaway keychain's item")
        let after = ThrowawayKeychain.loginKeychainServices(prefix: "com.primitive.")
        // nil when the login keychain is locked: there is nothing to compare,
        // and a locked keychain could not have been written either.
        XCTAssertEqual(after, before, "the login keychain's com.primitive. items are what they were")
        XCTAssertFalse(after?.contains("com.primitive.\(appId).offline") ?? false)
    }
}

import Foundation
import Security
@testable import JsBaoClient

/// The test process's own keychain: a file under the temporary directory,
/// created unlocked on first use and deleted when the process exits (#7323).
///
/// A grant a test client stores goes here, never to the login keychain. An
/// item left in the login keychain by one build of the test binary is not on
/// the next build's access list, so reading or deleting it raised a modal
/// "wants to use your confidential information" prompt that no one on an
/// unattended worker could answer. Searches name only this keychain, so the
/// login keychain is never read, and the user's search list is never changed,
/// so nothing outside this process sees it.
///
/// The process also turns keychain user interaction off: anything that would
/// have prompted fails instead.
final class ThrowawayKeychain: @unchecked Sendable {
    static let shared = ThrowawayKeychain()

    let path: String
    let keychain: SecKeychain
    private let password: String

    private init() {
        _ = fileKeychains.setUserInteractionAllowed(false)
        let path = NSTemporaryDirectory() + "jsbao-tests-\(getpid())-\(UUID().uuidString.prefix(8)).keychain-db"
        let password = UUID().uuidString
        let (status, created) = fileKeychains.create(path: path, password: password)
        guard status == errSecSuccess, let created else {
            fatalError("could not create the throwaway keychain at \(path): OSStatus \(status)")
        }
        self.path = path
        self.password = password
        self.keychain = created
        atexit { ThrowawayKeychain.shared.delete() }
    }

    /// Unlock it again before an operation: a keychain locks itself after
    /// a while, and a locked one would answer every read with an error.
    func unlocked() -> SecKeychain {
        _ = fileKeychains.unlock(keychain, password: password)
        return keychain
    }

    private func delete() {
        _ = fileKeychains.delete(keychain)
        try? FileManager.default.removeItem(atPath: path)
    }

    /// The user's keychain search list, as paths: the throwaway keychain is
    /// never on it.
    static func userSearchListPaths() -> [String] {
        fileKeychains.userSearchList().compactMap(fileKeychains.path)
    }

    /// The services of the login keychain's generic-password items that
    /// start with `prefix`, read as attributes only (no secret, no prompt);
    /// nil when the login keychain is locked or absent.
    static func loginKeychainServices(prefix: String) -> [String]? {
        _ = shared
        let loginPath = NSHomeDirectory() + "/Library/Keychains/login.keychain-db"
        guard FileManager.default.fileExists(atPath: loginPath),
              let login = fileKeychains.open(path: loginPath),
              fileKeychains.isUnlocked(login) else { return nil }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecMatchSearchList as String: [login],
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
        ]
        var result: AnyObject?
        let found = SecItemCopyMatching(query as CFDictionary, &result)
        if found == errSecItemNotFound { return [] }
        guard found == errSecSuccess, let items = result as? [[String: Any]] else { return nil }
        return items.compactMap { $0[kSecAttrService as String] as? String }.filter { $0.hasPrefix(prefix) }.sorted()
    }
}

/// The macOS file-keychain calls the throwaway keychain needs.
///
/// A keychain file of the test process's own can only be made with the
/// `SecKeychain*` file APIs, which macOS deprecates with no replacement (the
/// data-protection keychain cannot be confined to a file). The published Swift
/// trees build warning-free, so the calls are made through this protocol: its
/// requirements are not deprecated, and only `MacFileKeychains`'s witnesses,
/// which make the calls, are.
protocol FileKeychainCalls: Sendable {
    func setUserInteractionAllowed(_ allowed: Bool) -> OSStatus
    func create(path: String, password: String) -> (OSStatus, SecKeychain?)
    func unlock(_ keychain: SecKeychain, password: String) -> OSStatus
    func delete(_ keychain: SecKeychain) -> OSStatus
    func open(path: String) -> SecKeychain?
    func isUnlocked(_ keychain: SecKeychain) -> Bool
    func userSearchList() -> [SecKeychain]
    func path(_ keychain: SecKeychain) -> String?
}

struct MacFileKeychains: FileKeychainCalls {
    @available(*, deprecated, message: "macOS file keychains have no replacement")
    func setUserInteractionAllowed(_ allowed: Bool) -> OSStatus {
        SecKeychainSetUserInteractionAllowed(allowed)
    }

    @available(*, deprecated, message: "macOS file keychains have no replacement")
    func create(path: String, password: String) -> (OSStatus, SecKeychain?) {
        var created: SecKeychain?
        let status = password.withCString { SecKeychainCreate(path, UInt32(strlen($0)), $0, false, nil, &created) }
        return (status, created)
    }

    @available(*, deprecated, message: "macOS file keychains have no replacement")
    func unlock(_ keychain: SecKeychain, password: String) -> OSStatus {
        password.withCString { SecKeychainUnlock(keychain, UInt32(strlen($0)), $0, true) }
    }

    @available(*, deprecated, message: "macOS file keychains have no replacement")
    func delete(_ keychain: SecKeychain) -> OSStatus {
        SecKeychainDelete(keychain)
    }

    @available(*, deprecated, message: "macOS file keychains have no replacement")
    func open(path: String) -> SecKeychain? {
        var opened: SecKeychain?
        guard SecKeychainOpen(path, &opened) == errSecSuccess else { return nil }
        return opened
    }

    @available(*, deprecated, message: "macOS file keychains have no replacement")
    func isUnlocked(_ keychain: SecKeychain) -> Bool {
        var status: SecKeychainStatus = 0
        return SecKeychainGetStatus(keychain, &status) == errSecSuccess && status & UInt32(kSecUnlockStateStatus) != 0
    }

    @available(*, deprecated, message: "macOS file keychains have no replacement")
    func userSearchList() -> [SecKeychain] {
        var list: CFArray?
        guard SecKeychainCopySearchList(&list) == errSecSuccess, let keychains = list as? [SecKeychain] else { return [] }
        return keychains
    }

    @available(*, deprecated, message: "macOS file keychains have no replacement")
    func path(_ keychain: SecKeychain) -> String? {
        var length: UInt32 = 1024
        var buffer = [UInt8](repeating: 0, count: 1024)
        guard SecKeychainGetPath(keychain, &length, &buffer) == errSecSuccess else { return nil }
        return String(decoding: buffer.prefix(Int(length)), as: UTF8.self)
    }
}

private let fileKeychains: any FileKeychainCalls = MacFileKeychains()

/// An offline-grant store kept in the process's throwaway keychain.
final class ThrowawayGrantKeychain: OfflineGrantKeychain, @unchecked Sendable {
    let service: String
    private let owner: ThrowawayKeychain

    init(service: String, keychain: ThrowawayKeychain = .shared) {
        self.service = service
        self.owner = keychain
    }

    private var keychain: SecKeychain { owner.unlocked() }

    private func query(_ key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecMatchSearchList as String: [keychain],
        ]
    }

    /// A file keychain asks for no biometric; a grant that prefers one is
    /// stored as on a device that has it.
    var biometricsUsable: Bool { true }

    func save(key: String, data: Data, requireBiometric: Bool, owner user: String?) throws {
        try? delete(key: key)
        var item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecValueData as String: data,
            kSecUseKeychain as String: keychain,
        ]
        if let user { item[kSecAttrGeneric as String] = Data(user.utf8) }
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.saveFailed(status) }
    }

    func load(key: String) throws -> Data? { try read(key, returning: kSecReturnData) as? Data }

    /// The process's keychain never prompts.
    func loadWithoutPrompt(key: String) throws -> Data? { try load(key: key) }

    func owner(key: String) throws -> String? {
        let attributes = try read(key, returning: kSecReturnAttributes) as? [String: Any]
        return (attributes?[kSecAttrGeneric as String] as? Data).flatMap { String(data: $0, encoding: .utf8) }
    }

    private func read(_ key: String, returning: CFString) throws -> AnyObject? {
        var lookup = query(key)
        lookup[returning as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        switch status {
        case errSecSuccess: return result
        case errSecItemNotFound: return nil
        default: throw KeychainError.loadFailed(status)
        }
    }

    func delete(key: String) throws {
        let status = SecItemDelete(query(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.deleteFailed(status) }
    }

    func exists(key: String) -> Bool {
        SecItemCopyMatching(query(key) as CFDictionary, nil) == errSecSuccess
    }
}

/// What the library asks, in a debug build, for the store a client built with
/// no keychain of its own uses (`KeychainHelper.defaultStore(service:)`): its
/// Objective-C name is the one the library looks up.
@objc(JsBaoClientTestKeychainSource)
final class TestKeychainSource: NSObject {
    @objc func offlineGrantKeychain(service: String) -> AnyObject {
        ThrowawayGrantKeychain(service: service)
    }
}

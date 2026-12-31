import Foundation
import LocalAuthentication
import Security

/// Where the auth controller keeps the offline grant. `KeychainHelper` in
/// the app; tests hand in another store.
protocol OfflineGrantKeychain: Sendable {
    /// `owner`, the user the item is for, is kept beside its data, in the
    /// same item: `owner(key:)` reads it with no prompt (#7833).
    func save(key: String, data: Data, requireBiometric: Bool, owner: String?) throws
    func load(key: String) throws -> Data?
    /// `load`, throwing where it would have prompted.
    func loadWithoutPrompt(key: String) throws -> Data?
    /// The user the stored item was saved for; `nil` when there is no item or
    /// it was saved without one, as earlier builds did.
    func owner(key: String) throws -> String?
    func delete(key: String) throws
    func exists(key: String) -> Bool
    /// Whether a grant saved with `requireBiometric` could be opened on this
    /// device. Shows no prompt.
    var biometricsUsable: Bool { get }
}

extension OfflineGrantKeychain {
    func save(key: String, data: Data, requireBiometric: Bool) throws {
        try save(key: key, data: data, requireBiometric: requireBiometric, owner: nil)
    }
}

/// Thin wrapper around the iOS/macOS Keychain for storing offline access grants.
final class KeychainHelper: OfflineGrantKeychain, @unchecked Sendable {
    private let service: String

    init(service: String) {
        self.service = service
    }

    /// The query that names the item stored under `key`.
    private func item(_ key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
    }

    /// Save data to the Keychain.
    ///
    /// - Parameters:
    ///   - key: The account/key name.
    ///   - data: The data to store.
    ///   - requireBiometric: If true, reading the item will require Face ID / Touch ID.
    ///   - owner: The user the item is for, readable without it.
    func save(key: String, data: Data, requireBiometric: Bool = false, owner: String?) throws {
        // Delete any existing item first
        try? delete(key: key)

        var query = item(key)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        if let owner { query[kSecAttrGeneric as String] = Data(owner.utf8) }

        if requireBiometric {
            var error: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(
                nil,
                kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                .biometryCurrentSet,
                &error
            ) else {
                throw KeychainError.accessControlCreationFailed(error?.takeRetainedValue())
            }
            query[kSecAttrAccessControl as String] = access
            query.removeValue(forKey: kSecAttrAccessible as String)
        }

        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainError.saveFailed(status)
        }
    }

    /// False with no biometric hardware, none enrolled, or the app refused the
    /// use of it. A lockout after failed attempts ends with the passcode, so
    /// biometrics still count as usable.
    var biometricsUsable: Bool {
        var error: NSError?
        if LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) { return true }
        return error?.domain == LAError.errorDomain && error?.code == LAError.Code.biometryLockout.rawValue
    }

    /// Load data from the Keychain. If the item requires biometric authentication,
    /// the system will prompt the user automatically.
    func load(key: String) throws -> Data? {
        try read(key: key, returning: kSecReturnData, prompting: true) as? Data
    }

    func loadWithoutPrompt(key: String) throws -> Data? {
        try read(key: key, returning: kSecReturnData, prompting: false) as? Data
    }

    func owner(key: String) throws -> String? {
        let attributes = try read(key: key, returning: kSecReturnAttributes, prompting: false) as? [String: Any]
        return (attributes?[kSecAttrGeneric as String] as? Data).flatMap { String(data: $0, encoding: .utf8) }
    }

    private func read(key: String, returning: CFString, prompting: Bool) throws -> AnyObject? {
        var query = item(key)
        query[returning as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        if !prompting {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
        }

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        switch status {
        case errSecSuccess:
            return result
        case errSecItemNotFound:
            return nil
        case errSecUserCanceled, errSecAuthFailed:
            throw KeychainError.biometricCancelled
        default:
            throw KeychainError.loadFailed(status)
        }
    }

    /// Delete an item from the Keychain.
    func delete(key: String) throws {
        let status = SecItemDelete(item(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.deleteFailed(status)
        }
    }

    /// Check if an item exists in the Keychain (without reading it).
    func exists(key: String) -> Bool {
        var query = item(key)
        query[kSecReturnData as String] = false

        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecSuccess
    }
}

extension KeychainHelper {
    /// The store a client built with no keychain of its own keeps its offline
    /// grant in: the Keychain, under `service`.
    ///
    /// In a debug build that has this package's own test bundle loaded, the
    /// test bundle's store instead (a keychain of the test process's own):
    /// tests never read or write the user's keychains.
    static func defaultStore(service: String) -> any OfflineGrantKeychain {
        #if DEBUG
        if let store = testBundleStore(service: service) { return store }
        #endif
        return KeychainHelper(service: service)
    }

    #if DEBUG
    /// The Objective-C name of the class the test bundle declares to supply
    /// that store, with an instance method `offlineGrantKeychainWithService:`.
    static let testStoreSourceClassName = "JsBaoClientTestKeychainSource"

    private static func testBundleStore(service: String) -> (any OfflineGrantKeychain)? {
        guard let source = NSClassFromString(testStoreSourceClassName) as? NSObject.Type else { return nil }
        let selector = NSSelectorFromString("offlineGrantKeychainWithService:")
        let instance = source.init()
        guard instance.responds(to: selector),
              let made = instance.perform(selector, with: service)?.takeUnretainedValue() else { return nil }
        return made as? any OfflineGrantKeychain
    }
    #endif
}

// MARK: - Errors

enum KeychainError: Error {
    case accessControlCreationFailed(CFError?)
    case saveFailed(OSStatus)
    case loadFailed(OSStatus)
    case deleteFailed(OSStatus)
    case biometricCancelled
}

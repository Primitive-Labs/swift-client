import Foundation
import LocalAuthentication
import Security

/// Where the auth controller keeps the offline grant. `KeychainHelper` in
/// the app; tests hand in another store.
protocol OfflineGrantKeychain: Sendable {
    func save(key: String, data: Data, requireBiometric: Bool) throws
    func load(key: String) throws -> Data?
    func delete(key: String) throws
    func exists(key: String) -> Bool
    /// Whether a grant saved with `requireBiometric` could be opened on this
    /// device. Shows no prompt.
    var biometricsUsable: Bool { get }
}

/// Thin wrapper around the iOS/macOS Keychain for storing offline access grants.
final class KeychainHelper: OfflineGrantKeychain, @unchecked Sendable {
    private let service: String

    init(service: String) {
        self.service = service
    }

    /// Save data to the Keychain.
    ///
    /// - Parameters:
    ///   - key: The account/key name.
    ///   - data: The data to store.
    ///   - requireBiometric: If true, reading the item will require Face ID / Touch ID.
    func save(key: String, data: Data, requireBiometric: Bool = false) throws {
        // Delete any existing item first
        try? delete(key: key)

        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]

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
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        switch status {
        case errSecSuccess:
            return result as? Data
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
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]

        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.deleteFailed(status)
        }
    }

    /// Check if an item exists in the Keychain (without reading it).
    func exists(key: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: false,
        ]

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

import CommonCrypto
import CryptoKit
import Foundation

/// The cipher behind a PIN-protected offline grant, in the format the JS
/// client reads (`deriveKeyFromPin` and `aesGcmDecryptRaw` in
/// `src/client/utils/crypto.ts`): PBKDF2-HMAC-SHA-256 over the PIN's UTF-8
/// bytes gives a 32-byte key; AES-GCM with a 12-byte random IV seals with the
/// 16-byte tag after the ciphertext; every binary value is base64url without
/// padding.
enum OfflinePinCipher {
    /// The PBKDF2 rounds a new grant is sealed with (the JS default).
    static let defaultIterations = 150_000
    /// The most rounds a stored grant may name: a corrupt or hostile record
    /// cannot make an unlock derive for minutes.
    static let maxIterations = 10_000_000
    /// Bytes of random salt a new grant is sealed with.
    static let saltLength = 16
    /// Bytes of a derived key and of a data key.
    static let keyLength = 32

    /// PBKDF2-HMAC-SHA-256 of `pin`'s UTF-8 bytes, 32 bytes out. `nil` for an
    /// empty PIN or iterations outside `1...maxIterations`.
    static func deriveKey(pin: String, salt: Data, iterations: Int) -> Data? {
        guard !pin.isEmpty, (1...maxIterations).contains(iterations) else { return nil }
        let password = Array(pin.utf8)
        let saltBytes = Array(salt)
        var derived = [UInt8](repeating: 0, count: keyLength)
        let status = password.withUnsafeBufferPointer { passwordBuffer in
            passwordBuffer.baseAddress!.withMemoryRebound(to: Int8.self, capacity: password.count) { passwordPointer in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    passwordPointer, password.count,
                    saltBytes, saltBytes.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    UInt32(iterations),
                    &derived, derived.count
                )
            }
        }
        guard status == kCCSuccess else { return nil }
        return Data(derived)
    }

    /// Base64url without padding, as `toBase64Url` writes it.
    static func encodeBase64Url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Base64url with or without padding; `nil` when it does not decode.
    static func decodeBase64Url(_ string: String) -> Data? {
        var b64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = b64.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 { b64 += String(repeating: "=", count: 4 - remainder) }
        return Data(base64Encoded: b64)
    }
}

extension OfflinePinCipher {
    /// What a PIN seals: the key-derivation parameters, the data key wrapped
    /// by the PIN's key, and the plaintext sealed by the data key.
    struct Sealed: Equatable, Sendable {
        var saltB64: String
        var iterations: Int
        var wrappedDekIvB64: String
        var wrappedDekCtB64: String
        var ivB64: String
        var ciphertextB64: String
    }

    /// Seal `plaintext` with AES-GCM under a 32-byte `key`, with a fresh
    /// 12-byte IV. `nil` for a key of another length.
    static func seal(key: Data, plaintext: Data) -> (ivB64: String, ctB64: String)? {
        guard key.count == keyLength,
              let box = try? AES.GCM.seal(plaintext, using: SymmetricKey(data: key), nonce: AES.GCM.Nonce())
        else { return nil }
        return (encodeBase64Url(Data(box.nonce)), encodeBase64Url(box.ciphertext + box.tag))
    }

    /// Open what `seal` wrote. `nil` for a wrong key, a tampered ciphertext,
    /// or input that does not decode.
    static func open(key: Data, ivB64: String, ctB64: String) -> Data? {
        guard key.count == keyLength,
              let iv = decodeBase64Url(ivB64), iv.count == 12,
              let combined = decodeBase64Url(ctB64), combined.count >= 16,
              let nonce = try? AES.GCM.Nonce(data: iv),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: combined.dropLast(16), tag: combined.suffix(16))
        else { return nil }
        return try? AES.GCM.open(box, using: SymmetricKey(data: key))
    }

    /// Seal `plaintext` under `pin`: a fresh salt and data key; the PIN's key
    /// wraps the data key, which seals the plaintext. `nil` for an empty PIN.
    static func sealWithPin(_ plaintext: Data, pin: String, iterations: Int = defaultIterations) -> Sealed? {
        let salt = randomBytes(saltLength)
        let dek = randomBytes(keyLength)
        guard let pinKey = deriveKey(pin: pin, salt: salt, iterations: iterations),
              let wrapped = seal(key: pinKey, plaintext: dek),
              let sealed = seal(key: dek, plaintext: plaintext)
        else { return nil }
        return Sealed(
            saltB64: encodeBase64Url(salt), iterations: iterations,
            wrappedDekIvB64: wrapped.ivB64, wrappedDekCtB64: wrapped.ctB64,
            ivB64: sealed.ivB64, ciphertextB64: sealed.ctB64
        )
    }

    /// Open what `sealWithPin` (or the JS client's `sealPinGrant`) sealed.
    /// `nil` for a wrong or empty PIN and for any part that does not decode
    /// or open.
    static func openWithPin(_ sealed: Sealed, pin: String) -> Data? {
        guard let salt = decodeBase64Url(sealed.saltB64),
              let pinKey = deriveKey(pin: pin, salt: salt, iterations: sealed.iterations),
              let dek = open(key: pinKey, ivB64: sealed.wrappedDekIvB64, ctB64: sealed.wrappedDekCtB64),
              dek.count == keyLength
        else { return nil }
        return open(key: dek, ivB64: sealed.ivB64, ctB64: sealed.ciphertextB64)
    }

    static func randomBytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
}

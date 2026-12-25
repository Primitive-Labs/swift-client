import XCTest
@testable import JsBaoClient

/// The cipher behind a PIN-wrapped offline grant (#7211): PBKDF2-HMAC-SHA-256
/// over the UTF-8 PIN, and AES-GCM with a 12-byte IV and the tag after the
/// ciphertext, every binary value base64url. The vectors are the file the JS
/// suite reads too (`Fixtures/OfflinePinGrant/vectors.json`), so both clients
/// are held to one format.
final class OfflinePinCipherHermeticTests: XCTestCase {
    struct Vectors: Decodable {
        struct Pbkdf2: Decodable {
            let name: String
            let pin: String
            let saltB64: String
            let iterations: Int
            let keyB64: String
        }
        struct Written: Decodable {
            struct WrappedDek: Decodable {
                let ivB64: String
                let ctB64: String
            }
            let pin: String
            let plaintext: String
            let saltB64: String
            let iterations: Int
            let wrappedDek: WrappedDek
            let ivB64: String
            let ciphertextB64: String

            var sealed: OfflinePinCipher.Sealed {
                OfflinePinCipher.Sealed(
                    saltB64: saltB64, iterations: iterations,
                    wrappedDekIvB64: wrappedDek.ivB64, wrappedDekCtB64: wrappedDek.ctB64,
                    ivB64: ivB64, ciphertextB64: ciphertextB64
                )
            }
        }
        let pbkdf2: [Pbkdf2]
        let jsWritten: Written
        let swiftWritten: Written
    }

    /// The vector file, read by a path inside this test target.
    static func vectorFileURL() -> URL {
        var url = URL(fileURLWithPath: #filePath)
        url.deleteLastPathComponent()
        return url.appendingPathComponent("Fixtures/OfflinePinGrant/vectors.json")
    }

    private func vectors() throws -> Vectors {
        try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: Self.vectorFileURL()))
    }

    private func bytes(_ b64: String, file: StaticString = #filePath, line: UInt = #line) throws -> Data {
        try XCTUnwrap(OfflinePinCipher.decodeBase64Url(b64), "base64url \(b64)", file: file, line: line)
    }

    // MARK: - Behavior 1

    func testDeriveKeyMatchesThePublishedAndRecordedPbkdf2Vectors() throws {
        let all = try vectors().pbkdf2
        XCTAssertTrue(all.contains { $0.name == "rfc7914-section11" && $0.iterations == 1 })
        XCTAssertTrue(all.contains { $0.iterations == OfflinePinCipher.defaultIterations })
        for vector in all {
            let key = OfflinePinCipher.deriveKey(pin: vector.pin, salt: try bytes(vector.saltB64), iterations: vector.iterations)
            XCTAssertEqual(key, try bytes(vector.keyB64), vector.name)
            XCTAssertEqual(key?.count, 32, vector.name)
        }
    }

    func testDeriveKeyRefusesAnEmptyPinAndIterationsOutOfRange() throws {
        let salt = Data(repeating: 7, count: 16)
        XCTAssertNil(OfflinePinCipher.deriveKey(pin: "", salt: salt, iterations: 1))
        XCTAssertNil(OfflinePinCipher.deriveKey(pin: "1234", salt: salt, iterations: 0))
        XCTAssertNil(OfflinePinCipher.deriveKey(pin: "1234", salt: salt, iterations: -5))
        XCTAssertNil(OfflinePinCipher.deriveKey(pin: "1234", salt: salt, iterations: OfflinePinCipher.maxIterations + 1))
        XCTAssertEqual(OfflinePinCipher.defaultIterations, 150_000)
        XCTAssertEqual(OfflinePinCipher.maxIterations, 10_000_000)
    }

    // MARK: - Behavior 2 and edge case 11

    func testOpensTheVectorTheJsWritePathSealedWithANonAsciiPin() throws {
        let js = try vectors().jsWritten
        XCTAssertTrue(js.pin.unicodeScalars.contains { !$0.isASCII }, "the JS vector's PIN is not ASCII")
        XCTAssertEqual(js.iterations, 150_000)
        XCTAssertEqual(try bytes(js.saltB64).count, 16)
        let opened = try XCTUnwrap(OfflinePinCipher.openWithPin(js.sealed, pin: js.pin))
        XCTAssertEqual(String(data: opened, encoding: .utf8), js.plaintext)
        // The PIN is its UTF-8 bytes: the same text in another normalization is another PIN.
        XCTAssertNil(OfflinePinCipher.openWithPin(js.sealed, pin: js.pin.decomposedStringWithCanonicalMapping))
    }

    func testOpensItsOwnRecordedVector() throws {
        let swift = try vectors().swiftWritten
        let opened = try XCTUnwrap(OfflinePinCipher.openWithPin(swift.sealed, pin: swift.pin))
        XCTAssertEqual(String(data: opened, encoding: .utf8), swift.plaintext)
    }

    func testAFreshSealRoundTripsAndAWrongOrEmptyPinOpensNothing() throws {
        let plaintext = Data(#"{"userId":"u-round","token":"t"}"#.utf8)
        let sealed = try XCTUnwrap(OfflinePinCipher.sealWithPin(plaintext, pin: "2468"))
        XCTAssertEqual(sealed.iterations, 150_000)
        XCTAssertEqual(try bytes(sealed.saltB64).count, 16)
        XCTAssertEqual(try bytes(sealed.wrappedDekIvB64).count, 12)
        XCTAssertEqual(try bytes(sealed.ivB64).count, 12)
        XCTAssertEqual(try bytes(sealed.wrappedDekCtB64).count, 32 + 16, "a 32-byte data key and its tag")
        XCTAssertEqual(try bytes(sealed.ciphertextB64).count, plaintext.count + 16, "the ciphertext, then the tag")
        XCTAssertEqual(OfflinePinCipher.openWithPin(sealed, pin: "2468"), plaintext)
        XCTAssertNil(OfflinePinCipher.openWithPin(sealed, pin: "2469"))
        XCTAssertNil(OfflinePinCipher.openWithPin(sealed, pin: ""))
        XCTAssertNil(OfflinePinCipher.sealWithPin(plaintext, pin: ""), "an empty PIN seals nothing")

        let js = try vectors().jsWritten
        XCTAssertNil(OfflinePinCipher.openWithPin(js.sealed, pin: "0000"))
        var tampered = js.sealed
        tampered.ciphertextB64 = String(tampered.ciphertextB64.dropLast(2)) + (tampered.ciphertextB64.hasSuffix("AA") ? "AB" : "AA")
        XCTAssertNil(OfflinePinCipher.openWithPin(tampered, pin: js.pin), "a tampered ciphertext does not open")
        var garbled = js.sealed
        garbled.wrappedDekIvB64 = "%%%"
        XCTAssertNil(OfflinePinCipher.openWithPin(garbled, pin: js.pin), "undecodable input does not open")
    }

    func testTwoSealsOfTheSameInputDifferInSaltIvsAndCiphertexts() throws {
        let plaintext = Data("same".utf8)
        let a = try XCTUnwrap(OfflinePinCipher.sealWithPin(plaintext, pin: "1111", iterations: 1))
        let b = try XCTUnwrap(OfflinePinCipher.sealWithPin(plaintext, pin: "1111", iterations: 1))
        XCTAssertNotEqual(a.saltB64, b.saltB64)
        XCTAssertNotEqual(a.wrappedDekIvB64, b.wrappedDekIvB64)
        XCTAssertNotEqual(a.wrappedDekCtB64, b.wrappedDekCtB64)
        XCTAssertNotEqual(a.ivB64, b.ivB64)
        XCTAssertNotEqual(a.ciphertextB64, b.ciphertextB64)
    }
}

import Foundation
import XCTest

/// #7056 pin: a `Codable` struct whose stored property sits inside a
/// compilation condition no build defines still compiles, decodes a payload
/// that carries the field (the key is ignored) and encodes without it, with
/// synthesized keys and with an explicit `CodingKeys` whose case sits inside
/// the same condition. A soft-deleted stored property is withheld this way,
/// in a `#if PRIMITIVE_SOFT_DELETED_APIS` region. The fixture uses a
/// condition of its own because `pnpm api-status --write` lifts a soft-deleted
/// region in the tests that names no soft-deleted member.
final class WithheldStoredPropertyHermeticTests: XCTestCase {
    struct Synthesized: Codable, Equatable {
        var name: String
        #if WITHHELD_STORED_PROPERTY_FIXTURE
        var kind: String?
        #endif
    }

    struct Explicit: Codable, Equatable {
        var name: String
        #if WITHHELD_STORED_PROPERTY_FIXTURE
        var kind: String?
        #endif

        enum CodingKeys: String, CodingKey {
            case name
            #if WITHHELD_STORED_PROPERTY_FIXTURE
            case kind
            #endif
        }
    }

    private let payload = Data(#"{"name":"a","kind":"legacy"}"#.utf8)

    private func encodedKeys<T: Encodable>(_ value: T) throws -> [String] {
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any]
        return (object ?? [:]).keys.sorted()
    }

    func testSynthesizedKeysDecodeThePayloadAndEncodeWithoutTheField() throws {
        let decoded = try JSONDecoder().decode(Synthesized.self, from: payload)
        XCTAssertEqual(decoded, Synthesized(name: "a"))
        XCTAssertEqual(try encodedKeys(decoded), ["name"])
    }

    func testExplicitCodingKeysInTheSameConditionDecodeAndEncodeWithoutTheField() throws {
        let decoded = try JSONDecoder().decode(Explicit.self, from: payload)
        XCTAssertEqual(decoded, Explicit(name: "a"))
        XCTAssertEqual(try encodedKeys(decoded), ["name"])
        XCTAssertNil(Explicit.CodingKeys(stringValue: "kind"))
    }
}

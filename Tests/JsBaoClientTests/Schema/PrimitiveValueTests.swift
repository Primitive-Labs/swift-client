import XCTest
@testable import JsBaoClient

/// Covers `PrimitiveValue`, the runtime-schema scalar-value representation
/// that crosses the Yrs FFI boundary on the write path and is reconstructed
/// from the FFI's JSON string on the read path.
///
/// Wire-compatibility target: js-bao's `_meta_*`/record-data YMap encoding.
/// The Yrs FFI parses every `insert(key, value)` string as JSON into
/// `lib0::Any`, so the encoded form below must match what js-bao produces
/// when it calls `map.set(key, primitiveValue)` directly.
final class PrimitiveValueTests: XCTestCase {

    // MARK: - Construction + accessors

    func testStringCase() throws {
        let v = PrimitiveValue.string("hello")
        XCTAssertEqual(v.asString, "hello")
        XCTAssertNil(v.asNumber)
        XCTAssertNil(v.asBoolean)
        XCTAssertEqual(v.fieldType, .string)
    }

    func testNumberCase() throws {
        let v = PrimitiveValue.number(42.5)
        XCTAssertEqual(v.asNumber, 42.5)
        XCTAssertNil(v.asString)
        XCTAssertEqual(v.fieldType, .number)
    }

    func testBooleanCase() throws {
        let t = PrimitiveValue.boolean(true)
        let f = PrimitiveValue.boolean(false)
        XCTAssertEqual(t.asBoolean, true)
        XCTAssertEqual(f.asBoolean, false)
        XCTAssertEqual(t.fieldType, .boolean)
    }

    func testIdCase() throws {
        let v = PrimitiveValue.id("01H8ABCD")
        XCTAssertEqual(v.asId, "01H8ABCD")
        XCTAssertEqual(v.asString, "01H8ABCD") // ids are strings on the wire
        XCTAssertEqual(v.fieldType, .id)
    }

    func testDateCase() throws {
        let iso = "2026-04-21T12:00:00Z"
        let v = PrimitiveValue.date(iso)
        XCTAssertEqual(v.asDateString, iso)
        XCTAssertEqual(v.asString, iso)
        XCTAssertNotNil(v.asDate, "ISO 8601 date string should parse into Date")
        XCTAssertEqual(v.fieldType, .date)
    }

    func testDateAccessorReturnsNilForMalformed() throws {
        let v = PrimitiveValue.date("not a date")
        XCTAssertNil(v.asDate)
    }

    func testStringSetCase() throws {
        let v = PrimitiveValue.stringset(["a", "b", "c"])
        XCTAssertEqual(v.asStringSet, ["a", "b", "c"])
        XCTAssertEqual(v.fieldType, .stringset)
    }

    func testJsonCase() throws {
        let payload = Data("{\"k\":1}".utf8)
        let v = PrimitiveValue.json(payload)
        XCTAssertEqual(v.asJson, payload)
        XCTAssertEqual(v.fieldType, .json)
    }

    // MARK: - Encoding to Yrs FFI (JSON string the Rust side parses into lib0::Any)

    /// Yrs stores strings as JSON strings: `"hello"` → `"\"hello\""`.
    func testEncodeString() throws {
        XCTAssertEqual(PrimitiveValue.string("hello").encodedForYrs(), "\"hello\"")
    }

    /// Strings with quotes + backslashes + newlines must be JSON-escaped.
    func testEncodeStringWithSpecialChars() throws {
        let v = PrimitiveValue.string("she said \"hi\"\nok")
        XCTAssertEqual(v.encodedForYrs(), "\"she said \\\"hi\\\"\\nok\"")
    }

    /// Numbers go raw: `42` → `"42"`, `42.5` → `"42.5"`.
    func testEncodeNumber() throws {
        XCTAssertEqual(PrimitiveValue.number(42).encodedForYrs(), "42")
        XCTAssertEqual(PrimitiveValue.number(42.5).encodedForYrs(), "42.5")
        XCTAssertEqual(PrimitiveValue.number(-1.25).encodedForYrs(), "-1.25")
    }

    /// Integer-valued doubles must encode without a trailing `.0` to match
    /// how js-bao / JSON.stringify serializes integer JS numbers.
    func testEncodeIntegerDoubleDoesNotHaveTrailingZero() throws {
        XCTAssertEqual(PrimitiveValue.number(42.0).encodedForYrs(), "42")
        XCTAssertEqual(PrimitiveValue.number(0.0).encodedForYrs(), "0")
    }

    /// Number → string must be byte-identical to JS
    /// `JSON.stringify` / `Number.prototype.toString` (#1117).
    /// Expected strings below are literal Node.js outputs.
    ///
    /// Asserted on `encodeNumber`, which IS that JS twin and keys the
    /// unique indexes with it. `encodedForYrs()` agrees with it on every
    /// value except the `(2^53, 1e21)` band, where the bare integer
    /// literal the JS layout calls for is one the yniffi JSON parser reads
    /// as an `i64` — a `bigint` on the wire below `2^63`, an abort above
    /// it — see `NumberPastInt64HermeticTests` (#3456), which pins the yrs
    /// form of that band.
    func testEncodeNumberMatchesJsToString() throws {
        func enc(_ d: Double) -> String? {
            PrimitiveValue.encodeNumber(d)
        }
        // Large magnitudes: full digits up to 1e21, then scientific.
        XCTAssertEqual(enc(1e20), "100000000000000000000")
        XCTAssertEqual(enc(-1e20), "-100000000000000000000")
        XCTAssertEqual(enc(1e21), "1e+21")
        XCTAssertEqual(enc(-1e21), "-1e+21")
        XCTAssertEqual(enc(1e16), "10000000000000000")
        XCTAssertEqual(enc(1e15), "1000000000000000")
        // Large non-round integers (Swift prints "1.2345678901234568e+18").
        XCTAssertEqual(enc(1234567890123456789.0), "1234567890123456800")
        // Fractions.
        XCTAssertEqual(enc(0.1), "0.1")
        XCTAssertEqual(enc(0.5), "0.5")
        XCTAssertEqual(enc(123.456), "123.456")
        // Small magnitudes: decimal form down to 1e-6, then scientific
        // with an UNPADDED exponent (JS "1e-7", not Swift's "1e-07").
        XCTAssertEqual(enc(0.000001), "0.000001")
        XCTAssertEqual(enc(1e-7), "1e-7")
        XCTAssertEqual(enc(1.5e-7), "1.5e-7")
        // Extremes.
        XCTAssertEqual(enc(5e-324), "5e-324")
        XCTAssertEqual(enc(1.7976931348623157e308), "1.7976931348623157e+308")
        // Zeros: JS String(-0) === "0".
        XCTAssertEqual(enc(-0.0), "0")
    }

    func testEncodeBoolean() throws {
        XCTAssertEqual(PrimitiveValue.boolean(true).encodedForYrs(), "true")
        XCTAssertEqual(PrimitiveValue.boolean(false).encodedForYrs(), "false")
    }

    /// ULIDs / `id` type encode like strings (JSON string).
    func testEncodeId() throws {
        XCTAssertEqual(
            PrimitiveValue.id("01H8ABCD").encodedForYrs(),
            "\"01H8ABCD\""
        )
    }

    /// Dates encode as JSON strings containing the ISO-8601 representation.
    /// js-bao does not do any parsing at the meta layer; dates are just strings.
    func testEncodeDate() throws {
        XCTAssertEqual(
            PrimitiveValue.date("2026-04-21T12:00:00Z").encodedForYrs(),
            "\"2026-04-21T12:00:00Z\""
        )
    }

    /// The `.json` escape-hatch encodes as a JSON string containing the raw
    /// JSON text the user supplied — matches js-bao's "user-decoded JSON"
    /// storage convention for complex values.
    func testEncodeJsonTreatsBytesAsString() throws {
        let payload = Data("{\"nested\":true}".utf8)
        XCTAssertEqual(
            PrimitiveValue.json(payload).encodedForYrs(),
            "\"{\\\"nested\\\":true}\""
        )
    }

    /// StringSet is stored as a nested Y.Map, not as a scalar JSON value.
    /// `encodedForYrs()` is not meaningful for this case — the caller must
    /// route stringsets through a nested-map code path. Represent this as
    /// `nil` so a misuse at a scalar insert site is catchable.
    func testEncodeStringSetReturnsNil() throws {
        XCTAssertNil(PrimitiveValue.stringset(["a"]).encodedForYrs())
    }

    // MARK: - Decoding from Yrs FFI

    /// The FFI returns strings as `"\"hello\""` (the JSON form).
    func testDecodeString() throws {
        let v = PrimitiveValue.decode(yrsString: "\"hello\"", as: .string)
        XCTAssertEqual(v?.asString, "hello")
    }

    func testDecodeEscapedString() throws {
        let v = PrimitiveValue.decode(yrsString: "\"line1\\nline2\"", as: .string)
        XCTAssertEqual(v?.asString, "line1\nline2")
    }

    func testDecodeNumber() throws {
        XCTAssertEqual(
            PrimitiveValue.decode(yrsString: "42", as: .number)?.asNumber,
            42.0
        )
        XCTAssertEqual(
            PrimitiveValue.decode(yrsString: "42.5", as: .number)?.asNumber,
            42.5
        )
    }

    func testDecodeBoolean() throws {
        XCTAssertEqual(
            PrimitiveValue.decode(yrsString: "true", as: .boolean)?.asBoolean,
            true
        )
        XCTAssertEqual(
            PrimitiveValue.decode(yrsString: "false", as: .boolean)?.asBoolean,
            false
        )
    }

    func testDecodeId() throws {
        let v = PrimitiveValue.decode(yrsString: "\"01H8ABCD\"", as: .id)
        XCTAssertEqual(v?.asId, "01H8ABCD")
    }

    func testDecodeDate() throws {
        let iso = "2026-04-21T12:00:00Z"
        let v = PrimitiveValue.decode(yrsString: "\"\(iso)\"", as: .date)
        XCTAssertEqual(v?.asDateString, iso)
    }

    /// Decoding a malformed JSON string returns nil, not a crash.
    func testDecodeMalformedReturnsNil() throws {
        XCTAssertNil(PrimitiveValue.decode(yrsString: "not-json", as: .string))
        XCTAssertNil(PrimitiveValue.decode(yrsString: "abc", as: .number))
    }

    // MARK: - Round-trip

    /// Every encodable scalar case must round-trip through encode → decode.
    func testRoundTripAllScalarTypes() throws {
        let cases: [(PrimitiveValue, PrimitiveFieldType)] = [
            (.string("hello"), .string),
            (.string("with \"quotes\" and\nnewlines"), .string),
            (.number(42), .number),
            (.number(3.14159), .number),
            (.boolean(true), .boolean),
            (.boolean(false), .boolean),
            (.id("01H8ABCDEF"), .id),
            (.date("2026-04-21T12:00:00Z"), .date),
        ]
        for (original, type) in cases {
            let encoded = original.encodedForYrs()
            XCTAssertNotNil(encoded, "encode failed for \(original)")
            let decoded = PrimitiveValue.decode(yrsString: encoded!, as: type)
            XCTAssertEqual(decoded, original, "round-trip mismatch for \(original)")
        }
    }

    // MARK: - #6583 behavior 13: the catch-all case

    func testTheCatchAllReportsItsTypeEncodesNothingAndIsEqualByTypeAndJSON() {
        let value = PrimitiveValue.other(type: "hologram", json: ["beam": [1, 2]])
        XCTAssertEqual(value.fieldType.rawValue, "hologram")
        XCTAssertEqual(value.fieldType, PrimitiveFieldType(rawValue: "hologram"))
        XCTAssertNil(value.encodedForYrs())
        let same = PrimitiveValue.other(type: "hologram", json: ["beam": [1, 2]])
        XCTAssertEqual(value, same)
        XCTAssertEqual(value.hashValue, same.hashValue)
        XCTAssertNotEqual(value, .other(type: "geo", json: ["beam": [1, 2]]))
        XCTAssertNotEqual(value, .other(type: "hologram", json: ["beam": [2, 1]]))
    }

    func testGeoPointBuildsTheCatchAllAndReadsItBack() {
        let p = GeoPoint(lat: -33.8688, lng: 151.2093)
        XCTAssertEqual(PrimitiveValue.geoPoint(p), .other(type: "geo", json: ["lat": -33.8688, "lng": 151.2093]))
        XCTAssertEqual(PrimitiveValue.geoPoint(p).geoPoint, p)
        XCTAssertEqual(PrimitiveValue.geoPoint(p).fieldType, .geo)
        let others: [PrimitiveValue] = [
            .string("x"), .number(1), .boolean(true), .date("2026-01-01T00:00:00Z"), .id("i"), .stringset(["a"]),
            .json(Data(#"{"lat":1,"lng":2}"#.utf8)), .vector([1, 2]),
            .other(type: "geo", json: ["lat": 1]), .other(type: "geo", json: "x"), .other(type: "hologram", json: ["lat": 1, "lng": 200]),
        ]
        for value in others { XCTAssertNil(value.geoPoint, "\(value)") }
    }

    func testDecodingAnUnknownTypeAnswersTheCatchAllHoldingTheParsedJSON() {
        let hologram = PrimitiveFieldType(rawValue: "hologram")
        let cases: [(String, JSONValue)] = [
            (#"{"beam":[1,2],"on":true}"#, ["beam": [1, 2], "on": true]),
            ("[1,\"a\",null]", [1, "a", nil]),
            (#""text""#, "text"),
            ("42.5", 42.5),
            ("false", false),
        ]
        for (text, json) in cases {
            XCTAssertEqual(PrimitiveValue.decode(yrsString: text, as: hologram), .other(type: "hologram", json: json), text)
        }
        XCTAssertNil(PrimitiveValue.decode(yrsString: "{not json", as: hologram))
        XCTAssertNil(PrimitiveValue.decode(yrsString: "", as: hologram))
        let point = PrimitiveValue.decode(yrsString: #"{"lat":38.7223,"lng":-9.1393}"#, as: .geo)
        XCTAssertEqual(point?.geoPoint, GeoPoint(lat: 38.7223, lng: -9.1393))
        XCTAssertEqual(point, .other(type: "geo", json: ["lat": 38.7223, "lng": -9.1393]))
    }

    /// Edge: a `json` field still decodes as it did: from a JSON string, to `.json(Data)`.
    func testTheJsonArmIsUnchanged() {
        XCTAssertEqual(PrimitiveValue.decode(yrsString: #""{\"a\":1}""#, as: .json), .json(Data(#"{"a":1}"#.utf8)))
        XCTAssertNil(PrimitiveValue.decode(yrsString: #"{"a":1}"#, as: .json))
    }
}

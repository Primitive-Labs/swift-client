import XCTest
@testable import JsBaoClient

/// #6583 — `GeoPoint` and geo values in Swift.
///
/// - 2: `GeoPoint` holds its numbers, codes as `{ "lat", "lng" }`, is equal
///   and hashes equal by its numbers; `isValid` holds exactly within the bounds.
/// - 14: `DocumentRecordValue.geoPoint(_:)` is the catch-all `.other(type:
///   "geo", json:)`, read back through `geoPoint`.
/// - 15: `JSONValue.geoPoint` answers a point for every value the shared
///   fixture accepts and `nil` for every one it refuses.
/// - Edges: `-0` reads as `0` and `lng` ±180 is kept; equal `JSONValue`s hash
///   equal.
final class Db3GeoValueHermeticTests: XCTestCase {

    // MARK: - Behavior 2

    func testAGeoPointHoldsItsNumbersCodesAsLatLngAndIsEqualByThem() throws {
        let p = GeoPoint(lat: 38.7223, lng: -9.1393)
        XCTAssertEqual(p.lat, 38.7223)
        XCTAssertEqual(p.lng, -9.1393)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        XCTAssertEqual(String(decoding: try encoder.encode(p), as: UTF8.self), #"{"lat":38.7223,"lng":-9.1393}"#)
        XCTAssertEqual(try JSONDecoder().decode(GeoPoint.self, from: Data(#"{"lng":-9.1393,"lat":38.7223}"#.utf8)), p)
        let q = GeoPoint(lat: 38.7223, lng: -9.1393)
        XCTAssertEqual(p, q)
        XCTAssertEqual(p.hashValue, q.hashValue)
        XCTAssertEqual(Set([p, q, GeoPoint(lat: 0, lng: 0)]).count, 2)
        XCTAssertNotEqual(p, GeoPoint(lat: -9.1393, lng: 38.7223))
        XCTAssertTrue(JsBaoClient.GeoPoint.self == GeoPoint.self)
    }

    func testIsValidHoldsExactlyWithinTheBoundsBoundsIncluded() {
        for (lat, lng) in [(0.0, 0.0), (90, 180), (-90, -180), (90, -180), (-90, 180), (45.5, -122.25)] {
            XCTAssertTrue(GeoPoint(lat: lat, lng: lng).isValid, "\(lat), \(lng)")
        }
        for (lat, lng) in [(90.0001, 0.0), (-90.0001, 0), (0, 180.0001), (0, -180.0001), (.nan, 0), (0, .infinity), (-.infinity, 0)] {
            XCTAssertFalse(GeoPoint(lat: lat, lng: lng).isValid, "\(lat), \(lng)")
        }
    }

    // MARK: - Behavior 14

    func testADocumentRecordValuePointIsTheCatchAllOfTypeGeo() {
        let p = GeoPoint(lat: 1.5, lng: -2.25)
        let value = DocumentRecordValue.geoPoint(p)
        XCTAssertEqual(value, .other(type: "geo", json: ["lat": 1.5, "lng": -2.25]))
        guard case .other(let type, let json) = value else { return XCTFail("not the catch-all: \(value)") }
        XCTAssertEqual(type, "geo")
        XCTAssertEqual(json, ["lat": 1.5, "lng": -2.25])
        XCTAssertEqual(value.geoPoint, p)
        XCTAssertNotEqual(value, .other(type: "hologram", json: ["lat": 1.5, "lng": -2.25]))
        XCTAssertNotEqual(value, .other(type: "geo", json: ["lat": 1.5, "lng": 2.25]))
        XCTAssertNil(DocumentRecordValue.string("x").geoPoint)
        XCTAssertNil(DocumentRecordValue.other(type: "geo", json: ["lat": 91, "lng": 0]).geoPoint)
    }

    // MARK: - Behavior 15

    func testJSONValueGeoPointAnswersExactlyTheFixturesAcceptedValues() throws {
        let fixture = try GeoRuleFixture.load()
        XCTAssertFalse(fixture.accepted.isEmpty)
        for (name, value) in fixture.accepted {
            let point = try XCTUnwrap(value.geoPoint, name)
            XCTAssertEqual(point.json, value, name)
        }
        XCTAssertGreaterThan(fixture.refused.count, 10)
        for refused in fixture.refused {
            XCTAssertNil(refused.value.geoPoint, refused.name)
        }
        XCTAssertNil(JSONValue.null.geoPoint)
    }

    // MARK: - Edges

    func testMinusZeroReadsAsZeroAndLngPlusOrMinus180IsKept() throws {
        let zero = try XCTUnwrap(JSONValue.object(["lat": .number(-0.0), "lng": .number(-0.0)]).geoPoint)
        XCTAssertEqual(zero.lat.sign, .plus)
        XCTAssertEqual(zero.lng.sign, .plus)
        XCTAssertEqual(GeoPoint(lat: -0.0, lng: 5).lat.sign, .plus)
        XCTAssertEqual(String(decoding: try JSONEncoder().encode(GeoPoint(lat: -0.0, lng: -0.0)), as: UTF8.self).contains("-0"), false)
        XCTAssertEqual(JSONValue.object(["lat": 0, "lng": 180]).geoPoint?.lng, 180)
        XCTAssertEqual(JSONValue.object(["lat": 0, "lng": -180]).geoPoint?.lng, -180)
    }

    func testEqualJSONValuesHashEqual() {
        let zero: JSONValue = .number(0)
        let minusZero: JSONValue = .number(-0.0)
        XCTAssertEqual(zero, minusZero)
        XCTAssertEqual(zero.hashValue, minusZero.hashValue)
        var forward: [String: JSONValue] = [:]
        forward["a"] = 1
        forward["b"] = ["x": true]
        var backward: [String: JSONValue] = [:]
        backward["b"] = ["x": true]
        backward["a"] = 1
        XCTAssertEqual(JSONValue.object(forward), .object(backward))
        XCTAssertEqual(JSONValue.object(forward).hashValue, JSONValue.object(backward).hashValue)
        XCTAssertEqual(Set<JSONValue>([.object(forward), .object(backward), .array([1, "a"])]).count, 2)
    }
}

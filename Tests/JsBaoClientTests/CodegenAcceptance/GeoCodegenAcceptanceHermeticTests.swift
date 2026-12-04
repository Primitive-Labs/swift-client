import Foundation
import XCTest
import JsBaoClient

/// Acceptance tests for a db3 geo field in CLI-generated Swift — #6584
/// behavior 15.
///
/// `GeneratedFunctions/Primitive.generated.swift` is generated from the
/// fixture tree `cli/tests/fixtures/swift-function-invoker-acceptance/`, whose
/// db3 type `places` declares a required geo field `home` and an optional one
/// `location`, and whose `schemas/places.toml` references the row projection
/// exactly (`PlaceVisit.place`, typed `PlaceRow`) and inlines it
/// (`NearbyPlace.place`). Compiling this target is the proof the generated
/// types name the client's `GeoPoint`; these tests decode and re-encode rows
/// through them. The expected point is decoded from JSON, so nothing here
/// depends on how `GeoPoint` is built.
final class GeoCodegenAcceptanceHermeticTests: XCTestCase {

    private static let home = #"{"lat":1.5,"lng":-2.5}"#

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    /// A value encoded to JSON and read back as an object.
    private func encodedObject(_ value: some Encodable) throws -> [String: Any] {
        let data = try JSONEncoder().encode(value)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testRowDecodesItsGeoFieldsAsGeoPointAndEncodesThemBack() throws {
        let row = try decode(PlaceRow.self, #"{"id":"p1","home":\#(Self.home)}"#)
        let home: GeoPoint = row.home
        let location: GeoPoint? = row.location
        XCTAssertEqual(home, try decode(GeoPoint.self, Self.home))
        XCTAssertNil(location)

        let encoded = try encodedObject(row.home)
        XCTAssertEqual(Set(encoded.keys), ["lat", "lng"])
        XCTAssertEqual(encoded["lat"] as? Double, 1.5)
        XCTAssertEqual(encoded["lng"] as? Double, -2.5)

        let row2 = try JSONDecoder().decode(PlaceRow.self, from: JSONEncoder().encode(row))
        XCTAssertEqual(row2, row)
        XCTAssertNil(try encodedObject(row)["location"])
    }

    func testAnExactReferenceTypesTheMemberByTheRow() throws {
        let visit = try decode(
            PlaceVisit.self,
            #"{"place":{"id":"p1","home":\#(Self.home),"location":{"lat":-90,"lng":180}}}"#
        )
        let row: PlaceRow = visit.place
        XCTAssertEqual(row.home, try decode(GeoPoint.self, Self.home))
        XCTAssertEqual(row.location, try decode(GeoPoint.self, #"{"lat":-90,"lng":180}"#))
    }

    func testAnInlinedProjectionTypesItsGeoFieldsAsGeoPoint() throws {
        let nearby = try decode(NearbyPlace.self, #"{"place":{"id":"p1","home":\#(Self.home)}}"#)
        let home: GeoPoint = nearby.place.home
        let location: GeoPoint? = nearby.place.location
        XCTAssertEqual(home, try decode(GeoPoint.self, Self.home))
        XCTAssertNil(location)

        let encoded = try encodedObject(nearby.place.home)
        XCTAssertEqual(Set(encoded.keys), ["lat", "lng"])
        XCTAssertEqual(encoded["lat"] as? Double, 1.5)
        XCTAssertEqual(encoded["lng"] as? Double, -2.5)
    }

    func testARowWhoseGeoFieldIsNotAPointDoesNotDecode() {
        XCTAssertThrowsError(try decode(PlaceRow.self, #"{"id":"p1","home":"x"}"#))
        XCTAssertThrowsError(try decode(PlaceRow.self, #"{"id":"p1","home":{"lat":"1","lng":2}}"#))
    }
}

import XCTest
@testable import JsBaoClient

/// #6585 behavior 25 — a geo index entry's `skipped`: the live rows the
/// room's geo index leaves out, decoded where the room lists it and `nil`
/// where it does not (a geo index placed on devices, and every other kind).
final class Db3GeoIndexHermeticTests: XCTestCase {

    private func index(_ entry: String) throws -> Db3Index {
        let json = #"{"name":"idx_geo_place_at","model":"Place","fields":["at"],"unique":false,"origins":[{"kind":"named","unique":false}]"# + entry + "}"
        return try JSONDecoder().decode(Db3Index.self, from: Data(json.utf8))
    }

    func testAGeoEntryDecodesSkipped() throws {
        let both = try index(#","kind":"geo","on":"both","skipped":3"#)
        XCTAssertEqual(both.kind, .geo)
        XCTAssertEqual(both.on, .both)
        XCTAssertEqual(both.skipped, 3)
        XCTAssertEqual(try index(#","kind":"geo","on":"server","skipped":0"#).skipped, 0)
    }

    func testAnEntryWithoutSkippedDecodesNil() throws {
        XCTAssertNil(try index(#","kind":"geo","on":"device""#).skipped)
        XCTAssertNil(try index(#","kind":"scalar","on":"both""#).skipped)
        XCTAssertNil(try index("").skipped)
    }

    func testAGeoRegistrationEncodesModelFieldKindAndOn() throws {
        let encoded = try JSONEncoder().encode(Db3IndexRegistration(model: "Place", field: "at", kind: .geo, on: .server))
        let object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        XCTAssertEqual(object?["model"] as? String, "Place")
        XCTAssertEqual(object?["field"] as? String, "at")
        XCTAssertEqual(object?["kind"] as? String, "geo")
        XCTAssertEqual(object?["on"] as? String, "server")
        XCTAssertNil(object?["unique"])
        XCTAssertNil(object?["name"])
    }
}

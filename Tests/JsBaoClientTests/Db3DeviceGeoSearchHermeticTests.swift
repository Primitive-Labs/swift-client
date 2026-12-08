import XCTest
@testable import JsBaoClient

/// #6589 behavior 15 and edge case E7 — the Swift port of js-bao's
/// `query/geoSearch.ts` (``RecordLogGeoSearch``) gives the device geo
/// contract's R*Tree reads for every box and circle (each coordinate within
/// 1e-12 relative, the same number of reads: a circle's box is computed with
/// this platform's `asin`, `sin` and `cos`), the same radii schedule for each
/// `$geoNear`, the same whole read, the same constants, and refuses malformed
/// arguments with js-bao's code, details and sentence (numbers written as
/// JavaScript writes them).
final class Db3DeviceGeoSearchHermeticTests: XCTestCase {

    private typealias Search = RecordLogGeoSearch

    private func contract() throws -> GeoDeviceContract {
        try XCTSkipUnless(ClientSourceText.isMonorepoCheckout, "the contract is a repo-root fixture")
        return try GeoDeviceContract.load()
    }

    private func assertReads(_ got: [GeoBox], _ want: [GeoBox], _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(got.count, want.count, "\(name): the number of reads", file: file, line: line)
        for (a, b) in zip(got, want) {
            XCTAssertTrue(GeoDeviceContract.close(a, b), "\(name): \(a) != \(b)", file: file, line: line)
        }
    }

    func testTheConstantsAreJsBaos() throws {
        let c = try contract().constants
        XCTAssertEqual(Search.earthRadiusMeters, c["earthRadiusMeters"]?.numberValue)
        XCTAssertEqual(Search.maxRadiusMeters, c["maxRadiusMeters"]?.numberValue)
        XCTAssertEqual(Double(Search.candidateBudget), c["candidateBudget"]?.numberValue)
        XCTAssertEqual(Search.candidateBudget, 200_000)
        XCTAssertEqual(Double(Search.nearDefaultK), c["nearDefaultK"]?.numberValue)
        XCTAssertEqual(Double(Search.nearMaxK), c["nearMaxK"]?.numberValue)
        XCTAssertEqual(Search.nearFirstRadiusMeters, c["nearFirstRadiusMeters"]?.numberValue)
        XCTAssertEqual(Search.nearWidenFactor, c["nearWidenFactor"]?.numberValue)
        XCTAssertEqual(Double(Search.nearWidenSteps), c["nearWidenSteps"]?.numberValue)
        XCTAssertEqual(Search.worldRead, GeoDeviceContract.box(c["worldRead"]))
        XCTAssertEqual(Search.emptyRead, GeoDeviceContract.box(c["emptyRead"]))
    }

    func testEveryBoxAndCircleReadsWhatTheContractReads() throws {
        let contract = try contract()
        XCTAssertFalse(contract.within.isEmpty)
        for c in contract.within {
            let shape = try Search.parseWithin(c.within, model: contract.model, field: contract.field)
            assertReads(Search.shapeReads(shape), c.reads, c.name)
        }
    }

    func testEveryNearCaseWidensOverTheContractsRadiiAndReadsItsWholeBox() throws {
        let contract = try contract()
        XCTAssertFalse(contract.near.isEmpty)
        for c in contract.near {
            let filter = c.filter(field: contract.field)
            let near = try Search.parseNear(filter["$geoNear"] ?? .null, model: contract.model)
            XCTAssertEqual(near.k, c.k, c.name)
            let radii = Search.nearRadii(near.maxDistanceMeters)
            XCTAssertEqual(radii, c.radii.map(\.radius), c.name)
            for (radius, reads) in c.radii {
                assertReads(Search.circleReads(center: near.point, radiusMeters: radius), reads, "\(c.name) at \(radius) m")
            }
            assertReads(Search.nearWholeReads(near), c.wholeReads, "\(c.name): the whole read")
        }
    }

    /// The contract's argument refusals (`DB3_GEO_INVALID`), judged by the parsers alone.
    func testMalformedArgumentsAreRefusedWithJsBaosCodeDetailsAndSentence() throws {
        let contract = try contract()
        var judged = 0
        for c in contract.refusals where c.code == JsBaoErrorCode.db3GeoInvalid.rawValue {
            let error: Error?
            do {
                if let near = c.filter["$geoNear"] {
                    _ = try Search.parseNear(near, model: contract.model)
                } else {
                    _ = try Search.parseWithin(c.filter[contract.field]?["$geoWithin"] ?? .null, model: contract.model, field: contract.field)
                }
                error = nil
            } catch let thrown {
                error = thrown
            }
            let refused = try XCTUnwrap(error as? JsBaoError, "\(c.name) was not refused")
            XCTAssertEqual(refused.code, .db3GeoInvalid, c.name)
            XCTAssertEqual(refused.message, c.message, c.name)
            XCTAssertEqual(refused.details.map(JSONValue.object), c.details, c.name)
            judged += 1
        }
        XCTAssertGreaterThan(judged, 20)
    }

    /// E7: numbers in a sentence read as JavaScript writes them.
    func testNumbersInSentencesAreWrittenAsJavaScriptWritesThem() {
        func message(_ value: JSONValue) -> String? {
            do {
                _ = try Search.parseWithin(value, model: "Place", field: "at")
                return nil
            } catch {
                return (error as? JsBaoError)?.message
            }
        }
        XCTAssertEqual(
            message(["box": ["minLat": 10.0, "maxLat": 3.0, "minLng": 0, "maxLng": 1]]),
            "$geoWithin on Place.at: box.minLat 10 is above box.maxLat 3"
        )
        XCTAssertEqual(
            message(["box": ["minLat": 0, "maxLat": 1, "minLng": .number(0.1 + 0.2), "maxLng": 180.0000001]]),
            "$geoWithin on Place.at: box.maxLng 180.0000001 is outside -180..180"
        )
        XCTAssertEqual(
            message(["box": ["minLat": 1e-7, "maxLat": 1e21, "minLng": 0, "maxLng": 1]]),
            "$geoWithin on Place.at: box.maxLat 1e+21 is outside -90..90"
        )
        XCTAssertEqual(
            message(["center": ["lat": 0, "lng": 0], "radiusMeters": 1e9]),
            "$geoWithin on Place.at: radiusMeters must be a number of meters from 0 to 20015114.442035925"
        )
    }

    /// The typed builders write the operators' JSON.
    func testAGeoBoxIsItsJSON() {
        let box = GeoBox(minLat: 1, maxLat: 2.5, minLng: 170, maxLng: -170)
        XCTAssertEqual(box.json, ["minLat": 1, "maxLat": 2.5, "minLng": 170, "maxLng": -170])
    }
}

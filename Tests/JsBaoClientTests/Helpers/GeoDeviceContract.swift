import Foundation
import XCTest
@testable import JsBaoClient

/// `tests/fixtures/db3-geo/geo-device-contract-6589.json`: what js-bao and the
/// brute-force reference answer for every case of the shared geo fixture
/// (#6589). `tests/unit/workflows/db3-geo-device-contract-6589.test.ts`
/// generates it and pins it to js-bao; the Swift store is held to it here.
struct GeoDeviceContract {
    struct Within {
        let name: String
        let within: JSONValue
        let reads: [GeoBox]
        let candidates: Int
        let ids: [String]
        let verdicts: [Int: String]
    }

    struct Near {
        let name: String
        /// The case as the fixture states it: `point`, `k?`, `maxDistanceMeters?`, `filter?`.
        let near: JSONValue
        let k: Int
        let radii: [(radius: Double, reads: [GeoBox])]
        let wholeReads: [GeoBox]
        let answer: [(id: String, distance: Double)]
        let verdicts: [Int: String]

        /// The `$geoNear` filter the case reads over `field`.
        func filter(field: String) -> DocumentFilter {
            var object: [String: JSONValue] = ["field": .string(field)]
            for key in ["point", "k", "maxDistanceMeters", "filter"] { if let value = near[key] { object[key] = value } }
            return ["$geoNear": .object(object)]
        }
    }

    struct Refusal {
        let name: String
        let filter: DocumentFilter
        let sorted: Bool
        /// js-bao's code; `nil` for a plain query error, which this client throws `.invalidArgument`.
        let code: String?
        let details: JSONValue?
        let message: String
    }

    struct IndexRefusal {
        let name: String
        let operatorName: String
        let field: String
        let index: String?
        let code: String
        let details: JSONValue
        let message: String
    }

    let model: String
    let field: String
    let constants: JSONValue
    let budgets: [Int]
    let within: [Within]
    let near: [Near]
    let refusals: [Refusal]
    let indexRefusals: [IndexRefusal]
    /// The shared fixture's points: `{ id, lat, lng, rank }`.
    let points: [JSONValue]

    static func box(_ value: JSONValue?) -> GeoBox {
        GeoBox(
            minLat: value?["minLat"]?.numberValue ?? .nan, maxLat: value?["maxLat"]?.numberValue ?? .nan,
            minLng: value?["minLng"]?.numberValue ?? .nan, maxLng: value?["maxLng"]?.numberValue ?? .nan
        )
    }

    private static func verdicts(_ value: JSONValue?) -> [Int: String] {
        var out: [Int: String] = [:]
        for (key, verdict) in value?.objectValue ?? [:] { if let budget = Int(key) { out[budget] = verdict.stringValue } }
        return out
    }

    static func load() throws -> GeoDeviceContract {
        let json = try XCTUnwrap(JSONValue(jsonText: try ClientSourceText.repoFile("tests/fixtures/db3-geo/geo-device-contract-6589.json")))
        let fixture = try XCTUnwrap(JSONValue(jsonText: try ClientSourceText.repoFile("tests/fixtures/db3-geo/geo-queries.json")))
        return GeoDeviceContract(
            model: json["model"]?.stringValue ?? "", field: json["field"]?.stringValue ?? "", constants: json["constants"] ?? .null,
            budgets: (json["budgets"]?.arrayValue ?? []).compactMap { $0.numberValue.map { Int($0) } },
            within: (json["within"]?.arrayValue ?? []).map { c in
                Within(
                    name: c["name"]?.stringValue ?? "", within: c["within"] ?? .null, reads: (c["reads"]?.arrayValue ?? []).map { box($0) },
                    candidates: Int(c["candidates"]?.numberValue ?? -1), ids: (c["ids"]?.arrayValue ?? []).compactMap(\.stringValue),
                    verdicts: verdicts(c["verdicts"])
                )
            },
            near: (json["near"]?.arrayValue ?? []).map { c in
                Near(
                    name: c["name"]?.stringValue ?? "", near: c["near"] ?? .null, k: Int(c["k"]?.numberValue ?? 0),
                    radii: (c["radii"]?.arrayValue ?? []).map { ($0["radius"]?.numberValue ?? .nan, ($0["reads"]?.arrayValue ?? []).map { box($0) }) },
                    wholeReads: (c["wholeReads"]?.arrayValue ?? []).map { box($0) },
                    answer: (c["answer"]?.arrayValue ?? []).map { ($0["id"]?.stringValue ?? "", $0["distance"]?.numberValue ?? .nan) },
                    verdicts: verdicts(c["verdicts"])
                )
            },
            refusals: (json["refusals"]?.arrayValue ?? []).map { c in
                Refusal(
                    name: c["name"]?.stringValue ?? "", filter: c["filter"]?.objectValue ?? [:], sorted: c["sorted"]?.boolValue ?? false,
                    code: c["code"]?.stringValue, details: c["details"].flatMap { $0.isNull ? nil : $0 }, message: c["message"]?.stringValue ?? ""
                )
            },
            indexRefusals: (json["indexRefusals"]?.arrayValue ?? []).map { c in
                IndexRefusal(
                    name: c["name"]?.stringValue ?? "", operatorName: c["operator"]?.stringValue ?? "", field: c["field"]?.stringValue ?? "",
                    index: c["index"]?.stringValue, code: c["code"]?.stringValue ?? "", details: c["details"] ?? .null,
                    message: c["message"]?.stringValue ?? ""
                )
            },
            points: fixture["points"]?.arrayValue ?? []
        )
    }

    /// The fixture's points as rows of `model`, each `{ id, at: { lat, lng }, rank, name }`.
    var rows: [JSONValue] {
        points.map { p in
            var row: [String: JSONValue] = [
                "id": p["id"] ?? .null, "rank": p["rank"] ?? .null, "name": .string("p\(Int(p["rank"]?.numberValue ?? 0))"),
            ]
            row[field] = ["lat": p["lat"] ?? .null, "lng": p["lng"] ?? .null]
            return .object(row)
        }
    }

    /// Whether two reads agree, each coordinate within `relative` (absolutely near zero).
    static func close(_ a: GeoBox, _ b: GeoBox, relative: Double = 1e-12) -> Bool {
        let near = { (x: Double, y: Double) in x == y || abs(x - y) <= relative * max(1, abs(x), abs(y)) }
        return near(a.minLat, b.minLat) && near(a.maxLat, b.maxLat) && near(a.minLng, b.minLng) && near(a.maxLng, b.maxLng)
    }
}

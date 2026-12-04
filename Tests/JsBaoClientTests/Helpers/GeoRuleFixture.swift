import Foundation
import XCTest
@testable import JsBaoClient

/// `tests/fixtures/db3-geo/geo-rule.json`: the geo values, labels, refusal
/// sentences and declaration refusals js-bao and this client both hold to
/// (#6583). `tests/unit/workflows/db3-geo-rule-fixture-6583.test.ts` pins it
/// to js-bao's rule.
struct GeoRuleFixture {
    struct Refused { let name: String; let value: JSONValue; let label: String; let sentence: String }
    struct Option { let key: String; let toml: String; let problem: String }

    let model: String
    let id: String
    let field: String
    let accepted: [(name: String, value: JSONValue)]
    /// Every refused value, the non-finite ones built from their spelling.
    let refused: [Refused]
    let incrementLabel: String
    let setChangeLabel: String
    /// js-bao's loader's context for the fixture's field, `[models.<model>.fields.<field>]`.
    let context: String
    let outsideDb3: String
    let options: [Option]
    let notOptions: [String]
    let uniqueConstraint: (name: String, fields: [String], problem: String)

    static func load() throws -> GeoRuleFixture {
        let text = try ClientSourceText.repoFile("tests/fixtures/db3-geo/geo-rule.json")
        let json = try XCTUnwrap(JSONValue(jsonText: text), "geo-rule.json parses")
        let record = try XCTUnwrap(json["record"])
        var refused = (json["refused"]?.arrayValue ?? []).map {
            Refused(name: $0["name"]?.stringValue ?? "", value: $0["value"] ?? .null,
                    label: $0["label"]?.stringValue ?? "", sentence: $0["sentence"]?.stringValue ?? "")
        }
        for item in json["nonFinite"]?.arrayValue ?? [] {
            let number: Double = ["NaN": .nan, "Infinity": .infinity, "-Infinity": -.infinity][item["number"]?.stringValue ?? ""] ?? 0
            var point: [String: JSONValue] = ["lat": 0, "lng": 0]
            point[item["axis"]?.stringValue ?? "lat"] = .number(number)
            refused.append(Refused(name: item["name"]?.stringValue ?? "", value: .object(point),
                                   label: item["label"]?.stringValue ?? "", sentence: item["sentence"]?.stringValue ?? ""))
        }
        let declarations = try XCTUnwrap(json["declarations"])
        let unique = try XCTUnwrap(declarations["uniqueConstraint"])
        return GeoRuleFixture(
            model: record["model"]?.stringValue ?? "", id: record["id"]?.stringValue ?? "", field: record["field"]?.stringValue ?? "",
            accepted: (json["accepted"]?.arrayValue ?? []).map { ($0["name"]?.stringValue ?? "", $0["value"] ?? .null) },
            refused: refused,
            incrementLabel: json["mutationLabels"]?["increment"]?.stringValue ?? "",
            setChangeLabel: json["mutationLabels"]?["setChange"]?.stringValue ?? "",
            context: declarations["context"]?.stringValue ?? "",
            outsideDb3: declarations["outsideDb3"]?.stringValue ?? "",
            options: (declarations["options"]?.arrayValue ?? []).map {
                Option(key: $0["key"]?.stringValue ?? "", toml: $0["toml"]?.stringValue ?? "", problem: $0["problem"]?.stringValue ?? "")
            },
            notOptions: (declarations["notOptions"]?.arrayValue ?? []).compactMap { $0["toml"]?.stringValue },
            uniqueConstraint: (unique["name"]?.stringValue ?? "", unique["fields"]?.stringArrayValue ?? [], unique["problem"]?.stringValue ?? "")
        )
    }
}

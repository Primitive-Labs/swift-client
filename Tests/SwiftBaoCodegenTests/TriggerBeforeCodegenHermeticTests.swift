import Foundation
import XCTest
@testable import swift_bao_codegen

/// `swift-bao-codegen` over a db3 type that flags a field with
/// `triggerBefore` (#6674 behavior 22, the codegen half).
///
/// `triggerBefore = true` or `= false` is a known key in strict mode; any
/// other value is refused strict or not, as js-bao's loader refuses it. The
/// option is the room's, so the generated model is the unflagged field's;
/// the local-only declarations a build embeds keep it, so their hash agrees
/// with the pushed type's revision.
///
/// Hermetic: `TomlParser`, `CodegenRun` and `LocalOnlyDeclarations` over
/// in-memory documents.
final class TriggerBeforeCodegenHermeticTests: XCTestCase {

    private static func ledger(_ more: String) -> String {
        """
        [type]
        name = "ledger"
        allowLocalOnly = true

        [models.transactions]
        class_name = "Transaction"

        [models.transactions.fields.accountId]
        type = "id"
        \(more)

        [models.transactions.fields.amount]
        type = "number"
        """
    }

    private func render(_ source: String) throws -> [String: String] {
        let files = try CodegenRun.render(
            documents: [(sourceName: "ledger.toml", source: source)],
            sharedEnums: nil,
            emptyLabel: "",
            accessLevel: "public",
            moduleImport: "JsBaoClient",
            swiftNameSuffix: "Record",
            strict: true
        )
        return Dictionary(uniqueKeysWithValues: files.map { ($0.fileName, $0.source) })
    }

    func testTheParserTakesTrueAndFalseInStrictMode() throws {
        for flag in ["triggerBefore = true", "triggerBefore = false"] {
            let schemas = try TomlParser.parse(tomlString: Self.ledger(flag), swiftNameSuffix: "Record", strict: true)
            XCTAssertEqual(schemas.map(\.name), ["transactions"], flag)
        }
    }

    func testTheParserRefusesAValueThatIsNotABooleanStrictOrNot() {
        for flag in [#"triggerBefore = "true""#, "triggerBefore = 1"] {
            for strict in [true, false] {
                XCTAssertThrowsError(
                    try TomlParser.parse(tomlString: Self.ledger(flag), swiftNameSuffix: "Record", strict: strict),
                    "\(flag), strict \(strict)"
                ) { error in
                    XCTAssertEqual(String(describing: error), "[models.transactions.fields.accountId]: triggerBefore must be true or false", flag)
                }
            }
        }
    }

    func testTheGeneratedModelIsTheUnflaggedFieldsAndTheLocalDeclarationsKeepTheOption() throws {
        let plain = try render(Self.ledger(""))
        let flagged = try render(Self.ledger("triggerBefore = true"))
        XCTAssertEqual(plain.keys.sorted(), flagged.keys.sorted())
        for name in plain.keys where name != "GeneratedModels.swift" {
            XCTAssertEqual(plain[name], flagged[name], name)
        }
        let declared = try XCTUnwrap(try LocalOnlyDeclarations.of(documents: [(sourceName: "ledger.toml", source: Self.ledger("triggerBefore = true"))])["ledger"])
        XCTAssertTrue(declared.modelsJSON.contains(#""accountId":{"triggerBefore":true,"type":"id"}"#), declared.modelsJSON)
        let unflagged = try XCTUnwrap(try LocalOnlyDeclarations.of(documents: [(sourceName: "ledger.toml", source: Self.ledger(""))])["ledger"])
        XCTAssertNotEqual(declared.hash, unflagged.hash)
    }
}

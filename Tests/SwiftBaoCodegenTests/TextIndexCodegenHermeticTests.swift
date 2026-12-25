import Foundation
import XCTest
@testable import swift_bao_codegen

/// #7151 behaviors 27 and 33, edge case E9 (Swift) — `swift-bao-codegen`
/// and a db3 type file's `[models.<M>.text_index]`.
///
/// A valid table is accepted in strict and non-strict mode and generates
/// the same Swift as the file without it. Each fault js-bao's loader
/// refuses is refused here too, strict or not, naming the table and the
/// fault (the sentence need not equal js-bao's). The strict model-key check
/// takes `text_index` and still refuses an unknown key beside it.
final class TextIndexCodegenHermeticTests: XCTestCase {

    private static let fields = """
        [models.transaction]
        class_name = "Transaction"

        [models.transaction.fields.rawText]
        type = "string"

        [models.transaction.fields.name]
        type = "string"

        [models.transaction.fields.amount]
        type = "number"

        [models.transaction.fields.memo]
        type = "string"
        deprecated = true
        cleared = true

        """

    private static let typeHead = "[type]\nname = \"household\"\n\n"

    private static func typeFile(_ table: String) -> String {
        typeHead + fields + "\n[models.transaction.text_index]\n" + table + "\n"
    }

    private static let valid = typeFile("fields = [\"rawText\", \"name\"]\non = \"server\"\ntokenizer = \"porter\"\nprefix = [3, 4]\nweights = { rawText = 2 }")

    private func emitted(_ toml: String, strict: Bool = true) throws -> String {
        let schemas = try TomlParser.parse(tomlString: toml, swiftNameSuffix: "Record", strict: strict)
        let emitter = SwiftEmitter(options: EmitOptions(
            sourcePath: "household.toml",
            swiftNamesByModel: Dictionary(uniqueKeysWithValues: schemas.map { ($0.name, $0.swiftName) })
        ))
        return emitter.emit(schema: try XCTUnwrap(schemas.first { $0.name == "transaction" }))
    }

    private func refusal(_ toml: String, strict: Bool) -> String {
        do {
            _ = try TomlParser.parse(tomlString: toml, swiftNameSuffix: "Record", strict: strict)
            return "(parsed)"
        } catch {
            return String(describing: error)
        }
    }

    // MARK: - Behavior 27

    func testAValidTextIndexGeneratesWhatTheFileWithoutItGenerates() throws {
        for strict in [true, false] {
            XCTAssertEqual(try emitted(Self.valid, strict: strict), try emitted(Self.typeHead + Self.fields, strict: strict), "strict \(strict)")
        }
    }

    // MARK: - Behavior 33

    func testEachFaultIsRefusedNamingTheTable() {
        let faults: [(String, String, String)] = [
            ("an unknown key", "fields = [\"rawText\"]\nlanguage = \"en\"", "language"),
            ("fields absent", "on = \"server\"", "fields"),
            ("fields empty", "fields = []", "fields"),
            ("fields not strings", "fields = [1, 2]", "fields"),
            ("fields repeated", "fields = [\"rawText\", \"rawText\"]", "rawText"),
            ("an undeclared field", "fields = [\"title\"]", "title"),
            ("the id field", "fields = [\"id\"]", "id"),
            ("a number field", "fields = [\"amount\"]", "amount"),
            ("a cleared field", "fields = [\"rawText\", \"memo\"]", "memo"),
            ("a bad on", "fields = [\"rawText\"]\non = \"edge\"", "on"),
            ("a bad tokenizer", "fields = [\"rawText\"]\ntokenizer = \"trigram\"", "tokenizer"),
            ("a prefix out of range", "fields = [\"rawText\"]\nprefix = [0]", "prefix"),
            ("too many prefixes", "fields = [\"rawText\"]\nprefix = [1, 2, 3, 4, 5, 6, 7, 8, 9]", "prefix"),
            ("weights not a table", "fields = [\"rawText\"]\nweights = 2", "weights"),
            ("a weight on an uncovered field", "fields = [\"rawText\"]\nweights = { name = 2 }", "weights"),
            ("a weight that is not positive", "fields = [\"rawText\"]\nweights = { rawText = 0 }", "weights"),
        ]
        for strict in [true, false] {
            for (fault, table, named) in faults {
                let message = refusal(Self.typeFile(table), strict: strict)
                XCTAssertTrue(message.contains("[models.transaction.text_index]"), "\(fault), strict \(strict): \(message)")
                XCTAssertTrue(message.contains(named), "\(fault), strict \(strict): \(message)")
            }
            let notATable = Self.typeHead + "[models.transaction]\ntext_index = \"rawText\"\n\n[models.transaction.fields.rawText]\ntype = \"string\"\n"
            let message = refusal(notATable, strict: strict)
            XCTAssertTrue(message.contains("[models.transaction.text_index]") && message.contains("table"), "not a table, strict \(strict): \(message)")
        }
    }

    func testATextIndexWithoutDb3ContextIsRefused() {
        let documentSchema = Self.fields + "\n[models.transaction.text_index]\nfields = [\"rawText\"]\n"
        for strict in [true, false] {
            let message = refusal(documentSchema, strict: strict)
            XCTAssertTrue(message.contains("[models.transaction.text_index]"), message)
            XCTAssertTrue(message.contains("db3 type"), message)
        }
    }

    // MARK: - E9

    func testTheStrictModelKeyCheckTakesTextIndexAndStillRefusesAnUnknownKey() {
        XCTAssertEqual(refusal(Self.valid, strict: true), "(parsed)")
        let unknown = Self.valid + "\n[models.transaction.extra]\nx = 1\n"
        XCTAssertTrue(refusal(unknown, strict: true).contains("extra"), refusal(unknown, strict: true))
    }
}

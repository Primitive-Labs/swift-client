import Foundation
import XCTest
@testable import JsBaoClient

/// `TomlSchemaLoader` over a db3 type file that renames a field with
/// `storedAs`.
///
/// js-bao's loader, `swift-bao-codegen` and the Android loader take the key;
/// the runtime loader takes it in strict mode too, and applies it as the
/// generated model does: `fields` (and a unique constraint) is keyed by the
/// stored name, `fieldNames` maps the current name to it, and
/// `fieldNameTypes` lists the db3 type. A misused stored name is refused with
/// js-bao's sentence, strict or not.
final class TomlSchemaLoaderStoredAsHermeticTests: XCTestCase {

    private static let typeFile = """
        [type]
        name = "ledger"

        [models.entries]

        [models.entries.fields.title]
        type = "string"

        [models.entries.fields.accountId]
        type = "id"
        storedAs = "acct"
        indexed = true

        [models.entries.fields.note]
        type = "string"
        storedAs = "note"
        """

    func testAStrictLoadMapsARenamedFieldToItsStoredName() throws {
        let entries = try XCTUnwrap(try TomlSchemaLoader.load(tomlString: Self.typeFile).first)
        XCTAssertEqual(entries.fields.keys.sorted(), ["acct", "note", "title"])
        XCTAssertEqual(entries.fields["acct"]?.type, .id)
        XCTAssertEqual(entries.fields["acct"]?.indexed, true)
        XCTAssertNil(entries.fields["accountId"])
        // A stored name equal to the field's own key means nothing.
        XCTAssertEqual(entries.fieldNames, ["accountId": "acct"])
        XCTAssertEqual(entries.fieldNameTypes, ["ledger"])
    }

    func testAModelThatRenamesNothingCarriesNoNames() throws {
        let source = Self.typeFile.replacingOccurrences(of: "storedAs = \"acct\"\n", with: "")
        let entries = try XCTUnwrap(try TomlSchemaLoader.load(tomlString: source).first)
        XCTAssertEqual(entries.fieldNames, [:])
        XCTAssertEqual(entries.fieldNameTypes, [])
    }

    func testAUniqueConstraintNamesTheStoredName() throws {
        let source = Self.typeFile + """


            [[models.entries.unique_constraints]]
            name = "one_per_account"
            fields = ["accountId", "title"]
            """
        let entries = try XCTUnwrap(try TomlSchemaLoader.load(tomlString: source).first)
        XCTAssertEqual(entries.constraints["one_per_account"]?.fields, ["acct", "title"])
    }

    /// With no `[type] name`, a file's type is its stem, as the codegen names it.
    func testAFileWithNoTypeNameIsNamedByItsStem() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "stored-as-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "books.toml")
        try Self.typeFile.replacingOccurrences(of: "name = \"ledger\"\n", with: "")
            .write(to: url, atomically: true, encoding: .utf8)
        let entries = try XCTUnwrap(try TomlSchemaLoader.load(from: url).first)
        XCTAssertEqual(entries.fieldNameTypes, ["books"])
    }

    private func refusal(_ field: String, _ extra: String = "", strict: Bool = true) -> TomlSchemaLoaderError? {
        let source = """
            [type]
            name = "ledger"

            [models.entries.fields.title]
            type = "string"

            [models.entries.fields.\(field)]
            \(extra)
            """
        do {
            _ = try TomlSchemaLoader.load(tomlString: source, strict: strict)
            return nil
        } catch let error as TomlSchemaLoaderError {
            return error
        } catch {
            XCTFail("unexpected error \(error)")
            return nil
        }
    }

    func testAMisusedStoredNameIsRefusedWithJsBaosSentence() {
        let cases: [(field: String, extra: String, sentence: String)] = [
            ("note", "type = \"string\"\nstoredAs = 3",
             "[models.entries.fields.note]: storedAs must be a non-empty string naming the field's stored name"),
            ("note", "type = \"string\"\nstoredAs = \"\"",
             "[models.entries.fields.note]: storedAs must be a non-empty string naming the field's stored name"),
            ("id", "type = \"id\"\nstoredAs = \"key\"",
             "[models.entries.fields.id]: storedAs cannot be set on the id field"),
            ("note", "type = \"string\"\nstoredAs = \"id\"",
             "[models.entries.fields.note]: storedAs \"id\" names the record's id; a field's stored name is never id"),
            ("note", "type = \"string\"\nstoredAs = \"_hidden\"",
             "[models.entries.fields.note]: storedAs \"_hidden\" is reserved: Field '_hidden' is reserved (fields starting with '_' are internal)"),
            ("note", "type = \"string\"\nstoredAs = \"9lives\"",
             "[models.entries.fields.note]: storedAs \"9lives\" is not an identifier (a letter, then letters, digits or _)"),
            ("note", "type = \"string\"\nstoredAs = \"title\"",
             "[models.entries.fields.note]: storedAs \"title\" is the key of another declared field; a stored name belongs to one field"),
        ]
        for strict in [true, false] {
            for c in cases {
                let error = refusal(c.field, c.extra, strict: strict)
                XCTAssertEqual(error?.rawValue, "invalidStoredAs", "\(c.extra) strict=\(strict)")
                XCTAssertEqual(error?.description, c.sentence, "strict=\(strict)")
            }
        }
    }

    func testTwoFieldsMayNotShareAStoredName() {
        let source = """
            [models.entries.fields.first]
            type = "string"
            storedAs = "shared"

            [models.entries.fields.second]
            type = "string"
            storedAs = "shared"
            """
        XCTAssertThrowsError(try TomlSchemaLoader.load(tomlString: source)) { error in
            let refusal = error as? TomlSchemaLoaderError
            XCTAssertEqual(refusal?.rawValue, "invalidStoredAs")
            let sentence = refusal?.description ?? ""
            XCTAssertTrue(
                sentence.hasSuffix("storedAs \"shared\" is also the stored name of first; a stored name belongs to one field")
                    || sentence.hasSuffix("storedAs \"shared\" is also the stored name of second; a stored name belongs to one field"),
                sentence
            )
        }
    }
}

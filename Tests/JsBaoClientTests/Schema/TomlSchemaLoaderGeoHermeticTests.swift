import XCTest
@testable import JsBaoClient

/// #6583 behavior 26 (the runtime loader's half) — `type = "geo"` in a TOML
/// schema.
///
/// A db3 type file (a schema with a `[type]` table) declares a geo field; a
/// schema without one refuses it, each option the shared fixture lists is
/// refused on it (a flag set `false` is no option), and so is a unique
/// constraint naming it, in js-bao's words after the loader's own context.
final class TomlSchemaLoaderGeoHermeticTests: XCTestCase {

    private func typeFile(_ fixture: GeoRuleFixture, _ fieldToml: String, extra: String = "") -> String {
        "[type]\nname = \"places\"\n\n[models.\(fixture.model).fields.title]\ntype = \"string\"\n\n"
            + "[models.\(fixture.model).fields.\(fixture.field)]\ntype = \"geo\"\n\(fieldToml)\n\(extra)"
    }

    private func refusal(_ toml: String, file: StaticString = #filePath, line: UInt = #line) -> TomlSchemaLoaderError? {
        do {
            _ = try TomlSchemaLoader.load(tomlString: toml)
            XCTFail("loaded \(toml)", file: file, line: line)
            return nil
        } catch {
            return error as? TomlSchemaLoaderError
        }
    }

    func testATypeFileDeclaresAGeoField() throws {
        let fixture = try GeoRuleFixture.load()
        let schema = try XCTUnwrap(try TomlSchemaLoader.load(tomlString: typeFile(fixture, "required = true")).first)
        XCTAssertEqual(schema.fields[fixture.field]?.type, .geo)
        XCTAssertEqual(schema.fields[fixture.field]?.required, true)
        for toml in fixture.notOptions {
            XCTAssertEqual(try TomlSchemaLoader.load(tomlString: typeFile(fixture, toml)).first?.fields[fixture.field]?.type, .geo, toml)
        }
    }

    func testAGeoFieldOutsideATypeFileIsRefused() throws {
        let fixture = try GeoRuleFixture.load()
        let error = refusal("[models.\(fixture.model).fields.\(fixture.field)]\ntype = \"geo\"\n")
        XCTAssertEqual(error, .geoFieldOutsideDb3Type)
        XCTAssertEqual(error?.description, "Model `\(fixture.model)` field `\(fixture.field)`: \(fixture.outsideDb3)")
        XCTAssertEqual(error?.details, ["model": .string(fixture.model), "field": .string(fixture.field)])
    }

    func testEachOptionAGeoFieldDoesNotTakeIsRefusedInJsBaosWords() throws {
        let fixture = try GeoRuleFixture.load()
        XCTAssertEqual(fixture.options.count, 11)
        for option in fixture.options {
            let error = refusal(typeFile(fixture, option.toml))
            XCTAssertEqual(error?.description, "Model `\(fixture.model)` field `\(fixture.field)`: \(option.problem)", option.key)
            XCTAssertEqual(error?.details["reason"], .string(option.problem), option.key)
        }
    }

    func testAUniqueConstraintNamingAGeoFieldIsRefused() throws {
        let fixture = try GeoRuleFixture.load()
        let (name, fields, problem) = fixture.uniqueConstraint
        let constraint = "\n[[models.\(fixture.model).unique_constraints]]\nname = \"\(name)\"\nfields = [\(fields.map { "\"\($0)\"" }.joined(separator: ", "))]\n"
        let error = refusal(typeFile(fixture, "", extra: constraint))
        XCTAssertEqual(error, .geoInUniqueConstraint)
        XCTAssertEqual(error?.description, "[[models.\(fixture.model).unique_constraints]]: \(problem)")
        XCTAssertEqual(error?.details, ["model": .string(fixture.model), "constraint": .string(name), "field": .string(fixture.field)])
    }
}

import Foundation
import XCTest
@testable import swift_bao_codegen

/// #6583 behaviors 23 and 26 (the codegen half) — a geo field in a generated
/// model.
///
/// In a db3 type file a `geo` field is a `GeoPoint` (optional unless
/// `required`): its descriptor `FieldDescriptor(type: .geo)`, its value
/// `.geoPoint(...)` (`PrimitiveValue.geoPoint(_:)`), read from a record and a
/// row through `geoPoint`, and its query token `_GeoFieldToken`. The output
/// matches the committed golden and type-checks against the library. The
/// parser refuses a geo field outside a type file, each option the shared
/// fixture lists on one, and a unique constraint naming one, with js-bao's
/// sentences after its own context.
final class GeoFieldCodegenHermeticTests: XCTestCase {

    private static let packageRoot: URL = {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { root.deleteLastPathComponent() }
        return root
    }()

    private static let fixtures = packageRoot.appending(path: "Tests/SwiftBaoCodegenTests/Fixtures/geo-6583")
    private static let golden = packageRoot.appending(path: "Tests/SwiftBaoCodegenTests/Goldens/geo-6583/PlaceRecord.swift.golden")

    private var directories: [URL] = []

    override func tearDown() {
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
        directories = []
        super.tearDown()
    }

    private func emitted() throws -> String {
        let toml = try String(contentsOf: Self.fixtures.appending(path: "places.toml"), encoding: .utf8)
        let schemas = try TomlParser.parse(tomlString: toml, swiftNameSuffix: "Record", strict: true)
        let emitter = SwiftEmitter(options: EmitOptions(
            sourcePath: "places.toml",
            swiftNamesByModel: Dictionary(uniqueKeysWithValues: schemas.map { ($0.name, $0.swiftName) })
        ))
        return emitter.emit(schema: try XCTUnwrap(schemas.first { $0.swiftName == "PlaceRecord" }))
    }

    // MARK: - Behavior 23

    /// The golden, and the copy the client's test target compiles and runs
    /// live (`Db3GeoLiveTests`), are what the emitter writes.
    func testTheOutputIsTheCommittedGolden() throws {
        let source = try emitted()
        XCTAssertEqual(source, try String(contentsOf: Self.golden, encoding: .utf8))
        let client = Self.packageRoot.appending(path: "Tests/JsBaoClientTests/Schema/CodegenGeo/PlaceRecord.swift")
        XCTAssertEqual(source, try String(contentsOf: client, encoding: .utf8))
    }

    func testAGeoFieldIsAGeoPoint() throws {
        let source = try emitted()
        XCTAssertTrue(source.contains(#""at":    FieldDescriptor(type: .geo, required: true),"#), source)
        XCTAssertTrue(source.contains(#""pin":   FieldDescriptor(type: .geo),"#), source)
        XCTAssertTrue(source.contains(#"public let at: PlaceRecord._GeoFieldToken = .init("at")"#), source)
        XCTAssertTrue(source.contains("public var at: GeoPoint {"), source)
        XCTAssertTrue(source.contains("public var pin: GeoPoint? {"), source)
        XCTAssertTrue(source.contains(#""at": .geoPoint(at),"#), source)
        XCTAssertTrue(source.contains(#"if let pin { values["pin"] = .geoPoint(pin) }"#), source)
        XCTAssertTrue(source.contains(#"let at = row["at"]?.geoPoint"#), source)
        XCTAssertTrue(source.contains(#"self.pin = row["pin"]?.geoPoint"#), source)
        XCTAssertTrue(source.contains(#"record["pin"]?.geoPoint"#), source)
    }

    func testTheOutputTypeChecksAgainstTheLibrary() throws {
        let directory = try LibraryTypecheck.scratch("geo-codegen-6583")
        directories.append(directory)
        let model = directory.appending(path: "PlaceRecord.swift")
        try emitted().write(to: model, atomically: true, encoding: .utf8)
        let usage = directory.appending(path: "usage.swift")
        try """
            import JsBaoClient

            func usage() throws {
                var place = PlaceRecord(title: "Lisbon", at: GeoPoint(lat: 38.7223, lng: -9.1393))
                place.pin = JsBaoClient.GeoPoint(lat: 0, lng: 0)
                let values: [String: PrimitiveValue] = place.primitiveValues()
                _ = values["at"]?.geoPoint
                _ = PlaceRecord.fields.at.exists()
                _ = try PlaceRecord.query(where: PlaceRecord.fields.pin.exists(false))
            }
            """.write(to: usage, atomically: true, encoding: .utf8)
        let result = try LibraryTypecheck.typecheck([model, usage], for: Self.self)
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertFalse(result.output.contains("warning:"), result.output)
    }

    // MARK: - Behavior 26

    private struct Declarations: Decodable {
        struct Option: Decodable { let key: String; let toml: String; let problem: String }
        struct NotOption: Decodable { let toml: String }
        struct Unique: Decodable { let name: String; let fields: [String]; let problem: String }
        let outsideDb3: String
        let options: [Option]
        let notOptions: [NotOption]
        let uniqueConstraint: Unique
    }

    private struct Fixture: Decodable {
        struct Record: Decodable { let model: String; let field: String }
        let record: Record
        let declarations: Declarations
    }

    private func fixture() throws -> Fixture {
        let url = Self.packageRoot.deletingLastPathComponent().appending(path: "tests/fixtures/db3-geo/geo-rule.json")
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    private func refusal(_ toml: String, file: StaticString = #filePath, line: UInt = #line) -> String? {
        do {
            _ = try TomlParser.parse(tomlString: toml, swiftNameSuffix: "Record", strict: true)
            XCTFail("parsed \(toml)", file: file, line: line)
            return nil
        } catch {
            return String(describing: error)
        }
    }

    func testTheParserRefusesWhatJsBaosLoaderRefusesOnAGeoField() throws {
        let fixture = try fixture()
        let (model, field) = (fixture.record.model, fixture.record.field)
        let typeFile = { (fieldToml: String, extra: String) in
            "[type]\nname = \"places\"\n\n[models.\(model).fields.title]\ntype = \"string\"\n\n"
                + "[models.\(model).fields.\(field)]\ntype = \"geo\"\n\(fieldToml)\n\(extra)"
        }
        XCTAssertEqual(
            refusal("[models.\(model).fields.\(field)]\ntype = \"geo\"\n"),
            "Model `\(model)` field `\(field)`: \(fixture.declarations.outsideDb3)"
        )
        for option in fixture.declarations.options {
            XCTAssertEqual(refusal(typeFile(option.toml, "")), "Model `\(model)` field `\(field)`: \(option.problem)", option.key)
        }
        for option in fixture.declarations.notOptions {
            XCTAssertNoThrow(try TomlParser.parse(tomlString: typeFile(option.toml, ""), swiftNameSuffix: "Record", strict: true), option.toml)
        }
        let unique = fixture.declarations.uniqueConstraint
        let constraint = "\n[[models.\(model).unique_constraints]]\nname = \"\(unique.name)\"\nfields = [\(unique.fields.map { "\"\($0)\"" }.joined(separator: ", "))]\n"
        XCTAssertEqual(refusal(typeFile("", constraint)), "[[models.\(model).unique_constraints]]: \(unique.problem)")
    }
}

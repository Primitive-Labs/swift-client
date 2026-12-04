import Foundation
import XCTest

/// #6583 behaviors 3 and 8 — what an app's code compiles to against the
/// extensible types, held by the compiler (`swiftc -typecheck` against the
/// `JsBaoClient` module this test run built).
///
/// - 3: a file importing `JsBaoClient` and another module that declares its
///   own `GeoPoint` (as Firebase does) names the client's as
///   `JsBaoClient.GeoPoint`; a file importing only `JsBaoClient` writes
///   `GeoPoint`.
/// - 8: code that names constants of `Db3IndexKind`, `PrimitiveFieldType`,
///   `JsBaoErrorCode` and `TomlSchemaLoaderError`, compares them with `==`,
///   matches them with `if case` or a `switch` with a `default`, and reads
///   `rawValue` and `allCases` compiles with no diagnostic; an exhaustive
///   `switch` without `default`, an optional binding of `init(rawValue:)` and a
///   payload-binding pattern on `TomlSchemaLoaderError` each fail on their
///   own line, and no other line does.
final class ExtensibleTypesCompileHermeticTests: XCTestCase {

    private var directories: [URL] = []

    override func tearDown() {
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
        directories = []
        super.tearDown()
    }

    private func scratch() throws -> URL {
        let directory = try LibraryTypecheck.scratch("extensible-types-6583")
        directories.append(directory)
        return directory
    }

    private func typecheck(_ source: String, name: String = "usage.swift", searchPaths: [URL] = [], in directory: URL? = nil) throws
        -> (status: Int32, output: String)
    {
        let directory = try directory ?? scratch()
        let file = directory.appending(path: name)
        try source.write(to: file, atomically: true, encoding: .utf8)
        return try LibraryTypecheck.typecheck([file], for: Self.self, searchPaths: searchPaths)
    }

    // MARK: - Behavior 3

    /// A module of its own declaring `GeoPoint`, as Firebase's `FirebaseFirestore` does.
    private func stubModule(in directory: URL) throws -> URL {
        let modules = directory.appending(path: "modules")
        try FileManager.default.createDirectory(at: modules, withIntermediateDirectories: true)
        let stub = directory.appending(path: "stub.swift")
        try "public struct GeoPoint: Sendable { public let latitude: Double; public init(latitude: Double) { self.latitude = latitude } }\n"
            .write(to: stub, atomically: true, encoding: .utf8)
        let emitted = try LibraryTypecheck.swiftc(
            ["-emit-module", "-module-name", "FirestoreStub", "-emit-module-path", modules.appending(path: "FirestoreStub.swiftmodule").path, stub.path],
            for: Self.self
        )
        XCTAssertEqual(emitted.status, 0, emitted.output)
        return modules
    }

    func testAnotherModulesGeoPointIsToldApartByQualifyingTheClients() throws {
        let directory = try scratch()
        let modules = try stubModule(in: directory)
        let both = try typecheck("""
            import JsBaoClient
            import FirestoreStub

            func locations() -> (JsBaoClient.GeoPoint, FirestoreStub.GeoPoint) {
                let point = JsBaoClient.GeoPoint(lat: 38.7223, lng: -9.1393)
                let value: DocumentRecordValue = .geoPoint(point)
                let read: JsBaoClient.GeoPoint? = value.geoPoint
                return (read ?? point, FirestoreStub.GeoPoint(latitude: point.lat))
            }
            """, searchPaths: [modules], in: directory)
        XCTAssertEqual(both.status, 0, both.output)
        XCTAssertFalse(both.output.contains("warning:"), both.output)

        let alone = try typecheck("""
            import JsBaoClient

            func location() -> GeoPoint? {
                let point = GeoPoint(lat: 1, lng: 2)
                return PrimitiveValue.geoPoint(point).geoPoint
            }
            """)
        XCTAssertEqual(alone.status, 0, alone.output)
        XCTAssertFalse(alone.output.contains("warning:"), alone.output)
    }

    // MARK: - Behavior 8

    private static let accepted = """
        import JsBaoClient

        func names(_ kind: Db3IndexKind, _ type: PrimitiveFieldType, _ error: JsBaoError, _ loader: TomlSchemaLoaderError) -> [String] {
            var out: [String] = []
            let kinds: [Db3IndexKind] = [.scalar, .members, .text, .vector, .geo]
            if kind == .vector || kinds.contains(kind) { out.append(kind.rawValue) }
            if case .geo = kind { out.append("geo index") }
            switch kind {
            case .scalar, .members: out.append("field")
            case .text: out.append("text")
            default: out.append(kind.rawValue)
            }
            out += Db3IndexKind.allCases.map(\\.rawValue)
            if type == .geo || type == .vector { out.append(type.rawValue) }
            switch type {
            case .string, .id, .date: out.append("text")
            case .number: out.append("number")
            default: out.append(type.rawValue)
            }
            out += PrimitiveFieldType.allCases.map(\\.rawValue)
            switch error.code {
            case .db3GeoInvalid, .queryGeoBudgetExceeded: out.append("geo")
            case .offline: out.append("offline")
            default: out.append(error.code.rawValue)
            }
            if error.code == JsBaoErrorCode(rawValue: "SOMETHING_NEW") { out.append("new") }
            if case .geoFieldDb3Only = error.code { out.append("route") }
            if loader == .unknownFieldType { out.append(loader.details["typeName"]?.stringValue ?? loader.rawValue) }
            if case .fileRead = loader { out.append(String(describing: loader.underlying)) }
            switch loader {
            case .geoFieldOutsideDb3Type, .invalidGeoField, .geoInUniqueConstraint: out.append(loader.description)
            default: out.append(loader.rawValue)
            }
            return out
        }
        """

    func testCodeThatNamesComparesMatchesAndSwitchesWithADefaultCompiles() throws {
        let result = try typecheck(Self.accepted)
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertFalse(result.output.contains("warning:"), result.output)
    }

    private static let refused = """
        import JsBaoClient

        func exhaustive(_ kind: Db3IndexKind) -> String {
            switch kind { // REFUSE
            case .scalar: return "scalar"
            case .members: return "members"
            case .text: return "text"
            case .vector: return "vector"
            case .geo: return "geo"
            }
        }

        func bound(_ raw: String) -> String {
            if let code = JsBaoErrorCode(rawValue: raw) { return code.rawValue } // REFUSE
            return raw
        }

        func payload(_ error: Error) -> String {
            if case TomlSchemaLoaderError.unknownFieldType(let model, _, _) = error { return model } // REFUSE
            return ""
        }
        """

    func testAnExhaustiveSwitchAnOptionalBindingAndAPayloadPatternEachFailOnTheirLine() throws {
        let result = try typecheck(Self.refused)
        XCTAssertNotEqual(result.status, 0, result.output)
        XCTAssertEqual(LibraryTypecheck.errorLines(result.output, file: "usage.swift"), LibraryTypecheck.refuseLines(Self.refused), result.output)
    }
}

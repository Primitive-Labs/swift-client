import Foundation
import XCTest

/// `swiftc -typecheck` against the `JsBaoClient` module this test run built,
/// the vehicle `TypedQueryCompileHermeticTests` proved (#6270); shared by the
/// compile tests of #6583.
enum LibraryTypecheck {
    /// The directory holding `JsBaoClient.swiftmodule`, beside this test bundle.
    static func moduleDirectory(for bundleClass: AnyClass) -> URL? {
        let products = Bundle(for: bundleClass).bundleURL.deletingLastPathComponent()
        return [products, products.appendingPathComponent("Modules")]
            .first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("JsBaoClient.swiftmodule").path) }
    }

    /// `swiftc` with `arguments` (and the module paths and maps the package was built with), its status and output.
    static func swiftc(_ arguments: [String], for bundleClass: AnyClass, searchPaths: [URL] = []) throws -> (status: Int32, output: String) {
        let products = Bundle(for: bundleClass).bundleURL.deletingLastPathComponent()
        guard let modules = moduleDirectory(for: bundleClass) else {
            XCTFail("no JsBaoClient.swiftmodule in \(products.path); run the package's tests, which build it")
            return (-1, "")
        }
        var all = ["-swift-version", "6", "-parse-as-library", "-I", modules.path]
        for path in searchPaths { all += ["-I", path.path] }
        let include = products.appendingPathComponent("include")
        if FileManager.default.fileExists(atPath: include.path) { all += ["-I", include.path] }
        for map in moduleMaps(products) { all += ["-Xcc", "-fmodule-map-file=\(map.path)"] }
        let xcrun = URL(fileURLWithPath: "/usr/bin/xcrun")
        let (executable, prefix) = FileManager.default.isExecutableFile(atPath: xcrun.path)
            ? (xcrun, ["swiftc"]) : (URL(fileURLWithPath: "/usr/bin/env"), ["swiftc"])
        let process = Process()
        process.executableURL = executable
        process.arguments = prefix + all + arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// `swiftc -typecheck` over `files`.
    static func typecheck(_ files: [URL], for bundleClass: AnyClass, searchPaths: [URL] = []) throws -> (status: Int32, output: String) {
        try swiftc(["-typecheck"] + files.map(\.path), for: bundleClass, searchPaths: searchPaths)
    }

    /// The sorted, distinct lines of `file` an error falls on.
    static func errorLines(_ output: String, file: String) -> [Int] {
        diagnosticLines(": error:", output, file: file)
    }

    /// The sorted, distinct lines of `file` a warning falls on.
    static func warningLines(_ output: String, file: String) -> [Int] {
        diagnosticLines(": warning:", output, file: file)
    }

    private static func diagnosticLines(_ marker: String, _ output: String, file: String) -> [Int] {
        var lines = Set<Int>()
        for line in output.split(separator: "\n") {
            guard line.contains(marker), let range = line.range(of: "/\(file):") else { continue }
            if let number = Int(line[range.upperBound...].prefix { $0.isNumber }) { lines.insert(number) }
        }
        return lines.sorted()
    }

    /// The 1-based lines of `source` marked `// REFUSE`.
    static func refuseLines(_ source: String) -> [Int] { lines(of: source, marked: "// REFUSE") }

    /// The 1-based lines of `source` that end with `mark`.
    static func lines(of source: String, marked mark: String) -> [Int] {
        source.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            .filter { $0.element.hasSuffix(mark) }.map { $0.offset + 1 }
    }

    /// The C module maps the package's modules were built with.
    private static func moduleMaps(_ products: URL) -> [URL] {
        let fm = FileManager.default
        let generated = products.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Intermediates.noindex/GeneratedModuleMaps")
        var maps: [URL] = []
        if let names = try? fm.contentsOfDirectory(atPath: generated.path) {
            maps += names.filter { $0.hasSuffix(".modulemap") }.sorted().map { generated.appendingPathComponent($0) }
        }
        if let names = try? fm.contentsOfDirectory(atPath: products.path) {
            for name in names.sorted() where name.hasSuffix(".build") {
                let map = products.appendingPathComponent(name).appendingPathComponent("module.modulemap")
                if fm.fileExists(atPath: map.path) { maps.append(map) }
            }
        }
        return maps
    }

    /// A fresh scratch directory; the caller removes it.
    static func scratch(_ label: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: "\(label)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

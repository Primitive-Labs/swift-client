import Foundation
import XCTest

/// Reads a fixture the monorepo shares between clients from its
/// `tests/fixtures/` directory (#7028).
///
/// The published SwiftPM mirror ships the package without the repository's
/// `tests/`, so a test reading one of these skips there rather than failing.
/// Inside the monorepo a missing file is a failure, not a skip.
enum SharedFixtures {
    /// The repository root, derived from this file's own path.
    static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)   // …/swift-client/Tests/JsBaoClientTests/Helpers/<this file>
            .deletingLastPathComponent()  // Helpers
            .deletingLastPathComponent()  // JsBaoClientTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // swift-client
            .deletingLastPathComponent()  // repository root
    }

    /// The fixture's JSON, parsed. Throws `XCTSkip` when `root` has no
    /// `tests/fixtures/` directory.
    static func json(_ name: String, root: URL = repoRoot) throws -> Any {
        let directory = root.appendingPathComponent("tests/fixtures")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw XCTSkip("the repository's tests/fixtures/ is not present (published SwiftPM mirror); \(name) skipped")
        }
        let data = try Data(contentsOf: directory.appendingPathComponent(name))
        return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }
}

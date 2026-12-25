import XCTest

/// #7028 behavior 15 — every `NetworkSession.data` and `NetworkSession.bytes`
/// call in the Swift client's sources is listed here by file and enclosing
/// function, either as timed (it passes a `timing:`) or as exempt with the
/// reason it is not. A new call site, a call that changed kind, or a count
/// that moved fails the test: send the new call through the timing, or list it
/// with its reason. The JS client's counterpart is
/// `tests/unit/workflows/client-fetch-inventory-7027.test.ts`.
final class NetworkSessionInventoryHermeticTests: XCTestCase {

    enum Kind: Equatable {
        /// Every call passes `timing:`; the app-API prefix rule decides per request.
        case timed
        /// No call passes `timing:`, for the reason given.
        case exempt(String)
    }

    struct Entry {
        let file: String
        let function: String
        let count: Int
        let kind: Kind
    }

    static let inventory: [Entry] = [
        Entry(file: "Internal/HttpClient.swift", function: "fetchWithRefresh", count: 2, kind: .timed),
        Entry(file: "Internal/BlobManager.swift", function: "read", count: 1, kind: .timed),
        Entry(file: "Internal/BlobManager.swift", function: "readSessionAttachment", count: 1, kind: .timed),
        Entry(file: "Internal/BlobManager.swift", function: "fetchWhole", count: 1, kind: .timed),
        Entry(file: "Internal/BlobManager.swift", function: "fetchStreaming", count: 1, kind: .timed),
        Entry(file: "RecordLog/RecordLogClient.swift", function: "fetchRecordLogArtifact", count: 1, kind: .timed),
        Entry(file: "JsBaoClient.swift", function: "downloadRemoteUpdate", count: 1, kind: .timed),
        Entry(file: "Internal/AuthController.swift", function: "postToProxy", count: 1,
              kind: .exempt("the refresh proxy, on the app's own origin")),
        Entry(file: "Internal/AuthController.swift", function: "refreshViaProxy", count: 1,
              kind: .exempt("the refresh proxy, on the app's own origin")),
        Entry(file: "Internal/AuthController.swift", function: "postServerLogout", count: 1,
              kind: .exempt("the refresh proxy's logout, on the app's own origin")),
        Entry(file: "Internal/BackendResolver.swift", function: "readPolicy", count: 1,
              kind: .exempt("backend resolution, made before a client for the app exists")),
        Entry(file: "Internal/SignedUploadSender.swift", function: "upload", count: 1,
              kind: .exempt("a signed upload URL on the storage origin")),
        Entry(file: "JsBaoClient.swift", function: "exchangeOAuthCode", count: 1,
              kind: .exempt("a static call made with no client and before a session")),
        Entry(file: "JsBaoClient.swift", function: "postClientTimings", count: 1,
              kind: .exempt("the reporter's own post, which is never timed")),
        Entry(file: "JsBaoClient.swift", function: "performOutboundUpload", count: 1,
              kind: .exempt("a signed upload URL on the storage origin")),
    ]

    struct Site: Hashable {
        let file: String
        let function: String
    }

    struct Calls: Equatable {
        var count = 0
        var timed = 0
    }

    /// Every `NetworkSession.data(` / `NetworkSession.bytes(` call outside a
    /// comment, by file and the function or initializer declared last before it.
    static func scan(_ files: [(path: String, text: String)]) -> [Site: Calls] {
        let declaration = try! NSRegularExpression(pattern: #"\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)|\binit\s*[(<]"#)
        var sites: [Site: Calls] = [:]
        for (path, text) in files {
            var function = "(top level)"
            for line in text.components(separatedBy: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                let range = NSRange(line.startIndex..., in: line)
                if let match = declaration.matches(in: line, range: range).last {
                    if let name = Range(match.range(at: 1), in: line) {
                        function = String(line[name])
                    } else {
                        function = "init"
                    }
                }
                for call in ["NetworkSession.data(", "NetworkSession.bytes("] {
                    var search = line.startIndex
                    while let found = line.range(of: call, range: search..<line.endIndex) {
                        var calls = sites[Site(file: path, function: function), default: Calls()]
                        calls.count += 1
                        if line[found.upperBound...].contains("timing:") { calls.timed += 1 }
                        sites[Site(file: path, function: function)] = calls
                        search = found.upperBound
                    }
                }
            }
        }
        return sites
    }

    /// What is wrong with `sites` against `inventory`; empty when they agree.
    static func problems(_ sites: [Site: Calls], inventory: [Entry]) -> [String] {
        var problems: [String] = []
        var listed: Set<Site> = []
        for entry in inventory {
            let site = Site(file: entry.file, function: entry.function)
            listed.insert(site)
            guard let calls = sites[site] else {
                problems.append("\(entry.file) \(entry.function): listed but has no NetworkSession call")
                continue
            }
            if calls.count != entry.count {
                problems.append("\(entry.file) \(entry.function): \(calls.count) calls, the inventory says \(entry.count)")
            }
            switch entry.kind {
            case .timed where calls.timed != calls.count:
                problems.append("\(entry.file) \(entry.function): listed as timed, but \(calls.count - calls.timed) call(s) pass no timing")
            case .exempt where calls.timed != 0:
                problems.append("\(entry.file) \(entry.function): listed as exempt, but a call passes a timing")
            case .exempt(let reason) where reason.isEmpty:
                problems.append("\(entry.file) \(entry.function): an exemption needs its reason")
            default:
                break
            }
        }
        for (site, calls) in sites where !listed.contains(site) {
            problems.append("\(site.file) \(site.function): \(calls.count) NetworkSession call(s) not in the inventory — pass a timing, or list it exempt with a reason")
        }
        return problems.sorted()
    }

    private static var sourcesRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // JsBaoClientTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // swift-client
            .appendingPathComponent("Sources/JsBaoClient")
    }

    private func sources() throws -> [(path: String, text: String)] {
        let root = Self.sourcesRoot
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            XCTFail("cannot list \(root.path)")
            return []
        }
        var files: [(String, String)] = []
        for case let url as URL in walker where url.pathExtension == "swift" {
            let relative = String(url.standardizedFileURL.path.dropFirst(root.standardizedFileURL.path.count + 1))
            files.append((relative, try String(contentsOf: url, encoding: .utf8)))
        }
        XCTAssertGreaterThan(files.count, 50, "the source walk looks broken")
        return files
    }

    func testEveryCallSiteIsTimedOrExemptWithAReason() throws {
        let sites = Self.scan(try sources())
        XCTAssertGreaterThanOrEqual(sites.count, Self.inventory.count, "the scan looks broken: \(sites)")
        let problems = Self.problems(sites, inventory: Self.inventory)
        XCTAssertEqual(problems, [], problems.joined(separator: "\n"))
    }

    func testAPlantedUnlistedCallSiteFails() throws {
        let planted = """
        struct Planted {
            func sneak(_ request: URLRequest) async throws {
                _ = try await NetworkSession.data(for: request)
            }
        }
        """
        let problems = Self.problems(Self.scan(try sources() + [("Internal/Planted.swift", planted)]), inventory: Self.inventory)
        XCTAssertEqual(problems.count, 1, problems.joined(separator: "\n"))
        XCTAssertTrue(problems.first?.contains("Internal/Planted.swift sneak") ?? false, problems.joined(separator: "\n"))
    }

    func testAChangedCountOrKindFails() throws {
        var files = try sources()
        let index = try XCTUnwrap(files.firstIndex { $0.path == "Internal/HttpClient.swift" })
        files[index].text = files[index].text.replacingOccurrences(
            of: "func fetchWithRefresh(",
            with: "func fetchWithRefresh(\n_ = try? await NetworkSession.data(for: URLRequest(url: URL(string: \"x:\")!))\nfunc fetchWithRefreshMarker("
        )
        let moved = Self.problems(Self.scan(files), inventory: Self.inventory)
        XCTAssertTrue(moved.contains { $0.contains("fetchWithRefresh: 1 calls") || $0.contains("pass no timing") }, moved.joined(separator: "\n"))

        let untimed = """
        func fetchWithRefresh() async throws {
            _ = try await NetworkSession.data(for: request, using: session, timing: timing)
            _ = try await NetworkSession.data(for: request, using: session)
        }
        """
        let sites = Self.scan([("Internal/HttpClient.swift", untimed)])
        let problems = Self.problems(sites, inventory: Self.inventory.filter { $0.file == "Internal/HttpClient.swift" })
        XCTAssertEqual(problems, ["Internal/HttpClient.swift fetchWithRefresh: listed as timed, but 1 call(s) pass no timing"])
    }
}

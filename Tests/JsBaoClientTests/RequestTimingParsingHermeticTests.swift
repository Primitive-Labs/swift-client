import XCTest
@testable import JsBaoClient

/// #7028 behaviors 3 to 6 and 8, edge cases E3, E4 and E12 — the Swift
/// client's `Server-Timing`, `CF-Ray` and route parsing answer the JS client's
/// shared vectors (`tests/fixtures/request-timing-vectors-7028.json`), its
/// histogram puts every bound of `tests/fixtures/perf-histogram-v1.json` where
/// the server does, and `requestTiming` is an event with a payload type.
final class RequestTimingParsingHermeticTests: XCTestCase {

    private func vectors() throws -> [String: Any] {
        try XCTUnwrap(SharedFixtures.json("request-timing-vectors-7028.json") as? [String: Any])
    }

    private func entries(_ key: String) throws -> [[String: Any]] {
        let list = try XCTUnwrap(try vectors()[key] as? [[String: Any]], key)
        XCTAssertGreaterThan(list.count, 8, "the \(key) vectors look empty")
        return list
    }

    private static func string(_ value: Any?) -> String? { value as? String }

    // MARK: - Behavior 4, E4

    func testParseServerTimingAnswersEverySharedVector() throws {
        for entry in try entries("serverTiming") {
            let header = Self.string(entry["header"])
            let expected: [String: Double]? = (entry["expect"] as? [String: NSNumber])?.mapValues(\.doubleValue)
            XCTAssertEqual(parseServerTiming(header), expected, "header \(header ?? "nil")")
        }
    }

    func testServerTimingEdgeCases() {
        XCTAssertEqual(parseServerTiming(#"total;dur=10, cache;desc="hit, warm";dur=2, total;dur=99"#), ["total": 10, "cache": 2])
        XCTAssertEqual(parseServerTiming("db;dur=4, nodur;desc=x"), ["db": 4])
        XCTAssertEqual(parseServerTiming("db;dur=4")?["total"], nil, "no total entry")
        XCTAssertNil(parseServerTiming(nil))
    }

    // MARK: - Behavior 5

    func testRayIdAnswersEverySharedVector() throws {
        for entry in try entries("rayId") {
            let header = Self.string(entry["header"])
            XCTAssertEqual(rayId(of: header), Self.string(entry["expect"]), "header \(header ?? "nil")")
        }
    }

    // MARK: - Behavior 6, E3

    func testClientRouteAnswersEverySharedVector() throws {
        for entry in try entries("routes") {
            let path = try XCTUnwrap(Self.string(entry["path"]))
            XCTAssertEqual(clientRoute(of: path), Self.string(entry["expect"]), "path \(path)")
        }
    }

    func testRouteEdgeCases() {
        XCTAssertEqual(clientRoute(of: "/files/a%20b"), "/files/:id")
        XCTAssertEqual(clientRoute(of: "/café/x"), "/:id/x")
        XCTAssertEqual(clientRoute(of: "/" + String(repeating: "ab/", count: 60)), "(other)")
        XCTAssertEqual(clientRoute(of: ""), "/")
    }

    // MARK: - Behavior 8

    func testHistogramBucketsMatchTheSharedFixture() throws {
        let fixture = try XCTUnwrap(SharedFixtures.json("perf-histogram-v1.json") as? [String: Any])
        XCTAssertEqual(perfHistogramVersion, 1)
        XCTAssertEqual((fixture["version"] as? NSNumber)?.intValue, perfHistogramVersion)
        XCTAssertEqual(perfHistogramBucketCount, 43)
        XCTAssertEqual((fixture["bucketCount"] as? NSNumber)?.intValue, perfHistogramBucketCount)
        let bounds = try XCTUnwrap(fixture["lowerBounds"] as? [NSNumber]).map(\.doubleValue)
        XCTAssertEqual(perfHistogramLowerBounds, bounds)
        for (index, bound) in bounds.enumerated() {
            XCTAssertEqual(perfHistogramBucket(bound), index + 1, "the bucket that starts at \(bound)")
            XCTAssertEqual(perfHistogramBucket(bound.nextDown), index, "just under \(bound)")
        }
        for pair in try XCTUnwrap(fixture["cases"] as? [[NSNumber]]) {
            XCTAssertEqual(perfHistogramBucket(pair[0].doubleValue), pair[1].intValue, "\(pair[0])")
        }
        XCTAssertEqual(perfHistogramBucket(.nan), 0)
        XCTAssertEqual(perfHistogramBucket(-1), 0)
        XCTAssertEqual(perfHistogramBucket(.infinity), 42)
    }

    // MARK: - Behavior 3

    func testRequestTimingIsTheLastEventWithItsPayload() throws {
        XCTAssertEqual(JsBaoEvent(rawValue: "requestTiming"), .requestTiming)
        XCTAssertEqual(RequestTimingEvent.eventKey, .requestTiming)
        XCTAssertTrue(allJsBaoEventPayloadTypes.contains { $0 == RequestTimingEvent.self })
        XCTAssertFalse(swiftOnlyJsBaoEventKeys.contains("requestTiming"), "the JS client has the key too")

        let source = try String(
            contentsOf: SharedFixtures.repoRoot.appendingPathComponent("swift-client/Sources/JsBaoClient/Types/Events.swift"),
            encoding: .utf8
        )
        let start = try XCTUnwrap(source.range(of: "public enum JsBaoEvent: String"))
        let end = try XCTUnwrap(source[start.upperBound...].range(of: "\n}\n"))
        let cases = source[start.upperBound..<end.lowerBound]
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("case ") }
        // Appended after the 63 cases that came before it, so no earlier
        // ordinal moved; cases appended after it (#6886 on) leave this true.
        // One of those 63, `db3UnsentWritesDropped`, was removed with the
        // per-user record-log stores (#7212), so 62 precede it now.
        XCTAssertEqual(cases.firstIndex(of: "case requestTiming"), 62, "appended after the enum's earlier cases")
        XCTAssertEqual(cases.firstIndex(of: "case requestTiming"), cases.firstIndex { $0.hasPrefix("case db3WriteDeadline ") }.map { $0 + 1 }, "right after the case before it")
        XCTAssertEqual(cases.filter { $0 == "case requestTiming" }.count, 1)
    }

    func testRequestTimingEventCarriesTheJsFields() {
        let event = RequestTimingEvent(
            transport: .http, method: "GET", path: "/me", route: "/me", durationMs: 12, status: 200, ok: true,
            serverMs: 5, networkMs: 7, serverTiming: ["total": 5], requestId: "a6827188fda82c39", slow: false
        )
        XCTAssertEqual(event.transport.rawValue, "http")
        XCTAssertEqual(RequestTimingTransport.ws.rawValue, "ws")
        XCTAssertEqual(event.networkMs, 7)
    }

    // MARK: - E12

    func testAFixtureReaderSkipsWithoutTheRepositoryFixtures() throws {
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent("no-fixtures-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        XCTAssertThrowsError(try SharedFixtures.json("request-timing-vectors-7028.json", root: empty)) { error in
            XCTAssertTrue(error is XCTSkip, "a missing fixtures directory skips: \(error)")
        }
    }
}

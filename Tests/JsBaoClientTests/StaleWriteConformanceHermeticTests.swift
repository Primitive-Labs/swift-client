import XCTest
@testable import JsBaoClient

/// #6919 (project `db3-stale-offline-writes`, phase 4): the stale-write
/// conformance suite's Swift scripted runner and its self-test.
///
/// - Behavior 10: every scenario of `scripted.json` runs, in one test
///   method, on the Swift session over a real SQLite file with the room's
///   frames fed; each failure is reported under its scenario's name and the
///   others still run; the run fails unless the number run equals the file's
///   count. A missing fixture file fails the load.
/// - Behavior 12: the comparison reports a failure for every scenario of
///   `selftest/failing.json` but the first, and judges every case of
///   `selftest/live-rows.json` as it says.
/// - Behavior 13 (Swift scripted half): the runner implements exactly the
///   header's vocabulary.
///
/// The scenarios are data in `tests/fixtures/stale-writes-conformance/`;
/// this file names none of them. The runner's `kill` is the session's
/// ``RecordLogSession/killForTest()``, whose isolation
/// `StaleWriteCrashHermeticTests` proves. No socket and no HTTP request: the
/// session's connection is the runner's own, and there is no client.
final class StaleWriteConformanceHermeticTests: XCTestCase {
    private var directories: [String] = []

    override func tearDown() {
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        super.tearDown()
    }

    /// A fresh SQLite file: the device of one scenario.
    private func device() throws -> String {
        let directory = NSTemporaryDirectory() + "/stale-conformance-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        return directory + "/store.sqlite"
    }

    /// Run `scenario`; the failure it reports, or `nil` when it holds.
    private func run(_ file: JSONValue, _ scenario: JSONValue, patience: TimeInterval = 2) async throws -> Error? {
        let runner = StaleConformanceScriptedRunner(file: file, scenario: scenario, path: try device(), patience: patience)
        do {
            try await runner.run()
            return nil
        } catch {
            return error
        }
    }

    private static func strings(_ value: JSONValue?) -> [String] { (value?.arrayValue ?? []).compactMap(\.stringValue) }

    // MARK: - Behavior 10

    func testEveryScenarioOfScriptedJsonRunsOnTheSwiftSession() async throws {
        let file = try StaleConformance.load("scripted.json")
        let scenarios = StaleConformance.scenarios(file)
        XCTAssertGreaterThan(scenarios.count, 0)
        let only = ProcessInfo.processInfo.environment["STALE_CONFORMANCE_ONLY"]
        var ran = 0
        let started = Date()
        for scenario in scenarios {
            let name = scenario["name"]?.stringValue ?? "?"
            if let only, !only.isEmpty, !name.contains(only) { continue }
            let began = Date()
            if let failure = try await run(file, scenario) { XCTFail("\(failure)") }
            ran += 1
            print("[stale-conformance] scripted \(String(format: "%.2f", Date().timeIntervalSince(began))) s: \(name)")
        }
        print("[stale-conformance] scripted runner: \(ran) scenario(s) in \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
        XCTAssertNil(StaleConformance.countProblem(ran: ran, total: scenarios.count, only: only))
    }

    func testAFilteredOrShortRunDoesNotCount() {
        XCTAssertNotNil(StaleConformance.countProblem(ran: 3, total: 3, only: "one scenario"))
        XCTAssertEqual(StaleConformance.countProblem(ran: 2, total: 3, only: nil), "ran 2 of the file's 3 scenarios")
        XCTAssertNil(StaleConformance.countProblem(ran: 3, total: 3, only: nil))
    }

    func testAMissingFixtureFileFailsTheLoad() {
        XCTAssertThrowsError(try StaleConformance.load("no-such-file.json"))
    }

    // MARK: - Behavior 13 (the scripted half)

    func testTheRunnerImplementsExactlyTheScriptedVocabulary() throws {
        let file = try StaleConformance.load("scripted.json")
        XCTAssertEqual(StaleConformance.scriptedSteps.sorted(), Self.strings(file["vocabulary"]?["steps"]).sorted())
        XCTAssertEqual(StaleConformance.scriptedExpectations.sorted(), Self.strings(file["vocabulary"]?["expectations"]).sorted())
    }

    // MARK: - Behavior 12

    func testTheSelfTestsBaseScenarioHolds() async throws {
        let file = try StaleConformance.load("selftest/failing.json")
        let base = try XCTUnwrap(StaleConformance.scenarios(file).first)
        if let failure = try await run(file, base) { XCTFail("\(failure)") }
    }

    func testEveryWrongScenarioOfTheSelfTestIsReportedAsFailedNamingTheScenarioTheStepAndThePath() async throws {
        let file = try StaleConformance.load("selftest/failing.json")
        let wrong = Array(StaleConformance.scenarios(file).dropFirst())
        XCTAssertGreaterThanOrEqual(wrong.count, 8)
        for scenario in wrong {
            let name = scenario["name"]?.stringValue ?? "?"
            let steps = scenario["steps"]?.arrayValue ?? []
            let error = try await run(file, scenario, patience: 0.4)
            guard let failure = error as? StaleConformance.Failure else {
                XCTFail("\(name): expected a conformance failure, got \(String(describing: error))")
                continue
            }
            XCTAssertEqual(failure.scenario, name)
            XCTAssertEqual(failure.step, steps.count - 1, name)
            XCTAssertEqual(failure.kind, "expect", name)
            XCTAssertTrue(failure.description.hasPrefix("scenario \"\(name)\" step \(failure.step)"), name)
            if name.hasPrefix("wrong "), let kind = name.split(separator: " ").last {
                XCTAssertTrue(failure.detail.hasPrefix(String(kind)), "\(name): \(failure.detail)")
            } else {
                XCTAssertTrue(
                    failure.detail.contains("was reported as") || failure.detail.contains("reported here as"),
                    "\(name): \(failure.detail)"
                )
            }
        }
    }

    func testLiveRowsAreJudgedAsTheSelfTestSays() throws {
        let file = try StaleConformance.load("selftest/live-rows.json")
        let sets = StaleConformance.sets(file)
        let cases = file["cases"]?.arrayValue ?? []
        XCTAssertGreaterThan(cases.count, 0)
        for c in cases {
            let problems = StaleConformance.matchLiveRows(
                c["rows"] ?? .null, device: c["device"]?.objectValue ?? [:], room: c["room"]?.objectValue ?? [:], sets: sets
            )
            let name = c["name"]?.stringValue ?? "?"
            if c["holds"]?.boolValue == true {
                XCTAssertEqual(problems, [], name)
            } else {
                XCTAssertFalse(problems.isEmpty, name)
            }
        }
    }

    func testValuesCompareByTheSuitesRules() {
        func problems(_ want: JSONValue, _ got: JSONValue) -> [String] {
            var out: [String] = []
            StaleConformance.match(want, got, "row", &out, sets: ["tags"])
            return out
        }
        XCTAssertEqual(problems(["g": nil], [:]), [])
        XCTAssertEqual(problems(["g": nil], ["g": nil]), [])
        XCTAssertNotEqual(problems(["g": nil], ["g": "x"]), [])
        XCTAssertEqual(problems(["n": 2], ["n": 2.0]), [])
        XCTAssertNotEqual(problems(["n": 2], ["n": "2"]), [])
        XCTAssertEqual(problems(["tags": ["b", "a"]], ["tags": ["a", "b"]]), [])
        XCTAssertNotEqual(problems(["tags": ["a"]], ["tags": ["a", "b"]]), [])
        XCTAssertEqual(problems(["f": "x"], ["f": "x", "g": "not listed"]), [])
        // A guard's clauses are judged together: in any order, but each one.
        XCTAssertEqual(problems(["$and": [["f": "a"], ["g": "b"]]], ["$and": [["g": "b"], ["f": "a"]]]), [])
        XCTAssertNotEqual(problems(["$and": [["f": "a"], ["g": "b"]]], ["$and": [["g": "b"], ["f": "c"]]]), [])
        XCTAssertNotEqual(problems(["$and": [["f": "a"], ["g": "b"]]], ["$and": [["f": "a"]]]), [])
        XCTAssertNotEqual(problems(["list": [["f": "a"], ["g": "b"]]], ["list": [["g": "b"], ["f": "a"]]]), [], "only $and is unordered")
    }

    func testSentIgnoresExactlyTheHeadersVolatileFields() async throws {
        let file = try StaleConformance.load("scripted.json")
        let withSent = try XCTUnwrap(StaleConformance.scenarios(file).first { scenario in
            (scenario["steps"]?.arrayValue ?? []).contains { ($0["sent"]?.arrayValue?.count ?? 0) > 0 }
        })
        if let failure = try await run(file, withSent) { XCTFail("\(failure)") }
        guard case .object(var strict) = file else { return XCTFail("the file is not an object") }
        strict["volatile"] = .array([])
        let failure = try await run(.object(strict), withSent, patience: 0.4) as? StaleConformance.Failure
        let detail = try XCTUnwrap(failure?.detail)
        XCTAssertNotNil(detail.range(of: #"sent\[\d+\]\.(e|k): not expected"#, options: .regularExpression), detail)
    }
}

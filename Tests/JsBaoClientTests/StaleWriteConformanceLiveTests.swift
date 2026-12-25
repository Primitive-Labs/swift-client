import XCTest
@testable import JsBaoClient

/// #6919 (project `db3-stale-offline-writes`, phase 4): the stale-write
/// conformance suite's Swift live runner.
///
/// - Behavior 11: every scenario of `live.json` runs, in one test method,
///   through the Swift client's public API against the real room on the dev
///   server; one test app for the class, a new db3 and new client stores
///   per scenario. Each failure is reported under its scenario's name and the
///   others still run; the run fails unless the number run equals the file's
///   count.
/// - Behavior 13 (Swift live half): the runner implements exactly the
///   header's vocabulary.
///
/// The scenarios are data in `tests/fixtures/stale-writes-conformance/`;
/// this file names none of them.
@available(*, deprecated)
final class StaleWriteConformanceLiveTests: XCTestCase {
    private var ctx: TestContext!

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
    }

    override func tearDown() async throws {
        await ctx?.cleanup()
    }

    func testTheRunnerImplementsExactlyTheLiveVocabulary() throws {
        let file = try StaleConformance.load("live.json")
        XCTAssertEqual(StaleConformance.liveSteps.sorted(), (file["vocabulary"]?["steps"]?.arrayValue ?? []).compactMap(\.stringValue).sorted())
        XCTAssertEqual(
            StaleConformance.liveExpectations.sorted(), (file["vocabulary"]?["expectations"]?.arrayValue ?? []).compactMap(\.stringValue).sorted()
        )
    }

    func testEveryScenarioOfLiveJsonRunsAgainstTheRealRoom() async throws {
        let file = try StaleConformance.load("live.json")
        let scenarios = StaleConformance.scenarios(file)
        XCTAssertGreaterThan(scenarios.count, 0)
        let only = ProcessInfo.processInfo.environment["STALE_CONFORMANCE_ONLY"]
        let app = try await ctx.createTestApp(name: "swift-stale-conformance")
        var ran = 0
        let started = Date()
        for scenario in scenarios {
            let name = scenario["name"]?.stringValue ?? "?"
            if let only, !only.isEmpty, !name.contains(only) { continue }
            let began = Date()
            // A new db3 and new client stores per scenario, in the class's one app.
            let live = try RecordLogLiveApp(ctx: ctx, app: app)
            do {
                try await StaleConformanceLiveRunner(live: live, file: file, scenario: scenario).run()
            } catch {
                XCTFail("\(error)")
            }
            await live.destroy()
            ran += 1
            print("[stale-conformance] live \(String(format: "%.1f", Date().timeIntervalSince(began))) s: \(name)")
        }
        print("[stale-conformance] live runner: \(ran) scenario(s) in \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
        XCTAssertNil(StaleConformance.countProblem(ran: ran, total: scenarios.count, only: only))
    }
}

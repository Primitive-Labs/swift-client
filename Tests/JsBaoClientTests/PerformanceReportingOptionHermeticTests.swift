import XCTest
@testable import JsBaoClient

/// #7028 behaviors 1 and 2 — the `performanceReporting` option: off by
/// default, `.on`, `true`, `.on(slowThresholdMs:sampleRate:)` and `false`, and
/// the values it refuses (project `app-performance-monitoring`, phase 5).
final class PerformanceReportingOptionHermeticTests: XCTestCase {

    private func options(_ reporting: PerformanceReporting? = nil) -> JsBaoClientOptions {
        if let reporting {
            return JsBaoClientOptions(apiUrl: "http://127.0.0.1:9", wsUrl: "ws://127.0.0.1:9", appId: "a", performanceReporting: reporting)
        }
        return JsBaoClientOptions(apiUrl: "http://127.0.0.1:9", wsUrl: "ws://127.0.0.1:9", appId: "a")
    }

    // MARK: - Behavior 1

    func testWithNoOptionReportingIsOff() throws {
        let options = options()
        XCTAssertEqual(options.performanceReporting, .off)
        let settings = try options.performanceReporting.resolved()
        XCTAssertFalse(settings.enabled)
        XCTAssertEqual(settings.slowThresholdMs, 500)
        XCTAssertEqual(settings.sampleRate, 0.01)
    }

    func testOnAndTrueResolveToTheDefaults() throws {
        let literal: PerformanceReporting = true
        for reporting in [PerformanceReporting.on, literal, .on()] {
            let settings = try options(reporting).performanceReporting.resolved()
            XCTAssertEqual(settings, PerformanceReportingSettings(enabled: true, slowThresholdMs: 500, sampleRate: 0.01))
        }
    }

    func testOnWithValuesResolvesToThem() throws {
        let settings = try options(.on(slowThresholdMs: 800, sampleRate: 0.1)).performanceReporting.resolved()
        XCTAssertEqual(settings, PerformanceReportingSettings(enabled: true, slowThresholdMs: 800, sampleRate: 0.1))
    }

    func testFalseIsOff() throws {
        let literal: PerformanceReporting = false
        XCTAssertEqual(literal, .off)
        XCTAssertFalse(try options(literal).performanceReporting.resolved().enabled)
    }

    // MARK: - Behavior 2

    func testRefusesAThresholdThatIsNotAPositiveFiniteNumber() {
        for value in [0, -1, Double.nan, Double.infinity, -Double.infinity] {
            XCTAssertThrowsError(try PerformanceReporting.on(slowThresholdMs: value).resolved(), "\(value)") { error in
                let jsBao = error as? JsBaoError
                XCTAssertEqual(jsBao?.code, .invalidArgument, "\(value)")
                XCTAssertTrue(jsBao?.message.contains("slowThresholdMs") ?? false, jsBao?.message ?? "")
                XCTAssertTrue(jsBao?.message.contains(String(describing: value)) ?? false, jsBao?.message ?? "")
            }
        }
    }

    func testRefusesASampleRateThatIsNotTheReciprocalOfAWholeNumber() {
        for value in [0, 1.5, 0.3, 0.00001, -0.5, Double.nan] {
            XCTAssertThrowsError(try PerformanceReporting.on(sampleRate: value).resolved(), "\(value)") { error in
                let jsBao = error as? JsBaoError
                XCTAssertEqual(jsBao?.code, .invalidArgument, "\(value)")
                XCTAssertTrue(jsBao?.message.contains("sampleRate") ?? false, jsBao?.message ?? "")
                XCTAssertTrue(jsBao?.message.contains(String(describing: value)) ?? false, jsBao?.message ?? "")
            }
        }
    }

    func testAcceptsTheReciprocalsOfWholeNumbers() throws {
        for value in [1, 0.5, 0.1, 0.01, 0.001, 0.0001] {
            XCTAssertEqual(try PerformanceReporting.on(sampleRate: value).resolved().sampleRate, value, "\(value)")
        }
    }

    func testOffIsNeverRefused() throws {
        XCTAssertFalse(try PerformanceReporting.off.resolved().enabled)
    }
}

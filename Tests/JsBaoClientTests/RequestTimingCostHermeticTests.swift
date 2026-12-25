import XCTest
@testable import JsBaoClient

/// #7028 behavior 39 — what timing one call costs with reporting off: making
/// the probe, finishing it with a response that carries `Server-Timing` and
/// `CF-Ray`, and building and emitting the event, measured over 10,000
/// iterations with no network. The median and p95 are printed as a
/// `[perf-cost]` line; a median over 0.05 ms is a finding for the project
/// log, not a failure. The bound asserted here only catches a gross
/// regression.
final class RequestTimingCostHermeticTests: XCTestCase {

    func testTheProbesOwnWorkIsMeasured() throws {
        let emitter = EventEmitter(logger: Logger(level: .error))
        let timer = RequestTimer(apiUrl: "https://api.example", appId: "cost-app", slowThresholdMs: 500) { event, _ in
            emitter.emit(event)
        }
        let url = URL(string: "https://api.example/app/cost-app/api/db3/01JX7027C11ENT000000000000/records?limit=5")!
        let request = URLRequest(url: url)
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
            "Server-Timing": "dynamo;dur=12.5, r2;dur=3, total;dur=45.25",
            "CF-Ray": "a6827188fda82c39-SJC",
        ]))
        let mark = ReportingSessionMark(epoch: 1, signedIn: true)

        var samples: [Double] = []
        samples.reserveCapacity(10_000)
        let clock = ContinuousClock()
        for _ in 0..<10_000 {
            let started = clock.now
            let probe = timer.probe(for: request, mark: mark)
            probe?.finish(response: response)
            samples.append(RequestTimingHttpHermeticTests.ms(clock.now - started))
        }
        samples.sort()
        let median = samples[samples.count / 2]
        let p95 = samples[Int(Double(samples.count) * 0.95)]
        let finding = median > 0.05 ? " FINDING: over the 0.05 ms line" : ""
        print(String(format: "[perf-cost] #7028 timing one call with reporting off: median %.4f ms, p95 %.4f ms over %d iterations%@",
                     median, p95, samples.count, finding))
        XCTAssertLessThan(median, 1.0, "timing one call costs more than a millisecond")
    }
}

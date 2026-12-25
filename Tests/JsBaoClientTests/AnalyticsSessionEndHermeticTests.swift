import XCTest
@testable import JsBaoClient

/// #7619 — `session_end` is filed under the feature the JS client uses, so one
/// `--feature session` filter finds session ends from every client.
final class AnalyticsSessionEndHermeticTests: XCTestCase {

    /// The events the queue logged, in order; appended from the queue's actor.
    private final class EventBox: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [[String: JSONValue]] = []
        func append(_ event: [String: JSONValue]) { lock.withLock { events.append(event) } }
        func named(_ action: String) -> [[String: JSONValue]] {
            lock.withLock { events.filter { $0["action"]?.stringValue == action } }
        }
    }

    func testSessionEndIsLoggedOnceUnderTheSessionFeature() async throws {
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: "http://127.0.0.1:1",
            wsUrl: "ws://127.0.0.1:1",
            appId: "session-end-7619",
            token: makeTestJwt(userId: "user-a"),
            logLevel: .none,
            storageConfig: .memory,
            autoNetwork: false
        ))
        let box = EventBox()
        await client.analyticsQueue.setOnEventLogged { box.append($0) }

        await client.destroy()
        await client.destroy()

        let ends = box.named("session_end")
        XCTAssertEqual(ends.count, 1)
        XCTAssertEqual(ends.first?["feature"]?.stringValue, "session")
    }
}

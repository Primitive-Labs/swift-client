import XCTest
@testable import JsBaoClient

/// #6679 behavior 31 — the write deadline on a live Swift client, against the
/// dev server: the twin of the JS client's `db3-write-deadline-6679` suite.
///
/// A copy that subscribed and went offline reports a deadline between
/// `subscribed + window - margin - 1 minute` and `now + window`, where the
/// window is the app's as the room resolved it; back online and subscribed
/// again, once live, it reports none.
@available(*, deprecated)
final class Db3WriteDeadlineLiveTests: XCTestCase {

    private var ctx: TestContext!
    private var live: RecordLogLiveApp!

    private static let note = PrimitiveSchema(
        name: "Note", fields: ["id": FieldDescriptor(type: .id), "title": FieldDescriptor(type: .string)]
    )

    private static let minute: TimeInterval = 60
    private static let margin: TimeInterval = 10 * minute

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        let app = try await ctx.createTestApp(name: "swift-db3-write-deadline-6679")
        live = try RecordLogLiveApp(ctx: ctx, app: app)
    }

    override func tearDown() async throws {
        await live?.destroy()
        await ctx?.cleanup()
    }

    func testACopyOfflineReportsTheServersDeadlineAndNoneOnceLiveAgain() async throws {
        let id = try await live.db3Written(2, model: "Note")
        let x = try await live.client("x", models: [Self.note])
        let before = Date()
        let handle = try x.db3.subscribe(id)
        try await handle.ready()
        // The deadline is stored while live, and not reported then.
        let stored = try await eventuallyValue(timeout: 15, description: "a stored deadline") { () -> Int64? in
            try self.live.binding(x, id).refreshMarks().writeUntil
        }
        let liveState = try await x.db3.state(id)
        XCTAssertEqual(liveState.phase, .live)
        XCTAssertNil(liveState.offlineWrites)
        let room = try await live.route(id, "state")
        let windowDays = try XCTUnwrap((room["writeWindow"] as? [String: Any])?["windowDays"] as? Double, "\(room)")
        let window = windowDays * 24 * 60 * Self.minute

        x.setNetworkMode(.offline)
        let offline = try await eventuallyValue(timeout: 15, description: "the deadline reported offline") { () -> Db3OfflineWrites? in
            try await x.db3.state(id).offlineWrites
        }
        XCTAssertEqual(offline.deadline, Date(timeIntervalSince1970: Double(stored) / 1000))
        XCTAssertFalse(offline.expired)
        XCTAssertGreaterThanOrEqual(offline.deadline, before.addingTimeInterval(window - Self.margin - Self.minute))
        XCTAssertLessThanOrEqual(offline.deadline, Date().addingTimeInterval(window))
        let listed = try await x.db3.stored().first { $0.id == id }
        XCTAssertEqual(listed?.offlineWrites, offline)

        x.setNetworkMode(.online)
        handle.dispose()
        try await eventually(timeout: 15, description: "\(id) to be unsubscribed") {
            let state = try await x.db3.state(id)
            return !state.subscribed && state.phase == .idle
        }
        let again = try x.db3.subscribe(id)
        try await again.ready()
        let back = try await eventuallyValue(timeout: 30, description: "live with no deadline reported") { () -> Db3State? in
            let state = try await x.db3.state(id)
            return state.phase == .live && state.offlineWrites == nil ? state : nil
        }
        XCTAssertNil(back.offlineWrites)
        again.dispose()
    }
}

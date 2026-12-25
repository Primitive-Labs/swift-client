import XCTest
@testable import JsBaoClient

/// #6693 (live) — when the server refuses a local-first `client.db3.create`,
/// a `ready()` waiting on that db3, and one called after the refusal, throws
/// the refusal's code with the db3 id in its details, promptly, instead of
/// waiting out its budget as `DB3_READY_TIMEOUT`. The app's
/// `untypedDb3Create` is `"admins"` and the caller is a member, so the
/// untyped create is refused `DB3_CREATE_ROLE_REQUIRED`.
final class Db3CreateRefusedReadyLiveTests: XCTestCase {

    private var ctx: TestContext!
    private var live: RecordLogLiveApp!

    private static let note = PrimitiveSchema(
        name: "Note", fields: ["id": FieldDescriptor(type: .id), "title": FieldDescriptor(type: .string)]
    )

    /// Far longer than a refusal takes to arrive, so a ready that throws within
    /// it heard the refusal rather than its own budget.
    private static let readyTimeout: TimeInterval = 20

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        let app = try await ctx.createTestApp(name: "swift-db3-create-refused-ready-6693")
        live = try RecordLogLiveApp(ctx: ctx, app: app)
        _ = try await ctx.appRequest(
            method: "PUT", appId: live.app.appId, path: "/settings",
            body: ["untypedDb3Create": "admins"], jwt: live.app.consoleJWT
        )
    }

    override func tearDown() async throws {
        await live?.destroy()
        await ctx?.cleanup()
    }

    /// The error `ready()` threw, with how long it took.
    private func readyFailure(_ subscription: Db3Subscription) async -> (Error?, TimeInterval) {
        let started = Date()
        do {
            try await subscription.ready()
            return (nil, Date().timeIntervalSince(started))
        } catch {
            return (error, Date().timeIntervalSince(started))
        }
    }

    private func assertRefusal(_ error: Error?, db3Id: String, elapsed: TimeInterval, _ label: String) {
        guard let error else { return XCTFail("\(label): ready() returned for a db3 whose create was refused") }
        guard let typed = error as? JsBaoError else { return XCTFail("\(label): ready() threw \(error), not a JsBaoError") }
        XCTAssertEqual(typed.code.rawValue, JsBaoErrorCode.db3CreateRoleRequired.rawValue, "\(label): \(typed.message)")
        XCTAssertEqual(typed.details?["db3Id"], .string(db3Id), label)
        XCTAssertLessThan(elapsed, Self.readyTimeout / 2, "\(label): ready() did not throw promptly")
    }

    func testReadyThrowsTheServersRefusalOfALocalFirstCreate() async throws {
        let member = try await ctx.createTestUser(appId: live.app.appId, role: "member")
        let client = try await live.client("member", models: [Self.note], token: member.jwt)
        let failed = LockedBox<[Db3CreateFailedEvent]>([])
        let listener = client.eventEmitter.subscribe(Db3CreateFailedEvent.self) { event in failed.withValue { $0.append(event) } }
        defer { listener.cancel() }

        let info = try await client.db3.create(title: "Loader")
        let waiting = try client.db3.subscribe(info.id, options: Db3SubscribeOptions(readyTimeout: Self.readyTimeout))
        defer { waiting.dispose() }
        let (first, firstElapsed) = await readyFailure(waiting)
        assertRefusal(first, db3Id: info.id, elapsed: firstElapsed, "the ready waiting on the create")

        // Subscribed once the refusal is known: its ready throws it too.
        try await eventually(timeout: 15, description: "Db3CreateFailedEvent") { failed.value.contains { $0.id == info.id } }
        let later = try client.db3.subscribe(info.id, options: Db3SubscribeOptions(readyTimeout: Self.readyTimeout))
        defer { later.dispose() }
        let (second, secondElapsed) = await readyFailure(later)
        assertRefusal(second, db3Id: info.id, elapsed: secondElapsed, "a ready called after the refusal")
    }
}

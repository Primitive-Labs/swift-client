import XCTest
@testable import JsBaoClient

/// #6884 behavior 58 — Swift `client.db3.changes(_:)` against the dev server.
///
/// A member's first call starts the app's directory build and answers the
/// `building` resync as a page. Once the directory is built, the first call
/// (no `since`) pages the member's current state: the db3 shared with them is
/// a `.current` item and the app-wide grant a `.current` source. After a
/// rename of the app-access db3, the call with the handed-back `since`
/// returns the app-wide source as `.modified`, and passing that source's
/// container back lists the renamed db3. Local only: it drives the
/// directory through the dev server's probe.
final class Db3ChangesLiveTests: XCTestCase {

    private var ctx: TestContext!
    private var live: RecordLogLiveApp!

    private static let note = PrimitiveSchema(
        name: "Note", fields: ["id": FieldDescriptor(type: .id), "title": FieldDescriptor(type: .string)]
    )

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        let app = try await ctx.createTestApp(name: "swift-db3-changes-6884")
        live = try RecordLogLiveApp(ctx: ctx, app: app)
    }

    override func tearDown() async throws {
        await live?.destroy()
        await ctx?.cleanup()
    }

    /// One call to the directory probe of the app.
    @discardableResult
    private func probe(_ method: String, _ verb: String, _ body: [String: Any]? = nil) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "\(TestConfig.httpUrl)/test/db3-directory/\(live.app.appId)/\(verb)")!)
        request.httpMethod = method
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        XCTAssertLessThan(status, 300, "\(method) \(verb): \(String(decoding: data, as: UTF8.self))")
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// Drive the applier until its health satisfies `done`.
    private func untilHealth(_ what: String, timeout: TimeInterval = 120, _ done: ([String: Any]) -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            try await probe("POST", "apply-now", [:])
            let health = try await probe("GET", "health")
            if done(health) { return }
            if Date() > deadline { XCTFail("\(what) did not hold: \(health)"); return }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    /// Every page of one walk.
    private func walk(_ client: JsBaoClient, _ options: Db3ChangesOptions) async throws -> (items: [Db3ChangeItem], sources: [Db3ChangeSource], last: Db3ChangesPage) {
        var page = try await client.db3.changes(options)
        var items = page.items
        var sources = page.sources
        while page.hasMore {
            var next = options
            next.cursor = page.nextCursor
            page = try await client.db3.changes(next)
            items += page.items
            sources += page.sources
        }
        return (items, sources, page)
    }

    /// Walk until `done` holds on the walk, within 30 s.
    private func walkUntil(
        _ client: JsBaoClient, _ options: Db3ChangesOptions, _ what: String,
        _ done: ([Db3ChangeItem], [Db3ChangeSource]) -> Bool
    ) async throws -> (items: [Db3ChangeItem], sources: [Db3ChangeSource], last: Db3ChangesPage) {
        let deadline = Date().addingTimeInterval(30)
        while true {
            try await probe("POST", "apply-now", [:])
            let walked = try await walk(client, options)
            if walked.last.resyncRequired == nil && done(walked.items, walked.sources) { return walked }
            if Date() > deadline {
                XCTFail("\(what) did not hold: \(walked.items.map { "\($0.reason.rawValue) \($0.id)" }) \(walked.sources.map(\.reason.rawValue))")
                return walked
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    func testTheDefaultCallAndASourcesExpansionAgainstTheDevServer() async throws {
        let owner = try await live.client("owner", models: [Self.note])
        let member = try await ctx.createTestUser(appId: live.app.appId)
        let memberClient = try await live.client("member", models: [Self.note], token: member.jwt)

        let shared = try await owner.db3.create(title: "Shared")
        _ = try await owner.db3.permissions(shared.id).set(.user(member.userId, permission: "reader"))
        let appWide = try await owner.db3.create(title: "Everyone")
        // The console client cannot wait for the owner's create: read it once it has committed.
        _ = try await owner.db3.get(appWide.id)
        _ = try await live.console().db3.setAppAccess(appWide.id, level: .readWrite)

        // The app's first call starts its directory's build, answered as a page.
        let building = try await memberClient.db3.changes()
        XCTAssertEqual(building.resyncRequired?.reason, .building)
        XCTAssertEqual(building.resyncRequired?.retryAfter, 30)
        XCTAssertEqual(building.items, [])
        try await probe("POST", "switch", ["heartbeatMs": 3_000])
        try await untilHealth("the build") { ($0["state"] as? String) != "building" }
        try await untilHealth("an empty backlog") { ($0["state"] as? String) == "ok" && $0["oldestPendingAt"] is NSNull }

        // The first call pages the current state.
        let current = try await walkUntil(memberClient, Db3ChangesOptions(), "the current state") { items, sources in
            items.contains { $0.id == shared.id } && sources.contains { $0.container == .appWide }
        }
        let item = try XCTUnwrap(current.items.first { $0.id == shared.id })
        XCTAssertEqual(item.reason, .current)
        XCTAssertEqual(item.title, "Shared")
        XCTAssertEqual(item.permission, .reader)
        XCTAssertEqual(current.sources.first { $0.container == .appWide }?.reason, .current)
        let since = try XCTUnwrap(current.last.since, "the last page hands back a since")

        // A rename of the app-access db3 is a change in the app-wide source; its container lists it.
        _ = try await owner.db3.update(appWide.id, title: "Everyone, renamed")
        let changed = try await walkUntil(memberClient, Db3ChangesOptions(since: since), "the app-wide change") { _, sources in
            sources.contains { $0.container == .appWide && $0.reason == .modified }
        }
        let source = try XCTUnwrap(changed.sources.first { $0.container == .appWide })
        XCTAssertGreaterThanOrEqual(source.changed ?? 0, 1)
        XCTAssertEqual(source.more, false)
        XCTAssertNotNil(source.latestChangeAt)
        XCTAssertNotNil(changed.last.since)

        let expanded = try await walkUntil(memberClient, Db3ChangesOptions(since: since, source: source.container), "the renamed db3 in the expansion") { items, _ in
            items.contains { $0.id == appWide.id && $0.title == "Everyone, renamed" }
        }
        XCTAssertEqual(expanded.sources, [])
        let renamed = try XCTUnwrap(expanded.items.first { $0.id == appWide.id }, "the expansion lists the renamed db3")
        XCTAssertEqual(renamed.title, "Everyone, renamed")
        XCTAssertEqual(renamed.permission, .readWrite)
        XCTAssertFalse(renamed.isRemoval)
    }
}

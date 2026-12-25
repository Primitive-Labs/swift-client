import XCTest
@testable import JsBaoClient

/// #6887 behavior 34 — Swift `client.db3.search(_:)` against the dev server.
///
/// A member's first search starts the app's directory build and throws an
/// `HttpError` whose `db3DirectoryUnavailable` is `.building`. Once built, a
/// search by title and one by tag return the member's db3, and a search with
/// `limit: 1` pages to the next db3 with `nextCursor`. Local only: it drives
/// the directory through the dev server's probe.
final class Db3SearchLiveTests: XCTestCase {

    private var ctx: TestContext!
    private var live: RecordLogLiveApp!

    private static let note = PrimitiveSchema(
        name: "Note", fields: ["id": FieldDescriptor(type: .id), "title": FieldDescriptor(type: .string)]
    )

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        let app = try await ctx.createTestApp(name: "swift-db3-search-6887")
        live = try RecordLogLiveApp(ctx: ctx, app: app)
    }

    override func tearDown() async throws {
        await live?.destroy()
        await ctx?.cleanup()
    }

    /// One call to the directory probe of the app; answers its health's state when asked for health.
    @discardableResult
    private func probe(_ method: String, _ verb: String, _ body: String? = nil) async throws -> JSONValue {
        var request = URLRequest(url: URL(string: "\(TestConfig.httpUrl)/test/db3-directory/\(live.app.appId)/\(verb)")!)
        request.httpMethod = method
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(body.utf8)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        XCTAssertLessThan(status, 300, "\(method) \(verb): \(String(decoding: data, as: UTF8.self))")
        return (try? JSONDecoder().decode(JSONValue.self, from: data)) ?? .null
    }

    /// Search until `done` holds on the whole search, within 30 s.
    private func searchUntil(_ client: JsBaoClient, _ options: Db3SearchOptions, _ what: String, _ done: ([Db3SearchItem]) -> Bool) async throws -> [Db3SearchItem] {
        let deadline = Date().addingTimeInterval(30)
        while true {
            var page = try await client.db3.search(options)
            var items = page.items
            while page.hasMore {
                var next = options
                next.cursor = page.nextCursor
                page = try await client.db3.search(next)
                items += page.items
            }
            if done(items) { return items }
            if Date() > deadline {
                XCTFail("\(what) did not hold: \(items.map(\.title))")
                return items
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    func testASearchByTitleAndByTagAgainstTheDevServer() async throws {
        let owner = try await live.client("owner", models: [Self.note])
        let member = try await ctx.createTestUser(appId: live.app.appId)
        let memberClient = try await live.client("member", models: [Self.note], token: member.jwt)

        let report = try await owner.db3.create(title: "Omicron quarterly report", tags: ["finance"])
        _ = try await owner.db3.permissions(report.id).set(.user(member.userId, permission: "reader"))
        let notes = try await owner.db3.create(title: "Omicron meeting notes")
        _ = try await owner.db3.permissions(notes.id).set(.user(member.userId, permission: "reader"))

        // The app's first search starts its directory's build.
        do {
            _ = try await memberClient.db3.search(Db3SearchOptions(text: "omicron"))
            XCTFail("the first search answered before the directory was built")
        } catch let error as HttpError {
            XCTAssertEqual(error.status, 503)
            XCTAssertEqual(error.db3DirectoryUnavailable?.cause, .building)
            XCTAssertEqual(error.db3DirectoryUnavailable?.retryAfter, 30)
        }
        try await probe("POST", "switch", #"{"heartbeatMs": 2000}"#)
        try await probe("POST", "ensure", "{}")
        let deadline = Date().addingTimeInterval(120)
        while true {
            try await probe("POST", "apply-now", "{}")
            if case .string("ok") = try await probe("GET", "health").objectValue?["state"] ?? .null { break }
            if Date() > deadline { XCTFail("the build did not finish"); return }
            try await Task.sleep(nanoseconds: 500_000_000)
        }

        let byTitle = try await searchUntil(memberClient, Db3SearchOptions(text: "quarterly report"), "the search by title") { items in
            items.map(\.id) == [report.id]
        }
        XCTAssertEqual(byTitle.first?.title, "Omicron quarterly report")
        XCTAssertEqual(byTitle.first?.permission, .reader)
        XCTAssertNotNil(byTitle.first?.score)

        let byTag = try await searchUntil(memberClient, Db3SearchOptions(tags: ["finance"]), "the search by tag") { items in
            items.map(\.id) == [report.id]
        }
        XCTAssertEqual(byTag.first?.tags, ["finance"])
        XCTAssertNil(byTag.first?.score, "no score without text")

        let first = try await memberClient.db3.search(Db3SearchOptions(text: "omicron", orderBy: .modifiedAt, limit: 1))
        XCTAssertEqual(first.items.count, 1)
        XCTAssertTrue(first.hasMore)
        let cursor = try XCTUnwrap(first.nextCursor)
        let second = try await memberClient.db3.search(Db3SearchOptions(text: "omicron", orderBy: .modifiedAt, limit: 1, cursor: cursor))
        XCTAssertEqual(second.items.count, 1)
        XCTAssertEqual(Set(first.items.map(\.id) + second.items.map(\.id)), Set([report.id, notes.id]))
        XCTAssertEqual(first.items.first?.id, notes.id, "newest first")
    }
}

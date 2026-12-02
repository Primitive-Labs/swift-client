import XCTest
@testable import JsBaoClient

/// #6310 behavior 30 — a projected `query` read of `client.db3.batchRead`
/// against the dev server answers the items the JS client's batch read
/// answers for the same op: the request the JS client sends
/// (`POST db3/{id}/records/batch-read` with the op as JSON), sent here
/// directly, answers the same rows.
final class Db3BatchProjectionLiveTests: XCTestCase {

    private var ctx: TestContext!
    private var live: RecordLogLiveApp!

    private static let note = PrimitiveSchema(name: "Note", fields: [
        "id": FieldDescriptor(type: .id), "title": FieldDescriptor(type: .string), "n": FieldDescriptor(type: .number),
        "body": FieldDescriptor(type: .string),
    ])

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        let app = try await ctx.createTestApp(name: "swift-db3-projection-6310")
        live = try RecordLogLiveApp(ctx: ctx, app: app)
    }

    override func tearDown() async throws {
        await live?.destroy()
        await ctx?.cleanup()
    }

    /// The batch-read route's answer to `operations`, as the JS client sends it.
    private func routeItems(_ db3Id: String, _ operation: [String: Any]) async throws -> [JSONValue] {
        var request = URLRequest(url: URL(string: "\(TestConfig.httpUrl)/app/\(live.app.appId)/api/db3/\(db3Id)/records/batch-read")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(live.app.ownerJWT)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["operations": [operation]])
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, String(decoding: data, as: UTF8.self))
        let answer = try JSONDecoder().decode(JSONValue.self, from: data)
        guard case .object(let body) = answer, case .array(let results)? = body["results"],
              case .object(let first)? = results.first, case .array(let items)? = first["items"] else {
            XCTFail("unexpected answer: \(String(decoding: data, as: UTF8.self))")
            return []
        }
        return items
    }

    func testAProjectedBatchReadAnswersTheJSClientsItems() async throws {
        let owner = try await live.client("owner", models: [Self.note])
        let info = try await createdOnServer(owner, title: "Projected reads")
        _ = try await owner.db3.batch(info.id, [
            .create(model: "Note", data: ["title": "a", "n": 1, "body": "long words"], id: RecordLogLiveApp.ulid()),
            .create(model: "Note", data: ["title": "b", "n": 2, "body": "more words"], id: RecordLogLiveApp.ulid()),
        ])

        let answer = try await owner.db3.batchRead(info.id, [
            .query(model: "Note", sort: ["n": 1], projection: ["title": 1]),
            .query(model: "Note", sort: ["n": 1], projection: ["body": 0]),
        ])
        guard case .query(let included, _, _, _) = answer.results[0].answer else { return XCTFail("\(answer.results[0])") }
        guard case .query(let excluded, _, _, _) = answer.results[1].answer else { return XCTFail("\(answer.results[1])") }
        XCTAssertEqual(included.map { $0["title"] }, [.string("a"), .string("b")])
        for row in included { XCTAssertEqual(Set(row.keys), ["id", "type", "title"]) }
        for row in excluded { XCTAssertEqual(Set(row.keys), ["id", "type", "title", "n"]) }

        let jsIncluded = try await routeItems(info.id, ["model": "Note", "action": "query", "sort": ["n": 1], "projection": ["title": 1]])
        XCTAssertEqual(included.map { JSONValue.object($0) }, jsIncluded)
        let jsExcluded = try await routeItems(info.id, ["model": "Note", "action": "query", "sort": ["n": 1], "projection": ["body": 0]])
        XCTAssertEqual(excluded.map { JSONValue.object($0) }, jsExcluded)
    }
}

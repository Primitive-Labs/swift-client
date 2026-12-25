import XCTest
@testable import JsBaoClient

/// #6887 behaviors 32 and 33 — Swift's `client.db3.search(_:)` is the JS one:
/// `GET db3/search` with `text`, `mode`, `prefix`, `tags` (JSON), `type`,
/// `changedSince`, `orderBy`, `limit` and `cursor`, decoded into a typed page
/// (an item without `score`, one with a null `type`). `HttpError
/// .db3DirectoryUnavailable` reads a 503 body's `cause`, `retryAfter`, `asOf`
/// and `unreachableShards`; a cause this client does not know decodes as
/// `.unknown`; it is nil for any other code.
final class Db3SearchHermeticTests: XCTestCase {

    /// A `Db3API` whose transport answers every call with `json`.
    private func api(_ json: String) -> (Db3API, RecordingTransport) {
        let transport = RecordingTransport(responder: { _ in
            TransportResponse(status: 200, headers: ["Content-Type": "application/json"], body: Data(json.utf8))
        })
        return (Db3API(lifecycle: Db3Lifecycle(deps: Db3LifecycleDeps()), transport: transport), transport)
    }

    /// The query items of the one call made.
    private func query(_ transport: RecordingTransport) -> [String: String] {
        XCTAssertEqual(transport.calls.count, 1)
        let path = transport.calls.first?.path ?? ""
        XCTAssertTrue(path.hasPrefix("/db3/search"), path)
        let items = URLComponents(string: "https://x\(path)")?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    private static let page = """
    {"items": [
       {"id": "d1", "title": "Quarterly report", "tags": ["finance"], "type": "note", "modifiedAt": "2026-12-18T10:00:00.000Z",
        "custodian": "user:u-1", "permission": "read-write", "score": 3.25},
       {"id": "d2", "title": "Report", "tags": [], "type": null, "modifiedAt": null, "custodian": null, "permission": "reader"}
     ],
     "asOf": "2026-12-18T10:03:00.000Z", "nextCursor": "c-2", "hasMore": true}
    """

    // MARK: - Behavior 32

    func testEveryOptionIsSentAndThePageDecodes() async throws {
        let (db3, transport) = api(Self.page)
        let page = try await db3.search(Db3SearchOptions(
            text: "quarterly report", matchAnyWord: true, prefix: true, tags: ["finance", "q4"], type: "note",
            changedSince: "2026-12-01T00:00:00.000Z", orderBy: .modifiedAt, limit: 25, cursor: "c-1"
        ))
        XCTAssertEqual(query(transport), [
            "text": "quarterly report", "mode": "any", "prefix": "true", "tags": #"["finance","q4"]"#, "type": "note",
            "changedSince": "2026-12-01T00:00:00.000Z", "orderBy": "modifiedAt", "limit": "25", "cursor": "c-1",
        ])
        XCTAssertEqual(page.items.map(\.id), ["d1", "d2"])
        let first = page.items[0]
        XCTAssertEqual(first.title, "Quarterly report")
        XCTAssertEqual(first.tags, ["finance"])
        XCTAssertEqual(first.type, "note")
        XCTAssertEqual(first.modifiedAt, "2026-12-18T10:00:00.000Z")
        XCTAssertEqual(first.custodian, "user:u-1")
        XCTAssertEqual(first.permission, .readWrite)
        XCTAssertEqual(first.score, 3.25)
        let second = page.items[1]
        XCTAssertNil(second.score, "an item without score")
        XCTAssertNil(second.type, "an item with a null type")
        XCTAssertNil(second.modifiedAt)
        XCTAssertEqual(second.permission, .reader)
        XCTAssertEqual(page.asOf, "2026-12-18T10:03:00.000Z")
        XCTAssertEqual(page.nextCursor, "c-2")
        XCTAssertTrue(page.hasMore)
    }

    func testNoOptionSendsNoQueryAndTheDefaultsSendNothing() async throws {
        let (db3, transport) = api(#"{"items": [], "asOf": "a", "nextCursor": null, "hasMore": false}"#)
        let page = try await db3.search()
        XCTAssertEqual(transport.calls.first?.path, "/db3/search")
        XCTAssertEqual(page.items, [])
        XCTAssertNil(page.nextCursor)
        XCTAssertFalse(page.hasMore)
        let (again, sent) = api(#"{"items": [], "asOf": "a", "nextCursor": null, "hasMore": false}"#)
        _ = try await again.search(Db3SearchOptions(text: "x", orderBy: .relevance))
        XCTAssertEqual(query(sent), ["text": "x", "orderBy": "relevance"])
    }

    // MARK: - Behavior 33

    private func refusal(code: String? = "DB3_DIRECTORY_UNAVAILABLE", body: String) -> HttpError {
        HttpError(status: 503, message: "HTTP 503", body: body, serverCode: code, serverMessage: nil)
    }

    func testA503BodyGivesTheTypedDetails() {
        let building = refusal(body: #"{"error":"building","status":503,"code":"DB3_DIRECTORY_UNAVAILABLE","details":{"code":"DB3_DIRECTORY_UNAVAILABLE","cause":"building","retryAfter":30,"asOf":null}}"#)
        XCTAssertEqual(building.db3DirectoryUnavailable, Db3DirectoryUnavailableDetails(cause: .building, retryAfter: 30, asOf: nil, unreachableShards: nil))
        let shard = refusal(body: #"{"code":"DB3_DIRECTORY_UNAVAILABLE","details":{"cause":"shard","retryAfter":60,"asOf":"2026-12-18T10:00:00.000Z","unreachableShards":[1,"collections"]}}"#)
        XCTAssertEqual(shard.db3DirectoryUnavailable?.cause, .shard)
        XCTAssertEqual(shard.db3DirectoryUnavailable?.retryAfter, 60)
        XCTAssertEqual(shard.db3DirectoryUnavailable?.asOf, "2026-12-18T10:00:00.000Z")
        XCTAssertEqual(shard.db3DirectoryUnavailable?.unreachableShards, ["1", "collections"])
        for (raw, cause) in [("lag", Db3DirectoryUnavailableCause.lag), ("applier", .applier), ("queue", .queue)] {
            let error = refusal(body: #"{"code":"DB3_DIRECTORY_UNAVAILABLE","details":{"cause":"\#(raw)","retryAfter":60,"asOf":null}}"#)
            XCTAssertEqual(error.db3DirectoryUnavailable?.cause, cause, raw)
        }
        XCTAssertEqual(JsBaoErrorCode.db3DirectoryUnavailable.rawValue, "DB3_DIRECTORY_UNAVAILABLE")
    }

    func testAnUnknownCauseDecodesAsUnknownWithItsRawString() {
        let error = refusal(body: #"{"code":"DB3_DIRECTORY_UNAVAILABLE","details":{"cause":"maintenance","retryAfter":60,"asOf":null}}"#)
        XCTAssertEqual(error.db3DirectoryUnavailable?.cause, .unknown("maintenance"))
        XCTAssertEqual(error.db3DirectoryUnavailable?.cause.rawValue, "maintenance")
    }

    func testAnotherCodeOrAMalformedBodyGivesNil() {
        let body = #"{"code":"DB3_DIRECTORY_UNAVAILABLE","details":{"cause":"building","retryAfter":30,"asOf":null}}"#
        XCTAssertNil(refusal(code: "SERVICE_UNAVAILABLE", body: body).db3DirectoryUnavailable)
        XCTAssertNil(refusal(code: nil, body: body).db3DirectoryUnavailable)
        XCTAssertNil(HttpError(status: 403, message: "HTTP 403", body: #"{"code":"DB3_CHANGES_USER_ONLY"}"#, serverCode: "DB3_CHANGES_USER_ONLY").db3DirectoryUnavailable)
        for malformed in [#"{"code":"DB3_DIRECTORY_UNAVAILABLE"}"#, #"{"details":{"retryAfter":30}}"#, #"{"details":{"cause":"building"}}"#, "not json", ""] {
            XCTAssertNil(refusal(body: malformed).db3DirectoryUnavailable, malformed)
        }
    }
}

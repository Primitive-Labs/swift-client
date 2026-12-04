import XCTest
@testable import JsBaoClient

/// #6310 behavior 30 — a projected `query` read of `client.db3.batchRead`
/// and `client.db3.batch` on the wire.
///
/// `Db3BatchReadOperation.query(..., projection:)` encodes `projection` as the
/// JS client sends it, a JSON object of `1`s or of `0`s beside the op's other
/// options; a read with no projection sends no `projection` key.
final class Db3BatchProjectionHermeticTests: XCTestCase {

    private static let id = "01JD6310PRJ000000000000AAA"

    private static let readAnswer = """
    {"results": [{"index": 0, "model": "Note", "action": "query", "ok": true, "items": [{"id": "r1", "type": "Note", "title": "a"}], "hasMore": false}],
     "cost": {"rowsRead": 1, "rowsWritten": 0}}
    """

    private func api(_ json: String) -> (Db3API, RecordingTransport) {
        let transport = RecordingTransport(status: 200, json: json)
        return (Db3API(lifecycle: Db3Lifecycle(deps: Db3LifecycleDeps()), transport: transport), transport)
    }

    private func body(_ call: RecordedRequest?) -> [String: JSONValue]? {
        if case .object(let object)? = call?.jsonBody { return object }
        return nil
    }

    func testABatchReadQuerySendsItsProjection() async throws {
        let (db3, transport) = api(Self.readAnswer)
        _ = try await db3.batchRead(Self.id, [
            .query(model: "Note", sort: ["n": 1], limit: 5, projection: ["title": 1]),
            .query(model: "Note", projection: ["body": 0]),
            .query(model: "Note"),
        ])
        XCTAssertEqual(transport.lastCall?.path, "/db3/\(Self.id)/records/batch-read")
        XCTAssertEqual(body(transport.lastCall), [
            "operations": [
                ["model": "Note", "action": "query", "sort": ["n": 1], "limit": 5, "projection": ["title": 1]],
                ["model": "Note", "action": "query", "projection": ["body": 0]],
                ["model": "Note", "action": "query"],
            ],
        ])
    }

    func testABatchQueryReadSendsItsProjection() async throws {
        let (db3, transport) = api(#"{"applied": 1, "added": [], "updated": [], "deleted": 0, "upserted": [], "reads": []}"#)
        _ = try await db3.batch(Self.id, [
            .create(model: "Note", data: ["title": "a"]),
            .query(model: "Note", filter: ["title": "a"], projection: ["title": 1, "id": 1]),
        ])
        XCTAssertEqual(body(transport.lastCall)?["operations"], [
            ["model": "Note", "action": "create", "data": ["title": "a"]],
            ["model": "Note", "action": "query", "filter": ["title": "a"], "projection": ["title": 1, "id": 1]],
        ])
    }

    func testAProjectedQueryEqualsItselfAndNotTheUnprojectedOne() {
        XCTAssertEqual(Db3BatchReadOperation.query(model: "Note", projection: ["title": 1]), .query(model: "Note", projection: ["title": 1]))
        XCTAssertNotEqual(Db3BatchReadOperation.query(model: "Note", projection: ["title": 1]), .query(model: "Note"))
    }
}

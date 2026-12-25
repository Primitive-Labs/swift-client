import XCTest
@testable import JsBaoClient

/// #6884 behaviors 58 and 59 — Swift's `client.db3.changes(_:)` is the JS
/// one: `GET db3/changes` with `since`, one `source` (JSON in the query) or
/// `expand=all`, a cursor and a limit, decoded into typed items, sources and
/// resync answers. A removal item carries only its id and reason. A reason
/// this client does not know decodes as `.unknown` and the page still
/// decodes.
final class Db3ChangesHermeticTests: XCTestCase {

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
        XCTAssertTrue(path.hasPrefix("/db3/changes"), path)
        let items = URLComponents(string: "https://x\(path)")?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    private static let defaultAnswer = """
    {"items": [
       {"id": "d1", "reason": "modified", "title": "Notes", "tags": ["a"], "type": "note", "modifiedAt": "2026-12-11T10:00:00.000Z",
        "custodian": "user:u-1", "permission": "read-write"},
       {"id": "d2", "reason": "access-gained", "title": "", "tags": [], "type": null, "modifiedAt": null, "custodian": null, "permission": "reader"},
       {"id": "d3", "reason": "access-lost"}
     ],
     "sources": [
       {"appWide": true, "reason": "modified", "changed": 3, "more": false, "latestChangeAt": "2026-12-11T10:01:00.000Z"},
       {"groupType": "team", "groupId": "g1", "reason": "modified", "changed": 100, "more": true, "latestChangeAt": "2026-12-11T10:02:00.000Z"},
       {"collectionId": "c1", "reason": "access-gained"},
       {"groupType": "team", "groupId": "g2", "reason": "access-lost"}
     ],
     "resyncRequired": null, "asOf": "2026-12-11T10:03:00.000Z", "since": "2026-12-11T10:02:50.000Z", "nextCursor": null, "hasMore": false}
    """

    // MARK: - Behavior 58

    func testTheDefaultCallSendsSinceAndDecodesItemsSourcesAndTheHandBack() async throws {
        let (db3, transport) = api(Self.defaultAnswer)
        let page = try await db3.changes(Db3ChangesOptions(since: "2026-12-11T09:00:00.000Z", limit: 50))
        XCTAssertEqual(query(transport), ["since": "2026-12-11T09:00:00.000Z", "limit": "50"])

        XCTAssertEqual(page.items.map(\.id), ["d1", "d2", "d3"])
        XCTAssertEqual(page.items.map(\.reason), [.modified, .accessGained, .accessLost])
        let first = page.items[0]
        XCTAssertEqual(first.title, "Notes")
        XCTAssertEqual(first.tags, ["a"])
        XCTAssertEqual(first.type, "note")
        XCTAssertEqual(first.modifiedAt, "2026-12-11T10:00:00.000Z")
        XCTAssertEqual(first.custodian, "user:u-1")
        XCTAssertEqual(first.permission, .readWrite)
        XCTAssertFalse(first.isRemoval)
        XCTAssertNil(page.items[1].type)
        XCTAssertEqual(page.items[1].permission, .reader)

        XCTAssertEqual(page.sources.map(\.container), [
            .appWide, .group(groupType: "team", groupId: "g1"), .collection(collectionId: "c1"), .group(groupType: "team", groupId: "g2"),
        ])
        XCTAssertEqual(page.sources.map(\.reason), [.modified, .modified, .accessGained, .accessLost])
        XCTAssertEqual(page.sources[1].changed, 100)
        XCTAssertEqual(page.sources[1].more, true)
        XCTAssertEqual(page.sources[1].latestChangeAt, "2026-12-11T10:02:00.000Z")
        XCTAssertNil(page.sources[2].changed)
        XCTAssertNil(page.sources[2].latestChangeAt)

        XCTAssertNil(page.resyncRequired)
        XCTAssertEqual(page.asOf, "2026-12-11T10:03:00.000Z")
        XCTAssertEqual(page.since, "2026-12-11T10:02:50.000Z")
        XCTAssertNil(page.nextCursor)
        XCTAssertFalse(page.hasMore)
    }

    func testARemovalItemCarriesOnlyItsIdAndReason() async throws {
        let (db3, _) = api(#"{"items": [{"id": "x", "reason": "deleted"}, {"id": "y", "reason": "removed"}], "sources": [], "resyncRequired": null, "asOf": null, "since": null, "nextCursor": "n1", "hasMore": true}"#)
        let page = try await db3.changes()
        for item in page.items {
            XCTAssertTrue(item.isRemoval, item.id)
            XCTAssertNil(item.title)
            XCTAssertNil(item.permission)
            XCTAssertNil(item.modifiedAt)
            XCTAssertEqual(item.tags, [])
        }
        XCTAssertEqual(page.items.map(\.reason), [.deleted, .removed])
        XCTAssertEqual(page.nextCursor, "n1")
        XCTAssertTrue(page.hasMore)
        XCTAssertNil(page.asOf)
    }

    func testAnExpansionSendsTheSourceAsJSONAndASourcePassesBackAsIs() async throws {
        let (first, _) = api(Self.defaultAnswer)
        let page = try await first.changes(Db3ChangesOptions(since: "2026-12-11T09:00:00.000Z"))
        for (source, expected) in zip(page.sources.prefix(3), [
            ["appWide": true] as [String: AnyHashable],
            ["groupType": "team", "groupId": "g1"],
            ["collectionId": "c1"],
        ]) {
            let (db3, transport) = api(#"{"items": [{"id": "d9", "reason": "removed"}], "sources": [], "resyncRequired": null, "asOf": "a", "since": "s", "nextCursor": null, "hasMore": false}"#)
            let expanded = try await db3.changes(Db3ChangesOptions(since: "2026-12-11T09:00:00.000Z", source: source.container, cursor: "c-2"))
            let sent = query(transport)
            XCTAssertEqual(sent["since"], "2026-12-11T09:00:00.000Z")
            XCTAssertEqual(sent["cursor"], "c-2")
            XCTAssertNil(sent["expand"])
            let decoded = try JSONSerialization.jsonObject(with: Data((sent["source"] ?? "").utf8)) as? [String: AnyHashable]
            XCTAssertEqual(decoded, expected)
            XCTAssertEqual(expanded.items.map(\.reason), [.removed])
            XCTAssertEqual(expanded.sources, [])
        }
    }

    func testTheFlatListSendsExpandAll() async throws {
        let (db3, transport) = api(#"{"items": [{"id": "f1", "reason": "current", "title": "t", "tags": [], "type": null, "modifiedAt": "m", "custodian": null, "permission": "owner"}], "sources": [], "resyncRequired": {"reason": "generation"}, "asOf": "a", "since": "s", "nextCursor": null, "hasMore": false}"#)
        let page = try await db3.changes(Db3ChangesOptions(since: "2026-11-01T00:00:00.000Z", expandAll: true))
        XCTAssertEqual(query(transport), ["since": "2026-11-01T00:00:00.000Z", "expand": "all"])
        XCTAssertEqual(page.items.map(\.reason), [.current])
        XCTAssertEqual(page.items.first?.permission, .owner)
        XCTAssertEqual(page.resyncRequired?.reason, .generation)
        XCTAssertNil(page.resyncRequired?.retryAfter)
    }

    func testTheBareCallSendsNoQuery() async throws {
        let (db3, transport) = api(#"{"items": [], "sources": [{"appWide": true, "reason": "current"}], "resyncRequired": null, "asOf": "a", "since": "s", "nextCursor": null, "hasMore": false}"#)
        let page = try await db3.changes()
        XCTAssertEqual(transport.calls.map(\.path), ["/db3/changes"])
        XCTAssertEqual(page.sources.map(\.reason), [.current])
    }

    func testEachResyncDecodesAsAnAnswer() async throws {
        for (json, reason, retryAfter) in [
            (#"{"reason": "building", "retryAfter": 30}"#, Db3ChangesResyncReason.building, 30 as Int?),
            (#"{"reason": "lag", "retryAfter": 60}"#, .lag, 60),
            (#"{"reason": "generation"}"#, .generation, nil),
            (#"{"reason": "expired"}"#, .expired, nil),
        ] {
            let (db3, _) = api(#"{"items": [], "sources": [], "resyncRequired": \#(json), "asOf": null, "since": null, "nextCursor": null, "hasMore": false}"#)
            let page = try await db3.changes(Db3ChangesOptions(since: "2026-12-11T09:00:00.000Z"))
            XCTAssertEqual(page.resyncRequired?.reason, reason)
            XCTAssertEqual(page.resyncRequired?.retryAfter, retryAfter)
            XCTAssertEqual(page.items, [])
        }
    }

    // MARK: - Behavior 59

    func testAReasonThisClientDoesNotKnowDecodesWithoutFailingThePage() async throws {
        let (db3, _) = api("""
        {"items": [{"id": "u1", "reason": "renamed", "title": "t", "tags": [], "type": null, "modifiedAt": "m", "custodian": null, "permission": "co-owner"},
                   {"id": "u2", "reason": "modified", "title": "t2", "tags": [], "type": null, "modifiedAt": "m", "custodian": null, "permission": "reader"}],
         "sources": [{"groupType": "team", "groupId": "g1", "reason": "paused"}],
         "resyncRequired": {"reason": "maintenance", "retryAfter": 5}, "asOf": "a", "since": null, "nextCursor": null, "hasMore": false}
        """)
        let page = try await db3.changes(Db3ChangesOptions(since: "2026-12-11T09:00:00.000Z"))
        XCTAssertEqual(page.items.map(\.reason), [.unknown("renamed"), .modified])
        XCTAssertEqual(page.items.first?.permission, .unknown("co-owner"))
        XCTAssertEqual(page.sources.map(\.reason), [.unknown("paused")])
        XCTAssertEqual(page.resyncRequired?.reason, .unknown("maintenance"))
        XCTAssertEqual(page.resyncRequired?.retryAfter, 5)
    }
}

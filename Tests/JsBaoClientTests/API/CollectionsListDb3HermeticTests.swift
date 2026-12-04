import XCTest
@testable import JsBaoClient

/// `client.collections.listDb3(collectionId:options:)` (#6568): the request
/// line it sends, how it decodes the route's envelope into
/// `PaginatedResult<CollectionDb3Info>`, and that `CollectionDb3Info` and
/// `Db3Info` decode the eight db3 row fields they share the same way.
///
/// Server-free, like `CollectionRoleSurfacesHermeticTests`: a
/// `RecordingTransport` captures the request and answers inline JSON. The
/// live half is `CollectionsListDb3LiveTests`.
final class CollectionsListDb3HermeticTests: XCTestCase {

    private static let fullRow = """
    {"id":"d1","title":"Notes","createdAt":"2026-01-01T00:00:00Z","modifiedAt":"2026-01-02T00:00:00Z",
     "createdBy":"u1","custodian":"user:u1","sync":true,"type":"note","permission":"owner",
     "collectionId":"c1","addedAt":"2026-01-03T00:00:00Z","addedBy":"u2"}
    """

    private func collections(_ json: String) -> (CollectionsAPI, RecordingTransport) {
        let transport = RecordingTransport(json: json)
        return (CollectionsAPI(transport: transport), transport)
    }

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    // MARK: - Behavior 5: the request line

    func testSendsGetWithNoQueryWhenOptionsAreNil() async throws {
        let (api, transport) = collections(#"{"items":[],"hasMore":false}"#)
        _ = try await api.listDb3(collectionId: "c1")
        XCTAssertEqual(transport.lastCall?.method, .get)
        XCTAssertEqual(transport.lastCall?.path, "/collections/c1/db3")
        XCTAssertNil(transport.lastCall?.body)
    }

    func testSendsLimitAndAPercentEncodedCursor() async throws {
        let (api, transport) = collections(#"{"items":[],"hasMore":false}"#)
        let cursor = #"{"k":"v:1"}"#
        _ = try await api.listDb3(collectionId: "c1", options: PaginationOptions(limit: 2, cursor: cursor))
        XCTAssertEqual(transport.lastCall?.method, .get)
        XCTAssertEqual(
            transport.lastCall?.path,
            "/collections/c1/db3?limit=2&cursor=%7B%22k%22%3A%22v%3A1%22%7D"
        )
    }

    func testPercentEncodesTheCollectionId() async throws {
        let (api, transport) = collections(#"{"items":[],"hasMore":false}"#)
        _ = try await api.listDb3(collectionId: "a/b c")
        XCTAssertEqual(transport.lastCall?.path, "/collections/a%2Fb%20c/db3")
    }

    // MARK: - Behavior 6: decoding the envelope

    func testDecodesEveryFieldOfAFullRowAndTheEnvelope() async throws {
        let (api, _) = collections("""
        {"items":[\(Self.fullRow)],"hasMore":true,"nextCursor":"next-1"}
        """)
        let page = try await api.listDb3(collectionId: "c1")
        XCTAssertTrue(page.hasMore)
        XCTAssertEqual(page.nextCursor, "next-1")
        XCTAssertEqual(page.items, [
            CollectionDb3Info(
                id: "d1", title: "Notes", createdBy: "u1", createdAt: "2026-01-01T00:00:00Z",
                modifiedAt: "2026-01-02T00:00:00Z", custodian: "user:u1", sync: true, type: "note",
                permission: .owner, collectionId: "c1", addedAt: "2026-01-03T00:00:00Z", addedBy: "u2"
            ),
        ])
    }

    func testDecodesNullFieldsAndAnUnknownPermission() throws {
        let row = try decode(CollectionDb3Info.self, """
        {"id":"d2","title":null,"createdAt":"t0","modifiedAt":"t1","createdBy":"u1","custodian":null,
         "sync":true,"type":null,"permission":"superuser","collectionId":"c1","addedAt":null,"addedBy":null}
        """)
        XCTAssertEqual(row.title, "")
        XCTAssertNil(row.type)
        XCTAssertNil(row.custodian)
        XCTAssertNil(row.addedAt)
        XCTAssertNil(row.addedBy)
        XCTAssertEqual(row.permission, .unknown("superuser"))
    }

    // MARK: - E4: envelope without a cursor, and an empty page

    func testAnEnvelopeWithoutNextCursorAndAnEmptyPage() async throws {
        let (api, _) = collections(#"{"items":[\#(Self.fullRow)]}"#)
        let page = try await api.listDb3(collectionId: "c1")
        XCTAssertNil(page.nextCursor)
        XCTAssertFalse(page.hasMore)
        XCTAssertEqual(page.items.count, 1)

        let (emptyApi, _) = collections(#"{"items":[],"hasMore":false}"#)
        let empty = try await emptyApi.listDb3(collectionId: "c1")
        XCTAssertTrue(empty.items.isEmpty)
        XCTAssertFalse(empty.hasMore)
        XCTAssertNil(empty.nextCursor)
    }

    // MARK: - E5: missing sync and permission

    func testAMissingSyncIsTrueAndAMissingPermissionIsNil() throws {
        let row = try decode(CollectionDb3Info.self, """
        {"id":"d3","title":"T","createdAt":"t0","modifiedAt":"t1","createdBy":"u1","collectionId":"c1"}
        """)
        XCTAssertTrue(row.sync)
        XCTAssertNil(row.permission)
    }

    // MARK: - Behavior 11: one decoding of the shared db3 row fields

    private static let sharedRowFixtures: [(String, String)] = [
        ("a full row", fullRow),
        ("null title, custodian and type", """
        {"id":"d4","title":null,"createdAt":"t0","modifiedAt":"t1","createdBy":"u1","custodian":null,
         "sync":true,"type":null,"permission":"reader","collectionId":"c1","addedAt":"t2","addedBy":"u1"}
        """),
        ("only id and collectionId", #"{"id":"d5","collectionId":"c1"}"#),
        ("sync false", """
        {"id":"d6","title":"Off","createdAt":"t0","modifiedAt":"t1","createdBy":"u1","custodian":"app",
         "sync":false,"type":"t","permission":"read-write","collectionId":"c1","addedAt":"t2","addedBy":"u1"}
        """),
    ]

    /// The fixture with the `alias` object `Db3AliasResolution` requires
    /// added; the row fields are left as they are.
    private static func withAlias(_ json: String) -> String {
        let alias = #"{"alias":{"aliasKey":"inbox","scope":"user","documentId":"d0"},"#
        return alias + json.drop(while: { $0 != "{" }).dropFirst()
    }

    func testDb3InfoAndCollectionDb3InfoDecodeTheSharedFieldsAlike() throws {
        for (label, json) in Self.sharedRowFixtures {
            let db3 = try decode(Db3Info.self, json)
            let listed = try decode(CollectionDb3Info.self, json)
            XCTAssertEqual(listed.id, db3.id, label)
            XCTAssertEqual(listed.title, db3.title, label)
            XCTAssertEqual(listed.createdBy, db3.createdBy, label)
            XCTAssertEqual(listed.createdAt, db3.createdAt, label)
            XCTAssertEqual(listed.modifiedAt, db3.modifiedAt, label)
            XCTAssertEqual(listed.custodian, db3.custodian, label)
            XCTAssertEqual(listed.sync, db3.sync, label)
            XCTAssertEqual(listed.type, db3.type, label)

            let resolved = try decode(Db3AliasResolution.self, Self.withAlias(json))
            XCTAssertEqual(resolved.id, db3.id, label)
            XCTAssertEqual(resolved.title, db3.title, label)
            XCTAssertEqual(resolved.createdBy, db3.createdBy, label)
            XCTAssertEqual(resolved.createdAt, db3.createdAt, label)
            XCTAssertEqual(resolved.modifiedAt, db3.modifiedAt, label)
            XCTAssertEqual(resolved.custodian, db3.custodian, label)
            XCTAssertEqual(resolved.sync, db3.sync, label)
            XCTAssertEqual(resolved.type, db3.type, label)
            XCTAssertEqual(resolved.alias.aliasKey, "inbox", label)
        }

        let minimal = try decode(CollectionDb3Info.self, #"{"id":"d5","collectionId":"c1"}"#)
        XCTAssertEqual(minimal.title, "")
        XCTAssertEqual(minimal.createdBy, "")
        XCTAssertEqual(minimal.createdAt, "")
        XCTAssertEqual(minimal.modifiedAt, "")
        XCTAssertTrue(minimal.sync)
        XCTAssertNil(minimal.custodian)
        XCTAssertNil(minimal.type)

        let offline = try decode(CollectionDb3Info.self, Self.sharedRowFixtures[3].1)
        XCTAssertFalse(offline.sync)
    }

    func testARowWithoutAnIdThrowsFromBothTypes() {
        let json = #"{"title":"No id","collectionId":"c1"}"#
        XCTAssertThrowsError(try decode(Db3Info.self, json))
        XCTAssertThrowsError(try decode(CollectionDb3Info.self, json))
    }
}

import XCTest
@testable import JsBaoClient

/// #6568 behavior 7 — Swift `client.collections.listDb3(collectionId:options:)`
/// against the dev server, through the production transport.
///
/// A member creates db3s, waits for the server to have each
/// (`client.db3.commitCreate`, since `db3.create` answers before its
/// `POST db3` lands and `collections.addDocument` does not wait for it), and
/// adds them and one format-1 document to a collection. The listing answers
/// the db3s only, as the route answers them; paging by `limit` and the
/// returned cursor visits each once; a member off the collection gets 404.
final class CollectionsListDb3LiveTests: XCTestCase {

    private var ctx: TestContext!
    private var live: RecordLogLiveApp!

    private static let note = PrimitiveSchema(
        name: "Note", fields: ["id": FieldDescriptor(type: .id), "title": FieldDescriptor(type: .string)]
    )

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        let app = try await ctx.createTestApp(name: "swift-collections-list-db3-6568")
        live = try RecordLogLiveApp(ctx: ctx, app: app)
    }

    override func tearDown() async throws {
        await live?.destroy()
        await ctx?.cleanup()
    }

    private struct NotConfirmed: Error, CustomStringConvertible {
        let description: String
    }

    /// A db3 created on `client` that the server has confirmed; any other
    /// `commitCreate` answer fails the setup with that answer.
    private func confirmedDb3(_ client: JsBaoClient, title: String) async throws -> String {
        let db3 = try await client.db3.create(title: title)
        let answer = try await client.db3.commitCreate(db3.id)
        guard answer.created || (!answer.refused && answer.reason == "not_pending") else {
            throw NotConfirmed(description: "db3 \(db3.id) was not confirmed on the server: \(answer)")
        }
        return db3.id
    }

    /// Calls a member deprecated with the collection documents routes (#7044).
    @available(*, deprecated)
    func testListsTheCollectionsDb3sPagesByCursorAndHidesTheCollectionFromANonMember() async throws {
        let member = try await ctx.createTestUser(appId: live.app.appId)
        let outsider = try await ctx.createTestUser(appId: live.app.appId)
        let memberClient = try await live.client("member", models: [Self.note], token: member.jwt)
        let outsiderClient = try await live.client("outsider", models: [Self.note], token: outsider.jwt)

        let collection = try await memberClient.collections.create(
            params: CreateCollectionParams(name: "db3s-\(UUID().uuidString.prefix(8))")
        )
        var db3Ids: [String] = []
        for title in ["One", "Two", "Three"] {
            db3Ids.append(try await confirmedDb3(memberClient, title: title))
        }
        let plain = try await ctx.appRequest(
            method: "POST", appId: live.app.appId, path: "/documents", body: ["title": "Plain"], jwt: member.jwt
        )
        let format1Id = try XCTUnwrap(plain["documentId"] as? String)
        for documentId in db3Ids + [format1Id] {
            _ = try await memberClient.collections.addDocument(collectionId: collection.collectionId, documentId: documentId)
        }

        // The whole listing, as the route answers it.
        var listed: PaginatedResult<CollectionDb3Info>?
        for _ in 0..<50 {
            let page = try await memberClient.collections.listDb3(collectionId: collection.collectionId)
            if Set(page.items.map(\.id)) == Set(db3Ids) { listed = page; break }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        let page = try XCTUnwrap(listed, "the listing answers the three db3s")
        XCTAssertFalse(page.hasMore)
        XCTAssertNil(page.nextCursor)
        XCTAssertFalse(page.items.map(\.id).contains(format1Id))
        let viaRoute = try await ctx.appRequest(
            method: "GET", appId: live.app.appId, path: "/collections/\(collection.collectionId)/db3", body: nil, jwt: member.jwt
        )
        let routeIds = (viaRoute["items"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        XCTAssertEqual(page.items.map(\.id), routeIds)
        for row in page.items {
            XCTAssertEqual(row.collectionId, collection.collectionId)
            XCTAssertEqual(row.addedBy, member.userId)
            XCTAssertEqual(row.permission, .owner)
            XCTAssertNotNil(row.addedAt)
        }

        // Paging by one, following the returned cursor.
        var seen: [String] = []
        var cursor: String?
        var pages = 0
        repeat {
            let next = try await memberClient.collections.listDb3(
                collectionId: collection.collectionId, options: PaginationOptions(limit: 1, cursor: cursor)
            )
            XCTAssertLessThanOrEqual(next.items.count, 1)
            seen += next.items.map(\.id)
            cursor = next.hasMore ? next.nextCursor : nil
            pages += 1
        } while cursor != nil && pages < 10
        XCTAssertNil(cursor)
        XCTAssertEqual(seen.sorted(), db3Ids.sorted())

        // A member off the collection is told it does not exist.
        do {
            _ = try await outsiderClient.collections.listDb3(collectionId: collection.collectionId)
            XCTFail("a non-member's listing should throw")
        } catch let error as HttpError {
            XCTAssertEqual(error.status, 404)
        }
    }
}

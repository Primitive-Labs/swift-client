import XCTest
@testable import JsBaoClient

/// #7701 — against the dev server, `client.db3.get` and
/// `client.db3.validateAccess` name the collection or the group a member
/// reaches a db3 through, and `client.documents.validateAccess`, which shares
/// the result type, answers no source id.
final class Db3CollectionAccessSourceLiveTests: XCTestCase {

    private var ctx: TestContext!
    private var live: RecordLogLiveApp!

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        let app = try await ctx.createTestApp(name: "swift-db3-collection-source-7701")
        live = try RecordLogLiveApp(ctx: ctx, app: app)
    }

    override func tearDown() async throws {
        await live?.destroy()
        await ctx?.cleanup()
    }

    /// A db3 the app's first user holds, confirmed on the server.
    private func heldDb3() async throws -> String {
        let owner = try await live.client("owner", models: [])
        let info = try await owner.db3.create(title: "Shared")
        try await waitForCreateCommit(owner, info.id)
        return info.id
    }

    /// Calls a member deprecated with the collection documents routes (#7044).
    @available(*, deprecated)
    func testACollectionMemberReadsTheCollectionAndItsId() async throws {
        let db3Id = try await heldDb3()
        let member = try await ctx.createTestUser(appId: live.app.appId)
        let console = try await live.console()
        let collection = try await console.collections.create(
            params: CreateCollectionParams(name: "source-\(UUID().uuidString.prefix(8))")
        )
        _ = try await console.collections.addDocument(collectionId: collection.collectionId, documentId: db3Id)
        _ = try await console.collections.addMember(
            collectionId: collection.collectionId, params: .user(member.userId, role: .viewer)
        )

        let client = try await live.client("member", models: [], token: member.jwt)
        let info = try await client.db3.get(db3Id)
        XCTAssertEqual(info.accessSource, .collection)
        XCTAssertEqual(info.accessSourceId, collection.collectionId)
        XCTAssertEqual(info.permission, .reader)

        let access = try await client.db3.validateAccess(db3Id)
        XCTAssertTrue(access.hasAccess)
        XCTAssertEqual(access.accessSource, "collection")
        XCTAssertEqual(access.accessSourceId, collection.collectionId)
    }

    func testAPlainGroupMemberReadsTheGroupAndItsId() async throws {
        let db3Id = try await heldDb3()
        let member = try await ctx.createTestUser(appId: live.app.appId)
        let group = try await ctx.createGroup(
            app: live.app, name: "readers", initialMembers: [(userId: member.userId, role: "member")]
        )
        _ = try await live.console().db3.permissions(db3Id).grantGroup(
            GrantGroupPermissionParams(groupId: group.groupId, permission: "reader")
        )

        let client = try await live.client("member", models: [], token: member.jwt)
        let info = try await client.db3.get(db3Id)
        XCTAssertEqual(info.accessSource, .group)
        XCTAssertEqual(info.accessSourceId, group.groupId)

        let access = try await client.db3.validateAccess(db3Id)
        XCTAssertTrue(access.hasAccess)
        XCTAssertEqual(access.accessSource, "group")
        XCTAssertEqual(access.accessSourceId, group.groupId)
    }

    /// Calls a member deprecated with the documents family.
    @available(*, deprecated)
    func testADocumentOwnersAccessCarriesNoSourceId() async throws {
        let documentId = try await ctx.createDocument(appId: live.app.appId, jwt: live.app.ownerJWT, title: "Mine")
        let owner = try await live.client("owner", models: [])
        let access = try await owner.documents.validateAccess(documentId: documentId)
        XCTAssertTrue(access.hasAccess)
        XCTAssertEqual(access.permission, .owner)
        XCTAssertNil(access.accessSourceId)
    }
}

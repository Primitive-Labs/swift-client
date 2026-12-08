import XCTest
@testable import JsBaoClient

// Resource metadata for users, groups and collections is soft-deleted
// (#5396): these live tests seed category configs over the removed routes and
// stamp `initialMetadata` on group and collection creates, so they are kept
// and compiled only under the condition no variant defines.
#if PRIMITIVE_SOFT_DELETED_APIS

/// Live tests for create-time `initialMetadata` on the Swift client's
/// collection-, database- and group-create surfaces (issue #1451, parity with
/// #1420; groups since #3983).
///
/// These cover what the Swift surface owns: the parameter reaches the server on
/// both create endpoints and the categories it names are stamped on the new
/// resource, and an invalid entry fails the whole create (all-or-nothing) so the
/// error surfaces to the Swift caller. The server-side rule semantics — the
/// `writeRule` waiver at create and the 10-category cap — are covered by
/// `tests/api/http/app-metadata-initial-create.test.ts`.
///
/// The Swift client has no metadata-categories API yet, so the category configs
/// and the read-back go through `TestContext.appRequest`.
final class InitialMetadataCreateTests: XCTestCase {
    var ctx: TestContext!
    var testApp: TestApp!
    var client: JsBaoClient!

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        testApp = try await ctx.createTestApp(name: "swift-initial-metadata")
        client = createTestClient(appId: testApp.appId, token: testApp.ownerJWT)
    }

    override func tearDown() async throws {
        await client?.destroy()
        await ctx.cleanup()
    }

    /// Define a metadata category config (owner-gated).
    private func createCategory(
        resourceType: String,
        category: String,
        field: String
    ) async throws {
        _ = try await ctx.appRequest(
            method: "POST",
            appId: testApp.appId,
            path: "/metadata-categories",
            body: [
                "resourceType": resourceType,
                "category": category,
                "schema": ["fields": [field: ["type": "string", "required": true]]],
                "readRule": "true",
                "writeRule": "true",
            ],
            jwt: testApp.ownerJWT
        )
    }

    private func readMetadata(
        resourceType: String,
        resourceId: String,
        category: String
    ) async throws -> [String: Any] {
        let result = try await ctx.appRequest(
            method: "GET",
            appId: testApp.appId,
            path: "/resources/\(resourceType)/\(resourceId)/metadata/\(category)",
            body: nil,
            jwt: testApp.ownerJWT
        )
        return (result["data"] as? [String: Any]) ?? [:]
    }

    /// Behavior 6: `collections.create` stamps the named category on the new
    /// collection in the same call.
    func testCollectionCreateStampsInitialMetadata() async throws {
        try await createCategory(resourceType: "collection", category: "gov", field: "tier")

        let created = try await client.collections.create(params: CreateCollectionParams(
            name: "gov-\(Int(Date().timeIntervalSince1970))",
            initialMetadata: ["gov": ["tier": .string("pro")]]
        ))
        XCTAssertFalse(created.collectionId.isEmpty)

        let stamped = try await readMetadata(
            resourceType: "collection",
            resourceId: created.collectionId,
            category: "gov"
        )
        XCTAssertEqual(stamped["tier"] as? String, "pro")
    }

    /// Behavior 8: an unknown category fails the whole create — the Swift call
    /// throws and no collection is left behind.
    @available(*, deprecated)
    func testCollectionCreateWithUnknownCategoryFailsAtomically() async throws {
        let name = "orphan-\(Int(Date().timeIntervalSince1970))"
        await XCTAssertThrowsErrorAsync(
            try await self.client.collections.create(params: CreateCollectionParams(
                name: name,
                initialMetadata: ["nonexistent": ["x": .string("1")]]
            )),
            "create with an unknown metadata category should fail"
        )

        let list = try await client.collections.listAll()
        XCTAssertFalse(list.items.contains { $0.name == name })
    }

    /// A group create stamps the named category on the new group. A session
    /// cannot create a group (#4735), so the group is created through the
    /// admin API (`TestContext.createGroup`, #4737), with the app owner as its
    /// custodian.
    func testGroupCreateStampsInitialMetadata() async throws {
        try await createCategory(resourceType: "group", category: "classLink", field: "classId")

        let created = try await ctx.createGroup(
            app: testApp,
            name: "Reading group",
            initialMetadata: ["classLink": ["classId": "class-A"]]
        )
        XCTAssertFalse(created.groupId.isEmpty)

        let stamped = try await readMetadata(
            resourceType: "group",
            resourceId: created.groupId,
            category: "classLink"
        )
        XCTAssertEqual(stamped["classId"] as? String, "class-A")
    }

    /// An unknown category fails the whole group create and no group is left
    /// behind: the Swift client's list does not find it.
    func testGroupCreateWithUnknownCategoryFailsAtomically() async throws {
        // The id is minted on success only (#4917), so the check is by name.
        let name = "Orphan-\(Int(Date().timeIntervalSince1970))"
        await XCTAssertThrowsErrorAsync(
            try await self.ctx.createGroup(
                app: self.testApp,
                name: name,
                initialMetadata: ["nonexistent": ["x": "1"]]
            ),
            "create with an unknown metadata category should fail"
        )

        let list = try await client.groups.list()
        XCTAssertFalse(list.items.contains { $0.name == name })
    }
}
#endif

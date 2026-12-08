import XCTest
@testable import JsBaoClient

/// #6707 behavior 19 — a `SHARE_LIMIT` refusal reaches a Swift caller as an
/// `HttpError` with the typed `shareLimit`, against the live dev server (which
/// enforces the limits).
///
/// `groupsPerCollection` (10 groups) is the limit a client reaches through
/// routes alone, so no counter is seeded: the collection gets ten group
/// members and the eleventh is refused.
final class ShareLimitLiveTests: XCTestCase {
    var ctx: TestContext!
    var testApp: TestApp!
    var client: JsBaoClient!

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        testApp = try await ctx.createTestApp(name: "swift-share-limit")
        client = createTestClient(appId: testApp.appId, token: testApp.ownerJWT)
    }

    override func tearDown() async throws {
        await client?.destroy()
        await ctx.cleanup()
    }

    private func groupMembers(_ collectionId: String) async throws -> [String] {
        try await client.collections.listMembers(collectionId: collectionId)
            .map(\.principal)
            .filter { $0.hasPrefix("group:") }
    }

    func testAnEleventhGroupIsRefusedWithTheTypedDetails() async throws {
        let collection = try await client.collections.create(
            params: CreateCollectionParams(name: "share-limit-\(UUID().uuidString.prefix(8))")
        )
        let id = collection.collectionId
        for index in 0..<10 {
            let groupId = try await ctx.createGroup(app: testApp, name: "limit-\(index)").groupId
            _ = try await client.collections.addGroupMember(collectionId: id, groupId: groupId, role: .viewer)
        }
        let before = try await groupMembers(id)
        XCTAssertEqual(before.count, 10)

        let eleventh = try await ctx.createGroup(app: testApp, name: "limit-10").groupId
        let refused = await httpRefusal(
            try await client.collections.addGroupMember(collectionId: id, groupId: eleventh, role: .viewer)
        )
        XCTAssertEqual(refused?.status, 409)
        XCTAssertEqual(refused?.serverCode, "SHARE_LIMIT")
        XCTAssertEqual(refused?.shareLimit, ShareLimitDetails(limit: .groupsPerCollection, max: 10, count: 10))

        let after = try await groupMembers(id)
        XCTAssertEqual(after.count, 10)
        XCTAssertFalse(after.contains("group:\(eleventh)"))
    }
}

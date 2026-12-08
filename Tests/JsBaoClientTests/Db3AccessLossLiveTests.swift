import XCTest
@testable import JsBaoClient

/// #6748 — a member's live db3 subscription, left open with no writes, turns
/// `gone` within seconds of the owner removing the member's access, against
/// the dev server. Both ways access goes are covered: a direct grant removed
/// with `db3.permissions(id).remove`, and a collection membership removed with
/// `collections.removeMember`. The server sends the member a `docMetadata`
/// frame with `action: "deleted"`; the client asks the db3's room again, and
/// the room's refusal turns the subscription `gone` with one `Db3GoneEvent`
/// (`reason: .permission`), as the JS client does.
@available(*, deprecated)
final class Db3AccessLossLiveTests: XCTestCase {

    private var ctx: TestContext!
    private var live: RecordLogLiveApp!
    /// Well inside the time a write-free subscription took to never turn gone
    /// (it stayed `live` after 120 s); a fresh subscribe is refused in under 1 s.
    private static let goneWithin: TimeInterval = 15

    private static let note = PrimitiveSchema(
        name: "Note", fields: ["id": FieldDescriptor(type: .id), "title": FieldDescriptor(type: .string)]
    )

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        let app = try await ctx.createTestApp(name: "swift-db3-access-loss-6748")
        live = try RecordLogLiveApp(ctx: ctx, app: app)
    }

    override func tearDown() async throws {
        await live?.destroy()
        await ctx?.cleanup()
    }

    private struct Member {
        let id: String
        let userId: String
        let client: JsBaoClient
        let handle: Db3Subscription
        let gone: ThreadSafeBox<[Db3GoneEvent]>
        let heardGone: EventSubscription
    }

    /// `member` subscribes to `id` and waits for it to be `live`; its gone events are recorded from then.
    private func subscribedLive(_ id: String, _ member: TestUser) async throws -> Member {
        let client = try await live.client("member", models: [Self.note], token: member.jwt)
        let handle = try client.db3.subscribe(id)
        try await handle.ready()
        try await eventually(description: "the subscription to be live") { handle.state.phase == .live }
        let gone = ThreadSafeBox<[Db3GoneEvent]>([])
        let heardGone = client.eventEmitter.subscribe(Db3GoneEvent.self) { event in
            guard event.id == id else { return }
            gone.mutate { $0.append(event) }
        }
        return Member(id: id, userId: member.userId, client: client, handle: handle, gone: gone, heardGone: heardGone)
    }

    /// With nothing written, the subscription turns `gone` for permission, once.
    private func turnsGoneForPermission(_ m: Member) async throws {
        try await eventually(timeout: Self.goneWithin, description: "the subscription to be gone") {
            m.handle.state.phase == .gone
        }
        try await eventually(description: "the gone event") { !m.gone.value.isEmpty }
        XCTAssertEqual(m.gone.value, [Db3GoneEvent(id: m.id, reason: .permission)])
        XCTAssertEqual(m.gone.value.first?.code, "DB3_ACCESS_REFUSED")
        XCTAssertEqual(m.handle.state.permission, .refused)
        XCTAssertEqual(m.handle.state.error?.code, "DB3_ACCESS_REFUSED")
        let state = try await m.client.db3.state(m.id)
        XCTAssertEqual(state.phase, .gone)
        XCTAssertEqual(state.pendingWrites, 0)
        m.heardGone.cancel()
    }

    func testADirectGrantRemovedTurnsAWriteFreeLiveSubscriptionGone() async throws {
        let id = try await live.db3Written(1, model: "Note")
        let owner = try await live.client("owner", models: [Self.note])
        let member = try await ctx.createTestUser(appId: live.app.appId)
        try await ctx.grantPermission(
            appId: live.app.appId, documentId: id, userId: member.userId, permission: "read-write", jwt: live.app.ownerJWT
        )
        let m = try await subscribedLive(id, member)

        try await owner.db3.permissions(id).remove(.userId(member.userId))

        try await turnsGoneForPermission(m)
    }

    func testACollectionMemberRemovedTurnsAWriteFreeLiveSubscriptionGone() async throws {
        let id = try await live.db3Written(1, model: "Note")
        let owner = try await live.client("owner", models: [Self.note])
        let member = try await ctx.createTestUser(appId: live.app.appId)
        let collection = try await owner.collections.create(
            params: CreateCollectionParams(name: "access-loss-\(UUID().uuidString.prefix(8))")
        )
        _ = try await owner.collections.addDocument(collectionId: collection.collectionId, documentId: id)
        _ = try await owner.collections.addMember(
            collectionId: collection.collectionId, params: .user(member.userId, role: .editor)
        )
        let m = try await subscribedLive(id, member)

        _ = try await owner.collections.removeMember(collectionId: collection.collectionId, principal: member.userId)

        try await turnsGoneForPermission(m)
    }

    /// Edge: the access goes while the member's client is offline. The
    /// subscription is not asked again until networking returns, then turns
    /// `gone` with nothing written, and nothing was sent for it meanwhile.
    func testAGrantRemovedWhileOfflineTurnsTheSubscriptionGoneOnceNetworkingReturns() async throws {
        let id = try await live.db3Written(1, model: "Note")
        let owner = try await live.client("owner", models: [Self.note])
        let member = try await ctx.createTestUser(appId: live.app.appId)
        try await ctx.grantPermission(
            appId: live.app.appId, documentId: id, userId: member.userId, permission: "read-write", jwt: live.app.ownerJWT
        )
        let m = try await subscribedLive(id, member)
        let sentOffline = ThreadSafeBox<[String]>([])
        let offline = ThreadSafeBox<Bool>(true)
        m.client.recordLogFrameSentForTest = { text in
            if offline.value, text.contains(id) { sentOffline.mutate { $0.append(text) } }
        }
        m.client.setNetworkMode(.offline)

        try await owner.db3.permissions(id).remove(.userId(member.userId))
        try await delay(2)
        XCTAssertEqual(sentOffline.value, [], "nothing is sent while offline")
        offline.mutate { $0 = false }
        m.client.setNetworkMode(.online)

        try await turnsGoneForPermission(m)
    }
}

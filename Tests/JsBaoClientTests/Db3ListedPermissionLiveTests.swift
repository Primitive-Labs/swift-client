import XCTest
@testable import JsBaoClient

/// #7757 — a member's access changed while their device was away, against the
/// dev server: the listing read as the device connects again gives the new
/// level to a db3 it holds and has not subscribed to.
///
/// - A reader made a writer: their saves are accepted.
/// - A writer made a reader: their saves are refused on the device.
final class Db3ListedPermissionLiveTests: XCTestCase {
    private var ctx: TestContext!
    private var live: RecordLogLiveApp!

    private static let note = PrimitiveSchema(
        name: "Note",
        fields: ["id": FieldDescriptor(type: .id), "title": FieldDescriptor(type: .string)]
    )

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        live = try RecordLogLiveApp(ctx: ctx, app: try await ctx.createTestApp(name: "swift-db3-listed-perm-7757"))
    }

    override func tearDown() async throws {
        await live?.destroy()
        await ctx?.cleanup()
    }

    /// The member's client after its level went from `before` to `after` while
    /// it was closed: connected, the level listed, the db3 held and not subscribed to.
    private func returned(from before: Db3Permission, to after: Db3Permission) async throws -> (client: JsBaoClient, id: String) {
        let owner = try await live.client("owner", models: [Self.note])
        let id = try await createdOnServer(owner, title: "Listed level").id
        let bob = try await ctx.createTestUser(appId: live.app.appId)
        _ = try await owner.db3.permissions(id).set(.user(bob.userId, permission: before.rawValue))
        let file = live.file("bob")
        let first = try await live.client("bob", models: [Self.note], token: bob.jwt, file: file)
        try await live.residentOn(first, id)
        let held = try await first.db3.state(id)
        XCTAssertEqual(held.permission, before)
        await first.destroy()

        _ = try await owner.db3.permissions(id).set(.user(bob.userId, permission: after.rawValue))
        let client = try await live.client("bob again", models: [Self.note], token: bob.jwt, file: file)
        try await eventually(timeout: 20, description: "the listing to bring \(after.rawValue)") {
            client.documentManager.getLocalMetadata(id)?.lastKnownPermission == after.rawValue
        }
        let state = try await client.db3.state(id)
        XCTAssertTrue(state.resident)
        XCTAssertFalse(state.subscribed)
        return (client, id)
    }

    func testAReaderMadeAWriterWhileAwaySavesToADb3NotSubscribedTo() async throws {
        let (client, id) = try await returned(from: .reader, to: .readWrite)
        try await eventually(timeout: 5, description: "a save to be accepted") {
            (try? self.live.member(client, id, "Note").save(id: "n1", values: ["title": .string("upgraded")])) != nil
        }
        let state = try await client.db3.state(id)
        XCTAssertEqual(state.permission, .readWrite)
        XCTAssertEqual(state.pendingWrites, 1)
        XCTAssertFalse(state.subscribed)
    }

    func testAWriterMadeAReaderWhileAwayIsRefusedOnADb3NotSubscribedTo() async throws {
        let (client, id) = try await returned(from: .readWrite, to: .reader)
        try await eventually(timeout: 5, description: "the held db3 to be read-only") {
            try self.live.binding(client, id).isReadOnly
        }
        XCTAssertThrowsError(try live.member(client, id, "Note").save(id: "n1", values: ["title": .string("downgraded")])) { error in
            XCTAssertEqual((error as? JsBaoError)?.code, .writeAccessDenied)
        }
        let state = try await client.db3.state(id)
        XCTAssertEqual(state.permission, .reader)
        XCTAssertEqual(state.pendingWrites, 0)
    }
}

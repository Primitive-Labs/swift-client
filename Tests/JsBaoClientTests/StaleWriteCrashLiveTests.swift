import XCTest
@testable import JsBaoClient

/// #6918 behavior 51 against a real room: the conflict list of a Swift
/// client with file storage survives a restart over the same file, and is
/// empty after a sign-out that wipes the device and a sign-in as the same
/// user. The room's `checkpoint` test route stands in for days passing, as in
/// `StaleWriteResendLiveTests`. The restart is graceful (`destroy()`); the
/// crash behaviors are proven in `StaleWriteCrashHermeticTests`.
@available(*, deprecated)
final class StaleWriteCrashLiveTests: XCTestCase {

    private var ctx: TestContext!
    private var live: RecordLogLiveApp!

    private static let sheet = PrimitiveSchema(
        name: "Sheet",
        fields: ["id": FieldDescriptor(type: .id), "f": FieldDescriptor(type: .string), "g": FieldDescriptor(type: .string)]
    )

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        let app = try await ctx.createTestApp(name: "swift-stale-crash")
        live = try RecordLogLiveApp(ctx: ctx, app: app)
    }

    override func tearDown() async throws {
        await live?.destroy()
        await ctx?.cleanup()
    }

    func testTheListSurvivesARestartWithFileStorageAndIsEmptyAfterSignOutAndSignInAsTheSameUser() async throws {
        let file = live.file("x")
        let x = try await live.client("x", models: [Self.sheet], file: file)
        let documentId = try await live.createDocument(x)
        let y = try await live.client("y", models: [Self.sheet])
        try await live.open(x, documentId)
        try await live.open(y, documentId)
        let sheetsX = try live.member(x, documentId, "Sheet")
        let sheetsY = try live.member(y, documentId, "Sheet")
        _ = try sheetsX.create(id: "kept", values: ["f": .string("f0"), "g": .string("g0")])
        try await live.settled(x, documentId)
        try await eventually(timeout: 30, description: "y holds the record") { sheetsY.find(id: "kept") != nil }

        // x writes `f` offline while y writes it online; then the room moves its floor past x's save.
        await x.goOffline()
        _ = try sheetsX.save(id: "kept", values: ["f": .string("mine")])
        _ = try sheetsY.save(id: "kept", values: ["f": .string("theirs")])
        try await live.settled(y, documentId)
        let room = try await live.route(documentId, "state")
        _ = try await live.route(documentId, "checkpoint", ["epochFloor": 0, "cursorFloor": room["lsn"] as? Int ?? 0, "keepWriters": true])
        await x.goOnline()

        try await eventually(timeout: 60, description: "the save listed") {
            try await x.staleWriteConflicts(documentId: documentId).count == 1
        }
        let listed = try await x.staleWriteConflicts(documentId: documentId)
        XCTAssertEqual(listed.first?.records.first?.reason, .changed)
        XCTAssertEqual(listed.first?.records.first?.fields, ["f"])
        await x.destroy()

        // A restart over the same file: the list is read from the store, before and after the db3 opens.
        let again = try await live.client("x", models: [Self.sheet], file: file)
        let afterRestart = try await again.staleWriteConflicts(documentId: documentId)
        XCTAssertEqual(afterRestart, listed, "the list survives the restart")
        try await live.open(again, documentId)
        let afterOpen = try await again.staleWriteConflicts(documentId: documentId)
        XCTAssertEqual(afterOpen, listed)

        // Signed out with the device wiped, then signed in again as the same user.
        try await again.logout(wipeLocal: true)
        again.updateToken(live.app.ownerJWT)
        await again.rebindUserScopedStorage()
        let afterSignIn = try await again.staleWriteConflicts(documentId: documentId)
        XCTAssertEqual(afterSignIn, [], "the sign-out wipe removed the list")
    }
}

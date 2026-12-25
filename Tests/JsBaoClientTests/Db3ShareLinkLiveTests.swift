import XCTest
@testable import JsBaoClient

/// #6686 behavior 43 (live) — a db3 share link through the Swift client,
/// against the dev server: the owner shares, a member opens by the link
/// (`useLink`), reads the db3, its records and a blob; the owner rotates; the
/// old link stops working, and the member opens again with the new one.
final class Db3ShareLinkLiveTests: XCTestCase {

    private var ctx: TestContext!
    private var live: RecordLogLiveApp!

    private static let note = PrimitiveSchema(
        name: "Note", fields: ["id": FieldDescriptor(type: .id), "title": FieldDescriptor(type: .string)]
    )

    private static let schema = """
    [models.Note]
    [models.Note.fields.id]
    type = "id"
    [models.Note.fields.title]
    type = "string"
    """

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        let app = try await ctx.createTestApp(name: "swift-db3-share-link-6686")
        live = try RecordLogLiveApp(ctx: ctx, app: app)
    }

    override func tearDown() async throws {
        await live?.destroy()
        await ctx?.cleanup()
    }

    /// A refusal as `(status, serverCode)`; `(nil, nil)` when the call answered.
    private func status(_ body: () async throws -> Void) async -> (Int?, String?) {
        do {
            try await body()
            return (nil, nil)
        } catch let error as HttpError {
            return (error.status, error.serverCode)
        } catch {
            return (-1, "\(error)")
        }
    }

    private func titles(_ client: JsBaoClient, _ db3Id: String) throws -> [String] {
        try XCTUnwrap(client.sharedModel("Note")?.member(docId: db3Id)).query().compactMap { $0["title"]?.stringValue }.sorted()
    }

    func testShareOpenByLinkReadABlobRotateAndOpenAgain() async throws {
        let owner = try await live.client("owner", models: [Self.note])
        let type = "swift-link-\(UUID().uuidString.prefix(6).lowercased())"
        _ = try await ctx.appRequest(
            method: "PUT", appId: live.app.appId, path: "/db3-types/\(type)", body: ["schema": Self.schema], jwt: live.app.consoleJWT
        )
        let db3Id = try await owner.db3.create(title: "Shared by link", type: type).id
        try owner.codegen.save(Self.note, id: RecordLogLiveApp.ulid(), values: ["title": .string("hello")], in: db3Id)
        let ownerSub = try owner.db3.subscribe(db3Id)
        try await ownerSub.ready()
        try await live.settled(owner, db3Id)
        ownerSub.dispose()
        let blob = try await owner.db3.blobs(db3Id).upload(
            data: Data("by link".utf8), options: BlobUploadSourceOptions(filename: "note.txt", contentType: "text/plain")
        )

        // Share: a keyed link.
        let shared = try await owner.db3.permissions(db3Id).setLinkAccess(.reader)
        XCTAssertEqual(shared.linkKeyed, true)
        let link = try XCTUnwrap(shared.link)
        XCTAssertEqual(try parseDb3Link(link).db3Id, db3Id)

        let member = try await ctx.createTestUser(appId: live.app.appId)
        let guest = try await live.client("guest", models: [Self.note], token: member.jwt)
        let byId = await status { _ = try await guest.db3.get(db3Id) }
        XCTAssertEqual(byId.0, 403, "the id alone admits nobody")

        // Open by the link.
        XCTAssertEqual(try guest.db3.useLink(link).db3Id, db3Id)
        let info = try await guest.db3.get(db3Id)
        XCTAssertEqual(info.permission, .reader)
        XCTAssertEqual(info.accessSource, .link)
        let sub = try guest.db3.subscribe(db3Id)
        try await sub.ready()
        try await eventually(timeout: 20, description: "the guest to read the note") {
            try self.titles(guest, db3Id) == ["hello"]
        }
        let bytes = try await guest.db3.blobs(db3Id).read(blobId: blob.blobId, force: true, retainLocal: false)
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self), "by link")
        let link1Meta = try await guest.db3.blobs(db3Id).get(blobId: blob.blobId)
        XCTAssertEqual(link1Meta.blobId, blob.blobId)

        // Rotate: the old link stops working at once.
        let rotated = try await owner.db3.permissions(db3Id).rotateLink()
        let newLink = try XCTUnwrap(rotated.link)
        XCTAssertNotEqual(newLink, link)
        XCTAssertEqual(rotated.linkAccess, .reader)
        let stale = await status { _ = try await guest.db3.get(db3Id) }
        XCTAssertEqual(stale.0, 403, "the old link is refused")
        sub.dispose()

        // Open again with the new link.
        _ = try guest.db3.useLink(newLink)
        let again = try await guest.db3.get(db3Id)
        XCTAssertEqual(again.accessSource, .link)
        let reopened = try guest.db3.subscribe(db3Id)
        try await reopened.ready()
        XCTAssertEqual(try titles(guest, db3Id), ["hello"])
        let reread = try await guest.db3.blobs(db3Id).read(blobId: blob.blobId, force: true, retainLocal: false)
        XCTAssertEqual(String(decoding: reread, as: UTF8.self), "by link")
        reopened.dispose()
    }
}

import XCTest
@testable import JsBaoClient

/// #5054 behaviors 8 to 12 — `client.db3.getOrCreateWithAlias` with
/// `permission` against the dev server, the Swift twin of the JS client's
/// #5022 suite.
///
/// - 8: the app's first user is refused a `reader` create of their own (no app
///   user has app authority, #6968); a holder at `reader`, set up by the
///   console, is refused a save after a subscribe and nothing lands.
/// - 9: an app user's `reader` create for another member is refused; a member
///   who holds `reader` reads the seeded rows and cannot write.
/// - 10: a member's `reader` create is refused 403 and creates nothing.
/// - 11: a member's default create is adopted as owner and writable.
/// - 12: an unknown level is 400 (a raw request; the Swift enum has no such case).
final class Db3AliasPermissionLiveTests: XCTestCase {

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
        let app = try await ctx.createTestApp(name: "swift-db3-alias-permission-5054")
        live = try RecordLogLiveApp(ctx: ctx, app: app)
    }

    override func tearDown() async throws {
        await live?.destroy()
        await ctx?.cleanup()
    }

    /// Push a db3 type of the Note schema, and answer its name.
    private func pushType() async throws -> String {
        let name = "swift-inbox-\(UUID().uuidString.prefix(6).lowercased())"
        _ = try await ctx.appRequest(
            method: "PUT", appId: live.app.appId, path: "/db3-types/\(name)", body: ["schema": Self.schema], jwt: live.app.consoleJWT
        )
        return name
    }

    private func aliasKey(_ base: String) -> String {
        "\(base)-\(UUID().uuidString.prefix(8).lowercased())"
    }

    /// The HTTP status a raw app request answered (`nil` for a 2xx).
    private func rawStatus(_ method: String, _ path: String, _ body: [String: Any]?, jwt: String) async -> Int? {
        do {
            _ = try await ctx.appRequest(method: method, appId: live.app.appId, path: path, body: body, jwt: jwt)
            return nil
        } catch let error as TestSetupError {
            let words = error.message.split(separator: " ")
            return words.count > 1 && words[0] == "HTTP" ? Int(words[1]) : -1
        } catch {
            return -1
        }
    }

    /// The HTTP status an alias create was refused with (`nil` when it answered).
    private func createStatus(_ client: JsBaoClient, _ options: Db3GetOrCreateWithAliasOptions) async -> Int? {
        do {
            _ = try await client.db3.getOrCreateWithAlias(options)
            return nil
        } catch {
            return (error as? HttpError)?.status ?? -1
        }
    }

    private func titles(_ client: JsBaoClient, _ db3Id: String) throws -> [String] {
        try XCTUnwrap(client.sharedModel("Note")?.member(docId: db3Id)).query().compactMap { $0["title"]?.stringValue }.sorted()
    }

    private func roomTitles(_ db3Id: String, jwt: String) async throws -> [String] {
        try await ctx.roomRows(appId: live.app.appId, documentId: db3Id, model: "Note", jwt: jwt)
            .values.compactMap { $0["title"] as? String }.sorted()
    }

    /// A subscribed reader's save: refused on the device (`.writeAccessDenied`),
    /// or handed back by the room (`WRITE_ACCESS_DENIED`). Answers which.
    private func refusedSave(_ client: JsBaoClient, _ db3Id: String) async throws -> String {
        let refusals = LockedBox<[Db3WriteRefusedEvent]>([])
        let heard = client.eventEmitter.subscribe(Db3WriteRefusedEvent.self) { event in refusals.withValue { $0.append(event) } }
        defer { heard.cancel() }
        do {
            try client.codegen.save(Self.note, id: RecordLogLiveApp.ulid(), values: ["title": .string("still?")], in: db3Id)
        } catch let error as JsBaoError {
            return error.code.rawValue
        }
        try await eventually(timeout: 20, description: "the room's refusal") { !refusals.value.isEmpty }
        return refusals.value[0].error.code.rawValue
    }

    /// A db3 `member` holds only a `reader` row on, as the console sets one up:
    /// held for the member, its owner row removed, then the row granted.
    private func readerDb3(for member: TestUser, title: String, type: String) async throws -> String {
        let console = live.app.consoleJWT
        let made = try await ctx.appRequest(
            method: "POST", appId: live.app.appId, path: "/db3",
            body: ["title": title, "type": type, "custodian": "user:\(member.userId)"], jwt: console
        )
        let db3Id = try XCTUnwrap(made["id"] as? String)
        _ = try await ctx.appRequest(
            method: "PUT", appId: live.app.appId, path: "/db3/\(db3Id)/owner-row", body: ["present": false], jwt: console
        )
        _ = try await ctx.appRequest(
            method: "PUT", appId: live.app.appId, path: "/db3/\(db3Id)/permissions",
            body: ["userId": member.userId, "permission": "reader"], jwt: console
        )
        return db3Id
    }

    // MARK: - Behavior 8

    /// No app user has app authority (#6968), so the first user's own reader
    /// create is refused; the reader-only holder is one the console sets up.
    func testAReaderOnlyHolderIsRefusedASaveAfterASubscribeAndTheFirstUsersOwnReaderCreateIsRefused() async throws {
        let type = try await pushType()
        let owner = try await live.client("owner", models: [Self.note])
        let refusedCreate = await createStatus(owner, Db3GetOrCreateWithAliasOptions(
            alias: AliasRef(scope: .user, aliasKey: aliasKey("own-reader")), title: "Read-only for me", type: type, permission: .reader
        ))
        XCTAssertEqual(refusedCreate, 403)
        let stored = try await owner.db3.stored()
        XCTAssertEqual(stored, [], "the refused create leaves nothing on the device")

        let holder = try await ctx.createTestUser(appId: live.app.appId)
        let db3Id = try await readerDb3(for: holder, title: "Read-only for me", type: type)
        let client = try await live.client("holder", models: [Self.note], token: holder.jwt)
        let read = try await client.db3.get(db3Id)
        XCTAssertEqual(read.permission, .reader)
        let handle = try client.db3.subscribe(db3Id)
        try await handle.ready()
        let subscribed = try await client.db3.state(db3Id)
        XCTAssertEqual(subscribed.permission, .reader)

        let frames = LockedBox<[String]>([])
        client.recordLogFrameSentForTest = { text in
            guard let frame = RecordLogJSON.parse(text)?.objectValue, frame["documentId"]?.stringValue == db3Id,
                  let kind = frame["type"]?.stringValue, kind.hasPrefix("record.") else { return }
            frames.withValue { $0.append(kind) }
        }
        XCTAssertThrowsError(
            try client.codegen.save(Self.note, id: RecordLogLiveApp.ulid(), values: ["title": .string("mine?")], in: db3Id)
        ) { error in
            XCTAssertEqual((error as? JsBaoError)?.code, .writeAccessDenied)
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(frames.value, [], "no record frame for a refused save")
        client.recordLogFrameSentForTest = nil
        let pending = try await client.db3.state(db3Id).pendingWrites
        XCTAssertEqual(pending, 0)
        let room = try await roomTitles(db3Id, jwt: holder.jwt)
        XCTAssertEqual(room, [])
        handle.dispose()
    }

    // MARK: - Behavior 9

    func testAnAppUsersReaderCreateForAMemberIsRefusedAndAReaderReadsButCannotWrite() async throws {
        let type = try await pushType()
        let member = try await ctx.createTestUser(appId: live.app.appId)
        let owner = try await live.client("owner", models: [Self.note])
        let refusedCreate = await createStatus(owner, Db3GetOrCreateWithAliasOptions(
            alias: AliasRef(scope: .user, aliasKey: aliasKey("member-inbox"), userId: member.userId),
            title: "Member's inbox", type: type, permission: .reader
        ))
        XCTAssertEqual(refusedCreate, 403)
        let stored = try await owner.db3.stored()
        XCTAssertEqual(stored, [], "the first user's device keeps nothing")

        // The first user holds no grant on the member's db3; the console, which writes any db3, seeds it.
        let db3Id = try await readerDb3(for: member, title: "Member's inbox", type: type)
        let seed: [String: Any] = ["id": RecordLogLiveApp.ulid(), "data": ["title": "seeded"]]
        let refused = await rawStatus("POST", "/db3/\(db3Id)/records/Note", seed, jwt: live.app.ownerJWT)
        XCTAssertEqual(refused, 403)
        let seeded = await rawStatus("POST", "/db3/\(db3Id)/records/Note", seed, jwt: live.app.consoleJWT)
        XCTAssertNil(seeded, "seeded as the console")

        let reader = try await live.client("member", models: [Self.note], token: member.jwt)
        let read = try await reader.db3.get(db3Id)
        XCTAssertEqual(read.permission, .reader)
        let handle = try reader.db3.subscribe(db3Id)
        try await handle.ready()
        try await eventually(timeout: 20, description: "the seeded row on the member's device") {
            try self.titles(reader, db3Id) == ["seeded"]
        }
        let outcome = try await refusedSave(reader, db3Id)
        XCTAssertTrue(["ACCESS_DENIED", "WRITE_ACCESS_DENIED"].contains(outcome), outcome)
        try await Task.sleep(nanoseconds: 500_000_000)
        let room = try await roomTitles(db3Id, jwt: member.jwt)
        XCTAssertEqual(room, ["seeded"], "nothing the member wrote landed")
        handle.dispose()
    }

    // MARK: - Behavior 10

    func testAMembersReaderCreateIsRefusedAndCreatesNothing() async throws {
        let member = try await ctx.createTestUser(appId: live.app.appId)
        let client = try await live.client("member", models: [Self.note], token: member.jwt)
        let failures = LockedBox<[Db3CreateFailedEvent]>([])
        let heard = client.eventEmitter.subscribe(Db3CreateFailedEvent.self) { event in failures.withValue { $0.append(event) } }
        defer { heard.cancel() }
        let before = try await client.db3.listMine().items.count
        do {
            _ = try await client.db3.getOrCreateWithAlias(Db3GetOrCreateWithAliasOptions(
                alias: AliasRef(scope: .user, aliasKey: aliasKey("mine")), title: "Mine", permission: .reader
            ))
            XCTFail("a member's reader create should be refused")
        } catch let error as HttpError {
            XCTAssertEqual(error.status, 403)
        }
        try await eventually(description: "the refusal event") { !failures.value.isEmpty }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(failures.value.count, 1)
        let after = try await client.db3.listMine().items.count
        XCTAssertEqual(after, before, "no db3 created")
        let stored = try await client.db3.stored()
        XCTAssertEqual(stored, [])
    }

    // MARK: - Behavior 11

    func testAMembersDefaultCreateIsAdoptedAsOwnerAndWritable() async throws {
        let type = try await pushType()
        let member = try await ctx.createTestUser(appId: live.app.appId)
        let client = try await live.client("member", models: [Self.note], token: member.jwt)
        let result = try await client.db3.getOrCreateWithAlias(Db3GetOrCreateWithAliasOptions(
            alias: AliasRef(scope: .user, aliasKey: aliasKey("mine")), title: "Mine", type: type
        ))
        XCTAssertTrue(result.created)
        XCTAssertEqual(result.db3?.custodian, "user:\(member.userId)")
        let state = try await client.db3.state(result.id)
        XCTAssertTrue(state.resident)
        XCTAssertEqual(state.permission, .owner)
        try client.codegen.save(Self.note, id: RecordLogLiveApp.ulid(), values: ["title": .string("writable")], in: result.id)
        XCTAssertEqual(try titles(client, result.id), ["writable"])
        let handle = try client.db3.subscribe(result.id)
        try await handle.ready()
        try await live.settled(client, result.id)
        let room = try await roomTitles(result.id, jwt: member.jwt)
        XCTAssertEqual(room, ["writable"])
        handle.dispose()
    }

    // MARK: - Behavior 12

    func testAnUnknownLevelIsRefused400() async throws {
        let status = await rawStatus(
            "POST", "/db3/get-or-create-with-alias",
            ["alias": ["scope": "user", "aliasKey": aliasKey("admin-level")], "title": "Admin?", "permission": "admin"],
            jwt: live.app.ownerJWT
        )
        XCTAssertEqual(status, 400)
    }
}

import XCTest
@testable import JsBaoClient

/// The collection and group response models decode when the server stops
/// sending the deprecated role-compatibility fields (#6639): `collectionType`,
/// `groupType`, the collection `permission` and `addedBy`. Each field keeps its
/// name and declared type and reads a fallback when absent or `null`.
///
/// Server-free, like `CollectionRoleSurfacesHermeticTests`: no server omits
/// these fields until their removal (#4718), so the bodies under test are
/// inline JSON, a `RecordingTransport` answer, or a recorded fixture with its
/// deprecated keys removed. Tests that read a deprecated field are marked
/// `@available(*, deprecated)`.
final class RoleCompatFieldsAbsent6639HermeticTests: XCTestCase {

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    private static let collectionRow = """
    "collectionId":"c1","appId":"a1","name":"Shelf","documentCount":2,
    "createdAt":"2026-01-01T00:00:00Z","createdBy":"u1","modifiedAt":"2026-01-01T00:00:00Z"
    """

    private static let groupRow = """
    "appId":"a1","groupId":"g1","name":"Team","memberCount":3,
    "createdAt":"2026-01-01T00:00:00Z","createdBy":"u1","modifiedAt":"2026-01-01T00:00:00Z"
    """

    private static let roles: [(CollectionRole, String)] = [
        (.viewer, "reader"), (.contributor, "reader"),
        (.editor, "read-write"), (.manager, "read-write"), (.owner, "read-write"),
    ]

    // MARK: - Behavior 1: a collection without collectionType

    @available(*, deprecated)
    func testCollectionInfoDecodesWithoutCollectionType() throws {
        let alone = try decode(CollectionInfo.self, "{\(Self.collectionRow),\"role\":\"owner\"}")
        XCTAssertEqual(alone.collectionType, "default")
        XCTAssertEqual(alone.collectionId, "c1")
        XCTAssertEqual(alone.role, .owner)

        let page = try decode(CollectionInfoPage.self, """
        {"items":[{\(Self.collectionRow)}],"hasMore":false}
        """)
        XCTAssertEqual(page.items.count, 1)
        XCTAssertEqual(page.items[0].collectionType, "default")
    }

    // MARK: - Behavior 2: the getAccess rows

    @available(*, deprecated)
    func testAccessRowsDecodeWithoutCompatFields() throws {
        let group = try decode(CollectionGroupPermissionInfo.self, """
        {"collectionId":"c1","groupId":"g1","role":"viewer",
         "grantedAt":"2026-01-01T00:00:00Z","grantedBy":"u1"}
        """)
        XCTAssertEqual(group.groupType, "")
        XCTAssertEqual(group.groupId, "g1")

        let member = try decode(CollectionMemberInfo.self, """
        {"userId":"u2","role":"editor","addedAt":"2026-01-01T00:00:00Z"}
        """)
        XCTAssertEqual(member.addedBy, "")
        XCTAssertEqual(member.userId, "u2")

        let access = try decode(CollectionAccessInfo.self, """
        {"groups":[{"collectionId":"c1","groupId":"g1","role":"manager",
                    "grantedAt":"2026-01-01T00:00:00Z","grantedBy":"u1"}],
         "members":[{"userId":"u1","role":"owner"}]}
        """)
        XCTAssertEqual(access.groups.first?.groupType, "")
        XCTAssertEqual(access.groups.first?.role, .manager)
        XCTAssertEqual(access.members.first?.addedBy, "")
        XCTAssertEqual(access.members.first?.role, .owner)
    }

    // MARK: - Behavior 3: listMembers / setMemberRole rows

    @available(*, deprecated)
    func testMemberEntryDecodesWithoutCompatFields() throws {
        let rows = try decode(ItemsEnvelope<CollectionMemberEntry>.self, """
        {"items":[
          {"principal":"u1","userId":"u1","role":"owner","addedAt":"2026-01-01T00:00:00Z"},
          {"principal":"group:g1","groupId":"g1","role":"viewer"}
        ]}
        """).items
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].userId, "u1")
        XCTAssertEqual(rows[0].role, .owner)
        XCTAssertNil(rows[0].addedBy)
        XCTAssertEqual(rows[1].groupId, "g1")
        XCTAssertEqual(rows[1].role, .viewer)
        // E: a group row with no groupType reads nil, as before.
        XCTAssertNil(rows[1].groupType)
    }

    // MARK: - Behavior 4 and E5: the collection add results

    @available(*, deprecated)
    func testCollectionAddResultsDecodeWithoutCompatFields() throws {
        let direct = try decode(CollectionAddMemberResult.self, """
        {"status":"added","userId":"u2","principal":"u2","role":"viewer","addedAt":"2026-01-01T00:00:00Z"}
        """)
        guard case let .direct(row) = direct else { return XCTFail("expected a direct add") }
        XCTAssertEqual(row.addedBy, "")
        XCTAssertEqual(row.userId, "u2")

        let deferred = try decode(CollectionAddMemberResult.self, """
        {"status":"pending_signup","email":"e@example.com","role":"editor",
         "appInvitationCreated":true,"deferredId":"d1","expiresAt":"2026-02-01T00:00:00Z",
         "collectionId":"c1","invitationId":"i1","inviteToken":null}
        """)
        guard case let .deferred(pending) = deferred else { return XCTFail("expected a deferred add") }
        XCTAssertEqual(pending.deferredId, "d1")
        XCTAssertEqual(pending.role, .editor)

        let group = try decode(CollectionGroupMemberAdd.self, """
        {"status":"added","principal":"group:g1","groupId":"g1","role":"manager","addedAt":"2026-01-01T00:00:00Z"}
        """)
        XCTAssertEqual(group.groupType, "")
        XCTAssertEqual(group.addedBy, "")
        XCTAssertEqual(group.role, .manager)
    }

    // MARK: - Behavior 5: pending collection invitations

    @available(*, deprecated)
    func testPendingCollectionInvitationDecodesWithoutPermission() throws {
        let rows = try decode(ItemsEnvelope<PendingCollectionInvitationEntry>.self, """
        [{"email":"e@example.com","role":"contributor","invitationId":"i1",
          "createdAt":"2026-01-01T00:00:00Z","expiresAt":"2026-02-01T00:00:00Z","addedBy":"u1"}]
        """).items
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].role, .contributor)
        XCTAssertEqual(rows[0].permission, .reader)
    }

    // MARK: - Behavior 6: the group models

    @available(*, deprecated)
    func testGroupModelsDecodeWithoutCompatFields() throws {
        let group = try decode(GroupInfo.self, "{\(Self.groupRow)}")
        XCTAssertEqual(group.groupType, "")
        XCTAssertEqual(group.groupId, "g1")

        let page = try decode(PaginatedResult<GroupInfo>.self, """
        {"items":[{\(Self.groupRow)}],"hasMore":false}
        """)
        XCTAssertEqual(page.items.map(\.groupType), [""])

        let member = try decode(GroupMemberInfo.self, """
        {"userId":"u2","role":"member","addedAt":"2026-01-01T00:00:00Z"}
        """)
        XCTAssertEqual(member.addedBy, "")
        XCTAssertEqual(member.role, "member")

        let memberships = try decode([GroupMembershipInfo].self, """
        [{"groupId":"g1","name":"Team","role":"manager","addedAt":"2026-01-01T00:00:00Z"}]
        """)
        XCTAssertEqual(memberships.first?.groupType, "")
        XCTAssertEqual(memberships.first?.addedBy, "")
        XCTAssertEqual(memberships.first?.role, "manager")
    }

    // MARK: - Behavior 7 and E5: the group add results

    func testGroupAddResultsDecodeWithoutCompatFields() throws {
        let direct = try decode(GroupAddMemberResult.self, """
        {"status":"added","userId":"u2","role":"member","addedAt":"2026-01-01T00:00:00Z"}
        """)
        guard case let .direct(row) = direct else { return XCTFail("expected a direct add") }
        XCTAssertEqual(row.addedBy, "")
        XCTAssertEqual(row.role, .member)

        let deferred = try decode(GroupAddMemberResult.self, """
        {"status":"pending_signup","email":"e@example.com","appInvitationCreated":true,
         "deferredId":"d1","expiresAt":"2026-02-01T00:00:00Z","groupId":"g1",
         "role":"member","invitationId":"i1","inviteToken":null}
        """)
        guard case let .deferred(pending) = deferred else { return XCTFail("expected a deferred add") }
        XCTAssertEqual(pending.groupType, "")
        XCTAssertEqual(pending.groupId, "g1")
    }

    // MARK: - Behavior 8: other response types of the same shape

    func testOtherGroupShapedRowsDecodeWithoutCompatFields() throws {
        let grant = try decode(DocumentGroupPermissionEntry.self, """
        {"documentId":"d1","groupId":"g1","permission":"reader",
         "grantedAt":"2026-01-01T00:00:00Z","grantedBy":"u1"}
        """)
        XCTAssertEqual(grant.groupType, "")
        XCTAssertEqual(grant.permission, .reader)

        let deferred = try decode([DeferredGrant].self, """
        [{"deferredId":"d1","type":"group","email":"e@example.com","groupId":"g1",
          "createdAt":"2026-01-01T00:00:00Z","expiresAt":"2026-02-01T00:00:00Z"}]
        """)
        guard case let .group(row)? = deferred.first else { return XCTFail("expected a group grant") }
        XCTAssertEqual(row.groupType, "")
        XCTAssertEqual(row.addedBy, "")
        XCTAssertEqual(row.groupId, "g1")
    }

    // MARK: - Behavior 9: an absent collection permission follows role

    @available(*, deprecated)
    func testAbsentCollectionPermissionReadsTheLevelForTheRole() throws {
        for (role, level) in Self.roles {
            let entry = try decode(CollectionMemberEntry.self, """
            {"principal":"u1","userId":"u1","role":"\(role.rawValue)"}
            """)
            XCTAssertEqual(entry.permission.rawValue, level, "CollectionMemberEntry \(role)")
        }

        let group = try decode(CollectionGroupPermissionInfo.self, """
        {"collectionId":"c1","groupId":"g1","role":"manager","grantedAt":"t","grantedBy":"u1"}
        """)
        XCTAssertEqual(group.permission, .readWrite)
        let member = try decode(CollectionMemberInfo.self, #"{"userId":"u2","role":"viewer"}"#)
        XCTAssertEqual(member.permission, .reader)
        let invitation = try decode(PendingCollectionInvitationEntry.self, """
        {"email":"e@example.com","role":"editor","invitationId":"i1","createdAt":"t","expiresAt":"t"}
        """)
        XCTAssertEqual(invitation.permission, .readWrite)
        let direct = try decode(DirectCollectionAdd.self, #"{"status":"added","userId":"u2","role":"owner"}"#)
        XCTAssertEqual(direct.permission, .readWrite)
        let deferred = try decode(DeferredCollectionAdd.self, """
        {"status":"pending_signup","email":"e@example.com","role":"contributor","appInvitationCreated":true,
         "deferredId":"d1","expiresAt":"t","collectionId":"c1","invitationId":"i1"}
        """)
        XCTAssertEqual(deferred.permission, .reader)
        let groupAdd = try decode(CollectionGroupMemberAdd.self, """
        {"status":"added","principal":"group:g1","groupId":"g1","role":"editor"}
        """)
        XCTAssertEqual(groupAdd.permission, .readWrite)

        // No role either: reader.
        let bare = try decode(CollectionMemberInfo.self, #"{"userId":"u2"}"#)
        XCTAssertEqual(bare.permission, .reader)
        let bareAdd = try decode(DirectCollectionAdd.self, #"{"status":"added","userId":"u2"}"#)
        XCTAssertEqual(bareAdd.permission, .reader)
    }

    // MARK: - Behavior 10: null reads like absent

    @available(*, deprecated)
    func testNullAddedByReadsTheFallback() throws {
        let member = try decode(CollectionMemberInfo.self, """
        {"userId":"u2","permission":"reader","role":"viewer","addedBy":null}
        """)
        XCTAssertEqual(member.addedBy, "")
        let direct = try decode(DirectCollectionAdd.self, """
        {"status":"added","userId":"u2","role":"viewer","permission":"reader","addedBy":null}
        """)
        XCTAssertEqual(direct.addedBy, "")
        let groupMember = try decode(GroupMemberInfo.self, #"{"userId":"u2","role":"member","addedBy":null}"#)
        XCTAssertEqual(groupMember.addedBy, "")
        let membership = try decode(GroupMembershipInfo.self, """
        {"groupType":null,"groupId":"g1","name":"Team","role":"member","addedBy":null}
        """)
        XCTAssertEqual(membership.addedBy, "")
        XCTAssertEqual(membership.groupType, "")
        let collection = try decode(CollectionInfo.self, "{\(Self.collectionRow),\"collectionType\":null}")
        XCTAssertEqual(collection.collectionType, "default")
    }

    // MARK: - Behavior 11: the calls return instead of throwing

    func testCallsReturnTheirModelsWithoutCompatFields() async throws {
        let listing = RecordingTransport(json: """
        {"items":[{\(Self.collectionRow),"role":"editor"}],"hasMore":false}
        """)
        let listed = try await CollectionsAPI(transport: listing).list()
        XCTAssertEqual(listing.lastCall?.path, "/collections")
        XCTAssertEqual(listed.items.map(\.collectionId), ["c1"])
        XCTAssertEqual(listed.items.map(\.name), ["Shelf"])
        XCTAssertEqual(listed.items.first?.role, .editor)

        let members = RecordingTransport(json: """
        {"items":[{"principal":"u1","userId":"u1","role":"owner"},
                  {"principal":"group:g1","groupId":"g1","role":"viewer"}]}
        """)
        let rows = try await CollectionsAPI(transport: members).listMembers(collectionId: "c1")
        XCTAssertEqual(rows.map(\.principal), ["u1", "group:g1"])
        XCTAssertEqual(rows.map(\.role), [.owner, .viewer])

        let adds = RecordingTransport(json: """
        {"status":"added","userId":"u2","principal":"u2","role":"contributor"}
        """)
        let added = try await CollectionsAPI(transport: adds)
            .addMember(collectionId: "c1", params: .user("u2", role: .contributor))
        guard case let .direct(direct) = added else { return XCTFail("expected a direct add") }
        XCTAssertEqual(direct.userId, "u2")
        XCTAssertEqual(direct.role, .contributor)

        let groups = RecordingTransport(json: "{\(Self.groupRow)}")
        let group = try await GroupsAPI(transport: groups).get(groupId: "g1")
        XCTAssertEqual(groups.lastCall?.path, "/groups/g1")
        XCTAssertEqual(group.groupId, "g1")
        XCTAssertEqual(group.name, "Team")
        XCTAssertEqual(group.memberCount, 3)
    }

    // MARK: - Behavior 12: every affected recorded response, keys removed

    private static var fixtureDirectory: URL {
        var url = URL(fileURLWithPath: #filePath)
        // .../Tests/JsBaoClientTests/API/<this file>
        url.deleteLastPathComponent()
        url.deleteLastPathComponent()
        return url.appendingPathComponent("Fixtures/RoleCompatResponses")
    }

    private struct Recorded<Body: Decodable>: Decodable {
        let body: Body
    }

    private typealias Decode = (Data) throws -> Void

    private static func model<T: Decodable>(_ type: T.Type) -> Decode {
        { data in _ = try JSONDecoder().decode(Recorded<T>.self, from: data) }
    }

    /// Each recorded response that carries a deprecated key, the keys to
    /// remove from its body, and the model the baseline decode table names.
    /// `CollectionDocumentInfo.addedBy` and the document and database
    /// `permission` levels are not compatibility fields and stay.
    private static var strippedFixtures: [(String, Set<String>, Decode)] { [
        ("collections.addMember.again", ["permission", "addedBy"], model(CollectionAddMemberResult.self)),
        ("collections.addMember.email", ["permission"], model(CollectionAddMemberResult.self)),
        ("collections.addMember.readWrite", ["permission", "addedBy"], model(CollectionAddMemberResult.self)),
        ("collections.addMember.reader", ["permission", "addedBy"], model(CollectionAddMemberResult.self)),
        ("collections.create", ["collectionType"], model(CollectionInfo.self)),
        ("collections.create.withType", ["collectionType"], model(CollectionInfo.self)),
        ("collections.get", ["collectionType"], model(CollectionInfo.self)),
        ("collections.update", ["collectionType"], model(CollectionInfo.self)),
        ("collections.getAccess", ["groupType", "permission", "addedBy"], model(CollectionAccessInfo.self)),
        ("collections.grantGroupPermission", ["groupType", "permission"], model(CollectionGroupPermissionInfo.self)),
        ("collections.list", ["collectionType", "permission"], model(CollectionInfoPage.self)),
        ("collections.list.asReader", ["collectionType", "permission"], model(CollectionInfoPage.self)),
        ("collections.listAll", ["collectionType"], model(CollectionInfoPage.self)),
        ("collections.listPendingInvitations", ["permission"], model(ItemsEnvelope<PendingCollectionInvitationEntry>.self)),
        ("documents.grantGroupPermission", ["groupType"], model(DocumentGroupPermissionEntry.self)),
        ("documents.listGroupPermissions", ["groupType"], model([DocumentGroupPermissionEntry].self)),
        ("groups.addMember.again", ["addedBy"], model(GroupAddMemberResult.self)),
        ("groups.addMember.email", ["groupType"], model(GroupAddMemberResult.self)),
        ("groups.addMember.userId", ["addedBy"], model(GroupAddMemberResult.self)),
        ("groups.create", ["groupType"], model(GroupInfo.self)),
        ("groups.get", ["groupType"], model(GroupInfo.self)),
        ("groups.update", ["groupType"], model(GroupInfo.self)),
        ("groups.list", ["groupType"], model(PaginatedResult<GroupInfo>.self)),
        ("groups.list.includeSystem", ["groupType"], model(PaginatedResult<GroupInfo>.self)),
        ("groups.listMembers", ["addedBy"], model(PaginatedResult<GroupMemberInfo>.self)),
        ("groups.listMembers.asMember", ["addedBy"], model(PaginatedResult<GroupMemberInfo>.self)),
        ("groups.listMembers.profiles", ["addedBy"], model(PaginatedResult<GroupMemberInfo>.self)),
        ("groups.listUserMemberships", ["groupType", "addedBy"], model([GroupMembershipInfo].self)),
    ] }

    private static func removing(_ keys: Set<String>, from value: JSONValue) -> (JSONValue, Int) {
        switch value {
        case let .object(fields):
            var kept: [String: JSONValue] = [:]
            var removed = 0
            for (key, field) in fields {
                if keys.contains(key) {
                    removed += 1
                    continue
                }
                let (stripped, count) = removing(keys, from: field)
                kept[key] = stripped
                removed += count
            }
            return (.object(kept), removed)
        case let .array(items):
            var removed = 0
            let stripped = items.map { item -> JSONValue in
                let (value, count) = removing(keys, from: item)
                removed += count
                return value
            }
            return (.array(stripped), removed)
        default:
            return (value, 0)
        }
    }

    func testEveryAffectedRecordedResponseDecodesWithoutItsCompatKeys() throws {
        let fixtures = Self.strippedFixtures
        XCTAssertGreaterThanOrEqual(fixtures.count, 25, "expected every affected recorded response")
        for (name, keys, decode) in fixtures {
            let data = try Data(contentsOf: Self.fixtureDirectory.appendingPathComponent("\(name).json"))
            guard case var .object(recorded) = try JSONDecoder().decode(JSONValue.self, from: data),
                  let body = recorded["body"] else {
                XCTFail("\(name): not a recorded response")
                continue
            }
            let (stripped, removed) = Self.removing(keys, from: body)
            XCTAssertGreaterThan(removed, 0, "\(name) carries none of \(keys.sorted())")
            recorded["body"] = stripped
            let rewritten = try JSONEncoder().encode(JSONValue.object(recorded))
            XCTAssertNoThrow(try decode(rewritten), "\(name) does not decode without \(keys.sorted())")
        }
    }

    // MARK: - Behavior 13: sent values read as sent

    @available(*, deprecated)
    func testSentValuesReadAsSent() throws {
        let collection = try decode(CollectionInfo.self, """
        {\(Self.collectionRow),"collectionType":"legacy","role":"viewer","permission":"read-write"}
        """)
        XCTAssertEqual(collection.collectionType, "legacy")
        XCTAssertEqual(collection.permission, .readWrite)

        let groupGrant = try decode(CollectionGroupPermissionInfo.self, """
        {"collectionId":"c1","groupType":"team","groupId":"g1","permission":"read-write","role":"viewer",
         "grantedAt":"t","grantedBy":"u1"}
        """)
        XCTAssertEqual(groupGrant.groupType, "team")
        XCTAssertEqual(groupGrant.permission, .readWrite)

        let member = try decode(CollectionMemberInfo.self, """
        {"userId":"u2","permission":"read-write","role":"viewer","addedBy":"u9"}
        """)
        XCTAssertEqual(member.permission, .readWrite)
        XCTAssertEqual(member.addedBy, "u9")

        let invitation = try decode(PendingCollectionInvitationEntry.self, """
        {"email":"e@example.com","role":"owner","permission":"reader","invitationId":"i1","createdAt":"t","expiresAt":"t"}
        """)
        XCTAssertEqual(invitation.permission, .reader)

        let direct = try decode(DirectCollectionAdd.self, """
        {"status":"added","userId":"u2","role":"owner","permission":"reader","addedBy":"u9"}
        """)
        XCTAssertEqual(direct.permission, .reader)
        XCTAssertEqual(direct.addedBy, "u9")

        let deferred = try decode(DeferredCollectionAdd.self, """
        {"status":"pending_signup","email":"e@example.com","role":"viewer","permission":"read-write",
         "appInvitationCreated":true,"deferredId":"d1","expiresAt":"t","collectionId":"c1","invitationId":"i1"}
        """)
        XCTAssertEqual(deferred.permission, .readWrite)

        let groupAdd = try decode(CollectionGroupMemberAdd.self, """
        {"status":"added","principal":"group:g1","groupId":"g1","groupType":"_app","role":"viewer",
         "permission":"read-write","addedBy":"u9"}
        """)
        XCTAssertEqual(groupAdd.groupType, "_app")
        XCTAssertEqual(groupAdd.permission, .readWrite)
        XCTAssertEqual(groupAdd.addedBy, "u9")

        let entry = try decode(CollectionMemberEntry.self, """
        {"principal":"u1","userId":"u1","role":"viewer","permission":"read-write"}
        """)
        XCTAssertEqual(entry.permission, .readWrite)

        let group = try decode(GroupInfo.self, "{\(Self.groupRow),\"groupType\":\"team\"}")
        XCTAssertEqual(group.groupType, "team")

        let groupMember = try decode(GroupMemberInfo.self, #"{"userId":"u2","addedBy":"u9"}"#)
        XCTAssertEqual(groupMember.addedBy, "u9")

        let membership = try decode(GroupMembershipInfo.self, """
        {"groupType":"team","groupId":"g1","name":"Team","addedBy":"u9"}
        """)
        XCTAssertEqual(membership.groupType, "team")
        XCTAssertEqual(membership.addedBy, "u9")

        let directGroup = try decode(DirectGroupAdd.self, #"{"status":"added","userId":"u2","addedBy":"u9"}"#)
        XCTAssertEqual(directGroup.addedBy, "u9")

        let deferredGroup = try decode(DeferredGroupAdd.self, """
        {"status":"pending_signup","email":"e@example.com","appInvitationCreated":true,"deferredId":"d1",
         "expiresAt":"t","groupType":"team","groupId":"g1","invitationId":"i1"}
        """)
        XCTAssertEqual(deferredGroup.groupType, "team")

        let documentGrant = try decode(DocumentGroupPermissionEntry.self, """
        {"documentId":"d1","groupType":"_col-reader","groupId":"g1","permission":"reader","grantedAt":"t","grantedBy":"u1"}
        """)
        XCTAssertEqual(documentGrant.groupType, "_col-reader")

        let deferredGrant = try decode(DeferredGroupGrant.self, """
        {"deferredId":"d1","type":"group","email":"e@example.com","groupType":"team","groupId":"g1",
         "addedBy":"u9","createdAt":"t","expiresAt":"t"}
        """)
        XCTAssertEqual(deferredGrant.groupType, "team")
        XCTAssertEqual(deferredGrant.addedBy, "u9")
    }

    // MARK: - Behavior 15: every fallback carries the removal marker

    /// Where each compatibility field's fallback lives, by file, type and
    /// field: 22 required fields and `CollectionInfo.permission`. Most types
    /// store what the server sent in `let <field>Sent:`; the three whose
    /// stored fields are read by reflection keep them and decode through an
    /// `init(from:)` in an extension, with the fallback on the `<field>:`
    /// argument.
    private enum FallbackSite {
        case storedSent
        case decodeArgument
    }

    private static let markedFields: [(String, String, FallbackSite, [String])] = [
        ("Types/CollectionsTypes.swift", "CollectionInfo", .decodeArgument, ["collectionType", "permission"]),
        ("Types/CollectionsTypes.swift", "CollectionGroupPermissionInfo", .storedSent, ["groupType", "permission"]),
        ("Types/CollectionsTypes.swift", "CollectionMemberInfo", .decodeArgument, ["permission", "addedBy"]),
        ("Types/CollectionsTypes.swift", "PendingCollectionInvitationEntry", .decodeArgument, ["permission"]),
        ("Types/CollectionsTypes.swift", "DirectCollectionAdd", .storedSent, ["permission", "addedBy"]),
        ("Types/CollectionsTypes.swift", "DeferredCollectionAdd", .storedSent, ["permission"]),
        ("Types/CollectionsTypes.swift", "CollectionGroupMemberAdd", .storedSent, ["groupType", "permission", "addedBy"]),
        ("Types/CollectionsTypes.swift", "CollectionMemberEntry", .storedSent, ["permission"]),
        ("Types/GroupsTypes.swift", "GroupInfo", .storedSent, ["groupType"]),
        ("Types/GroupsTypes.swift", "GroupMemberInfo", .storedSent, ["addedBy"]),
        ("Types/GroupsTypes.swift", "GroupMembershipInfo", .storedSent, ["groupType", "addedBy"]),
        ("Types/GroupsTypes.swift", "DirectGroupAdd", .storedSent, ["addedBy"]),
        ("Types/GroupsTypes.swift", "DeferredGroupAdd", .storedSent, ["groupType"]),
        ("Types/DocumentTypes.swift", "DocumentGroupPermissionEntry", .storedSent, ["groupType"]),
        ("Types/InvitationsTypes.swift", "DeferredGroupGrant", .storedSent, ["groupType", "addedBy"]),
    ]

    func testEveryFallbackCarriesTheRemovalMarker() throws {
        let marker = "// DEPRECATED(#4718)"
        var expected = 0
        for (file, type, site, fields) in Self.markedFields {
            let source = try ClientSourceText.clientSource(file)
            let body: String
            switch site {
            case .storedSent:
                body = try ClientSourceText.slice(source, from: "public struct \(type):", to: "\n}\n")
            case .decodeArgument:
                body = try ClientSourceText.slice(source, from: "extension \(type) {", to: "\n}\n")
            }
            let lines = body.components(separatedBy: "\n")
            for field in fields {
                expected += 1
                let prefix = site == .storedSent ? "let \(field)Sent:" : "\(field): "
                let sites = lines.indices.filter {
                    lines[$0].trimmingCharacters(in: .whitespaces).hasPrefix(prefix)
                }
                XCTAssertEqual(sites.count, 1, "\(type).\(field): no single `\(prefix)` line")
                for index in sites {
                    let above = index > 0 ? lines[index - 1].trimmingCharacters(in: .whitespaces) : ""
                    XCTAssertTrue(above.hasPrefix(marker), "\(type).\(field): no \(marker) above its fallback")
                }
            }
        }
        XCTAssertEqual(expected, 23)

        // Exactly 23 field markers across the four files: a marker line
        // directly followed by a stored `…Sent` value or a decoded argument.
        var found = 0
        for file in Set(Self.markedFields.map(\.0)) {
            let lines = try ClientSourceText.clientSource(file).components(separatedBy: "\n")
            for index in lines.indices.dropLast()
            where lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(marker)
                && lines[index + 1].range(of: #"^\s*(let \w+Sent|\w+):"#, options: .regularExpression) != nil {
                found += 1
            }
        }
        XCTAssertEqual(found, 23, "expected 23 field markers")
    }

    // MARK: - Behavior 16: the default listGroupPermissions keeps untyped rows

    @available(*, deprecated)
    func testListGroupPermissionsKeepsRowsWithoutGroupType() async throws {
        let transport = RecordingTransport(json: """
        [{"documentId":"d1","groupId":"g1","permission":"reader","grantedAt":"t","grantedBy":"u1"},
         {"documentId":"d1","groupId":"g2","permission":"read-write","grantedAt":"t","grantedBy":"u1"}]
        """)
        let api = DocumentsAPI(
            transport: transport,
            blobManager: BlobManager(logger: createLogger(level: .error, scope: "test"), uploadConcurrency: 1)
        )
        let rows = try await api.listGroupPermissions(documentId: "d1")
        XCTAssertEqual(transport.lastCall?.path, "/documents/d1/group-permissions")
        XCTAssertEqual(rows.map(\.groupId), ["g1", "g2"])
    }

    // MARK: - Behavior 20 and E3: a collection's own permission follows role

    @available(*, deprecated)
    func testCollectionPermissionReadsTheLevelForTheRole() throws {
        for (role, level) in Self.roles {
            let alone = try decode(CollectionInfo.self, "{\(Self.collectionRow),\"role\":\"\(role.rawValue)\"}")
            XCTAssertEqual(alone.permission?.rawValue, level, "CollectionInfo \(role)")
            let page = try decode(CollectionInfoPage.self, """
            {"items":[{\(Self.collectionRow),"role":"\(role.rawValue)"}]}
            """)
            XCTAssertEqual(page.items.first?.permission?.rawValue, level, "CollectionInfoPage \(role)")
            let null = try decode(CollectionInfo.self, """
            {\(Self.collectionRow),"role":"\(role.rawValue)","permission":null}
            """)
            XCTAssertEqual(null.permission?.rawValue, level, "CollectionInfo \(role), permission null")
        }
        let sent = try decode(CollectionInfo.self, "{\(Self.collectionRow),\"role\":\"viewer\",\"permission\":\"read-write\"}")
        XCTAssertEqual(sent.permission, .readWrite)

        // E3: no role and no permission (listAll, get) stays nil.
        let bare = try decode(CollectionInfo.self, "{\(Self.collectionRow)}")
        XCTAssertNil(bare.permission)
    }

    // MARK: - Edge cases

    /// E1: a body that sends some fields and omits others.
    @available(*, deprecated)
    func testPartlySentBodyReadsSentAndFallbackValues() throws {
        let direct = try decode(DirectCollectionAdd.self, """
        {"status":"added","userId":"u2","role":"editor","permission":"reader"}
        """)
        XCTAssertEqual(direct.permission, .reader)
        XCTAssertEqual(direct.addedBy, "")

        let groupAdd = try decode(CollectionGroupMemberAdd.self, """
        {"status":"added","principal":"group:g1","groupId":"g1","groupType":"team","role":"viewer"}
        """)
        XCTAssertEqual(groupAdd.groupType, "team")
        XCTAssertEqual(groupAdd.permission, .reader)
        XCTAssertEqual(groupAdd.addedBy, "")
    }

    /// E2: a sent level the client does not know is never replaced.
    @available(*, deprecated)
    func testUnknownSentPermissionIsKept() throws {
        let entry = try decode(CollectionMemberEntry.self, """
        {"principal":"u1","userId":"u1","role":"editor","permission":"commenter"}
        """)
        XCTAssertEqual(entry.permission, .unknown("commenter"))
        let direct = try decode(DirectCollectionAdd.self, """
        {"status":"added","userId":"u2","role":"editor","permission":"commenter"}
        """)
        XCTAssertEqual(direct.permission, .unknown("commenter"))
        let collection = try decode(CollectionInfo.self, """
        {\(Self.collectionRow),"role":"editor","permission":"commenter"}
        """)
        XCTAssertEqual(collection.permission, .unknown("commenter"))
    }

    /// E4: a required field that is not a compatibility field still fails.
    func testRequiredNonCompatFieldsStillFailWhenAbsent() {
        XCTAssertThrowsError(try decode(CollectionInfo.self, """
        {"appId":"a1","name":"Shelf","documentCount":0,"createdAt":"t","createdBy":"u1","modifiedAt":"t"}
        """))
        XCTAssertThrowsError(try decode(GroupInfo.self, """
        {"appId":"a1","name":"Team","memberCount":0,"createdAt":"t","createdBy":"u1","modifiedAt":"t"}
        """))
        XCTAssertThrowsError(try decode(CollectionDocumentInfo.self, #"{"documentId":"d1","collectionId":"c1"}"#))
    }

    /// E5: the add-result unions still pick the deferred case on status.
    func testAddResultUnionsPickTheCaseByStatus() throws {
        let collectionDeferred = try decode(CollectionAddMemberResult.self, """
        {"status":"pending_signup","email":"e@example.com","appInvitationCreated":false,
         "deferredId":"d1","expiresAt":"t","collectionId":"c1","invitationId":"i1"}
        """)
        guard case .deferred = collectionDeferred else { return XCTFail("expected a deferred collection add") }
        let collectionDirect = try decode(CollectionAddMemberResult.self, #"{"status":"already_member","userId":"u2"}"#)
        guard case .direct = collectionDirect else { return XCTFail("expected a direct collection add") }

        let groupDeferred = try decode(GroupAddMemberResult.self, """
        {"status":"pending_signup","email":"e@example.com","appInvitationCreated":false,
         "deferredId":"d1","expiresAt":"t","groupId":"g1","invitationId":"i1"}
        """)
        XCTAssertEqual(groupDeferred.status, "pending_signup")
        guard case .deferred = groupDeferred else { return XCTFail("expected a deferred group add") }
        let groupDirect = try decode(GroupAddMemberResult.self, #"{"status":"added","userId":"u2"}"#)
        guard case .direct = groupDirect else { return XCTFail("expected a direct group add") }
    }

    /// E7: values from the same body are equal; a different role differs.
    func testEqualityFollowsTheBody() throws {
        let body = #"{"principal":"u1","userId":"u1","role":"viewer"}"#
        XCTAssertEqual(try decode(CollectionMemberEntry.self, body), try decode(CollectionMemberEntry.self, body))
        XCTAssertNotEqual(
            try decode(CollectionMemberEntry.self, body),
            try decode(CollectionMemberEntry.self, #"{"principal":"u1","userId":"u1","role":"editor"}"#)
        )
        let group = "{\(Self.groupRow)}"
        XCTAssertEqual(try decode(GroupInfo.self, group), try decode(GroupInfo.self, group))
    }
}

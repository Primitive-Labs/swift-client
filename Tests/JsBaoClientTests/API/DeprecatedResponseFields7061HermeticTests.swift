import XCTest
@testable import JsBaoClient

/// Every Swift response type that reads a deprecated response field decodes
/// its recorded responses with the field absent (#7061, criterion 15 of
/// `deprecated-surface-soft-delete`).
///
/// The table `Fixtures/DeprecatedFieldResponses/fields.json` lists each
/// deprecated response field of a live operation and the recorded responses
/// of the operations a client reads, each with the Swift type it decodes as.
/// The JS suite checks the table against the route tables; this suite reads
/// the same table by path, removes each fixture's deprecated fields at their
/// declared paths (`items[].permission`, never a key of that name elsewhere)
/// and decodes the result. The #6639 fallbacks supply the absent values.
///
/// An `exemptTypes` entry with `properties` (#7868) names properties their
/// type still requires: their fields stay in the body as recorded, and every
/// other deprecated field of the type is removed as before.
///
/// Server-free: the bodies are the recorded fixtures, changed in memory.
final class DeprecatedResponseFields7061HermeticTests: XCTestCase {

    // MARK: - The table

    private struct Table: Decodable {
        let fields: [Field]
        let fixtures: [Fixture]
        let exemptTypes: [Exempt]
    }

    /// An exempt type; with `properties`, only those of its properties.
    private struct Exempt: Decodable {
        let type: String
        let properties: [String]?
    }

    /// How a client reads a field: its `Type.property` names, or none.
    private struct Reader: Decodable {
        let reads: [String]?
    }

    private struct Field: Decodable {
        let field: String
        let status: String
        let swift: Reader

        /// `<table> <METHOD> <pattern>`.
        var operation: String { String(field[..<field.lastIndex(of: "#")!]) }
        /// The dotted name after `#`.
        var name: String { String(field[field.index(after: field.lastIndex(of: "#")!)...]) }
    }

    private struct Fixture: Decodable {
        let name: String
        let operation: String
        let swift: String?
    }

    private static var fixturesDirectory: URL {
        var url = URL(fileURLWithPath: #filePath)
        // .../Tests/JsBaoClientTests/API/<this file>
        url.deleteLastPathComponent()
        url.deleteLastPathComponent()
        return url.appendingPathComponent("Fixtures")
    }

    private static func table() throws -> Table {
        let data = try Data(contentsOf: fixturesDirectory.appendingPathComponent("DeprecatedFieldResponses/fields.json"))
        return try JSONDecoder().decode(Table.self, from: data)
    }

    /// A recorded fixture's status and body.
    private static func recorded(_ name: String) throws -> (status: String, body: JSONValue) {
        let data = try Data(contentsOf: fixturesDirectory.appendingPathComponent("\(name).json"))
        guard case let .object(file) = try JSONDecoder().decode(JSONValue.self, from: data),
              case let .number(status)? = file["status"],
              let body = file["body"] else {
            throw NSError(domain: "DeprecatedResponseFields7061", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(name) is not a recorded response"])
        }
        return (String(Int(status)), body)
    }

    /// The dotted names of the deprecated fields a fixture's body carries:
    /// every table field of its operation at its status.
    private static func fieldNames(_ table: Table, _ fixture: Fixture, status: String) -> [String] {
        table.fields.filter { $0.operation == fixture.operation && $0.status == status }.map(\.name)
    }

    /// Whether a field stays in the body: every Swift property that reads it
    /// is named by an exemption's `properties`.
    private static func isExempt(_ field: Field, _ exempt: [Exempt]) -> Bool {
        guard let reads = field.swift.reads, !reads.isEmpty else { return false }
        let members = Set(exempt.flatMap { entry in (entry.properties ?? []).map { "\(entry.type).\($0)" } })
        return reads.allSatisfy(members.contains)
    }

    /// The dotted names a fixture's body loses (`removed`) and the exempt ones
    /// it keeps (`kept`), which together are its deprecated fields.
    private static func splitNames(_ table: Table, _ fixture: Fixture, status: String) -> (removed: [String], kept: [String]) {
        let fields = table.fields.filter { $0.operation == fixture.operation && $0.status == status }
        return (fields.filter { !isExempt($0, table.exemptTypes) }.map(\.name), fields.filter { isExempt($0, table.exemptTypes) }.map(\.name))
    }

    // MARK: - Removing a field at its path

    private enum Segment: Equatable {
        case key(String)
        case everyItem
    }

    /// `items[].permission` is `[.key("items"), .everyItem, .key("permission")]`.
    private static func segments(_ dotted: String) -> [Segment] {
        var out: [Segment] = []
        for part in dotted.split(separator: ".", omittingEmptySubsequences: false) {
            var name = Substring(part)
            var items = 0
            while name.hasSuffix("[]") {
                name = name.dropLast(2)
                items += 1
            }
            if !name.isEmpty { out.append(.key(String(name))) }
            out.append(contentsOf: Array(repeating: .everyItem, count: items))
        }
        return out
    }

    /// The value with the key at `path` removed (`replacement` nil) or set to
    /// `replacement`, through every array element on an `[]` step, and how
    /// many keys it reached.
    private static func replacing(_ path: ArraySlice<Segment>, in value: JSONValue, with replacement: JSONValue?) -> (JSONValue, Int) {
        guard let step = path.first else { return (value, 0) }
        let rest = path.dropFirst()
        switch (step, value) {
        case (.everyItem, .array(let items)) where !rest.isEmpty:
            var count = 0
            let changed = items.map { item -> JSONValue in
                let (next, n) = replacing(rest, in: item, with: replacement)
                count += n
                return next
            }
            return (.array(changed), count)
        case (.key(let key), .object(var fields)):
            guard let child = fields[key] else { return (value, 0) }
            if rest.isEmpty {
                if let replacement { fields[key] = replacement } else { fields.removeValue(forKey: key) }
                return (.object(fields), 1)
            }
            let (next, n) = replacing(rest, in: child, with: replacement)
            fields[key] = next
            return (.object(fields), n)
        default:
            return (value, 0)
        }
    }

    private static func replacing(_ names: [String], in body: JSONValue, with replacement: JSONValue?) -> (JSONValue, Int) {
        var result = body
        var count = 0
        for name in names {
            let (next, n) = replacing(segments(name)[...], in: result, with: replacement)
            result = next
            count += n
        }
        return (result, count)
    }

    func testRemovesAFieldAtItsPathOnly() throws {
        let body = try JSONDecoder().decode(JSONValue.self, from: Data("""
        {"items":[{"permission":"reader","role":"viewer"},{"role":"owner"},{"permission":"read-write"}],
         "document":{"permission":"owner"},"permission":"reader"}
        """.utf8))
        let (stripped, removed) = Self.replacing(["items[].permission"], in: body, with: nil)
        XCTAssertEqual(removed, 2)
        let expected = try JSONDecoder().decode(JSONValue.self, from: Data("""
        {"items":[{"role":"viewer"},{"role":"owner"},{}],"document":{"permission":"owner"},"permission":"reader"}
        """.utf8))
        XCTAssertEqual(stripped, expected)
        let (rows, removedRows) = Self.replacing(["[].addedBy"], in: .array([.object(["addedBy": .string("u1")]), .object([:])]), with: nil)
        XCTAssertEqual(removedRows, 1)
        XCTAssertEqual(rows, .array([.object([:]), .object([:])]))
    }

    // MARK: - Behavior 9: the table and the decode list name the same types

    /// One Swift response type, decoded from a body and compared by what a
    /// caller reads (an envelope by its items).
    private struct Decoded {
        let value: Any
        let equals: (Any) -> Bool
    }

    private typealias Decode = (Data) throws -> Decoded

    private static func model<T: Decodable, V: Equatable>(_ type: T.Type, _ view: @escaping (T) -> V) -> Decode {
        { data in
            let value = view(try JSONDecoder().decode(T.self, from: data))
            return Decoded(value: value, equals: { ($0 as? V) == value })
        }
    }

    private static func model<T: Decodable & Equatable>(_ type: T.Type) -> Decode {
        model(type) { $0 }
    }

    /// Every Swift type the table names, by the name the table uses.
    private static var decodes: [String: Decode] { [
        "CollectionInfo": model(CollectionInfo.self),
        "CollectionInfoPage": model(CollectionInfoPage.self) { $0.items },
        "CollectionAddMemberResult": model(CollectionAddMemberResult.self),
        "CollectionGroupMemberAdd": model(CollectionGroupMemberAdd.self),
        "CollectionMemberEntry": model(CollectionMemberEntry.self),
        "ItemsEnvelope<CollectionMemberEntry>": model(ItemsEnvelope<CollectionMemberEntry>.self) { $0.items },
        "ItemsEnvelope<PendingCollectionInvitationEntry>": model(ItemsEnvelope<PendingCollectionInvitationEntry>.self) { $0.items },
        "GroupInfo": model(GroupInfo.self),
        "PaginatedResult<GroupInfo>": model(PaginatedResult<GroupInfo>.self) { $0.items },
        "UserProfile": model(UserProfile.self),
        "BasicUserInfo": model(BasicUserInfo.self),
        // Not Equatable: compared by the description of every stored property.
        "DocumentAccessResult": model(DocumentAccessResult.self) { String(describing: $0) },
    ] }

    /// How the table's Swift types and the decode list differ, one line each.
    private static func decodeListMismatches(table: [Fixture], decodes: Set<String>) -> [String] {
        var out: [String] = []
        for fixture in table where fixture.swift == nil {
            out.append("\(fixture.name) names no Swift type")
        }
        let named = Set(table.compactMap(\.swift))
        for type in named.subtracting(decodes).sorted() {
            out.append("the table names \(type), which has no decode")
        }
        for type in decodes.subtracting(named).sorted() {
            out.append("the decode list has \(type), which the table does not name")
        }
        return out
    }

    func testTheTableAndTheDecodeListNameTheSameSwiftTypes() throws {
        let table = try Self.table()
        XCTAssertFalse(table.fixtures.isEmpty)
        XCTAssertEqual(Self.decodeListMismatches(table: table.fixtures, decodes: Set(Self.decodes.keys)), [])
    }

    func testAMismatchEitherWayFails() {
        let fixtures = [
            Fixture(name: "a", operation: "app GET a", swift: "GroupInfo"),
            Fixture(name: "b", operation: "app GET b", swift: nil),
        ]
        XCTAssertEqual(Self.decodeListMismatches(table: fixtures, decodes: ["CollectionInfo"]), [
            "b names no Swift type",
            "the table names GroupInfo, which has no decode",
            "the decode list has CollectionInfo, which the table does not name",
        ])
    }

    // MARK: - Behavior 10 and E5: every fixture decodes without its deprecated fields

    /// What is wrong with how a recorded body decodes: as recorded, with its
    /// deprecated fields removed (less the exempt ones), and with them null,
    /// which must read as removed (E3).
    private static func decodeProblems(_ table: Table, _ fixture: Fixture, status: String, body: JSONValue, decode: Decode) -> [String] {
        var out: [String] = []
        let names = splitNames(table, fixture, status: status)
        let (absent, removed) = replacing(names.removed, in: body, with: nil)
        let (null, _) = replacing(names.removed, in: body, with: .null)
        let (_, kept) = replacing(names.kept, in: absent, with: nil)
        if removed + kept == 0 { out.append("\(fixture.name) carries none of \(names.removed + names.kept)") }
        if kept < names.kept.count { out.append("\(fixture.name) does not carry every exempt field of \(names.kept)") }
        func decoded(_ value: JSONValue, _ how: String) -> Decoded? {
            do { return try decode(JSONEncoder().encode(value)) } catch {
                out.append("\(fixture.name) does not decode \(how)")
                return nil
            }
        }
        _ = decoded(body, "as recorded")
        let withoutFields = decoded(absent, "without \(names.removed)")
        let withNulls = decoded(null, "with \(names.removed) null")
        if let withoutFields, let withNulls, !withNulls.equals(withoutFields.value) {
            out.append("\(fixture.name): a null deprecated field reads differently from an absent one")
        }
        return out
    }

    func testEveryFixtureDecodesWithItsDeprecatedFieldsRemovedOrNull() throws {
        let table = try Self.table()
        for fixture in table.fixtures {
            guard let type = fixture.swift, let decode = Self.decodes[type] else {
                XCTFail("\(fixture.name): no Swift decode")
                continue
            }
            let (status, body) = try Self.recorded(fixture.name)
            XCTAssertEqual(Self.decodeProblems(table, fixture, status: status, body: body, decode: decode), [], type)
        }
    }

    // MARK: - #7868: the exemption of appRole on the two profile types

    func testTheTableExemptsAppRoleOnTheTwoProfileTypesOnly() throws {
        let table = try Self.table()
        let scoped = table.exemptTypes.flatMap { entry in (entry.properties ?? []).map { "\(entry.type).\($0)" } }
        XCTAssertEqual(scoped, ["UserProfile.appRole", "BasicUserInfo.appRole"])
        let kept = table.fields.filter { Self.isExempt($0, table.exemptTypes) }.map(\.field)
        XCTAssertEqual(kept.sorted(), ["app GET me#appRole", "app GET users/:userId/basic#appRole", "app PATCH me#appRole"])
        // The access result reads a missing or null appRole as nil, so it is held to the rule.
        let access = try XCTUnwrap(table.fixtures.first { $0.swift == "DocumentAccessResult" })
        XCTAssertEqual(Self.splitNames(table, access, status: "200").removed, ["appRole"])
    }

    func testAnExemptionCoversItsOwnPropertyOnly() throws {
        let fixture = Fixture(name: "me", operation: "app GET me", swift: "UserProfile")
        let decode = try XCTUnwrap(Self.decodes["UserProfile"])
        let body = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"userId":"u1","email":"a@b.c","appRole":"member","appId":"app"}"#.utf8))
        func field(_ name: String, _ reads: [String]) -> Field {
            Field(field: "app GET me#\(name)", status: "200", swift: Reader(reads: reads))
        }
        func problems(_ fields: [Field], _ exempt: [Exempt]) -> [String] {
            Self.decodeProblems(Table(fields: fields, fixtures: [fixture], exemptTypes: exempt), fixture, status: "200", body: body, decode: decode)
        }
        let appRole = field("appRole", ["UserProfile.appRole"])
        let email = field("email", ["UserProfile.email"])
        let exempt = [Exempt(type: "UserProfile", properties: ["appRole"])]
        let appRoleFails = [#"me does not decode without ["appRole"]"#, #"me does not decode with ["appRole"] null"#]

        XCTAssertEqual(problems([appRole], exempt), [])
        // Without the exemption, or with one of the whole type, the required field still fails.
        XCTAssertEqual(problems([appRole], []), appRoleFails)
        XCTAssertEqual(problems([appRole], [Exempt(type: "UserProfile", properties: nil)]), appRoleFails)
        XCTAssertEqual(problems([appRole], [Exempt(type: "BasicUserInfo", properties: ["appRole"])]), appRoleFails)
        // Another required deprecated field of the same type still fails.
        XCTAssertEqual(problems([appRole, email], exempt), [#"me does not decode without ["email"]"#, #"me does not decode with ["email"] null"#])
        // A field an unexempt property reads too is removed.
        XCTAssertEqual(problems([field("appRole", ["UserProfile.appRole", "Other.appRole"])], exempt), appRoleFails)
    }

    /// E5: each arm of the add result picks its case without the fields.
    func testEachAddArmDecodesWithoutItsDeprecatedFields() throws {
        let table = try Self.table()
        func stripped<T: Decodable>(_ name: String, as type: T.Type) throws -> T {
            let fixture = try XCTUnwrap(table.fixtures.first { $0.name == "DeprecatedFieldResponses/\(name)" }, name)
            let (status, body) = try Self.recorded(fixture.name)
            let (value, _) = Self.replacing(Self.fieldNames(table, fixture, status: status), in: body, with: nil)
            return try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
        }
        guard case let .direct(added) = try stripped("collections.addMember.user", as: CollectionAddMemberResult.self) else {
            return XCTFail("expected a direct add")
        }
        XCTAssertEqual(added.status, "added")
        guard case let .direct(again) = try stripped("collections.addMember.again", as: CollectionAddMemberResult.self) else {
            return XCTFail("expected a direct already_member")
        }
        XCTAssertEqual(again.status, "already_member")
        guard case let .deferred(pending) = try stripped("collections.addMember.email", as: CollectionAddMemberResult.self) else {
            return XCTFail("expected a deferred add")
        }
        XCTAssertEqual(pending.role, .viewer)
        XCTAssertEqual(try stripped("collections.addGroupMember", as: CollectionGroupMemberAdd.self).role, .viewer)
        XCTAssertEqual(try stripped("collections.addGroupMember.again", as: CollectionGroupMemberAdd.self).status, "already_member")
    }

    // MARK: - Behavior 11: the calls return their models from the stripped answers

    private static func answer(_ table: Table, _ name: String) throws -> RecordingTransport {
        let fixture = try XCTUnwrap(table.fixtures.first { $0.name == "DeprecatedFieldResponses/\(name)" }, name)
        let (status, body) = try recorded(fixture.name)
        let (stripped, _) = replacing(fieldNames(table, fixture, status: status), in: body, with: nil)
        return RecordingTransport(status: Int(status)!, body: try JSONEncoder().encode(stripped))
    }

    @available(*, deprecated)
    func testTheCallsReturnTheirModelsWithTheFieldsAbsent() async throws {
        let table = try Self.table()

        let listing = try Self.answer(table, "collections.listMembers")
        let members = try await CollectionsAPI(transport: listing).listMembers(collectionId: "c1")
        XCTAssertEqual(listing.lastCall?.path, "/collections/c1/members")
        XCTAssertEqual(members.map(\.role), [.owner, .viewer, .viewer])
        XCTAssertEqual(members.map(\.permission), [.readWrite, .reader, .reader])
        XCTAssertEqual(members.map(\.addedBy), [nil, nil, nil])
        XCTAssertEqual(members.map(\.groupType), [nil, nil, nil])
        XCTAssertNotNil(members.last?.groupId)

        let roleChange = try Self.answer(table, "collections.setMemberRole")
        let changed = try await CollectionsAPI(transport: roleChange).setMemberRole(collectionId: "c1", principal: "u1", role: .editor)
        XCTAssertEqual(changed.role, .editor)
        XCTAssertEqual(changed.permission, .readWrite)

        let groupRoleChange = try Self.answer(table, "collections.setMemberRole.group")
        let groupChanged = try await CollectionsAPI(transport: groupRoleChange)
            .setMemberRole(collectionId: "c1", principal: "group:g1", role: .contributor)
        XCTAssertEqual(groupChanged.role, .contributor)
        XCTAssertEqual(groupChanged.permission, .reader)
        XCTAssertNil(groupChanged.groupType)

        let groupAdd = try Self.answer(table, "collections.addGroupMember")
        let added = try await CollectionsAPI(transport: groupAdd).addGroupMember(collectionId: "c1", groupId: "g1", role: .viewer)
        XCTAssertEqual(added.role, .viewer)
        XCTAssertEqual(added.groupType, "")
        XCTAssertEqual(added.permission, .reader)
        XCTAssertEqual(added.addedBy, "")

        let transfer = try Self.answer(table, "collections.transfer")
        let moved = try await CollectionsAPI(transport: transfer).transfer(collectionId: "c1", to: "user:u2")
        XCTAssertEqual(transfer.lastCall?.path, "/collections/c1/transfer")
        XCTAssertEqual(moved.collectionType, "default")
        XCTAssertNotNil(moved.custodian)

        let invitations = try Self.answer(table, "collections.listPendingInvitations")
        let pending = try await CollectionsAPI(transport: invitations).listPendingInvitations(collectionId: "c1")
        XCTAssertEqual(pending.map(\.role), [.viewer])
        XCTAssertEqual(pending.map(\.permission), [.reader])

        let groupTransfer = try Self.answer(table, "groups.transfer")
        let group = try await GroupsAPI(transport: groupTransfer).transfer(groupId: "g1", to: "user:u1")
        XCTAssertEqual(groupTransfer.lastCall?.path, "/groups/g1/transfer")
        XCTAssertEqual(group.groupType, "")
        XCTAssertEqual(group.name, "Fields Team Renamed")

        let groups = try Self.answer(table, "groups.list")
        let page = try await GroupsAPI(transport: groups).list()
        XCTAssertEqual(page.items.map(\.groupType), [""])
    }
}

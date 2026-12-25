import XCTest
@testable import JsBaoClient

/// #7047 — `GET db3/{id}` answers a collection member `accessSource:
/// "collection"` with `accessSourceId` (the collection's id), and a group
/// member `group` with the group's id, as `validate-access` does. This client
/// has no `collection` case: `Db3Info` decodes the value leniently as `nil`,
/// ignores `accessSourceId`, and keeps every other field, so `db3.get` does
/// not fail on the new answer.
final class Db3GetCollectionSourceHermeticTests: XCTestCase {

    private func db3Info(accessSource: String, accessSourceId: String) throws -> Db3Info {
        let json = """
        {"id": "01JD7047DB30000000000000AA", "title": "Shared", "createdBy": "u-1",
         "createdAt": "2026-12-20T00:00:00.000Z", "modifiedAt": "2026-12-20T01:00:00.000Z",
         "custodian": "user:u-1", "sync": true, "type": null, "tags": ["a"],
         "permission": "reader", "accessSource": "\(accessSource)", "accessSourceId": "\(accessSourceId)",
         "grantedAt": "2026-12-20T02:00:00.000Z"}
        """
        return try JSONCoding.decodeData(Db3Info.self, from: Data(json.utf8))
    }

    func testACollectionMembersDb3InfoDecodesWithANilSourceAndEveryOtherFieldIntact() throws {
        let info = try db3Info(accessSource: "collection", accessSourceId: "col-1")
        XCTAssertNil(info.accessSource)
        XCTAssertNil(DocumentAccessSource(rawValue: "collection"))
        XCTAssertEqual(info.id, "01JD7047DB30000000000000AA")
        XCTAssertEqual(info.title, "Shared")
        XCTAssertEqual(info.custodian, "user:u-1")
        XCTAssertEqual(info.permission, .reader)
        XCTAssertEqual(info.grantedAt, "2026-12-20T02:00:00.000Z")
        XCTAssertEqual(info.tags, ["a"])
        XCTAssertTrue(info.sync)
    }

    func testAGroupMembersDb3InfoWithAnIdStillDecodesGroup() throws {
        let info = try db3Info(accessSource: "group", accessSourceId: "grp-1")
        XCTAssertEqual(info.accessSource, .group)
        XCTAssertEqual(info.permission, .reader)
    }
}

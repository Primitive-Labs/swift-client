import XCTest
@testable import JsBaoClient

/// #7701 — the db3 routes answer a collection member `accessSource:
/// "collection"` with `accessSourceId` (the collection's id), and a group
/// member `group` with the group's id (#7047). `DocumentAccessSource` has a
/// `collection` case, and `Db3Info` and `DocumentAccessResult` keep the id. A
/// source this client does not know, or an id that is not a string, reads
/// `nil` on a `Db3Info` and fails nothing else.
final class Db3GetCollectionSourceHermeticTests: XCTestCase {

    /// A `GET db3/{id}` answer whose source fields are `source`, a JSON
    /// fragment such as `"accessSource": "group"`; none when it is empty.
    private func db3Info(_ source: String) throws -> Db3Info {
        let json = """
        {"id": "01JD7047DB30000000000000AA", "title": "Shared", "createdBy": "u-1",
         "createdAt": "2026-12-20T00:00:00.000Z", "modifiedAt": "2026-12-20T01:00:00.000Z",
         "custodian": "user:u-1", "sync": true, "type": null, "tags": ["a"],
         "permission": "reader", "grantedAt": "2026-12-20T02:00:00.000Z"\(source.isEmpty ? "" : ", " + source)}
        """
        return try JSONCoding.decodeData(Db3Info.self, from: Data(json.utf8))
    }

    private func accessResult(_ json: String) throws -> DocumentAccessResult {
        try JSONCoding.decodeData(DocumentAccessResult.self, from: Data(json.utf8))
    }

    private func assertOtherFieldsIntact(_ info: Db3Info, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(info.id, "01JD7047DB30000000000000AA", file: file, line: line)
        XCTAssertEqual(info.title, "Shared", file: file, line: line)
        XCTAssertEqual(info.custodian, "user:u-1", file: file, line: line)
        XCTAssertEqual(info.permission, .reader, file: file, line: line)
        XCTAssertEqual(info.grantedAt, "2026-12-20T02:00:00.000Z", file: file, line: line)
        XCTAssertEqual(info.tags, ["a"], file: file, line: line)
        XCTAssertTrue(info.sync, file: file, line: line)
    }

    // MARK: - Db3Info

    func testACollectionMembersDb3InfoNamesTheCollectionAndKeepsEveryOtherField() throws {
        let info = try db3Info(#""accessSource": "collection", "accessSourceId": "col-1""#)
        XCTAssertEqual(info.accessSource, .collection)
        XCTAssertEqual(info.accessSourceId, "col-1")
        XCTAssertEqual(DocumentAccessSource(rawValue: "collection"), .collection)
        assertOtherFieldsIntact(info)
    }

    func testAGroupMembersDb3InfoNamesTheGroup() throws {
        let info = try db3Info(#""accessSource": "group", "accessSourceId": "grp-1""#)
        XCTAssertEqual(info.accessSource, .group)
        XCTAssertEqual(info.accessSourceId, "grp-1")
        assertOtherFieldsIntact(info)
    }

    func testAnAnswerWithNoSourceIdReadsNil() throws {
        for source in [DocumentAccessSource.owner, .grant, .link, .app, .resource] {
            let info = try db3Info(#""accessSource": "\#(source.rawValue)""#)
            XCTAssertEqual(info.accessSource, source)
            XCTAssertNil(info.accessSourceId, source.rawValue)
        }
        // As a `listMine` row, which carries neither key.
        let row = try db3Info("")
        XCTAssertNil(row.accessSource)
        XCTAssertNil(row.accessSourceId)
        assertOtherFieldsIntact(row)
    }

    func testAnUnknownSourceReadsNilAndKeepsTheIdAndTheRest() throws {
        let info = try db3Info(#""accessSource": "something-later", "accessSourceId": "x-1""#)
        XCTAssertNil(info.accessSource)
        XCTAssertEqual(info.accessSourceId, "x-1")
        assertOtherFieldsIntact(info)
    }

    func testAnIdWithNoSourceIsKept() throws {
        let info = try db3Info(#""accessSourceId": "x-1""#)
        XCTAssertNil(info.accessSource)
        XCTAssertEqual(info.accessSourceId, "x-1")
    }

    func testASourceIdThatIsNotAStringReadsNilAndFailsNothing() throws {
        for id in ["7", #"{"id": "col-1"}"#, "null"] {
            let info = try db3Info(#""accessSource": "collection", "accessSourceId": \#(id)"#)
            XCTAssertEqual(info.accessSource, .collection, id)
            XCTAssertNil(info.accessSourceId, id)
            assertOtherFieldsIntact(info)
        }
    }

    func testAListedRowKeepsItsSourceId() throws {
        let listed = try db3Info(#""accessSource": "collection", "accessSourceId": "col-1""#).listed(via: .shared)
        XCTAssertEqual(listed.via, .shared)
        XCTAssertEqual(listed.accessSource, .collection)
        XCTAssertEqual(listed.accessSourceId, "col-1")
        assertOtherFieldsIntact(listed)
    }

    func testInfosThatDifferOnlyInTheirSourceIdAreNotEqual() throws {
        let one = try db3Info(#""accessSource": "collection", "accessSourceId": "col-1""#)
        let same = try db3Info(#""accessSource": "collection", "accessSourceId": "col-1""#)
        let other = try db3Info(#""accessSource": "collection", "accessSourceId": "col-2""#)
        XCTAssertEqual(one, same)
        XCTAssertNotEqual(one, other)
    }

    // MARK: - DocumentInfo

    func testADocumentInfoReadsTheSharedCase() throws {
        let json = #"{"documentId": "01JD7701DOC0000000000000AA", "title": "Notes", "permission": "reader", "accessSource": "collection"}"#
        let info = try JSONCoding.decodeData(DocumentInfo.self, from: Data(json.utf8))
        XCTAssertEqual(info.accessSource, .collection)
        XCTAssertEqual(info.title, "Notes")
        XCTAssertEqual(info.permission, .reader)
    }

    // MARK: - DocumentAccessResult

    func testAnAccessResultNamesTheCollectionOrTheGroup() throws {
        for (source, id) in [("collection", "col-1"), ("group", "grp-1")] {
            let result = try accessResult(
                #"{"success": true, "hasAccess": true, "permission": "reader", "accessSource": "\#(source)", "accessSourceId": "\#(id)"}"#
            )
            XCTAssertTrue(result.hasAccess)
            XCTAssertEqual(result.permission, .reader)
            XCTAssertEqual(result.accessSource, source)
            XCTAssertEqual(result.accessSourceId, id)
        }
    }

    func testAnAccessResultWithNoSourceIdReadsNil() throws {
        let viaApp = try accessResult(#"{"success": true, "hasAccess": true, "permission": "reader", "accessSource": "app"}"#)
        XCTAssertEqual(viaApp.accessSource, "app")
        XCTAssertNil(viaApp.accessSourceId)
        let nullId = try accessResult(
            #"{"success": true, "hasAccess": true, "permission": "reader", "accessSource": "grant", "accessSourceId": null}"#
        )
        XCTAssertEqual(nullId.accessSource, "grant")
        XCTAssertNil(nullId.accessSourceId)
        let none = try accessResult(#"{"success": true, "hasAccess": false}"#)
        XCTAssertFalse(none.hasAccess)
        XCTAssertNil(none.accessSource)
        XCTAssertNil(none.accessSourceId)
    }
}

import XCTest
@testable import JsBaoClient

/// #6372 behavior 23 — a `vector` field's typed token offers `exists` and
/// nothing else, and builds the `DocumentFilter` the JSON field's token
/// builds for its field.
final class VectorFieldTokenHermeticTests: XCTestCase {

    func testExistsBuildsTheHandWrittenFilter() {
        let vector = TaskRecord._VectorFieldToken("embedding")
        let json = TaskRecord._JSONFieldToken("embedding")
        XCTAssertEqual(vector.name, "embedding")
        XCTAssertEqual(vector.exists().documentFilter, ["embedding": ["$exists": true]])
        XCTAssertEqual(vector.exists(false).documentFilter, ["embedding": ["$exists": false]])
        XCTAssertEqual(vector.exists().documentFilter, json.exists().documentFilter)
        XCTAssertEqual(vector.exists(false).documentFilter, json.exists(false).documentFilter)
        XCTAssertEqual(
            ModelFilter<TaskRecord>.and([vector.exists(), TaskRecord.fields.title.eq("a")]).documentFilter,
            ["$and": [["embedding": ["$exists": true]], ["title": "a"]]]
        )
    }
}

import Foundation
import XCTest
@testable import JsBaoClient

/// #7151 edge case E8 (Swift, a pin) — a db3's `/schema` answer whose model
/// carries `textIndex` decodes into `DocumentSchemaAnswer` without an error,
/// the model's entry keeping the index as JSON.
@available(*, deprecated)
final class Db3SchemaTextIndexDecodeHermeticTests: XCTestCase {

    private static let answer = """
    {"schema": {"models": {"transaction": {"fields": {"rawText": {"type": "string"}, "name": {"type": "string"}},
     "textIndex": {"name": "idx_text_transaction", "fields": ["rawText", "name"], "on": "server", "tokenizer": "porter",
       "prefix": [3], "weights": {"rawText": 2, "name": 1}, "origins": ["declaration", "named"]},
     "observed": {"fields": {"rawText": {"kinds": ["string"]}}}}}},
     "modelNames": ["transaction"], "modelCount": 1, "tableModels": ["transaction"]}
    """

    func testASchemaAnswerCarryingATextIndexDecodes() throws {
        let decoded = try JSONDecoder().decode(DocumentSchemaAnswer.self, from: Data(Self.answer.utf8))
        XCTAssertEqual(decoded.modelNames, ["transaction"])
        XCTAssertEqual(decoded.modelCount, 1)
        guard case let .object(model)? = decoded.schema.models["transaction"],
              case let .object(textIndex)? = model["textIndex"] else {
            return XCTFail("the model's textIndex is kept: \(String(describing: decoded.schema.models["transaction"]))")
        }
        XCTAssertEqual(textIndex["name"], .string("idx_text_transaction"))
        XCTAssertEqual(textIndex["on"], .string("server"))
    }
}

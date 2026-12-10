import XCTest
@testable import JsBaoClient

/// `triggerBefore` on the Swift client (#6674 behaviors 18 and 22, the client
/// half): the schema loader takes `triggerBefore = true` and `= false` in
/// strict mode, keeps `true` on the field's descriptor, and refuses any other value strict or not, as js-bao's loader
/// does; and toggling the option on a local type's field is an addition-only
/// change (direction `ignored`), as js-bao's direction table reads it.
final class TomlSchemaLoaderTriggerBeforeHermeticTests: XCTestCase {

    private static func ledger(_ more: String) -> String {
        """
        [type]
        name = "ledger"

        [models.transactions.fields.accountId]
        type = "id"
        \(more)
        [models.transactions.fields.amount]
        type = "number"
        """
    }

    func testTrueAndFalseLoadInStrictModeAndTheLoaderKeepsTheOption() throws {
        let plain = try TomlSchemaLoader.load(tomlString: Self.ledger(""), strict: true)
        XCTAssertEqual(plain.first?.fields["accountId"]?.type, .id)
        XCTAssertEqual(plain.first?.fields["accountId"]?.triggerBefore, false)
        // `true` is kept on the field's descriptor (F6674-008); nothing else about the field changes.
        let flagged = try TomlSchemaLoader.load(tomlString: Self.ledger("triggerBefore = true"), strict: true)
        let accountId = try XCTUnwrap(flagged.first?.fields["accountId"])
        XCTAssertTrue(accountId.triggerBefore)
        XCTAssertEqual(accountId.type, .id)
        XCTAssertEqual(flagged.first?.fields["amount"]?.triggerBefore, false)
        var unflagged = accountId
        unflagged.triggerBefore = false
        XCTAssertEqual(unflagged, plain.first?.fields["accountId"])
        // `false` is the same as absent.
        XCTAssertEqual(try TomlSchemaLoader.load(tomlString: Self.ledger("triggerBefore = false"), strict: true), plain)
    }

    func testAValueThatIsNotABooleanIsRefusedStrictOrNot() {
        for flag in [#"triggerBefore = "true""#, "triggerBefore = 1"] {
            for strict in [true, false] {
                XCTAssertThrowsError(try TomlSchemaLoader.load(tomlString: Self.ledger(flag), strict: strict), "\(flag), strict \(strict)") { error in
                    XCTAssertEqual(String(describing: error), "[models.transactions.fields.accountId]: triggerBefore must be true or false", flag)
                }
            }
        }
    }

    func testTogglingTriggerBeforeIsAnAdditionOnlyChange() {
        let plain: [String: JSONValue] = ["transactions": .object(["fields": .object(["accountId": .object(["type": .string("id")])])])]
        let flagged: [String: JSONValue] = [
            "transactions": .object(["fields": .object(["accountId": .object(["type": .string("id"), "triggerBefore": .bool(true)])])]),
        ]
        XCTAssertTrue(recordLogDeclarationChanges(plain, flagged).isEmpty)
        XCTAssertTrue(recordLogDeclarationChanges(flagged, plain).isEmpty)
    }
}

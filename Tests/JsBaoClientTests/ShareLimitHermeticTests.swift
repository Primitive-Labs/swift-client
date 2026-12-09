import XCTest
@testable import JsBaoClient

// The server's 409 body for a direct share at 1,000. The text between the
// delimiters is byte-identical to `tests/fixtures/share-limit-6707/refusal.json`,
// which a live server test pins (`share-limit-names-parity-6707` checks it).
private let shareLimitFixtureBody = #"""
{
  "error": "The document is already shared directly with 1000 users",
  "status": 409,
  "code": "SHARE_LIMIT",
  "details": {
    "limit": "directSharesPerDb3",
    "max": 1000,
    "count": 1000
  }
}
"""#

/// #6707 behavior 18 and edge E9 — `HttpError.shareLimit`, the typed view of a
/// `SHARE_LIMIT` refusal's `details`, built directly from the server's body
/// (no transport). `ShareLimitName` carries the five names and any other name
/// as itself; `JsBaoErrorCode.shareLimit` names the code.
final class ShareLimitHermeticTests: XCTestCase {

    private func refusal(code: String? = "SHARE_LIMIT", body: String) -> HttpError {
        HttpError(status: 409, message: "HTTP 409", body: body, serverCode: code, serverMessage: nil)
    }

    func testTheServersRefusalBodyGivesTheTypedDetails() {
        let error = refusal(body: shareLimitFixtureBody)
        XCTAssertEqual(
            error.shareLimit,
            ShareLimitDetails(limit: .directSharesPerDb3, max: 1000, count: 1000)
        )
        XCTAssertEqual(error.shareLimit?.limit.rawValue, "directSharesPerDb3")
    }

    func testAnotherCodeGivesNil() {
        XCTAssertNil(refusal(code: "STATE_CONFLICT", body: shareLimitFixtureBody).shareLimit)
        XCTAssertNil(refusal(code: nil, body: shareLimitFixtureBody).shareLimit)
        let forbidden = HttpError(status: 403, message: "HTTP 403", body: #"{"code":"ACCESS_DENIED"}"#, serverCode: "ACCESS_DENIED")
        XCTAssertNil(forbidden.shareLimit)
    }

    func testMalformedDetailsGiveNil() {
        for body in [
            #"{"code":"SHARE_LIMIT"}"#,
            #"{"code":"SHARE_LIMIT","details":[1,2,3]}"#,
            #"{"code":"SHARE_LIMIT","details":{"max":1000,"count":1000}}"#,
            #"{"code":"SHARE_LIMIT","details":{"limit":"directSharesPerDb3","max":"1000","count":1000}}"#,
            #"{"code":"SHARE_LIMIT","details":{"limit":"directSharesPerDb3","max":1000.5,"count":1000}}"#,
            #"{"code":"SHARE_LIMIT","details":{"limit":"directSharesPerDb3","max":true,"count":1000}}"#,
            #"{"code":"SHARE_LIMIT","details":{"limit":"directSharesPerDb3","max":1000}}"#,
            "not json",
            "",
        ] {
            XCTAssertNil(refusal(body: body).shareLimit, body)
        }
        XCTAssertNil(HttpError(status: 409, message: "HTTP 409", body: nil, serverCode: "SHARE_LIMIT").shareLimit)
    }

    func testTheLargestOverrideIsCarriedExactly() {
        let body = #"{"code":"SHARE_LIMIT","details":{"limit":"directSharesPerDb3","max":9007199254740991,"count":9007199254740991}}"#
        XCTAssertEqual(
            refusal(body: body).shareLimit,
            ShareLimitDetails(limit: .directSharesPerDb3, max: 9_007_199_254_740_991, count: 9_007_199_254_740_991)
        )
    }

    func testAnUnknownLimitNameIsCarriedAsItself() {
        let body = #"{"code":"SHARE_LIMIT","details":{"limit":"documentsPerFolder","max":50,"count":50}}"#
        let details = refusal(body: body).shareLimit
        XCTAssertEqual(details?.limit, ShareLimitName(rawValue: "documentsPerFolder"))
        XCTAssertEqual(details?.max, 50)
        XCTAssertEqual(details?.count, 50)
    }

    func testShareLimitNameHasTheFiveNames() {
        XCTAssertEqual(
            [
                ShareLimitName.directSharesPerDb3,
                .groupGrantsPerDb3,
                .collectionsPerDb3,
                .groupsPerCollection,
                .membershipsPerUser,
            ].map(\.rawValue),
            ["directSharesPerDb3", "groupGrantsPerDb3", "collectionsPerDb3", "groupsPerCollection", "membershipsPerUser"]
        )
        XCTAssertEqual(ShareLimitName(rawValue: "groupsPerCollection"), .groupsPerCollection)
        XCTAssertEqual(ShareLimitName.membershipsPerUser.description, "membershipsPerUser")
    }

    func testJsBaoErrorCodeNamesTheCode() {
        XCTAssertEqual(JsBaoErrorCode.shareLimit.rawValue, "SHARE_LIMIT")
        XCTAssertTrue(JsBaoErrorCode.named.contains(.shareLimit))
        XCTAssertEqual(JsBaoErrorCode(rawValue: refusal(body: shareLimitFixtureBody).serverCode ?? ""), .shareLimit)
    }

    /// Edge E9: a refused raw-bytes transfer builds its error from the body's
    /// bytes, and gets the same view.
    func testAnErrorBuiltFromTheBodysBytesHasTheSameDetails() {
        let error = HttpError.fromBytes(status: 409, message: "Upload refused", body: Data(shareLimitFixtureBody.utf8))
        XCTAssertEqual(error.serverCode, "SHARE_LIMIT")
        XCTAssertEqual(
            error.shareLimit,
            ShareLimitDetails(limit: .directSharesPerDb3, max: 1000, count: 1000)
        )
    }
}

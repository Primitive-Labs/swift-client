import XCTest
@testable import JsBaoClient

/// Issue #7205 — `AuthCode` keeps level with the server's `AUTH_CODES`.
///
/// A Sign in with Apple or Google whose provider reports the email as
/// unverified is refused with `EMAIL_NOT_VERIFIED`. With no `AuthCode` case for
/// it, `HttpError.authCode` was `nil` and an app branching on the typed code
/// could not tell the refusal from an unknown failure.
///
/// The parity check reads `src/auth/auth-codes.ts` from the monorepo checkout
/// (and skips in the standalone SwiftPM mirror, which has no server source), so a code
/// added to the server's `AUTH_CODES` fails here until it gets an `AuthCode`
/// case, or is listed in `consoleOnlyCodes` because only the admin console's
/// sign-in and session routes return it (an app built on this SDK never sees
/// those).
///
/// Hermetic: the refusal goes through `AppleCallbackStubURLProtocol`; no dev
/// server and no Apple sheet.
final class AuthCodeServerParityHermeticTests: XCTestCase {

    override func setUp() {
        super.setUp()
        AppleCallbackStubURLProtocol.reset()
    }

    override func tearDown() {
        AppleCallbackStubURLProtocol.reset()
        super.tearDown()
    }

    // MARK: - EMAIL_NOT_VERIFIED

    func testEmailNotVerifiedHasANamedCase() {
        let code = AuthCode(rawValue: "EMAIL_NOT_VERIFIED")
        XCTAssertNotNil(code, "EMAIL_NOT_VERIFIED must decode to a typed AuthCode")
        if let code {
            XCTAssertEqual(String(describing: code), "emailNotVerified")
            XCTAssertEqual(code.rawValue, "EMAIL_NOT_VERIFIED")
        }
    }

    func testAnUnverifiedAppleEmailRefusalCarriesTheTypedCode() async {
        AppleCallbackStubURLProtocol.appleResponse = .failure(
            status: 401,
            code: "EMAIL_NOT_VERIFIED",
            error: "Apple account email is not verified"
        )
        let (auth, _) = makeWiredClients(
            initialToken: "",
            protocolClass: AppleCallbackStubURLProtocol.self,
            emitter: EventEmitter()
        )

        do {
            _ = try await auth.handleAppleCallback(
                identityToken: "eyJ.identity.token",
                rawNonce: "raw-nonce",
                user: "001234.abcdef.5678"
            )
            XCTFail("expected the unverified-email refusal to surface")
        } catch let error as HttpError {
            XCTAssertEqual(error.serverCode, "EMAIL_NOT_VERIFIED")
            XCTAssertEqual(
                error.authCode?.rawValue, "EMAIL_NOT_VERIFIED",
                "the app branches on the typed AuthCode, not the raw serverCode"
            )
            XCTAssertEqual(error.authCode.map { String(describing: $0) }, "emailNotVerified")
        } catch {
            XCTFail("expected HttpError, got \(error)")
        }
    }

    // MARK: - Parity with the server's AUTH_CODES

    /// Codes only the admin console's sign-in, session and scope routes
    /// return. An app's own endpoints never answer with them, so they have no
    /// `AuthCode` case. Every other server code must have one.
    private static let consoleOnlyCodes: Set<String> = [
        // Admin sessions and refresh-token rotation
        "SESSION_REVOKED", "SESSION_EXPIRED", "SESSION_NOT_FOUND",
        "HANDOFF_NOT_AVAILABLE", "HANDOFF_NEEDS_CURRENT_TOKEN",
        // Admin token scopes and app protection levels
        "INSUFFICIENT_SCOPE", "APP_NOT_PINNED", "PROTECTED_APP_STEP_UP_REQUIRED",
        "ROUTE_SCOPE_UNDECLARED", "PROTECTION_OWNER_ONLY", "PROTECTION_FIXED_ON_CHILD",
        // Token exchange, step-up and CI sessions
        "TOKEN_WIDER_THAN_PRESENTED", "DERIVATION_REFUSED", "STEP_UP_PARENT_INVALID",
        "STEP_UP_OUTSIDE_PARENT", "STEP_UP_PIN_REQUIRED", "SESSION_NOT_REFRESHABLE",
        "CI_CREATION_REFUSED", "SESSION_UNSCOPED", "WEB_REFRESH_COOKIE_ONLY",
        "ADMIN_ORIGIN_NOT_ALLOWED",
        // Admin sign-in
        "LOGIN_APP_NOT_CONFIGURED", "LOGIN_ATTEMPT_INVALID", "LOGIN_ALREADY_CLAIMED",
        "LOGIN_ATTEMPT_EXPIRED", "LOGIN_ATTEMPT_WRONG_STATE", "LOGIN_CODE_INVALID",
        "LOGIN_LIMIT_UNAVAILABLE", "LOGIN_AUDIT_FAILED", "GOOGLE_SIGN_IN_INVALID",
        "GOOGLE_EMAIL_UNVERIFIED", "GOOGLE_SUBJECT_MISMATCH", "ADMIN_NOT_ADMITTED",
        "ADMIN_DISABLED", "EMAIL_CODE_INVALID", "EMAIL_CODE_ATTEMPTS_EXCEEDED",
        "EMAIL_SENDS_EXHAUSTED", "EMAIL_SEND_LIMITED",
        // Admin passkeys, step-up and app entry
        "ADMIN_PASSKEY_NOT_STARTED", "ADMIN_PASSKEY_UNKNOWN",
        "ADMIN_PASSKEY_VERIFICATION_FAILED", "ADMIN_PASSKEY_ENROLMENT_CLOSED",
        "ADMIN_PASSKEY_LIMIT_REACHED", "ADMIN_PASSKEY_ALREADY_REGISTERED",
        "ADMIN_PASSKEY_ENROLMENT_REQUIRED", "ADMIN_STEP_UP_REQUIRED",
        "ENTER_APP_REFUSED", "APP_ENTRY_CAPPED", "ADMIN_SIGN_IN_RESET",
        // Super-admin sign-in
        "SUPER_ADMIN_NOT_ALLOWED", "SUPER_ADMIN_GOOGLE_DOMAIN_MISMATCH",
        "SIGN_IN_RATE_LIMITED",
        // The name a first sign-in gives (#7821)
        "ADMIN_NAME_REQUIRED",
        // The account check and an admin's own email change (#7823)
        "ACCOUNT_CHECK_REFUSED", "ACCOUNT_CHECK_OTHER_ADMIN", "ACCOUNT_CHECK_SESSION_ENDED",
        "ACCOUNT_CHECK_STALE", "ADMIN_EMAIL_UNCHANGED", "ADMIN_EMAIL_IN_USE",
        "ADMIN_EMAIL_CHANGE_BOOTSTRAP", "ADMIN_EMAIL_CHANGE_REFUSED",
    ]

    /// The values of the server's `AUTH_CODES` object, read from the source.
    ///
    /// The published SwiftPM mirror carries these tests but not the server
    /// source above the package, so the parity checks skip there. Inside the
    /// monorepo a missing or unreadable `auth-codes.ts` still fails.
    private func serverAuthCodes(file: StaticString = #filePath, line: UInt = #line) throws -> [String] {
        try XCTSkipUnless(
            ClientSourceText.isMonorepoCheckout,
            "the server's AUTH_CODES is repo-root source the standalone mirror does not carry"
        )
        let text = try ClientSourceText.repoFile("src/auth/auth-codes.ts")

        let start = try XCTUnwrap(
            text.range(of: "export const AUTH_CODES = {"),
            "auth-codes.ts no longer declares `export const AUTH_CODES = {`",
            file: file, line: line
        )
        let end = try XCTUnwrap(
            text.range(of: "} as const;", range: start.upperBound..<text.endIndex),
            "AUTH_CODES is not closed by `} as const;`",
            file: file, line: line
        )
        let body = text[start.upperBound..<end.lowerBound]

        let entry = try NSRegularExpression(pattern: #"^\s*([A-Z][A-Z0-9_]*)\s*:\s*"([^"]*)"\s*,?\s*$"#)
        var codes: [String] = []
        for rawLine in body.split(separator: "\n", omittingEmptySubsequences: false) {
            let lineText = String(rawLine)
            let trimmed = lineText.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("//") { continue }
            let range = NSRange(lineText.startIndex..., in: lineText)
            guard let match = entry.firstMatch(in: lineText, range: range),
                  let key = Range(match.range(at: 1), in: lineText),
                  let value = Range(match.range(at: 2), in: lineText)
            else {
                XCTFail("unparsed AUTH_CODES line: \(trimmed)", file: file, line: line)
                continue
            }
            XCTAssertEqual(
                String(lineText[key]), String(lineText[value]),
                "an AUTH_CODES key differs from its value", file: file, line: line
            )
            codes.append(String(lineText[value]))
        }
        return codes
    }

    func testTheSourceParseFindsTheServersCodes() throws {
        let codes = try serverAuthCodes()
        XCTAssertGreaterThan(codes.count, 50, "the AUTH_CODES parse came back nearly empty")
        for known in ["ADDED_TO_WAITLIST", "EMAIL_NOT_VERIFIED", "SESSION_REVOKED", "WAITLIST_ENTRY_UPDATED"] {
            XCTAssertTrue(codes.contains(known), "\(known) missing from the parse")
        }
    }

    func testEveryAppFacingServerCodeHasAnAuthCodeCase() throws {
        let missing = try serverAuthCodes().filter {
            !Self.consoleOnlyCodes.contains($0) && AuthCode(rawValue: $0) == nil
        }
        XCTAssertEqual(
            missing, [],
            "add an AuthCode case for each server code an app can receive, or list it in consoleOnlyCodes if only the admin console returns it"
        )
    }

    func testTheConsoleOnlyListNamesOnlyServerCodesWithNoCase() throws {
        let server = Set(try serverAuthCodes())
        XCTAssertEqual(
            Self.consoleOnlyCodes.subtracting(server).sorted(), [],
            "consoleOnlyCodes names a code AUTH_CODES no longer has"
        )
        XCTAssertEqual(
            Self.consoleOnlyCodes.filter { AuthCode(rawValue: $0) != nil }.sorted(), [],
            "a code with an AuthCode case is not console-only"
        )
    }
}

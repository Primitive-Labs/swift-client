import CryptoKit
import Foundation
@testable import JsBaoClient

/// A test app and the two tokens that work it (#6968).
///
/// `ownerJWT` is the app's first user, an ordinary member: no app user has
/// app authority, so it gets what grants and rules allow. `consoleJWT` is the
/// console token that operates the app (settings, db3 types, buckets, a db3's
/// sync, app and public access, another user's alias or access), as the JS
/// fixture's `consoleJWT`.
struct TestApp {
    let appId: String
    let name: String
    let ownerUserId: String
    let ownerJWT: String
    let consoleJWT: String

    /// Who the server records for a console write on an app route (a grant's
    /// `grantedBy`, `publicAccessUpdatedBy`): the app's system id, since a
    /// console admin is no app user.
    var consoleActorId: String { "sys:\(appId)" }
}

struct TestUser {
    let userId: String
    let email: String
    let name: String
    let role: String
    let jwt: String
}

/// Manages test lifecycle: creates apps, users, documents via the server's admin API.
///
/// Authenticates as the super-admin `TestConfig.superAdminJwt()` resolves: a
/// `TEST_SUPERADMIN_JWT`, an email-only token for `TEST_SUPERADMIN_EMAIL`, or an
/// admin the local dev server provisions for the suite.
///
/// `@unchecked Sendable`: the harness is shared by concurrent tasks in several
/// tests (a `TaskGroup` creating documents in parallel, for instance). Its three
/// mutable slots are the only shared state and each one lives in a `LockedBox`,
/// so every read and write of them is serialised. `URLSession` is `Sendable`
/// already.
final class TestContext: @unchecked Sendable {
    private let createdAppsBox = LockedBox([String]())
    private let session: URLSession
    private let superuserJWTBox = LockedBox("")
    private let superuserEmailBox = LockedBox("")

    private var createdApps: [String] {
        get { createdAppsBox.value }
        set { createdAppsBox.value = newValue }
    }
    private var superuserJWT: String {
        get { superuserJWTBox.value }
        set { superuserJWTBox.value = newValue }
    }
    private var superuserEmail: String {
        get { superuserEmailBox.value }
        set { superuserEmailBox.value = newValue }
    }

    init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = TestConfig.timeouts.httpRequest
        self.session = URLSession(configuration: config)
    }

    // MARK: - Initialization

    func initialize() async throws {
        // The suite's super-admin token: TEST_SUPERADMIN_JWT, else an
        // email-only token for TEST_SUPERADMIN_EMAIL, else an admin the local
        // server provisions (TestConfig.resolveSuperAdminCredential, #3885).
        let jwt = try await TestConfig.superAdminJwt()
        self.superuserJWT = jwt

        // Extract the admin email from the JWT payload so we can use it as initialAdminEmail
        self.superuserEmail = Self.extractEmailFromJWT(jwt) ?? ""

        // Preflight: verify server is reachable and JWT is valid
        do {
            let meResult = try await adminGet("/admin/api/me")
            // If we didn't get the email from the JWT, try from /me response
            if superuserEmail.isEmpty {
                superuserEmail = meResult["email"] as? String
                    ?? (meResult["admin"] as? [String: Any])?["email"] as? String
                    ?? ""
            }
        } catch {
            // Try root to check if server is up at all
            let rootUrl = URL(string: TestConfig.httpUrl)!
            do {
                let (_, response) = try await session.data(for: URLRequest(url: rootUrl))
                if let http = response as? HTTPURLResponse, http.statusCode > 0 {
                    // Server is up but admin auth failed
                    throw TestSetupError(
                        "Server is reachable but admin auth failed. "
                        + "Check your TEST_SUPERADMIN_JWT. Original error: \(error)"
                    )
                }
            } catch let rootError where !(rootError is TestSetupError) {
                throw TestSetupError(
                    "Dev server is not reachable at \(TestConfig.httpUrl). "
                    + "Start it with: node debug-server.js"
                )
            }
        }

        guard !superuserEmail.isEmpty else {
            throw TestSetupError(
                "Could not determine super-admin email from JWT or /admin/api/me. "
                + "Ensure your TEST_SUPERADMIN_JWT is valid."
            )
        }
    }

    /// Decode the payload of a JWT (without verifying the signature) and extract the "email" claim.
    private static func extractEmailFromJWT(_ jwt: String) -> String? {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var base64 = String(parts[1])
        // Pad to multiple of 4 for base64 decoding
        while base64.count % 4 != 0 { base64.append("=") }
        guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let email = json["email"] as? String else {
            return nil
        }
        return email
    }

    // MARK: - App Management

    func createTestApp(name: String) async throws -> TestApp {
        let uniqueName = "\(name)-\(UUID().uuidString.prefix(8))"

        // Create app via admin API.
        // Use the super-admin's own email as initialAdminEmail — the admin API
        // requires this to reference an existing admin user.
        let appResult = try await adminPost("/admin/api/apps", body: [
            "name": uniqueName,
            "mode": "public",
            "initialAdminEmail": superuserEmail,
            "description": "Swift integration test app",
        ])

        guard let appId = appResult["appId"] as? String else {
            throw TestSetupError("Failed to create app: missing appId in response \(appResult)")
        }

        createdAppsBox.withValue { $0.append(appId) }

        // A console admin is never an app user, so creating the app leaves it
        // with no app users. The app's first user is added as a member: app
        // roles are removed, and the server refuses an `owner` or `admin` role
        // with `APP_ROLES_REMOVED`. Operator work goes through `consoleJWT`.
        let owner = try await createTestUser(
            appId: appId,
            email: "swift-owner-\(UUID().uuidString.prefix(8))@test.local",
            name: "\(uniqueName) Owner"
        )

        return TestApp(
            appId: appId,
            name: uniqueName,
            ownerUserId: owner.userId,
            ownerJWT: owner.jwt,
            consoleJWT: superuserJWT
        )
    }

    /// Adds a user to the app and mints their token. `member` is the only role
    /// the server grants; any other is refused `APP_ROLES_REMOVED` (#6968).
    /// Operator work uses the app's `consoleJWT`, not a user.
    func createTestUser(appId: String, role: String = "member", email: String? = nil, name: String? = nil) async throws -> TestUser {
        let userEmail = email ?? "swift-user-\(UUID().uuidString.prefix(8))@test.local"
        let userName = name ?? "Swift Test User"

        // Add user to app via admin API
        let addResult = try await adminPost(
            "/admin/api/apps/\(appId)/users/add-by-email",
            body: ["email": userEmail, "role": role]
        )

        guard let userId = addResult["userId"] as? String
                ?? (addResult["user"] as? [String: Any])?["userId"] as? String else {
            throw TestSetupError("Failed to add user: missing userId in response \(addResult)")
        }

        // Mint test JWT
        let jwt = try await mintTestJwt(appId: appId, userId: userId, role: role)

        return TestUser(userId: userId, email: userEmail, name: userName, role: role, jwt: jwt)
    }

    /// Sign in through the email-code path with the `+primitivetest` bypass
    /// (magic code `000000`) and return the provisioned user's id. The app
    /// must have `emailSignInEnabled` on and the address's base listed in
    /// `testAccountBaseEmails` (both via `updateAppSettings(appId:settings:)`).
    ///
    /// Unlike `createTestUser`, which goes through admin add-by-email and gets
    /// the email's local part written as a placeholder name, OTP provisioning
    /// passes no `name` — so this is the only harness path that produces a user
    /// the server has no name for (#2980).
    func signInWithTestOtp(appId: String, email: String) async throws -> String {
        let url = URL(string: "\(TestConfig.httpUrl)/app/\(appId)/api/auth/otp/verify")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(TestConfig.globalAdminAppId, forHTTPHeaderField: "X-Global-Admin-App-Id")
        request.httpBody = try JSONSerialization.data(
            withJSONObject: ["email": email, "code": "000000"]
        )

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw TestSetupError("Non-HTTP response")
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw TestSetupError("HTTP \(httpResponse.statusCode) POST /auth/otp/verify: \(text)")
        }

        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        guard let userId = (json["user"] as? [String: Any])?["userId"] as? String else {
            throw TestSetupError("OTP verify returned no user id: \(json)")
        }
        return userId
    }

    /// Update app settings via `PUT /app/{appId}/api/settings`, as the test
    /// superuser. `jwt` is not sent: callers pass the app's first user's
    /// token, and an app user is a member, who cannot change settings.
    func updateAppSettings(appId: String, updates: [String: Any], jwt _: String) async throws {
        try await updateAppSettings(appId: appId, body: updates)
    }

    // MARK: - Document Operations

    func createDocument(appId: String, jwt: String, title: String? = nil) async throws -> String {
        let body: [String: Any] = ["title": title ?? "Swift Test Doc \(UUID().uuidString.prefix(8))"]

        let result = try await appPost(appId: appId, path: "/documents", body: body, jwt: jwt)

        guard let documentId = result["documentId"] as? String
                ?? (result["data"] as? [String: Any])?["documentId"] as? String else {
            throw TestSetupError("Failed to create document: missing documentId in response \(result)")
        }
        return documentId
    }

    func grantPermission(appId: String, documentId: String, userId: String, permission: String, jwt: String) async throws {
        _ = try await appRequest(
            method: "PUT",
            appId: appId,
            path: "/documents/\(documentId)/permissions",
            body: ["userId": userId, "permission": permission],
            jwt: jwt
        )
    }

    // MARK: - Workflow Operations
    //
    // Thin helpers over the admin workflow CRUD used by the workflow
    // integration tests (start / runSync / the apply flow). Mirrors the JS
    // test helpers in sample-app/src/pages/Tests.tsx.

    /// Create a workflow (the create writes the active configuration from
    /// `steps` under the workflow-config model) and activate it.
    /// Returns the workflowId. `requiresClientApply` defaults to true so
    /// the run parks in `apply_pending` until a client claims and applies.
    /// The helper does not go near the legacy publish endpoint: it was
    /// retired in #2768, and activation is the workflow's active
    /// configuration.
    @discardableResult
    func setupWorkflow(
        appId: String,
        workflowKey: String,
        steps: [[String: Any]],
        requiresClientApply: Bool = true
    ) async throws -> String {
        let createRes = try await adminPost(
            "/admin/api/apps/\(appId)/workflows",
            body: [
                "workflowKey": workflowKey,
                "name": workflowKey,
                "description": "Swift test workflow",
                // #2652: caller workflows must state who may start them.
                "accessRule": "true",
                "steps": steps,
            ]
        )
        guard let workflow = createRes["workflow"] as? [String: Any],
              let workflowId = workflow["workflowId"] as? String else {
            throw TestSetupError("Failed to create workflow: \(createRes)")
        }

        // No status here: it is server-owned (#2803) and creation already
        // yields an active workflow — the endpoint rejects a status key.
        _ = try await adminRequest(
            method: "PATCH",
            path: "/admin/api/apps/\(appId)/workflows/\(workflowId)",
            body: [
                "requiresClientApply": requiresClientApply,
            ]
        )

        return workflowId
    }

    // MARK: - Server functions (#3278)

    /// What `pushFunction` created: the function header and the config
    /// version the bundle went into.
    struct PushedFunction {
        let functionId: String
        let functionKey: String
        let configId: String?
    }

    /// Push a server function through the admin family, the way the JS
    /// `pushTestFunction` helper (`tests/helpers/server-function-helper.ts`)
    /// does: `POST /admin/api/apps/{appId}/functions` creates the header, then
    /// `POST .../functions/{id}/configs` pushes one config version carrying
    /// the base64 TOML, sources and bundle plus the bundle's SHA-256
    /// `contentHash`. `bundle` is ESM whose default export is the handler.
    ///
    /// `durable` and `mode` name the runtime a caller had in mind, and are
    /// not sent: a function has no runtime key since #3482 (the caller picks
    /// it at each call), and since #3188 the server refuses a push whose TOML
    /// or payload still carries `mode` or `durable`. The helper pushes what
    /// the JS helper pushes. `inputSchema` / `outputSchema` are the JSON
    /// schemas the server validates against, when the case is about them.
    ///
    /// #6957 — every pushed version has an `authorize`, because a caller cannot
    /// call one without. As the JS helper does, a bundle that names `authorize`
    /// is pushed as written, and a bare handler is wrapped by `admittingBundle`.
    ///
    /// #5775 — the configs push carries what the current CLI sends, as the JS
    /// helper's `withFunctionSchemaPayload` does: the TOML declares the
    /// header's `inputSchema` / `outputSchema` (a push with a compiled payload
    /// binds the header's schemas to the TOML's, so one the TOML left out
    /// would be cleared), and `compiled` / `provenance` hold their compile. A
    /// ref-free schema compiles to itself with no provenance, so that is what
    /// is sent; a schema holding `$ref` or `$defs` is refused here, before
    /// anything is created, rather than as a mismatch from the server.
    @discardableResult
    func pushFunction(
        appId: String,
        functionKey: String,
        bundle: String,
        durable: Bool = false,
        /// #3454 — `"request"`, `"task"` or `"any"`; not sent (see above).
        mode: String? = nil,
        inputSchema: [String: Any]? = nil,
        outputSchema: [String: Any]? = nil,
        /// Extra `[function]` lines, such as `public = true`.
        tomlExtra: String = ""
    ) async throws -> PushedFunction {
        let schemas = try Self.functionSchemaPayload(
            functionKey: functionKey, inputSchema: inputSchema, outputSchema: outputSchema
        )
        let base = "/admin/api/apps/\(appId)/functions"
        var header: [String: Any] = ["functionKey": functionKey]
        if let inputSchema { header["inputSchema"] = inputSchema }
        if let outputSchema { header["outputSchema"] = outputSchema }
        let created = try await adminPost(base, body: header)
        guard let functionId = created["functionId"] as? String else {
            throw TestSetupError("Failed to create function \(functionKey): \(created)")
        }

        let entry = "functions/\(functionKey).ts"
        let toml = "[function]\nkey = \"\(functionKey)\"\n" + schemas.tomlLines.map { "\($0)\n" }.joined() + tomlExtra
        let bundleData = Data(Self.admittingBundle(bundle).utf8)
        let contentHash = SHA256.hash(data: bundleData)
            .map { String(format: "%02x", $0) }
            .joined()
        let config: [String: Any] = [
            "entry": entry,
            "toml": Data(toml.utf8).base64EncodedString(),
            "sources": [["path": entry, "content": bundleData.base64EncodedString()]],
            "bundle": bundleData.base64EncodedString(),
            "contentHash": contentHash,
            "compiled": schemas.compiled,
            "provenance": schemas.provenance,
        ]
        let (status, pushed) = try await jsonRequest(
            method: "POST", path: "\(base)/\(functionId)/configs", body: config, jwt: superuserJWT
        )
        guard (200..<300).contains(status) else {
            throw TestSetupError("Failed to push function \(functionKey): HTTP \(status) \(pushed)")
        }
        return PushedFunction(
            functionId: functionId,
            functionKey: functionKey,
            configId: pushed["configId"] as? String
        )
    }

    /// `bundle`, whose default export is a bare handler, as an `authorize`
    /// version that admits every caller — the JS helper's `admittingBundle`
    /// (#6957). The handler is handed the whole input a caller sent, as a bare
    /// handler was: the object form's `input` list admits only keys the
    /// `inputSchema` declares, so `authorize` carries the input to it as
    /// `ctx.auth`. A bundle that names `authorize`, or has no `export default`,
    /// is answered unchanged.
    static func admittingBundle(_ bundle: String) -> String {
        // Its own key, not a platform call (`ctx.channels.authorize`) or a quoted word.
        if bundle.range(of: "(?<![.\\w\"'`])authorize\\b(?![\"'`])", options: .regularExpression) != nil { return bundle }
        guard let opening = bundle.range(of: "(?m)^[ \\t]*export default ", options: .regularExpression),
              let export = bundle.range(of: "export default ", range: opening)
        else { return bundle }
        let opened = String(bundle[..<export.lowerBound]) + "const __admittedHandler = " + String(bundle[export.upperBound...])
        return opened + """

            ;
            import { allow as __allow, defineFunction as __defineFunction } from "primitive-functions";
            export default __defineFunction({
              input: [],
              authorize: async (input) => __allow({ fixtureInput: input }),
              handler: (input, ctx, step) =>
                __admittedHandler("fixtureInput" in (ctx.auth ?? {}) ? ctx.auth.fixtureInput : input, ctx, step),
            });

            """
    }

    /// The schema part of a configs push for `pushFunction` (#5775): the
    /// `[function]` lines declaring each given schema as a JSON string, and
    /// the `compiled` / `provenance` payload the server checks against its
    /// own compile of those lines. Only a ref-free schema compiles to itself,
    /// so one holding `$ref` or `$defs` is refused naming the keyword.
    static func functionSchemaPayload(
        functionKey: String,
        inputSchema: [String: Any]?,
        outputSchema: [String: Any]?
    ) throws -> (tomlLines: [String], compiled: [String: Any], provenance: [String: Any]) {
        var tomlLines: [String] = []
        var compiled: [String: Any] = ["inputSchema": NSNull(), "outputSchema": NSNull()]
        let provenance: [String: Any] = ["inputSchema": [String: Any](), "outputSchema": [String: Any]()]
        for (field, schema) in [("inputSchema", inputSchema), ("outputSchema", outputSchema)] {
            guard let schema else { continue }
            let found = refKeywords(in: schema).sorted()
            if !found.isEmpty {
                throw TestSetupError(
                    "pushFunction cannot push \(functionKey): its \(field) holds \(found.joined(separator: ", ")). "
                        + "The helper sends a schema as its own compile, which only a ref-free schema is; "
                        + "inline the definition, or push the function with the CLI."
                )
            }
            let data = try JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys, .withoutEscapingSlashes])
            tomlLines.append("\(field) = \(tomlBasicString(String(decoding: data, as: UTF8.self)))")
            compiled[field] = try JSONSerialization.jsonObject(with: data)
        }
        return (tomlLines, compiled, provenance)
    }

    /// The ref keywords (`$ref`, `$defs`) anywhere in `value`.
    private static func refKeywords(in value: Any) -> Set<String> {
        var found = Set<String>()
        if let object = value as? [String: Any] {
            for (key, child) in object {
                if key == "$ref" || key == "$defs" { found.insert(key) }
                found.formUnion(refKeywords(in: child))
            }
        } else if let array = value as? [Any] {
            for child in array { found.formUnion(refKeywords(in: child)) }
        }
        return found
    }

    /// `text` as a TOML basic string: quotes, backslashes and control
    /// characters escaped, everything else written as itself.
    static func tomlBasicString(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    out += String(format: "\\u%04X", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    // MARK: - App settings

    /// PATCH-style update of app-level settings via the admin API
    /// (`PUT /admin/api/apps/{appId}` — e.g. `emailSignInEnabled`).
    /// Mirrors the JS tests' `adminHttpClient().put`.
    func updateAppSettings(appId: String, settings: [String: Any]) async throws {
        _ = try await adminRequest(
            method: "PUT",
            path: "/admin/api/apps/\(appId)",
            body: settings
        )
    }

    // MARK: - Cleanup

    func cleanup() async {
        for appId in createdApps {
            _ = try? await adminRequest(method: "DELETE", path: "/admin/api/apps/\(appId)", body: nil)
        }
        createdAppsBox.withValue { $0.removeAll() }
    }

    // MARK: - Private HTTP Helpers

    /// Mint a test JWT, waiting out the membership the caller just wrote.
    ///
    /// `createTestUser` adds the member and mints in the next breath, and the
    /// mint route answers the question with its own point read of `AppUser`
    /// (`src/admin-api.ts`). Under load that read can still be the state
    /// before the add, and the setup dies with
    /// `HTTP 400 … User is not a member of this app` — a failure in a helper,
    /// reported against whichever suite happened to call it. It is not
    /// hypothetical: #3183 hit it as a non-ok `add-by-email`, it failed
    /// `InvitationTests` on 2026-09-16 and `InterleavedTests` on 2026-09-17,
    /// and on 2026-09-17 it failed `LifecycleTests` — inside a full-package
    /// run, where the two seconds this used to wait were not enough. Each time
    /// it passed alone, and each time it cost a checkpoint replay.
    ///
    /// `createTestApp` makes it likelier than the doc above suggests: every app
    /// names the same super-admin email, so the OWNER is one long-lived user
    /// reused across apps and it is the new app's membership row, not the user,
    /// that the mint is waiting for.
    ///
    /// So the wait is bounded and narrow: only that refusal is retried, only
    /// for ten seconds — enough for the load a whole-package run puts on the
    /// dev server, which is where this last bit — and the server's own error is
    /// what surfaces if the membership never appears. A user who genuinely is
    /// not a member still fails, with the same message, and the wait it sat
    /// through is named so the next reader can tell the two apart.
    private static let mintMembershipWait: TimeInterval = 10
    private static let mintRetryInterval: TimeInterval = 0.2

    private func mintTestJwt(appId: String, userId: String, role: String) async throws -> String {
        var lastError: Error?
        let attempts = Int(Self.mintMembershipWait / Self.mintRetryInterval)
        for _ in 0..<attempts {
            do {
                let result = try await adminPost(
                    "/admin/api/apps/\(appId)/users/\(userId)/mint-test-jwt",
                    body: ["role": role]
                )
                guard let token = result["token"] as? String else {
                    throw TestSetupError("Failed to mint JWT: missing token in response \(result)")
                }
                return token
            } catch let error as TestSetupError
                where error.message.contains("User is not a member of this app") {
                lastError = error
                try await Task.sleep(
                    nanoseconds: UInt64(Self.mintRetryInterval * 1_000_000_000)
                )
            }
        }
        throw TestSetupError(
            "Failed to mint a JWT for \(userId) in \(appId) after "
                + "\(Int(Self.mintMembershipWait))s of waiting for the membership: "
                + "\((lastError as? TestSetupError)?.message ?? "no answer")"
        )
    }

    /// Mint a server-signed refresh token for an existing app user via the
    /// dev-server's `mint-test-jwt` endpoint (test-features-gated, prod-blocked).
    ///
    /// The server signs the refresh token with its own `JWT_SECRET` and records
    /// a `Session`, exactly as a real login does — so the cold-start
    /// refresh-cookie test no longer forges a token against a guessed secret
    /// (`TestConfig.jwtSecret`). That forge approach broke whenever the test's
    /// secret didn't match the server's (the /auth/refresh call then 401s), which
    /// is exactly what the nightly hit. See `docs/feedback/swift-client.md`
    /// entry 2026-04-21 for the original ask.
    func mintRefreshToken(appId: String, userId: String) async throws -> String {
        let result = try await adminPost(
            "/admin/api/apps/\(appId)/users/\(userId)/mint-test-jwt",
            body: ["includeRefreshToken": true]
        )
        guard let refreshToken = result["refreshToken"] as? String else {
            throw TestSetupError(
                "Failed to mint refresh token: missing refreshToken in response \(result)"
            )
        }
        return refreshToken
    }

    /// `PUT /app/{appId}/api/settings` with `body`, as the test superuser
    /// (for example, turning `signedOutAccess` on).
    func updateAppSettings(appId: String, body: [String: Any]) async throws {
        let (status, answer) = try await jsonRequest(
            method: "PUT", path: "/app/\(appId)/api/settings", body: body, jwt: superuserJWT
        )
        guard (200..<300).contains(status) else {
            throw TestSetupError("Failed to update settings of \(appId): HTTP \(status) \(answer)")
        }
    }

    @discardableResult
    func adminGet(_ path: String) async throws -> [String: Any] {
        try await adminRequest(method: "GET", path: path, body: nil)
    }

    /// Update writable app fields via `PUT /admin/api/apps/{appId}` (e.g.
    /// `googleClients` — the per-platform client map — for the OAuth flow
    /// tests, or `emailRedirectUris` for magic link). Returns the canonical
    /// admin-API app shape. The retired scalars (`googleClientId`,
    /// `googleClientSecret`, `redirectUris`) are rejected by the server (#2891).
    @discardableResult
    func updateTestApp(appId: String, fields: [String: Any]) async throws -> [String: Any] {
        try await adminRequest(method: "PUT", path: "/admin/api/apps/\(appId)", body: fields)
    }

    /// #3449 — internal rather than private, so a suite can reach an admin
    /// route this context has no bespoke helper for. `createTestApp`,
    /// `createTestUser` and `pushFunction` cover the routes suites have needed
    /// so far; a failed DSL durable run needs a published workflow, and adding
    /// a one-caller `createWorkflow` helper here would be a second door to the
    /// same admin API.
    @discardableResult
    func adminPost(_ path: String, body: [String: Any]) async throws -> [String: Any] {
        try await adminRequest(method: "POST", path: path, body: body)
    }

    /// Create a group through the admin API's
    /// `POST /admin/api/apps/{appId}/groups` (#4737). On the app routes only a
    /// server function creates a group, and a session's `groups.create` is
    /// refused, so live suites make their groups here: the Swift twin of
    /// `tests/helpers/create-group-4735.ts`.
    ///
    /// `custodian` defaults to `user:<ownerUserId>`, the app's first
    /// user, who was the caller of the session creates this replaces.
    /// `initialMembers` are `(userId, role)` pairs, `role`
    /// `manager` or `member`. The server mints the group's id (#4917): read it
    /// from the returned `GroupInfo`.
    @discardableResult
    func createGroup(
        app: TestApp,
        name: String,
        custodian: String? = nil,
        initialMembers: [(userId: String, role: String)] = [],
        initialMetadata: [String: Any]? = nil,
        settings: [String: Any]? = nil
    ) async throws -> GroupInfo {
        var body: [String: Any] = ["name": name, "custodian": custodian ?? "user:\(app.ownerUserId)"]
        if !initialMembers.isEmpty {
            body["initialMembers"] = initialMembers.map { ["userId": $0.userId, "role": $0.role] }
        }
        if let initialMetadata { body["initialMetadata"] = initialMetadata }
        if let settings { body["settings"] = settings }
        let data = try await adminData(method: "POST", path: "/admin/api/apps/\(app.appId)/groups", body: body)
        return try JSONDecoder().decode(GroupInfo.self, from: data)
    }

    /// Create a blob bucket through the admin API
    /// (`POST /admin/api/apps/{appId}/blob-buckets`, #6973), as the
    /// super-admin: no app user manages buckets (#6968), and the client's own
    /// bucket calls are deprecated (#7704).
    func createBlobBucket(appId: String, params: CreateBlobBucketParams) async throws -> BlobBucketInfo {
        try await blobBucketRequest(method: "POST", appId: appId, path: "", params: params)
    }

    /// Change a bucket through the admin API
    /// (`PATCH /admin/api/apps/{appId}/blob-buckets/{bucketId}`), as the super-admin.
    func updateBlobBucket(appId: String, bucketIdOrKey: String, params: UpdateBlobBucketParams) async throws -> BlobBucketInfo {
        try await blobBucketRequest(method: "PATCH", appId: appId, path: "/\(bucketIdOrKey)", params: params)
    }

    /// Delete a bucket and its blobs through the admin API
    /// (`DELETE /admin/api/apps/{appId}/blob-buckets/{bucketId}`), as the
    /// super-admin. The answer is `{ deleted }`, not the bucket.
    func deleteBlobBucket(appId: String, bucketIdOrKey: String) async throws -> BlobDeletedResult {
        let data = try await adminData(method: "DELETE", path: "/admin/api/apps/\(appId)/blob-buckets/\(bucketIdOrKey)", body: nil)
        return try JSONDecoder().decode(BlobDeletedResult.self, from: data)
    }

    private func blobBucketRequest<P: Encodable>(method: String, appId: String, path: String, params: P) async throws -> BlobBucketInfo {
        let body = try JSONSerialization.jsonObject(with: JSONEncoder().encode(params)) as? [String: Any]
        let data = try await adminData(method: method, path: "/admin/api/apps/\(appId)/blob-buckets\(path)", body: body)
        return try JSONDecoder().decode(BlobBucketInfo.self, from: data)
    }

    /// Publish `toml` as the app's `user-properties.toml` through the admin
    /// API (`PUT /admin/api/apps/{appId}/users/properties`), as the
    /// super-admin (#5387).
    func pushUserProperties(appId: String, toml: String) async throws {
        try await adminRequest(method: "PUT", path: "/admin/api/apps/\(appId)/users/properties", body: ["schema": toml])
    }

    /// Write a member's properties through the admin API
    /// (`PATCH /admin/api/apps/{appId}/users/{userId}/properties`), which
    /// reaches every declared field, as the super-admin (#5387).
    func writeUserProperties(appId: String, userId: String, patch: [String: Any]) async throws {
        try await adminRequest(method: "PATCH", path: "/admin/api/apps/\(appId)/users/\(userId)/properties", body: ["patch": patch])
    }

    @discardableResult
    private func adminRequest(method: String, path: String, body: [String: Any]?) async throws -> [String: Any] {
        let data = try await adminData(method: method, path: path, body: body)
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// A request whose refusal the caller reads: the status and the JSON body,
    /// never a throw on a non-2xx answer.
    private func jsonRequest(method: String, path: String, body: [String: Any]?, jwt: String?) async throws -> (Int, [String: Any]) {
        var request = URLRequest(url: URL(string: "\(TestConfig.httpUrl)\(path)")!)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let jwt { request.setValue("Bearer \(jwt)", forHTTPHeaderField: "Authorization") }
        request.setValue(TestConfig.globalAdminAppId, forHTTPHeaderField: "X-Global-Admin-App-Id")
        if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw TestSetupError("Non-HTTP response")
        }
        return (httpResponse.statusCode, (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:])
    }

    private func adminData(method: String, path: String, body: [String: Any]?) async throws -> Data {
        let url = URL(string: "\(TestConfig.httpUrl)\(path)")!
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(superuserJWT)", forHTTPHeaderField: "Authorization")
        request.setValue(TestConfig.globalAdminAppId, forHTTPHeaderField: "X-Global-Admin-App-Id")

        if let body = body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw TestSetupError("Non-HTTP response")
        }

        guard (200..<300).contains(httpResponse.statusCode) else {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw TestSetupError("HTTP \(httpResponse.statusCode) \(method) \(path): \(text)")
        }

        return data
    }

    @discardableResult
    private func appPost(appId: String, path: String, body: [String: Any], jwt: String) async throws -> [String: Any] {
        try await appRequest(method: "POST", appId: appId, path: path, body: body, jwt: jwt)
    }

    /// Raw app-API request as a given user. Internal (not private) so tests can
    /// exercise endpoints the Swift client does not expose yet — e.g. the
    /// metadata-category configs and metadata read/write routes (#1451).
    @discardableResult
    func appRequest(method: String, appId: String, path: String, body: [String: Any]?, jwt: String) async throws -> [String: Any] {
        let url = URL(string: "\(TestConfig.httpUrl)/app/\(appId)/api\(path)")!
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(jwt)", forHTTPHeaderField: "Authorization")
        request.setValue(TestConfig.globalAdminAppId, forHTTPHeaderField: "X-Global-Admin-App-Id")

        if let body = body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw TestSetupError("Non-HTTP response")
        }

        guard (200..<300).contains(httpResponse.statusCode) else {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw TestSetupError("HTTP \(httpResponse.statusCode) \(method) /app/\(appId)/api\(path): \(text)")
        }

        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }
}

// MARK: - Error Type

struct TestSetupError: LocalizedError, CustomStringConvertible {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
    var description: String { message }
}

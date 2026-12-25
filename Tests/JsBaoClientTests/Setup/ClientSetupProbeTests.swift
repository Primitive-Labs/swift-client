import Foundation
import XCTest

/// The Swift suite's test setup against the dev server: the `swift` leg of
/// the client-setup-check gate (scripts/client-setup-check.sh, #7352).
///
/// Every live Swift suite sets up through `TestContext`: `initialize()`
/// resolves the super-admin, and `createTestApp` creates an app with an owner
/// and mints the owner's token. The probe checks that token with
/// `GET /app/{appId}/api/me` (the owner's own id back). A failure appends one
/// line, the harness's `TestSetupError` with the server's status and body, to
/// the file `CLIENT_SETUP_REPORT` names, which the gate prints as its verdict.
/// The app is deleted in `tearDown`, whatever happened.
final class ClientSetupProbeTests: XCTestCase {
    private var ctx: TestContext!

    override func setUp() async throws {
        ctx = TestContext()
    }

    override func tearDown() async throws {
        await ctx?.cleanup()
    }

    func testATestAppsOwnerTokenReadsTheOwnersProfile() async throws {
        do {
            try await ctx.initialize()
            let app = try await ctx.createTestApp(name: "client-setup-swift-7352")
            let me = try await ctx.appRequest(
                method: "GET", appId: app.appId, path: "/me", body: nil, jwt: app.ownerJWT
            )
            guard me["userId"] as? String == app.ownerUserId else {
                throw TestSetupError(
                    "GET /app/\(app.appId)/api/me with the owner token answered \(me), not the owner \(app.ownerUserId)"
                )
            }
        } catch {
            Self.report("\(error)")
            throw error
        }
    }

    /// Appends `message`, as one line, to the gate's report file when it set one.
    private static func report(_ message: String) {
        guard let path = ProcessInfo.processInfo.environment["CLIENT_SETUP_REPORT"], !path.isEmpty else { return }
        let line = message.split(whereSeparator: \.isNewline).joined(separator: " ") + "\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(data)
            handle.closeFile()
        } else {
            FileManager.default.createFile(atPath: path, contents: data)
        }
    }
}

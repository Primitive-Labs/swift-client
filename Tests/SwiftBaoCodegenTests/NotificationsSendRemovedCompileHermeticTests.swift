import Foundation
import XCTest

/// #6970 behavior 11 — `NotificationsAPI.send(params:)` is gone, held by the
/// compiler (`swiftc -typecheck` against the `JsBaoClient` module this test
/// run built, through `LibraryTypecheck`).
///
/// - A call to `send(params:)` on the sub-API fails on its own line, and no
///   other line does.
/// - `SendNotificationParams`, `NotificationSendResponse` and the result
///   types they hold stay public and typecheck with no diagnostic. A
///   notification is sent from a server function
///   (`ctx.api.notifications.send`).
final class NotificationsSendRemovedCompileHermeticTests: XCTestCase {

    private var directories: [URL] = []

    override func tearDown() {
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
        directories = []
        super.tearDown()
    }

    private func typecheck(_ source: String) throws -> (status: Int32, output: String) {
        let directory = try LibraryTypecheck.scratch("notifications-send-6970")
        directories.append(directory)
        let file = directory.appending(path: "usage.swift")
        try source.write(to: file, atomically: true, encoding: .utf8)
        return try LibraryTypecheck.typecheck([file], for: Self.self)
    }

    private static let refused = """
        import Foundation
        import JsBaoClient

        func send(_ api: NotificationsAPI) async throws {
            let params = SendNotificationParams(title: "Hi", body: "There", target: .init(userId: "u1"))
            _ = try await api.send(params: params) // REFUSE
        }
        """

    func testSendFailsOnItsLine() throws {
        let result = try typecheck(Self.refused)
        XCTAssertNotEqual(result.status, 0, result.output)
        XCTAssertEqual(LibraryTypecheck.errorLines(result.output, file: "usage.swift"), LibraryTypecheck.refuseLines(Self.refused), result.output)
    }

    private static let accepted = """
        import Foundation
        import JsBaoClient

        func shapes() -> (SendNotificationParams, NotificationSendResponse) {
            let params = SendNotificationParams(
                title: "Hi",
                body: "There",
                target: .init(userId: "u1"),
                channels: ["in-app"],
                idempotencyKey: "k1"
            )
            let attempt = NotificationTokenAttempt(tokenSuffix: "abcd1234", status: "delivered")
            let result = NotificationSendResult(channel: "push", status: "delivered", tokenAttempts: [attempt])
            let response = NotificationSendResponse(results: [result], deduplicated: false)
            return (params, response)
        }

        func standalone(_ transport: any Transport) -> NotificationsAPI {
            NotificationsAPI(transport: transport)
        }
        """

    func testTheKeptTypesTypecheck() throws {
        let result = try typecheck(Self.accepted)
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertFalse(result.output.contains("error:"), result.output)
    }
}

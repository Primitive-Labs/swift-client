import XCTest
@testable import JsBaoClient

/// The server's one `failure` object through both runtimes, against a live
/// server — #6272 behavior 26.
///
/// The same pushed function is called through `invoke` and through `start` +
/// `waitFor`, and both answers are read through one generic function over
/// `FunctionOutcome`. The client holds no failure logic: `failure` is what the
/// server sent.
///
/// Skips, rather than fails, on a target that will not provision a test app —
/// the `FunctionsFailedStatusLiveTests` setup.
final class FunctionFailure6272LiveTests: XCTestCase {
    private var ctx: TestContext!
    private var testApp: TestApp!
    private var client: JsBaoClient!
    private var unavailable: String?

    override func setUp() async throws {
        do {
            let context = TestContext()
            try await context.initialize()
            testApp = try await context.createTestApp(name: "swift-function-failure-6272")
            ctx = context
            client = createTestClient(appId: testApp.appId, token: testApp.ownerJWT)
        } catch {
            unavailable = "target \(TestConfig.httpUrl) refused test setup: \(error)"
        }
    }

    override func tearDown() async throws {
        await client?.destroy()
        await ctx?.cleanup()
    }

    private func requireTarget() throws {
        if let unavailable { throw XCTSkip(unavailable) }
    }

    private var counter = 0
    private func key(_ label: String) -> String {
        counter += 1
        return "swift-6272-\(label)-\(Int(Date().timeIntervalSince1970))-\(counter)"
    }

    /// The platform default budget is 5 s, which a cold sandbox load can
    /// exceed; the budget under test is the handler's, not the loader's.
    private let generousTimeout: TimeInterval = 30

    /// What one generic reader sees, for either path.
    private func read(_ outcome: some FunctionOutcome) -> (FunctionFailure?, String) {
        (outcome.failure, outcome.status)
    }

    private func bothPaths(
        _ functionKey: String
    ) async throws -> (invoked: FunctionResult<JSONValue>, settled: FunctionRunStatus) {
        let invoked: FunctionResult<JSONValue> = try await client.functions.invoke(
            functionKey, input: nil as JSONValue?, timeout: generousTimeout
        )
        let docId = try await ctx.createDocument(appId: testApp.appId, jwt: testApp.ownerJWT)
        let started = try await client.functions.start(
            functionKey, input: nil as JSONValue?, contextDocId: docId
        )
        XCTAssertFalse(started.runId.isEmpty)
        let settled = try await client.functions.waitFor(
            runId: started.runId,
            options: FunctionWaitOptions(timeout: 120)
        )
        return (invoked, settled)
    }

    func testAThrownErrorReadsFailedWithItsMessageOnBothPaths() async throws {
        try requireTarget()
        let functionKey = key("threw")
        try await ctx.pushFunction(
            appId: testApp.appId,
            functionKey: functionKey,
            bundle: #"export default async function () { throw new Error("the ledger rejected it"); }"#
        )

        let (invoked, settled) = try await bothPaths(functionKey)
        for (path, (failure, status)) in [("invoke", read(invoked)), ("run", read(settled))] {
            XCTAssertEqual(failure?.kind, "failed", path)
            XCTAssertEqual(failure?.code, "FUNCTION_THREW", path)
            XCTAssertEqual(failure?.message, "the ledger rejected it", path)
            XCTAssertEqual(status, "failed", path)
        }
    }

    func testAHandlerThatReturnsNothingReadsAsAnEmptyCompletionOnBothPaths() async throws {
        try requireTarget()
        let functionKey = key("empty")
        try await ctx.pushFunction(
            appId: testApp.appId,
            functionKey: functionKey,
            bundle: "export default async function () {}"
        )

        let (invoked, settled) = try await bothPaths(functionKey)
        for (path, (failure, status)) in [("invoke", read(invoked)), ("run", read(settled))] {
            XCTAssertNil(failure, path)
            XCTAssertEqual(status, "completed", path)
        }
        XCTAssertNil(invoked.output, "invoke: an empty completion has no output")
        XCTAssertNil(settled.output, "run: an empty completion has no output")
    }
}

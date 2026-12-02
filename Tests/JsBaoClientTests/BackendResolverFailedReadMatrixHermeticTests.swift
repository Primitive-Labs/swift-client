import XCTest
@testable import JsBaoClient

/// The Swift resolver's failed-read rule, cell by cell (#6188 behavior 21;
/// project `client-backend-overrides` phase 4, intent criterion 5).
///
/// Every stored state a copy can be in, against every way its policy read
/// can end. Each cell has its own loopback home server and its own store,
/// builds its state with real resolver runs, then makes the read end one way
/// and checks the answer and the record file. The same states, outcomes and
/// answers as the JS matrix, `tests/client/backend-resolver-failed-read-6188.test.ts`.
final class BackendResolverFailedReadMatrixHermeticTests: XCTestCase {
    private var worlds: [ResolverWorld] = []
    private var stores: [ResolverStore] = []

    override func tearDown() async throws {
        worlds.forEach { $0.releaseHeld(); $0.stop() }
        worlds = []
        stores.forEach { $0.remove() }
        stores = []
    }

    private enum State: String, CaseIterable {
        case noRecord = "no record"
        case storedNoOverride = "stored, no override"
        case sent = "sent"
        case neverSent = "never sent"
        case changedApiUrl = "changed apiUrl"
    }

    private enum Outcome: String, CaseIterable {
        case answered, dropped, refused
        case status500 = "500"
        case status426 = "426"
        case notJSON = "not JSON"
        case bound
    }

    private static let bound: TimeInterval = 1

    private static func policy(apiUrl: String? = nil) -> String {
        let url = apiUrl.map { #","apiUrl":"\#($0)""# } ?? ""
        return #"{"clients":{"ios":{"latest":"9.0","backendOverrides":[{"from":"2.0","appId":"target-b"\#(url)}]}}}"#
    }

    private func build(_ world: ResolverWorld, _ source: ResolvedBackend.Source) -> ResolvedBackend {
        ResolvedBackend(
            appId: world.appId, apiUrl: world.apiUrl, wsUrl: "ws://127.0.0.1:\(world.api.port)",
            overridden: false, source: source
        )
    }

    private func target(_ world: ResolverWorld, _ source: ResolvedBackend.Source) -> ResolvedBackend {
        ResolvedBackend(
            appId: "target-b", apiUrl: world.apiUrl, wsUrl: "ws://127.0.0.1:\(world.api.port)",
            overridden: true, source: source
        )
    }

    /// Build `state` on a new server and store; returns them and the copy's version.
    private func prepare(_ state: State) async throws -> (ResolverWorld, ResolverStore, String) {
        let world = try ResolverWorld()
        worlds.append(world)
        let store = ResolverStore()
        stores.append(store)
        let cell = "preparing [\(state.rawValue)]"
        switch state {
        case .noRecord:
            world.setPolicy(Self.policy())
            return (world, store, "2.0")
        case .storedNoOverride:
            world.setPolicy(Self.policy())
            let first = await matrixResolve(world.options(version: "1.0", storage: store.storage))
            XCTAssertEqual(first.source, .fresh, cell)
            XCTAssertFalse(first.overridden, cell)
            return (world, store, "1.0")
        case .sent:
            world.setPolicy(Self.policy())
            let first = await matrixResolve(world.options(version: "2.0", storage: store.storage))
            XCTAssertEqual(first, target(world, .fresh), cell)
            return (world, store, "2.0")
        case .neverSent:
            // Stored while this copy was below the override, then the copy is updated to 2.0.
            world.setPolicy(Self.policy())
            let first = await matrixResolve(world.options(version: "1.0", storage: store.storage))
            XCTAssertEqual(first, build(world, .fresh), cell)
            return (world, store, "2.0")
        case .changedApiUrl:
            // Sent to the target at one URL, then a later run stores the override at another.
            world.setPolicy(Self.policy(apiUrl: "https://one.example.com/"))
            let first = await matrixResolve(world.options(version: "2.0", storage: store.storage))
            XCTAssertEqual(first.apiUrl, "https://one.example.com", cell)
            world.setPolicy(Self.policy(apiUrl: "https://two.example.com/"))
            let later = await matrixResolve(world.options(version: "1.0", storage: store.storage))
            XCTAssertEqual(later.source, .stored, cell)
            try await eventually(description: "\(cell): the background refresh stores the change") {
                store.record(world.appId)?["clients"].map { "\($0)".contains("two.example.com") } == true
            }
            return (world, store, "2.0")
        }
    }

    /// Run the copy with its read ending as `outcome`; returns the answer and
    /// how long the call took. The outcome stays in place until the call's
    /// read, a background refresh included, has ended.
    private func run(
        _ outcome: Outcome, _ world: ResolverWorld, _ store: ResolverStore, _ version: String
    ) async throws -> (ResolvedBackend, TimeInterval) {
        let options = world.options(version: version, storage: store.storage)
        let reads = world.policyReads.count
        func timed(_ timeout: TimeInterval = 5) async -> (ResolvedBackend, TimeInterval) {
            let started = Date()
            let answer = await matrixResolve(options, timeout: timeout)
            return (answer, Date().timeIntervalSince(started))
        }
        switch outcome {
        case .answered:
            return await timed()
        case .refused:
            world.stop()
            let result = await timed()
            try await delay(0.3)
            return result
        case .dropped:
            world.hold.value = 1
            let started = Date()
            let call = Task { await matrixResolve(options) }
            try await eventually(description: "the read arrives") { world.heldCount == 1 }
            world.stop()
            let answer = await call.value
            let took = Date().timeIntervalSince(started)
            try await delay(0.3)
            return (answer, took)
        case .bound:
            world.hold.value = 1
            let result = await timed(Self.bound)
            try await eventually(description: "the read arrives") { world.heldCount == 1 }
            // Hold the read past the bound, so a background refresh times out too.
            try await delay(Self.bound + 0.3)
            world.releaseHeld()
            return result
        case .status500, .status426, .notJSON:
            world.policy.value = switch outcome {
            case .status500: .status(500, "boom")
            case .status426: LoopbackAPIServer.Response(
                status: 426, body: #"{"error":"Update required","code":"CLIENT_UPDATE_REQUIRED"}"#
            )
            default: LoopbackAPIServer.Response(status: 200, body: "not json")
            }
            let result = await timed()
            try await eventually(description: "the read arrives") { world.policyReads.count > reads }
            try await delay(0.3)
            return result
        }
    }

    /// What criterion 5 says each cell answers.
    private func expected(_ state: State, _ outcome: Outcome, _ world: ResolverWorld) -> ResolvedBackend {
        let failed = outcome != .answered
        switch state {
        case .noRecord, .neverSent:
            return failed ? build(world, .build) : target(world, .fresh)
        case .storedNoOverride:
            return build(world, .stored)
        case .sent:
            return target(world, failed ? .stored : .fresh)
        case .changedApiUrl:
            return failed
                ? build(world, .build)
                : ResolvedBackend(
                    appId: "target-b", apiUrl: "https://two.example.com", wsUrl: "wss://two.example.com",
                    overridden: true, source: .fresh
                )
        }
    }

    private func check(_ state: State) async throws {
        for outcome in Outcome.allCases {
            let cell = "cell [\(state.rawValue)] x [\(outcome.rawValue)]"
            let (world, store, version) = try await prepare(state)
            let before = store.recordBytes
            let (answer, took) = try await run(outcome, world, store, version)
            XCTAssertEqual(answer, expected(state, outcome, world), cell)
            if state == .storedNoOverride {
                XCTAssertLessThan(took, 0.5, "\(cell): answered without waiting for the read")
            } else if outcome == .bound {
                XCTAssertGreaterThanOrEqual(took, Self.bound - 0.1, "\(cell): answered at the bound")
                XCTAssertLessThan(took, Self.bound + 2, "\(cell): answered at the bound")
            }
            if outcome != .answered {
                // A failed read stores nothing: no record file on a first run, the record unchanged otherwise.
                XCTAssertEqual(store.recordBytes, before, "\(cell): the record after a failed read")
            }
            world.releaseHeld()
            world.stop()
        }
    }

    func testNoRecordAgainstEveryReadOutcome() async throws { try await check(.noRecord) }
    func testStoredWithNoOverrideAgainstEveryReadOutcome() async throws { try await check(.storedNoOverride) }
    func testSentToTheTargetAgainstEveryReadOutcome() async throws { try await check(.sent) }
    func testStoredAtALowerVersionAndNeverSentAgainstEveryReadOutcome() async throws { try await check(.neverSent) }
    func testChangedApiUrlAgainstEveryReadOutcome() async throws { try await check(.changedApiUrl) }
}

/// One resolver call with no bundle version.
private func matrixResolve(_ options: JsBaoClientOptions, timeout: TimeInterval = 5) async -> ResolvedBackend {
    await BackendResolver.resolve(options: options, timeout: timeout, bundleVersion: { nil })
}

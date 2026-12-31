import XCTest
@testable import JsBaoClient

/// Runs of the vector-model loop that overlap (#7898): a db3 going live, its
/// index list and its store's wants each run it, in tasks of their own.
///
/// - Of the runs that want a job for one index at the same moment, one starts
///   it: one fetch, one training, one upload of kept bytes. Each round uses a
///   db3 of its own and lets `runs` runs through a barrier as they read its
///   wants, so all of them decide at the same moment whether to start a job.
///   Until every run of the round has ended, the server answers none of its
///   requests and no training reads its sample, so no job ends in time for a
///   later run to start another.
/// - A run whose db3 was unbound, or whose user changed, before it could start
///   its jobs starts none, and holds up no later job. The timer such a run
///   cancels on its way is where the test ends its binding.
///
/// The client's own transport sends the requests to a loopback server; the
/// trainings are vec1's.
final class Db3VectorModelRunsHermeticTests: XCTestCase {

    private static let runs = 4
    private static let rounds = 500
    private static let name = "idx_vec_note_embedding"
    private static let other = "idx_vec_note_title"

    /// Lets everyone through once `count` have arrived. Those who wait are
    /// suspended, so they hold none of the threads the others need to arrive;
    /// a wait past the deadline lets everyone go and marks the barrier broken.
    private final class Barrier: Sendable {
        private struct State {
            var arrived = 0
            var broken = false
            var waiting: [CheckedContinuation<Bool, Never>] = []
        }
        private let state = LockedBox(State())
        private let count: Int
        init(_ count: Int) { self.count = count }

        /// Whether the deadline passed before all of them came.
        var broken: Bool { state.value.broken }

        /// Whether the caller is one of the `count` the barrier is for, and all of them came.
        func pass() async -> Bool {
            let deadline = Task { [self] in
                try await Task.sleep(nanoseconds: 10_000_000_000)
                leave(broken: true)
            }
            defer { deadline.cancel() }
            return await withCheckedContinuation { (caller: CheckedContinuation<Bool, Never>) in
                let (refused, full) = state.withValue { state -> (Bool, Bool) in
                    state.arrived += 1
                    if state.broken || state.arrived > count { return (true, false) }
                    state.waiting.append(caller)
                    return (false, state.arrived == count)
                }
                if refused { caller.resume(returning: false) }
                if full { leave(broken: false) }
            }
        }

        private func leave(broken: Bool) {
            let waiting = state.withValue { state -> [CheckedContinuation<Bool, Never>] in
                defer { state.waiting = [] }
                // Everyone left already: a deadline that comes after that breaks nothing.
                if broken && !state.waiting.isEmpty { state.broken = true }
                return state.waiting
            }
            for caller in waiting { caller.resume(returning: !broken) }
        }
    }

    private struct BrokenBarrier: Error, LocalizedError {
        var documentId: String
        var errorDescription: String? { "\(documentId): the runs did not all read the wants at once" }
    }

    /// A request about an index's model, as the server got it. A claim is a `PUT` with no body.
    private struct ModelRequest: Equatable, CustomStringConvertible {
        var method: String
        var index: String
        var body: Data?
        var description: String { "\(method) \(index)\(body.map { " (\($0.count) bytes, hash \($0.hashValue))" } ?? "")" }
    }

    /// A timer that never fires; cancelling it calls `onCancel`.
    private final class HeldTimer: RecordLogIndexTimer {
        private let onCancel: @Sendable () -> Void
        init(_ onCancel: @escaping @Sendable () -> Void) { self.onCancel = onCancel }
        func cancel() { onCancel() }
    }

    /// The loop over the client's transport and a loopback server.
    private final class World: @unchecked Sendable {
        typealias Respond = @Sendable (LoopbackAPIServer.Response) -> Void

        let server: LoopbackAPIServer
        let models: Db3VectorModels
        let trainer = RecordLogVec1Trainer()
        /// What a db3's store wants, by db3.
        let wants = LockedBox<@Sendable (String) async -> [RecordLogVectorWant]>({ _ in [] })
        /// The db3s whose requests the client refuses itself, as it does offline.
        let offline = LockedBox(Set<String>())
        /// Whether a db3 goes offline as its training begins.
        let offlineOnTraining = LockedBox(false)
        /// What a cancelled retry or wait calls.
        let onCancel = LockedBox<@Sendable () -> Void>({})
        /// What a claim is refused with, or `nil` when it is granted.
        let claimRefusal = LockedBox<Int?>(nil)
        /// The db3s whose training read its sample, once for each training.
        let sampled = LockedBox<[String]>([])
        /// Every request the client let out, as `METHOD path`, before it reaches the server.
        let sent = LockedBox<[String]>([])
        /// The answers and samples held back, or `nil` while they are given at once.
        private let held = LockedBox<[@Sendable () -> Void]?>(nil)

        init(localOnly: Bool = false) throws {
            let (held, claimRefusal, offline, wants) = (held, claimRefusal, offline, wants)
            let (offlineOnTraining, onCancel, sent, sampled) = (offlineOnTraining, onCancel, sent, sampled)
            let give: @Sendable (@escaping @Sendable () -> Void) -> Void = { answer in
                let kept = held.withValue { held -> Bool in
                    guard held != nil else { return false }
                    held?.append(answer)
                    return true
                }
                if !kept { answer() }
            }
            server = try LoopbackAPIServer(deferredResponder: { request, respond in
                let answer: LoopbackAPIServer.Response
                if request.method == "GET" {
                    // The model is gone: nothing is tried again on a timer.
                    answer = .status(404, "no model")
                } else if request.body == nil {
                    answer = claimRefusal.value.map { .status($0, "refused") }
                        ?? .json(#"{"claim":{"token":"t1","revision":1,"expiresAt":0}}"#)
                } else {
                    answer = .json("{}")
                }
                give { respond(answer) }
            })
            let transport = NetworkGatedTransport(base: HttpClient(config: HttpClientConfig(
                apiUrl: try server.start(), appId: "app", getToken: { nil }, getConnectionId: { nil }, getGlobalAdminAppId: { "global-admin" },
                logger: Logger(level: .none), refreshAccessToken: { .invalid }
            )))
            transport.setOfflineCheck { _, path in
                offline.value.contains { path.hasPrefix("/db3/\($0)/") } ? JsBaoError(code: .offline, message: "offline") : nil
            }
            transport.observeSentForTest { method, path, _ in sent.withValue { $0.append("\(method.rawValue) \(path)") } }
            models = Db3VectorModels(deps: Db3VectorModelsDeps(
                wants: { documentId in await wants.value(documentId) },
                sample: { documentId, _ in
                    sampled.withValue { $0.append(documentId) }
                    await withCheckedContinuation { read in give { read.resume() } }
                    if offlineOnTraining.value { offline.withValue { _ = $0.insert(documentId) } }
                    return Db3VectorModelRunsHermeticTests.sample
                },
                releaseTraining: { _, _ in },
                install: { _, _, _, _, _, _ in nil },
                trainer: trainer,
                http: { Db3IndexModelHttp(transport: transport) },
                localOnly: { _ in localOnly },
                live: { _ in true },
                online: { true },
                refreshList: { _ in },
                setTimer: { _, _ in HeldTimer { onCancel.value() } },
                logger: nil
            ))
        }

        /// Hold every answer and sample from now on.
        func hold() { held.value = [] }

        /// Give the answers and samples held, and give them at once from now on.
        func release() {
            let answers = held.withValue { held -> [@Sendable () -> Void] in
                defer { held = nil }
                return held ?? []
            }
            for answer in answers { answer() }
        }

        /// The requests about `documentId`'s models, in the order they came.
        func requests(_ documentId: String) -> [ModelRequest] {
            server.requests.filter { $0.apiPath.hasPrefix("/db3/\(documentId)/indexes/") }
                .map { ModelRequest(method: $0.method, index: $0.apiPath.components(separatedBy: "/")[4], body: $0.body) }
        }

        func stop() {
            models.destroy()
            release()
            server.stop()
        }
    }

    private static let sample: RecordLogVectorSample = {
        let vectors = Db3VectorTestSupport.clusteredVectors(64, 8, clusters: 4, seed: 7898)
        return RecordLogVectorSample(
            name: name, generation: 1, revision: 0, dims: 8, distance: "cos", rows: 64,
            params: RecordLogVectorTrainingParams(nbucket: 4, codesize: 0, quantizer: "none"),
            vectors: vectors.reduce(into: Data()) { $0.append(Db3VectorTestSupport.bytes($1)) }, count: 64
        )
    }()

    private func world(localOnly: Bool = false) throws -> World {
        let world = try World(localOnly: localOnly)
        addTeardownBlock { world.stop() }
        return world
    }

    private static func want(_ kind: RecordLogVectorWant.Kind, _ name: String = name) -> RecordLogVectorWant {
        RecordLogVectorWant(name: name, want: kind, generation: 1, revision: kind == .fetch ? 1 : 0)
    }

    /// Run the loop for `documentId` in `runs` tasks at once, each reading
    /// `read` as its wants at the same moment. A run a job makes as it ends reads none.
    private func runAtTheSameMoment(_ world: World, _ documentId: String, _ read: [RecordLogVectorWant]) async throws {
        let barrier = Barrier(Self.runs)
        world.wants.value = { asked in
            guard asked == documentId else { return [] }
            return await barrier.pass() ? read : []
        }
        world.hold()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<Self.runs { group.addTask { await world.models.run(documentId) } }
        }
        world.release()
        // One round that was not at the same moment ends the test, not one deadline a round.
        if barrier.broken { throw BrokenBarrier(documentId: documentId) }
    }

    /// The rounds whose db3 was sent anything but what `expected` has for it, once every round's requests had time to arrive.
    private func roundsSentOtherThan(_ expected: [String: [ModelRequest]], _ world: World, _ documentIds: [String]) async throws -> [String] {
        try await eventually(timeout: 30, description: "every round's requests") {
            let arrived = world.server.requests.reduce(into: [:]) { $0[$1.apiPath.components(separatedBy: "/")[2], default: 0] += 1 }
            return documentIds.allSatisfy { arrived[$0, default: 0] >= expected[$0, default: []].count }
        }
        try await eventually(timeout: 30, description: "every job to end") { !documentIds.contains { world.models.busy($0, Self.name) } }
        try await Task.sleep(nanoseconds: 300_000_000)
        return documentIds.enumerated().compactMap { round, id in
            let sent = world.requests(id)
            return sent == expected[id] ? nil : "round \(round): \(sent)"
        }
    }

    // MARK: - One job of the runs at the same moment

    func testRunsAtTheSameMomentFetchAModelOnce() async throws {
        let world = try world()
        let ids = (0..<Self.rounds).map { "fetch-\($0)" }
        for id in ids { try await runAtTheSameMoment(world, id, [Self.want(.fetch)]) }
        let wrong = try await roundsSentOtherThan(
            Dictionary(uniqueKeysWithValues: ids.map { ($0, [ModelRequest(method: "GET", index: Self.name)]) }), world, ids
        )
        XCTAssertEqual(wrong.count, 0, "\(Self.runs) runs at the same moment send one fetch; of \(ids.count) rounds: \(wrong.prefix(5))")
    }

    func testRunsAtTheSameMomentTrainAModelOnce() async throws {
        let world = try world(localOnly: true)
        let ids = (0..<Self.rounds).map { "train-\($0)" }
        for id in ids { try await runAtTheSameMoment(world, id, [Self.want(.train)]) }
        try await eventually(timeout: 60, description: "every training to end") {
            world.trainer.runs >= ids.count && world.trainer.running == 0 && world.trainer.queued == 0
                && !ids.contains { world.models.busy($0, Self.name) }
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        let trainings = world.sampled.value.reduce(into: [:]) { $0[$1, default: 0] += 1 }
        let wrong = ids.compactMap { trainings[$0] == 1 ? nil : "\($0): \(trainings[$0, default: 0])" }
        XCTAssertEqual(wrong.count, 0, "\(Self.runs) runs at the same moment train once; of \(ids.count) rounds: \(wrong.prefix(5))")
        XCTAssertEqual(world.trainer.runs, ids.count, "every training that read its sample ran, and no other")
    }

    func testRunsAtTheSameMomentUploadKeptBytesOnce() async throws {
        let world = try world()
        world.offlineOnTraining.value = true
        let ids = (0..<Self.rounds).map { "kept-\($0)" }
        var expected: [String: [ModelRequest]] = [:]
        for id in ids {
            // A training whose upload did not reach the server: its bytes are kept.
            world.wants.value = { asked in asked == id ? [Self.want(.train)] : [] }
            await world.models.run(id)
            try await eventually(timeout: 10, interval: 0.001, description: "\(id)'s trained bytes kept") {
                world.models.retainedBytes(id, Self.name) != nil && !world.models.busy(id, Self.name)
            }
            let kept = try XCTUnwrap(world.models.retainedBytes(id, Self.name))
            // Its claim, then its one upload, of the bytes kept.
            expected[id] = [ModelRequest(method: "PUT", index: Self.name), ModelRequest(method: "PUT", index: Self.name, body: kept)]
            world.offline.withValue { _ = $0.remove(id) }
            try await runAtTheSameMoment(world, id, [])
        }
        let wrong = try await roundsSentOtherThan(expected, world, ids)
        XCTAssertEqual(wrong.count, 0, "\(Self.runs) runs at the same moment send one upload; of \(ids.count) rounds: \(wrong.prefix(5))")
    }

    // MARK: - A run whose binding ended

    func testARunWhoseDb3WasUnboundStartsNothingAndHoldsUpNoLaterJob() async throws {
        try await runEndedBeforeItsJobsStart { models, id in models.forget(id) }
    }

    func testARunWhoseUserChangedStartsNothingAndHoldsUpNoLaterJob() async throws {
        try await runEndedBeforeItsJobsStart { models, _ in models.forgetAll() }
    }

    private func runEndedBeforeItsJobsStart(_ end: @escaping @Sendable (Db3VectorModels, String) -> Void) async throws {
        let world = try world()
        let id = "ended"
        // A claim the server fails arms a retry of the training.
        world.claimRefusal.value = 500
        world.wants.value = { _ in [Self.want(.train)] }
        await world.models.run(id)
        try await eventually(timeout: 10, description: "the failed claim's job to end") {
            world.requests(id).count == 1 && !world.models.busy(id, Self.name)
        }

        // The room lists models now: the run cancels that retry, and its binding ends as it does.
        let models = world.models
        let ended = LockedBox(0)
        world.onCancel.value = {
            ended.add(1)
            end(models, id)
        }
        world.wants.value = { _ in [Self.want(.fetch), Self.want(.fetch, Self.other)] }
        world.hold()
        await models.run(id)
        XCTAssertEqual(ended.value, 1, "the binding ended during the run")
        XCTAssertFalse(models.busy(id, Self.name), "the ended run holds no job of the index it was starting")
        XCTAssertFalse(models.busy(id, Self.other), "nor of the index after it")
        try await Task.sleep(nanoseconds: 300_000_000)
        let path = { (name: String) in "/db3/\(id)/indexes/\(name)/model" }
        XCTAssertEqual(world.sent.value, ["PUT \(path(Self.name))"], "the ended run sent nothing")

        // The next binding's run starts both.
        await models.run(id)
        XCTAssertTrue(models.busy(id, Self.name))
        XCTAssertTrue(models.busy(id, Self.other))
        try await eventually(timeout: 10, description: "the next binding's fetches") { world.requests(id).count >= 3 }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(world.sent.value.sorted(), ["GET \(path(Self.name))", "GET \(path(Self.other))", "PUT \(path(Self.name))"])
    }
}

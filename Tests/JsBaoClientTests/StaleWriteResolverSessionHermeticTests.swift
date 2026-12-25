import XCTest
@testable import JsBaoClient

/// #6918 phase 3 — the resolver and the answers to saves refused as stale,
/// at the session, driven by scripted room frames over a real store (js-bao's
/// `record-log-stale-resolver-6917` and `record-log-stale-budget-6917`, ported).
///
/// - Behavior 34: with a resolver registered, a conflicting save is handed to
///   it grouped by save; until it returns the rows show the client's values
///   and the save's call stays suspended.
/// - Behavior 36: `mine` re-sends the save with no generated guard, the app's
///   own condition dropped on the record in conflict and kept on the others.
/// - Behavior 37: `mine` on a record others deleted recreates it holding
///   `mine`, an increment counted once.
/// - Behavior 38: `theirs` drops the save, the rows read `current`, the call
///   throws `StaleWriteDiscarded`.
/// - Behavior 39: `merged` replaces the save with one save of the listed
///   records, guarded against the `current` the resolver was given.
/// - Behavior 40: a merged answer whose record changed again calls the
///   resolver a second time with the new `current`.
/// - Behavior 41: a merged answer needing operators the room lacks is listed
///   `unsupported`, and the resolver is not called again.
/// - Behavior 42: the saves waiting behind an answered one are judged again
///   against rebased expected rows.
/// - Behavior 43: a resolver that throws, or omits a save, sends it to the
///   list; answers to saves it was not asked about are ignored.
/// - Behavior 44 (session half): `resolveStaleWriteConflicts` applies an
///   answer to a listed save; an unknown `saveId` throws naming it and stores
///   nothing; answers given while the db3 is not live apply at the next open.
/// - Behavior 45: a new save on a record a save with the resolver touches
///   joins the queue behind it, its call suspended, and is judged after the answer.
/// - E7: a re-send the epoch budget refuses waits, shown, its call
///   suspended, and leaves after the next `record.epoch`.
/// - E19: a socket loss while the resolver runs: its answers are stored and
///   applied at the next open.
final class StaleWriteResolverSessionHermeticTests: XCTestCase {
    typealias H = RecordLogReceiptHarness
    typealias Connection = StaleWriteResendSessionHermeticTests.Connection

    /// A resolver whose answer the test gives, and the events it was called with.
    final class HeldResolver: @unchecked Sendable {
        private let lock = NSLock()
        private var _events: [StaleWriteConflictEvent] = []
        private var waiting: [CheckedContinuation<[StaleWriteResolution], Error>] = []
        var events: [StaleWriteConflictEvent] { lock.withLock { _events } }

        var resolver: StaleWriteResolver {
            { [self] event in
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[StaleWriteResolution], Error>) in
                    lock.withLock {
                        _events.append(event)
                        waiting.append(continuation)
                    }
                }
            }
        }

        func answer(_ resolutions: [StaleWriteResolution]) {
            let next = lock.withLock { waiting.isEmpty ? nil : waiting.removeFirst() }
            next?.resume(returning: resolutions)
        }
    }

    /// A db3's binding, its kept history, its session, and what it reported.
    final class Rig: @unchecked Sendable {
        let provider: SQLiteStorageProvider
        let binding: RecordLogDocumentBinding
        let connection = Connection()
        let state = RecordLogClientState()
        let synced = LockedBox(0)
        let refusals = LockedBox<[DocumentWriteRefusedEvent]>([])
        let resolver = LockedBox<StaleWriteResolver?>(nil)
        /// Each save's call, by its entry's number: `nil` while it waits.
        let outcomes = LockedBox<[Int: Result<Void, Error>]>([:])
        private(set) var session: RecordLogSession!
        var writer: String { binding.writer }

        init(provider: SQLiteStorageProvider) throws {
            self.provider = provider
            binding = try RecordLogDocumentBinding(host: provider, documentId: H.documentId, clientId: "client-a", logger: Logger(level: .none))
            try binding.registerModel(H.schema)
            let refusals = self.refusals
            binding.setRefusalReporter { event in refusals.withValue { $0.append(event) } }
        }

        func newSession() async {
            let connection = self.connection
            let synced = self.synced
            let resolver = self.resolver
            session = RecordLogSession(
                documentId: H.documentId, binding: binding,
                host: RecordLogSessionHost(
                    connection: { connection }, declarations: { [:] },
                    synced: { _ in synced.withValue { $0 += 1 } }, syncFailed: { _, _ in },
                    staleWriteResolver: { resolver.value }
                ),
                timings: H.timings, logger: Logger(level: .none), history: state.history(H.documentId)
            )
            await session.attach()
        }

        func feed(_ frame: [String: JSONValue]) async {
            var frame = frame
            frame["documentId"] = .string(H.documentId)
            await session.receive(frame)
        }

        /// One save, and its call waiting on the room's acknowledgement.
        @discardableResult
        func save(_ mutations: RecordLogMutation...) throws -> Int {
            let seq = try binding.commit([RecordLogWrite(mutations: mutations)])[0].seq
            try binding.store.flush()
            let outcomes = self.outcomes
            let binding = self.binding
            Task {
                do {
                    try await binding.whenAcknowledged(seq)
                    outcomes.withValue { $0[seq] = .success(()) }
                } catch {
                    outcomes.withValue { $0[seq] = .failure(error) }
                }
            }
            return seq
        }

        func saveId(_ seq: Int) -> String { "\(writer):\(seq)" }

        func read(_ id: String) throws -> RecordLogRow? { try binding.store.read(model: "Note", id: id) }
    }

    private var directories: [String] = []

    override func tearDown() {
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        super.tearDown()
    }

    private func rig() async throws -> Rig {
        let directory = NSTemporaryDirectory() + "/stale-resolver-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let provider = SQLiteStorageProvider(path: directory + "/store.sqlite")
        try await provider.initialize(namespace: "test")
        let rig = try Rig(provider: provider)
        await rig.newSession()
        return rig
    }

    private func until(
        _ what: String, timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line,
        _ condition: () async throws -> Bool
    ) async rethrows {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("timed out waiting for: \(what)", file: file, line: line)
    }

    private static func opened(
        _ rows: [JSONValue], gone: [JSONValue] = [], lsn: Int, lastSeq: Int = 0, wire: Int = 8, epochs: JSONValue? = nil
    ) -> [String: JSONValue] {
        var frame = H.opened(lsn: lsn, catchUp: .object([
            "mode": "inline", "rows": .array(rows), "gone": .array(gone), "lsn": .number(Double(lsn)), "upTo": .number(Double(lsn)),
        ]))
        frame["lastSeq"] = .number(Double(lastSeq))
        frame["wireVersion"] = .number(Double(wire))
        if let epochs { frame["epochs"] = epochs }
        return frame
    }

    private static func refusal(_ seq: Int) -> [String: JSONValue] {
        [
            "type": "record.refused", "seq": .number(Double(seq)), "code": "DOCUMENT_OFFLINE_WINDOW_EXPIRED", "scope": "writer",
            "from": .number(Double(seq)), "records": [],
        ]
    }

    private static func patch(_ id: String, _ fields: [String: JSONValue], condition: JSONValue? = nil) -> RecordLogMutation {
        RecordLogMutation(model: "Note", id: id, kind: .patch, fields: fields, condition: condition)
    }

    /// Open on the rig's socket with `rows` confirmed, and go offline: what is saved next waits for the next socket.
    private func openThenLose(_ r: Rig, _ rows: [JSONValue], lsn: Int, epochs: JSONValue? = nil) async {
        await r.session.start()
        await r.feed(Self.opened(rows, lsn: lsn, epochs: epochs))
        await until("open") { r.synced.value == 1 }
        await lose(r)
    }

    private func lose(_ r: Rig) async {
        await r.session.disconnected()
        r.state.forgetOpenSendTimes()
    }

    /// The next socket: the open, its catch-up, and the first frame of the offline saves sent.
    private func reconnect(
        _ r: Rig, _ rows: [JSONValue], gone: [JSONValue] = [], lsn: Int, sent: Int, wire: Int = 8, epochs: JSONValue? = nil
    ) async {
        let synced = r.synced.value
        await r.session.start()
        await r.feed(Self.opened(rows, gone: gone, lsn: lsn, wire: wire, epochs: epochs))
        await until("open again") { r.synced.value == synced + 1 }
        await until("the offline saves sent") { r.connection.sentSeqs().filter { $0 <= sent }.count >= sent }
    }

    private func waitsStill(_ r: Rig, _ seq: Int) async throws -> Bool {
        try await Task.sleep(nanoseconds: 150_000_000)
        return r.outcomes.value[seq] == nil
    }

    private func thrown(_ r: Rig, _ seq: Int) async -> Error? {
        await until("the call of \(seq) to end") { r.outcomes.value[seq] != nil }
        guard case .failure(let error)? = r.outcomes.value[seq] else { return nil }
        return error
    }

    private func returned(_ r: Rig, _ seq: Int, file: StaticString = #filePath, line: UInt = #line) async {
        await until("the call of \(seq) to return", file: file, line: line) { r.outcomes.value[seq] != nil }
        if case .failure(let error)? = r.outcomes.value[seq] { XCTFail("the call of \(seq) threw \(error)", file: file, line: line) }
    }

    /// The room applies this writer's entry `seq` as log number `l`.
    private func ack(_ r: Rig, _ l: Int, _ id: String, _ fields: [String: JSONValue], seq: Int) async {
        await r.feed(H.results([H.result(l, id, fields, w: r.writer, seq: seq)]))
    }

    // MARK: - Behavior 34

    func testAConflictGoesToTheResolverGroupedBySaveWhileItsRowsShowTheClientsValuesAndItsCallWaits() async throws {
        let r = try await rig()
        let held = HeldResolver()
        r.resolver.withValue { $0 = held.resolver }
        await openThenLose(r, [H.row("r1", ["title": "a0"]), H.row("r2", ["title": "b0"])], lsn: 2)
        let first = try r.save(Self.patch("r1", ["title": "mine"]))
        let second = try r.save(Self.patch("r2", ["title": "mine2"]))
        await reconnect(r, [H.row("r1", ["title": "theirs"]), H.row("r2", ["title": "theirs2"])], lsn: 3, sent: 2)

        await r.feed(Self.refusal(first))

        await until("the resolver is asked") { held.events.count == 1 }
        let event = try XCTUnwrap(held.events.first)
        XCTAssertEqual(event.documentId, H.documentId)
        XCTAssertEqual(event.conflicts.map(\.saveId), [r.saveId(first), r.saveId(second)], "one call, grouped by save")
        let record = try XCTUnwrap(event.conflicts.first?.records.first)
        XCTAssertEqual(record.reason, .changed)
        XCTAssertEqual(record.fields, ["title"])
        XCTAssertEqual(record.base?["title"], "a0")
        XCTAssertEqual(record.mine?["title"], "mine")
        XCTAssertEqual(record.current?["title"], "theirs")
        XCTAssertEqual(try r.read("r1")?["title"], "mine", "the rows show the client's values")
        XCTAssertEqual(try r.read("r2")?["title"], "mine2")
        let waits = try await waitsStill(r, first)
        XCTAssertTrue(waits, "the save's call stays suspended")
        XCTAssertNil(r.outcomes.value[second])
        XCTAssertEqual(r.refusals.value.count, 0, "no db3:write-refused")
        XCTAssertEqual(try r.binding.store.staleConflicts(), [], "not in the list while the resolver has it")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(held.events.count, 1, "called once for the pass")
    }

    // MARK: - Behavior 36

    func testMineReSendsTheSaveUnguardedDroppingTheAppsConditionOnlyOnTheRecordInConflict() async throws {
        let r = try await rig()
        let held = HeldResolver()
        r.resolver.withValue { $0 = held.resolver }
        await openThenLose(r, [H.row("r1", ["title": "a0", "t": 1]), H.row("r2", ["title": "b0", "t": 1])], lsn: 2)
        let seq = try r.save(
            Self.patch("r1", ["title": "mine"], condition: ["t": 1]), Self.patch("r2", ["title": "mine2"], condition: ["t": 1])
        )
        await reconnect(r, [H.row("r1", ["title": "theirs", "t": 1])], lsn: 3, sent: 1)
        await r.feed(Self.refusal(seq))
        await until("the resolver is asked") { held.events.count == 1 }

        held.answer([.mine(r.saveId(seq))])

        await until("the re-send") { r.connection.sent(2) != nil }
        let resend = try XCTUnwrap(r.connection.sent(2))
        XCTAssertEqual(resend["m"]?["id"], "r1")
        XCTAssertEqual(resend["m"]?["fields"], ["title": "mine"])
        XCTAssertNil(resend["m"]?["condition"], "no generated guard, and the app's own dropped on the record in conflict")
        XCTAssertEqual(resend["also"]?.arrayValue?.first?["id"], "r2")
        XCTAssertEqual(resend["also"]?.arrayValue?.first?["condition"], ["t": 1], "the app's own condition stays on the other record")
        XCTAssertEqual(try r.read("r1")?["title"], "mine")
        await ack(r, 4, "r1", ["title": "mine", "t": 1], seq: 2)
        await returned(r, seq)
        XCTAssertEqual(try r.binding.store.staleConflicts(), [])
    }

    // MARK: - Behavior 37

    func testMineOnARecordOthersDeletedRecreatesItHoldingMineWithTheIncrementCountedOnce() async throws {
        let r = try await rig()
        let held = HeldResolver()
        r.resolver.withValue { $0 = held.resolver }
        await openThenLose(r, [H.row("r1", ["title": "a0", "t": 1])], lsn: 1)
        let seq = try r.save(RecordLogMutation(model: "Note", id: "r1", kind: .increment, fields: ["t": 2]))
        await reconnect(r, [], gone: [H.gone("r1")], lsn: 2, sent: 1)
        await r.feed(Self.refusal(seq))
        await until("the resolver is asked") { held.events.count == 1 }
        XCTAssertEqual(held.events.first?.conflicts.first?.records.first?.reason, .deleted)
        XCTAssertEqual(try r.read("r1")?["t"], 3, "the deleted record shows the client's row while the resolver runs")

        held.answer([.mine(r.saveId(seq))])

        await until("the re-send") { r.connection.sent(2) != nil }
        let resend = try XCTUnwrap(r.connection.sent(2))
        XCTAssertEqual(resend["m"]?["kind"], "create")
        XCTAssertEqual(resend["m"]?["fields"], ["title": "a0", "t": 3], "the record as the save left it, the increment once")
        await ack(r, 3, "r1", ["title": "a0", "t": 3], seq: 2)
        await returned(r, seq)
        XCTAssertEqual(try r.read("r1")?["t"], 3)
    }

    // MARK: - Behavior 38

    func testTheirsDropsTheSaveTheRowsReadCurrentAndTheCallThrowsStaleWriteDiscarded() async throws {
        let r = try await rig()
        let held = HeldResolver()
        r.resolver.withValue { $0 = held.resolver }
        await openThenLose(r, [H.row("r1", ["title": "a0"])], lsn: 1)
        let seq = try r.save(Self.patch("r1", ["title": "mine"]))
        await reconnect(r, [H.row("r1", ["title": "theirs"])], lsn: 2, sent: 1)
        await r.feed(Self.refusal(seq))
        await until("the resolver is asked") { held.events.count == 1 }

        held.answer([.theirs(r.saveId(seq))])

        let error = await thrown(r, seq)
        XCTAssertEqual(error as? StaleWriteDiscarded, StaleWriteDiscarded(documentId: H.documentId, saveId: r.saveId(seq)))
        XCTAssertEqual(try r.read("r1")?["title"], "theirs")
        XCTAssertNil(r.connection.sent(2), "nothing is sent")
        XCTAssertEqual(try r.binding.store.staleConflicts(), [])
        XCTAssertEqual(r.refusals.value.count, 0)
    }

    // MARK: - Behaviors 39 and 40

    func testMergedReplacesTheSaveWithOneGuardedAgainstTheCurrentItWasGivenAndOmittedRecordsStayUntouched() async throws {
        let r = try await rig()
        let held = HeldResolver()
        r.resolver.withValue { $0 = held.resolver }
        await openThenLose(r, [H.row("r1", ["title": "a0"]), H.row("r2", ["title": "b0"])], lsn: 2)
        let seq = try r.save(Self.patch("r1", ["title": "mine"]), Self.patch("r2", ["title": "mine2"]))
        await reconnect(r, [H.row("r1", ["title": "theirs"])], lsn: 3, sent: 1)
        await r.feed(Self.refusal(seq))
        await until("the resolver is asked") { held.events.count == 1 }

        held.answer([.merged(r.saveId(seq), [.values(model: "Note", id: "r1", values: ["title": "merged"])])])

        await until("the merged save") { r.connection.sent(2) != nil }
        let merged = try XCTUnwrap(r.connection.sent(2))
        XCTAssertEqual(merged["m"]?["id"], "r1")
        XCTAssertEqual(merged["m"]?["kind"], "patch")
        XCTAssertEqual(merged["m"]?["fields"], ["title": "merged"])
        XCTAssertEqual(merged["m"]?["condition"], ["title": "theirs"], "guarded against the current it was given")
        XCTAssertNil(merged["also"], "the record it omits is not written")
        XCTAssertEqual(try r.read("r2")?["title"], "b0")
        await ack(r, 4, "r1", ["title": "merged"], seq: 2)
        await returned(r, seq)
        XCTAssertEqual(held.events.count, 1)
    }

    func testAMergedAnswerWhoseRecordChangedAgainCallsTheResolverASecondTimeWithTheNewCurrent() async throws {
        let r = try await rig()
        let held = HeldResolver()
        r.resolver.withValue { $0 = held.resolver }
        await openThenLose(r, [H.row("r1", ["title": "a0"])], lsn: 1)
        let seq = try r.save(Self.patch("r1", ["title": "mine"]))
        await reconnect(r, [H.row("r1", ["title": "theirs"])], lsn: 2, sent: 1)
        await r.feed(Self.refusal(seq))
        await until("the resolver is asked") { held.events.count == 1 }
        // Another client changes the record again while the resolver runs.
        await r.feed(H.results([H.result(3, "r1", ["title": "again"])]))

        held.answer([.merged(r.saveId(seq), [.values(model: "Note", id: "r1", values: ["title": "merged"])])])

        await until("the resolver is asked again") { held.events.count == 2 }
        let record = try XCTUnwrap(held.events.last?.conflicts.first?.records.first)
        XCTAssertEqual(held.events.last?.conflicts.map(\.saveId), [r.saveId(seq)])
        XCTAssertEqual(record.current?["title"], "again")
        XCTAssertEqual(record.mine?["title"], "merged", "the merged save is now the client's")
        XCTAssertEqual(record.reason, .changed)
        XCTAssertNil(r.connection.sent(2), "the merged save is not sent")
        let waits = try await waitsStill(r, seq)
        XCTAssertTrue(waits)
    }

    // MARK: - Behavior 41

    func testAMergedAnswerNeedingOperatorsTheRoomLacksIsListedUnsupportedAndNotOfferedAgain() async throws {
        let r = try await rig()
        let held = HeldResolver()
        r.resolver.withValue { $0 = held.resolver }
        await openThenLose(r, [H.row("r1", ["title": "a0", "t": 1])], lsn: 1)
        let seq = try r.save(Self.patch("r1", ["title": "mine"]))
        // A room at wire 7: no $eqStrict.
        await reconnect(r, [H.row("r1", ["title": "theirs", "t": 1])], lsn: 2, sent: 1, wire: 7)
        await r.feed(Self.refusal(seq))
        await until("the resolver is asked") { held.events.count == 1 }

        // Writing the number field needs a $eqStrict guard.
        held.answer([.merged(r.saveId(seq), [.values(model: "Note", id: "r1", values: ["t": 5])])])

        let error = await thrown(r, seq)
        XCTAssertEqual(error as? StaleWriteUnresolved, StaleWriteUnresolved(documentId: H.documentId, saveId: r.saveId(seq)))
        let listed = try r.binding.store.staleConflicts()
        XCTAssertEqual(listed.map(\.saveId), [r.saveId(seq)])
        XCTAssertEqual(listed.first?.records.first?.reason, .unsupported)
        XCTAssertNil(r.connection.sent(2), "nothing carrying $eqStrict is sent")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(held.events.count, 1, "the resolver is not called again for it")
    }

    // MARK: - Behavior 42

    func testAfterMineTheSaveWaitingBehindItIsJudgedAgainstTheRowMineLeavesAndApplies() async throws {
        let r = try await rig()
        let held = HeldResolver()
        r.resolver.withValue { $0 = held.resolver }
        await openThenLose(r, [H.row("r1", ["title": "a0", "t": 1])], lsn: 1)
        let first = try r.save(Self.patch("r1", ["title": "mine"]))
        let second = try r.save(Self.patch("r1", ["t": 2]))
        await reconnect(r, [H.row("r1", ["title": "theirs", "t": 1])], lsn: 2, sent: 2)
        await r.feed(Self.refusal(first))
        await until("the resolver is asked") { held.events.count == 1 }
        XCTAssertEqual(held.events.first?.conflicts.map(\.saveId), [r.saveId(first)], "a waiting save is not asked about")

        held.answer([.mine(r.saveId(first))])

        await until("both re-sends") { r.connection.sent(3) != nil && r.connection.sent(4) != nil }
        XCTAssertEqual(r.connection.sent(3)?["m"]?["fields"], ["title": "mine"])
        XCTAssertNil(r.connection.sent(3)?["m"]?["condition"])
        XCTAssertEqual(r.connection.sent(4)?["m"]?["fields"], ["t": 2])
        XCTAssertEqual(r.connection.sent(4)?["m"]?["condition"], ["t": ["$eqStrict": 1]], "guarded on the row mine leaves")
        await ack(r, 3, "r1", ["title": "mine", "t": 1], seq: 3)
        await ack(r, 4, "r1", ["title": "mine", "t": 2], seq: 4)
        await returned(r, first)
        await returned(r, second)
    }

    func testAfterTheirsASaveWaitingBehindItThatWroteTheSameFieldGoesToTheResolverInTurn() async throws {
        let r = try await rig()
        let held = HeldResolver()
        r.resolver.withValue { $0 = held.resolver }
        await openThenLose(r, [H.row("r1", ["title": "a0"])], lsn: 1)
        let first = try r.save(Self.patch("r1", ["title": "mine"]))
        let second = try r.save(Self.patch("r1", ["title": "mine2"]))
        await reconnect(r, [H.row("r1", ["title": "theirs"])], lsn: 2, sent: 2)
        await r.feed(Self.refusal(first))
        await until("the resolver is asked") { held.events.count == 1 }

        held.answer([.theirs(r.saveId(first))])

        let error = await thrown(r, first)
        XCTAssertTrue(error is StaleWriteDiscarded)
        await until("the waiting save goes to the resolver") { held.events.count == 2 }
        XCTAssertEqual(held.events.last?.conflicts.map(\.saveId), [r.saveId(second)])
        XCTAssertEqual(held.events.last?.conflicts.first?.records.first?.base?["title"], "a0")
        XCTAssertEqual(held.events.last?.conflicts.first?.records.first?.current?["title"], "theirs")
        let waits = try await waitsStill(r, second)
        XCTAssertTrue(waits)
    }

    // MARK: - Behavior 43

    func testAResolverThatThrowsSendsEverySaveItWasAskedAboutToTheList() async throws {
        struct Failed: Error {}
        let r = try await rig()
        r.resolver.withValue { $0 = { _ in throw Failed() } }
        await openThenLose(r, [H.row("r1", ["title": "a0"]), H.row("r2", ["title": "b0"])], lsn: 2)
        let first = try r.save(Self.patch("r1", ["title": "mine"]))
        let second = try r.save(Self.patch("r2", ["title": "mine2"]))
        await reconnect(r, [H.row("r1", ["title": "theirs"]), H.row("r2", ["title": "theirs2"])], lsn: 3, sent: 2)

        await r.feed(Self.refusal(first))

        for seq in [first, second] {
            let error = await thrown(r, seq)
            XCTAssertEqual(error as? StaleWriteUnresolved, StaleWriteUnresolved(documentId: H.documentId, saveId: r.saveId(seq)))
        }
        XCTAssertEqual(try r.binding.store.staleConflicts().map(\.saveId), [r.saveId(first), r.saveId(second)])
        XCTAssertEqual(try r.read("r1")?["title"], "theirs", "its rows revert")
    }

    func testASaveTheResolverOmitsIsListedAndAnswersToSavesItWasNotAskedAboutAreIgnored() async throws {
        let r = try await rig()
        let asked = LockedBox<[String]>([])
        let saveOf = LockedBox<[Int: String]>([:])
        r.resolver.withValue {
            $0 = { event in
                asked.withValue { $0 += event.conflicts.map(\.saveId) }
                let ids = saveOf.value
                return [.theirs(ids[1] ?? ""), .mine("someone:99")]
            }
        }
        await openThenLose(r, [H.row("r1", ["title": "a0"]), H.row("r2", ["title": "b0"])], lsn: 2)
        let first = try r.save(Self.patch("r1", ["title": "mine"]))
        let second = try r.save(Self.patch("r2", ["title": "mine2"]))
        saveOf.withValue { $0 = [1: r.saveId(first), 2: r.saveId(second)] }
        await reconnect(r, [H.row("r1", ["title": "theirs"]), H.row("r2", ["title": "theirs2"])], lsn: 3, sent: 2)

        await r.feed(Self.refusal(first))

        let discarded = await thrown(r, first)
        XCTAssertTrue(discarded is StaleWriteDiscarded)
        let unresolved = await thrown(r, second)
        XCTAssertEqual(unresolved as? StaleWriteUnresolved, StaleWriteUnresolved(documentId: H.documentId, saveId: r.saveId(second)))
        XCTAssertEqual(try r.binding.store.staleConflicts().map(\.saveId), [r.saveId(second)])
        XCTAssertEqual(asked.value, [r.saveId(first), r.saveId(second)])
        XCTAssertNil(r.connection.sent(3), "the answer to a save it was not asked about sends nothing")
    }

    // MARK: - Behavior 44 (session half)

    func testResolveAnswersAListedSaveRefusesAnUnknownSaveIdAndAnswersGivenOfflineApplyAtTheNextOpen() async throws {
        let r = try await rig()
        await openThenLose(r, [H.row("r1", ["title": "a0"]), H.row("r2", ["title": "b0"])], lsn: 2)
        let first = try r.save(Self.patch("r1", ["title": "mine"]))
        let second = try r.save(Self.patch("r2", ["title": "mine2"]))
        await reconnect(r, [H.row("r1", ["title": "theirs"]), H.row("r2", ["title": "theirs2"])], lsn: 3, sent: 2)
        await r.feed(Self.refusal(first))
        _ = await thrown(r, first)
        _ = await thrown(r, second)
        XCTAssertEqual(try r.binding.store.staleConflicts().count, 2)

        // An unknown saveId throws naming it, and nothing is answered.
        do {
            try await r.session.resolveStaleWriteConflicts([.mine(r.saveId(first)), .mine("nobody:7")])
            XCTFail("an unknown saveId must throw")
        } catch let error as JsBaoError {
            XCTAssertEqual(error.code, .invalidArgument)
            XCTAssertTrue(error.message.contains("nobody:7"), error.message)
        }
        XCTAssertEqual(try r.binding.store.staleConflicts().count, 2, "nothing was stored")
        XCTAssertNil(r.connection.sent(3))

        // Answered while live: applied now.
        try await r.session.resolveStaleWriteConflicts([.mine(r.saveId(first))])
        await until("the re-send") { r.connection.sent(3) != nil }
        XCTAssertEqual(r.connection.sent(3)?["m"]?["fields"], ["title": "mine"])
        XCTAssertEqual(try r.binding.store.staleConflicts().map(\.saveId), [r.saveId(second)])

        // Answered while the db3 is not live: stored, applied at the next open.
        await lose(r)
        r.connection.clear()
        try await r.session.resolveStaleWriteConflicts([.mine(r.saveId(second))])
        XCTAssertEqual(try r.binding.store.staleConflicts(), [])
        XCTAssertTrue(r.connection.entries().isEmpty)
        await r.session.start()
        await r.feed(Self.opened([H.row("r1", ["title": "theirs"]), H.row("r2", ["title": "theirs2"])], lsn: 3, lastSeq: 2))
        await until("the stored answer applies at the open") {
            r.connection.entries().flatMap { $0 }.contains { $0["m"]?["fields"] == ["title": "mine2"] }
        }
    }

    // MARK: - Behavior 45

    func testANewSaveOnARecordWithTheResolverWaitsBehindItAndIsJudgedAfterTheAnswer() async throws {
        let r = try await rig()
        let held = HeldResolver()
        r.resolver.withValue { $0 = held.resolver }
        await openThenLose(r, [H.row("r1", ["title": "a0"])], lsn: 1)
        let first = try r.save(Self.patch("r1", ["title": "mine"]))
        await reconnect(r, [H.row("r1", ["title": "theirs"])], lsn: 2, sent: 1)
        await r.feed(Self.refusal(first))
        await until("the resolver is asked") { held.events.count == 1 }

        let later = try r.save(Self.patch("r1", ["t": 7]))

        await until("its number leaves as a void marker") { r.connection.sent(later) != nil }
        XCTAssertEqual(r.connection.sent(later)?["void"], true)
        XCTAssertEqual(try r.read("r1")?["title"], "mine", "both saves stay shown")
        XCTAssertEqual(try r.read("r1")?["t"], 7)
        let waits = try await waitsStill(r, later)
        XCTAssertTrue(waits, "its call waits behind the save with the resolver")

        held.answer([.mine(r.saveId(first))])

        await until("both re-sends") { r.connection.sent(later + 1) != nil && r.connection.sent(later + 2) != nil }
        XCTAssertEqual(r.connection.sent(later + 1)?["m"]?["fields"], ["title": "mine"])
        XCTAssertEqual(r.connection.sent(later + 2)?["m"]?["fields"], ["t": 7])
        XCTAssertEqual(r.connection.sent(later + 2)?["m"]?["condition"], ["t": .null], "judged after the answer, on the row it was written over")
        await ack(r, 3, "r1", ["title": "mine"], seq: later + 1)
        await ack(r, 4, "r1", ["title": "mine", "t": 7], seq: later + 2)
        await returned(r, first)
        await returned(r, later)
    }

    /// 6918-C13: a save queued behind a save with the resolver whose group's
    /// `COMMIT` fails throws the failure from both its waits, and the later
    /// save that takes its number (and so its save id) inherits none of them.
    func testASaveQueuedBehindTheResolverWhoseGroupFailsToCommitThrowsAndLeavesNoWaitBehind() async throws {
        let r = try await rig()
        try r.provider.withConnection { connection in
            try connection.executeScript("PRAGMA foreign_keys=ON")
            try connection.executeScript("CREATE TABLE commit_parent (id TEXT PRIMARY KEY)")
            try connection.executeScript(
                "CREATE TABLE commit_child (pid TEXT REFERENCES commit_parent(id) DEFERRABLE INITIALLY DEFERRED)"
            )
        }
        let held = HeldResolver()
        r.resolver.withValue { $0 = held.resolver }
        await openThenLose(r, [H.row("r1", ["title": "a0"])], lsn: 1)
        let first = try r.save(Self.patch("r1", ["title": "mine"]))
        await reconnect(r, [H.row("r1", ["title": "theirs"])], lsn: 2, sent: 1)
        await r.feed(Self.refusal(first))
        await until("the resolver is asked") { held.events.count == 1 }

        // The queued save's group stays open while both its waits register.
        let commitAfterMs = r.provider.recordLogGroupCommit.commitAfterMs
        r.provider.recordLogGroupCommit.commitAfterMs = 60_000
        let lost = try r.binding.commit([RecordLogWrite(mutations: [Self.patch("r1", ["t": 7])])])[0].seq
        let binding = r.binding
        let waits = LockedBox<[String: Result<Void, Error>]>([:])
        Task {
            do { try await binding.whenAcknowledged(lost); waits.withValue { $0["acknowledgement"] = .success(()) } }
            catch { waits.withValue { $0["acknowledgement"] = .failure(error) } }
        }
        Task {
            do { _ = try await binding.whenSettled(lost); waits.withValue { $0["settlement"] = .success(()) } }
            catch { waits.withValue { $0["settlement"] = .failure(error) } }
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(waits.value.isEmpty, "both waits hold while the group is open")
        try r.binding.store.save { sql in try sql.exec("INSERT INTO commit_child (pid) VALUES ('missing')") }
        try r.binding.store.flush()

        await until("both waits of the save whose group did not commit end") { waits.value.count == 2 }
        for name in ["acknowledgement", "settlement"] {
            switch waits.value[name] {
            case .success?: XCTFail("the \(name) wait of a save whose group did not commit returned")
            case .failure(let error)?:
                XCTAssertEqual((error as? JsBaoError)?.code, .unavailable, "the \(name) wait throws the group's failure")
                XCTAssertEqual((error as? JsBaoError)?.details?["reason"], "commit-failed")
            case nil: break
            }
        }
        let rows = try r.binding.store.readView { sql in
            try sql.rows("SELECT save_id FROM record_log_stale_saves WHERE doc_id = ?", [.text(H.documentId)]).compactMap { $0["save_id"].stringValue }
        }
        XCTAssertEqual(rows, [r.saveId(first)], "the rollback took the queued save's recovery row")

        // The next save takes the number again, queues under the same save id, and waits on its own.
        r.provider.recordLogGroupCommit.commitAfterMs = commitAfterMs
        let next = try r.save(Self.patch("r1", ["t": 8]))
        XCTAssertEqual(next, lost, "the failed group's number is minted again")
        let nextWaits = try await waitsStill(r, next)
        XCTAssertTrue(nextWaits, "the new save waits behind the save with the resolver")

        held.answer([.mine(r.saveId(first))])
        await until("both re-sends") { r.connection.sent(next + 1) != nil && r.connection.sent(next + 2) != nil }
        XCTAssertEqual(r.connection.sent(next + 2)?["m"]?["fields"], ["t": 8])
        await ack(r, 3, "r1", ["title": "mine"], seq: next + 1)
        await ack(r, 4, "r1", ["title": "mine", "t": 8], seq: next + 2)
        await returned(r, first)
        await returned(r, next)
    }

    // MARK: - E7

    func testAReSendTheEpochBudgetRefusesWaitsShownAndLeavesAfterTheNextRotation() async throws {
        let r = try await rig()
        // Epochs 2 and 3 open, two entries each.
        let epochs: JSONValue = ["current": 2, "next": 3, "floor": 2, "entries": 2, "high": 2]
        await openThenLose(r, [H.row("a", ["title": "t0"])], lsn: 2, epochs: epochs)
        let seq = try r.save(Self.patch("a", ["title": "mine"]))
        await reconnect(r, [], lsn: 2, sent: 1, epochs: epochs)
        // Others' entries fill both open epochs of this client's copy.
        await r.feed(H.results((3...6).map { l in H.result(l, "o\(l)", ["title": "theirs"], e: l < 5 ? 2 : 3) }))
        let before = r.connection.sentSeqs().count

        await r.feed(Self.refusal(seq))

        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(r.connection.sentSeqs().count, before, "nothing is sent")
        XCTAssertEqual(r.refusals.value.count, 0)
        XCTAssertEqual(try r.binding.store.staleConflicts(), [])
        XCTAssertEqual(try r.read("a")?["title"], "mine", "its row stays shown")
        XCTAssertNil(r.outcomes.value[seq], "its call stays suspended")

        // The room rotates: the save is re-sent in the newly open epoch, guarded.
        await r.feed(["type": "record.epoch", "current": 4, "next": 5])

        await until("the re-send") { r.connection.sentSeqs().count > before }
        let resend = try XCTUnwrap(r.connection.entries().flatMap { $0 }.last)
        XCTAssertEqual(resend["e"], 4)
        XCTAssertEqual(resend["m"]?["fields"], ["title": "mine"])
        XCTAssertEqual(resend["m"]?["condition"], ["title": "t0"])
        let resent = try XCTUnwrap(resend["seq"]?.wholeNumber)
        await r.feed(H.results([H.result(7, "a", ["title": "mine"], e: 4, w: r.writer, seq: resent)]))
        await returned(r, seq)
        XCTAssertEqual(r.refusals.value.count, 0)
    }

    // MARK: - E19

    func testASocketLossWhileTheResolverRunsStoresItsAnswersAndTheyApplyAtTheNextOpen() async throws {
        let r = try await rig()
        let held = HeldResolver()
        r.resolver.withValue { $0 = held.resolver }
        await openThenLose(r, [H.row("r1", ["title": "a0"])], lsn: 1)
        let seq = try r.save(Self.patch("r1", ["title": "mine"]))
        await reconnect(r, [H.row("r1", ["title": "theirs"])], lsn: 2, sent: 1)
        await r.feed(Self.refusal(seq))
        await until("the resolver is asked") { held.events.count == 1 }

        await lose(r)
        r.connection.clear()
        held.answer([.mine(r.saveId(seq))])

        try await until("the answer is stored") { try r.binding.store.staleAnswersWaiting().answered }
        XCTAssertTrue(r.connection.entries().isEmpty, "nothing is sent while offline")
        await r.session.start()
        await r.feed(Self.opened([H.row("r1", ["title": "theirs"])], lsn: 2, lastSeq: 1))
        await until("the answer applies at the open") { r.connection.sent(2) != nil }
        XCTAssertEqual(r.connection.sent(2)?["m"]?["fields"], ["title": "mine"])
        XCTAssertNil(r.connection.sent(2)?["m"]?["condition"])
        await ack(r, 3, "r1", ["title": "mine"], seq: 2)
        await returned(r, seq)
        XCTAssertEqual(held.events.count, 1)
    }

    /// 6918-C14: a session closed while its resolver runs drops the answer
    /// that resolver gives later: the save stays with the resolver, the
    /// session that replaces it asks again, and its answer is the one applied.
    func testAnAnswerFromASessionClosedWhileItsResolverRanIsDroppedAndTheNextSessionsAnswerApplies() async throws {
        let r = try await rig()
        let held = HeldResolver()
        r.resolver.withValue { $0 = held.resolver }
        await openThenLose(r, [H.row("r1", ["title": "a0"])], lsn: 1)
        let seq = try r.save(Self.patch("r1", ["title": "mine"]))
        await reconnect(r, [H.row("r1", ["title": "theirs"])], lsn: 2, sent: 1)
        await r.feed(Self.refusal(seq))
        await until("the resolver is asked") { held.events.count == 1 }

        await r.session.close()
        r.connection.clear()
        await r.newSession()
        await r.session.start()
        await r.feed(Self.opened([H.row("r1", ["title": "theirs"])], lsn: 2, lastSeq: 1))
        await until("the new session asks its resolver about the same save") { held.events.count == 2 }
        XCTAssertEqual(held.events.last?.conflicts.map(\.saveId), [r.saveId(seq)])

        // The closed session's call answers first.
        held.answer([.theirs(r.saveId(seq))])
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(try r.binding.store.staleAnswersWaiting().answered, "the closed session's answer is neither stored nor applied")
        XCTAssertEqual(try r.read("r1")?["title"], "mine", "the save is still shown with the resolver")

        held.answer([.mine(r.saveId(seq))])
        await until("the new session's answer is sent") { r.connection.sent(2) != nil }
        XCTAssertEqual(r.connection.sent(2)?["m"]?["fields"], ["title": "mine"])
        XCTAssertNil(r.connection.sent(2)?["m"]?["condition"])
        await ack(r, 3, "r1", ["title": "mine"], seq: 2)
        await returned(r, seq)
    }
}

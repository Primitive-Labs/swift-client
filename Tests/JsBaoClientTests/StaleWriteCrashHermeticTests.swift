import XCTest
@testable import JsBaoClient

/// #6918 phase 4 — no save is lost or applied twice across a crash inside the
/// offline window, at the session, driven by scripted room frames over a real
/// SQLite file (js-bao's `record-log-stale-crash-6917`, ported).
///
/// A kill is the session's test-only abrupt stop (``RecordLogSession/killForTest()``):
/// nothing of the killed session runs again, and none of its graceful paths
/// (close, release, a flush, settling the calls that wait) runs. The restart
/// is a new store and session over the same file, as a new process would be.
///
/// - The kill isolates: after it, the killed session sends no frame and
///   writes nothing to the file, whatever the room sends it, however long it
///   waits, and whatever its resolver answers.
/// - Behavior 46: killed with its re-sends stored and sent, none
///   acknowledged; restarted inside the window, the same numbers go again,
///   every save applies once and an increment counts once.
/// - Behavior 47: killed with a conflict listed and no resolver; after the
///   restart the list is intact and answerable.
/// - Behavior 48: killed with a save in state `resolving`; the resolver
///   registered on the restart is asked about it, and an answer the killed
///   session's resolver gives after the kill is neither stored nor sent.
/// - Behavior 49: an entry sent, applied by the room and unacknowledged before
///   going offline: a patch whose values the rows hold counts as applied, an
///   increment is listed `ambiguous`, an entry never sent is re-sent; with
///   the room keeping the writer's records, the room's duplicates settle both.
/// - Behavior 50: restarted under a new client id, the old writer's saves are
///   recovered the same way while it drains, with no call to settle.
final class StaleWriteCrashHermeticTests: XCTestCase {
    typealias H = RecordLogReceiptHarness
    typealias Connection = StaleWriteResendSessionHermeticTests.Connection
    typealias HeldResolver = StaleWriteResolverSessionHermeticTests.HeldResolver

    /// One process's binding, kept history, session and what it reported, over `file`.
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
        /// The frames sent before the kill.
        private(set) var framesAtKill: Int?
        private(set) var session: RecordLogSession!
        var writer: String { binding.writer }

        init(provider: SQLiteStorageProvider, clientId: String) throws {
            self.provider = provider
            binding = try RecordLogDocumentBinding(host: provider, documentId: H.documentId, clientId: clientId, logger: Logger(level: .none))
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

        /// The process dies here.
        func kill() async {
            framesAtKill = connection.frames.count
            await session.killForTest()
        }

        /// The frames the session sent after it was killed.
        var framesAfterKill: [[String: JSONValue]] { Array(connection.frames.dropFirst(framesAtKill ?? 0)) }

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

        /// The document's recovery rows, in order, as `(saveId, state)`.
        func recoveryRows() throws -> [[String]] {
            try binding.store.readView { sql in
                try sql.rows("SELECT save_id, state FROM record_log_stale_saves WHERE doc_id = ? ORDER BY ord", [.text(H.documentId)])
                    .map { [$0["save_id"].stringValue ?? "", $0["state"].stringValue ?? ""] }
            }
        }

        /// Every entry this session sent, as `(seq, entry)`, writer-blind.
        func sentEntries() -> [(seq: Int, entry: JSONValue)] {
            connection.entries().flatMap { $0 }.compactMap { entry in entry["seq"]?.wholeNumber.map { ($0, entry) } }
        }
    }

    private var directories: [String] = []

    override func tearDown() {
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        super.tearDown()
    }

    /// A fresh file for one test.
    private func file() throws -> String {
        let directory = NSTemporaryDirectory() + "/stale-crash-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        return directory + "/store.sqlite"
    }

    /// A process over `file`: its own provider, binding and session.
    private func process(_ file: String, clientId: String = "client-a", resolver: StaleWriteResolver? = nil) async throws -> Rig {
        let provider = SQLiteStorageProvider(path: file)
        try await provider.initialize(namespace: "test")
        let rig = try Rig(provider: provider, clientId: clientId)
        rig.resolver.withValue { $0 = resolver }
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

    private static func opened(_ rows: [JSONValue], gone: [JSONValue] = [], lsn: Int, lastSeq: Int = 0) -> [String: JSONValue] {
        var frame = H.opened(lsn: lsn, catchUp: .object([
            "mode": "inline", "rows": .array(rows), "gone": .array(gone), "lsn": .number(Double(lsn)), "upTo": .number(Double(lsn)),
        ]))
        frame["lastSeq"] = .number(Double(lastSeq))
        frame["wireVersion"] = 8
        return frame
    }

    /// The room refuses entry `seq` for coming back after the window, the writer's entries from `from` on withdrawn.
    private static func refusal(_ seq: Int, from: Int? = nil) -> [String: JSONValue] {
        [
            "type": "record.refused", "seq": .number(Double(seq)), "code": "DOCUMENT_OFFLINE_WINDOW_EXPIRED", "scope": "writer",
            "from": .number(Double(from ?? seq)), "records": [],
        ]
    }

    private static func duplicate(_ seq: Int, w: String) -> [String: JSONValue] {
        H.results([.object(["seq": .number(Double(seq)), "w": .string(w), "duplicate": true])])
    }

    private static func patch(_ id: String, _ fields: [String: JSONValue]) -> RecordLogMutation {
        RecordLogMutation(model: "Note", id: id, kind: .patch, fields: fields)
    }

    private static func increment(_ id: String, _ by: Double) -> RecordLogMutation {
        RecordLogMutation(model: "Note", id: id, kind: .increment, fields: ["t": .number(by)])
    }

    /// Open on the rig's socket with `rows` confirmed, and go offline: what is saved next waits for the next socket.
    private func openThenLose(_ r: Rig, _ rows: [JSONValue], lsn: Int) async {
        await r.session.start()
        await r.feed(Self.opened(rows, lsn: lsn))
        await until("open") { r.synced.value == 1 }
        await lose(r)
    }

    private func lose(_ r: Rig) async {
        await r.session.disconnected()
        r.state.forgetOpenSendTimes()
    }

    /// The next socket: the open, its catch-up, and `sent` entries sent.
    private func reconnect(_ r: Rig, _ rows: [JSONValue], gone: [JSONValue] = [], lsn: Int, lastSeq: Int = 0, sent: Int) async {
        let synced = r.synced.value
        await r.session.start()
        await r.feed(Self.opened(rows, gone: gone, lsn: lsn, lastSeq: lastSeq))
        await until("open again") { r.synced.value == synced + 1 }
        await until("the saves sent") { Set(r.connection.sentSeqs()).count >= sent }
    }

    /// The restart's first open; `owned` its own writer's open after an orphan drained.
    private func restart(_ r: Rig, _ rows: [JSONValue] = [], lsn: Int, lastSeq: Int = 0) async {
        await r.session.start()
        await r.feed(Self.opened(rows, lsn: lsn, lastSeq: lastSeq))
    }

    /// `PRAGMA data_version` on a handle of its own: it moves when another handle commits to the file.
    final class FileProbe {
        let provider: SQLiteStorageProvider
        init(_ file: String) async throws {
            provider = SQLiteStorageProvider(path: file)
            try await provider.initialize(namespace: "probe")
        }
        func version() throws -> Int64? {
            try provider.withConnection { connection in
                guard case .integer(let value)? = try connection.query("PRAGMA data_version", []).first?["data_version"] else { return nil }
                return value
            }
        }
    }

    // MARK: - The kill isolates

    func testAKilledSessionSendsNothingAndWritesNothingAfterwardsWhateverReachesIt() async throws {
        let path = try file()
        let held = HeldResolver()
        let first = try await process(path, resolver: held.resolver)
        await openThenLose(first, [H.row("r1", ["title": "a0"]), H.row("r2", ["title": "b0"])], lsn: 2)
        let seq = try first.save(Self.patch("r1", ["title": "mine"]))
        try first.save(Self.patch("r2", ["title": "mine2"]))
        await reconnect(first, [H.row("r1", ["title": "theirs"])], lsn: 3, sent: 2)
        await first.feed(Self.refusal(seq))
        await until("the resolver is asked") { held.events.count == 1 }
        let probe = try await FileProbe(path)
        let before = try probe.version()
        let rows = try first.recoveryRows()
        XCTAssertEqual(rows.first?[1], "resolving")

        await first.kill()

        // The room goes on talking to it, its resolver answers, and its timers would have fired.
        await first.feed(Self.opened([], lsn: 4, lastSeq: 0))
        await first.feed(H.results([H.result(4, "r9", ["title": "other"])]))
        held.answer([.mine(first.saveId(seq))])
        await first.session.kick()
        try await Task.sleep(nanoseconds: UInt64(H.timings.drainWaitMs + H.timings.resultGapMs) * 2_000_000)

        XCTAssertEqual(first.framesAfterKill.count, 0, "no frame leaves the killed session")
        XCTAssertEqual(try probe.version(), before, "nothing is written to the file after the kill")
        XCTAssertEqual(try first.recoveryRows(), rows, "the killed resolver's answer is not stored")
    }

    // MARK: - Behavior 46

    func testKilledWithItsReSendsSentAndUnansweredTheRestartSendsTheSameNumbersAndEverySaveAppliesOnce() async throws {
        let path = try file()
        let first = try await process(path)
        await openThenLose(first, [H.row("r1", ["t": 1]), H.row("r2", ["title": "t0"])], lsn: 2)
        let inc = try first.save(Self.increment("r1", 1))
        let pat = try first.save(Self.patch("r2", ["title": "mine"]))
        await reconnect(first, [], lsn: 2, sent: 2)
        await first.feed(Self.refusal(inc))
        await until("both re-sends") { first.sentEntries().contains { $0.seq > pat + 1 } }
        let resends = first.sentEntries().filter { $0.seq > pat }
        XCTAssertEqual(resends.map { $0.entry["m"]?["id"] }, ["r1", "r2"])
        let writer = first.writer
        // The room applied the increment's re-send; both answers are lost.
        await first.kill()

        let second = try await process(path)
        XCTAssertEqual(second.writer, writer, "the same client id keeps its writer")
        await restart(second, [H.row("r1", ["t": 2]), H.row("r2", ["title": "t0"])], lsn: 3, lastSeq: pat + 1)
        await until("the re-sends go again") { Set(second.connection.sentSeqs()).isSuperset(of: [pat + 1, pat + 2]) }
        await second.feed(Self.duplicate(pat + 1, w: writer))
        await second.feed(H.results([H.result(4, "r2", ["title": "mine"], w: writer, seq: pat + 2)]))

        try await until("nothing owed") { try second.binding.store.pendingOf(writer).isEmpty }
        XCTAssertEqual(Set(second.connection.sentSeqs()), [pat + 1, pat + 2], "the same numbers, and nothing else")
        XCTAssertEqual(try second.read("r1")?["t"], 2, "the increment counted once")
        XCTAssertEqual(try second.read("r2")?["title"], "mine")
        XCTAssertEqual(try second.recoveryRows(), [])
        XCTAssertEqual(try second.binding.store.staleConflicts(), [])
        XCTAssertEqual(second.refusals.value.count, 0)
    }

    // MARK: - Behavior 47

    func testKilledWithAConflictListedTheListIsIntactAfterTheRestartAndAnswerable() async throws {
        let path = try file()
        let first = try await process(path)
        await openThenLose(first, [H.row("r1", ["title": "a0"])], lsn: 1)
        let seq = try first.save(Self.patch("r1", ["title": "mine"]))
        await reconnect(first, [H.row("r1", ["title": "theirs"])], lsn: 2, sent: 1)
        await first.feed(Self.refusal(seq))
        try await until("listed") { try first.binding.store.staleConflicts().count == 1 }
        let listed = try first.binding.store.staleConflicts()
        await first.kill()

        let second = try await process(path)
        XCTAssertEqual(try second.binding.store.staleConflicts(), listed, "the list is intact")
        await restart(second, [H.row("r1", ["title": "theirs"])], lsn: 2, lastSeq: seq)
        await until("open") { second.synced.value == 1 }
        XCTAssertEqual(try second.binding.store.staleConflicts(), listed)
        XCTAssertEqual(try second.read("r1")?["title"], "theirs")

        try await second.session.resolveStaleWriteConflicts([.mine(first.saveId(seq))])

        await until("the answer is sent") { second.sentEntries().contains { $0.entry["m"]?["fields"] == ["title": "mine"] } }
        let resend = try XCTUnwrap(second.sentEntries().last)
        XCTAssertNil(resend.entry["m"]?["condition"])
        await second.feed(H.results([H.result(3, "r1", ["title": "mine"], w: second.writer, seq: resend.seq)]))
        XCTAssertEqual(try second.binding.store.staleConflicts(), [])
        XCTAssertEqual(try second.read("r1")?["title"], "mine")
    }

    // MARK: - Behavior 48

    func testKilledWithASaveWithTheResolverTheRestartsResolverIsAskedAndTheKilledOnesAnswerIsDropped() async throws {
        let path = try file()
        let killed = HeldResolver()
        let first = try await process(path, resolver: killed.resolver)
        await openThenLose(first, [H.row("r1", ["title": "a0", "t": 1])], lsn: 1)
        let seq = try first.save(Self.patch("r1", ["title": "mine"]))
        let waiting = try first.save(Self.patch("r1", ["t": 2]))
        await reconnect(first, [H.row("r1", ["title": "theirs", "t": 1])], lsn: 2, sent: 2)
        await first.feed(Self.refusal(seq))
        await until("the resolver is asked") { killed.events.count == 1 }
        XCTAssertEqual(try first.recoveryRows().map { $0[1] }, ["resolving", "waiting"])
        await first.kill()
        // The killed session's resolver answers after the kill.
        killed.answer([.theirs(first.saveId(seq))])
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(first.framesAfterKill.count, 0, "nothing of the answer is sent")
        XCTAssertEqual(try first.recoveryRows().map { $0[1] }, ["resolving", "waiting"], "nothing of the answer is stored")

        let asked = HeldResolver()
        let second = try await process(path, resolver: asked.resolver)
        await restart(second, [H.row("r1", ["title": "theirs", "t": 1])], lsn: 2, lastSeq: waiting)
        await until("the restart's resolver is asked") { asked.events.count == 1 }
        XCTAssertEqual(asked.events.first?.conflicts.map(\.saveId), [first.saveId(seq)])
        XCTAssertEqual(try second.read("r1")?["title"], "mine", "its rows stay shown while the resolver has it")

        asked.answer([.mine(first.saveId(seq))])

        await until("mine, then the waiting save") { second.sentEntries().count >= 2 }
        let sent = second.sentEntries()
        XCTAssertEqual(sent.map { $0.entry["m"]?["fields"] }, [["title": "mine"], ["t": 2]])
        XCTAssertNil(sent.first?.entry["m"]?["condition"])
        XCTAssertEqual(sent.dropFirst().first?.entry["m"]?["condition"], ["t": ["$eqStrict": 1]])
        XCTAssertEqual(try second.binding.store.staleConflicts(), [])
        XCTAssertEqual(second.refusals.value.count, 0)
    }

    // MARK: - Behavior 49

    func testWithTheWritersRecordsDroppedAnAppliedPatchCountsAsAppliedAnAppliedIncrementIsAmbiguousAndANeverSentSaveIsReSent() async throws {
        let path = try file()
        let r = try await process(path)
        await r.session.start()
        await r.feed(Self.opened([H.row("r1", ["t": 1]), H.row("r2", ["title": "t0"]), H.row("r3", ["title": "c0"])], lsn: 3))
        await until("open") { r.synced.value == 1 }
        // Sent on this socket, applied by the room, never acknowledged.
        let pat = try r.save(Self.patch("r2", ["title": "mine"]))
        let inc = try r.save(Self.increment("r1", 1))
        await until("both sent") { Set(r.connection.sentSeqs()).isSuperset(of: [pat, inc]) }
        await lose(r)
        let fresh = try r.save(Self.patch("r3", ["title": "fresh"]))

        // The room applied both and then dropped the writer's records.
        await reconnect(r, [H.row("r1", ["t": 2]), H.row("r2", ["title": "mine"])], lsn: 5, sent: 3)
        let mark = r.connection.sentSeqs().count
        await r.feed(Self.refusal(pat))

        try await until("the increment listed") { try r.binding.store.staleConflicts().count == 1 }
        let listed = try r.binding.store.staleConflicts()
        XCTAssertEqual(listed.first?.saveId, r.saveId(inc))
        XCTAssertEqual(listed.first?.records.first?.reason, .ambiguous)
        await until("the never-sent save re-sent") { r.connection.sentSeqs().count > mark }
        let again = r.sentEntries().dropFirst(mark)
        XCTAssertEqual(again.map { $0.entry["m"]?["id"] }, ["r3"], "only the never-sent save goes again")
        XCTAssertEqual(again.first?.entry["m"]?["condition"], ["title": "c0"])
        await r.feed(H.results([H.result(6, "r3", ["title": "fresh"], w: r.writer, seq: try XCTUnwrap(again.first?.seq))]))
        await until("the patch's and the fresh save's calls return") { r.outcomes.value[pat] != nil && r.outcomes.value[fresh] != nil }
        if case .failure(let error)? = r.outcomes.value[pat] { XCTFail("the applied patch's call threw \(error)") }
        if case .failure(let error)? = r.outcomes.value[fresh] { XCTFail("the fresh save's call threw \(error)") }
        XCTAssertEqual(try r.read("r1")?["t"], 2, "the increment is not applied twice")
        XCTAssertEqual(try r.read("r2")?["title"], "mine")
        XCTAssertEqual(r.refusals.value.count, 0)
    }

    func testWithTheWritersRecordsKeptTheRoomsDuplicatesSettleTheAppliedSavesAndANeverSentSaveIsReSent() async throws {
        let path = try file()
        let r = try await process(path)
        await r.session.start()
        await r.feed(Self.opened([H.row("r1", ["t": 1]), H.row("r2", ["title": "t0"]), H.row("r3", ["title": "c0"])], lsn: 3))
        await until("open") { r.synced.value == 1 }
        let pat = try r.save(Self.patch("r2", ["title": "mine"]))
        let inc = try r.save(Self.increment("r1", 1))
        await until("both sent") { Set(r.connection.sentSeqs()).isSuperset(of: [pat, inc]) }
        await lose(r)
        let fresh = try r.save(Self.patch("r3", ["title": "fresh"]))

        // The room kept the writer's records: it judged both, and says so.
        await reconnect(r, [H.row("r1", ["t": 2]), H.row("r2", ["title": "mine"])], lsn: 5, lastSeq: inc, sent: 3)
        await r.feed(Self.duplicate(pat, w: r.writer))
        await r.feed(Self.duplicate(inc, w: r.writer))
        let mark = r.connection.sentSeqs().count
        await r.feed(Self.refusal(fresh))

        await until("the never-sent save re-sent") { r.connection.sentSeqs().count > mark }
        let again = r.sentEntries().dropFirst(mark)
        XCTAssertEqual(again.map { $0.entry["m"]?["id"] }, ["r3"])
        await r.feed(H.results([H.result(6, "r3", ["title": "fresh"], w: r.writer, seq: try XCTUnwrap(again.first?.seq))]))
        await until("every call returns") { [pat, inc, fresh].allSatisfy { r.outcomes.value[$0] != nil } }
        for seq in [pat, inc, fresh] {
            if case .failure(let error)? = r.outcomes.value[seq] { XCTFail("the call of \(seq) threw \(error)") }
        }
        XCTAssertEqual(try r.binding.store.staleConflicts(), [], "nothing is ambiguous when the room says it judged it")
        XCTAssertEqual(try r.read("r1")?["t"], 2)
        XCTAssertEqual(r.refusals.value.count, 0)
    }

    // MARK: - Behavior 50

    func testRestartedUnderANewClientIdTheOldWritersSavesAreRecoveredWhileItDrainsWithNoCallToSettle() async throws {
        let path = try file()
        let first = try await process(path)
        await openThenLose(first, [H.row("r1", ["title": "a0"]), H.row("r2", ["title": "b0", "t": 1])], lsn: 2)
        let conflicting = try first.save(Self.patch("r1", ["title": "mine"]))
        let clean = try first.save(Self.patch("r2", ["title": "mine2"]))
        let earlier = first.writer
        await first.kill()

        let second = try await process(path, clientId: "client-b")
        XCTAssertNotEqual(second.writer, earlier)
        // Others changed r1's title and r2's other field meanwhile.
        await restart(second, [H.row("r1", ["title": "theirs"]), H.row("r2", ["title": "b0", "t": 5])], lsn: 3)
        await until("the old writer's saves go") { Set(second.connection.sentSeqs()).isSuperset(of: [conflicting, clean]) }
        XCTAssertEqual(second.connection.frames.first { $0["type"] == "record.open" }?["writer"]?.stringValue, earlier, "the old writer drains first")
        // The room refuses every number the window withdrew.
        await second.feed(Self.refusal(conflicting))
        await second.feed(Self.refusal(clean, from: conflicting))

        await until("the clean save re-sent") { second.sentEntries().contains { $0.seq > clean } }
        let resend = try XCTUnwrap(second.sentEntries().first { $0.seq > clean })
        XCTAssertEqual(resend.entry["m"]?["id"], "r2")
        XCTAssertEqual(resend.entry["m"]?["condition"], ["title": "b0"])
        let listed = try second.binding.store.staleConflicts()
        XCTAssertEqual(listed.map(\.saveId), ["\(earlier):\(conflicting)"])
        XCTAssertEqual(listed.first?.records.first?.reason, .changed)
        XCTAssertEqual(try second.read("r1")?["title"], "theirs")
        await second.feed(H.results([H.result(4, "r2", ["title": "mine2", "t": 5], w: earlier, seq: resend.seq)]))
        try await until("the old writer owes nothing") { try second.binding.store.pendingOf(earlier).isEmpty }
        // The restart's own writer opens.
        await second.feed(Self.opened([], lsn: 4))
        await until("open") { second.synced.value >= 1 }
        XCTAssertEqual(try second.read("r2")?["title"], "mine2")
        XCTAssertEqual(second.refusals.value.count, 0)
        XCTAssertEqual(try second.binding.store.staleConflicts().map(\.saveId), ["\(earlier):\(conflicting)"], "still listed, answerable")
    }
}

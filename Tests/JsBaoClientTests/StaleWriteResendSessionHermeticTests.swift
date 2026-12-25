import XCTest
@testable import JsBaoClient

/// #6918 phase 2 — the default flip at the session, driven by scripted room
/// frames over a real store: a refusal for coming back after the offline
/// window re-sends the saves it withdrew, and each save's call follows them.
///
/// - Behavior 16: a re-send the room refuses for a unique constraint reaches
///   `db3:write-refused` with its writes; the saves on other records still apply.
/// - Behavior 17: a re-send whose app-written `condition`, or a create's own
///   `ifNotExists`, fails at the room reaches `db3:write-refused`.
/// - Behavior 23: a listed save's call throws `StaleWriteUnresolved` carrying
///   its `saveId`, and its rows revert to the room's.
/// - Behavior 24: a later save on a listed save's record keeps its call
///   suspended; a save on another record is re-sent and its call returns.
/// - Behavior 26: a re-send refused `DB3_CONDITION_NOT_MET` because its
///   record changed after it was judged enters the list, and the writer's
///   later withdrawn entries on the record wait behind it.
/// - Behavior 27: with a re-send pending, the open sends no entry ahead of `record.opened`.
/// - Behavior 30: with `staleWrites: .refuse` a stale refusal hands every
///   save back through `db3:write-refused` with its code, and each call
///   throws the same `JsBaoError` as before re-sending existed.
/// - Behavior 32: switching to `.refuse` while re-sends are undecided hands
///   them back at the next open with the code stored with each; a listed
///   save stays.
/// - Behavior 58 (second half): an increment first sent after the db3 was
///   released or closed and opened again on a socket that stayed open, then
///   refused for the window, is re-sent, not listed `ambiguous`.
final class StaleWriteResendSessionHermeticTests: XCTestCase {
    typealias H = RecordLogReceiptHarness

    /// A connection that records each frame it is handed.
    final class Connection: RecordLogConnection, @unchecked Sendable {
        private let lock = NSLock()
        private var _frames: [[String: JSONValue]] = []
        var frames: [[String: JSONValue]] { lock.withLock { _frames } }
        func send(_ frame: [String: JSONValue]) { lock.withLock { _frames.append(frame) } }
        func connected() -> Bool { true }
        var networkingAllowed: Bool { true }
        var fetchesArtifacts: Bool { false }
        func fetchArtifact(_ path: String) async throws -> Data { throw RecordLogArtifactError(status: 404, path: path) }
        func clear() { lock.withLock { _frames = [] } }
        func types() -> [String] { frames.compactMap { $0["type"]?.stringValue } }
        /// Each `record.entries` frame's entries.
        func entries() -> [[JSONValue]] {
            frames.filter { $0["type"]?.stringValue == "record.entries" }.map { $0["entries"]?.arrayValue ?? [] }
        }
        func sentSeqs() -> [Int] { entries().flatMap { $0.compactMap { $0["seq"]?.wholeNumber } } }
        /// The entry sent with `seq`, the last time it was sent.
        func sent(_ seq: Int) -> JSONValue? { entries().flatMap { $0 }.last { $0["seq"]?.wholeNumber == seq } }
    }

    /// A db3's binding, its kept history, its sessions, and what it reported.
    final class Rig: @unchecked Sendable {
        let provider: SQLiteStorageProvider
        let binding: RecordLogDocumentBinding
        let connection = Connection()
        let state = RecordLogClientState()
        let synced = LockedBox(0)
        let refusals = LockedBox<[DocumentWriteRefusedEvent]>([])
        let staleWrites = LockedBox(Db3StaleWrites.resend)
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
            let staleWrites = self.staleWrites
            session = RecordLogSession(
                documentId: H.documentId, binding: binding,
                host: RecordLogSessionHost(
                    connection: { connection }, declarations: { [:] },
                    synced: { _ in synced.withValue { $0 += 1 } }, syncFailed: { _, _ in },
                    staleWrites: { staleWrites.value }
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
        let directory = NSTemporaryDirectory() + "/stale-resend-\(UUID().uuidString)"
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

    private static func opened(_ rows: [JSONValue], lsn: Int, lastSeq: Int = 0) -> [String: JSONValue] {
        var frame = H.opened(lsn: lsn, catchUp: .object([
            "mode": "inline", "rows": .array(rows), "gone": [], "lsn": .number(Double(lsn)), "upTo": .number(Double(lsn)),
        ]))
        frame["lastSeq"] = .number(Double(lastSeq))
        frame["wireVersion"] = 8
        return frame
    }

    private static func refusal(
        _ seq: Int, code: String = "DOCUMENT_OFFLINE_WINDOW_EXPIRED", scope: String = "writer", from: Int? = nil,
        records: [JSONValue] = [], current: JSONValue? = nil
    ) -> [String: JSONValue] {
        var frame: [String: JSONValue] = [
            "type": "record.refused", "seq": .number(Double(seq)), "code": .string(code), "scope": .string(scope),
            "from": .number(Double(from ?? seq)), "records": .array(records),
        ]
        if let current { frame["current"] = current }
        return frame
    }

    private static func patch(_ id: String, _ fields: [String: JSONValue], condition: JSONValue? = nil) -> RecordLogMutation {
        RecordLogMutation(model: "Note", id: id, kind: .patch, fields: fields, condition: condition)
    }

    /// Open on the rig's socket with `rows` confirmed, and go offline: what is saved next waits for the next socket.
    private func openThenLose(_ r: Rig, _ rows: [JSONValue], lsn: Int) async {
        await r.session.start()
        await r.feed(Self.opened(rows, lsn: lsn))
        await until("open") { r.synced.value == 1 }
        await r.session.disconnected()
        r.state.forgetOpenSendTimes()
    }

    /// The next socket: the open, its catch-up `rows`, and the first frame of the offline saves sent.
    private func reconnect(_ r: Rig, _ rows: [JSONValue], lsn: Int, sent: Int) async {
        let synced = r.synced.value
        await r.session.start()
        await r.feed(Self.opened(rows, lsn: lsn))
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

    // MARK: - Behavior 23

    func testAListedSavesCallThrowsStaleWriteUnresolvedWithItsSaveIdAndItsRowsRevert() async throws {
        let r = try await rig()
        await openThenLose(r, [H.row("r1", ["title": "a0"])], lsn: 1)
        let seq = try r.save(Self.patch("r1", ["title": "mine"]))
        XCTAssertEqual(try r.read("r1")?["title"], "mine")
        // Another client changed the field meanwhile.
        await reconnect(r, [H.row("r1", ["title": "theirs"])], lsn: 2, sent: 1)

        await r.feed(Self.refusal(seq))

        let error = await thrown(r, seq)
        XCTAssertEqual(error as? StaleWriteUnresolved, StaleWriteUnresolved(documentId: H.documentId, saveId: r.saveId(seq)))
        XCTAssertEqual(try r.read("r1")?["title"], "theirs")
        XCTAssertEqual(r.refusals.value.count, 0, "no db3:write-refused")
        let listed = try r.binding.store.staleConflicts()
        XCTAssertEqual(listed.map(\.saveId), [r.saveId(seq)])
        XCTAssertEqual(listed.first?.records.first?.base?["title"], "a0")
        XCTAssertEqual(listed.first?.records.first?.mine?["title"], "mine")
        XCTAssertEqual(listed.first?.records.first?.current?["title"], "theirs")
    }

    // MARK: - Behavior 24

    func testALaterSaveOnAListedRecordKeepsItsCallSuspendedAndASaveOnAnotherRecordIsReSentAndReturns() async throws {
        let r = try await rig()
        await openThenLose(r, [H.row("r1", ["title": "a0"]), H.row("r2", ["title": "b0"])], lsn: 2)
        let listed = try r.save(Self.patch("r1", ["title": "mine"]))
        let waiting = try r.save(Self.patch("r1", ["t": 2]))
        let other = try r.save(Self.patch("r2", ["title": "mine-b"]))
        await reconnect(r, [H.row("r1", ["title": "theirs"])], lsn: 3, sent: 3)

        await r.feed(Self.refusal(listed))

        let unresolved = await thrown(r, listed)
        XCTAssertTrue(unresolved is StaleWriteUnresolved)
        await until("the re-send of the save on r2") { r.connection.sent(4) != nil }
        XCTAssertEqual(r.connection.sent(4)?["m"]?["id"], "r2")
        XCTAssertEqual(r.connection.sent(4)?["m"]?["condition"], ["title": "b0"])
        XCTAssertNil(r.connection.sent(5), "nothing else is re-sent")
        await r.feed(H.results([H.result(4, "r2", ["title": "mine-b"], w: r.writer, seq: 4)]))
        await until("the save on r2 returns") { r.outcomes.value[other] != nil }
        if case .failure(let error)? = r.outcomes.value[other] { XCTFail("the save on r2 threw \(error)") }
        let suspended = try await waitsStill(r, waiting)
        XCTAssertTrue(suspended, "the save waiting behind the listed one stays suspended")
        XCTAssertNil(try r.read("r1")?["t"], "its rows are out of the view")
        XCTAssertEqual(try r.binding.store.staleConflicts().first?.waiting?.map(\.saveId), [r.saveId(waiting)])
        XCTAssertEqual(r.binding.syncState(model: "Note", id: "r1", lastSeq: waiting), .pending)
    }

    // MARK: - Behavior 27

    func testWithAReSendPendingTheOpenSendsNoEntryAheadOfOpened() async throws {
        let r = try await rig()
        await openThenLose(r, [H.row("r1", ["title": "a0"])], lsn: 1)
        let seq = try r.save(Self.patch("r1", ["title": "mine"]))
        await reconnect(r, [], lsn: 1, sent: 1)
        await r.feed(Self.refusal(seq))
        await until("the re-send") { r.connection.sent(2) != nil }
        // The socket is lost before the room answers it.
        await r.session.disconnected()
        r.state.forgetOpenSendTimes()
        r.connection.clear()

        await r.session.start()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(r.connection.types(), ["record.open"], "nothing goes ahead of record.opened")
        await r.feed(Self.opened([], lsn: 1, lastSeq: 1))
        await until("the re-send after the open") { r.connection.sent(2) != nil }
    }

    // MARK: - Behavior 30

    func testWithRefuseAStaleRefusalHandsEverySaveBackWithItsCodeAndEachCallThrowsAsBefore() async throws {
        for code in ["DOCUMENT_OFFLINE_WINDOW_EXPIRED", "DOCUMENT_EPOCH_FROZEN"] {
            let r = try await rig()
            r.staleWrites.withValue { $0 = .refuse }
            await openThenLose(r, [H.row("r1", ["title": "a0"])], lsn: 1)
            let first = try r.save(Self.patch("r1", ["title": "mine"]))
            let second = try r.save(RecordLogMutation(model: "Note", id: "r9", kind: .create, fields: ["title": "new"]))
            await reconnect(r, [], lsn: 1, sent: 2)

            await r.feed(Self.refusal(first, code: code))

            for seq in [first, second] {
                let error = await thrown(r, seq)
                XCTAssertEqual((error as? JsBaoError)?.code, JsBaoErrorCode(rawValue: code), code)
            }
            XCTAssertEqual(r.refusals.value.count, 1, code)
            XCTAssertEqual(r.refusals.value.first?.error.code, JsBaoErrorCode(rawValue: code))
            XCTAssertEqual(r.refusals.value.first?.writes?.map(\.recordId), ["r1", "r9"])
            XCTAssertEqual(try r.read("r1")?["title"], "a0")
            XCTAssertNil(try r.read("r9"))
            XCTAssertEqual(try r.binding.store.staleConflicts(), [])
            XCTAssertFalse(r.connection.sentSeqs().contains(3), "nothing is re-sent")
        }
    }

    // MARK: - Behavior 32

    func testSwitchingToRefuseHandsUndecidedReSendsBackAtTheNextOpenWithTheirCodeAndAListedSaveStays() async throws {
        let r = try await rig()
        await openThenLose(r, [H.row("r1", ["title": "a0"]), H.row("r2", ["title": "b0"])], lsn: 2)
        let listed = try r.save(Self.patch("r1", ["title": "mine"]))
        let resent = try r.save(Self.patch("r2", ["title": "mine-b"]))
        await reconnect(r, [H.row("r1", ["title": "theirs"])], lsn: 3, sent: 2)
        await r.feed(Self.refusal(listed, code: "DOCUMENT_EPOCH_FROZEN"))
        await until("the re-send") { r.connection.sent(3) != nil }
        let unresolved = await thrown(r, listed)
        XCTAssertTrue(unresolved is StaleWriteUnresolved)

        // The app switches to refuse; the socket is lost before the room answers the re-send.
        r.staleWrites.withValue { $0 = .refuse }
        await r.session.disconnected()
        r.state.forgetOpenSendTimes()
        r.connection.clear()
        await r.session.start()
        await r.feed(Self.opened([H.row("r1", ["title": "theirs"])], lsn: 3, lastSeq: 2))
        await until("the open") { r.synced.value == 3 }

        let error = await thrown(r, resent)
        XCTAssertEqual((error as? JsBaoError)?.code, .documentEpochFrozen, "the code stored with the save")
        XCTAssertEqual(r.refusals.value.map(\.error.code), [.documentEpochFrozen])
        XCTAssertEqual(r.refusals.value.first?.writes?.map(\.recordId), ["r2"])
        XCTAssertEqual(try r.read("r2")?["title"], "b0")
        await until("the re-send's number leaves as a void marker") { r.connection.sent(3) != nil }
        XCTAssertEqual(r.connection.sent(3)?["void"], true, "the re-send leaves only as a void marker")
        XCTAssertEqual(try r.binding.store.staleConflicts().map(\.saveId), [r.saveId(listed)], "the listed save stays")
    }

    // MARK: - Behaviors 16, 17 and 26: the room refuses a re-send

    /// A db3 whose offline saves were refused for the window and re-sent: answers the re-sends' numbers.
    private func reSent(_ r: Rig, rows: [JSONValue], _ saves: [RecordLogMutation]) async throws -> [Int] {
        await openThenLose(r, rows, lsn: rows.count)
        var seqs: [Int] = []
        for mutation in saves { seqs.append(try r.save(mutation)) }
        await reconnect(r, [], lsn: rows.count, sent: seqs.count)
        await r.feed(Self.refusal(seqs[0]))
        let resent = Array((seqs.count + 1)...(2 * seqs.count))
        await until("the re-sends") { resent.allSatisfy { r.connection.sent($0) != nil } }
        return seqs
    }

    func testAReSendRefusedForAUniqueConstraintIsHandedBackAndTheSavesOnOtherRecordsApply() async throws {
        let r = try await rig()
        let seqs = try await reSent(r, rows: [H.row("r1", ["title": "a0"])], [
            RecordLogMutation(model: "Note", id: "r8", kind: .create, fields: ["slug": "taken"]),
            Self.patch("r1", ["title": "mine"]),
        ])

        await r.feed(Self.refusal(3, code: "DOCUMENT_CONSTRAINT_VIOLATED", scope: "record", records: [.object(["model": "Note", "id": "r8", "from": 3])]))
        await r.feed(H.results([H.result(2, "r1", ["title": "mine"], w: r.writer, seq: 4)]))

        let error = await thrown(r, seqs[0])
        XCTAssertEqual((error as? JsBaoError)?.code, .documentConstraintViolated)
        await until("the other save returns") { r.outcomes.value[seqs[1]] != nil }
        XCTAssertEqual(r.refusals.value.map(\.error.code), [.documentConstraintViolated])
        XCTAssertEqual(r.refusals.value.first?.writes?.map(\.recordId), ["r8"])
        XCTAssertEqual(try r.read("r1")?["title"], "mine")
        XCTAssertEqual(try r.binding.store.staleConflicts(), [])
    }

    func testAReSendWhoseAppConditionOrOwnIfNotExistsFailsAtTheRoomIsHandedBack() async throws {
        let r = try await rig()
        let seqs = try await reSent(r, rows: [H.row("r1", ["title": "a0", "t": 1])], [
            Self.patch("r1", ["t": 2], condition: ["title": "x"]),
            RecordLogMutation(model: "Note", id: "r7", kind: .create, fields: ["title": "mine"], ifNotExists: true),
        ])
        XCTAssertEqual(r.connection.sent(3)?["m"]?["condition"], ["$and": [["title": "x"], ["t": ["$eqStrict": 1]]]])

        // The generated guard holds on the room's row: the app's own condition failed.
        await r.feed(Self.refusal(
            3, code: "DB3_CONDITION_NOT_MET", scope: "record", records: [.object(["model": "Note", "id": "r1", "from": 3])],
            current: ["model": "Note", "id": "r1", "row": ["id": "r1", "title": "a0", "t": 1]]
        ))
        // The create's own ifNotExists finds a live record.
        await r.feed(Self.refusal(
            4, code: "DB3_CONDITION_NOT_MET", scope: "record", records: [.object(["model": "Note", "id": "r7", "from": 4])],
            current: ["model": "Note", "id": "r7", "row": ["id": "r7", "title": "theirs"]]
        ))

        for seq in seqs {
            let error = await thrown(r, seq)
            XCTAssertEqual((error as? JsBaoError)?.code, .db3ConditionNotMet)
        }
        XCTAssertEqual(r.refusals.value.map(\.error.code), [.db3ConditionNotMet, .db3ConditionNotMet])
        XCTAssertEqual(r.refusals.value.compactMap { $0.writes?.first?.recordId }, ["r1", "r7"])
        XCTAssertEqual(try r.binding.store.staleConflicts(), [])
    }

    func testAReSendRefusedBecauseItsRecordChangedSinceItWasJudgedEntersTheListAndLaterEntriesWait() async throws {
        let r = try await rig()
        let seqs = try await reSent(r, rows: [H.row("r1", ["title": "a0"])], [
            Self.patch("r1", ["title": "mine"]),
            Self.patch("r1", ["t": 5]),
        ])

        await r.feed(Self.refusal(
            3, code: "DB3_CONDITION_NOT_MET", scope: "record", records: [.object(["model": "Note", "id": "r1", "from": 3])],
            current: ["model": "Note", "id": "r1", "row": ["id": "r1", "title": "theirs"]]
        ))

        let error = await thrown(r, seqs[0])
        XCTAssertEqual(error as? StaleWriteUnresolved, StaleWriteUnresolved(documentId: H.documentId, saveId: r.saveId(seqs[0])))
        let suspended = try await waitsStill(r, seqs[1])
        XCTAssertTrue(suspended, "the later save waits behind it")
        XCTAssertEqual(r.refusals.value.count, 0, "no db3:write-refused")
        let listed = try r.binding.store.staleConflicts()
        XCTAssertEqual(listed.map(\.saveId), [r.saveId(seqs[0])])
        XCTAssertEqual(listed.first?.records.first?.reason, .changed)
        XCTAssertEqual(listed.first?.records.first?.fields, ["title"])
        XCTAssertEqual(listed.first?.waiting?.map(\.saveId), [r.saveId(seqs[1])])
    }

    // MARK: - Behavior 58 (second half)

    func testAnIncrementFirstSentAfterAReopenOnTheSameSocketIsReSentNotAmbiguous() async throws {
        for close in [false, true] {
            let r = try await rig()
            await r.session.start()
            await r.feed(Self.opened([H.row("r1", ["t": 1])], lsn: 1))
            await until("open") { r.synced.value == 1 }
            let seq = try r.save(RecordLogMutation(model: "Note", id: "r1", kind: .increment, fields: ["t": 1]))
            await until("sent") { r.connection.sent(seq) != nil }
            // Released (or closed) and opened again on the socket that stayed open: sent again.
            if close {
                await r.session.close()
                await r.newSession()
            } else {
                await r.session.release()
            }
            await r.session.start()
            await r.feed(Self.opened([], lsn: 1))
            await until("sent again") { r.connection.sentSeqs().filter { $0 == seq }.count == 2 }
            XCTAssertEqual(try r.binding.store.sendMarks().map(\.priorThrough), [0], "the boundary did not move")

            await r.feed(Self.refusal(seq))

            await until("re-sent") { r.connection.sent(seq + 1) != nil }
            XCTAssertEqual(r.connection.sent(seq + 1)?["m"]?["kind"], "increment")
            XCTAssertEqual(try r.binding.store.staleConflicts(), [], close ? "closed" : "released")
        }
    }
}

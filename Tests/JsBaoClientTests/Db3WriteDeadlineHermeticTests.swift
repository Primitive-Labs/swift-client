import Foundation
import XCTest
@testable import JsBaoClient

/// #6679 behaviors 24 and 26, and their edge cases, in Swift — the twin of
/// js-bao's `record-log-client-write-window-6679` store suite.
///
/// - 24: a claim of the room's write window offered with the cursor at or
///   above `lsn`, the open epoch at or above `epoch` and no unanswered entry
///   below either stores `write_until = sentAt + (until - now)`, which a store
///   opened again reads; a claim below any of those positions is not taken
///   and the stored deadline stays; a claim taken replaces a later deadline.
/// - 26: a commit at or past the stored deadline throws
///   `.documentOfflineWindowExpired` with local scope and the deadline, and
///   leaves no pending entry, no view change and the same `nextSeq`.
/// - 25: the session takes a claim only from `record.opened` and
///   `record.windowed`, anchored on the device time the matching request was
///   sent, never on the reply's arrival; it asks (`record.window`) on
///   `record.epoch` and `record.windowDue` from a room that echoed wire
///   version 6, one ask at a time; it offers the connection's last claim
///   again when a catch-up completes and when its writer's entries are
///   answered. A reply to no ask of this connection, and `writesUntil` on any
///   other frame, are ignored.
/// - 27: `Db3State.offlineWrites` and the stored entry report the deadline
///   for a copy that holds one and is not live, and omit it when it is live,
///   local-only, a pending create, `gone`, or holds none.
/// - 28: by default a write to a copy that is not live and past its deadline
///   is refused before anything changes and reported as a local refusal; a
///   live copy takes it; with `.report` it applies and stays pending.
/// - 29: `.db3WriteDeadline` fires `approaching` once at the lead (24 hours
///   by default) and `expired` once at the deadline, `.db3State` when
///   `expired` turns, nothing while live, both again for a later deadline,
///   and a subscription's event stream delivers it.
/// - 30: a new client over the same store with no network reports the same
///   deadline, refuses a write past it and fires the phase it is in once.
final class Db3WriteDeadlineHermeticTests: XCTestCase {
    typealias H = RecordLogReceiptHarness

    static let hour: Int64 = 3_600_000
    static let week: Int64 = 7 * 24 * hour

    private var directories: [String] = []

    override func tearDown() async throws {
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        try await super.tearDown()
    }

    private func harness(
        provider make: (String) throws -> SQLiteStorageProvider = { SQLiteStorageProvider(path: $0) }
    ) async throws -> H.Fixture {
        let directory = NSTemporaryDirectory() + "/write-deadline-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let provider = try make(directory + "/store.sqlite")
        try await provider.initialize(namespace: "test")
        return try await H.Fixture(provider: provider, clientId: "client-a", fetches: false, timings: H.timings)
    }

    private static func result(_ l: Int, _ id: String? = nil, e: Int = 1) -> RecordLogResultItem {
        let id = id ?? "r\(l)"
        return .result(RecordLogResult(l: l, e: e, changes: [RecordLogChange(model: "Note", id: id, row: ["id": .string(id), "n": .number(Double(l))])]))
    }

    private static func create(_ id: String) -> RecordLogWrite {
        RecordLogWrite(mutations: [RecordLogMutation(model: "Note", id: id, kind: .create, fields: ["title": .string(id)])])
    }

    static func claim(until: Int64? = nil, now: Int64 = 1_000_000, lsn: Int = 3, epoch: Int = 1) -> RecordLogWriteWindowClaim {
        RecordLogWriteWindowClaim(until: until ?? now + week, now: now, lsn: lsn, epoch: epoch)
    }

    static func offer(_ claim: RecordLogWriteWindowClaim = claim(), sentAt: Int64) -> RecordLogWriteWindowOffer {
        RecordLogWriteWindowOffer(claim: claim, sentAt: sentAt)
    }

    /// A store at cursor `cursor` and open epoch `epoch`, no entry pending.
    private func caughtUp(
        _ cursor: Int, epoch: Int = 1,
        provider make: (String) throws -> SQLiteStorageProvider = { SQLiteStorageProvider(path: $0) }
    ) async throws -> (h: H.Fixture, store: RecordLogStore, writer: String) {
        let h = try await harness(provider: make)
        let store = h.binding.store
        let writer = h.binding.writer
        try store.setState(writer: writer, notice: (current: epoch, next: nil, entries: nil))
        if cursor > 0 { _ = try store.receive(writer: writer, items: (1...cursor).map { Self.result($0, e: epoch) }) }
        return (h, store, writer)
    }

    private func deadline(_ store: RecordLogStore) throws -> Int64? { try store.marks().writeUntil }

    // MARK: - Behavior 24: taking a claim (behavior 10's rules)

    func testAClaimTakenStoresSentAtPlusTheTimeItPromisesInTheDevicesClock() async throws {
        let (_, store, writer) = try await caughtUp(3)
        XCTAssertNil(try deadline(store))
        // The device's clock is three hours ahead of the room's.
        let sentAt: Int64 = 1_000_000 + 3 * Self.hour
        try store.setState(writer: writer, writeWindow: Self.offer(sentAt: sentAt))
        XCTAssertEqual(try deadline(store), sentAt + Self.week)
        XCTAssertEqual(try store.storedState().writeUntil, sentAt + Self.week)
    }

    func testADeviceClockThreeHoursBehindGivesTheDeadlineInTheDevicesClock() async throws {
        let (_, store, writer) = try await caughtUp(3)
        let sentAt: Int64 = 1_000_000 - 3 * Self.hour
        try store.setState(writer: writer, writeWindow: Self.offer(sentAt: sentAt))
        XCTAssertEqual(try deadline(store), sentAt + Self.week)
    }

    func testAClaimIsTakenWithTheCursorAndTheOpenEpochAboveItsPositions() async throws {
        let (_, store, writer) = try await caughtUp(5, epoch: 3)
        try store.setState(writer: writer, writeWindow: Self.offer(Self.claim(lsn: 3, epoch: 2), sentAt: 2_000))
        XCTAssertEqual(try deadline(store), 2_000 + Self.week)
    }

    func testAStoreOpenedAgainAndAnotherClientOfTheStoreReadTheDeadline() async throws {
        let (h, store, writer) = try await caughtUp(3)
        try store.setState(writer: writer, writeWindow: Self.offer(sentAt: 5_000))
        let reopened = RecordLogStore(host: h.provider, documentId: H.documentId, clientId: "client-a")
        try reopened.initialize()
        XCTAssertEqual(try reopened.marks().writeUntil, 5_000 + Self.week)
        XCTAssertEqual(try reopened.storedState().writeUntil, 5_000 + Self.week)
        let other = RecordLogStore(host: h.provider, documentId: H.documentId, clientId: "client-b")
        try other.initialize()
        XCTAssertEqual(try other.marks().writeUntil, 5_000 + Self.week)
    }

    func testAStoreFromTheVersionBeforeMigratesAndHoldsNoDeadlineUntilAClaimIsTaken() async throws {
        let (h, _, writer) = try await caughtUp(3)
        XCTAssertGreaterThanOrEqual(RecordLogSchema.storageVersion, 13)
        try h.provider.withRecordLogConnection { connection in
            let present = try connection.query("SELECT name FROM pragma_table_info('record_log_state')").compactMap { $0["name"].stringValue }
            if present.contains("write_until") { try connection.executeScript("ALTER TABLE record_log_state DROP COLUMN write_until") }
            try connection.executeScript("UPDATE record_log_meta SET value = '12' WHERE key = 'storage_version'")
        }
        let reopened = RecordLogStore(host: h.provider, documentId: H.documentId, clientId: "client-a")
        try reopened.initialize()
        let version = try h.provider.withRecordLogConnection { connection in
            try connection.query("SELECT value FROM record_log_meta WHERE key = 'storage_version'").first?["value"].stringValue
        }
        XCTAssertEqual(version, String(RecordLogSchema.storageVersion))
        XCTAssertNil(try reopened.marks().writeUntil)
        try reopened.setState(writer: writer, writeWindow: Self.offer(sentAt: 9))
        XCTAssertEqual(try reopened.marks().writeUntil, 9 + Self.week)
        XCTAssertEqual(try reopened.marks().cursor, 3)
    }

    func testTheMemoryTablesTakeAClaimAsTheStoreDoes() throws {
        let memory = RecordLogMemoryTables()
        let rules = RecordLogRules(tables: memory, writer: "w")
        for l in 1...3 { _ = try rules.receive(Self.result(l)) }
        XCTAssertTrue(try rules.noteWriteWindow(Self.offer(sentAt: 7)))
        XCTAssertEqual(memory.writeUntil(), 7 + Self.week)
        XCTAssertFalse(try rules.noteWriteWindow(Self.offer(Self.claim(lsn: 4), sentAt: 8)))
        XCTAssertEqual(memory.writeUntil(), 7 + Self.week)
    }

    // MARK: - Behavior 24: a claim not taken (behavior 11's rules, edge cases)

    func testTheStoredDeadlineStaysWhenTheCursorIsBelowLsn() async throws {
        let (_, store, writer) = try await caughtUp(3)
        try store.setState(writer: writer, writeWindow: Self.offer(Self.claim(lsn: 3), sentAt: 1_000))
        try store.setState(writer: writer, writeWindow: Self.offer(Self.claim(lsn: 4), sentAt: 9_000))
        XCTAssertEqual(try deadline(store), 1_000 + Self.week)
    }

    func testTheStoredDeadlineStaysWhenTheOpenEpochIsBelowTheClaimsEpoch() async throws {
        let (_, store, writer) = try await caughtUp(3, epoch: 1)
        try store.setState(writer: writer, writeWindow: Self.offer(Self.claim(epoch: 1), sentAt: 1_000))
        try store.setState(writer: writer, writeWindow: Self.offer(Self.claim(epoch: 2), sentAt: 9_000))
        XCTAssertEqual(try deadline(store), 1_000 + Self.week)
    }

    func testAnUnansweredEntryWithALowerKKeepsTheDeadlineUntilItIsAnswered() async throws {
        let (_, store, writer) = try await caughtUp(1)
        try store.setState(writer: writer, writeWindow: Self.offer(Self.claim(lsn: 1), sentAt: 1_000))
        // Written at cursor 1; then the cursor moves to 3 with the entry unanswered.
        let written = try store.commitEntries(writer: writer, writes: [Self.create("mine")]).entries[0]
        _ = try store.receive(writer: writer, items: [Self.result(2), Self.result(3)])
        try store.setState(writer: writer, writeWindow: Self.offer(Self.claim(lsn: 3), sentAt: 9_000))
        XCTAssertEqual(try deadline(store), 1_000 + Self.week)
        // The room accepts it: answered, the next offer is taken.
        _ = try store.receive(writer: writer, items: [.result(RecordLogResult(
            l: 4, e: 1, changes: [RecordLogChange(model: "Note", id: "mine", row: ["id": "mine", "title": "mine"])], w: writer, seq: written.seq
        ))])
        try store.setState(writer: writer, writeWindow: Self.offer(Self.claim(lsn: 3), sentAt: 9_000))
        XCTAssertEqual(try deadline(store), 9_000 + Self.week)
    }

    func testAnUnansweredEntryWithALowerEKeepsAClaimFromBeingTaken() async throws {
        let (_, store, writer) = try await caughtUp(3, epoch: 1)
        _ = try store.commitEntries(writer: writer, writes: [Self.create("mine")])
        try store.setState(writer: writer, notice: (current: 2, next: nil, entries: nil))
        try store.setState(writer: writer, writeWindow: Self.offer(Self.claim(lsn: 3, epoch: 2), sentAt: 9_000))
        XCTAssertNil(try deadline(store))
    }

    func testAnOrphansUnansweredEntryAtALowerKKeepsAClaimFromBeingTaken() async throws {
        let h = try await harness()
        let earlier = RecordLogStore(host: h.provider, documentId: H.documentId, clientId: "client-old")
        try earlier.initialize()
        let orphan = try earlier.mintWriter()
        _ = try earlier.commitEntries(writer: orphan, writes: [Self.create("orphaned")])
        try earlier.flush()
        let store = h.binding.store
        let writer = h.binding.writer
        _ = try store.receive(writer: writer, items: [Self.result(1), Self.result(2), Self.result(3)])
        try store.setState(writer: writer, writeWindow: Self.offer(Self.claim(lsn: 3), sentAt: 9_000))
        XCTAssertNil(try deadline(store))
    }

    func testAClaimWhoseFieldsAreMissingOrNotWholeNumbersIsIgnored() async throws {
        let (_, store, writer) = try await caughtUp(3)
        try store.setState(writer: writer, writeWindow: Self.offer(sentAt: 1_000))
        let bad: [JSONValue] = [
            ["now": 1, "lsn": 0, "epoch": 1],
            ["until": 1.5, "now": 1, "lsn": 0, "epoch": 1],
            ["until": 10, "now": "1", "lsn": 0, "epoch": 1],
            ["until": 10, "now": 1, "lsn": -1, "epoch": 1],
            ["until": 10, "now": 1, "lsn": 0],
            ["until": 1, "now": 1, "lsn": 0, "epoch": 1],
            .null,
        ]
        for value in bad { XCTAssertNil(RecordLogWriteWindowClaim(json: value), "\(value)") }
        XCTAssertEqual(
            RecordLogWriteWindowClaim(json: ["until": 10, "now": 1, "lsn": 0, "epoch": 1]),
            RecordLogWriteWindowClaim(until: 10, now: 1, lsn: 0, epoch: 1)
        )
        // A claim built past the parser is still judged: it promises nothing, or names a negative position.
        try store.setState(writer: writer, writeWindow: Self.offer(Self.claim(until: 1_000_000, now: 1_000_000), sentAt: 9_000))
        try store.setState(writer: writer, writeWindow: Self.offer(Self.claim(lsn: -1), sentAt: 9_000))
        XCTAssertEqual(try deadline(store), 1_000 + Self.week)
    }

    // MARK: - Behavior 24: an earlier claim replaces a later deadline (behavior 12)

    func testAClaimTakenReplacesALaterStoredDeadlineWithItsEarlierOne() async throws {
        let (_, store, writer) = try await caughtUp(3)
        try store.setState(writer: writer, writeWindow: Self.offer(sentAt: 50_000))
        try store.setState(writer: writer, writeWindow: Self.offer(Self.claim(until: 1_000_000 + 24 * Self.hour), sentAt: 50_000))
        XCTAssertEqual(try deadline(store), 50_000 + 24 * Self.hour)
    }

    // MARK: - Edge case: a full replacement clears the deadline

    func testAFullReplacementClearsTheDeadlineUntilTheNextClaimIsTaken() async throws {
        let (_, store, writer) = try await caughtUp(3)
        try store.setState(writer: writer, writeWindow: Self.offer(sentAt: 1_000))
        try store.beginCatchUp(writer: writer, full: true)
        XCTAssertNil(try deadline(store))
        _ = try store.completeCatchUp(writer: writer, lsn: 6)
        XCTAssertNil(try deadline(store))
        try store.setState(writer: writer, writeWindow: Self.offer(Self.claim(lsn: 6), sentAt: 2_000))
        XCTAssertEqual(try deadline(store), 2_000 + Self.week)
    }

    // MARK: - Behavior 26: refusing a commit past the deadline

    private func withDeadline() async throws -> (h: H.Fixture, store: RecordLogStore, writer: String, at: Int64) {
        let (h, store, writer) = try await caughtUp(3)
        try store.setState(writer: writer, writeWindow: Self.offer(sentAt: 0))
        XCTAssertEqual(try deadline(store), Self.week)
        return (h, store, writer, Self.week)
    }

    private func viewIds(_ h: H.Fixture) throws -> [String] {
        try h.provider.withRecordLogConnection { connection in
            try connection.query("SELECT _id FROM record_log_view WHERE doc_id = '\(H.documentId)' ORDER BY _id").compactMap { $0["_id"].stringValue }
        }
    }

    func testACommitAtOrPastTheDeadlineIsRefusedWholeAndLeavesNothing() async throws {
        for after: Int64 in [0, 1] {
            let (h, store, writer, at) = try await withDeadline()
            let before = try store.marks()
            let view = try viewIds(h)
            var caught: Error?
            do {
                _ = try store.commitEntries(writer: writer, writes: [Self.create("late"), Self.create("later")], windowAt: at + after)
            } catch {
                caught = error
            }
            try store.flush()
            let refused = try XCTUnwrap(caught as? JsBaoError, "\(String(describing: caught))")
            XCTAssertEqual(refused.code, .documentOfflineWindowExpired)
            XCTAssertEqual(refused.details?["scope"], "local")
            XCTAssertEqual(refused.details?["deadline"], .number(Double(at)))
            XCTAssertEqual(refused.details?["documentId"], .string(H.documentId))
            let marks = try store.marks()
            XCTAssertEqual(marks.nextSeq, before.nextSeq)
            XCTAssertEqual(marks.pending, 0)
            let pendingRows = try h.provider.withRecordLogConnection { connection in
                try connection.query("SELECT COUNT(*) AS n FROM record_log_pending WHERE doc_id = '\(H.documentId)'").first?["n"].intValue
            }
            XCTAssertEqual(pendingRows, 0)
            XCTAssertEqual(try viewIds(h), view)
        }
    }

    func testACommitBeforeTheDeadlineOrWithNoWindowAtCommits() async throws {
        let (_, store, writer, at) = try await withDeadline()
        _ = try store.commitEntries(writer: writer, writes: [Self.create("early")], windowAt: at - 1)
        _ = try store.commitEntries(writer: writer, writes: [Self.create("unchecked")])
        try store.flush()
        XCTAssertEqual(try store.marks().pending, 2)
    }

    func testACommitWithNoStoredDeadlineCommits() async throws {
        let (_, store, writer) = try await caughtUp(3)
        _ = try store.commitEntries(writer: writer, writes: [Self.create("free")], windowAt: Int64.max)
        try store.flush()
        XCTAssertEqual(try store.marks().pending, 1)
    }

    // MARK: - Behavior 25: the session (behaviors 13 to 15, edge cases)

    static let minute: Int64 = 60_000

    private func until(
        _ what: String, timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line,
        _ condition: () async throws -> Bool
    ) async rethrows {
        let limit = Date().addingTimeInterval(timeout)
        while Date() < limit {
            if try await condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("timed out waiting for: \(what)", file: file, line: line)
    }

    /// A room claim computed at room time `roomNow`, promising a week.
    static func roomClaim(_ roomNow: Int64, until: Int64? = nil, lsn: Int = 0, epoch: Int = 1) -> JSONValue {
        .object([
            "until": .number(Double(until ?? roomNow + week)), "now": .number(Double(roomNow)),
            "lsn": .number(Double(lsn)), "epoch": .number(Double(epoch)),
        ])
    }

    /// A `record.opened` from a room at wire version `wire` (none when `nil`), with `writesUntil` when given.
    static func opened(wire: Int? = 6, writesUntil: JSONValue? = nil, lsn: Int = 0, catchUp: JSONValue? = nil) -> [String: JSONValue] {
        var frame = H.opened(lsn: lsn, catchUp: catchUp)
        if let wire { frame["wireVersion"] = .number(Double(wire)) }
        if let writesUntil { frame["writesUntil"] = writesUntil }
        return frame
    }

    /// Opened on a wire-6 room whose clock reads `roomNow`: the open sent at `sentAt`, its reply heard at `receivedAt`.
    private func openedLive(_ h: H.Fixture, sentAt: Int64, receivedAt: Int64, roomNow: Int64 = 50_000_000) async {
        h.clock.value = sentAt
        await h.session.start()
        h.clock.value = receivedAt
        await h.feed(Self.opened(writesUntil: Self.roomClaim(roomNow)))
    }

    private func asks(_ h: H.Fixture) -> [Int] { h.of("record.window").compactMap { $0["ask"]?.wholeNumber } }

    func testRecordOpenedsClaimIsAnchoredOnTheOpensSendTimeHoweverLateTheReplyArrives() async throws {
        // An immediate reply, one 30 minutes after its request, and one after
        // the device clock advanced two hours with the app suspended.
        for delay in [0, 30 * Self.minute, 2 * Self.hour] {
            let h = try await harness()
            await openedLive(h, sentAt: 1_000_000, receivedAt: 1_000_000 + delay)
            XCTAssertEqual(h.of("record.open").count, 1)
            XCTAssertEqual(h.marks.writeUntil, 1_000_000 + Self.week, "a reply \(delay) ms late")
        }
    }

    func testRecordWindowedsClaimIsAnchoredOnTheMatchingAsksSendTime() async throws {
        for delay in [0, 30 * Self.minute, 2 * Self.hour] {
            let h = try await harness()
            await openedLive(h, sentAt: 1_000, receivedAt: 1_000)
            h.clock.value = 5 * Self.hour
            await h.feed(["type": "record.windowDue"])
            let ask = try XCTUnwrap(h.of("record.window").first)
            XCTAssertEqual(ask["documentId"], .string(H.documentId))
            let number = try XCTUnwrap(ask["ask"]?.wholeNumber)
            XCTAssertGreaterThan(number, 0)
            h.clock.value = 5 * Self.hour + delay
            await h.feed(["type": "record.windowed", "ask": .number(Double(number)), "writesUntil": Self.roomClaim(90_000_000)])
            XCTAssertEqual(h.marks.writeUntil, 5 * Self.hour + Self.week, "a reply \(delay) ms late")
        }
    }

    func testTheSessionAsksOnceOnRecordEpochAndRecordWindowDueAndNotWhileAnAskIsUnanswered() async throws {
        let h = try await harness()
        await openedLive(h, sentAt: 1_000, receivedAt: 1_000)
        await h.feed(["type": "record.epoch", "current": 2, "next": 3])
        XCTAssertEqual(asks(h).count, 1)
        await h.feed(["type": "record.epoch", "current": 3, "next": 4])
        await h.feed(["type": "record.windowDue"])
        XCTAssertEqual(asks(h).count, 1)
        let first = try XCTUnwrap(asks(h).first)
        await h.feed(["type": "record.windowed", "ask": .number(Double(first)), "writesUntil": Self.roomClaim(1_000, epoch: 3)])
        await h.feed(["type": "record.windowDue"])
        XCTAssertEqual(asks(h).count, 2)
        XCTAssertNotEqual(asks(h).last, first)
    }

    func testTheSessionAsksNothingOfARoomThatEchoedFiveOrNoWireVersion() async throws {
        for wire in [5, nil] as [Int?] {
            let h = try await harness()
            await h.session.start()
            await h.feed(Self.opened(wire: wire))
            await h.feed(["type": "record.epoch", "current": 2, "next": 3])
            await h.feed(["type": "record.windowDue"])
            XCTAssertEqual(asks(h), [], "a room at \(String(describing: wire))")
        }
    }

    func testAnErrorAnsweringRecordWindowLetsTheNextPromptAskAgain() async throws {
        let h = try await harness()
        await openedLive(h, sentAt: 1_000, receivedAt: 1_000)
        await h.feed(["type": "record.windowDue"])
        let first = asks(h)
        XCTAssertEqual(first.count, 1)
        await h.feed(["type": "error", "code": "DOCUMENT_NOT_OPEN", "messageType": "record.window", "message": "not open"])
        await h.feed(["type": "record.windowDue"])
        XCTAssertEqual(asks(h).count, 2)
    }

    func testRecordOpenedsClaimIsTakenWhenItsCatchUpCompletesWithTheOpensSendTime() async throws {
        let h = try await harness()
        h.clock.value = 1_000
        await h.session.start()
        h.clock.value = 1_000 + 20 * Self.minute
        await h.feed(Self.opened(
            writesUntil: Self.roomClaim(7_000_000, lsn: 2), lsn: 2, catchUp: .object(["mode": "paged", "cursor": 0, "upTo": 2])
        ))
        // The cursor is below the claim's lsn while the catch-up runs.
        XCTAssertNil(h.marks.writeUntil)
        await until("the catch-up's start") { !h.of("record.catchUp").isEmpty }
        h.clock.value = 1_000 + 3 * Self.hour
        var page = H.page(rows: [H.row("a")], lsn: 2)
        if let stream = h.of("record.catchUp").first?["stream"] { page["stream"] = stream }
        await h.feed(page)
        await until("caught up") { h.synced.value == 1 }
        XCTAssertEqual(h.marks.cursor, 2)
        XCTAssertEqual(h.marks.writeUntil, 1_000 + Self.week)
    }

    func testTheClaimIsTakenOnceTheWritersUnansweredEntriesAreAnswered() async throws {
        let h = try await harness()
        let seq = try h.save("mine", ["title": "mine"])
        let writer = h.binding.writer
        h.clock.value = 1_000
        await h.session.start()
        h.clock.value = 2_000
        await h.feed(Self.opened(
            writesUntil: Self.roomClaim(7_000_000, lsn: 2), lsn: 2,
            catchUp: .object(["mode": "inline", "rows": [H.row("a")], "gone": [], "lsn": 2, "upTo": 2])
        ))
        await until("open") { h.synced.value == 1 }
        XCTAssertEqual(h.marks.cursor, 2)
        // The entry was written at cursor 0: the claim waits for its answer.
        XCTAssertNil(h.marks.writeUntil)
        h.clock.value = 9 * Self.hour
        await h.feed(H.results([H.result(3, "mine", ["title": "mine"], w: writer, seq: seq)]))
        XCTAssertEqual(h.marks.pending, 0)
        XCTAssertEqual(h.marks.writeUntil, 1_000 + Self.week)
    }

    func testARecordWindowedAnsweringNoAskOfThisConnectionIsIgnored() async throws {
        let h = try await harness()
        await openedLive(h, sentAt: 1_000, receivedAt: 1_000)
        let first = 1_000 + Self.week
        XCTAssertEqual(h.marks.writeUntil, first)
        // Never sent.
        await h.feed(["type": "record.windowed", "ask": 999, "writesUntil": Self.roomClaim(1_000, until: 1_000 + 2 * Self.week)])
        XCTAssertEqual(h.marks.writeUntil, first)
        // Answered already.
        h.clock.value = 2_000
        await h.feed(["type": "record.windowDue"])
        let ask = try XCTUnwrap(asks(h).first)
        await h.feed(["type": "record.windowed", "ask": .number(Double(ask)), "writesUntil": Self.roomClaim(2_000)])
        XCTAssertEqual(h.marks.writeUntil, 2_000 + Self.week)
        await h.feed(["type": "record.windowed", "ask": .number(Double(ask)), "writesUntil": Self.roomClaim(2_000, until: 2_000 + 2 * Self.week)])
        XCTAssertEqual(h.marks.writeUntil, 2_000 + Self.week)
        // Sent on an earlier connection.
        h.clock.value = 3_000
        await h.feed(["type": "record.windowDue"])
        let earlier = try XCTUnwrap(asks(h).last)
        XCTAssertNotEqual(earlier, ask)
        await h.session.disconnected()
        h.clock.value = 4_000
        await h.session.start()
        await h.feed(Self.opened())
        await h.feed(["type": "record.windowed", "ask": .number(Double(earlier)), "writesUntil": Self.roomClaim(4_000, until: 4_000 + 2 * Self.week)])
        XCTAssertEqual(h.marks.writeUntil, 2_000 + Self.week)
    }

    func testWritesUntilOnAnyFrameOtherThanTheTwoRepliesIsIgnored() async throws {
        let h = try await harness()
        await h.session.start()
        await h.feed(Self.opened())
        XCTAssertNil(h.marks.writeUntil)
        let value = Self.roomClaim(1_000)
        await h.feed(["type": "record.epoch", "current": 1, "next": 2, "writesUntil": value])
        await h.feed(["type": "record.windowDue", "writesUntil": value])
        var results = H.results([H.result(1, "r1")])
        results["writesUntil"] = value
        await h.feed(results)
        XCTAssertEqual(h.marks.cursor, 1)
        XCTAssertNil(h.marks.writeUntil)
    }

    func testAReplyWithNoWritesUntilKeepsTheStoredDeadline() async throws {
        // A room whose rotation alarm is overdue past the window sends no value.
        let h = try await harness()
        await openedLive(h, sentAt: 1_000, receivedAt: 1_000)
        h.clock.value = 2_000
        await h.feed(["type": "record.windowDue"])
        let ask = try XCTUnwrap(asks(h).first)
        await h.feed(["type": "record.windowed", "ask": .number(Double(ask))])
        XCTAssertEqual(h.marks.writeUntil, 1_000 + Self.week)
        await h.session.disconnected()
        await h.session.start()
        await h.feed(Self.opened())
        XCTAssertEqual(h.marks.writeUntil, 1_000 + Self.week)
    }

    /// Code review CSO-6679-003: the first open goes unanswered, the
    /// conversation stops without a socket loss (`stop`) and opens again 30
    /// minutes later; the first open's reply, computed by the room just after
    /// the first request, arrives then. It is anchored on the first open's
    /// send time, and the second open's reply, which cannot be matched to a
    /// send time any more, is ignored.
    private func delayedFirstReply(_ stop: (H.Fixture) async -> Void) async throws -> H.Fixture {
        let first: Int64 = 1_000_000
        let h = try await harness()
        h.clock.value = first
        await h.session.start()
        h.clock.value = first + 30 * Self.minute
        await stop(h)
        await until("the second open") { h.of("record.open").count == 2 }
        h.clock.value = first + 31 * Self.minute
        await h.feed(Self.opened(writesUntil: Self.roomClaim(50_000_000)))
        await h.feed(Self.opened(writesUntil: Self.roomClaim(60_000_000)))
        XCTAssertEqual(h.marks.writeUntil, first + Self.week)
        return h
    }

    func testADelayedRecordOpenedAfterAReleaseAndANewSubscriptionIsAnchoredOnTheFirstOpen() async throws {
        _ = try await delayedFirstReply { h in
            await h.session.release()
            await h.session.start()
        }
    }

    func testADelayedRecordOpenedAfterARestartIsAnchoredOnTheFirstOpen() async throws {
        _ = try await delayedFirstReply { h in await h.session.restart() }
    }

    func testASocketLossForgetsTheUnansweredOpensSendTime() async throws {
        let h = try await harness()
        h.clock.value = 1_000_000
        await h.session.start()
        await h.session.disconnected()
        h.clock.value = 1_000_000 + 30 * Self.minute
        await h.session.start()
        await h.feed(Self.opened(writesUntil: Self.roomClaim(50_000_000)))
        XCTAssertEqual(h.marks.writeUntil, 1_000_000 + 30 * Self.minute + Self.week)
    }

    /// Code review CSO-6679-004: a claim taken from `record.opened` before a
    /// full replacement cleared the deadline is taken again, with the open's
    /// send time, once the replacement completes.
    func testAClaimAFullReplacementClearedIsTakenAgainWhenTheCatchUpCompletes() async throws {
        let h = try await harness()
        h.clock.value = 1_000
        await h.session.start()
        h.clock.value = 1_000 + 20 * Self.minute
        await h.feed(Self.opened(
            writesUntil: Self.roomClaim(7_000_000), lsn: 2,
            catchUp: .object(["mode": "full", "rows": [H.row("a")], "gone": [], "lsn": 2, "upTo": 2])
        ))
        await until("caught up") { h.synced.value == 1 }
        XCTAssertEqual(h.marks.cursor, 2)
        XCTAssertEqual(h.marks.writeUntil, 1_000 + Self.week)
    }

    func testTheSessionDeclaresWireVersionSix() async throws {
        XCTAssertGreaterThanOrEqual(recordLogWireVersion, 6)
        let h = try await harness()
        await h.session.start()
        XCTAssertEqual(h.of("record.open").first?["wireVersion"], .number(Double(recordLogWireVersion)))
    }

    // MARK: - Behaviors 27 and 29: the lifecycle

    typealias World = Db3LifecycleHermeticTests.World
    static let db3 = "01JD6679DEAD11NE11FECYC1EX"

    static func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    static func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }

    /// A lifecycle over a world whose copy holds the deadline `writeUntil` (none when `nil`).
    private func lifecycle(
        writeUntil: Int64?, lead: TimeInterval? = nil, configure: (inout Db3LifecycleDeps, World) -> Void = { _, _ in }
    ) -> (Db3Lifecycle, World) {
        let world = World()
        world.with { $0.stored?.writeUntil = writeUntil }
        var deps = world.deps()
        deps.storedIds = { [world] in world.with { $0.stored == nil ? [] : [Self.db3] } }
        if let lead { deps.writeDeadlineLead = { lead } }
        configure(&deps, world)
        return (Db3Lifecycle(deps: deps), world)
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 5, _ check: () async throws -> Bool) async throws {
        let limit = Date().addingTimeInterval(timeout)
        while Date() < limit {
            if try await check() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("timed out waiting for: \(what)")
    }

    private func deadlines(_ world: World) -> [Db3WriteDeadlineEvent] { world.events(Db3WriteDeadlineEvent.self) }

    func testTheStateAndTheStoredEntryReportTheDeadlineOfACopyThatIsNotLive() async throws {
        let until = Self.nowMs() + 3 * Self.hour
        let (lifecycle, _) = lifecycle(writeUntil: until)
        let expected = Db3OfflineWrites(deadline: Self.date(until), expired: false)
        let awaited1 = try await lifecycle.state(Self.db3).offlineWrites
        XCTAssertEqual(awaited1, expected)
        let listed = try await lifecycle.stored()
        let entry = try XCTUnwrap(listed.first { $0.id == Self.db3 })
        XCTAssertEqual(entry.offlineWrites, expected)
    }

    func testTheStateReportsExpiredAtAndPastTheDeadline() async throws {
        let until = Self.nowMs() - 1
        let (lifecycle, _) = lifecycle(writeUntil: until)
        let awaited2 = try await lifecycle.state(Self.db3).offlineWrites
        XCTAssertEqual(awaited2, Db3OfflineWrites(deadline: Self.date(until), expired: true))
    }

    func testTheDeadlineIsAbsentWhileTheCopyIsLiveAndBackOnceItStopsBeingLive() async throws {
        let until = Self.nowMs() + 3 * Self.hour
        let (lifecycle, world) = lifecycle(writeUntil: until)
        let handle = try lifecycle.subscribe(Self.db3, options: Db3SubscribeOptions(readyTimeout: .infinity))
        try await waitUntil("the open") { world.with { $0.opens } == [Self.db3] }
        lifecycle.statusChanged(Self.db3, RecordLogSessionStatus(phase: .live))
        try await waitUntil("live") { handle.state.phase == .live }
        let awaited3 = try await lifecycle.state(Self.db3).offlineWrites
        XCTAssertNil(awaited3)
        let awaited4 = try await lifecycle.stored().first { $0.id == Self.db3 }?.offlineWrites
        XCTAssertNil(awaited4)
        XCTAssertNil(handle.state.offlineWrites)
        // The socket drops: the copy is no longer kept current.
        world.with { $0.socket = false }
        lifecycle.statusChanged(Self.db3, RecordLogSessionStatus(phase: .idle))
        try await waitUntil("not live") { handle.state.phase != .live }
        let awaited5 = try await lifecycle.state(Self.db3).offlineWrites?.deadline
        XCTAssertEqual(awaited5, Self.date(until))
        handle.dispose()
    }

    func testTheDeadlineIsAbsentOnALocalOnlyCopyAPendingCreateAndACopyWithNone() async throws {
        let until = Self.nowMs() + 3 * Self.hour
        let (local, _) = lifecycle(writeUntil: until) { _, world in world.with { $0.stored?.localOnly = true } }
        let awaited6 = try await local.state(Self.db3).offlineWrites
        XCTAssertNil(awaited6)
        let (pending, _) = lifecycle(writeUntil: until) { deps, _ in deps.isPendingCreate = { _ in true } }
        let awaited7 = try await pending.state(Self.db3).offlineWrites
        XCTAssertNil(awaited7)
        let (none, _) = lifecycle(writeUntil: nil)
        let awaited8 = try await none.state(Self.db3).offlineWrites
        XCTAssertNil(awaited8)
        let awaited9 = try await none.stored().first { $0.id == Self.db3 }?.offlineWrites
        XCTAssertNil(awaited9)
    }

    func testTheDeadlineIsAbsentOnAGoneCopy() async throws {
        let until = Self.nowMs() + 3 * Self.hour
        let (lifecycle, world) = lifecycle(writeUntil: until)
        let handle = try lifecycle.subscribe(Self.db3, options: Db3SubscribeOptions(readyTimeout: .infinity))
        try await waitUntil("the open") { world.with { $0.opens } == [Self.db3] }
        world.with { $0.marks?.permission = RecordLogPermission.refused }
        lifecycle.syncFailed(Self.db3, "ACCESS_DENIED")
        try await waitUntil("gone") { handle.state.phase == .gone }
        let awaited10 = try await lifecycle.state(Self.db3).offlineWrites
        XCTAssertNil(awaited10)
        XCTAssertNil(handle.state.offlineWrites)
        handle.dispose()
    }

    func testApproachingFiresOnceAtTheDefaultLeadAndExpiredOnceAtTheDeadline() async throws {
        // Inside the default 24-hour lead from the start.
        let until = Self.nowMs() + 600
        let (lifecycle, world) = lifecycle(writeUntil: until)
        _ = try await lifecycle.state(Self.db3)
        XCTAssertEqual(deadlines(world), [Db3WriteDeadlineEvent(id: Self.db3, deadline: Self.date(until), phase: .approaching)])
        _ = try await lifecycle.state(Self.db3)
        XCTAssertEqual(deadlines(world).count, 1, "once")
        try await waitUntil("expired") { self.deadlines(world).count == 2 }
        XCTAssertEqual(deadlines(world).last, Db3WriteDeadlineEvent(id: Self.db3, deadline: Self.date(until), phase: .expired))
        // `.db3State` told the turn.
        XCTAssertEqual(world.states(Self.db3).last?.offlineWrites?.expired, true)
        _ = try await lifecycle.state(Self.db3)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(deadlines(world).count, 2, "nothing more")
    }

    func testApproachingWaitsForTheLeadTheClientWasGiven() async throws {
        let until = Self.nowMs() + 1_200
        let (lifecycle, world) = lifecycle(writeUntil: until, lead: 0.6)
        _ = try await lifecycle.state(Self.db3)
        XCTAssertEqual(deadlines(world), [], "outside the lead")
        try await waitUntil("approaching") { !self.deadlines(world).isEmpty }
        XCTAssertEqual(deadlines(world).first?.phase, .approaching)
        XCTAssertLessThanOrEqual(Double(until - Self.nowMs()), 650, "at the lead")
        try await waitUntil("expired") { self.deadlines(world).count == 2 }
    }

    func testNothingFiresWhileTheCopyIsLive() async throws {
        let until = Self.nowMs() - 1
        let (lifecycle, world) = lifecycle(writeUntil: until)
        let handle = try lifecycle.subscribe(Self.db3, options: Db3SubscribeOptions(readyTimeout: .infinity))
        try await waitUntil("the open") { world.with { $0.opens } == [Self.db3] }
        lifecycle.statusChanged(Self.db3, RecordLogSessionStatus(phase: .live))
        try await waitUntil("live") { handle.state.phase == .live }
        world.with { $0.emitted.removeAll() }
        _ = try await lifecycle.state(Self.db3)
        _ = try await lifecycle.stored()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(deadlines(world), [])
        handle.dispose()
    }

    func testALaterDeadlineArmsBothAgainAndASubscriptionsStreamDeliversThem() async throws {
        let first = Self.nowMs() - 1
        let (lifecycle, world) = lifecycle(writeUntil: first)
        world.with { $0.socket = false }
        let handle = try lifecycle.subscribe(Self.db3, options: Db3SubscribeOptions(readyTimeout: .infinity))
        let heard = LockedBox<[Db3WriteDeadlineEvent]>([])
        let observation = handle.observe { event in
            if case .writeDeadline(let deadline) = event { heard.withValue { $0.append(deadline) } }
        }
        defer { observation.cancel() }
        _ = try await lifecycle.state(Self.db3)
        try await waitUntil("expired") { self.deadlines(world).contains { $0.phase == .expired } }
        XCTAssertEqual(deadlines(world).map(\.phase), [.expired], "past it when first told: expired only")
        // The event reaches the client before the subscription.
        try await waitUntil("expired on the stream") { heard.value.count == 1 }
        // A read the subscribe started may still hold this deadline, and would
        // tell it after the new one. The lifecycle re-reads a db3 one read at a
        // time, so once a state with no deadline is told, each read before it
        // is done; that state itself announces nothing.
        world.with { $0.stored?.writeUntil = nil }
        lifecycle.statusChanged(Self.db3, RecordLogSessionStatus(phase: .idle))
        try await waitUntil("the reads holding the first deadline to finish") {
            world.states(Self.db3).last.map { $0.offlineWrites == nil } ?? false
        }
        let later = Self.nowMs() + 3 * Self.hour
        world.with { $0.stored?.writeUntil = later }
        _ = try await lifecycle.state(Self.db3)
        try await waitUntil("approaching") { self.deadlines(world).count >= 2 }
        XCTAssertEqual(deadlines(world).map(\.phase), [.expired, .approaching])
        XCTAssertEqual(deadlines(world).last?.deadline, Self.date(later))
        try await waitUntil("the stream") { heard.value.count == 2 }
        XCTAssertEqual(heard.value, deadlines(world))
        handle.dispose()
    }

    func testACopyPastItsDeadlineAtStartFiresExpiredOnceAndANewLifecycleFiresItOnceAgain() async throws {
        let until = Self.nowMs() - 1
        let (lifecycle, world) = lifecycle(writeUntil: until)
        await lifecycle.bindStored()
        try await waitUntil("expired") { !self.deadlines(world).isEmpty }
        _ = try await lifecycle.state(Self.db3)
        await lifecycle.bindStored()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(deadlines(world), [Db3WriteDeadlineEvent(id: Self.db3, deadline: Self.date(until), phase: .expired)])
        let (again, world2) = self.lifecycle(writeUntil: until)
        await again.bindStored()
        try await waitUntil("expired again") { !self.deadlines(world2).isEmpty }
        XCTAssertEqual(deadlines(world2).map(\.phase), [.expired])
    }

    // MARK: - Behaviors 28 and 30: enforcing the deadline on the device

    /// A harness whose copy's deadline passed an hour ago; its session never opened, so it is not live.
    private func pastDeadline(
        provider make: (String) throws -> SQLiteStorageProvider = { SQLiteStorageProvider(path: $0) }
    ) async throws -> (h: H.Fixture, until: Int64) {
        let (h, store, writer) = try await caughtUp(3, provider: make)
        let sentAt = Self.nowMs() - Self.week - Self.hour
        try store.setState(writer: writer, writeWindow: Self.offer(Self.claim(now: 0, lsn: 0), sentAt: sentAt))
        _ = try h.binding.refreshMarks()
        return (h, sentAt + Self.week)
    }

    private func refusal(_ body: () throws -> Any) -> JsBaoError? {
        do {
            _ = try body()
        } catch {
            return error as? JsBaoError
        }
        return nil
    }

    func testByDefaultAWritePastTheDeadlineToACopyThatIsNotLiveIsRefusedAndReportedAndReadsWork() async throws {
        let (h, until) = try await pastDeadline()
        let reported = LockedBox<[DocumentWriteRefusedEvent]>([])
        h.binding.setRefusalReporter { event in reported.withValue { $0.append(event) } }
        XCTAssertFalse(h.binding.isLive)
        let before = h.marks
        let writes: [RecordLogWrite] = [
            Self.create("late"),
            RecordLogWrite(mutations: [RecordLogMutation(model: "Note", id: "r1", kind: .delete)]),
        ]
        for write in writes {
            let refused = refusal { try h.binding.commit([write]) }
            XCTAssertEqual(refused?.code, .documentOfflineWindowExpired)
            XCTAssertEqual(refused?.details?["scope"], "local")
            XCTAssertEqual(refused?.details?["deadline"], .number(Double(until)))
        }
        try h.binding.store.flush()
        XCTAssertEqual(h.marks.pending, 0)
        XCTAssertEqual(h.marks.nextSeq, before.nextSeq)
        XCTAssertEqual(reported.value.count, 2, "reported as a local refusal is")
        // Reads keep working.
        XCTAssertNotNil(try h.read("r1"))
        XCTAssertNil(try h.read("late"))
    }

    func testALiveCopyWhoseStoredDeadlinePassedTakesWrites() async throws {
        let (h, _) = try await pastDeadline()
        h.binding.setLive(true)
        XCTAssertTrue(h.binding.isLive)
        _ = try h.binding.commit([Self.create("live")])
        try h.binding.store.flush()
        XCTAssertEqual(h.marks.pending, 1)
    }

    /// #7805: a store freed with its session still marked open leaves nothing to a later store at its address.
    func testAStoreAtAFreedStoresAddressRefusesAWritePastItsDeadline() async throws {
        let (h, until) = try await pastDeadline { path in
            FreedHost.successor(path: path) { RecordLogLiveness.set($0, H.documentId, true) }
        }
        XCTAssertFalse(h.binding.isLive)
        let before = h.marks
        let refused = refusal { try h.binding.commit([Self.create("late")]) }
        XCTAssertEqual(refused?.code, .documentOfflineWindowExpired)
        XCTAssertEqual(refused?.details?["scope"], "local")
        XCTAssertEqual(refused?.details?["deadline"], .number(Double(until)))
        try h.binding.store.flush()
        XCTAssertEqual(h.marks.pending, 0)
        XCTAssertEqual(h.marks.nextSeq, before.nextSeq)
        XCTAssertNil(try h.read("late"))
    }

    func testWithReportAWritePastTheDeadlineAppliesAndStaysPendingAndTheStateStillReportsExpired() async throws {
        let (h, until) = try await pastDeadline()
        h.binding.offlineWriteDeadline = .report
        _ = try h.binding.commit([Self.create("reported")])
        try h.binding.store.flush()
        XCTAssertEqual(h.marks.pending, 1)
        let (lifecycle, _) = lifecycle(writeUntil: nil) { deps, _ in
            deps.storedState = { _ in try h.binding.store.storedState() }
        }
        let awaited11 = try await lifecycle.state(Self.db3).offlineWrites
        XCTAssertEqual(awaited11, Db3OfflineWrites(deadline: Self.date(until), expired: true))
    }

    func testTheClientOptionsCarryTheDeadlineModeAndLeadWithTheirDefaults() {
        let options = JsBaoClientOptions(apiUrl: "http://x", wsUrl: "ws://x", appId: "a")
        XCTAssertEqual(options.offlineWriteDeadline, .enforce)
        XCTAssertEqual(options.offlineWriteDeadlineLead, 24 * 60 * 60)
        let report = JsBaoClientOptions(apiUrl: "http://x", wsUrl: "ws://x", appId: "a", offlineWriteDeadline: .report, offlineWriteDeadlineLead: 60)
        XCTAssertEqual(report.offlineWriteDeadline, .report)
        XCTAssertEqual(report.offlineWriteDeadlineLead, 60)
    }

    func testANewClientOverTheSameStoreReportsRefusesAndFiresThePhaseItIsInOnce() async throws {
        let (h, until) = try await pastDeadline()
        // Another client of the same file, with no network.
        let again = try RecordLogDocumentBinding(host: h.provider, documentId: H.documentId, clientId: "client-a", logger: Logger(level: .none))
        try again.registerModel(H.schema)
        XCTAssertEqual(try again.store.storedState().writeUntil, until)
        XCTAssertEqual(refusal { try again.commit([Self.create("after-restart")]) }?.code, .documentOfflineWindowExpired)
        let (lifecycle, world) = lifecycle(writeUntil: nil) { deps, _ in
            deps.storedState = { _ in try again.store.storedState() }
        }
        await lifecycle.bindStored()
        try await waitUntil("the phase told") { !self.deadlines(world).isEmpty }
        let awaited12 = try await lifecycle.state(Self.db3).offlineWrites
        XCTAssertEqual(awaited12, Db3OfflineWrites(deadline: Self.date(until), expired: true))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(deadlines(world).map(\.phase), [.expired])
    }
}

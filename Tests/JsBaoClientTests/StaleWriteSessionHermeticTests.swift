import XCTest
@testable import JsBaoClient

/// #6918 behaviors 9, 10 and 59, and the first half of 58 — the send mark
/// and the earlier-connection boundary, driven by scripted room frames over
/// a real store.
///
/// - Behavior 9: each `record.entries` frame's highest `seq` is stored in
///   `record_log_sent.sent_through` before the frame reaches the connection;
///   when that store write throws, the frame does not leave and its entries
///   go back to the head of the queue.
/// - Behavior 10: on the first frame after a socket loss `prior_through`
///   takes the earlier `sent_through`; a `restart()` or another open on the
///   same socket does not move it again; after a remint both numbers follow
///   the renumbering.
/// - Behavior 58 (its first half): a db3 released, or closed and opened
///   again, on a socket that stays open, sends its next frame without moving
///   `prior_through`.
/// - Behavior 59: a socket loss while the db3 is closed still moves the
///   boundary: its first frame on the next socket copies `sent_through`.
/// - Behavior 11: at `record.opened`, before any catch-up form is applied,
///   every record an unacknowledged entry touches gets its confirmed row
///   stored as `base` and `expected` (insert-or-ignore); the base is removed
///   when the last pending entry naming the record is gone.
final class StaleWriteSessionHermeticTests: XCTestCase {
    typealias H = RecordLogReceiptHarness

    /// A connection that records each frame, and the send mark stored when an entries frame reached it.
    final class MarkingConnection: RecordLogConnection, @unchecked Sendable {
        let provider: SQLiteStorageProvider
        private let lock = NSLock()
        private var _frames: [[String: JSONValue]] = []
        private var _marks: [[Int]] = []
        init(provider: SQLiteStorageProvider) { self.provider = provider }
        var frames: [[String: JSONValue]] { lock.withLock { _frames } }
        /// Per entries frame: its numbers' highest, and `sent_through` as stored when it was handed over.
        var marks: [[Int]] { lock.withLock { _marks } }
        func send(_ frame: [String: JSONValue]) {
            if frame["type"]?.stringValue == "record.entries" {
                let high = (frame["entries"]?.arrayValue ?? []).compactMap { $0["seq"]?.wholeNumber }.max() ?? 0
                let stored = (try? provider.withConnection {
                    try $0.query("SELECT MAX(sent_through) AS n FROM record_log_sent").first?["n"].intValue
                }) ?? nil
                lock.withLock { _marks.append([high, stored ?? -1]) }
            }
            lock.withLock { _frames.append(frame) }
        }
        func connected() -> Bool { true }
        var networkingAllowed: Bool { true }
        var fetchesArtifacts: Bool { false }
        func fetchArtifact(_ path: String) async throws -> Data { throw RecordLogArtifactError(status: 404, path: path) }
        func entries() -> [[Int]] {
            frames.filter { $0["type"]?.stringValue == "record.entries" }.map {
                ($0["entries"]?.arrayValue ?? []).compactMap { $0["seq"]?.wholeNumber }
            }
        }
    }

    /// A db3's binding, its writer history kept across sessions as the client keeps it, and its sessions.
    final class Rig: @unchecked Sendable {
        let provider: SQLiteStorageProvider
        let binding: RecordLogDocumentBinding
        let connection: MarkingConnection
        let state = RecordLogClientState()
        let synced = LockedBox(0)
        private(set) var session: RecordLogSession!

        init(provider: SQLiteStorageProvider) throws {
            self.provider = provider
            binding = try RecordLogDocumentBinding(host: provider, documentId: H.documentId, clientId: "client-a", logger: Logger(level: .none))
            try binding.registerModel(H.schema)
            connection = MarkingConnection(provider: provider)
        }

        /// A new session over the binding and the db3's kept history, attached (an open of the db3).
        func newSession() async {
            let connection = self.connection
            let synced = self.synced
            session = RecordLogSession(
                documentId: H.documentId, binding: binding,
                host: RecordLogSessionHost(
                    connection: { connection }, declarations: { [:] },
                    synced: { _ in synced.withValue { $0 += 1 } }, syncFailed: { _, _ in }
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

        @discardableResult
        func save(_ id: String) throws -> Int {
            let entry = try binding.commit([RecordLogWrite(mutations: [
                RecordLogMutation(model: "Note", id: id, kind: .create, fields: ["t": 1]),
            ])])[0]
            try binding.store.flush()
            return entry.seq
        }

        /// The writer's `(sent_through, prior_through)`.
        func mark() throws -> [Int] {
            let row = try provider.withConnection {
                try $0.query("SELECT sent_through, prior_through FROM record_log_sent WHERE doc_id = ? AND writer = ?",
                             [.text(H.documentId), .text(binding.writer)]).first
            }
            return [row?["sent_through"].intValue ?? -1, row?["prior_through"].intValue ?? -1]
        }
    }

    private var directories: [String] = []

    override func tearDown() {
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        super.tearDown()
    }

    private func rig() async throws -> Rig {
        let directory = NSTemporaryDirectory() + "/stale-session-\(UUID().uuidString)"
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

    /// Open the db3 on the rig's socket and wait until `frames` entries frames have left in all.
    private func open(_ r: Rig, frames: Int, synced: Int) async {
        await r.session.start()
        await r.feed(H.opened(lsn: 0))
        await until("open") { r.synced.value == synced }
        await until("\(frames) entries frames") { r.connection.entries().count >= frames }
    }

    // MARK: - Behavior 9

    func testEachFramesHighestSeqIsStoredBeforeTheFrameReachesTheConnection() async throws {
        let r = try await rig()
        try r.save("r1")
        try r.save("r2")
        await open(r, frames: 1, synced: 1)
        try r.save("r3")
        await until("a second frame") { r.connection.entries().count == 2 }
        XCTAssertEqual(r.connection.entries(), [[1, 2], [3]])
        XCTAssertEqual(r.connection.marks, [[2, 2], [3, 3]], "each frame's highest seq was stored before it was handed over")
        XCTAssertEqual(try r.mark(), [3, 0])
    }

    func testAFrameWhoseMarkCannotBeStoredDoesNotLeaveAndItsEntriesGoBackToTheHeadOfTheQueue() async throws {
        let r = try await rig()
        await open(r, frames: 0, synced: 1)
        try r.provider.withConnection { try $0.execute("ALTER TABLE record_log_sent RENAME TO record_log_sent_away") }
        try r.save("r1")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(r.connection.entries(), [], "the frame did not leave")
        try r.provider.withConnection { try $0.execute("ALTER TABLE record_log_sent_away RENAME TO record_log_sent") }
        // No other save and no kick: the sender tries the refused frame again by itself.
        await until("the entry leaves once the mark can be stored") { !r.connection.entries().isEmpty }
        XCTAssertEqual(r.connection.entries(), [[1]])
        XCTAssertEqual(r.connection.marks, [[1, 1]])
        try r.save("r2")
        await until("the next entry leaves") { r.connection.entries().count == 2 }
        XCTAssertEqual(r.connection.entries(), [[1], [2]], "the refused frame's entry left first")
    }

    // MARK: - Behavior 10

    func testTheFirstFrameAfterASocketLossTakesTheBoundaryAndARestartOnTheSameSocketDoesNot() async throws {
        let r = try await rig()
        try r.save("r1")
        await open(r, frames: 1, synced: 1)
        try r.save("r2")
        await until("a second frame") { r.connection.entries().count == 2 }
        XCTAssertEqual(try r.mark(), [2, 0], "the first socket's first frame copied the empty mark")

        // The socket is lost; the next socket's first frame copies the mark.
        await r.session.disconnected()
        r.state.forgetOpenSendTimes()
        await open(r, frames: 3, synced: 2)
        XCTAssertEqual(try r.mark(), [2, 2])
        try r.save("r3")
        await until("r3 sent") { r.connection.entries().last?.contains(3) == true }
        XCTAssertEqual(try r.mark(), [3, 2])

        // A restart on the same socket sends again without moving the boundary.
        let before = r.connection.entries().count
        await r.session.restart()
        await r.feed(H.opened(lsn: 0))
        await until("sent again") { r.connection.entries().count > before }
        XCTAssertEqual(try r.mark(), [3, 2], "a restart does not move the boundary")
    }

    func testAfterARemintBothNumbersFollowTheRenumbering() async throws {
        let r = try await rig()
        let old = r.binding.writer
        for id in ["r1", "r2", "r3", "r4"] { try r.save(id) }
        let store = r.binding.store
        // r2 acknowledged (it stays with the old id), r4 never sent: the mark covers 3, the boundary 2.
        try r.provider.withConnection { connection in
            try connection.execute("UPDATE record_log_pending SET acked = 7 WHERE doc_id = ? AND writer = ? AND seq = 2", [.text(H.documentId), .text(old)])
            try connection.execute(
                "INSERT INTO record_log_sent (doc_id, writer, sent_through, prior_through) VALUES (?, ?, 3, 2)", [.text(H.documentId), .text(old)]
            )
        }
        let (fresh, renumbered) = try store.remintWriter(old)
        XCTAssertEqual(renumbered.map { [$0.from, $0.to] }, [[1, 1], [3, 2], [4, 3]])
        let rows = try r.provider.withConnection {
            try $0.query("SELECT writer, sent_through, prior_through FROM record_log_sent WHERE doc_id = ?", [.text(H.documentId)])
        }
        XCTAssertEqual(rows.map { "\($0["writer"].stringValue ?? "") \($0["sent_through"].intValue ?? -1) \($0["prior_through"].intValue ?? -1)" },
                       ["\(fresh) 2 1"], "3 became 2 and 2 became 1, the highest new numbers whose old ones they covered")
    }

    // MARK: - Behavior 58 (first half)

    func testReleasingOrClosingAndOpeningAgainOnTheSameSocketDoesNotMoveTheBoundary() async throws {
        let r = try await rig()
        try r.save("r1")
        await open(r, frames: 1, synced: 1)
        XCTAssertEqual(try r.mark(), [1, 0])
        var synced = 1

        // Released and opened again.
        await r.session.release()
        try r.save("r2")
        synced += 1
        await open(r, frames: r.connection.entries().count + 1, synced: synced)
        XCTAssertEqual(try r.mark(), [2, 0], "a release keeps the socket's boundary")

        // Closed and opened again as a new session over the kept history.
        await r.session.close()
        try r.save("r3")
        await r.newSession()
        synced += 1
        await open(r, frames: r.connection.entries().count + 1, synced: synced)
        XCTAssertEqual(try r.mark(), [3, 0], "a close and a reopen keep the socket's boundary")
    }

    // MARK: - Behavior 59

    func testASocketLossWhileTheDb3IsClosedMovesItsBoundaryAtTheNextOpen() async throws {
        let r = try await rig()
        try r.save("r1")
        await open(r, frames: 1, synced: 1)
        try r.save("r2")
        await until("r2 sent") { r.connection.entries().count == 2 }
        XCTAssertEqual(try r.mark(), [2, 0])
        await r.session.close()

        // The socket is lost while the db3 is closed: the client's loop reaches its kept history.
        r.state.forgetOpenSendTimes()
        await r.newSession()
        await open(r, frames: 3, synced: 2)
        XCTAssertEqual(try r.mark(), [2, 2], "the next socket's first frame copied the mark")
    }

    // MARK: - Behavior 11

    private static func inline(_ rows: [JSONValue], lsn: Int) -> [String: JSONValue] {
        H.opened(lsn: lsn, catchUp: .object(["mode": "inline", "rows": .array(rows), "gone": [], "lsn": .number(Double(lsn)), "upTo": .number(Double(lsn))]))
    }

    /// The stored bases, as `_id base expected` with the JSON parsed back.
    private func bases(_ r: Rig) throws -> [String: [JSONValue?]] {
        var out: [String: [JSONValue?]] = [:]
        for row in try r.provider.withConnection({
            try $0.query("SELECT _type, _id, base, expected FROM record_log_stale_bases WHERE doc_id = ?", [.text(H.documentId)])
        }) {
            out[row["_id"].stringValue ?? ""] = [row["base"].stringValue.flatMap(RecordLogJSON.parse), row["expected"].stringValue.flatMap(RecordLogJSON.parse)]
        }
        return out
    }

    func testTheOpenStoresTheConfirmedRowsUnacknowledgedEntriesTouchBeforeTheCatchUpAndDropsThemWhenTheyAreAnswered() async throws {
        let r = try await rig()
        await r.session.start()
        await r.feed(Self.inline([H.row("r1", ["t": 1]), H.row("r2", ["t": 1])], lsn: 2))
        await until("open") { r.synced.value == 1 }
        XCTAssertEqual(try bases(r), [:], "an open with nothing unacknowledged stores no base")

        // Offline: a patch of r1 and a create of r9.
        await r.session.disconnected()
        r.state.forgetOpenSendTimes()
        let patched = try r.binding.commit([RecordLogWrite(mutations: [
            RecordLogMutation(model: "Note", id: "r1", kind: .patch, fields: ["t": 2]),
        ])])[0].seq
        let created = try r.save("r9")
        try r.binding.store.flush()

        // The next open's catch-up changes r1: the base is the row from before it.
        await r.session.start()
        await r.feed(Self.inline([H.row("r1", ["t": 5])], lsn: 3))
        await until("open again") { r.synced.value == 2 }
        let first: [String: [JSONValue?]] = ["r1": [["id": "r1", "t": 1], ["id": "r1", "t": 1]], "r9": [nil, nil]]
        XCTAssertEqual(try bases(r), first)

        // A second catch-up before the entries are answered keeps the first base.
        await r.session.disconnected()
        r.state.forgetOpenSendTimes()
        await r.session.start()
        await r.feed(Self.inline([H.row("r1", ["t": 7])], lsn: 4))
        await until("open a third time") { r.synced.value == 3 }
        XCTAssertEqual(try bases(r), first)

        // Answered, the entries leave the pending log and their bases go with them.
        await r.feed(H.results([H.result(5, "r1", ["t": 2], w: r.binding.writer, seq: patched)]))
        await until("r1's base gone") { (try? self.bases(r))?["r1"] == nil }
        XCTAssertNotNil(try bases(r)["r9"], "r9's entry is still pending")
        await r.feed(H.results([H.result(6, "r9", ["t": 1], w: r.binding.writer, seq: created)]))
        await until("every base gone") { (try? self.bases(r))?.isEmpty == true }
    }

    /// An upsert creating `local` on slug `s`, then a patch of `local`, both pending, with their bases taken.
    private func upsertThenPatch(_ r: Rig) throws -> (store: RecordLogStore, writer: String) {
        let store = r.binding.store
        let writer = r.binding.writer
        _ = try store.commitEntries(writer: writer, writes: [RecordLogWrite(
            mutations: [RecordLogMutation(model: "Note", id: "local", kind: .create, fields: ["slug": "s", "title": "mine"])], upsertOn: "slug"
        )])
        _ = try store.commitEntries(writer: writer, writes: [RecordLogWrite(
            mutations: [RecordLogMutation(model: "Note", id: "local", kind: .patch, fields: ["t": 5])]
        )])
        try store.captureStaleBases()
        XCTAssertEqual(Array(try bases(r).keys), ["local"])
        return (store, writer)
    }

    /// The room resolved the upsert to `theirs`: its result names the alias.
    private func resolvedToTheirs(_ store: RecordLogStore, _ writer: String) throws {
        _ = try store.receive(writer: writer, items: [
            .result(RecordLogResult(l: 1, e: 1, changes: [RecordLogChange(model: "Note", id: "theirs", row: ["id": "theirs", "slug": "s", "title": "first"])])),
            .result(RecordLogResult(
                l: 2, e: 1, changes: [RecordLogChange(model: "Note", id: "theirs", set: ["title": "mine"])],
                alias: RecordLogAlias(model: "Note", from: "local", to: "theirs"), w: writer, seq: 1
            )),
        ])
    }

    func testABaseGoesWhenAnUpsertsAliasRenamesTheLastPendingEntryNamingItsRecord() async throws {
        let r = try await rig()
        let (store, writer) = try upsertThenPatch(r)
        try resolvedToTheirs(store, writer)
        XCTAssertEqual(try store.pendingOf(writer).map { "\($0.seq) \($0.m.id)" }, ["2 theirs"], "the patch now names theirs")
        XCTAssertEqual(try bases(r), [:], "nothing names local any more")

        _ = try store.receive(writer: writer, items: [
            .result(RecordLogResult(l: 3, e: 1, changes: [RecordLogChange(model: "Note", id: "theirs", set: ["t": 5])], w: writer, seq: 2)),
        ])
        XCTAssertEqual(try store.pendingOf(writer).map(\.seq), [])
        XCTAssertEqual(try bases(r), [:])
    }

    func testARenamedEntryKeepsABaseAStaleSaveStillNames() async throws {
        let r = try await rig()
        let (store, writer) = try upsertThenPatch(r)
        try r.provider.withConnection { connection in
            try connection.execute(
                "INSERT INTO record_log_stale_saves (doc_id, save_id, ord, writer, entry, uncertain, state) VALUES (?, 's1', 1, ?, '{}', 0, 'waiting')",
                [.text(H.documentId), .text(writer)]
            )
            try connection.execute(
                "INSERT INTO record_log_stale_save_keys (doc_id, save_id, _type, _id) VALUES (?, 's1', 'Note', 'local')", [.text(H.documentId)]
            )
        }
        try resolvedToTheirs(store, writer)
        XCTAssertEqual(Array(try bases(r).keys), ["local"], "a stale save still names local")
    }
}

import Foundation
import JsBaoSQLite
import XCTest
@testable import JsBaoClient

/// #6918 behavior 54, a measurement: with no recovery in progress, what the
/// change adds to the two paths it touches when nothing is stale.
///
/// - Sending: one save committed and its `record.entries` frame handed to the
///   connection. The change adds the send mark's store write before each frame.
/// - Opening: `record.opened` handled for a copy holding 200 unacknowledged
///   entries, through its inline catch-up. The change adds the base capture.
///
/// The harness drives only what both trees have (a session over a real
/// SQLite store and scripted room frames), so the "before" runs this file on
/// the tree with the change set aside, on the same machine. With
/// `BENCH_6918=1` the timed runs print their medians; a slowdown beyond the
/// two writes is a finding.
///
/// Without the variable, the smoke tests check that the timed paths are the
/// ones the change writes on: each frame handed over raises the send mark
/// with one store write (and the socket's first frame copies the boundary
/// once), and the open stores a base for each record the pending entries touch.
final class StaleWriteBenchHermeticTests: XCTestCase {
    typealias H = RecordLogReceiptHarness

    private static let bench = ProcessInfo.processInfo.environment["BENCH_6918"] == "1"

    private static let timings = RecordLogSessionTimings(
        tickMs: 0, resultGapMs: 150, drainWaitMs: 300, writerTakenRetryMs: 40, catchUpRetryMs: 40,
        replacementWaitMs: 3_000, replacementPollMs: 20
    )

    /// A connection that keeps each frame and wakes whoever waits for the next `record.entries`.
    final class Connection: RecordLogConnection, @unchecked Sendable {
        private let lock = NSLock()
        private var _frames: [[String: JSONValue]] = []
        private var waiter: CheckedContinuation<[String: JSONValue], Never>?
        var frames: [[String: JSONValue]] { lock.withLock { _frames } }
        func send(_ frame: [String: JSONValue]) {
            let waiting = lock.withLock { () -> CheckedContinuation<[String: JSONValue], Never>? in
                _frames.append(frame)
                guard frame["type"]?.stringValue == "record.entries" else { return nil }
                defer { waiter = nil }
                return waiter
            }
            waiting?.resume(returning: frame)
        }
        func connected() -> Bool { true }
        var networkingAllowed: Bool { true }
        var fetchesArtifacts: Bool { false }
        func fetchArtifact(_ path: String) async throws -> Data { throw RecordLogArtifactError(status: 404, path: path) }

        /// Run `body`, then wait for the `record.entries` frame it causes.
        func nextEntries(after body: () throws -> Void) async rethrows -> [String: JSONValue] {
            let count = lock.withLock { _frames.filter { $0["type"]?.stringValue == "record.entries" }.count }
            try body()
            return await withCheckedContinuation { continuation in
                let sent = lock.withLock { () -> [String: JSONValue]? in
                    let entries = _frames.filter { $0["type"]?.stringValue == "record.entries" }
                    if entries.count > count { return entries[count] }
                    waiter = continuation
                    return nil
                }
                if let sent { continuation.resume(returning: sent) }
            }
        }
    }

    /// A db3's binding and session over its own file.
    final class Rig: @unchecked Sendable {
        let provider: SQLiteStorageProvider
        let binding: RecordLogDocumentBinding
        let connection = Connection()
        let state = RecordLogClientState()
        let synced = LockedBox(0)
        private(set) var session: RecordLogSession!
        private var made = 0

        init(provider: SQLiteStorageProvider) throws {
            self.provider = provider
            binding = try RecordLogDocumentBinding(host: provider, documentId: H.documentId, clientId: "client-a", logger: Logger(level: .none))
            try binding.registerModel(H.schema)
        }

        func newSession() async {
            let connection = self.connection
            let synced = self.synced
            session = RecordLogSession(
                documentId: H.documentId, binding: binding,
                host: RecordLogSessionHost(
                    connection: { connection }, declarations: { [:] },
                    synced: { _ in synced.withValue { $0 += 1 } }, syncFailed: { _, _ in }
                ),
                timings: StaleWriteBenchHermeticTests.timings, logger: Logger(level: .none), history: state.history(H.documentId)
            )
            await session.attach()
        }

        func feed(_ frame: [String: JSONValue]) async {
            var frame = frame
            frame["documentId"] = .string(H.documentId)
            await session.receive(frame)
        }

        /// One create of a record of its own.
        @discardableResult
        func create() throws -> Int {
            made += 1
            let id = "n\(made)"
            return try binding.commit([RecordLogWrite(mutations: [
                RecordLogMutation(model: "Note", id: id, kind: .create, fields: ["title": .string("t\(made)")]),
            ])])[0].seq
        }
    }

    /// Every statement any thread runs on `provider`'s connection while it is traced.
    final class Trace: @unchecked Sendable {
        private let lock = NSLock()
        private var statements: [String] = []
        private let provider: SQLiteStorageProvider

        init(_ provider: SQLiteStorageProvider) throws {
            self.provider = provider
            let context = Unmanaged.passUnretained(self).toOpaque()
            _ = try provider.withRecordLogConnection { connection in
                sqlite3_trace_v2(connection.rawHandle, UInt32(SQLITE_TRACE_STMT), { _, context, statement, _ in
                    guard let context, let statement, let expanded = sqlite3_expanded_sql(OpaquePointer(statement)) else { return 0 }
                    defer { sqlite3_free(expanded) }
                    let trace = Unmanaged<Trace>.fromOpaque(context).takeUnretainedValue()
                    let text = String(cString: expanded)
                    trace.lock.withLock { trace.statements.append(text) }
                    return 0
                }, context)
            }
        }

        func stop() { _ = try? provider.withRecordLogConnection { sqlite3_trace_v2($0.rawHandle, 0, nil, nil) } }

        /// The statements that wrote `table`.
        func writes(_ table: String) -> [String] {
            lock.withLock { statements }.filter { statement in
                let text = statement.uppercased()
                return statement.contains(table) && (text.hasPrefix("INSERT") || text.hasPrefix("UPDATE") || text.hasPrefix("REPLACE"))
            }
        }
    }

    private var directories: [String] = []

    override func tearDown() {
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        super.tearDown()
    }

    private func rig() async throws -> Rig {
        let directory = NSTemporaryDirectory() + "/stale-bench-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let provider = SQLiteStorageProvider(path: directory + "/store.sqlite")
        try await provider.initialize(namespace: "test")
        let rig = try Rig(provider: provider)
        await rig.newSession()
        return rig
    }

    private static func opened(lsn: Int) -> [String: JSONValue] {
        var frame = H.opened(lsn: lsn)
        frame["wireVersion"] = 8
        return frame
    }

    private func until(_ what: String, timeout: TimeInterval = 5, _ condition: () throws -> Bool) async rethrows {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try condition() { return }
            await Task.yield()
        }
        XCTFail("timed out waiting for: \(what)")
    }

    /// A session open on its socket with nothing pending.
    private func live() async throws -> Rig {
        let r = try await rig()
        await r.session.start()
        await r.feed(Self.opened(lsn: 0))
        await until("open") { r.synced.value == 1 }
        return r
    }

    /// Commit one save and wait for its frame; then the room acknowledges it. Answers the commit-to-frame time.
    private func sendOne(_ r: Rig, lsn: Int) async throws -> Double {
        var seq = 0
        let start = DispatchTime.now().uptimeNanoseconds
        _ = try await r.connection.nextEntries { seq = try r.create() }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        await r.feed(H.results([H.result(lsn, "n\(lsn)", ["title": .string("t\(lsn)")], w: r.binding.writer, seq: seq)]))
        return elapsed
    }

    /// A copy holding `pending` unacknowledged creates, offline, its session ready to open again.
    private func offlineWith(_ pending: Int) async throws -> Rig {
        let r = try await live()
        await r.session.disconnected()
        r.state.forgetOpenSendTimes()
        for _ in 0..<pending { try r.create() }
        try r.binding.store.flush()
        return r
    }

    /// The open of a copy holding pending entries, through its inline catch-up. Answers its time.
    private func openWithPending(_ r: Rig) async throws -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        await r.session.start()
        await r.feed(Self.opened(lsn: 0))
        await until("open again") { r.synced.value == 2 }
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        return sorted.isEmpty ? 0 : sorted[sorted.count / 2]
    }

    // MARK: - Smoke: the timed paths are the ones the change writes on

    func testEachEntriesFrameHandedOverRaisesTheSendMarkWithOneStoreWrite() async throws {
        let r = try await live()
        let trace = try Trace(r.provider)
        defer { trace.stop() }
        for lsn in 1...5 { _ = try await sendOne(r, lsn: lsn) }
        let writes = trace.writes("record_log_sent")
        XCTAssertEqual(writes.filter { $0.contains("prior_through = sent_through") }.count, 1, "the socket's first frame copies the boundary once")
        XCTAssertEqual(writes.filter { $0.hasPrefix("INSERT INTO record_log_sent") }.count, 5, "one send-mark write per frame")
        XCTAssertEqual(writes.count, 6, "and nothing else")
        let mark = try r.binding.store.readView { sql in
            try sql.first("SELECT sent_through FROM record_log_sent WHERE doc_id = ? AND writer = ?", [.text(H.documentId), .text(r.binding.writer)])
        }
        XCTAssertEqual(mark?["sent_through"], .integer(5))
    }

    func testAnOpenOfACopyHolding200PendingEntriesStoresOneBasePerRecordTheyTouch() async throws {
        let r = try await offlineWith(200)
        _ = try await openWithPending(r)
        let bases = try r.binding.store.readView { sql in
            try sql.first("SELECT COUNT(*) AS n FROM record_log_stale_bases WHERE doc_id = ?", [.text(H.documentId)])?["n"]
        }
        XCTAssertEqual(bases, .integer(200))
    }

    // MARK: - The measurement (BENCH_6918=1)

    func testMeasureTheCostPerFrameAndPerOpenWith200Pending() async throws {
        try XCTSkipUnless(Self.bench, "set BENCH_6918=1 to take the measurement")
        let r = try await live()
        for lsn in 1...50 { _ = try await sendOne(r, lsn: lsn) }
        var frames: [Double] = []
        for lsn in 51...1_050 { frames.append(try await sendOne(r, lsn: lsn)) }
        var opens: [Double] = []
        for _ in 0..<40 {
            let copy = try await offlineWith(200)
            opens.append(try await openWithPending(copy))
        }
        let line = String(
            format: "[bench-6918] per frame: median %.3f ms over %d; per open with 200 pending: median %.3f ms over %d",
            Self.median(frames), frames.count, Self.median(opens), opens.count
        )
        print(line)
    }
}

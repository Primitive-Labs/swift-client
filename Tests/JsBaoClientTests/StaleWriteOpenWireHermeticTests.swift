import XCTest
@testable import JsBaoClient

/// #6918 phase 2 — what the room's wire version and a listed conflict do to
/// later saves, at the session, over a real store with scripted room frames.
///
/// - Behavior 25: a save the user makes after the conflict, on the
///   conflicted record, applies normally and does not clear the list.
/// - Behavior 28: against a room reporting wire 6, a save needing
///   `$eqStrict` or `$notContains` is listed `unsupported` and no frame
///   carrying those operators leaves; at 7, one needing only `$notContains`
///   is re-sent and one needing `$eqStrict` is `unsupported`. (The plan's
///   live `set-wire-version` route is stood in for by the scripted
///   `record.opened`, which is all that route changes.)
/// - Behavior 29: a persisted re-send that meets a room below its wire at
///   the next open is withdrawn as `unsupported`, its number left as a void
///   marker, and later entries on its records wait.
final class StaleWriteOpenWireHermeticTests: XCTestCase {
    typealias H = RecordLogReceiptHarness
    typealias Rig = StaleWriteResendSessionHermeticTests.Rig

    static let tagged = PrimitiveSchema(
        name: "Tagged",
        fields: ["id": FieldDescriptor(type: .id), "tags": FieldDescriptor(type: .stringset)]
    )

    private var directories: [String] = []

    override func tearDown() {
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        super.tearDown()
    }

    private func rig() async throws -> Rig {
        let directory = NSTemporaryDirectory() + "/stale-wire-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let provider = SQLiteStorageProvider(path: directory + "/store.sqlite")
        try await provider.initialize(namespace: "test")
        let rig = try Rig(provider: provider)
        try rig.binding.registerModel(Self.tagged)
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

    private static func opened(_ rows: [JSONValue], lsn: Int, lastSeq: Int = 0, wire: Int = 8) -> [String: JSONValue] {
        var frame = H.opened(lsn: lsn, catchUp: .object([
            "mode": "inline", "rows": .array(rows), "gone": [], "lsn": .number(Double(lsn)), "upTo": .number(Double(lsn)),
        ]))
        frame["lastSeq"] = .number(Double(lastSeq))
        frame["wireVersion"] = .number(Double(wire))
        return frame
    }

    private static func windowRefusal(_ seq: Int) -> [String: JSONValue] {
        [
            "type": "record.refused", "seq": .number(Double(seq)), "code": "DOCUMENT_OFFLINE_WINDOW_EXPIRED", "scope": "writer",
            "from": .number(Double(seq)), "records": [],
        ]
    }

    private static func tagRow(_ id: String, _ tags: [String]) -> JSONValue {
        ["model": "Tagged", "id": .string(id), "row": ["id": .string(id), "tags": .array(tags.map(JSONValue.string))]]
    }

    /// Open with `rows` confirmed, then lose the socket.
    private func openThenLose(_ r: Rig, _ rows: [JSONValue], lsn: Int) async {
        await r.session.start()
        await r.feed(Self.opened(rows, lsn: lsn))
        await until("open") { r.synced.value == 1 }
        await r.session.disconnected()
        r.state.forgetOpenSendTimes()
    }

    /// The next socket, opened at `wire`, its offline saves through `sent` sent.
    private func reconnect(_ r: Rig, lsn: Int, sent: Int, wire: Int = 8, lastSeq: Int = 0) async {
        let synced = r.synced.value
        await r.session.start()
        await r.feed(Self.opened([], lsn: lsn, lastSeq: lastSeq, wire: wire))
        await until("open again") { r.synced.value == synced + 1 }
        await until("the offline saves sent") { r.connection.sentSeqs().filter { $0 <= sent }.count >= sent }
    }

    private func outcome(_ r: Rig, _ seq: Int) async -> Result<Void, Error>? {
        await until("the call of \(seq) to end") { r.outcomes.value[seq] != nil }
        return r.outcomes.value[seq]
    }

    /// Every condition operator the frames sent after `count` frames carried.
    private func operators(_ r: Rig, after count: Int) -> Set<String> {
        var out = Set<String>()
        func walk(_ value: JSONValue) {
            switch value {
            case .object(let object):
                for (key, inner) in object {
                    if key.hasPrefix("$") { out.insert(key) }
                    walk(inner)
                }
            case .array(let items): items.forEach(walk)
            default: break
            }
        }
        for entry in r.connection.entries().dropFirst(count).flatMap({ $0 }) { if let condition = entry["m"]?["condition"] { walk(condition) } }
        return out
    }

    // MARK: - Behavior 25

    func testASaveMadeAfterTheConflictOnTheConflictedRecordAppliesNormallyAndTheListStays() async throws {
        let r = try await rig()
        await openThenLose(r, [H.row("r1", ["title": "a0"])], lsn: 1)
        let listed = try r.save(RecordLogMutation(model: "Note", id: "r1", kind: .patch, fields: ["title": "mine"]))
        await r.session.start()
        await r.feed(Self.opened([H.row("r1", ["title": "theirs"])], lsn: 2))
        await until("sent") { r.connection.sent(listed) != nil }
        await r.feed(Self.windowRefusal(listed))
        guard case .failure(let error)? = await outcome(r, listed) else { return XCTFail("the listed save's call returned") }
        XCTAssertTrue(error is StaleWriteUnresolved)

        let after = try r.save(RecordLogMutation(model: "Note", id: "r1", kind: .patch, fields: ["title": "after"]))
        await until("the new save is sent") { r.connection.sent(after) != nil }
        XCTAssertNil(r.connection.sent(after)?["m"]?["condition"], "sent as written, unguarded")
        XCTAssertEqual(try r.read("r1")?["title"], "after")
        await r.feed(H.results([H.result(3, "r1", ["title": "after"], w: r.writer, seq: after)]))
        guard case .success? = await outcome(r, after) else { return XCTFail("the new save's call threw") }
        XCTAssertEqual(try r.binding.store.staleConflicts().map(\.saveId), [r.saveId(listed)], "the list stays")
    }

    // MARK: - Behavior 28

    func testARoomAtWire6ListsSavesNeedingNewOperatorsUnsupportedAndSendsNoneOfThem() async throws {
        let r = try await rig()
        await openThenLose(r, [H.row("r1", ["title": "a0", "t": 1]), Self.tagRow("g1", ["x"])], lsn: 2)
        let strict = try r.save(RecordLogMutation(model: "Note", id: "r1", kind: .patch, fields: ["t": 2]))
        let member = try r.save(RecordLogMutation(model: "Tagged", id: "g1", kind: .patch, stringSetDeltas: ["tags": ["y": true]]))
        await reconnect(r, lsn: 2, sent: 2, wire: 6)
        let frames = r.connection.entries().count

        await r.feed(Self.windowRefusal(strict))

        for seq in [strict, member] {
            guard case .failure(let error)? = await outcome(r, seq) else { return XCTFail("the call of \(seq) returned") }
            XCTAssertEqual(error as? StaleWriteUnresolved, StaleWriteUnresolved(documentId: H.documentId, saveId: r.saveId(seq)))
        }
        XCTAssertEqual(try r.binding.store.staleConflicts().map { $0.records.compactMap(\.reason) }, [[.unsupported], [.unsupported]])
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(operators(r, after: frames), [], "no frame carries $eqStrict or $notContains")
        XCTAssertNil(r.connection.sent(3))
    }

    func testARoomAtWire7ReSendsASaveNeedingOnlyNotContainsAndListsOneNeedingEqStrict() async throws {
        let r = try await rig()
        await openThenLose(r, [H.row("r1", ["title": "a0", "t": 1]), Self.tagRow("g1", ["x"])], lsn: 2)
        let strict = try r.save(RecordLogMutation(model: "Note", id: "r1", kind: .patch, fields: ["t": 2]))
        let member = try r.save(RecordLogMutation(model: "Tagged", id: "g1", kind: .patch, stringSetDeltas: ["tags": ["y": true]]))
        await reconnect(r, lsn: 2, sent: 2, wire: 7)
        let frames = r.connection.entries().count

        await r.feed(Self.windowRefusal(strict))

        await until("the member save's re-send") { r.connection.sent(3) != nil }
        XCTAssertEqual(r.connection.sent(3)?["m"]?["id"], "g1")
        XCTAssertEqual(r.connection.sent(3)?["m"]?["condition"], ["tags": ["$notContains": "y"]])
        XCTAssertEqual(operators(r, after: frames), ["$notContains"])
        guard case .failure(let error)? = await outcome(r, strict) else { return XCTFail("the $eqStrict save's call returned") }
        XCTAssertTrue(error is StaleWriteUnresolved)
        XCTAssertEqual(try r.binding.store.staleConflicts().map(\.saveId), [r.saveId(strict)])
        await r.feed(H.results([.object(["l": 3, "e": 1, "w": .string(r.writer), "seq": 3, "changes": [
            ["model": "Tagged", "id": "g1", "row": ["id": "g1", "tags": ["x", "y"]]],
        ]])]))
        guard case .success? = await outcome(r, member) else { return XCTFail("the member save's call threw") }
    }

    // MARK: - Behavior 29

    func testAPendingReSendMeetingARoomBelowItsWireAtTheNextOpenIsWithdrawnUnsupportedAndLaterEntriesWait() async throws {
        let r = try await rig()
        await openThenLose(r, [H.row("r1", ["title": "a0", "t": 1])], lsn: 1)
        let first = try r.save(RecordLogMutation(model: "Note", id: "r1", kind: .patch, fields: ["t": 2]))
        await reconnect(r, lsn: 1, sent: 1)
        await r.feed(Self.windowRefusal(first))
        await until("the re-send") { r.connection.sent(2) != nil }
        XCTAssertEqual(r.connection.sent(2)?["m"]?["condition"], ["t": ["$eqStrict": 1]])
        let later = try r.save(RecordLogMutation(model: "Note", id: "r1", kind: .patch, fields: ["title": "later"]))
        let elsewhere = try r.save(RecordLogMutation(model: "Note", id: "r9", kind: .create, fields: ["title": "new"]))
        await until("the later saves sent") { r.connection.sent(elsewhere) != nil }

        // The socket is lost before the room answers; the room the next socket reaches reports wire 7.
        await r.session.disconnected()
        r.state.forgetOpenSendTimes()
        r.connection.clear()
        await r.session.start()
        await r.feed(Self.opened([], lsn: 1, lastSeq: 1, wire: 7))
        await until("open at wire 7") { r.synced.value == 3 }

        guard case .failure(let error)? = await outcome(r, first) else { return XCTFail("the first save's call returned") }
        XCTAssertEqual(error as? StaleWriteUnresolved, StaleWriteUnresolved(documentId: H.documentId, saveId: r.saveId(first)))
        let listed = try r.binding.store.staleConflicts()
        XCTAssertEqual(listed.map(\.saveId), [r.saveId(first)])
        XCTAssertEqual(listed.first?.records.first?.reason, .unsupported)
        XCTAssertEqual(listed.first?.waiting?.map(\.saveId), [r.saveId(later)], "the later entry on its record waits")
        await until("the withdrawn numbers sent as void markers") { r.connection.sent(later) != nil }
        XCTAssertEqual(r.connection.sent(2)?["void"], true)
        XCTAssertEqual(r.connection.sent(later)?["void"], true)
        XCTAssertNil(r.connection.sent(elsewhere)?["void"], "the save on another record goes as written")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(r.outcomes.value[later], "the waiting save's call stays suspended")
    }
}

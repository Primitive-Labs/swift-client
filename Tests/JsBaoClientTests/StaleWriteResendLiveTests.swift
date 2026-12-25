import XCTest
@testable import JsBaoClient

/// #6918 behaviors 14 and 15 against a real room: a Swift client that comes
/// back to an idle db3 after the offline window re-sends every save the room
/// refused, in order, and each save's call returns. The room's `rotate` and
/// `checkpoint` test routes stand in for days passing, as in
/// `RecordLogCriteriaLiveTests`.
///
/// - Behavior 14: refused `DOCUMENT_EPOCH_FROZEN` (an epoch floor, an
///   incremental catch-up).
/// - Behavior 15: refused `DOCUMENT_OFFLINE_WINDOW_EXPIRED` (a cursor floor,
///   a full catch-up).
///
/// Either way two saves to one field land in order, no `db3:write-refused`
/// is heard, and the room's rows equal the client's.
@available(*, deprecated)
final class StaleWriteResendLiveTests: XCTestCase {

    private var ctx: TestContext!
    private var live: RecordLogLiveApp!

    private static let sheet = PrimitiveSchema(
        name: "Sheet",
        fields: ["id": FieldDescriptor(type: .id), "f": FieldDescriptor(type: .string), "g": FieldDescriptor(type: .string)]
    )

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        let app = try await ctx.createTestApp(name: "swift-stale-resend")
        live = try RecordLogLiveApp(ctx: ctx, app: app)
    }

    override func tearDown() async throws {
        await live?.destroy()
        await ctx?.cleanup()
    }

    func testAnIdleDb3RefusedForAnEpochFloorAppliesEveryOfflineSaveInOrderAndEachCallReturns() async throws {
        try await idleAfterTheWindow(.epoch)
    }

    func testAnIdleDb3RefusedForACursorFloorAppliesEveryOfflineSaveInOrderAndEachCallReturns() async throws {
        try await idleAfterTheWindow(.cursor)
    }

    /// Behavior 56 (a pin): inside the window nothing changes. A client that
    /// syncs while another wrote the same field and another field ends with
    /// today's merge (its later entry wins the field it wrote, the other
    /// client's value stays on the other), and the resolver is never called.
    func testInsideTheWindowAReconnectMergesAsBeforeAndTheResolverIsNeverCalled() async throws {
        let x = try await live.client("x", models: [Self.sheet])
        let documentId = try await live.createDocument(x)
        let y = try await live.client("y", models: [Self.sheet])
        try await live.open(x, documentId)
        try await live.open(y, documentId)
        let sheetsX = try live.member(x, documentId, "Sheet")
        let sheetsY = try live.member(y, documentId, "Sheet")
        _ = try sheetsX.create(id: "kept", values: ["f": .string("f0"), "g": .string("g0")])
        try await live.settled(x, documentId)
        try await eventually(timeout: 30, description: "y holds the record") { sheetsY.find(id: "kept") != nil }
        let asked = LockedBox(0)
        x.onStaleWriteConflict { event in
            asked.withValue { $0 += 1 }
            return event.conflicts.map { .mine($0.saveId) }
        }
        let heard = LockedBox<[DocumentWriteRefusedEvent]>([])
        let subscription = x.eventEmitter.subscribe(DocumentWriteRefusedEvent.self) { event in heard.withValue { $0.append(event) } }
        defer { subscription.cancel() }

        await x.goOffline()
        _ = try sheetsX.save(id: "kept", values: ["f": .string("x's f")])
        _ = try sheetsY.save(id: "kept", values: ["f": .string("y's f"), "g": .string("y's g")])
        try await live.settled(y, documentId)
        await x.goOnline()

        try await live.settled(x, documentId, timeout: 60)
        try await eventually(timeout: 30, description: "y sees x's write") { sheetsY.find(id: "kept")?["f"] == .string("x's f") }
        let rows = try await live.roomRows(documentId, "Sheet")
        XCTAssertEqual(rows["kept"]?["f"] as? String, "x's f", "the later entry wins the field it wrote")
        XCTAssertEqual(rows["kept"]?["g"] as? String, "y's g", "the other field keeps the other client's value")
        XCTAssertEqual(sheetsX.find(id: "kept")?["f"], .string("x's f"))
        XCTAssertEqual(sheetsX.find(id: "kept")?["g"], .string("y's g"))
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(asked.value, 0, "the resolver is never called")
        XCTAssertEqual(heard.value.count, 0, "no db3:write-refused")
        let listed = try await x.staleWriteConflicts(documentId: documentId)
        XCTAssertEqual(listed, [])
    }

    private enum Floor { case cursor, epoch }

    private func idleAfterTheWindow(_ floor: Floor) async throws {
        let x = try await live.client("x", models: [Self.sheet])
        let documentId = try await live.createDocument(x)
        let y = try await live.client("y", models: [Self.sheet])
        try await live.open(x, documentId)
        try await live.open(y, documentId)
        let sheetsX = try live.member(x, documentId, "Sheet")
        let sheetsY = try live.member(y, documentId, "Sheet")
        _ = try sheetsX.create(id: "kept", values: ["f": .string("confirmed"), "g": .string("g0")])
        try await live.settled(x, documentId)

        await x.goOffline()
        let heard = LockedBox<[DocumentWriteRefusedEvent]>([])
        let subscription = x.eventEmitter.subscribe(DocumentWriteRefusedEvent.self) { event in heard.withValue { $0.append(event) } }
        defer { subscription.cancel() }
        let binding = try live.binding(x, documentId)
        var seqs: [Int] = []
        seqs.append(try XCTUnwrap(sheetsX.create(id: "made", values: ["f": .string("made away"), "g": .string("too")]).recordLogSeq))
        seqs.append(try XCTUnwrap(sheetsX.save(id: "kept", values: ["f": .string("one"), "g": .string("g0")]).recordLogSeq))
        seqs.append(try XCTUnwrap(sheetsX.save(id: "kept", values: ["f": .string("two"), "g": .string("g0")]).recordLogSeq))
        XCTAssertEqual(try live.pending(x, documentId).count, 3)
        // Each save's call, waiting on the room's acknowledgement as `save(confirm: true)` does.
        let calls = LockedBox<[Int: Result<Void, Error>]>([:])
        for seq in seqs {
            Task {
                do {
                    try await binding.whenAcknowledged(seq)
                    calls.withValue { $0[seq] = .success(()) }
                } catch {
                    calls.withValue { $0[seq] = .failure(error) }
                }
            }
        }

        // Others write other records; then the room moves its floor past x's saves.
        for index in 0..<3 { _ = try sheetsY.create(id: "y\(index)", values: ["f": .string("y \(index)")]) }
        try await live.settled(y, documentId)
        let room = try await live.route(documentId, "state")
        let lsn = room["lsn"] as? Int ?? 0
        switch floor {
        case .cursor:
            _ = try await live.route(documentId, "checkpoint", ["epochFloor": 0, "cursorFloor": lsn, "keepWriters": true])
        case .epoch:
            _ = try await live.route(documentId, "rotate")
            _ = try await live.route(documentId, "rotate")
            _ = try await live.route(documentId, "checkpoint", ["epochFloor": 1, "cursorFloor": 0, "keepWriters": true])
        }

        await x.goOnline()
        try await eventually(timeout: 60, description: "every save's call to end") { calls.value.count == seqs.count }
        for seq in seqs {
            if case .failure(let error)? = calls.value[seq] { XCTFail("the call of save \(seq) threw \(error)") }
        }
        try await live.settled(x, documentId, timeout: 60)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(heard.value.count, 0, "no db3:write-refused")
        let conflicts = try await x.staleWriteConflicts(documentId: documentId)
        XCTAssertEqual(conflicts, [])

        let rows = try await live.roomRows(documentId, "Sheet")
        XCTAssertEqual(rows["made"]?["f"] as? String, "made away")
        XCTAssertEqual(rows["made"]?["g"] as? String, "too")
        XCTAssertEqual(rows["kept"]?["f"] as? String, "two", "two saves to one field land in order")
        XCTAssertEqual(sheetsX.find(id: "made")?["f"], .string("made away"))
        XCTAssertEqual(sheetsX.find(id: "kept")?["f"], .string("two"))
        XCTAssertEqual(try sheetsX.count(), rows.count, "the room's rows equal the client's")
        for (id, row) in rows {
            XCTAssertEqual(sheetsX.find(id: id)?["f"], (row["f"] as? String).map(PrimitiveValue.string), id)
        }
    }
}

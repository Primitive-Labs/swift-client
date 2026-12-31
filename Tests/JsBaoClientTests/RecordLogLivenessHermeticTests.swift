import Foundation
import XCTest
@testable import JsBaoClient

/// #7805: which db3s have an open session is recorded per host, and a host
/// starts with none, even under the key of a freed host that left some.
///
/// The freed-host cases build that state with ``FreedHost``; only the last
/// test waits for the allocator, and it proves nothing the others do not.
final class RecordLogLivenessHermeticTests: XCTestCase {
    private var fixture: RecordLogViewFixture?
    /// Unique per test: no other test's marks are read under these.
    private let a = "db3-a-\(UUID().uuidString)"
    private let b = "db3-b-\(UUID().uuidString)"

    override func tearDown() async throws {
        fixture?.remove()
        fixture = nil
        try await super.tearDown()
    }

    private func host() -> SQLiteStorageProvider { SQLiteStorageProvider(path: ":memory:") }

    private func isLive(_ host: AnyObject, _ id: String) -> Bool { RecordLogLiveness.isLive(host, id) }

    // MARK: - A host under a freed host's key

    func testAHostUnderAFreedHostsKeyIsNotLive() {
        let next = FreedHost.successor { RecordLogLiveness.set($0, self.a, true) }
        XCTAssertFalse(isLive(next, a))
        XCTAssertFalse(isLive(next, b))
    }

    func testOnlyTheDb3TheNewHostMarksIsLive() {
        let next = FreedHost.successor {
            RecordLogLiveness.set($0, self.a, true)
            RecordLogLiveness.set($0, self.b, true)
        }
        RecordLogLiveness.set(next, a, true)
        XCTAssertTrue(isLive(next, a))
        XCTAssertFalse(isLive(next, b))
        RecordLogLiveness.set(next, a, false)
        XCTAssertFalse(isLive(next, a))
        XCTAssertFalse(isLive(next, b))
    }

    func testADeviceReadOverAHostUnderAFreedHostsKeyIsNotLive() async throws {
        let note = PrimitiveSchema(name: "Note", fields: [
            "id": FieldDescriptor(type: .id), "n": FieldDescriptor(type: .number),
        ])
        let f = try await RecordLogViewFixture.make("liveness") { path in
            FreedHost.successor(path: path) { RecordLogLiveness.set($0, self.a, true) }
        }
        fixture = f
        try f.seed(a, "Note", [["id": "n1", "n": 1]])
        try f.member(note, a)
        try f.open(a).setState(heard: RecordLogHeard(head: 3, receivedAt: Int64(Date().timeIntervalSince1970 * 1000)))
        let page = try f.shared(note).queryPaged(nil, options: QueryOptions(db3: [a]))
        XCTAssertEqual(page.data.count, 1)
        let drift = try XCTUnwrap(page.drift?[a])
        XCTAssertEqual(drift.entriesBehind, 2)
        XCTAssertFalse(drift.live)
    }

    func testAFreedHostsReachabilityIsNotAskedForTheNewHost() {
        let asked = LockedBox(0)
        let next = FreedHost.successor {
            RecordLogLiveness.set($0, self.a, true)
            RecordLogLiveness.connect($0) { asked.add(1); return true }
        }
        XCTAssertFalse(isLive(next, a))
        RecordLogLiveness.set(next, b, true)
        XCTAssertTrue(isLive(next, b))
        XCTAssertFalse(isLive(next, a))
        XCTAssertEqual(asked.value, 0)
    }

    func testConnectingTheNewHostDoesNotBringBackTheFreedHostsDb3s() {
        let next = FreedHost.successor { RecordLogLiveness.set($0, self.a, true) }
        RecordLogLiveness.connect(next) { true }
        XCTAssertFalse(isLive(next, a))
        RecordLogLiveness.set(next, b, true)
        XCTAssertTrue(isLive(next, b))
        XCTAssertFalse(isLive(next, a))
    }

    func testClosingADb3OnTheNewHostLeavesEveryDb3NotLive() {
        let next = FreedHost.successor {
            RecordLogLiveness.set($0, self.a, true)
            RecordLogLiveness.set($0, self.b, true)
        }
        RecordLogLiveness.set(next, a, false)
        XCTAssertFalse(isLive(next, a))
        XCTAssertFalse(isLive(next, b))
    }

    // MARK: - One live host

    func testAnOpenSessionIsLiveThroughEveryStoreOfTheHostUntilItCloses() {
        let host = host()
        let one = RecordLogStore(host: host, documentId: a, clientId: "client-a")
        let other = RecordLogStore(host: host, documentId: a, clientId: "client-b")
        XCTAssertFalse(other.isLive)
        one.setLive(true)
        XCTAssertTrue(one.isLive)
        XCTAssertTrue(other.isLive)
        RecordLogLiveness.set(host, a, false)
        XCTAssertFalse(one.isLive)
        XCTAssertFalse(other.isLive)
    }

    func testAConnectedHostIsLiveWhileItsRoomCanReachIt() {
        let host = host()
        RecordLogLiveness.set(host, a, true)
        XCTAssertTrue(isLive(host, a), "no client connected it")
        let reachable = LockedBox(false)
        RecordLogLiveness.connect(host) { reachable.value }
        XCTAssertFalse(isLive(host, a))
        reachable.value = true
        XCTAssertTrue(isLive(host, a))
        XCTAssertFalse(isLive(host, b), "reachable, with no open session")
        // The predicate outlives the session: a db3 opened again is still asked about.
        RecordLogLiveness.set(host, a, false)
        XCTAssertFalse(isLive(host, a))
        reachable.value = false
        RecordLogLiveness.set(host, a, true)
        XCTAssertFalse(isLive(host, a))
    }

    func testADb3MarkedOpenTwiceAndClosedOnceIsNotLive() {
        let host = host()
        RecordLogLiveness.set(host, a, true)
        RecordLogLiveness.set(host, a, true)
        RecordLogLiveness.set(host, a, false)
        XCTAssertFalse(isLive(host, a))
    }

    func testTwoHostsWithTheSameDb3AreIndependent() {
        let one = host()
        let other = host()
        RecordLogLiveness.set(one, a, true)
        RecordLogLiveness.set(other, a, true)
        RecordLogLiveness.set(one, a, false)
        XCTAssertFalse(isLive(one, a))
        XCTAssertTrue(isLive(other, a))
        RecordLogLiveness.set(other, a, false)
    }

    func testManyThreadsMarkingDifferentHostsEachReadTheirOwn() {
        let hosts = (0..<32).map { _ in host() }
        let never = host()
        let wrong = LockedBox(0)
        let id = a
        DispatchQueue.concurrentPerform(iterations: hosts.count) { index in
            let host = hosts[index]
            if index % 4 == 0 { RecordLogLiveness.connect(host) { true } }
            for _ in 0..<200 {
                RecordLogLiveness.set(host, id, true)
                if !RecordLogLiveness.isLive(host, id) { wrong.add(1) }
                if RecordLogLiveness.isLive(never, id) { wrong.add(1) }
                RecordLogLiveness.set(host, id, false)
                if RecordLogLiveness.isLive(host, id) { wrong.add(1) }
            }
            if index % 2 == 0 { RecordLogLiveness.set(host, id, true) }
        }
        XCTAssertEqual(wrong.value, 0)
        XCTAssertEqual(hosts.map { isLive($0, id) }, hosts.indices.map { $0 % 2 == 0 })
        XCTAssertFalse(isLive(never, id))
        for host in hosts { RecordLogLiveness.set(host, id, false) }
    }

    // MARK: - The test seam

    func testRekeyingAHostToItselfOrFromNothingMovesNothing() {
        let marked = host()
        let empty = host()
        RecordLogLiveness.set(marked, a, true)
        XCTAssertTrue(RecordLogLiveness.rekeyForTest(from: ObjectIdentifier(marked), to: marked))
        XCTAssertTrue(isLive(marked, a), "still recorded where it was")
        // `empty` lives throughout; clear what an earlier test may have left at its address.
        RecordLogLiveness.set(empty, a, false)
        XCTAssertFalse(RecordLogLiveness.rekeyForTest(from: ObjectIdentifier(empty), to: empty))
        XCTAssertFalse(RecordLogLiveness.rekeyForTest(from: ObjectIdentifier(empty), to: marked))
        XCTAssertTrue(isLive(marked, a), "nothing to move replaces nothing")
        RecordLogLiveness.set(marked, a, false)
    }

    // MARK: - The allocator

    /// The one test of a really reused address. Whether one comes up is the
    /// allocator's choice, so it skips when none does.
    func testAHostTheAllocatorPutsAtAFreedAddressIsNotLive() throws {
        let (freed, first) = FreedHost.recordAndFree { RecordLogLiveness.set($0, self.a, true) }
        XCTAssertTrue(first.isReleased, "the first host is still retained")
        var others: [SQLiteStorageProvider] = []
        for _ in 0..<2_000 {
            let next = host()
            if ObjectIdentifier(next) == freed {
                XCTAssertFalse(isLive(next, a))
                return
            }
            others.append(next)
        }
        throw XCTSkip("the allocator reused no address in \(others.count) allocations")
    }
}

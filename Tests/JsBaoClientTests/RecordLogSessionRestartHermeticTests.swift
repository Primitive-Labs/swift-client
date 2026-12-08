import XCTest
@testable import JsBaoClient

/// #6748 — the session's re-handshake on an access change, driven by scripted
/// room frames over a real store.
///
/// - A restart opens the db3 again on the same socket with nothing sent ahead
///   of `record.opened`, and a refusal that answers the stopped
///   conversation's frames does not end the new open.
/// - After the room refuses access, the next open on the same socket also
///   sends nothing ahead, and a late refusal of the refused conversation's
///   frames does not end it: the reopen a grant makes goes live.
/// - Offline on a socket that stays open, the restart waits: nothing is sent
///   and the open is not reported failed; once the network may be used again,
///   the db3 is opened again.
final class RecordLogSessionRestartHermeticTests: XCTestCase {
    typealias H = RecordLogReceiptHarness

    private var directories: [String] = []

    override func tearDown() {
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        super.tearDown()
    }

    private func harness() async throws -> H.Fixture {
        let directory = NSTemporaryDirectory() + "/record-log-restart-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let provider = SQLiteStorageProvider(path: directory + "/store.sqlite")
        try await provider.initialize(namespace: "test")
        return try await H.Fixture(provider: provider, clientId: "client-a", fetches: false, timings: H.timings)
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

    private static func accessDenied(_ messageType: String) -> [String: JSONValue] {
        ["type": "error", "messageType": .string(messageType), "message": "Access denied to document"]
    }

    /// A session live on its socket, holding one entry the room has not answered.
    private func liveWithAnUnansweredEntry() async throws -> H.Fixture {
        let h = try await harness()
        try h.save("r1", ["t": 1])
        await h.session.start()
        await h.feed(H.opened(lsn: 0))
        await until("open") { h.synced.value == 1 }
        await until("the entry sent") { !h.of("record.entries").isEmpty }
        return h
    }

    /// The frames the session sent from `count` on, by type.
    private func types(_ h: H.Fixture, after count: Int) -> [String] {
        h.connection.frames.dropFirst(count).compactMap { $0["type"]?.stringValue }
    }

    func testARestartOpensWithNothingSentAheadAndALateRefusalOfTheStoppedConversationDoesNotEndIt() async throws {
        let h = try await liveWithAnUnansweredEntry()
        let before = h.connection.frames.count

        await h.session.restart()

        XCTAssertEqual(types(h, after: before), ["record.open"], "nothing is sent ahead of record.opened")
        // The stopped conversation's entry is refused after the new open went out.
        await h.feed(Self.accessDenied("record.entries"))
        XCTAssertEqual(h.failed.value, [], "the refusal answers the stopped conversation")
        XCTAssertNotEqual(h.marks.permission, RecordLogPermission.refused)
        await h.feed(H.opened(lsn: 0))
        await until("open again") { h.synced.value == 2 }
        await until("the entry sent again") { self.types(h, after: before).contains("record.entries") }
    }

    func testAfterTheRoomsRefusalTheNextOpenSendsNothingAheadAndALateRefusalDoesNotEndIt() async throws {
        let h = try await liveWithAnUnansweredEntry()
        await h.feed(Self.accessDenied("record.entries"))
        XCTAssertEqual(h.failed.value, ["ACCESS_DENIED"])
        let before = h.connection.frames.count

        // A grant: the db3 is opened again on the same socket.
        await h.session.start()

        XCTAssertEqual(types(h, after: before), ["record.open"], "nothing is sent ahead of record.opened")
        await h.feed(Self.accessDenied("record.entries"))
        XCTAssertEqual(h.failed.value, ["ACCESS_DENIED"], "a late refusal of the refused conversation does not end the open")
        await h.feed(H.opened(lsn: 0))
        await until("open again") { h.synced.value == 2 }
    }

    func testOfflineOnAnOpenSocketTheRestartWaitsForTheNetwork() async throws {
        let h = try await liveWithAnUnansweredEntry()
        let before = h.connection.frames.count
        // Set offline on a socket that stays open: the session's connection
        // reads as not connected while it may not use the network.
        h.connection.networkingAllowed = false
        h.connection.isOpen = false

        await h.session.restart()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(types(h, after: before), [], "nothing is sent offline")
        XCTAssertEqual(h.failed.value, [], "the open is not reported failed")

        h.connection.networkingAllowed = true
        h.connection.isOpen = true
        await h.session.kick()

        await until("opened again") { self.types(h, after: before).first == "record.open" }
        await h.feed(H.opened(lsn: 0))
        await until("open again") { h.synced.value == 2 }
    }
}

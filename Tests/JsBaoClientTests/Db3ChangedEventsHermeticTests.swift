import XCTest
@testable import JsBaoClient

/// `db3Changed` and `sourceChanged` on the Swift client (#6886, project
/// `db3-change-tracking` phase 3). The change feed's `db3:changed` frame
/// arrives as one `Db3ChangedEvent` and its `source:changed` frame as one
/// `SourceChangedEvent`, each carrying the frame's list and a `more` flag.
/// An entry missing a required field is dropped and sets `more`; a reason
/// this client does not know decodes as `.unknown(raw)` and sets nothing; a
/// frame without its list emits nothing and logs a warning. Mirrors the JS
/// client's events of the same names.
///
/// Behaviors 9–12; edge cases 23–26 and 30. Server-free: frames are handed to
/// `handleWebSocketMessage` on a client connected to the in-process
/// `LoopbackWebSocketServer`.
final class Db3ChangedEventsHermeticTests: XCTestCase {

    private static let at = "2026-12-17T10:00:00.000Z"

    private func connectedClient(logLevel: LogLevel = .none) async throws -> (LoopbackWebSocketServer, JsBaoClient) {
        let server = try LoopbackWebSocketServer()
        let url = try server.start()
        let base = url.absoluteString.hasSuffix("/") ? String(url.absoluteString.dropLast()) : url.absoluteString
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: "http://127.0.0.1:1",
            wsUrl: base,
            appId: "db3-changed-hermetic",
            token: makeTestJwt(userId: "user-6886"),
            offline: false,
            logLevel: logLevel,
            storageConfig: .memory,
            autoNetwork: false
        ))
        try await client.connect()
        XCTAssertTrue(client.isConnected)
        return (server, client)
    }

    private func deliver(_ frame: [String: Any], to client: JsBaoClient) async {
        let data = try! JSONSerialization.data(withJSONObject: frame)
        await client.handleWebSocketMessage(String(data: data, encoding: .utf8)!)
    }

    // MARK: - Behavior 9

    func testADb3ChangedFrameEmitsOneEventWithEachEntry() async throws {
        let (server, client) = try await connectedClient()
        defer { server.stop(); Task { await client.destroy() } }

        let events = await collectEvents(from: client.eventEmitter, event: Db3ChangedEvent.self) {
            await deliver([
                "type": "db3:changed",
                "changes": [
                    ["id": "d-mod", "reason": "modified", "changedAt": Self.at],
                    ["id": "d-gain", "reason": "access-gained", "changedAt": Self.at],
                    ["id": "d-lost", "reason": "access-lost"],
                    ["id": "d-del", "reason": "deleted"],
                ],
            ], to: client)
            await deliver(["type": "db3:changed", "changes": [["id": "d-more", "reason": "deleted"]], "more": true], to: client)
        }
        XCTAssertEqual(events.count, 2)
        let first = try XCTUnwrap(events.first)
        XCTAssertEqual(first.more, false)
        XCTAssertEqual(first.changes.map(\.id), ["d-mod", "d-gain", "d-lost", "d-del"])
        XCTAssertEqual(first.changes.map(\.reason), [.modified, .accessGained, .accessLost, .deleted])
        XCTAssertEqual(first.changes.map(\.changedAt), [Self.at, Self.at, nil, nil])
        XCTAssertEqual(first.changes.map(\.isRemoval), [false, false, true, true])
        XCTAssertEqual(events[1].more, true)
        XCTAssertEqual(events[1].changes, [Db3LiveChange(id: "d-more", reason: .deleted, changedAt: nil)])
    }

    // MARK: - Behavior 10

    func testASourceChangedFrameEmitsOneEventWhoseContainersPassToChanges() async throws {
        let (server, client) = try await connectedClient()
        defer { server.stop(); Task { await client.destroy() } }

        var db3Events: [Db3ChangedEvent] = []
        let events = await collectEvents(from: client.eventEmitter, event: SourceChangedEvent.self) {
            db3Events = await collectEvents(from: client.eventEmitter, event: Db3ChangedEvent.self) {
                await deliver([
                    "type": "source:changed",
                    "sources": [
                        ["appWide": true, "reason": "modified"],
                        ["groupType": "team", "groupId": "g-1", "reason": "access-gained"],
                        ["collectionId": "c-1", "reason": "access-lost"],
                    ],
                ], to: client)
            }
        }
        XCTAssertEqual(db3Events, [])
        XCTAssertEqual(events.count, 1)
        let event = try XCTUnwrap(events.first)
        XCTAssertEqual(event.more, false)
        XCTAssertEqual(event.sources, [
            Db3LiveSourceChange(container: .appWide, reason: .modified),
            Db3LiveSourceChange(container: .group(groupType: "team", groupId: "g-1"), reason: .accessGained),
            Db3LiveSourceChange(container: .collection(collectionId: "c-1"), reason: .accessLost),
        ])
        for source in event.sources {
            let options = Db3ChangesOptions(since: Self.at, source: source.container)
            XCTAssertEqual(options.source, source.container)
        }
    }

    // MARK: - Behavior 11

    func testAnUnknownReasonDecodesAsUnknownAndDoesNotSetMore() async throws {
        let (server, client) = try await connectedClient()
        defer { server.stop(); Task { await client.destroy() } }

        var sources: [SourceChangedEvent] = []
        let changes = await collectEvents(from: client.eventEmitter, event: Db3ChangedEvent.self) {
            sources = await collectEvents(from: client.eventEmitter, event: SourceChangedEvent.self) {
                await deliver([
                    "type": "db3:changed",
                    "changes": [
                        ["id": "d-a", "reason": "archived", "changedAt": Self.at],
                        ["id": "d-b", "reason": "archived"],
                    ],
                ], to: client)
                await deliver(["type": "source:changed", "sources": [["groupType": "team", "groupId": "g-1", "reason": "frozen"]]], to: client)
            }
        }
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes.first?.more, false)
        XCTAssertEqual(changes.first?.changes, [
            Db3LiveChange(id: "d-a", reason: .unknown("archived"), changedAt: Self.at),
            Db3LiveChange(id: "d-b", reason: .unknown("archived"), changedAt: nil),
        ])
        XCTAssertEqual(sources.count, 1)
        XCTAssertEqual(sources.first?.more, false)
        XCTAssertEqual(sources.first?.sources, [Db3LiveSourceChange(container: .group(groupType: "team", groupId: "g-1"), reason: .unknown("frozen"))])
    }

    func testAnEntryMissingARequiredFieldIsDroppedAndSetsMore() async throws {
        let (server, client) = try await connectedClient()
        defer { server.stop(); Task { await client.destroy() } }

        let malformed: [[String: Any]] = [
            ["reason": "modified", "changedAt": Self.at],
            ["id": "d-1", "changedAt": Self.at],
            ["id": "d-1", "reason": "modified"],
            ["id": "d-1", "reason": "access-gained", "changedAt": 17],
            ["id": 7, "reason": "deleted"],
        ]
        let events = await collectEvents(from: client.eventEmitter, event: Db3ChangedEvent.self) {
            for entry in malformed {
                await deliver(["type": "db3:changed", "changes": [entry]], to: client)
            }
        }
        XCTAssertEqual(events, Array(repeating: Db3ChangedEvent(changes: [], more: true), count: malformed.count))
    }

    func testAFrameWithoutItsListEmitsNothingLogsAWarningAndTheNextFrameStillEmits() async throws {
        let lines = LockedBox<[String]>([])
        Logger.lineForTest = { level, _, message in
            if level == .warn { lines.withValue { $0.append(message) } }
        }
        defer { Logger.lineForTest = nil }
        let (server, client) = try await connectedClient(logLevel: .warn)
        defer { server.stop(); Task { await client.destroy() } }

        var sources: [SourceChangedEvent] = []
        let changes = await collectEvents(from: client.eventEmitter, event: Db3ChangedEvent.self) {
            sources = await collectEvents(from: client.eventEmitter, event: SourceChangedEvent.self) {
                await deliver(["type": "db3:changed"], to: client)
                await deliver(["type": "db3:changed", "changes": ["id": "d-1"]], to: client)
                await deliver(["type": "source:changed", "sources": "app-wide"], to: client)
                await deliver(["type": "db3:changed", "changes": [["id": "d-next", "reason": "deleted"]]], to: client)
            }
        }
        XCTAssertEqual(sources, [])
        XCTAssertEqual(changes, [Db3ChangedEvent(changes: [Db3LiveChange(id: "d-next", reason: .deleted, changedAt: nil)], more: false)])
        XCTAssertEqual(lines.value.filter { $0.contains("db3:changed") }.count, 2)
        XCTAssertEqual(lines.value.filter { $0.contains("source:changed") }.count, 1)
        XCTAssertTrue(client.isConnected, "a malformed frame must not tear down the socket")
    }

    func testAnEmptyListEmitsOnlyWhenTheFrameSaysMore() async throws {
        let (server, client) = try await connectedClient()
        defer { server.stop(); Task { await client.destroy() } }

        var sources: [SourceChangedEvent] = []
        let changes = await collectEvents(from: client.eventEmitter, event: Db3ChangedEvent.self) {
            sources = await collectEvents(from: client.eventEmitter, event: SourceChangedEvent.self) {
                await deliver(["type": "db3:changed", "changes": [Any]()], to: client)
                await deliver(["type": "source:changed", "sources": [Any]()], to: client)
                await deliver(["type": "source:changed", "sources": [Any](), "more": true], to: client)
            }
        }
        XCTAssertEqual(changes, [])
        XCTAssertEqual(sources, [SourceChangedEvent(sources: [], more: true)])
    }

    // MARK: - Behavior 12

    func testTheTwoCasesAreAppendedAfterRequestTimingWithTheJsKeys() throws {
        XCTAssertEqual(JsBaoEvent.db3Changed.rawValue, "db3Changed")
        XCTAssertEqual(JsBaoEvent.sourceChanged.rawValue, "sourceChanged")
        XCTAssertEqual(Db3ChangedEvent.eventKey, .db3Changed)
        XCTAssertEqual(SourceChangedEvent.eventKey, .sourceChanged)
        XCTAssertFalse(swiftOnlyJsBaoEventKeys.contains("db3Changed"))
        XCTAssertFalse(swiftOnlyJsBaoEventKeys.contains("sourceChanged"))

        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/JsBaoClient/Types/Events.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "public enum JsBaoEvent: String"))
        let body = source[start.upperBound...]
        let end = try XCTUnwrap(body.range(of: "\n}\n"))
        let cases = body[..<end.lowerBound].split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("case ") }
        // Appended right after requestTiming, the last case before them, so no
        // earlier ordinal moved; a case appended later leaves this true.
        let at = try XCTUnwrap(cases.firstIndex(of: "case requestTiming"))
        XCTAssertEqual(Array(cases[(at + 1)...].prefix(2)), ["case db3Changed", "case sourceChanged"])
        // One earlier case, `db3UnsentWritesDropped`, was removed since (#7212).
        XCTAssertEqual(cases.firstIndex(of: "case db3Changed"), 63)
        XCTAssertEqual(cases.firstIndex(of: "case sourceChanged"), 64)
    }

    // MARK: - Edge cases

    func testBackToBackFramesEmitOneEventEachInArrivalOrder() async throws {
        let (server, client) = try await connectedClient()
        defer { server.stop(); Task { await client.destroy() } }

        let order = LockedBox<[String]>([])
        let a = client.eventEmitter.subscribe(Db3ChangedEvent.self) { e in order.withValue { $0.append("db3:\(e.changes.first?.id ?? "")") } }
        let b = client.eventEmitter.subscribe(SourceChangedEvent.self) { _ in order.withValue { $0.append("source") } }
        defer { a.cancel(); b.cancel() }
        await deliver(["type": "db3:changed", "changes": [["id": "d-1", "reason": "deleted"]]], to: client)
        await deliver(["type": "source:changed", "sources": [["collectionId": "c-1", "reason": "modified"]]], to: client)
        await deliver(["type": "db3:changed", "changes": [["id": "d-2", "reason": "access-lost"]]], to: client)
        XCTAssertEqual(order.value, ["db3:d-1", "source", "db3:d-2"])
    }

    func testExtraFieldsAreIgnoredAndTheEntryStillEmits() async throws {
        let (server, client) = try await connectedClient()
        defer { server.stop(); Task { await client.destroy() } }

        var sources: [SourceChangedEvent] = []
        let changes = await collectEvents(from: client.eventEmitter, event: Db3ChangedEvent.self) {
            sources = await collectEvents(from: client.eventEmitter, event: SourceChangedEvent.self) {
                await deliver(["type": "db3:changed", "changes": [["id": "d-1", "reason": "modified", "changedAt": Self.at, "hint": "title"]]], to: client)
                await deliver(["type": "source:changed", "sources": [["appWide": true, "reason": "modified", "count": 3]]], to: client)
            }
        }
        XCTAssertEqual(changes, [Db3ChangedEvent(changes: [Db3LiveChange(id: "d-1", reason: .modified, changedAt: Self.at)], more: false)])
        XCTAssertEqual(sources, [SourceChangedEvent(sources: [Db3LiveSourceChange(container: .appWide, reason: .modified)], more: false)])
    }

    func testAListenerAddedAfterAFrameHearsNothingForIt() async throws {
        let (server, client) = try await connectedClient()
        defer { server.stop(); Task { await client.destroy() } }

        await deliver(["type": "db3:changed", "changes": [["id": "d-1", "reason": "deleted"]]], to: client)
        await deliver(["type": "source:changed", "sources": [["collectionId": "c-1", "reason": "modified"]]], to: client)
        var sources: [SourceChangedEvent] = []
        let changes = await collectEvents(from: client.eventEmitter, event: Db3ChangedEvent.self) {
            sources = await collectEvents(from: client.eventEmitter, event: SourceChangedEvent.self) {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        XCTAssertEqual(changes, [])
        XCTAssertEqual(sources, [])
    }

    func testASourceEntryWithNoContainerFormIsDroppedAndSetsMore() async throws {
        let (server, client) = try await connectedClient()
        defer { server.stop(); Task { await client.destroy() } }

        let events = await collectEvents(from: client.eventEmitter, event: SourceChangedEvent.self) {
            await deliver(["type": "source:changed", "sources": [["reason": "modified"]]], to: client)
            await deliver(["type": "source:changed", "sources": [["groupId": "g-1", "reason": "modified"]]], to: client)
            await deliver(["type": "source:changed", "sources": [["groupType": "team", "groupId": "g-1"]]], to: client)
            await deliver(["type": "source:changed", "sources": [["appWide": false, "reason": "modified"], ["collectionId": "c-1", "reason": "modified"]]], to: client)
        }
        XCTAssertEqual(events, [
            SourceChangedEvent(sources: [], more: true),
            SourceChangedEvent(sources: [], more: true),
            SourceChangedEvent(sources: [], more: true),
            SourceChangedEvent(sources: [Db3LiveSourceChange(container: .collection(collectionId: "c-1"), reason: .modified)], more: true),
        ])
    }

    func testAMiddleEntryWithNoChangedAtIsDroppedKeepingTheOthersInOrder() async throws {
        let (server, client) = try await connectedClient()
        defer { server.stop(); Task { await client.destroy() } }

        let events = await collectEvents(from: client.eventEmitter, event: Db3ChangedEvent.self) {
            await deliver([
                "type": "db3:changed",
                "changes": [
                    ["id": "d-1", "reason": "access-gained", "changedAt": Self.at],
                    ["id": "d-2", "reason": "modified"],
                    ["id": "d-3", "reason": "modified", "changedAt": Self.at],
                ],
            ], to: client)
        }
        XCTAssertEqual(events, [Db3ChangedEvent(changes: [
            Db3LiveChange(id: "d-1", reason: .accessGained, changedAt: Self.at),
            Db3LiveChange(id: "d-3", reason: .modified, changedAt: Self.at),
        ], more: true)])
        for change in events.flatMap(\.changes) where change.reason == .modified || change.reason == .accessGained {
            XCTAssertNotNil(change.changedAt)
        }
    }
}

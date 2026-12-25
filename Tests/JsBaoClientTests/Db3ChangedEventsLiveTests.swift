import XCTest
@testable import JsBaoClient

/// #6886 behavior 18 — `Db3ChangedEvent` and `SourceChangedEvent` on Swift
/// clients against the dev server (project `db3-change-tracking` phase 3).
///
/// A reaching user's client receives a `Db3ChangedEvent` naming a db3 it
/// holds through a direct grant after a record write. Once the feed's state
/// probe reads idle and a non-reaching user's client has received the event
/// for a sentinel db3 that user created afterwards, the non-reaching client
/// has received nothing naming the first db3. A write to a db3 shared with the
/// reaching user's group delivers one `SourceChangedEvent` naming the group;
/// leaving the group delivers one with `.accessLost`; revoking the direct
/// grant delivers a change with `.accessLost` and nil `changedAt`. Three
/// write-to-event samples, taken with the default windows, are printed as
/// `[6886-event-latency]` (behavior 19). Local only: it drives the directory and the feed through their probes.
final class Db3ChangedEventsLiveTests: XCTestCase {

    private var ctx: TestContext!
    private var live: RecordLogLiveApp!

    /// Every feed event one client raised, with the time it arrived.
    private final class EventLog: @unchecked Sendable {
        private let entries = LockedBox<[(event: Any, at: Date)]>([])
        private var subscriptions: [EventSubscription] = []

        init(_ client: JsBaoClient) {
            let entries = entries
            subscriptions.append(client.eventEmitter.subscribe(Db3ChangedEvent.self) { e in entries.withValue { $0.append((e, Date())) } })
            subscriptions.append(client.eventEmitter.subscribe(SourceChangedEvent.self) { e in entries.withValue { $0.append((e, Date())) } })
        }

        var count: Int { entries.value.count }
        func since(_ from: Int) -> [(event: Any, at: Date)] { Array(entries.value.dropFirst(from)) }
        func changes(_ from: Int = 0) -> [Db3LiveChange] { since(from).compactMap { $0.event as? Db3ChangedEvent }.flatMap(\.changes) }
        func sources(_ from: Int = 0) -> [Db3LiveSourceChange] { since(from).compactMap { $0.event as? SourceChangedEvent }.flatMap(\.sources) }
        func sourceEvents(_ from: Int = 0) -> [SourceChangedEvent] { since(from).compactMap { $0.event as? SourceChangedEvent } }
        func names(_ id: String, from: Int = 0) -> Bool { changes(from).contains { $0.id == id } }
        func cancel() { subscriptions.forEach { $0.cancel() } }
    }

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        let app = try await ctx.createTestApp(name: "swift-db3-changed-6886")
        live = try RecordLogLiveApp(ctx: ctx, app: app)
        try await probe("POST", "ensure", ["force": true])
        try await until("the build", timeout: 120) { (try await self.probe("GET", "health"))["state"] as? String != "building" }
        // The 10 s cache of "no directory" runs out before any socket opens.
        try await Task.sleep(nanoseconds: 11_000_000_000)
        try await probe("POST", "switch", ["coalesceMs": 200])
        try await probe("POST", "feed-switch", ["batchMs": 500])
    }

    override func tearDown() async throws {
        await live?.destroy()
        await ctx?.cleanup()
    }

    @discardableResult
    private func probe(_ method: String, _ verb: String, _ body: [String: Any]? = nil) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "\(TestConfig.httpUrl)/test/db3-directory/\(live.app.appId)/\(verb)")!)
        request.httpMethod = method
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        XCTAssertLessThan(status, 300, "\(method) \(verb): \(String(decoding: data, as: UTF8.self))")
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    private func until(_ what: String, timeout: TimeInterval = 45, _ done: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if try await done() { return }
            if Date() > deadline { throw TestSetupError("\(what) did not happen within \(Int(timeout)) s") }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Run `step` until `done` holds, trying again every 15 s for at most 45 s:
    /// under load the applier can drop a forward, and events are not replayed.
    private func untilAfter(_ what: String, _ step: () async throws -> Void, _ done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(45)
        while true {
            try await step()
            let tryUntil = min(deadline, Date().addingTimeInterval(15))
            while Date() < tryUntil {
                if done() { return }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            if done() { return }
            if Date() >= deadline { throw TestSetupError("\(what) raised no event within 45 s") }
        }
    }

    private func app(_ method: String, _ path: String, _ jwt: String, _ body: [String: Any]? = nil) async throws -> [String: Any] {
        try await ctx.appRequest(method: method, appId: live.app.appId, path: path, body: body, jwt: jwt)
    }

    private func createDb3(_ jwt: String, _ title: String) async throws -> String {
        let created = try await app("POST", "/db3", jwt, ["title": title])
        return try XCTUnwrap(created["id"] as? String)
    }

    private func write(_ id: String) async throws {
        _ = try await app("POST", "/documents/\(id)/records/Note", live.app.ownerJWT, ["id": UUID().uuidString, "data": ["at": Date().timeIntervalSince1970]])
    }

    private func idle() async throws {
        try await until("an idle feed", timeout: 60) {
            let state = try await self.probe("GET", "feed-state")
            return ((state["buffer"] as? [Any]) ?? [1]).isEmpty && ((state["outbox"] as? [Any]) ?? []).isEmpty && state["alarmAt"] is NSNull
        }
    }

    /// A member with a connected client the feed has registered.
    private func member(_ name: String) async throws -> (user: TestUser, log: EventLog) {
        let user = try await ctx.createTestUser(appId: live.app.appId)
        let client = try await live.client(name, models: [], token: user.jwt)
        let log = EventLog(client)
        try await until("\(name)'s registration") {
            let state = try await self.probe("GET", "feed-state")
            return ((state["users"] as? [[String: Any]]) ?? []).contains { $0["userId"] as? String == user.userId }
        }
        return (user, log)
    }

    /// The feed is idle, then the user creates a db3 and its event arrives: nothing older can still come.
    private func sentinel(_ jwt: String, _ log: EventLog) async throws {
        try await idle()
        var id = ""
        try await untilAfter("the sentinel db3", { id = try await createDb3(jwt, "sentinel") }, { log.names(id) })
    }

    func testTheEventsReachTheClientTheyAreForAndNoOther() async throws {
        let owner = live.app.ownerJWT
        let (reacher, heard) = try await member("reacher")
        let (other, silent) = try await member("other")
        defer { heard.cancel(); silent.cancel() }

        // A direct grant, then a record write.
        let direct = try await createDb3(owner, "direct")
        try await untilAfter("the grant", {
            _ = try await app("PUT", "/documents/\(direct)/permissions", owner, ["userId": reacher.userId, "permission": "reader"])
        }, { heard.changes().contains { $0.id == direct && $0.reason == .accessGained } })
        try await idle()
        var from = heard.count
        try await untilAfter("the write", { try await write(direct) }, { heard.changes(from).contains { $0.id == direct && $0.reason == .modified } })
        let modified = try XCTUnwrap(heard.changes(from).first { $0.id == direct })
        XCTAssertNotNil(modified.changedAt)
        XCTAssertFalse(modified.isRemoval)

        // Three write-to-event samples (behavior 19), taken with the default
        // windows: the shortened ones set in setUp are cleared for them and
        // set again afterwards.
        try await probe("POST", "switch", ["coalesceMs": NSNull()])
        try await probe("POST", "feed-switch", ["batchMs": NSNull()])
        let windows = (try await probe("GET", "feed-switches"))["switches"] as? [String: Any] ?? [:]
        XCTAssertNil(windows["batchMs"], "the feed's window is the default for the samples: \(windows)")
        let applier = (try await probe("GET", "switches"))
        XCTAssertFalse(String(describing: applier).contains("coalesceMs"), "the applier's window is the default for the samples: \(applier)")
        var samples: [Int] = []
        for _ in 0..<3 {
            try await idle()
            from = heard.count
            try await write(direct)
            let written = Date()
            try await until("a sample's event", timeout: 45) { heard.changes(from).contains { $0.id == direct && $0.reason == .modified } }
            if let arrived = heard.since(from).first(where: { (($0.event as? Db3ChangedEvent)?.changes ?? []).contains { $0.id == direct } }) {
                samples.append(Int(arrived.at.timeIntervalSince(written) * 1000))
            }
        }
        print("[6886-event-latency] swift write-to-event (default windows): samples=\(samples) ms max=\(samples.max() ?? -1) ms")
        XCTAssertEqual(samples.count, 3)
        try await probe("POST", "switch", ["coalesceMs": 200])
        try await probe("POST", "feed-switch", ["batchMs": 500])

        // The non-reaching client heard nothing naming the db3.
        try await sentinel(other.jwt, silent)
        XCTAssertFalse(silent.names(direct), "the non-reaching client was told about \(direct)")

        // A write to a db3 shared with the reacher's group: one source event naming the group.
        let group = try await ctx.createGroup(app: live.app, name: "g-6886-\(UUID().uuidString.prefix(6))")
        let groupType = group.groupTypeSent ?? "group"
        try await untilAfter("the join", {
            _ = try await app("POST", "/groups/\(groupType)/\(group.groupId)/members", owner, ["userId": reacher.userId])
        }, { heard.sources().contains { $0.container == .group(groupType: groupType, groupId: group.groupId) && $0.reason == .accessGained } })
        let shared = try await createDb3(owner, "shared")
        _ = try await app("POST", "/documents/\(shared)/group-permissions", owner, ["groupType": groupType, "groupId": group.groupId, "permission": "reader"])
        try await idle()
        try await sentinel(reacher.jwt, heard)
        from = heard.count
        let inGroup = { (s: Db3LiveSourceChange) -> Bool in
            if case let .group(_, groupId) = s.container { return groupId == group.groupId }
            return false
        }
        try await untilAfter("the group's write", { try await write(shared) }, { heard.sources(from).contains { inGroup($0) && $0.reason == .modified } })
        try await sentinel(reacher.jwt, heard)
        XCTAssertEqual(heard.sourceEvents(from).filter { $0.sources.contains(where: inGroup) }.count, 1)
        XCTAssertFalse(heard.names(shared, from: from), "a group's db3 is not named one by one")

        // Leaving the group.
        from = heard.count
        try await untilAfter("the leave", {
            _ = try await app("DELETE", "/groups/\(groupType)/\(group.groupId)/members/\(reacher.userId)", owner)
        }, { heard.sources(from).contains { inGroup($0) && $0.reason == .accessLost } })

        // Revoking the direct grant.
        from = heard.count
        try await untilAfter("the revoke", {
            _ = try await app("DELETE", "/documents/\(direct)/permissions/\(reacher.userId)", owner)
        }, { heard.changes(from).contains { $0.id == direct && $0.reason == .accessLost } })
        let lost = try XCTUnwrap(heard.changes(from).first { $0.id == direct && $0.reason == .accessLost })
        XCTAssertNil(lost.changedAt)
        XCTAssertTrue(lost.isRemoval)
    }
}

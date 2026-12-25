import Foundation
import XCTest
@testable import JsBaoClient

/// The stale-write conformance suite's Swift side: the loader, the value
/// comparison, the save-name binding, and the scripted tier's step
/// interpreter. The scenarios are data in
/// `tests/fixtures/stale-writes-conformance/`; their README is the format's
/// reference, and js-bao's `tests/helpers/stale-conformance-6919.ts` is the
/// JS runner this one mirrors. Nothing here names a scenario: a runner knows
/// the step vocabulary and nothing else.
enum StaleConformance {
    /// The fixture directory, read through this file's path.
    static let directory: URL = {
        var root = URL(fileURLWithPath: #filePath)
        // .../swift-client/Tests/JsBaoClientTests/Helpers/<this file>
        for _ in 0..<5 { root.deleteLastPathComponent() }
        return root.appendingPathComponent("tests/fixtures/stale-writes-conformance")
    }()

    /// The step kinds and expectation kinds the scripted runner implements; they must equal `scripted.json`'s `vocabulary`.
    static let scriptedSteps = ["connect", "disconnect", "feed", "acknowledge", "commit", "stall", "kill", "restart", "resolver", "answer", "resolve", "mark", "expect"]
    static let scriptedExpectations = ["rows", "conflicts", "outcomes", "refusals", "resolverCalls", "sent", "stored"]

    /// A tier's file (or a self-test file) as JSON; throws when it is missing or not JSON.
    static func load(_ name: String) throws -> JSONValue {
        let url = directory.appendingPathComponent(name)
        let text = try String(contentsOf: url, encoding: .utf8)
        guard let json = JSONValue(jsonText: text) else { throw LoadError(path: url.path) }
        return json
    }

    struct LoadError: Error, CustomStringConvertible {
        let path: String
        var description: String { "\(path) is not JSON" }
    }

    /// The scenarios of a loaded file.
    static func scenarios(_ file: JSONValue) -> [JSONValue] { file["scenarios"]?.arrayValue ?? [] }

    /// The string-set fields of a file's model.
    static func sets(_ file: JSONValue) -> Set<String> {
        Set((file["model"]?["fields"]?.objectValue ?? [:]).filter { $0.value.stringValue == "stringset" }.keys)
    }

    /// Why a runner's run of a tier does not count, or `nil` when it counts.
    static func countProblem(ran: Int, total: Int, only: String?) -> String? {
        if let only, !only.isEmpty { return "STALE_CONFORMANCE_ONLY is set (\"\(only)\"): a filtered run does not count" }
        if ran != total { return "ran \(ran) of the file's \(total) scenarios" }
        return nil
    }

    /// A scenario that did not hold: its name, the step, and what differed.
    struct Failure: Error, CustomStringConvertible {
        let scenario: String
        let step: Int
        let kind: String
        let detail: String
        var description: String { "scenario \"\(scenario)\" step \(step) (\(kind)): \(detail)" }
    }

    // MARK: - Comparison

    static func text(_ value: JSONValue?) -> String {
        guard let value else { return "undefined" }
        return RecordLogJSON.text(value)
    }

    /// Whether `actual` matches `expected` by the suite's rules: a number
    /// equals a number of the same value; an expected `null` matches null or
    /// absent; on an object only the keys `expected` lists are compared
    /// (`exact`: every key, both ways); string-set fields (`sets`) compare as
    /// sorted members; a guard's `$and` clauses match in any order. Each
    /// difference is appended to `out`.
    static func match(_ expected: JSONValue, _ actual: JSONValue?, _ path: String, _ out: inout [String], exact: Bool = false, sets: Set<String> = []) {
        let field = path.split(separator: ".").last.map(String.init) ?? ""
        switch expected {
        case .null:
            if let actual, !actual.isNull { out.append("\(path): expected null, got \(text(actual))") }
        case .number(let want):
            if actual?.numberValue != want { out.append("\(path): expected \(text(expected)), got \(text(actual))") }
        case .array(let want):
            guard let got = actual?.arrayValue else { return out.append("\(path): expected a list, got \(text(actual))") }
            if field == "$and" {
                // A guard's clauses are judged together: they match in any order.
                guard want.count == got.count else { return out.append("\(path): expected \(text(expected)), got \(text(actual))") }
                var unused = Array(got.indices)
                for clause in want {
                    let found = unused.firstIndex { i in
                        var trial: [String] = []
                        match(clause, got[i], path, &trial, exact: exact, sets: sets)
                        return trial.isEmpty
                    }
                    guard let found else { return out.append("\(path): expected the clause \(text(clause)) among \(text(actual))") }
                    unused.remove(at: found)
                }
                return
            }
            let isSet = sets.contains(field) && want.allSatisfy { $0.stringValue != nil }
            let e = isSet ? want.sorted { ($0.stringValue ?? "") < ($1.stringValue ?? "") } : want
            let a = isSet ? got.sorted { ($0.stringValue ?? "") < ($1.stringValue ?? "") } : got
            guard e.count == a.count else { return out.append("\(path): expected \(text(.array(e))), got \(text(.array(a)))") }
            for (i, item) in e.enumerated() { match(item, a[i], "\(path)[\(i)]", &out, exact: exact, sets: sets) }
        case .object(let want):
            guard let got = actual?.objectValue else { return out.append("\(path): expected an object, got \(text(actual))") }
            if exact {
                for key in got.keys.sorted() where want[key] == nil {
                    out.append("\(path).\(key): not expected, got \(text(got[key]))")
                }
            }
            for key in want.keys.sorted() { match(want[key]!, got[key], "\(path).\(key)", &out, exact: exact, sets: sets) }
        default:
            if actual != expected { out.append("\(path): expected \(text(expected)), got \(text(actual))") }
        }
    }

    /// Names bound to the `saveId`s the client reports, both ways.
    struct SaveBindings {
        private var ids: [String: String] = [:]
        private var names: [String: String] = [:]

        /// Bind `name` to `saveId`, or report why it cannot be.
        mutating func bind(_ name: String, _ saveId: String, _ out: inout [String], _ at: String) {
            if let had = ids[name], had != saveId { return out.append("\(at): save \"\(name)\" was reported as \(had) and now as \(saveId)") }
            if let other = names[saveId], other != name { return out.append("\(at): \(saveId) is save \"\(other)\", reported here as \"\(name)\"") }
            ids[name] = saveId
            names[saveId] = name
        }

        func id(of name: String) -> String? { ids[name] }
    }

    /// A reported conflict as the comparison reads it: `saveId`, `records` (each `id`, `reason`, `fields`, `base`, `mine`, `current`) and `waiting`.
    static func json(_ conflict: StaleWriteConflict) -> JSONValue {
        var object: [String: JSONValue] = ["saveId": .string(conflict.saveId), "records": .array(conflict.records.map(\.json))]
        if let waiting = conflict.waiting { object["waiting"] = .array(waiting.map(json)) }
        return .object(object)
    }

    /// Compare a reported conflict list with an expected one: the same
    /// length, each save bound to its name in order, each record's listed parts matched.
    static func matchConflicts(
        _ expected: [JSONValue], _ actual: [JSONValue], _ path: String, _ out: inout [String], _ bindings: inout SaveBindings,
        sets: Set<String>, recordId: (String) -> String = { $0 }
    ) {
        guard expected.count == actual.count else {
            let want = expected.map { $0["save"]?.stringValue ?? "?" }.joined(separator: ", ")
            let got = actual.map { $0["saveId"]?.stringValue ?? "?" }.joined(separator: ", ")
            return out.append("\(path): expected \(expected.count) save(s) [\(want)], got \(actual.count) [\(got)]")
        }
        for (i, want) in expected.enumerated() {
            let got = actual[i]
            bindings.bind(want["save"]?.stringValue ?? "", got["saveId"]?.stringValue ?? "", &out, "\(path)[\(i)]")
            if let records = want["records"]?.arrayValue {
                let gotRecords = got["records"]?.arrayValue ?? []
                if records.count != gotRecords.count {
                    out.append("\(path)[\(i)].records: expected \(records.count) record(s), got \(gotRecords.count)")
                } else {
                    let anyReason = records.contains { $0["reason"] != nil }
                    for (j, record) in records.enumerated() {
                        let at = "\(path)[\(i)].records[\(j)]"
                        let gotRecord = gotRecords[j]
                        if let id = record["id"]?.stringValue { match(.string(recordId(id)), gotRecord["id"], "\(at).id", &out) }
                        if let reason = record["reason"] {
                            match(reason, gotRecord["reason"] ?? .null, "\(at).reason", &out)
                        } else if let reason = gotRecord["reason"], !reason.isNull, anyReason {
                            out.append("\(at).reason: expected none, got \(text(reason))")
                        }
                        if let fields = record["fields"]?.arrayValue {
                            let sorted = { (list: [JSONValue]) in JSONValue.array(list.sorted { ($0.stringValue ?? "") < ($1.stringValue ?? "") }) }
                            match(sorted(fields), sorted(gotRecord["fields"]?.arrayValue ?? []), "\(at).fields", &out)
                        }
                        for part in ["base", "mine", "current"] {
                            if let value = record[part] { match(value, gotRecord[part], "\(at).\(part)", &out, sets: sets) }
                        }
                    }
                }
            }
            if let waiting = want["waiting"]?.arrayValue {
                matchConflicts(waiting, got["waiting"]?.arrayValue ?? [], "\(path)[\(i)].waiting", &out, &bindings, sets: sets, recordId: recordId)
            }
        }
    }

    /// Compare a live `rows` expectation (one, or a list, each `on` the
    /// device, the room or both) with the device's and the room's rows, by
    /// record name; a record that is not there is `nil`.
    static func matchLiveRows(_ want: JSONValue, device: [String: JSONValue], room: [String: JSONValue], sets: Set<String>) -> [String] {
        var out: [String] = []
        for one in want.arrayValue ?? [want] {
            let on = one["on"]?.stringValue
            let sides = on == "device" ? ["device"] : on == "room" ? ["room"] : ["device", "room"]
            for side in sides {
                let rows = side == "device" ? device : room
                for (name, expected) in (one["records"]?.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) {
                    // `JSONValue` takes a `nil` literal as `.null`: a missing or null row is spelled `.none`.
                    let got: JSONValue? = rows[name].flatMap { $0.isNull ? Optional<JSONValue>.none : .some($0) }
                    if expected.isNull {
                        if let got { out.append("rows.\(side).\(name): expected no record, got \(text(got))") }
                    } else if got == nil {
                        out.append("rows.\(side).\(name): expected \(text(expected)), got no record")
                    } else {
                        match(expected, got, "rows.\(side).\(name)", &out, sets: sets)
                    }
                }
            }
        }
        return out
    }

    /// What a save's call came to, in the suite's words, and the `saveId` its error carries.
    static func outcome(_ result: Result<Void, Error>?) -> (name: String, saveId: String?) {
        guard let result else { return ("pending", nil) }
        switch result {
        case .success: return ("resolved", nil)
        case .failure(let error as StaleWriteUnresolved): return ("StaleWriteUnresolved", error.saveId)
        case .failure(let error as StaleWriteDiscarded): return ("StaleWriteDiscarded", error.saveId)
        case .failure(let error as JsBaoError): return ("refused:\(error.code.rawValue)", nil)
        case .failure(let error): return ("error:\(error)", nil)
        }
    }

    /// A scenario's answers (by save name) as the client's (by `saveId`).
    static func resolutions(_ answers: [JSONValue], model: String, idOf: (String) -> String?) -> Result<[StaleWriteResolution], ScriptProblem> {
        var out: [StaleWriteResolution] = []
        for answer in answers {
            let name = answer["save"]?.stringValue ?? ""
            guard let saveId = answer["saveId"]?.stringValue ?? idOf(name) else {
                return .failure(ScriptProblem(detail: "save \"\(name)\" is not bound to a saveId yet"))
            }
            if let take = answer["take"]?.stringValue {
                out.append(take == "mine" ? .mine(saveId) : .theirs(saveId))
            } else {
                let merged: [StaleWriteMergedRecord] = (answer["merged"]?.arrayValue ?? []).map { record in
                    let id = record["id"]?.stringValue ?? ""
                    if record["delete"]?.boolValue == true { return .delete(model: model, id: id) }
                    return .values(model: model, id: id, values: record["values"]?.objectValue ?? [:])
                }
                out.append(.merged(saveId, merged))
            }
        }
        return .success(out)
    }

    struct ScriptProblem: Error, CustomStringConvertible {
        let detail: String
        var description: String { detail }
    }
}

// MARK: - The scripted tier

/// A socket that keeps every frame it is handed. `stall` makes it stop
/// taking frames without the session being told; `kill` makes it drop
/// everything.
final class StaleConformanceConnection: RecordLogConnection, @unchecked Sendable {
    private let lock = NSLock()
    private var _frames: [[String: JSONValue]] = []
    private var _open = false
    private var _stalled = false
    private var _dead = false

    var frames: [[String: JSONValue]] { lock.withLock { _frames } }
    var isOpen: Bool {
        get { lock.withLock { _open } }
        set { lock.withLock { _open = newValue } }
    }
    func stall() { lock.withLock { _stalled = true } }
    func kill() { lock.withLock { _dead = true } }

    func send(_ frame: [String: JSONValue]) {
        lock.withLock {
            if !_dead { _frames.append(frame) }
        }
    }
    func connected() -> Bool { lock.withLock { _open && !_stalled && !_dead } }
    var fetchesArtifacts: Bool { false }
    func fetchArtifact(_ path: String) async throws -> Data { throw RecordLogArtifactError(status: 404, path: path) }
}

/// A resolver the scenario scripts: its calls, and the held ones waiting for an `answer` step.
final class StaleConformanceResolver: @unchecked Sendable {
    private let lock = NSLock()
    let mode: String
    private let calls: [JSONValue]
    private let answersFor: @Sendable (JSONValue, StaleWriteConflictEvent) -> [StaleWriteResolution]
    private var _events: [StaleWriteConflictEvent] = []
    private var held: [(event: StaleWriteConflictEvent, continuation: CheckedContinuation<[StaleWriteResolution], Error>)] = []
    private var call = 0

    struct Thrown: Error {}

    init(mode: String, calls: [JSONValue], answersFor: @escaping @Sendable (JSONValue, StaleWriteConflictEvent) -> [StaleWriteResolution]) {
        self.mode = mode
        self.calls = calls
        self.answersFor = answersFor
    }

    var events: [StaleWriteConflictEvent] { lock.withLock { _events } }
    var heldCount: Int { lock.withLock { held.count } }

    /// Release the oldest held call with `answers`; its event.
    func release(_ answers: (StaleWriteConflictEvent) -> [StaleWriteResolution]) -> Bool {
        guard let next = lock.withLock({ held.isEmpty ? nil : held.removeFirst() }) else { return false }
        next.continuation.resume(returning: answers(next.event))
        return true
    }

    var resolver: StaleWriteResolver {
        { [self] event in
            let scripted: JSONValue? = lock.withLock {
                _events.append(event)
                guard mode == "answer" else { return nil }
                defer { call += 1 }
                return call < calls.count ? calls[call] : nil
            }
            switch mode {
            case "throw": throw Thrown()
            case "omit": return []
            case "hold":
                return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[StaleWriteResolution], Error>) in
                    lock.withLock { held.append((event, continuation)) }
                }
            default:
                guard let scripted else { return [] }
                return answersFor(scripted, event)
            }
        }
    }
}

/// One process of the scripted tier: its own provider, binding and session over the device's one SQLite file.
final class StaleConformanceProcess: @unchecked Sendable {
    let provider: SQLiteStorageProvider
    let binding: RecordLogDocumentBinding
    let connection = StaleConformanceConnection()
    let state = RecordLogClientState()
    let refusals = LockedBox<[DocumentWriteRefusedEvent]>([])
    let resolver = LockedBox<StaleConformanceResolver?>(nil)
    /// Each named save's call: `nil` while it waits.
    let outcomes = LockedBox<[String: Result<Void, Error>]>([:])
    private(set) var killed = false
    private(set) var session: RecordLogSession!
    var writer: String { binding.writer }

    /// The product's waits, as the JS runner's session keeps them, with a
    /// short tick: a scenario's room answers when its next step feeds the
    /// answer, which may be later than a test's usual short drain wait.
    static let timings: RecordLogSessionTimings = {
        var timings = RecordLogSessionTimings()
        timings.tickMs = 1
        return timings
    }()

    init(path: String, documentId: String, clientId: String, schema: PrimitiveSchema) async throws {
        provider = SQLiteStorageProvider(path: path)
        try await provider.initialize(namespace: "conformance")
        binding = try RecordLogDocumentBinding(host: provider, documentId: documentId, clientId: clientId, logger: Logger(level: .none))
        try binding.registerModel(schema)
        let refusals = self.refusals
        binding.setRefusalReporter { event in refusals.withValue { $0.append(event) } }
        let connection = self.connection
        let resolver = self.resolver
        session = RecordLogSession(
            documentId: documentId, binding: binding,
            host: RecordLogSessionHost(
                connection: { connection }, declarations: { [:] },
                synced: { _ in }, syncFailed: { _, _ in },
                staleWriteResolver: { resolver.value?.resolver }
            ),
            timings: Self.timings, logger: Logger(level: .none), history: state.history(documentId)
        )
        await session.attach()
    }

    /// The process dies here: nothing of it runs again (``RecordLogSession/killForTest()``).
    func kill() async {
        killed = true
        connection.kill()
        await session.killForTest()
    }

    /// One save of `mutations`, named `name`; its entry's number.
    func commit(_ mutations: [RecordLogMutation], upsertOn: String?, as name: String?) throws -> Int {
        let seq = try binding.commit([RecordLogWrite(mutations: mutations, upsertOn: upsertOn)])[0].seq
        try binding.store.flush()
        if let name {
            let outcomes = self.outcomes
            let binding = self.binding
            Task {
                do {
                    try await binding.whenAcknowledged(seq)
                    outcomes.withValue { $0[name] = .success(()) }
                } catch {
                    outcomes.withValue { $0[name] = .failure(error) }
                }
            }
        }
        return seq
    }
}

/// The scripted tier's runner for one scenario of `file`.
///
/// Every step is run in turn; an `expect` is checked until it holds or its
/// time runs out, so the session's work started by earlier steps can finish.
/// Throws a ``StaleConformance/Failure`` naming the scenario, the step and
/// what differed.
final class StaleConformanceScriptedRunner: @unchecked Sendable {
    static let documentId = "01JD6919C0NF0RMANCEXXXXXXX"

    let file: JSONValue
    let scenario: JSONValue
    let name: String
    let model: String
    let sets: Set<String>
    let volatile: Set<String>
    let schema: PrimitiveSchema
    let path: String
    /// How long an `expect` waits for its expectations to hold.
    let patience: TimeInterval

    private let lock = NSLock()
    private var _bindings = StaleConformance.SaveBindings()
    /// Problems found off the step loop (a resolver call naming the wrong saves).
    private var _late: [String] = []
    private var seqs: [String: Int] = [:]
    private var writers = (first: "", second: "")
    private var markAt = 0
    private var acknowledged: Set<String> = []
    private var clientIds = 1
    private var clientId = "client-1"
    private var process: StaleConformanceProcess!
    private var all: [StaleConformanceProcess] = []
    /// The frames earlier processes on this device handed to the socket.
    private var earlier: [[String: JSONValue]] = []
    private var index = 0
    private var kind = ""

    init(file: JSONValue, scenario: JSONValue, path: String, patience: TimeInterval = 2) {
        self.file = file
        self.scenario = scenario
        self.path = path
        self.patience = patience
        name = scenario["name"]?.stringValue ?? "?"
        model = file["model"]?["name"]?.stringValue ?? "Sheet"
        sets = StaleConformance.sets(file)
        volatile = Set((file["volatile"]?.arrayValue ?? []).compactMap(\.stringValue))
        var fields: [String: FieldDescriptor] = ["id": FieldDescriptor(type: .id)]
        for (field, type) in file["model"]?["fields"]?.objectValue ?? [:] {
            switch type.stringValue {
            case "string": fields[field] = FieldDescriptor(type: .string)
            case "number": fields[field] = FieldDescriptor(type: .number)
            case "boolean": fields[field] = FieldDescriptor(type: .boolean)
            case "stringset": fields[field] = FieldDescriptor(type: .stringset)
            default: break // a point is kept in the row only, as the JS runner's model keeps it
            }
        }
        schema = PrimitiveSchema(name: model, fields: fields)
    }

    private var bindings: StaleConformance.SaveBindings {
        get { lock.withLock { _bindings } }
        set { lock.withLock { _bindings = newValue } }
    }

    private func fail(_ detail: String) -> StaleConformance.Failure {
        StaleConformance.Failure(scenario: name, step: index, kind: kind, detail: detail)
    }

    /// Run the scenario; throws a ``StaleConformance/Failure``.
    func run() async throws {
        process = try await StaleConformanceProcess(path: path, documentId: Self.documentId, clientId: clientId, schema: schema)
        all.append(process)
        writers.first = process.writer
        defer {
            let processes = all
            Task { for p in processes where !p.killed { await p.kill() } }
        }
        let steps = scenario["steps"]?.arrayValue ?? []
        for (i, step) in steps.enumerated() {
            index = i
            kind = step["do"]?.stringValue ?? ""
            try await perform(step)
        }
        for p in all where !p.killed { await p.kill() }
    }

    private func settle(_ ms: UInt64 = 10) async {
        try? await Task.sleep(nanoseconds: ms * 1_000_000)
    }

    private func frames() -> [[String: JSONValue]] { earlier + process.connection.frames }

    /// The entries handed to the socket from frame `from` on, writer named, volatile fields left out.
    private func sentSince(_ from: Int) -> [[String: JSONValue]] {
        var writer: JSONValue = .null
        var out: [[String: JSONValue]] = []
        for (i, frame) in frames().enumerated() {
            if frame["type"]?.stringValue == "record.open" { writer = frame["writer"] ?? .null }
            guard i >= from, frame["type"]?.stringValue == "record.entries" else { continue }
            for entry in frame["entries"]?.arrayValue ?? [] {
                var item: [String: JSONValue] = ["w": entry["w"] ?? writer]
                for (key, value) in entry.objectValue ?? [:] where key != "w" && !volatile.contains(key) { item[key] = value }
                out.append(item)
            }
        }
        return out
    }

    /// A scenario's value with its placeholders replaced; waits a little for a `$sent:<i>` not sent yet.
    private func resolve(_ value: JSONValue) async throws -> JSONValue {
        switch value {
        case .string(let s) where s.hasPrefix("$"):
            if s == "$writer" { return .string(writers.first) }
            if s == "$writer2" { return .string(writers.second) }
            if s == "$doc" { return .string(Self.documentId) }
            if s.hasPrefix("$seq:") {
                let save = String(s.dropFirst(5))
                guard let seq = seqs[save] else { throw fail("no entry number for \"\(save)\"") }
                return .number(Double(seq))
            }
            if s.hasPrefix("$sent:"), let i = Int(s.dropFirst(6)) {
                let deadline = Date().addingTimeInterval(patience)
                while true {
                    let entries = sentSince(markAt)
                    if i < entries.count, let seq = entries[i]["seq"] { return seq }
                    if Date() >= deadline { throw fail("no entry \(i) sent since the mark (\(entries.count) sent)") }
                    await settle(5)
                }
            }
            throw fail("unknown placeholder \(s)")
        case .array(let items):
            var out: [JSONValue] = []
            for item in items { out.append(try await resolve(item)) }
            return .array(out)
        case .object(let object):
            var out: [String: JSONValue] = [:]
            for (key, item) in object { out[key] = try await resolve(item) }
            return .object(out)
        default:
            return value
        }
    }

    private func answers(_ list: [JSONValue]) throws -> [StaleWriteResolution] {
        let bound = bindings
        switch StaleConformance.resolutions(list, model: model, idOf: { bound.id(of: $0) }) {
        case .success(let out): return out
        case .failure(let problem): throw fail(problem.detail)
        }
    }

    /// Bind a resolver call's saves to the names the scenario gives them; problems are reported at the next expect.
    private func bind(_ saves: [JSONValue]?, _ event: StaleWriteConflictEvent) -> [String] {
        guard let saves else { return [] }
        var out: [String] = []
        if saves.count != event.conflicts.count {
            out.append("the resolver was called with \(event.conflicts.count) save(s), the scenario names \(saves.count)")
            return out
        }
        lock.withLock {
            for (i, save) in saves.enumerated() { _bindings.bind(save.stringValue ?? "", event.conflicts[i].saveId, &out, "resolver call") }
        }
        return out
    }

    private func newResolver(_ step: JSONValue) {
        let mode = step["mode"]?.stringValue ?? "none"
        guard mode != "none" else {
            process.resolver.value = nil
            return
        }
        let model = self.model
        let resolver = StaleConformanceResolver(mode: mode, calls: step["calls"]?.arrayValue ?? []) { [self] call, event in
            let problems = bind(call["saves"]?.arrayValue, event)
            let bound = bindings
            switch StaleConformance.resolutions(call["answers"]?.arrayValue ?? [], model: model, idOf: { bound.id(of: $0) }) {
            case .success(let out):
                lock.withLock { _late.append(contentsOf: problems) }
                return out
            case .failure(let problem):
                lock.withLock { _late.append(contentsOf: problems + [problem.detail]) }
                return []
            }
        }
        process.resolver.value = resolver
    }

    private func perform(_ step: JSONValue) async throws {
        let p = process!
        switch kind {
        case "connect":
            p.connection.isOpen = true
            await p.session.start()
            await settle()
        case "disconnect":
            p.connection.isOpen = false
            await p.session.disconnected()
            p.state.forgetOpenSendTimes()
            await settle()
        case "stall":
            p.connection.stall()
        case "kill":
            await p.kill()
            await settle()
        case "restart":
            if !p.killed { await p.kill() }
            earlier += p.connection.frames
            // `same` keeps the id of the process it replaces; `new` takes an id no earlier process used.
            if step["clientId"]?.stringValue == "new" {
                clientIds += 1
                clientId = "client-\(clientIds)"
            }
            process = try await StaleConformanceProcess(path: path, documentId: Self.documentId, clientId: clientId, schema: schema)
            all.append(process)
            if step["clientId"]?.stringValue == "new" { writers.second = process.writer }
        case "feed":
            var frame = try await resolve(step["frame"] ?? .null).objectValue ?? [:]
            if let type = frame["type"]?.stringValue, let defaults = file["frameDefaults"]?[type]?.objectValue {
                frame = defaults.merging(frame) { _, own in own }
            }
            frame["documentId"] = .string(Self.documentId)
            await p.session.receive(frame)
            await settle()
        case "acknowledge":
            // The room applies every entry sent since the mark that it has not answered, in order.
            await settle()
            var l = step["from"]?.wholeNumber ?? 0
            let changes = try await resolve(step["changes"] ?? .array([]))
            for entry in sentSince(markAt) {
                let key = "\(text(entry["w"])):\(text(entry["seq"]))"
                if acknowledged.contains(key) { continue }
                acknowledged.insert(key)
                let result: JSONValue = .object(["l": .number(Double(l)), "e": 2, "changes": changes, "w": entry["w"] ?? .null, "seq": entry["seq"] ?? .null])
                l += 1
                await p.session.receive(["type": "record.results", "results": .array([result]), "documentId": .string(Self.documentId)])
                await settle()
            }
        case "commit":
            var mutations: [RecordLogMutation] = []
            for m in step["mutations"]?.arrayValue ?? [] {
                guard let mutation = RecordLogMutation(json: try await resolve(m)) else { throw fail("not a wire mutation: \(text(m))") }
                mutations.append(mutation)
            }
            let save = step["as"]?.stringValue
            let seq: Int
            do {
                seq = try p.commit(mutations, upsertOn: step["upsertOn"]?.stringValue, as: save)
            } catch {
                throw fail("the save was refused at commit: \(error)")
            }
            if let save { seqs[save] = seq }
            await settle()
        case "resolver":
            newResolver(step)
        case "answer":
            let deadline = Date().addingTimeInterval(patience)
            while p.resolver.value?.heldCount ?? 0 == 0 {
                if Date() >= deadline { throw fail("no resolver call is held") }
                await settle(5)
            }
            let saves = step["saves"]?.arrayValue
            let list = step["answers"]?.arrayValue ?? []
            var problem: String?
            _ = p.resolver.value?.release { [self] event in
                let problems = bind(saves, event)
                if !problems.isEmpty { problem = problems.joined(separator: "; ") }
                do { return try answers(list) } catch {
                    problem = "\(error)"
                    return []
                }
            }
            if let problem { throw fail(problem) }
            await settle(60)
        case "resolve":
            let list = try answers(step["answers"]?.arrayValue ?? [])
            var error: Error?
            do { try await p.session.resolveStaleWriteConflicts(list) } catch let thrown { error = thrown }
            await settle(60)
            if let rejects = step["rejects"]?.stringValue {
                guard let error else { throw fail("resolve was expected to reject naming \(rejects), and resolved") }
                if !"\(error)".contains(rejects) { throw fail("resolve rejected without naming \(rejects): \(error)") }
            } else if let error {
                throw fail("resolve rejected: \(error)")
            }
        case "mark":
            await settle()
            markAt = frames().count
        case "expect":
            try await expect(step)
        default:
            throw fail("unknown step kind")
        }
    }

    private func text(_ value: JSONValue?) -> String { StaleConformance.text(value) }

    /// Check every expectation of `step`, again and again until they hold or the time runs out.
    private func expect(_ step: JSONValue) async throws {
        let deadline = Date().addingTimeInterval(patience)
        while true {
            var trial = bindings
            let out = try await check(step, &trial)
            if out.isEmpty {
                bindings = trial
                return
            }
            if Date() >= deadline { throw fail(out.joined(separator: "; ")) }
            await settle(10)
        }
    }

    private func check(_ step: JSONValue, _ bindings: inout StaleConformance.SaveBindings) async throws -> [String] {
        let p = process!
        var out: [String] = lock.withLock { _late }
        if let rows = step["rows"] {
            for (id, want) in (rows["records"]?.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) {
                let got = try p.binding.store.read(model: model, id: id)
                if want.isNull {
                    if let got { out.append("rows.\(id): expected no record, got \(text(.object(got)))") }
                } else if let got {
                    StaleConformance.match(want, .object(got), "rows.\(id)", &out, sets: sets)
                } else {
                    out.append("rows.\(id): expected \(text(want)), got no record")
                }
            }
        }
        if let conflicts = step["conflicts"] {
            let listed = try p.binding.store.staleConflicts().map(StaleConformance.json)
            StaleConformance.matchConflicts(conflicts.arrayValue ?? [], listed, "conflicts", &out, &bindings, sets: sets)
        }
        if let calls = step["resolverCalls"] {
            let want = calls.arrayValue ?? []
            let events = p.resolver.value?.events ?? []
            if events.count != want.count {
                out.append("resolverCalls: expected \(want.count) call(s), got \(events.count)")
            } else {
                for (i, call) in want.enumerated() {
                    StaleConformance.matchConflicts(call.arrayValue ?? [], events[i].conflicts.map(StaleConformance.json), "resolverCalls[\(i)]", &out, &bindings, sets: sets)
                }
            }
        }
        if let outcomes = step["outcomes"] {
            let held = p.outcomes.value
            for (save, want) in (outcomes.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) {
                guard seqs[save] != nil else { throw fail("no call for save \"\(save)\" in this process") }
                let got = StaleConformance.outcome(held[save])
                if got.name != want.stringValue { out.append("outcomes.\(save): expected \(want.stringValue ?? text(want)), got \(got.name)") }
                if let saveId = got.saveId { bindings.bind(save, saveId, &out, "outcomes.\(save)") }
            }
        }
        if let refusals = step["refusals"] {
            let codes = p.refusals.value.map { JSONValue.string($0.error.code.rawValue) }
            StaleConformance.match(refusals, .array(codes), "refusals", &out)
        }
        if let sent = step["sent"] {
            let want = try await resolve(sent).arrayValue ?? []
            let got = sentSince(markAt)
            if want.count != got.count {
                out.append("sent: expected \(want.count) entr(ies), got \(got.count): \(text(.array(got.map(JSONValue.object))))")
            } else {
                for (i, item) in want.enumerated() {
                    var actual = got[i]
                    if item["seq"] == nil { actual["seq"] = nil }
                    StaleConformance.match(item, .object(actual), "sent[\(i)]", &out, exact: true)
                }
            }
        }
        if let stored = step["stored"] {
            let doc = Self.documentId
            let got: JSONValue = try p.binding.store.readView { sql in
                func count(_ table: String) throws -> JSONValue {
                    let rows = try sql.rows("SELECT COUNT(*) AS n FROM \(table) WHERE doc_id = ?", [.text(doc)])
                    if case .integer(let n)? = rows.first?["n"] { return .number(Double(n)) }
                    return .null
                }
                let states = try sql.rows("SELECT state FROM record_log_stale_saves WHERE doc_id = ? ORDER BY ord", [.text(doc)])
                    .map { JSONValue.string($0["state"].stringValue ?? "") }
                return .object([
                    "saves": try count("record_log_stale_saves"), "bases": try count("record_log_stale_bases"),
                    "keys": try count("record_log_stale_save_keys"), "sent": try count("record_log_sent"),
                    "states": .array(states),
                ])
            }
            StaleConformance.match(stored, got, "stored", &out)
        }
        return out
    }
}

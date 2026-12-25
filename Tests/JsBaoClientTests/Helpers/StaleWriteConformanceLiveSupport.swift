import Foundation
import XCTest
@testable import JsBaoClient

extension StaleConformance {
    /// The step kinds and expectation kinds the live runner implements; they must equal `live.json`'s `vocabulary`.
    static let liveSteps = [
        "seed", "offline", "online", "create", "save", "increment", "delete", "other", "passFloor", "setWireVersion", "staleWrites",
        "resolver", "answer", "resolve", "close", "open", "restart", "signOutWipeAndSignIn", "settle", "expect",
    ]
    static let liveExpectations = ["rows", "conflicts", "outcomes", "refusals", "resolverCalls"]

    /// A value the room's records route answered (`JSONSerialization`'s `Any`) as JSON.
    static func json(any value: Any?) -> JSONValue {
        switch value {
        case nil, is NSNull: return .null
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
            return .number(number.doubleValue)
        case let string as String: return .string(string)
        case let list as [Any]: return .array(list.map { json(any: $0) })
        case let object as [String: Any]: return .object(object.mapValues { json(any: $0) })
        default: return .null
        }
    }
}

/// The live tier's runner for one scenario of `live.json`: the Swift
/// client's public API against the real room on the dev server. Two clients
/// share a new db3: `x`, the client under test, over a file of its own so it
/// can restart, and `y`, the other client whose writes the `other` steps
/// make. The room's `rotate`, `checkpoint`, `state` and `set-wire-version`
/// test routes stand in for time passing and for an older room.
///
/// It knows the step vocabulary and names no scenario (js-bao's
/// `tests/helpers/stale-conformance-live-6919.ts` is the JS twin). Record
/// names map to ids made here; save names bind to the `saveId`s the client reports.
@available(*, deprecated)
final class StaleConformanceLiveRunner: @unchecked Sendable {
    static let model = "rl_conf6919"

    let live: RecordLogLiveApp
    let file: JSONValue
    let scenario: JSONValue
    let name: String
    let sets: Set<String>
    let fields: [String]
    let schema: PrimitiveSchema
    /// How long a live expectation or a settle waits before its scenario fails.
    let stepSeconds: TimeInterval

    private let lock = NSLock()
    private var _bindings = StaleConformance.SaveBindings()
    private var _late: [String] = []
    private let suffix = String(UUID().uuidString.prefix(6)).lowercased()
    private var index = 0
    private var kind = ""
    private var documentId = ""
    private var xFile = ""
    private var staleWrites = Db3StaleWrites.resend
    private var x: JsBaoClient!
    private var y: JsBaoClient!
    private var xOpen = false
    private let refusals = LockedBox<[String]>([])
    private var subscription: EventSubscription?
    private let outcomes = LockedBox<[String: Result<Void, Error>]>([:])
    private var tracked: Set<String> = []
    private var resolver: StaleConformanceResolver?
    private var stopResolver: (@Sendable () -> Void)?

    init(live: RecordLogLiveApp, file: JSONValue, scenario: JSONValue, stepSeconds: TimeInterval = 60) {
        self.live = live
        self.file = file
        self.scenario = scenario
        self.stepSeconds = stepSeconds
        name = scenario["name"]?.stringValue ?? "?"
        sets = StaleConformance.sets(file)
        let declared = file["model"]?["fields"]?.objectValue ?? [:]
        fields = declared.keys.sorted()
        var descriptors: [String: FieldDescriptor] = ["id": FieldDescriptor(type: .id)]
        for (field, type) in declared {
            switch type.stringValue {
            case "number": descriptors[field] = FieldDescriptor(type: .number)
            case "boolean": descriptors[field] = FieldDescriptor(type: .boolean)
            case "stringset": descriptors[field] = FieldDescriptor(type: .stringset)
            default: descriptors[field] = FieldDescriptor(type: .string)
            }
        }
        schema = PrimitiveSchema(name: Self.model, fields: descriptors)
    }

    private var bindings: StaleConformance.SaveBindings {
        get { lock.withLock { _bindings } }
        set { lock.withLock { _bindings = newValue } }
    }

    private func fail(_ detail: String) -> StaleConformance.Failure {
        StaleConformance.Failure(scenario: name, step: index, kind: kind, detail: detail)
    }

    private func idOf(_ record: String) -> String { "cf-\(record)-\(suffix)" }

    private func text(_ value: JSONValue?) -> String { StaleConformance.text(value) }

    /// Wait until `condition` holds; throws naming `what` when the step's time runs out.
    private func until(_ what: String, _ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(stepSeconds)
        while true {
            if try await condition() { return }
            if Date() >= deadline { throw fail("timed out after \(Int(stepSeconds)) s waiting for \(what)") }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func binding(_ client: JsBaoClient) throws -> RecordLogDocumentBinding {
        guard let binding = client.recordLogBinding(documentId) else { throw fail("the db3 is not bound on the client") }
        return binding
    }

    private func member(_ client: JsBaoClient) throws -> DynamicModel {
        guard let member = client.sharedModel(Self.model)?.member(docId: documentId) else { throw fail("the db3 is not open on the client") }
        return member
    }

    /// Until `client` holds no unjudged entry of its own writer.
    private func settled(_ client: JsBaoClient) async throws {
        try await until("the client's entries to settle") {
            let binding = try self.binding(client)
            return try binding.store.pendingOf(binding.writer).isEmpty
        }
    }

    private func newClient() async throws -> JsBaoClient {
        let client = try await live.client("x", models: [schema], file: xFile, staleWrites: staleWrites)
        let refusals = self.refusals
        refusals.value = []
        subscription = client.eventEmitter.subscribe(DocumentWriteRefusedEvent.self) { event in
            refusals.withValue { $0.append(event.error.code.rawValue) }
        }
        return client
    }

    /// Run the scenario; throws a ``StaleConformance/Failure``. The caller destroys the clients (`live.destroy()`).
    func run() async throws {
        let steps = scenario["steps"]?.arrayValue ?? []
        if let first = steps.first, first["do"]?.stringValue == "staleWrites", first["mode"]?.stringValue == "refuse" { staleWrites = .refuse }
        xFile = live.file("x")
        x = try await newClient()
        documentId = try await live.createDocument(x)
        y = try await live.client("y", models: [schema])
        try await live.open(x, documentId)
        try await live.open(y, documentId)
        xOpen = true
        defer {
            stopResolver?()
            subscription?.cancel()
        }
        for (i, step) in steps.enumerated() {
            index = i
            kind = step["do"]?.stringValue ?? ""
            do {
                try await perform(step)
            } catch let failure as StaleConformance.Failure {
                throw failure
            } catch {
                throw fail("\(error)")
            }
        }
    }

    /// A record's values as the scenario writes them: `fields` set (a `null`
    /// left out of the values, so the save clears it), string-set members of
    /// `add` and `remove` changed from `held`; and the fields the write
    /// assigns, the save's `changedFields`, as js-bao's assignments are.
    private func values(_ step: JSONValue, held: PrimitiveRecord?) -> (values: [String: PrimitiveValue], assigned: Set<String>) {
        var out: [String: PrimitiveValue] = [:]
        var assigned: Set<String> = []
        for (field, value) in step["fields"]?.objectValue ?? [:] {
            assigned.insert(field)
            switch value {
            case .string(let s): out[field] = .string(s)
            case .number(let n): out[field] = .number(n)
            case .bool(let b): out[field] = .boolean(b)
            case .array(let members): out[field] = .stringset(Set(members.compactMap(\.stringValue)))
            default: break // null: assigned with no value, so cleared
            }
        }
        let add = (step["add"]?.arrayValue ?? []).compactMap(\.stringValue)
        let remove = (step["remove"]?.arrayValue ?? []).compactMap(\.stringValue)
        if !add.isEmpty || !remove.isEmpty, let field = sets.sorted().first {
            var members: Set<String>
            if case .stringset(let set)? = out[field] {
                members = set
            } else if assigned.contains(field) {
                members = [] // the step cleared the set before adding to it
            } else if case .stringset(let set)? = held?[field] {
                members = set
            } else {
                members = []
            }
            members.formUnion(add)
            members.subtract(remove)
            out[field] = .stringset(members)
            assigned.insert(field)
        }
        return (out, assigned)
    }

    /// One write by `client` through the public write API, `condition` and
    /// `confirm` passed as the step gives them. Returns once the write is
    /// committed on the device (or has finished, as a write that changes
    /// nothing does without an entry), with the task of the public call,
    /// whose result is the write's outcome.
    private func write(_ client: JsBaoClient, _ step: JSONValue) async throws -> Task<Void, Error> {
        let model = try member(client)
        let binding = try binding(client)
        let seq = binding.marks.nextSeq
        let record = step["record"]?.stringValue ?? ""
        let id = idOf(record)
        let condition = step["condition"]?.objectValue
        let confirm = step["confirm"]?.boolValue == true
        let options = Db3WriteOptions(condition: condition, confirm: confirm)
        let what = step["do"]?.stringValue ?? ""
        var held: PrimitiveRecord?
        switch what {
        case "create", "increment":
            break
        case "save", "delete":
            held = model.find(id: id)
            guard held != nil else { throw fail("record \"\(record)\" is not on the device") }
        default:
            throw fail("unknown write \(text(step["do"]))")
        }
        let (values, assigned) = self.values(step, held: held)
        let by = (step["by"]?.objectValue ?? [:]).compactMapValues(\.numberValue)
        let done = LockedBox(false)
        let task = Task<Void, Error> {
            defer { done.value = true }
            switch what {
            case "create":
                if condition == nil, !confirm {
                    _ = try model.create(id: id, values: values)
                } else {
                    _ = try await model.save(id: id, values: values, options: options)
                }
            case "save":
                if condition == nil, !confirm {
                    _ = try model.save(id: id, values: values, changedFields: assigned)
                } else {
                    _ = try await model.save(id: id, values: values, changedFields: assigned, options: options)
                }
            case "increment":
                let _: [String: Double] = try await model.increment(id: id, fields: by, options: options)
            default:
                try await model.delete(id: id, options: options)
            }
        }
        // The public call commits before it waits for the room; the entry's number marks that point.
        let deadline = Date().addingTimeInterval(stepSeconds)
        while binding.marks.nextSeq <= seq, !done.value {
            if Date() >= deadline { throw fail("timed out after \(Int(stepSeconds)) s waiting for the write to commit") }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        return task
    }

    /// A row as the suite compares it: the model's fields, an empty string set read as none.
    private func plain(_ row: [String: JSONValue]?) -> JSONValue {
        guard let row else { return .null }
        var out: [String: JSONValue] = [:]
        for field in fields {
            let value = row[field] ?? .null
            if sets.contains(field) {
                let members = value.arrayValue ?? []
                out[field] = members.isEmpty ? .null : .array(members)
            } else {
                out[field] = value
            }
        }
        return .object(out)
    }

    private func plain(_ record: PrimitiveRecord?) -> JSONValue {
        guard let record else { return .null }
        var row: [String: JSONValue] = [:]
        for field in fields {
            switch record[field] {
            case .string(let s)?, .id(let s)?, .date(let s)?: row[field] = .string(s)
            case .number(let n)?: row[field] = .number(n)
            case .boolean(let b)?: row[field] = .bool(b)
            case .stringset(let members)?: row[field] = .array(members.sorted().map(JSONValue.string))
            default: row[field] = .null
            }
        }
        return plain(row)
    }

    private func normalized(_ conflict: StaleWriteConflict) -> JSONValue {
        var object: [String: JSONValue] = [
            "saveId": .string(conflict.saveId),
            "records": .array(conflict.records.map { record in
                var item = record.json.objectValue ?? [:]
                item["base"] = plain(record.base)
                item["mine"] = plain(record.mine)
                item["current"] = plain(record.current)
                return .object(item)
            }),
        ]
        if let waiting = conflict.waiting { object["waiting"] = .array(waiting.map(normalized)) }
        return .object(object)
    }

    private func answers(_ list: [JSONValue]) throws -> [StaleWriteResolution] {
        let bound = bindings
        let mapped = list.map { answer -> JSONValue in
            guard var object = answer.objectValue, let merged = object["merged"]?.arrayValue else { return answer }
            object["merged"] = .array(merged.map { record in
                guard var r = record.objectValue, let id = r["id"]?.stringValue else { return record }
                r["id"] = .string(idOf(id))
                return .object(r)
            })
            return .object(object)
        }
        switch StaleConformance.resolutions(mapped, model: Self.model, idOf: { bound.id(of: $0) }) {
        case .success(let out): return out
        case .failure(let problem): throw fail(problem.detail)
        }
    }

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

    private func dropResolver() {
        stopResolver?()
        stopResolver = nil
        resolver = nil
    }

    private func perform(_ step: JSONValue) async throws {
        switch kind {
        case "staleWrites":
            break // a client option: applied when the client was made
        case "seed":
            let records = step["records"]?.objectValue ?? [:]
            let model = try member(x)
            for (record, values) in records.sorted(by: { $0.key < $1.key }) {
                _ = try model.create(id: idOf(record), values: self.values(.object(["fields": values]), held: nil).values)
            }
            try await settled(x)
            let other = try member(y)
            try await until("the other client to hold the seed") { records.keys.allSatisfy { other.find(id: self.idOf($0)) != nil } }
        case "offline":
            await x.goOffline()
        case "online":
            await x.goOnline()
        case "create", "save", "increment", "delete":
            let call = try await write(x, step)
            if let save = step["as"]?.stringValue {
                // The save's outcome is the public call's own result.
                tracked.insert(save)
                let outcomes = self.outcomes
                Task {
                    do {
                        try await call.value
                        outcomes.withValue { $0[save] = .success(()) }
                    } catch {
                        outcomes.withValue { $0[save] = .failure(error) }
                    }
                }
            } else {
                try await call.value
            }
        case "other":
            try await write(y, step["write"] ?? .null).value
            try await settled(y)
        case "passFloor":
            // Others write records of their own, then the room's floor passes every client that was away.
            let other = try member(y)
            for i in 0..<3 { _ = try other.create(values: ["f": .string("floor \(i)")]) }
            try await settled(y)
            var keep: [String: Any] = [:]
            if step["keepWriters"]?.boolValue != false { keep["keepWriters"] = true }
            if step["floor"]?.stringValue == "cursor" {
                let room = try await live.route(documentId, "state")
                _ = try await live.route(documentId, "checkpoint", keep.merging(["epochFloor": 0, "cursorFloor": room["lsn"] as? Int ?? 0]) { a, _ in a })
            } else {
                _ = try await live.route(documentId, "rotate")
                _ = try await live.route(documentId, "rotate")
                _ = try await live.route(documentId, "checkpoint", keep.merging(["epochFloor": 1, "cursorFloor": 0]) { a, _ in a })
            }
        case "setWireVersion":
            _ = try await live.route(documentId, "set-wire-version", ["wireVersion": step["wireVersion"]?.wholeNumber ?? 0])
        case "resolver":
            dropResolver()
            let mode = step["mode"]?.stringValue ?? "none"
            guard mode != "none" else { return }
            let made = StaleConformanceResolver(mode: mode, calls: step["calls"]?.arrayValue ?? []) { [self] call, event in
                let problems = bind(call["saves"]?.arrayValue, event)
                do {
                    let out = try answers(call["answers"]?.arrayValue ?? [])
                    lock.withLock { _late.append(contentsOf: problems) }
                    return out
                } catch {
                    lock.withLock { _late.append(contentsOf: problems + ["\(error)"]) }
                    return []
                }
            }
            resolver = made
            stopResolver = x.onStaleWriteConflict(made.resolver)
        case "answer":
            guard let resolver else { throw fail("no resolver call is held") }
            try await until("a held resolver call") { resolver.heldCount > 0 }
            let saves = step["saves"]?.arrayValue
            let list = step["answers"]?.arrayValue ?? []
            var problem: String?
            _ = resolver.release { [self] event in
                let problems = bind(saves, event)
                if !problems.isEmpty { problem = problems.joined(separator: "; ") }
                do { return try answers(list) } catch {
                    problem = "\(error)"
                    return []
                }
            }
            if let problem { throw fail(problem) }
        case "resolve":
            let list = try answers(step["answers"]?.arrayValue ?? [])
            var error: Error?
            do { try await x.resolveStaleWriteConflicts(documentId: documentId, list) } catch let thrown { error = thrown }
            if let rejects = step["rejects"]?.stringValue {
                guard let error else { throw fail("resolve was expected to reject naming \(rejects), and resolved") }
                if !"\(error)".contains(rejects) { throw fail("resolve rejected without naming \(rejects): \(error)") }
            } else if let error {
                throw fail("resolve rejected: \(error)")
            }
        case "close":
            _ = await x.closeDocument(documentId)
            xOpen = false
        case "open":
            try await live.open(x, documentId)
            xOpen = true
        case "restart", "signOutWipeAndSignIn":
            if kind == "signOutWipeAndSignIn" { try await x.logout(wipeLocal: true) }
            dropResolver()
            subscription?.cancel()
            outcomes.value = [:]
            tracked = []
            await x.destroy()
            x = try await newClient()
            xOpen = false
        case "settle":
            if xOpen { try await settled(x) }
            try await settled(y)
        case "expect":
            try await expect(step)
        default:
            throw fail("unknown step kind")
        }
    }

    /// Wait until every expectation of `step` holds, or fail with what still differs.
    private func expect(_ step: JSONValue) async throws {
        let deadline = Date().addingTimeInterval(stepSeconds)
        while true {
            var trial = bindings
            let out = try await differences(step, &trial)
            if out.isEmpty {
                bindings = trial
                return
            }
            if Date() >= deadline { throw fail("after \(Int(stepSeconds)) s: \(out.joined(separator: "; "))") }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    private func differences(_ step: JSONValue, _ bindings: inout StaleConformance.SaveBindings) async throws -> [String] {
        var out: [String] = lock.withLock { _late }
        if let rows = step["rows"] {
            var names: Set<String> = []
            for one in rows.arrayValue ?? [rows] { names.formUnion((one["records"]?.objectValue ?? [:]).keys) }
            let roomRows = try await live.roomRows(documentId, Self.model)
            var device: [String: JSONValue] = [:]
            var room: [String: JSONValue] = [:]
            let model = xOpen ? try member(x) : nil
            for record in names {
                device[record] = model.map { plain($0.find(id: idOf(record))) } ?? .null
                room[record] = roomRows[idOf(record)].map { plain(StaleConformance.json(any: $0).objectValue) } ?? .null
            }
            out += StaleConformance.matchLiveRows(rows, device: device, room: room, sets: sets)
        }
        if let conflicts = step["conflicts"] {
            let listed = try await x.staleWriteConflicts(documentId: documentId).map(normalized)
            StaleConformance.matchConflicts(conflicts.arrayValue ?? [], listed, "conflicts", &out, &bindings, sets: sets, recordId: idOf)
        }
        if let calls = step["resolverCalls"] {
            let want = calls.arrayValue ?? []
            let events = resolver?.events ?? []
            if events.count != want.count {
                out.append("resolverCalls: expected \(want.count) call(s), got \(events.count)")
            } else {
                for (i, call) in want.enumerated() {
                    StaleConformance.matchConflicts(
                        call.arrayValue ?? [], events[i].conflicts.map(normalized), "resolverCalls[\(i)]", &out, &bindings, sets: sets, recordId: idOf
                    )
                }
            }
        }
        if let outcomes = step["outcomes"] {
            let held = self.outcomes.value
            for (save, want) in (outcomes.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) {
                guard tracked.contains(save) else { throw fail("no call for save \"\(save)\" in this process") }
                let got = StaleConformance.outcome(held[save])
                if got.name != want.stringValue {
                    out.append("outcomes.\(save): expected \(want.stringValue ?? text(want)), got \(got.name)")
                } else if let saveId = got.saveId {
                    bindings.bind(save, saveId, &out, "outcomes.\(save)")
                }
            }
        }
        if let codes = step["refusals"] {
            StaleConformance.match(codes, .array(refusals.value.map(JSONValue.string)), "refusals", &out)
        }
        return out
    }
}

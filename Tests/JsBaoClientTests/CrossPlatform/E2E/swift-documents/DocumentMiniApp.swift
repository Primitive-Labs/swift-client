// The Swift participant of the three-way document E2E (README.md, "The
// document session protocol"): the real Swift client in a command-line
// process, driven by one JSON request per stdin line and answering one JSON
// line per request on stdout. Its first line is {"ready":true}. The driver is
// the Android client's `ThreeWayDocumentLiveTests`, which builds this target
// with `swift build --product E2EDocumentMiniApp` and runs it beside the
// Kotlin mini-app and the JS client peer.
//
// The client keeps everything in memory: nothing is written inside the
// checkout. Updates and state vectors travel as base64. A client started with
// `"db3": true` keeps its db3 stores in SQLite under a temporary directory
// outside the checkout (a db3 does not sync on `.memory` storage), removed
// when the client is destroyed; the db3 ops write and read a db3's records.
// Schemas registered with `db3Register` (TOML) before `start` are the
// client's models: `db3Query`, `db3Count` and `db3Aggregate` read a db3
// through `client.codegen` scoped to it, as the generated models do.

import Foundation
import JsBaoClient
import YSwift
import Yniffi

/// The document calls of the Swift client are deprecated in favour of db3;
/// this harness exercises them on purpose, so its entry point is marked too
/// and the build stays warning-free.
@available(*, deprecated, message: "Drives the deprecated document API of the Swift client on purpose.")
@main
enum DocumentMiniApp {
    static func main() async {
        let session = DocumentSession()
        emit(["ready": true])
        while let line = readLine(strippingNewline: true) {
            if line.isEmpty { continue }
            do {
                guard let data = line.data(using: .utf8),
                      let request = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let op = request["op"] as? String
                else {
                    throw MiniAppError("a request must be a JSON object with an op")
                }
                emit(["ok": try await session.handle(op, request)])
            } catch {
                emit(["error": "\(error)"])
            }
        }
        await session.destroy()
        exit(0)
    }

    static func emit(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: []) else { return }
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
    }
}

struct MiniAppError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// One client and the documents it opened, by id.
@available(*, deprecated, message: "Drives the deprecated document API of the Swift client on purpose.")
final class DocumentSession {
    private var client: JsBaoClient?
    private var documents: [String: YDocument] = [:]
    private var directory: URL?
    private var schemas: [String: PrimitiveSchema] = [:]
    private var schemaOrder: [String] = []

    func handle(_ op: String, _ request: [String: Any]) async throws -> [String: Any] {
        switch op {
        case "start":
            let options = JsBaoClientOptions(
                apiUrl: try string(request, "apiUrl"),
                wsUrl: try string(request, "wsUrl"),
                appId: try string(request, "appId"),
                token: try string(request, "token"),
                globalAdminAppId: try string(request, "globalAdminAppId"),
                storageConfig: try storage(db3: request["db3"] as? Bool == true)
            )
            let started = JsBaoClient(options: options)
            client = started
            // A db3's store opens with the storage provider's database.
            if directory != nil {
                started.registerModels(schemaOrder.compactMap { schemas[$0] })
                _ = await started.waitForStorageReady()
            }
            try await started.connect()
            try await waitFor("the Swift client's connection") { started.isConnected }
            return [:]
        case "open":
            let id = try string(request, "documentId")
            let wait = (request["waitForLoad"] as? String) == "local" ? WaitForLoadMode.local : .network
            documents[id] = try await requireClient().openDocument(id, options: OpenDocumentOptions(waitForLoad: wait))
            return [:]
        case "close":
            let id = try string(request, "documentId")
            _ = await (try requireClient()).closeDocument(id)
            documents[id] = nil
            return [:]
        case "goOffline":
            try requireClient().setNetworkMode(.offline)
            return [:]
        case "goOnline":
            try requireClient().setNetworkMode(.online)
            return [:]
        case "edit":
            let doc = try document(request)
            let transactions = request["transactions"] as? [[[String: Any]]] ?? []
            for edits in transactions {
                try transact(doc) { txn in try Edits.apply(edits, txn) }
            }
            return [:]
        case "apply":
            let doc = try document(request)
            let update = try bytes(request, "update")
            try transact(doc) { txn in try txn.transactionApplyUpdate(update: update) }
            return [:]
        case "content":
            return Contents.read(try document(request), request)
        case "encodeState":
            let doc = try document(request)
            return ["update": base64(doc.transactSync { $0.transactionEncodeStateAsUpdate() })]
        case "stateVector":
            let doc = try document(request)
            return ["stateVector": base64(doc.transactSync { $0.transactionStateVector() })]
        case "diff":
            let doc = try document(request)
            let vector = try bytes(request, "stateVector")
            let diff = try transact(doc) { try $0.transactionEncodeStateAsUpdateFromSv(stateVector: vector) }
            return ["update": base64(diff)]
        case "applyToFresh":
            let fresh = YDocument()
            let update = try bytes(request, "update")
            try transact(fresh) { txn in try txn.transactionApplyUpdate(update: update) }
            var answer = Contents.read(fresh, request)
            answer["stateVector"] = base64(fresh.transactSync { $0.transactionStateVector() })
            answer["update"] = base64(fresh.transactSync { $0.transactionEncodeStateAsUpdate() })
            return answer
        case "db3Subscribe":
            let subscription = try requireClient().db3.subscribe(try string(request, "documentId"))
            try await subscription.ready()
            return [:]
        case "db3Put":
            let records = try requireClient().db3.records(try string(request, "documentId"))
            let model = try string(request, "model")
            for row in request["rows"] as? [[String: Any]] ?? [] {
                try await records.put(model, try Db3Values.record(row), confirm: true)
            }
            return [:]
        case "db3Patch":
            let records = try requireClient().db3.records(try string(request, "documentId"))
            let data = try Db3Values.record(request["data"] as? [String: Any] ?? [:])
            _ = try await records.patch(try string(request, "model"), id: try string(request, "id"), data, confirm: true)
            return [:]
        case "db3Delete":
            let records = try requireClient().db3.records(try string(request, "documentId"))
            try await records.delete(try string(request, "model"), id: try string(request, "id"), confirm: true)
            return [:]
        case "db3Rows":
            let records = try requireClient().db3.records(try string(request, "documentId"))
            let model = try string(request, "model")
            var rows: [Any] = []
            var cursor: String?
            repeat {
                let page = try records.query(model, nil, options: QueryOptions(limit: 500, cursor: cursor))
                rows.append(contentsOf: try page.data.map { try Db3Values.json($0.raw) })
                cursor = page.hasMore ? page.nextCursor : nil
            } while cursor != nil
            return ["rows": rows]
        case "db3Register":
            guard client == nil else { throw MiniAppError("db3Register must come before start") }
            for schema in try TomlSchemaLoader.load(tomlString: try string(request, "toml")) {
                if schemas[schema.name] == nil { schemaOrder.append(schema.name) }
                schemas[schema.name] = schema
            }
            return ["models": schemaOrder]
        case "db3Query":
            let id = try string(request, "documentId")
            let schema = try registered(request)
            let codegen = try requireClient().codegen
            let options = request["options"] as? [String: Any] ?? [:]
            let sort = (options["sort"] as? [[Any]])?.compactMap { pair -> (String, Int)? in
                guard pair.count == 2, let field = pair[0] as? String, let direction = pair[1] as? Int else { return nil }
                return (field, direction)
            }
            let queryOptions = QueryOptions(sortOrder: sort, limit: options["limit"] as? Int, db3: [id])
            let filter = try Wire.filter(request["filter"])
            let includes = try (request["include"] as? [[String: Any]] ?? []).map { try include($0) }
            let rows = includes.isEmpty
                ? try codegen.query(schema, filter: filter, options: queryOptions)
                : try codegen.query(schema, filter: filter, options: queryOptions, include: includes)
            return ["rows": try rows.map { try Db3Values.json($0) }]
        case "db3Count":
            let id = try string(request, "documentId")
            return ["count": try requireClient().codegen.count(try registered(request), filter: try Wire.filter(request["filter"]), options: QueryOptions(db3: [id]))]
        case "db3Aggregate":
            let id = try string(request, "documentId")
            let rows = try requireClient().codegen.aggregate(try registered(request), options: try Wire.aggregate(request["options"] as? [String: Any] ?? [:], db3: id))
            return ["rows": try rows.map { try Db3Values.json($0) }]
        case "destroy":
            await destroy()
            return [:]
        default:
            throw MiniAppError("unknown op \(op)")
        }
    }

    func destroy() async {
        if let client { await client.destroy() }
        client = nil
        documents = [:]
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil
    }

    /// Memory, or for db3 work SQLite in a new temporary directory outside the checkout.
    private func storage(db3: Bool) throws -> StorageConfig {
        guard db3 else { return .memory }
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("jsbao-swift-db3-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        directory = made
        return .sqlite(directory: made.appendingPathComponent("client.sqlite").path)
    }

    /// The registered schema `request["model"]` names.
    private func registered(_ request: [String: Any]) throws -> PrimitiveSchema {
        let name = try string(request, "model")
        guard let schema = schemas[name] else { throw MiniAppError("no registered model \(name): send db3Register first") }
        return schema
    }

    /// An include spec as the room takes it, as an `Include` over a registered model.
    private func include(_ spec: [String: Any]) throws -> Include {
        let target = try requireClient().codegen.includeTarget(for: try registered(["model": spec["model"] as Any]))
        guard let kind = (spec["type"] as? String).flatMap(IncludeKind.init(rawValue:)) else { throw MiniAppError("an include needs a type") }
        return Include(
            type: kind, target: target, sourceField: spec["sourceField"] as? String, foreignKey: spec["foreignKey"] as? String,
            filter: try Wire.filter(spec["filter"]), sort: spec["sort"] as? [String: Int],
            limit: spec["limit"] as? Int, projection: spec["projection"] as? [String: Int], resultKey: spec["as"] as? String,
            include: try (spec["include"] as? [[String: Any]])?.map { try include($0) }
        )
    }

    private func requireClient() throws -> JsBaoClient {
        guard let client else { throw MiniAppError("no client: send start first") }
        return client
    }

    private func document(_ request: [String: Any]) throws -> YDocument {
        let id = try string(request, "documentId")
        guard let doc = documents[id] else { throw MiniAppError("no open document \(id)") }
        return doc
    }

    private func waitFor(_ what: String, timeout: TimeInterval = 15, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { throw MiniAppError("\(what) did not happen within \(Int(timeout)) s") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

/// The protocol's edit shapes (the JS peer's `Edit`), applied in one transaction.
enum Edits {
    static func apply(_ edits: [[String: Any]], _ txn: YrsTransaction) throws {
        for edit in edits {
            let name = try string(edit, "name")
            switch edit["type"] as? String {
            case "text":
                let text = txn.transactionGetOrInsertText(name: name)
                if let insert = edit["insert"] as? [String: Any] {
                    text.insert(tx: txn, index: try uint(insert, "index"), chunk: try string(insert, "text"))
                }
                if let delete = edit["delete"] as? [String: Any] {
                    text.removeRange(tx: txn, start: try uint(delete, "index"), length: try uint(delete, "length"))
                }
            case "map":
                let map = txn.transactionGetOrInsertMap(name: name)
                if let set = edit["set"] as? [String: Any] {
                    map.insert(tx: txn, key: try string(set, "key"), value: try string(set, "value"))
                }
                if let key = edit["delete"] as? String {
                    _ = try map.remove(tx: txn, key: key)
                }
            case "array":
                let array = txn.transactionGetOrInsertArray(name: name)
                if let insert = edit["insert"] as? [String: Any] {
                    array.insertRange(tx: txn, index: try uint(insert, "index"), values: insert["values"] as? [String] ?? [])
                }
                if let delete = edit["delete"] as? [String: Any] {
                    array.removeRange(tx: txn, index: try uint(delete, "index"), len: try uint(delete, "length"))
                }
            default:
                throw MiniAppError("unknown edit type \(edit["type"] ?? "nil")")
            }
        }
    }
}

/// A db3 row between the protocol's JSON and the Swift client's values: an
/// array is a string set; a number, string, boolean or null is itself.
enum Db3Values {
    static func record(_ row: [String: Any]) throws -> [String: DocumentRecordValue] {
        var record: [String: DocumentRecordValue] = [:]
        for (field, value) in row {
            switch value {
            case is NSNull: record[field] = .null
            case let flag as NSNumber where CFGetTypeID(flag) == CFBooleanGetTypeID(): record[field] = .bool(flag.boolValue)
            case let number as NSNumber: record[field] = .number(number.doubleValue)
            case let text as String: record[field] = .string(text)
            case let members as [String]: record[field] = .stringSet(members)
            default: throw MiniAppError("field \(field) holds a value a db3 row cannot carry")
            }
        }
        return record
    }

    static func json(_ row: [String: JSONValue]) throws -> Any {
        let data = try JSONEncoder().encode(row)
        return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }
}

/// Query inputs as the room's request JSON carries them, read into the client's types.
enum Wire {
    /// A filter object (absent: none).
    static func filter(_ value: Any?) throws -> DocumentFilter? {
        guard let value, !(value is NSNull) else { return nil }
        let data = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])
        guard case .object(let object) = try JSONDecoder().decode(JSONValue.self, from: data) else {
            throw MiniAppError("a filter must be a JSON object")
        }
        return object
    }

    /// An aggregate request's options, scoped to `db3`.
    static func aggregate(_ options: [String: Any], db3: String) throws -> AggregateOptions {
        let groupBy: [AggregateGroupBy] = try (options["groupBy"] as? [Any] ?? []).map { level in
            if let field = level as? String { return .field(field) }
            guard let object = level as? [String: Any], let field = object["field"] as? String else { throw MiniAppError("a groupBy level must be a field or an object") }
            if let contains = object["contains"] as? String { return .stringSetMembership(field: field, contains: contains) }
            guard let period = (object["period"] as? String).flatMap(DatePeriod.init(rawValue:)) else { throw MiniAppError("a groupBy object needs contains or period") }
            return .datePeriod(field: field, period: period)
        }
        let operations: [AggregateOperation] = try (options["operations"] as? [[String: Any]] ?? []).map { op in
            guard let type = (op["type"] as? String).flatMap(AggregateOperation.OperationType.init(rawValue:)) else { throw MiniAppError("an operation needs a type") }
            return AggregateOperation(type: type, field: op["field"] as? String, outputField: op["outputField"] as? String)
        }
        let sort = (options["sort"] as? [String: Any]).flatMap { sort in
            (sort["field"] as? String).map { AggregateSort(field: $0, direction: sort["direction"] as? Int ?? 1) }
        }
        return AggregateOptions(
            groupBy: groupBy, operations: operations, filter: try filter(options["filter"]), sort: sort,
            limit: options["limit"] as? Int, db3: [db3]
        )
    }
}

/// The named texts, maps (entries as JSON) and arrays (elements as JSON) of a document.
enum Contents {
    static func read(_ doc: YDocument, _ request: [String: Any]) -> [String: Any] {
        let textNames = request["text"] as? [String] ?? []
        let mapNames = request["map"] as? [String] ?? []
        let arrayNames = request["array"] as? [String] ?? []
        return doc.transactSync { txn in
            var text: [String: Any] = [:]
            for name in textNames { text[name] = txn.transactionGetText(name: name)?.getString(tx: txn) ?? "" }
            var map: [String: Any] = [:]
            for name in mapNames {
                let collector = MapCollector()
                txn.transactionGetMap(name: name)?.each(tx: txn, delegate: collector)
                map[name] = collector.entries
            }
            var array: [String: Any] = [:]
            for name in arrayNames { array[name] = txn.transactionGetArray(name: name)?.toA(tx: txn) ?? [] }
            return ["text": text, "map": map, "array": array]
        }
    }
}

final class MapCollector: YrsMapKvIteratorDelegate, @unchecked Sendable {
    var entries: [String: String] = [:]
    func call(key: String, value: String) { entries[key] = value }
}

/// A raw yrs transaction of [doc] whose body may throw, under the document's FFI lock.
func transact<T>(_ doc: YDocument, _ body: (YrsTransaction) throws -> T) throws -> T {
    try doc.withExclusiveAccess {
        let txn = doc.document.transact(origin: nil)
        defer { txn.free() }
        return try body(txn)
    }
}

func string(_ object: [String: Any], _ key: String) throws -> String {
    guard let value = object[key] as? String else { throw MiniAppError("\(key) must be a string") }
    return value
}

func uint(_ object: [String: Any], _ key: String) throws -> UInt32 {
    guard let value = object[key] as? Int, value >= 0 else { throw MiniAppError("\(key) must be a non-negative integer") }
    return UInt32(value)
}

func bytes(_ object: [String: Any], _ key: String) throws -> [UInt8] {
    guard let data = Data(base64Encoded: try string(object, key)) else { throw MiniAppError("\(key) is not base64") }
    return [UInt8](data)
}

func base64(_ bytes: [UInt8]) -> String { Data(bytes).base64EncodedString() }

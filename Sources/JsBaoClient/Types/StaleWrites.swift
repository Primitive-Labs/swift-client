import Foundation

// Saves a db3 holds offline past the room's offline window come back refused
// as stale (`DOCUMENT_OFFLINE_WINDOW_EXPIRED`, `DOCUMENT_EPOCH_FROZEN`). By
// default the client re-sends each, guarded so it lands only on the rows it
// was written over; a save another client's change reaches goes to
// resolution instead. These are the names an app reads and answers that by.

/// What a db3 does with saves the room refuses for coming back after the
/// offline window (``JsBaoClientOptions/staleWrites``).
public enum Db3StaleWrites: String, Sendable, Equatable {
    /// Re-send each save, guarded on the rows it was written over; a save
    /// another client's change reaches goes to resolution. The default.
    case resend
    /// Hand every such save back through `db3:write-refused`, with the
    /// refusal's code, as clients before re-sending did.
    case refuse
}

/// Why a record of a save refused as stale is in conflict.
public enum StaleWriteReason: String, Sendable, Equatable, Codable {
    /// Another client changed a field the save writes.
    case changed
    /// Another client deleted the record the save patches, increments or deletes.
    case deleted
    /// Another client created the record the save creates.
    case exists
    /// The save cannot be re-sent guarded: the room is too old for the
    /// guard's operators, or the guard is past the limits a room judges.
    case unsupported
    /// The save may have reached the room before going offline, and carries
    /// an increment, so whether it applied cannot be told.
    case ambiguous
}

/// One record of a save in conflict, as the conflict list carries it.
public struct StaleWriteConflictRecord: Sendable, Equatable {
    /// The record's model.
    public let model: String
    /// The record's id.
    public let id: String
    /// The row the save was written over, `nil` for no live record.
    public let base: [String: JSONValue]?
    /// The row the save leaves, `nil` for a delete.
    public let mine: [String: JSONValue]?
    /// The row the room holds now, `nil` for no live record.
    public let current: [String: JSONValue]?
    /// The fields whose values differ between `base` and `current` among those
    /// the save writes; empty on a record that is not in conflict.
    public let fields: [String]
    /// Why the record is in conflict; `nil` on a record of the save that is not.
    public let reason: StaleWriteReason?

    /// A conflict record; the client makes these, an app reads them.
    public init(
        model: String, id: String, base: [String: JSONValue]?, mine: [String: JSONValue]?,
        current: [String: JSONValue]?, fields: [String] = [], reason: StaleWriteReason? = nil
    ) {
        self.model = model
        self.id = id
        self.base = base
        self.mine = mine
        self.current = current
        self.fields = fields
        self.reason = reason
    }
}

/// A save refused as stale that waits for an answer, with every record it writes.
public struct StaleWriteConflict: Sendable, Equatable {
    /// The save's id: `<writer>:<seq>` of the entry the app wrote.
    public let saveId: String
    /// Every record the save writes, those in conflict carrying a `reason`.
    public let records: [StaleWriteConflictRecord]
    /// The later saves on its records that wait behind it, in order; `nil`
    /// on a save that is itself waiting.
    public let waiting: [StaleWriteConflict]?

    /// A conflict; the client makes these, an app reads them.
    public init(saveId: String, records: [StaleWriteConflictRecord], waiting: [StaleWriteConflict]? = nil) {
        self.saveId = saveId
        self.records = records
        self.waiting = waiting
    }
}

/// A save refused as stale entered the conflict list: the call that made it
/// ends with this error, and the save stays in
/// `staleWriteConflicts(documentId:)` until it is answered.
public struct StaleWriteUnresolved: Error, Sendable, Equatable {
    /// The db3 the save was made in.
    public let documentId: String
    /// The save's id in the conflict list.
    public let saveId: String

    /// The error for `saveId` of `documentId`.
    public init(documentId: String, saveId: String) {
        self.documentId = documentId
        self.saveId = saveId
    }
}

/// A save refused as stale was answered "theirs": dropped. The call that made
/// it ends with this error.
public struct StaleWriteDiscarded: Error, Sendable, Equatable {
    /// The db3 the save was made in.
    public let documentId: String
    /// The save's id.
    public let saveId: String

    /// The error for `saveId` of `documentId`.
    public init(documentId: String, saveId: String) {
        self.documentId = documentId
        self.saveId = saveId
    }
}

/// The conflicts one judging pass found in a db3, handed to the resolver.
public struct StaleWriteConflictEvent: Sendable, Equatable {
    /// The db3.
    public let documentId: String
    /// Each save in conflict, in its order, with every record it writes.
    public let conflicts: [StaleWriteConflict]

    /// An event; the client makes these, a resolver reads them.
    public init(documentId: String, conflicts: [StaleWriteConflict]) {
        self.documentId = documentId
        self.conflicts = conflicts
    }
}

/// One record of a merged answer: the values to write to it, or its deletion.
public enum StaleWriteMergedRecord: Sendable, Equatable {
    /// Write these values to the record (a string set as an array of its
    /// members), creating it when it is gone.
    case values(model: String, id: String, values: [String: JSONValue])
    /// Delete the record.
    case delete(model: String, id: String)

    /// The record's model.
    public var model: String {
        switch self {
        case .values(let model, _, _), .delete(let model, _): return model
        }
    }

    /// The record's id.
    public var id: String {
        switch self {
        case .values(_, let id, _), .delete(_, let id): return id
        }
    }
}

/// An answer to a save in conflict, by its `saveId`:
///
/// - ``mine(_:)`` re-sends the save as it is, over what others wrote (a
///   record others deleted is created again with the save's values);
/// - ``theirs(_:)`` drops the save; its call throws ``StaleWriteDiscarded``;
/// - ``merged(_:_:)`` replaces the save with one that writes these records
///   and leaves the save's other records as they are. It applies only if
///   nobody changes them again first; otherwise the save comes back to
///   resolution with the new rows.
///
/// ```swift
/// client.setStaleWriteResolver { event in
///     event.conflicts.map { .theirs($0.saveId) }
/// }
/// ```
public struct StaleWriteResolution: Sendable, Equatable {
    /// What the answer does with the save.
    public enum Answer: Sendable, Equatable {
        /// Re-send the save as the app wrote it.
        case mine
        /// Drop the save.
        case theirs
        /// Write these records instead.
        case merged([StaleWriteMergedRecord])
    }

    /// The save answered.
    public let saveId: String
    /// The answer.
    public let answer: Answer

    /// The answer `answer` to save `saveId`.
    public init(saveId: String, answer: Answer) {
        self.saveId = saveId
        self.answer = answer
    }

    /// Re-send save `saveId` as the app wrote it.
    public static func mine(_ saveId: String) -> StaleWriteResolution { StaleWriteResolution(saveId: saveId, answer: .mine) }

    /// Drop save `saveId`.
    public static func theirs(_ saveId: String) -> StaleWriteResolution { StaleWriteResolution(saveId: saveId, answer: .theirs) }

    /// Replace save `saveId` with one writing `records`.
    public static func merged(_ saveId: String, _ records: [StaleWriteMergedRecord]) -> StaleWriteResolution {
        StaleWriteResolution(saveId: saveId, answer: .merged(records))
    }
}

/// The app's answer to the conflicts of a judging pass: one resolution per
/// save it answers. A save it leaves out, or every save when it throws,
/// enters the conflict list.
public typealias StaleWriteResolver = @Sendable (StaleWriteConflictEvent) async throws -> [StaleWriteResolution]

extension StaleWriteMergedRecord {
    /// js-bao's `{ model, id, values }` or `{ model, id, delete: true }`.
    var json: JSONValue {
        switch self {
        case .values(let model, let id, let values): return ["model": .string(model), "id": .string(id), "values": .object(values)]
        case .delete(let model, let id): return ["model": .string(model), "id": .string(id), "delete": true]
        }
    }

    init?(json: JSONValue?) {
        guard let model = json?["model"]?.stringValue, let id = json?["id"]?.stringValue else { return nil }
        if json?["delete"]?.boolValue == true {
            self = .delete(model: model, id: id)
        } else if let values = json?["values"]?.objectValue {
            self = .values(model: model, id: id, values: values)
        } else {
            return nil
        }
    }

    var key: RecordLogRecordKey { RecordLogRecordKey(model: model, id: id) }
}

extension StaleWriteResolution {
    /// js-bao's `{ saveId, take }` or `{ saveId, merged }`, as a listed save's detail keeps it.
    var json: JSONValue {
        switch answer {
        case .mine: return ["saveId": .string(saveId), "take": "mine"]
        case .theirs: return ["saveId": .string(saveId), "take": "theirs"]
        case .merged(let records): return ["saveId": .string(saveId), "merged": .array(records.map(\.json))]
        }
    }

    init?(json: JSONValue?) {
        guard let saveId = json?["saveId"]?.stringValue else { return nil }
        switch json?["take"]?.stringValue {
        case "mine": self.init(saveId: saveId, answer: .mine)
        case "theirs": self.init(saveId: saveId, answer: .theirs)
        default:
            guard let records = json?["merged"]?.arrayValue else { return nil }
            self.init(saveId: saveId, answer: .merged(records.compactMap { StaleWriteMergedRecord(json: $0) }))
        }
    }
}

extension StaleWriteConflictRecord {
    /// The record as the store keeps it in a recovery save's detail: js-bao's
    /// `{ model, id, base, mine, current, fields, reason? }`.
    var json: JSONValue {
        var object: [String: JSONValue] = [
            "model": .string(model), "id": .string(id),
            "base": base.map(JSONValue.object) ?? .null,
            "mine": mine.map(JSONValue.object) ?? .null,
            "current": current.map(JSONValue.object) ?? .null,
            "fields": .array(fields.map(JSONValue.string)),
        ]
        if let reason { object["reason"] = .string(reason.rawValue) }
        return .object(object)
    }

    init?(json: JSONValue?) {
        guard let model = json?["model"]?.stringValue, let id = json?["id"]?.stringValue else { return nil }
        self.init(
            model: model, id: id,
            base: json?["base"]?.objectValue, mine: json?["mine"]?.objectValue, current: json?["current"]?.objectValue,
            fields: json?["fields"]?.arrayValue?.compactMap(\.stringValue) ?? [],
            reason: json?["reason"]?.stringValue.flatMap(StaleWriteReason.init(rawValue:))
        )
    }

    /// The record with `current` read again.
    func reading(current: [String: JSONValue]?) -> StaleWriteConflictRecord {
        StaleWriteConflictRecord(model: model, id: id, base: base, mine: mine, current: current, fields: fields, reason: reason)
    }

    var key: RecordLogRecordKey { RecordLogRecordKey(model: model, id: id) }
}

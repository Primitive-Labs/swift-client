import XCTest
@testable import JsBaoClient

/// #6918 phase 2 — the stale re-send engine at the store, over real SQLite
/// (js-bao's `record-log-stale-*-6917` unit suites, ported): a refusal for
/// coming back after the offline window recovers the saves it withdrew
/// instead of handing them back.
///
/// - Behavior 18: others changed other records, other fields and other set
///   members: each offline save is re-sent whole, guarded.
/// - Behavior 19: an increment needs only a live record; a delete of a
///   record already gone is a no-op.
/// - Behavior 20: others changed a field the save set: listed `changed`,
///   `fields` naming it, the save's other records listed with no reason.
/// - Behavior 21: `deleted`, `exists`, and a delete whose expected row changed.
/// - Behavior 22: others added a member the save added, or any member to a
///   set the save wrote `null` to: listed.
/// - Behavior 23 (store half): a listed save's rows revert to `current`; the
///   list carries `base`, `mine`, `current`.
/// - Behavior 24 (store half): a later save on a listed save's record waits
///   behind it, out of the view; a save on another record is re-sent.
/// - Behavior 29: a persisted re-send meeting a room below its wire is
///   withdrawn as `unsupported`, left as a void marker; later entries on its
///   records wait.
/// - Behavior 33: evict without force refuses while saves are listed or waiting.
/// - E2: a re-send refused for the window again is judged from the save as the
///   app wrote it, under the same `saveId` and place.
/// - E4: a stale upsert is judged on, and sent as, what its key resolves to.
/// - E5: a re-send its guards take past the entry size limit is `unsupported`.
/// - E6: a re-send whose condition nests deeper than 95 levels, or binds more
///   parameters than the room's statement allows, is `unsupported` (6918-C5).
/// - A reminted writer's recovery rows follow its re-sends (6918-C4).
/// - E9: a change and a change back by another client counts as unchanged.
/// - E10: a save counted as already applied advances the expected row by its
///   own mutations, not by the confirmed row.
final class StaleWriteEngineHermeticTests: XCTestCase {
    static let documentId = "01JD6918ENG1NEHERMET1CXXXX"

    static let schema = PrimitiveSchema(
        name: "Note",
        fields: [
            "id": FieldDescriptor(type: .id),
            "title": FieldDescriptor(type: .string),
            "body": FieldDescriptor(type: .string),
            "slug": FieldDescriptor(type: .string, unique: true),
            "n": FieldDescriptor(type: .number),
            "tags": FieldDescriptor(type: .stringset),
        ]
    )

    /// A store over a fresh SQLite file, its writer, and the SQL to read it.
    final class Rig {
        let provider: SQLiteStorageProvider
        let binding: RecordLogDocumentBinding
        var store: RecordLogStore { binding.store }
        var writer: String { binding.writer }
        private var l = 0

        init(provider: SQLiteStorageProvider) throws {
            self.provider = provider
            binding = try RecordLogDocumentBinding(
                host: provider, documentId: StaleWriteEngineHermeticTests.documentId, clientId: "client-a", logger: Logger(level: .none)
            )
            try binding.registerModel(StaleWriteEngineHermeticTests.schema)
        }

        /// Another client's write of record `id` (its whole row), at the next log number.
        func theirs(_ id: String, _ row: [String: JSONValue]) throws {
            l += 1
            var full = row
            full["id"] = .string(id)
            _ = try store.receive(writer: writer, items: [
                .result(RecordLogResult(l: l, e: 1, changes: [RecordLogChange(model: "Note", id: id, row: full)])),
            ])
        }

        /// Another client's delete of record `id`.
        func gone(_ id: String) throws {
            l += 1
            _ = try store.receive(writer: writer, items: [
                .result(RecordLogResult(l: l, e: 1, changes: [RecordLogChange(model: "Note", id: id, gone: true)])),
            ])
        }

        /// One save of this writer.
        @discardableResult
        func save(_ mutations: RecordLogMutation..., upsertOn: String? = nil) throws -> Int {
            _ = try store.commitEntries(writer: writer, writes: [RecordLogWrite(mutations: mutations, upsertOn: upsertOn)])
            return try store.pendingOf(writer).map(\.seq).max() ?? 0
        }

        func refused(_ from: Int, wire: Int = 8, code: String = "DOCUMENT_OFFLINE_WINDOW_EXPIRED") throws -> StaleRecovery {
            let reply = try store.refused(
                writer: writer, refusal: RecordLogRefusal(seq: from, code: code, scope: .writer, from: from), stale: (wire, false)
            )
            return try XCTUnwrap(reply.recovered)
        }

        func rows(_ sql: String, _ bindings: [Format2SqlValue] = []) throws -> [Format2SqlRow] {
            try provider.withConnection { try $0.query(sql, bindings) }
        }

        /// The recovery rows: `save state seq`, in order.
        func saves() throws -> [String] {
            try rows("SELECT save_id, state, seq FROM record_log_stale_saves WHERE doc_id = ? ORDER BY ord", [.text(StaleWriteEngineHermeticTests.documentId)])
                .map { "\($0["save_id"].stringValue ?? "") \($0["state"].stringValue ?? "") \($0["seq"].intValue.map(String.init) ?? "-")" }
        }

        /// The view's row of record `id`.
        func view(_ id: String) throws -> RecordLogRow? { try store.read(model: "Note", id: id) }

        func pending() throws -> [RecordLogPendingEntry] { try store.pendingOf(writer) }

        func save(_ n: Int) -> String { "\(writer):\(n)" }
    }

    private var directories: [String] = []

    override func tearDown() {
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        super.tearDown()
    }

    private func rig() async throws -> Rig {
        let directory = NSTemporaryDirectory() + "/stale-engine-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let provider = SQLiteStorageProvider(path: directory + "/store.sqlite")
        try await provider.initialize(namespace: "test")
        return try Rig(provider: provider)
    }

    private static func patch(_ id: String, _ fields: [String: JSONValue], deltas: [String: [String: Bool]]? = nil) -> RecordLogMutation {
        RecordLogMutation(model: "Note", id: id, kind: .patch, fields: fields.isEmpty ? nil : fields, stringSetDeltas: deltas)
    }

    private static func create(_ id: String, _ fields: [String: JSONValue], ifNotExists: Bool = false) -> RecordLogMutation {
        RecordLogMutation(model: "Note", id: id, kind: .create, fields: fields, ifNotExists: ifNotExists)
    }

    private static func delete(_ id: String) -> RecordLogMutation { RecordLogMutation(model: "Note", id: id, kind: .delete) }

    private static func increment(_ id: String, _ fields: [String: JSONValue]) -> RecordLogMutation {
        RecordLogMutation(model: "Note", id: id, kind: .increment, fields: fields)
    }

    // MARK: - Behavior 18

    func testEverySaveIsReSentGuardedInItsOrderWhenOthersChangedOnlyOtherRecordsFieldsAndMembers() async throws {
        let r = try await rig()
        try r.theirs("a", ["title": "a0", "n": 1])
        try r.theirs("b", ["title": "b0", "tags": ["x"]])
        try r.save(Self.patch("a", ["title": "one"]))
        try r.save(Self.patch("a", ["title": "two"]))
        try r.save(Self.patch("b", [:], deltas: ["tags": ["y": true]]))
        try r.save(Self.create("c", ["title": "c0"]))
        try r.store.captureStaleBases()
        // Others change another field of a, another member of b's set, and another record.
        try r.theirs("a", ["title": "a0", "n": 5])
        try r.theirs("b", ["title": "b0", "tags": ["x", "z"]])
        try r.theirs("d", ["title": "d0"])

        let out = try r.refused(1)

        XCTAssertEqual(out.resent, [
            .init(from: 1, to: 5, save: r.save(1)), .init(from: 2, to: 6, save: r.save(2)),
            .init(from: 3, to: 7, save: r.save(3)), .init(from: 4, to: 8, save: r.save(4)),
        ])
        XCTAssertEqual(out.unresolved, [])
        XCTAssertEqual(out.entries.map { $0.m.condition }, [
            ["title": "a0"], ["title": "one"], ["tags": ["$notContains": "y"]], nil,
        ], "each save is guarded on the row the save before it left")
        XCTAssertEqual(out.entries.map(\.m.ifNotExists), [false, false, false, true])
        XCTAssertEqual(out.entries.map { $0.stale?.save }, [r.save(1), r.save(2), r.save(3), r.save(4)])
        XCTAssertEqual(try r.pending().filter { !$0.isVoid }.map(\.seq), [5, 6, 7, 8])
        XCTAssertEqual(try r.saves(), ["\(r.save(1)) resent 5", "\(r.save(2)) resent 6", "\(r.save(3)) resent 7", "\(r.save(4)) resent 8"])
        // The rows still show what the client wrote over the others' changes.
        XCTAssertEqual(try r.view("a"), ["id": "a", "title": "two", "n": 5])
        XCTAssertEqual(try r.view("b")?["tags"], ["x", "y", "z"])
        XCTAssertEqual(try r.view("c"), ["id": "c", "title": "c0"])

        // The room applies the re-sends: their recovery rows and bases go with them.
        _ = try r.store.receive(writer: r.writer, items: (5...8).map { seq in
            .result(RecordLogResult(l: 1 + seq, e: 1, changes: [], w: r.writer, seq: seq))
        })
        XCTAssertEqual(try r.saves(), [])
        XCTAssertEqual(try r.rows("SELECT COUNT(*) AS n FROM record_log_stale_bases").first?["n"].intValue, 0)
    }

    // MARK: - Behavior 19

    func testAnIncrementNeedsOnlyALiveRecordAndADeleteOfARecordGoneIsANoOp() async throws {
        let r = try await rig()
        try r.theirs("a", ["n": 1])
        try r.theirs("b", ["title": "b0"])
        try r.save(Self.increment("a", ["n": 2]))
        try r.save(Self.delete("b"))
        try r.store.captureStaleBases()
        try r.theirs("a", ["n": 40])
        try r.gone("b")

        let out = try r.refused(1)

        XCTAssertEqual(out.resent, [.init(from: 1, to: 3, save: r.save(1))])
        XCTAssertNil(out.entries[0].m.condition, "an increment carries no guard")
        XCTAssertEqual(out.applied.map(\.seq), [2])
        XCTAssertEqual(out.applied.map(\.save), [r.save(2)])
        XCTAssertEqual(out.unresolved, [])
        XCTAssertEqual(try r.view("a")?["n"], 42)
        XCTAssertNil(try r.view("b"))
    }

    // MARK: - Behavior 20

    func testOthersChangedAFieldTheSaveSetListsItChangedWithItsOtherRecordsUnreasoned() async throws {
        let r = try await rig()
        try r.theirs("a", ["title": "a0", "body": "x"])
        try r.theirs("b", ["title": "b0"])
        try r.save(Self.patch("a", ["title": "mine"]), Self.patch("b", ["title": "mine-b"]))
        try r.store.captureStaleBases()
        try r.theirs("a", ["title": "theirs", "body": "x"])

        let out = try r.refused(1)

        XCTAssertEqual(out.resent, [])
        XCTAssertEqual(out.unresolved, [.init(seq: 1, save: r.save(1), reasons: [.changed])])
        XCTAssertEqual(try r.store.staleConflicts(), [StaleWriteConflict(
            saveId: r.save(1),
            records: [
                StaleWriteConflictRecord(
                    model: "Note", id: "a", base: ["id": "a", "title": "a0", "body": "x"], mine: ["id": "a", "title": "mine", "body": "x"],
                    current: ["id": "a", "title": "theirs", "body": "x"], fields: ["title"], reason: .changed
                ),
                StaleWriteConflictRecord(
                    model: "Note", id: "b", base: ["id": "b", "title": "b0"], mine: ["id": "b", "title": "mine-b"],
                    current: ["id": "b", "title": "b0"], fields: [], reason: nil
                ),
            ],
            waiting: []
        )])
        // Behavior 23's store half: the rows revert to the room's at once.
        XCTAssertEqual(try r.view("a"), ["id": "a", "title": "theirs", "body": "x"])
        XCTAssertEqual(try r.view("b"), ["id": "b", "title": "b0"])
        XCTAssertEqual(try r.pending().filter { !$0.isVoid }, [], "nothing of it is sent")
        XCTAssertEqual(try r.saves(), ["\(r.save(1)) conflict -"])
    }

    // MARK: - Behavior 21

    func testDeletedExistsAndADeleteWhoseExpectedRowChangedAreListed() async throws {
        let r = try await rig()
        try r.theirs("a", ["title": "a0"])
        try r.theirs("i", ["n": 1])
        try r.theirs("d", ["title": "d0"])
        try r.save(Self.patch("a", ["title": "mine"]))
        try r.save(Self.increment("i", ["n": 1]))
        try r.save(Self.create("c", ["title": "mine"]))
        try r.save(Self.delete("d"))
        try r.store.captureStaleBases()
        try r.gone("a")
        try r.gone("i")
        try r.theirs("c", ["title": "theirs"])
        try r.theirs("d", ["title": "d1"])

        let out = try r.refused(1)

        XCTAssertEqual(out.unresolved, [
            .init(seq: 1, save: r.save(1), reasons: [.deleted]),
            .init(seq: 2, save: r.save(2), reasons: [.deleted]),
            .init(seq: 3, save: r.save(3), reasons: [.exists]),
            .init(seq: 4, save: r.save(4), reasons: [.changed]),
        ])
        let listed = try r.store.staleConflicts()
        XCTAssertEqual(listed.map { $0.records.map(\.fields) }, [[[]], [[]], [[]], [["title"]]])
        XCTAssertEqual(listed[3].records[0].current, ["id": "d", "title": "d1"])
    }

    // MARK: - Behavior 22

    func testOthersAddingTheMemberTheSaveAddedOrAnyMemberToASetItClearedListTheSave() async throws {
        let r = try await rig()
        try r.theirs("a", ["tags": ["x"]])
        try r.theirs("b", ["tags": []])
        try r.save(Self.patch("a", [:], deltas: ["tags": ["y": true]]))
        try r.save(Self.patch("b", ["tags": .null]))
        try r.store.captureStaleBases()
        try r.theirs("a", ["tags": ["x", "y"]])
        try r.theirs("b", ["tags": ["q"]])

        let out = try r.refused(1)

        XCTAssertEqual(out.unresolved, [
            .init(seq: 1, save: r.save(1), reasons: [.changed]),
            .init(seq: 2, save: r.save(2), reasons: [.changed]),
        ])
        XCTAssertEqual(out.resent, [])
        XCTAssertEqual(try r.store.staleConflicts().map { $0.records[0].fields }, [["tags"], ["tags"]])
    }

    // MARK: - Behavior 24

    func testALaterSaveOnAListedRecordWaitsBehindItAndASaveOnAnotherRecordIsReSent() async throws {
        let r = try await rig()
        try r.theirs("a", ["title": "a0"])
        try r.theirs("b", ["title": "b0"])
        try r.save(Self.patch("a", ["title": "one"]))
        try r.save(Self.patch("a", ["body": "two"]))
        try r.save(Self.patch("b", ["title": "three"]))
        try r.store.captureStaleBases()
        try r.theirs("a", ["title": "theirs"])

        let out = try r.refused(1)

        XCTAssertEqual(out.unresolved, [.init(seq: 1, save: r.save(1), reasons: [.changed])])
        XCTAssertEqual(out.waiting, [.init(seq: 2, save: r.save(2))])
        XCTAssertEqual(out.resent, [.init(from: 3, to: 4, save: r.save(3))])
        let listed = try r.store.staleConflicts()
        XCTAssertEqual(listed.map(\.saveId), [r.save(1)])
        XCTAssertEqual(listed[0].waiting?.map(\.saveId), [r.save(2)])
        XCTAssertEqual(listed[0].waiting?.first?.records.first?.mine, ["id": "a", "title": "one", "body": "two"],
                       "it waits to land on the rows the listed save would leave")
        XCTAssertEqual(try r.view("a"), ["id": "a", "title": "theirs"], "the waiting save is out of the view")
        XCTAssertEqual(try r.view("b"), ["id": "b", "title": "three"])
        XCTAssertEqual(try r.saves(), ["\(r.save(1)) conflict -", "\(r.save(2)) waiting -", "\(r.save(3)) resent 4"])
    }

    // MARK: - Behavior 29

    func testAPersistedReSentMeetingARoomBelowItsWireIsWithdrawnUnsupportedAndLaterEntriesOnItsRecordWait() async throws {
        let r = try await rig()
        try r.theirs("a", ["title": "a0", "n": 1])
        try r.save(Self.patch("a", ["n": 2]))
        try r.store.captureStaleBases()
        let first = try r.refused(1)
        XCTAssertEqual(first.resent, [.init(from: 1, to: 2, save: r.save(1))])
        XCTAssertEqual(first.entries[0].m.condition, ["n": ["$eqStrict": 1]])
        // A later save on the same record, and one on another.
        try r.save(Self.patch("a", ["title": "later"]))
        try r.save(Self.create("z", ["title": "z"]))

        // The next open: the room reports wire 7, below $eqStrict's 8.
        let reply = try r.store.withdrawUnsupportedResends(writer: r.writer, wire: 7, judgedThrough: 1)

        let out = try XCTUnwrap(reply.recovered)
        XCTAssertEqual(out.unresolved, [.init(seq: 2, save: r.save(1), reasons: [.unsupported])])
        XCTAssertEqual(out.waiting, [.init(seq: 3, save: r.save(3))])
        XCTAssertEqual(try r.pending().map { "\($0.seq)\($0.isVoid ? " void" : "")" }, ["2 void", "3 void", "4"],
                       "the withdrawn numbers stay in line as void markers")
        XCTAssertEqual(try r.saves(), ["\(r.save(1)) conflict -", "\(r.save(3)) waiting -"])
        let listed = try r.store.staleConflicts()
        XCTAssertEqual(listed.first?.records.first?.reason, .unsupported)
        XCTAssertEqual(listed.first?.waiting?.map(\.saveId), [r.save(3)])

        // At wire 8 nothing is withdrawn.
        let r2 = try await rig()
        try r2.theirs("a", ["n": 1])
        try r2.save(Self.patch("a", ["n": 2]))
        try r2.store.captureStaleBases()
        _ = try r2.refused(1)
        XCTAssertNil(try r2.store.withdrawUnsupportedResends(writer: r2.writer, wire: 8, judgedThrough: 1).recovered)
    }

    // MARK: - Behavior 33

    func testEvictWithoutForceRefusesWhileSavesAreListedOrWaitingAndAForcedOneRemovesThem() async throws {
        let r = try await rig()
        try r.theirs("a", ["title": "a0"])
        try r.save(Self.patch("a", ["title": "one"]))
        try r.save(Self.patch("a", ["title": "two"]))
        try r.store.captureStaleBases()
        try r.theirs("a", ["title": "theirs"])
        let out = try r.refused(1)
        XCTAssertEqual(out.unresolved.count, 1)
        XCTAssertEqual(out.waiting.count, 1)
        XCTAssertEqual(try r.pending().filter { !$0.isVoid }, [], "no entry is pending")

        let refused = try r.store.purge(force: false)
        XCTAssertFalse(refused.purged)
        XCTAssertEqual(refused.pendingOps, 2, "the listed and the waiting save are owed an outcome")
        XCTAssertEqual(try r.saves().count, 2)

        XCTAssertTrue(try r.store.purge(force: true).purged)
        XCTAssertEqual(try r.saves(), [])
    }

    // MARK: - E2

    func testAReSentRefusedForTheWindowAgainIsJudgedFromTheAppsSaveUnderItsSaveId() async throws {
        let r = try await rig()
        try r.theirs("a", ["title": "a0"])
        try r.save(Self.patch("a", ["title": "mine"]))
        try r.store.captureStaleBases()
        XCTAssertEqual(try r.refused(1).resent, [.init(from: 1, to: 2, save: r.save(1))])

        let again = try r.refused(2)

        XCTAssertEqual(again.resent, [.init(from: 2, to: 3, save: r.save(1))])
        XCTAssertEqual(again.entries[0].m.condition, ["title": "a0"], "the first re-send's guard is not carried as the app's")
        XCTAssertEqual(try r.saves(), ["\(r.save(1)) resent 3"])
        let stored = try r.rows("SELECT ord, entry FROM record_log_stale_saves")
        XCTAssertEqual(stored.first?["ord"].intValue, 1)
        XCTAssertEqual(RecordLogPendingEntry(stored: stored.first?["entry"].stringValue.flatMap(RecordLogJSON.parse))?.m,
                       Self.patch("a", ["title": "mine"]))
    }

    func testACreateTheFirstReSentGuardedNowFindingALiveRecordIsAnExistsConflict() async throws {
        let r = try await rig()
        try r.save(Self.create("c", ["title": "mine"]))
        try r.store.captureStaleBases()
        XCTAssertEqual(try r.refused(1).entries.map(\.m.ifNotExists), [true])
        try r.theirs("c", ["title": "theirs"])

        let again = try r.refused(2)

        XCTAssertEqual(again.resent, [])
        XCTAssertEqual(again.unresolved, [.init(seq: 2, save: r.save(1), reasons: [.exists])])
        XCTAssertEqual(try r.store.staleConflicts().map(\.saveId), [r.save(1)])
    }

    func testALaterSaveListedOnTheSameRecordDoesNotHoldBackTheEarlierSaveRefusedAgain() async throws {
        let r = try await rig()
        try r.theirs("a", ["title": "a0", "body": "b0"])
        try r.save(Self.patch("a", ["title": "mine"]))
        try r.save(Self.patch("a", ["body": "mine"]))
        try r.store.captureStaleBases()
        try r.theirs("a", ["title": "a0", "body": "b9"])
        let first = try r.refused(1)
        XCTAssertEqual(first.resent, [.init(from: 1, to: 3, save: r.save(1))])
        XCTAssertEqual(first.unresolved, [.init(seq: 2, save: r.save(2), reasons: [.changed])])

        let again = try r.refused(3)

        XCTAssertEqual(again.waiting, [])
        XCTAssertEqual(again.resent, [.init(from: 3, to: 4, save: r.save(1))])
        XCTAssertEqual(try r.saves(), ["\(r.save(1)) resent 4", "\(r.save(2)) conflict -"])
    }

    func testAReSentHandedToTheSocketOnAnEarlierConnectionIsUncertainAndAnIncrementIsAmbiguous() async throws {
        let r = try await rig()
        try r.theirs("a", ["title": "a0", "n": 1])
        try r.save(Self.increment("a", ["n": 1]))
        try r.store.captureStaleBases()
        _ = try r.refused(1)
        // The re-send's frame left on one connection; the next connection's first frame moves the boundary.
        try r.store.markSent(writer: r.writer, through: 2, boundary: false)
        try r.store.markSent(writer: r.writer, through: 2, boundary: true)

        let again = try r.refused(2)

        XCTAssertEqual(again.unresolved, [.init(seq: 2, save: r.save(1), reasons: [.ambiguous])])
        XCTAssertEqual(try r.rows("SELECT uncertain FROM record_log_stale_saves").first?["uncertain"].intValue, 1)
    }

    // MARK: - E4

    func testAStaleUpsertIsJudgedOnAndSentAsTheRecordItsKeyResolvesTo() async throws {
        // Resolved to a held record others changed elsewhere: re-sent as a guarded patch of it.
        let r = try await rig()
        try r.theirs("h", ["slug": "s", "title": "h0", "n": 1])
        try r.save(Self.create("local", ["slug": "s", "title": "mine"]), upsertOn: "slug")
        try r.store.captureStaleBases()
        try r.theirs("h", ["slug": "s", "title": "h0", "n": 7])
        let out = try r.refused(1)
        XCTAssertEqual(out.resent.map(\.save), [r.save(1)])
        XCTAssertEqual(out.entries[0].m.kind, .patch)
        XCTAssertEqual(out.entries[0].m.id, "h")
        XCTAssertNil(out.entries[0].upsertOn)
        XCTAssertEqual(out.entries[0].m.condition, ["$and": [["slug": "s"], ["title": "h0"]]])

        // Resolved to its own id, still free: re-sent as a create carrying ifNotExists.
        let free = try await rig()
        try free.save(Self.create("local", ["slug": "s", "title": "mine"]), upsertOn: "slug")
        try free.store.captureStaleBases()
        let created = try free.refused(1)
        XCTAssertEqual(created.entries.map { "\($0.m.kind.rawValue) \($0.m.id) \($0.m.ifNotExists)" }, ["create local true"])

        // The key now resolves to a record another client created, with no base: unsupported, nothing sent.
        let taken = try await rig()
        try taken.save(Self.create("local", ["slug": "s", "title": "mine"]), upsertOn: "slug")
        try taken.store.captureStaleBases()
        try taken.theirs("other", ["slug": "s", "title": "theirs"])
        let listed = try taken.refused(1)
        XCTAssertEqual(listed.unresolved, [.init(seq: 1, save: taken.save(1), reasons: [.unsupported])])
        XCTAssertEqual(listed.entries, [])
    }

    // MARK: - E5

    func testAReSentItsGuardsTakePastTheEntrySizeLimitIsUnsupported() async throws {
        let r = try await rig()
        let held = String(repeating: "h", count: 400_000)
        try r.theirs("a", ["title": .string(held)])
        try r.save(Self.patch("a", ["title": .string(String(repeating: "m", count: 700_000))]))
        try r.store.captureStaleBases()

        let out = try r.refused(1)

        XCTAssertEqual(out.unresolved, [.init(seq: 1, save: r.save(1), reasons: [.unsupported])])
        XCTAssertEqual(out.entries, [])

        let fits = try await rig()
        try fits.theirs("a", ["title": .string(String(repeating: "h", count: 300_000))])
        try fits.save(Self.patch("a", ["title": .string(String(repeating: "m", count: 600_000))]))
        try fits.store.captureStaleBases()
        XCTAssertEqual(try fits.refused(1).resent.count, 1)
    }

    // MARK: - E6

    func testAReSentWhoseConditionNestsDeeperThan95LevelsIsUnsupportedAndNothingIsSent() async throws {
        let r = try await rig()
        var row: [String: JSONValue] = [:]
        for i in 0..<97 { row["f\(i)"] = .string("v\(i)") }
        try r.theirs("a", row)
        try r.theirs("b", ["f0": "v0", "f1": "v1"])
        try r.save(Self.delete("a"))
        try r.save(Self.delete("b"))
        try r.store.captureStaleBases()

        let out = try r.refused(1)

        XCTAssertEqual(out.unresolved, [.init(seq: 1, save: r.save(1), reasons: [.unsupported])])
        XCTAssertEqual(out.resent, [.init(from: 2, to: 3, save: r.save(2))], "a shallow guard is still sent")
        XCTAssertEqual(out.entries.map(\.m.id), ["b"])
    }

    // MARK: - E6, the room's bound parameters (6918-C5)

    /// A balanced `$and` tree of the leaves `lo..<hi`.
    private static func balanced(_ lo: Int, _ hi: Int, _ leaf: (Int) -> JSONValue) -> JSONValue {
        if hi - lo == 1 { return leaf(lo) }
        let mid = (lo + hi) / 2
        return ["$and": [balanced(lo, mid, leaf), balanced(mid, hi, leaf)]]
    }

    /// `count` `title $ne` comparisons, one parameter each.
    private static func comparisons(_ count: Int) -> JSONValue { balanced(0, count) { ["title": ["$ne": .string("x\($0)")]] } }

    /// `count` `title $startsWith` tests, two parameters each in a single predicate.
    private static func prefixes(_ count: Int) -> JSONValue { balanced(0, count) { _ in ["title": ["$startsWith": "a"]] } }

    /// The generated guard of a patch of `title`, `body` and `n` on `{ title: a0, body: b0, n: 1 }`: three parameters.
    private static let threeGuards: JSONValue = ["$and": [["body": "b0"], ["n": ["$eqStrict": 1]], ["title": "a0"]]]

    func testTheRoomsBoundParametersAreCountedAsTheRoomCountsThem() {
        // Each answer is js-bao's `conditionProblem` for the same condition, one
        // parameter reserved: 96 comparisons and three guards fit, 97 do not.
        XCTAssertNil(recordLogConditionBindsProblem(["$and": [Self.comparisons(96), Self.threeGuards]]))
        XCTAssertEqual(
            recordLogConditionBindsProblem(["$and": [Self.comparisons(97), Self.threeGuards]])?
                .hasPrefix("condition: this query binds 101 SQL parameters; the limit is 100"),
            true
        )
        // An `$in` list binds one parameter at the room, and an `$or`'s equality
        // branches on the same fields fold into one: 213 of this client's binds, 5 of the room's.
        let folded: JSONValue = ["$and": [[
            "title": ["$in": .array([.string("a0")] + (0..<89).map { .string("t\($0)") })],
            "$or": .array([["body": "b0"]] + (0..<119).map { ["body": .string("o\($0)")] }),
        ], Self.threeGuards]]
        XCTAssertNil(recordLogConditionBindsProblem(folded))
        // Branches naming different fields as null are each their own group: 99 groups and three guards.
        let groups: JSONValue = ["$and": [
            ["$or": .array((0..<99).map { ["f\($0)": .null, "body": "b"] })], Self.threeGuards,
        ]]
        XCTAssertEqual(recordLogConditionBindsProblem(groups)?.hasPrefix("condition: this query binds 103 SQL parameters"), true)
    }

    func testAStrictZeroComparisonCostsTheRoomOneParameter() {
        // This client binds `0` and `-0` for a strict zero; the room binds one
        // JSON text. js-bao's `conditionProblem` accepts 96 strict zeros and
        // three guards and refuses 97 at 101 (6918-C8).
        func zeros(_ count: Int) -> JSONValue {
            ["$or": .array((0..<count).map { ["n": ["$eqStrict": .number($0 % 2 == 0 ? 0 : -0.0)]] })]
        }
        XCTAssertNil(recordLogConditionBindsProblem(["$and": [zeros(96), Self.threeGuards]]))
        XCTAssertEqual(
            recordLogConditionBindsProblem(["$and": [zeros(97), Self.threeGuards]])?
                .hasPrefix("condition: this query binds 101 SQL parameters; the limit is 100"),
            true
        )
        // A strict boolean binds nothing at either.
        XCTAssertNil(recordLogConditionBindsProblem([
            "$and": [["$or": .array((0..<200).map { _ in ["n": ["$eqStrict": true]] })], Self.threeGuards],
        ]))
    }

    func testAReSentWhoseCompleteConditionBindsMoreParametersThanTheRoomAllowsIsUnsupportedAndNothingIsSent() async throws {
        // A shallow app condition (within the depth bound) whose parameters and the
        // generated guard's together pass the room's: 49 prefixes bind 98, the guard 3.
        func reSend(prefixes: Int) async throws -> StaleRecovery {
            let r = try await rig()
            try r.theirs("a", ["title": "a0", "body": "b0", "n": 1])
            try r.save(RecordLogMutation(
                model: "Note", id: "a", kind: .patch, fields: ["title": "t", "body": "b", "n": 2],
                condition: Self.prefixes(prefixes)
            ))
            try r.store.captureStaleBases()
            return try r.refused(1)
        }

        let over = try await reSend(prefixes: 49)
        XCTAssertEqual(over.unresolved.map(\.reasons), [[.unsupported]])
        XCTAssertEqual(over.resent, [])
        XCTAssertEqual(over.entries, [], "no frame carries a condition the room refuses")

        let fits = try await reSend(prefixes: 48)
        XCTAssertEqual(fits.unresolved, [])
        XCTAssertEqual(fits.resent.count, 1)
        XCTAssertEqual(fits.entries.first?.m.condition, ["$and": [Self.prefixes(48), Self.threeGuards]])
    }

    // MARK: - An upsert queued behind the resolver (6918-C6)

    func testAnUpsertWhoseKeyResolvesToARecordWithTheResolverWaitsBehindIt() async throws {
        let r = try await rig()
        try r.theirs("h", ["slug": "s", "title": "h0"])
        try r.save(Self.patch("h", ["title": "mine"]))
        try r.store.captureStaleBases()
        try r.theirs("h", ["slug": "s", "title": "theirs"])
        _ = try r.store.refused(
            writer: r.writer, refusal: RecordLogRefusal(seq: 1, code: "DOCUMENT_OFFLINE_WINDOW_EXPIRED", scope: .writer, from: 1),
            stale: (8, true)
        )
        XCTAssertEqual(try r.saves().map { $0.split(separator: " ")[1] }, ["resolving"])

        // An upsert naming its own id, whose key the record with the resolver holds.
        let reply = try r.store.commitEntries(writer: r.writer, writes: [
            RecordLogWrite(mutations: [Self.create("local", ["slug": "s", "title": "upserted"])], upsertOn: "slug"),
        ])

        let seq = try XCTUnwrap(reply.entries.first?.seq)
        XCTAssertEqual(reply.queued[seq], r.save(seq), "it waits behind the save with the resolver")
        XCTAssertEqual(reply.entries.first?.isVoid, true, "its number leaves as a void marker")
        XCTAssertEqual(try r.saves().map { $0.split(separator: " ")[1] }, ["resolving", "waiting"])
        let landed = try r.rows(
            "SELECT json_extract(detail, '$.landed.id') AS id FROM record_log_stale_saves WHERE save_id = ?", [.text(r.save(seq))]
        ).first?["id"].stringValue
        XCTAssertEqual(landed, "h", "the record it landed on is kept with it")
    }

    // MARK: - Byte-distinct members in answers (6918-C7)

    /// The members a save's mutations of `id` add (`true`) or remove (`false`) on `tags`, as UTF-8 bytes, in order.
    private static func memberBytes(_ entry: RecordLogPendingEntry, _ present: Bool) -> [[UInt8]] {
        ([entry.m] + (entry.also ?? [])).flatMap { m in
            (m.stringSetDeltas?["tags"] ?? [:]).filter { $0.value == present }.map { Array($0.key.utf8) }
        }
    }

    private static let composed = "\u{E9}"
    private static let decomposed = "e\u{301}"

    func testAMergedAnswerReplacingAMemberWithItsOtherSpellingSendsTheChange() async throws {
        let r = try await rig()
        try r.theirs("a", ["title": "t0", "tags": [.string(Self.composed)]])
        try r.save(Self.patch("a", ["title": "mine"]))
        try r.store.captureStaleBases()
        try r.theirs("a", ["title": "theirs", "tags": [.string(Self.composed)]])
        let listed = try r.refused(1)
        XCTAssertEqual(listed.unresolved.map(\.reasons), [[.changed]])

        try r.store.recordStaleAnswers([
            .merged(r.save(1), [.values(model: "Note", id: "a", values: ["title": "theirs", "tags": [.string(Self.decomposed)]])]),
        ])
        let out = try r.store.answerStaleSaves(writer: r.writer, wire: 8, resolverRegistered: false)

        let sent = try XCTUnwrap(out.recovered?.entries.first, "a membership change is a change: the merged save is sent")
        XCTAssertEqual(Self.memberBytes(sent, false), [Array(Self.composed.utf8)])
        XCTAssertEqual(Self.memberBytes(sent, true), [Array(Self.decomposed.utf8)])
        XCTAssertEqual(out.recovered?.entries.count, 1, "both spellings travel in one save")
    }

    func testMineRecreatingADeletedRecordKeepsBothSpellingsOfAMember() async throws {
        let r = try await rig()
        try r.theirs("a", ["title": "t0", "tags": [.string(Self.composed), .string(Self.decomposed)]])
        try r.save(Self.patch("a", ["title": "mine"]))
        try r.store.captureStaleBases()
        try r.gone("a")
        let listed = try r.refused(1)
        XCTAssertEqual(listed.unresolved.map(\.reasons), [[.deleted]])

        try r.store.recordStaleAnswers([.mine(r.save(1))])
        let out = try r.store.answerStaleSaves(writer: r.writer, wire: 8, resolverRegistered: false)

        let sent = try XCTUnwrap(out.recovered?.entries.first)
        XCTAssertEqual(sent.m.kind, .create)
        XCTAssertEqual(
            Set(Self.memberBytes(sent, true)), [Array(Self.composed.utf8), Array(Self.decomposed.utf8)],
            "the record is created again holding both members"
        )
        XCTAssertEqual(out.recovered?.entries.count, 1, "in one save")
    }

    // MARK: - A merged answer keeping a value (6918-C9)

    func testAMergedAnswerKeepingAValueThatChangedSinceGoesBackToResolution() async throws {
        let r = try await rig()
        try r.theirs("a", ["title": "t0", "body": "b0"])
        try r.save(Self.patch("a", ["title": "mine"]))
        try r.store.captureStaleBases()
        try r.theirs("a", ["title": "theirs", "body": "b0"])
        XCTAssertEqual(try r.refused(1).unresolved.map(\.reasons), [[.changed]])

        // The app keeps the rows it was given, body included.
        try r.store.recordStaleAnswers([
            .merged(r.save(1), [.values(model: "Note", id: "a", values: ["title": "theirs", "body": "b0"])]),
        ])
        // Another client changes the body before the answer is applied.
        try r.theirs("a", ["title": "theirs", "body": "b1"])
        let out = try r.store.answerStaleSaves(writer: r.writer, wire: 8, resolverRegistered: false)

        XCTAssertEqual(out.recovered?.applied.map(\.save) ?? [], [], "not counted as applied: the body it keeps is gone")
        XCTAssertEqual(out.recovered?.entries.count ?? 0, 0, "and nothing is sent")
        let listed = try r.store.staleConflicts()
        XCTAssertEqual(listed.map(\.saveId), [r.save(1)], "back to resolution")
        XCTAssertEqual(listed.first?.records.first?.reason, .changed)
        XCTAssertEqual(listed.first?.records.first?.fields, ["body"])
        XCTAssertEqual(listed.first?.records.first?.current?["body"], "b1")
    }

    func testASaveWaitingBehindAMergeThatChangesNothingIsJudgedAgainstTheMergedRows() async throws {
        let r = try await rig()
        try r.theirs("a", ["title": "t0"])
        try r.save(Self.patch("a", ["title": "mine"]))
        try r.save(Self.patch("a", ["title": "later"]))
        try r.store.captureStaleBases()
        try r.theirs("a", ["title": "theirs"])
        let listed = try r.refused(1)
        XCTAssertEqual(listed.unresolved.map(\.save), [r.save(1)])
        XCTAssertEqual(listed.waiting.map(\.save), [r.save(2)])

        // The merge keeps what the record holds: nothing to send for it.
        try r.store.recordStaleAnswers([.merged(r.save(1), [.values(model: "Note", id: "a", values: ["title": "theirs"])])])
        let out = try r.store.answerStaleSaves(writer: r.writer, wire: 8, resolverRegistered: false)

        XCTAssertEqual(out.recovered?.applied.map(\.save), [r.save(1)], "the merge counts as applied")
        XCTAssertEqual(out.recovered?.resent.map(\.save), [r.save(2)], "the save behind it expects the merged title, which holds")
        XCTAssertEqual(try r.store.staleConflicts(), [])
        XCTAssertEqual(out.recovered?.entries.first?.m.fields?["title"], "later")
    }

    // MARK: - Remint (6918-C4)

    func testARemintedWritersRecoveryRowsFollowItsReSendsForTheAcknowledgementAndAGeneratedGuardRefusal() async throws {
        let r = try await rig()
        try r.theirs("a", ["title": "a0"])
        try r.theirs("b", ["title": "b0"])
        try r.theirs("c", ["title": "c0"])
        try r.save(Self.patch("a", ["title": "mine"]))
        try r.save(Self.patch("b", ["title": "mine"]))
        try r.save(Self.patch("c", ["title": "mine"]))
        try r.store.captureStaleBases()
        try r.theirs("c", ["title": "c9"])
        let out = try r.refused(1)
        XCTAssertEqual(out.resent, [.init(from: 1, to: 4, save: r.save(1)), .init(from: 2, to: 5, save: r.save(2))])
        XCTAssertEqual(out.unresolved.map(\.save), [r.save(3)])
        let old = r.writer

        // The room no longer knows the writer: its re-sends are renumbered under a new one.
        let (fresh, renumbered) = try r.store.remintWriter(old)
        XCTAssertEqual(renumbered.map { "\($0.from)->\($0.to)" }, ["4->1", "5->2"])
        let rows = try r.rows(
            "SELECT save_id, writer, state, seq FROM record_log_stale_saves WHERE doc_id = ? ORDER BY ord", [.text(Self.documentId)]
        ).map { "\($0["save_id"].stringValue ?? "") \($0["writer"].stringValue == fresh ? "fresh" : "old") \($0["state"].stringValue ?? "") \($0["seq"].intValue.map(String.init) ?? "-")" }
        XCTAssertEqual(rows, [
            "\(old):1 fresh resent 1", "\(old):2 fresh resent 2", "\(old):3 fresh conflict -",
        ], "each recovery row follows its re-send under the same save id; a listed one takes the new writer")

        // Another client changes `a` before its re-send lands: the room refuses the generated guard.
        try r.theirs("a", ["title": "a7"])
        let refusal = RecordLogRefusal(
            seq: 1, code: "DB3_CONDITION_NOT_MET", scope: .record, from: 1,
            records: [RecordLogRefusedRecord(model: "Note", id: "a", from: 1)],
            current: RecordLogCurrentRecord(model: "Note", id: "a", row: ["id": "a", "title": "a7"])
        )
        let reply = try r.store.refused(writer: fresh, refusal: refusal, stale: (8, false))
        XCTAssertEqual(reply.recovered?.unresolved, [.init(seq: 1, save: "\(old):1", reasons: [.changed])],
                       "a conflict, not a write-refused hand-back")

        // The room applies the other re-send: its recovery row goes with it.
        _ = try r.store.receive(writer: fresh, items: [.result(RecordLogResult(l: 6, e: 1, changes: [], w: fresh, seq: 2))])
        XCTAssertEqual(try r.saves(), ["\(old):1 conflict -", "\(old):3 conflict -"])
    }

    // MARK: - E9

    func testAChangeAndAChangeBackByAnotherClientCountsAsUnchanged() async throws {
        let r = try await rig()
        try r.theirs("a", ["title": "a0"])
        try r.save(Self.patch("a", ["title": "mine"]))
        try r.store.captureStaleBases()
        try r.theirs("a", ["title": "x"])
        try r.theirs("a", ["title": "a0"])

        let out = try r.refused(1)

        XCTAssertEqual(out.resent, [.init(from: 1, to: 2, save: r.save(1))])
        XCTAssertEqual(out.unresolved, [])
    }

    // MARK: - E10

    func testASaveCountedAsAppliedAdvancesTheExpectedRowByItsOwnMutations() async throws {
        let r = try await rig()
        try r.theirs("a", ["title": "old", "n": 0])
        // Sent on an earlier connection and unacknowledged: uncertain.
        try r.save(Self.patch("a", ["title": "mine"]))
        try r.store.markSent(writer: r.writer, through: 1, boundary: false)
        try r.store.markSent(writer: r.writer, through: 1, boundary: true)
        // Never sent before the reconnect.
        try r.save(Self.patch("a", ["n": 2]))
        try r.store.captureStaleBases()
        // The catch-up: the first save reached the room, and another client set n = 9 since.
        try r.theirs("a", ["title": "mine", "n": 9])

        let out = try r.refused(1)

        XCTAssertEqual(out.applied.map(\.seq), [1])
        XCTAssertEqual(out.resent, [])
        XCTAssertEqual(out.unresolved, [.init(seq: 2, save: r.save(2), reasons: [.changed])])
        let conflict = try XCTUnwrap(r.store.staleConflicts().first)
        XCTAssertEqual(conflict.records.map(\.mine), [["id": "a", "title": "mine", "n": 2]])
        XCTAssertEqual(conflict.records.map(\.current), [["id": "a", "title": "mine", "n": 9]])
        XCTAssertEqual(conflict.records.map(\.fields), [["n"]])
        XCTAssertEqual(try r.pending().filter { !$0.isVoid }, [], "n = 9 is not overwritten")
    }
}

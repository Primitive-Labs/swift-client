import XCTest
@testable import JsBaoClient

/// #6918 phase 4 — the stale-write surface, and two pins.
///
/// - Behavior 52: the public names exist as criterion 9 spells them, with
///   the types the spec gives, and each public member of `JsBaoClient` carries
///   the `Stability: beta` marker `pnpm api-status --check` reads.
/// - Behavior 57 (pin): the Swift client still declares wire version 6 in `record.open`.
/// - E17 (pin): a db3 that lives only on this device never stores a base or a send mark.
final class StaleWriteSurfaceHermeticTests: XCTestCase {
    typealias H = RecordLogReceiptHarness

    private var directories: [String] = []

    override func tearDown() {
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        super.tearDown()
    }

    private func provider() async throws -> SQLiteStorageProvider {
        let directory = NSTemporaryDirectory() + "/stale-surface-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let provider = SQLiteStorageProvider(path: directory + "/store.sqlite")
        try await provider.initialize(namespace: "test")
        return provider
    }

    // MARK: - Behavior 52

    func testThePublicNamesAreTheOnesCriterionNineSpellsWithTheirTypes() throws {
        let on: (JsBaoClient) -> (@escaping StaleWriteResolver) -> @Sendable () -> Void = JsBaoClient.onStaleWriteConflict
        let set: (JsBaoClient) -> (StaleWriteResolver?) -> Void = JsBaoClient.setStaleWriteResolver
        let list: (JsBaoClient) -> (String) async throws -> [StaleWriteConflict] = JsBaoClient.staleWriteConflicts(documentId:)
        let resolve: (JsBaoClient) -> (String, [StaleWriteResolution]) async throws -> Void = JsBaoClient.resolveStaleWriteConflicts(documentId:_:)
        XCTAssertNotNil(on as Any?)
        XCTAssertNotNil(set as Any?)
        XCTAssertNotNil(list as Any?)
        XCTAssertNotNil(resolve as Any?)

        // The two errors a save's call ends with, each carrying the db3 and the save.
        let unresolved: Error = StaleWriteUnresolved(documentId: "d", saveId: "w:1")
        let discarded: Error = StaleWriteDiscarded(documentId: "d", saveId: "w:2")
        XCTAssertEqual((unresolved as? StaleWriteUnresolved).map { [$0.documentId, $0.saveId] }, ["d", "w:1"])
        XCTAssertEqual((discarded as? StaleWriteDiscarded).map { [$0.documentId, $0.saveId] }, ["d", "w:2"])

        // The answers, the reasons and the option, as the JS client spells them.
        XCTAssertEqual(StaleWriteResolution.mine("s").json, ["saveId": "s", "take": "mine"])
        XCTAssertEqual(StaleWriteResolution.theirs("s").json, ["saveId": "s", "take": "theirs"])
        XCTAssertEqual(
            StaleWriteResolution.merged("s", [.values(model: "Note", id: "a", values: ["t": 1]), .delete(model: "Note", id: "b")]).json,
            ["saveId": "s", "merged": [["model": "Note", "id": "a", "values": ["t": 1]], ["model": "Note", "id": "b", "delete": true]]]
        )
        XCTAssertEqual(
            ["changed", "deleted", "exists", "unsupported", "ambiguous"].compactMap(StaleWriteReason.init(rawValue:)).count, 5
        )
        XCTAssertEqual(Db3StaleWrites(rawValue: "resend"), .resend)
        XCTAssertEqual(Db3StaleWrites(rawValue: "refuse"), .refuse)
    }

    func testEachPublicStaleWriteMemberCarriesTheBetaStabilityMarker() throws {
        let lines = try ClientSourceText.clientSource("JsBaoClient.swift").components(separatedBy: "\n")
        for signature in [
            "public func onStaleWriteConflict(", "public func setStaleWriteResolver(",
            "public func staleWriteConflicts(documentId:", "public func resolveStaleWriteConflicts(documentId:",
        ] {
            let at = try XCTUnwrap(lines.firstIndex { $0.contains(signature) }, signature)
            var markers: [String] = []
            var line = at - 1
            while line >= 0 {
                let text = lines[line].trimmingCharacters(in: .whitespaces)
                guard text.hasPrefix("///") || text.hasPrefix("@") else { break }
                if text.hasPrefix("/// - Stability:") { markers.append(text) }
                line -= 1
            }
            XCTAssertEqual(markers, ["/// - Stability: beta"], signature)
        }
    }

    // MARK: - Behavior 57 (pin)

    func testTheClientStillDeclaresWireVersionSixInRecordOpen() async throws {
        let rig = try StaleWriteResendSessionHermeticTests.Rig(provider: try await provider())
        await rig.newSession()
        await rig.session.start()
        let open = try XCTUnwrap(rig.connection.frames.first { $0["type"]?.stringValue == "record.open" })
        XCTAssertEqual(open["wireVersion"], 6)
    }

    // MARK: - E17 (pin)

    func testALocalOnlyDb3NeverStoresABaseOrASendMark() async throws {
        let provider = try await provider()
        let binding = try RecordLogDocumentBinding(host: provider, documentId: H.documentId, clientId: "client-a", logger: Logger(level: .none))
        try binding.registerModel(H.schema)
        let store = binding.store
        let writer = binding.writer
        _ = try store.setState(writer: writer, localOnly: true)
        for mutation in [
            RecordLogMutation(model: "Note", id: "r1", kind: .create, fields: ["title": "a"]),
            RecordLogMutation(model: "Note", id: "r1", kind: .patch, fields: ["t": 2]),
            RecordLogMutation(model: "Note", id: "r1", kind: .increment, fields: ["t": 1]),
            RecordLogMutation(model: "Note", id: "r1", kind: .delete),
        ] {
            _ = try store.commitEntries(writer: writer, writes: [RecordLogWrite(mutations: [mutation])])
        }
        try store.flush()
        for table in ["record_log_stale_bases", "record_log_sent", "record_log_stale_saves", "record_log_stale_save_keys"] {
            let rows = try provider.withConnection { try $0.query("SELECT COUNT(*) AS n FROM \(table)", []) }
            XCTAssertEqual(rows.first?["n"].intValue, 0, table)
        }
    }
}

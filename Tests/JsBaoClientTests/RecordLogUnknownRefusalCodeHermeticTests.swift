import XCTest
@testable import JsBaoClient

/// #6583 behavior 29 — a refusal the room hands back with a code this client
/// does not name reaches the app with that code, not a code of the refusal's
/// scope: `JsBaoErrorCode` carries an unknown code as itself.
final class RecordLogUnknownRefusalCodeHermeticTests: XCTestCase {
    typealias H = RecordLogReceiptHarness

    private var directories: [String] = []

    override func tearDown() {
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        super.tearDown()
    }

    private func opened() async throws -> H.Fixture {
        let directory = NSTemporaryDirectory() + "/record-log-unknown-code-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let provider = SQLiteStorageProvider(path: directory + "/store.sqlite")
        try await provider.initialize(namespace: "test")
        let h = try await H.Fixture(provider: provider, clientId: "client-a", fetches: false, timings: H.timings)
        await h.session.start()
        await h.feed(H.opened(lsn: 0))
        await until("open") { h.synced.value == 1 }
        return h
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

    func testARefusalWithACodeThisClientDoesNotNameIsHandedBackUnderThatCode() async throws {
        let h = try await opened()
        let heard = LockedBox<[DocumentWriteRefusedEvent]>([])
        h.binding.setRefusalReporter { event in heard.withValue { $0.append(event) } }
        let mutation = RecordLogMutation(model: "Note", id: "r1", kind: .create, fields: ["title": "t"])
        let seq = try h.binding.commit([RecordLogWrite(mutations: [mutation])])[0].seq
        async let acknowledged: Void = h.binding.whenAcknowledged(seq)
        await h.feed([
            "type": "record.refused", "seq": .number(Double(seq)), "code": "DB3_SOMETHING_NEW", "scope": "record",
            "from": .number(Double(seq)), "records": [.object(["model": "Note", "id": "r1", "from": .number(Double(seq))])],
            "message": "a rule this client does not know",
        ])
        do {
            try await acknowledged
            XCTFail("the acknowledgement should throw")
        } catch let error as JsBaoError {
            XCTAssertEqual(error.code.rawValue, "DB3_SOMETHING_NEW")
            XCTAssertEqual(error.message, "a rule this client does not know")
        }
        await until("the refusal event") { !heard.value.isEmpty }
        XCTAssertEqual(heard.value.count, 1)
        XCTAssertEqual(heard.value.first?.error.code, JsBaoErrorCode(rawValue: "DB3_SOMETHING_NEW"))
        XCTAssertNil(try h.read("r1"))
    }

    /// The room's geo refusal of a record is a hand-back code: it reaches the
    /// acknowledgement and the refusal listeners as `DB3_GEO_INVALID`, not as
    /// the record scope's `DOCUMENT_CONSTRAINT_VIOLATED`.
    func testTheRoomsGeoRefusalIsHandedBackAsDb3GeoInvalid() async throws {
        XCTAssertTrue(RecordLogHandBackCode.all.contains("DB3_GEO_INVALID"))
        let h = try await opened()
        let heard = LockedBox<[DocumentWriteRefusedEvent]>([])
        h.binding.setRefusalReporter { event in heard.withValue { $0.append(event) } }
        let mutation = RecordLogMutation(model: "Note", id: "r1", kind: .create, fields: ["title": "t"])
        let seq = try h.binding.commit([RecordLogWrite(mutations: [mutation])])[0].seq
        async let acknowledged: Void = h.binding.whenAcknowledged(seq)
        let sentence = "Note id=r1: field \"at\" is declared geo ({ lat, lng } in degrees); the write is a string"
        await h.feed([
            "type": "record.refused", "seq": .number(Double(seq)), "code": "DB3_GEO_INVALID", "scope": "record",
            "from": .number(Double(seq)), "records": [.object(["model": "Note", "id": "r1", "from": .number(Double(seq))])],
            "message": .string(sentence),
        ])
        do {
            try await acknowledged
            XCTFail("the acknowledgement should throw")
        } catch let error as JsBaoError {
            XCTAssertEqual(error.code, .db3GeoInvalid)
            XCTAssertEqual(error.message, sentence)
        }
        await until("the refusal event") { !heard.value.isEmpty }
        XCTAssertEqual(heard.value.count, 1)
        XCTAssertEqual(heard.value.first?.error.code, .db3GeoInvalid)
        XCTAssertNil(try h.read("r1"))
    }
}

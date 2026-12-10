import XCTest
@testable import JsBaoClient

/// #7042 behavior 10 — each request verb of `client.documents.ingests` and
/// `client.db3.ingests` sends the method and path it sent before their path
/// helpers took the suffix form the API status scan reads, and a db3 or
/// session id of only dots is still refused before any request.
final class IngestPathHelpersHermeticTests: XCTestCase {

    private static let session = #"{"sessionId":"S1","documentId":"D1","state":"uploading","mode":"merge","reserveEpoch":"open","refusedRows":0}"#

    private func transport() -> RecordingTransport {
        RecordingTransport(responder: { call in
            let json: String
            if call.path.hasSuffix("/chunks") {
                json = #"{"ok":true,"bytes":3,"ordinal":0}"#
            } else if call.method == .get && (call.path.hasSuffix("/ingest") || call.path.contains("/ingest?")) {
                json = #"{"items":[],"hasMore":false}"#
            } else {
                json = Self.session
            }
            return TransportResponse(status: 200, headers: ["Content-Type": "application/json"], body: Data(json.utf8))
        })
    }

    private func chunk() throws -> DocumentIngestChunk {
        let rows = [DocumentIngestRow(model: "Note", id: "n1", patch: ["title": .string("One")])]
        return try Db3IngestsAPI(transport: transport()).buildChunks(rows: rows)[0]
    }

    /// The method and path of every call, in order.
    private func sent(_ recording: RecordingTransport) -> [String] {
        recording.calls.map { "\($0.method.rawValue.uppercased()) \($0.path)" }
    }

    @available(*, deprecated)
    func testEachDocumentsVerbSendsItsMethodAndPath() async throws {
        let recording = transport()
        let api = DocumentIngestsAPI(transport: recording)
        let chunk = try chunk()
        _ = try await api.create(documentId: "D 1")
        _ = try await api.create(documentId: "D 1", options: DocumentIngestCreateOptions(mode: .refresh, models: ["Note"]))
        _ = try await api.uploadChunk(documentId: "D 1", sessionId: "S/1", chunk: chunk)
        _ = try await api.commit(documentId: "D 1", sessionId: "S/1")
        _ = try await api.abort(documentId: "D 1", sessionId: "S/1")
        _ = try await api.get(documentId: "D 1", sessionId: "S/1")
        _ = try await api.list(documentId: "D 1")
        _ = try await api.list(documentId: "D 1", limit: 5, cursor: "c 1")
        XCTAssertEqual(sent(recording), [
            "POST /documents/D%201/ingest",
            "POST /documents/D%201/ingest",
            "POST /documents/D%201/ingest/S%2F1/chunks",
            "POST /documents/D%201/ingest/S%2F1/commit",
            "POST /documents/D%201/ingest/S%2F1/abort",
            "GET /documents/D%201/ingest/S%2F1",
            "GET /documents/D%201/ingest",
            "GET /documents/D%201/ingest?limit=5&cursor=c%201",
        ])
    }

    func testEachDb3VerbSendsItsMethodAndPath() async throws {
        let recording = transport()
        let api = Db3IngestsAPI(transport: recording)
        let chunk = try chunk()
        _ = try await api.create(db3Id: "D 1")
        _ = try await api.create(db3Id: "D 1", options: DocumentIngestCreateOptions(mode: .refresh, models: ["Note"]))
        _ = try await api.uploadChunk(db3Id: "D 1", sessionId: "S/1", chunk: chunk)
        _ = try await api.commit(db3Id: "D 1", sessionId: "S/1")
        _ = try await api.abort(db3Id: "D 1", sessionId: "S/1")
        _ = try await api.get(db3Id: "D 1", sessionId: "S/1")
        _ = try await api.list(db3Id: "D 1")
        _ = try await api.list(db3Id: "D 1", limit: 5, cursor: "c 1")
        XCTAssertEqual(sent(recording), [
            "POST /db3/D%201/ingest",
            "POST /db3/D%201/ingest",
            "POST /db3/D%201/ingest/S%2F1/chunks",
            "POST /db3/D%201/ingest/S%2F1/commit",
            "POST /db3/D%201/ingest/S%2F1/abort",
            "GET /db3/D%201/ingest/S%2F1",
            "GET /db3/D%201/ingest",
            "GET /db3/D%201/ingest?limit=5&cursor=c%201",
        ])
    }

    func testADotDb3OrSessionIdIsRefusedBeforeAnyRequest() async throws {
        let recording = transport()
        let api = Db3IngestsAPI(transport: recording)
        let chunk = try chunk()
        let calls: [(String, () async throws -> Void)] = [
            ("create .", { _ = try await api.create(db3Id: ".") }),
            ("list ..", { _ = try await api.list(db3Id: "..") }),
            ("get db3 ..", { _ = try await api.get(db3Id: "..", sessionId: "S1") }),
            ("get session .", { _ = try await api.get(db3Id: "D1", sessionId: ".") }),
            ("commit session ..", { _ = try await api.commit(db3Id: "D1", sessionId: "..") }),
            ("abort session .", { _ = try await api.abort(db3Id: "D1", sessionId: ".") }),
            ("upload session ..", { _ = try await api.uploadChunk(db3Id: "D1", sessionId: "..", chunk: chunk) }),
            ("upload db3 .", { _ = try await api.uploadChunk(db3Id: ".", sessionId: "S1", chunk: chunk) }),
        ]
        for (name, call) in calls {
            do {
                try await call()
                XCTFail("\(name): expected a refusal")
            } catch let error as JsBaoError {
                XCTAssertEqual(error.code, .invalidArgument, name)
            }
        }
        XCTAssertEqual(recording.calls.count, 0)
    }
}

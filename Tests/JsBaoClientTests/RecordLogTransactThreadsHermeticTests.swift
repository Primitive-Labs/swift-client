import XCTest
import YSwift
@testable import JsBaoClient

/// Two `transact` bodies running at the same time on two threads against one
/// db3 each commit one entry holding only that body's records (#6517).
///
/// A body is a synchronous closure, and the binding keeps each thread's
/// staged writes apart, so a save made in a body always belongs to that
/// body's call: Swift needs no transaction handle to keep parallel calls
/// apart. Both bodies are held open together by a barrier before either
/// finishes, so the calls overlap for certain. No server: a real binding and
/// store over SQLite.
final class RecordLogTransactThreadsHermeticTests: XCTestCase {

    private var directories: [String] = []

    override func tearDown() {
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        super.tearDown()
    }

    private static let schema = PrimitiveSchema(
        name: "Note",
        fields: [
            "id": FieldDescriptor(type: .id),
            "title": FieldDescriptor(type: .string),
        ]
    )

    func testTwoThreadsTransactingAtOnceEachCommitTheirOwnEntry() async throws {
        let directory = NSTemporaryDirectory() + "/record-log-transact-threads-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let provider = SQLiteStorageProvider(path: directory + "/store.sqlite")
        try await provider.initialize(namespace: "test")
        let documentId = "rl-\(UUID().uuidString.prefix(8))"
        let binding = try RecordLogDocumentBinding(
            host: provider, documentId: documentId, clientId: "client-1",
            logger: Logger(level: .none)
        )
        let model = MultiDocModel(schema: Self.schema).connect(docId: documentId, doc: YDocument())
        try model.bindRecordLog(binding)

        // Each body saves one record, waits until the other body has saved
        // one too, then saves its second record and ends.
        let arrived = [DispatchSemaphore(value: 0), DispatchSemaphore(value: 0)]
        let finished = DispatchGroup()
        let failures = LockedBox<[String]>([])
        let prefixes = ["a", "b"]
        var threads: [Thread] = []
        for (index, prefix) in prefixes.enumerated() {
            finished.enter()
            let thread = Thread {
                defer { finished.leave() }
                do {
                    try model.transact {
                        _ = try model.create(id: "\(prefix)1", values: ["title": .string("\(prefix)1")])
                        arrived[index].signal()
                        if arrived[1 - index].wait(timeout: .now() + 10) == .timedOut {
                            failures.withValue { $0.append("\(prefix): the other body never opened") }
                        }
                        _ = try model.create(id: "\(prefix)2", values: ["title": .string("\(prefix)2")])
                    }
                } catch {
                    failures.withValue { $0.append("\(prefix): \(error)") }
                }
            }
            threads.append(thread)
        }
        for thread in threads { thread.start() }
        XCTAssertEqual(finished.wait(timeout: .now() + 30), .success, "both bodies ended")
        XCTAssertEqual(failures.value, [])

        let entries = try binding.store.pendingOf(binding.writer).map { entry in
            ([entry.m] + (entry.also ?? [])).map(\.id).sorted()
        }
        XCTAssertEqual(entries.sorted { $0.joined() < $1.joined() }, [["a1", "a2"], ["b1", "b2"]],
                       "one entry per body, each holding only that body's records")
    }
}

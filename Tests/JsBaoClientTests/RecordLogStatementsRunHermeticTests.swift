import XCTest
@testable import JsBaoClient

/// `RecordLogStatementsRun.during` answers the statements its own work ran
/// (#6688).
///
/// A client shares one connection between the test's call and its own
/// background work (a create's follow-up reading a db3's state, a deferred
/// commit), so a trace of the whole connection can catch a statement the
/// call never ran: `Db3LocalOnlyTypedSiblingHermeticTests` saw "an extra
/// record_log_state SELECT" in a whole-suite run that way. Only what the
/// body's own thread runs is the body's.
///
/// Hermetic: a SQLite file in a temporary directory.
final class RecordLogStatementsRunHermeticTests: XCTestCase {

    private var directories: [String] = []

    override func tearDown() async throws {
        for directory in directories { try? FileManager.default.removeItem(atPath: directory) }
        directories = []
        try await super.tearDown()
    }

    private func provider() async throws -> SQLiteStorageProvider {
        let directory = NSTemporaryDirectory() + "/statements-run-6688-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let provider = SQLiteStorageProvider(path: directory + "/store.sqlite")
        try await provider.initialize(namespace: "test")
        return provider
    }

    func testAStatementAnotherThreadRunsWhileTheBodyRunsIsNotTheBodys() async throws {
        let provider = try await provider()
        let statements = try RecordLogStatementsRun.during(provider) {
            let elsewhere = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                _ = try? provider.withRecordLogConnection { try $0.query("SELECT 1 AS elsewhere", []) }
                elsewhere.signal()
            }
            elsewhere.wait()
            _ = try provider.withRecordLogConnection { try $0.query("SELECT ? AS here", [.integer(2)]) }
        }
        XCTAssertEqual(statements, ["SELECT 2 AS here"], "the body's own statement, bound, and nothing else")
    }

    func testNothingRunAfterTheBodyIsTraced() async throws {
        let provider = try await provider()
        let statements = try RecordLogStatementsRun.during(provider) {}
        _ = try provider.withRecordLogConnection { try $0.query("SELECT 3 AS after", []) }
        XCTAssertEqual(statements, [])
    }
}

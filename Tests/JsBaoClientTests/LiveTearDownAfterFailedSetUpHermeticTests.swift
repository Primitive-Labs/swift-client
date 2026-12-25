import XCTest

/// A live class whose `setUp` throws before it made its temporary directory
/// (the dev server went away mid-run, so `TestContext.initialize` failed)
/// still runs `tearDown`. Before #7421, `OfflineTests` and `PersistenceTests`
/// force-unwrapped the nil `tempDir` there, and the crash took down the whole
/// xctest process, failing every class after it. Each case below builds the
/// live class in the state such a `setUp` leaves and tears it down: it must
/// return, not trap. No server is involved: the context was never initialised,
/// so it created no app to clean up.
@available(*, deprecated)
final class LiveTearDownAfterFailedSetUpHermeticTests: XCTestCase {
    func testOfflineTestsTearsDownWithoutATempDir() async throws {
        let live = OfflineTests()
        live.ctx = TestContext()
        XCTAssertNil(live.tempDir)
        try await live.tearDown()
    }

    func testPersistenceTestsTearsDownWithoutATempDir() async throws {
        let live = PersistenceTests()
        live.ctx = TestContext()
        XCTAssertNil(live.tempDir)
        try await live.tearDown()
    }

    // #7452: the record-log classes read their nil `directory` the same way
    // once the dev server was lost mid-suite. Their setUp never ran here, so
    // every property is in the state a setUp that threw first leaves.
    func testRecordLogLiveTestsTearsDownWithoutADirectory() async throws {
        try await RecordLogLiveTests().tearDown()
    }

    func testRecordLogPrincipalLiveTestsTearsDownWithoutADirectory() async throws {
        try await RecordLogPrincipalLiveTests().tearDown()
    }
}

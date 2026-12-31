import Foundation
import XCTest
@testable import JsBaoClient

/// The state address reuse leaves in ``RecordLogLiveness`` (#7805): a live
/// host whose key holds what a freed host recorded. Built with
/// `rekeyForTest`, so it does not wait for the allocator to reuse an address.
enum FreedHost {
    /// A new provider for `path`, not yet initialized, under whose key the
    /// table holds what `record` recorded for a provider that is now freed.
    static func successor(
        path: String = ":memory:", file: StaticString = #filePath, line: UInt = #line,
        recording record: (SQLiteStorageProvider) -> Void
    ) -> SQLiteStorageProvider {
        let (freed, first) = recordAndFree(record)
        XCTAssertTrue(first.isReleased, "the first host is still retained", file: file, line: line)
        let next = SQLiteStorageProvider(path: path)
        XCTAssertTrue(
            RecordLogLiveness.rekeyForTest(from: freed, to: next),
            "nothing was recorded under the freed host", file: file, line: line
        )
        return next
    }

    /// Record on a provider and drop its only reference by returning.
    @inline(never)
    static func recordAndFree(
        _ record: (SQLiteStorageProvider) -> Void
    ) -> (id: ObjectIdentifier, host: WeakBox<SQLiteStorageProvider>) {
        let host = SQLiteStorageProvider(path: ":memory:")
        record(host)
        return (ObjectIdentifier(host), WeakBox(host))
    }
}

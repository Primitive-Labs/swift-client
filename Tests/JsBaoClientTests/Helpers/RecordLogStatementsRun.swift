import Foundation
import JsBaoSQLite
@testable import JsBaoClient

/// The statements a synchronous piece of work runs on one provider's
/// connection, each expanded with its bound values.
///
/// A client shares that connection with its own background work (a create's
/// follow-up reading a db3's state, a deferred commit), which may run a
/// statement while the work does. Only the statements run on the work's own
/// thread are answered: the provider runs a caller's `withRecordLogConnection`
/// body with `queue.sync`, on the caller's thread, while background work
/// reaches the connection from threads of its own.
enum RecordLogStatementsRun {

    /// Every statement the traced thread ran while `body` runs, in order.
    private final class Trace: @unchecked Sendable {
        let lock = NSLock()
        let thread = pthread_self()
        var statements: [String] = []
    }

    /// Trace `provider`'s connection while `body` runs, answering the
    /// statements `body` ran and none another thread ran meanwhile.
    static func during(_ provider: SQLiteStorageProvider, _ body: () throws -> Void) throws -> [String] {
        let trace = Trace()
        let context = Unmanaged.passRetained(trace).toOpaque()
        defer { Unmanaged<Trace>.fromOpaque(context).release() }
        _ = try provider.withRecordLogConnection { connection in
            sqlite3_trace_v2(connection.rawHandle, UInt32(SQLITE_TRACE_STMT), { _, context, statement, _ in
                guard let context, let statement else { return 0 }
                let trace = Unmanaged<Trace>.fromOpaque(context).takeUnretainedValue()
                guard pthread_equal(pthread_self(), trace.thread) != 0,
                      let expanded = sqlite3_expanded_sql(OpaquePointer(statement)) else { return 0 }
                defer { sqlite3_free(expanded) }
                let text = String(cString: expanded)
                trace.lock.withLock { trace.statements.append(text) }
                return 0
            }, context)
        }
        defer { _ = try? provider.withRecordLogConnection { sqlite3_trace_v2($0.rawHandle, 0, nil, nil) } }
        try body()
        return trace.lock.withLock { trace.statements }
    }
}

import Foundation
import JsBaoSQLite
@testable import JsBaoClient

/// The file `userId`'s record-log store lives in beside the app file at
/// `appPath` (#7212): every user has one of their own.
func recordLogStoreFile(_ appPath: String, _ userId: String) -> String {
    let hex = hashSHA256(Data(userId.utf8)).map { String(format: "%02x", $0) }.joined()
    return appPath + ".record-log." + hex.prefix(32) + ".sqlite"
}

/// The file `userId`'s record-log store lives in beside `client`'s app file.
func recordLogStoreFile(of client: JsBaoClient, _ userId: String) async throws -> String {
    let provider = await client.offlineStore.getStorageProvider()
    guard let appPath = (provider as? SQLiteStorageProvider)?.databaseFilePath else {
        throw JsBaoError(code: .unavailable, message: "the client's storage is not a SQLite file")
    }
    return recordLogStoreFile(appPath, userId)
}

/// One integer `sql` answers on the record-log store file at `path`, read
/// through a connection of the test's own; 0 when the file does not exist.
func recordLogStoreCount(_ path: String, _ sql: String, _ text: [String] = []) throws -> Int {
    guard FileManager.default.fileExists(atPath: path) else { return 0 }
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
        throw JsBaoError(code: .unavailable, message: "cannot open \(path)")
    }
    sqlite3_busy_timeout(db, 5_000)
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
        throw JsBaoError(code: .unavailable, message: String(cString: sqlite3_errmsg(db)))
    }
    defer { sqlite3_finalize(statement) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    for (index, value) in text.enumerated() { sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient) }
    guard sqlite3_step(statement) == SQLITE_ROW else { return 0 }
    return Int(sqlite3_column_int64(statement, 0))
}

import CSQLite

/// Test-only DDL fixture for composite foreign keys and non-ASCII identifiers.
final class SQLiteConnection {
    private let database: OpaquePointer
    private struct SQLiteFailure: Error { let code: Int32 }
    init(path: String) throws {
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE, nil)
        guard status == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw SQLiteFailure(code: status)
        }
        database = handle
    }
    deinit { sqlite3_close(database) }
    func execute(_ sql: String) throws {
        let status = sqlite3_exec(database, sql, nil, nil, nil)
        guard status == SQLITE_OK else { throw SQLiteFailure(code: status) }
    }
}

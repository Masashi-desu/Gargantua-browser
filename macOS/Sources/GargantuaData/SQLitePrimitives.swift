import Foundation
import CSQLite

public enum SQLiteStoreError: Error, Equatable, Sendable, LocalizedError {
    case openFailed(code: Int32, message: String)
    case executionFailed(code: Int32, message: String, statement: String)
    case bindingFailed(code: Int32, index: Int32)
    case unexpectedRow
    case invalidPayload(String)
    case unsupportedSchemaVersion(found: Int, supported: Int)
    case migrationChecksumMismatch(version: Int, expected: String, actual: String)
    case unsafeJournalMode(String)
    case integrityCheckFailed(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let code, let message): "SQLite open failed (\(code)): \(message)"
        case .executionFailed(let code, let message, let statement):
            "SQLite statement failed (\(code)): \(message) [\(statement)]"
        case .bindingFailed(let code, let index): "SQLite bind failed (\(code)) at index \(index)"
        case .unexpectedRow: "SQLite returned an unexpected row shape"
        case .invalidPayload(let message): "Invalid stored payload: \(message)"
        case .unsupportedSchemaVersion(let found, let supported):
            "Database schema \(found) is newer than supported schema \(supported)"
        case .migrationChecksumMismatch(let version, let expected, let actual):
            "Migration \(version) checksum mismatch (expected \(expected), found \(actual))"
        case .unsafeJournalMode(let mode): "Unexpected SQLite journal mode: \(mode)"
        case .integrityCheckFailed(let result): "SQLite integrity check failed: \(result)"
        }
    }
}

enum SQLiteBinding {
    case null
    case text(String)
    case integer(Int64)
    case real(Double)
    case blob(Data)
}

/// Confined to SQLiteBrowserRepository's actor. Exactly one connection is created per repository.
final class SQLiteConnection {
    private var handle: OpaquePointer?

    init(path: String) throws {
        var opened: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let result = sqlite3_open_v2(path, &opened, flags, nil)
        guard result == SQLITE_OK, let opened else {
            let message = opened.map { String(cString: sqlite3_errmsg($0)) } ?? "No database handle"
            if let opened { sqlite3_close_v2(opened) }
            throw SQLiteStoreError.openFailed(code: result, message: message)
        }
        handle = opened
        sqlite3_extended_result_codes(opened, 1)
        sqlite3_busy_timeout(opened, 5_000)

        // Inspect before issuing journal-mode or migration writes so a damaged original is kept intact.
        let integrityResults: [String] = try query("PRAGMA quick_check(1)") { statement in
            guard let text = sqlite3_column_text(statement, 0) else { throw SQLiteStoreError.unexpectedRow }
            return String(cString: text)
        }
        guard integrityResults == ["ok"] else {
            throw SQLiteStoreError.integrityCheckFailed(integrityResults.joined(separator: "; "))
        }
        try execute("PRAGMA foreign_keys = ON")
        // SQLite 3.51.0 has a known WAL-reset corruption issue. Keep the initial release on
        // single-connection rollback journaling until all supported runtimes include the fix.
        let modes: [String] = try query("PRAGMA journal_mode = DELETE") { statement in
            guard let text = sqlite3_column_text(statement, 0) else { throw SQLiteStoreError.unexpectedRow }
            return String(cString: text).lowercased()
        }
        let expectedModes: Set<String> = path == ":memory:" ? ["memory"] : ["delete"]
        guard let actualMode = modes.first, expectedModes.contains(actualMode) else {
            throw SQLiteStoreError.unsafeJournalMode(modes.first ?? "missing")
        }
        try execute("PRAGMA synchronous = FULL")
        try execute("PRAGMA trusted_schema = OFF")
    }

    deinit {
        if let handle { sqlite3_close_v2(handle) }
    }

    func execute(_ sql: String, bindings: [SQLiteBinding] = []) throws {
        try withStatement(sql) { statement in
            try bind(bindings, to: statement)
            let result = sqlite3_step(statement)
            guard result == SQLITE_DONE else { throw statementError(code: result, sql: sql) }
        }
    }

    func query<T>(
        _ sql: String,
        bindings: [SQLiteBinding] = [],
        transform: (OpaquePointer) throws -> T
    ) throws -> [T] {
        try withStatement(sql) { statement in
            try bind(bindings, to: statement)
            var values: [T] = []
            while true {
                let result = sqlite3_step(statement)
                if result == SQLITE_ROW {
                    values.append(try transform(statement))
                } else if result == SQLITE_DONE {
                    return values
                } else {
                    throw statementError(code: result, sql: sql)
                }
            }
        }
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try execute("COMMIT")
            return value
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func lastInsertedRowID() -> Int64 {
        guard let handle else { return 0 }
        return sqlite3_last_insert_rowid(handle)
    }

    private func withStatement<T>(_ sql: String, body: (OpaquePointer) throws -> T) throws -> T {
        guard let handle else {
            throw SQLiteStoreError.openFailed(code: SQLITE_MISUSE, message: "Connection is closed")
        }
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let statement else { throw statementError(code: result, sql: sql) }
        defer { sqlite3_finalize(statement) }
        return try body(statement)
    }

    private func bind(_ values: [SQLiteBinding], to statement: OpaquePointer) throws {
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case .null:
                result = sqlite3_bind_null(statement, index)
            case .text(let value):
                result = value.withCString {
                    sqlite3_bind_text(statement, index, $0, -1, sqliteTransientDestructor())
                }
            case .integer(let value):
                result = sqlite3_bind_int64(statement, index, value)
            case .real(let value):
                result = sqlite3_bind_double(statement, index, value)
            case .blob(let value):
                result = value.withUnsafeBytes { bytes in
                    sqlite3_bind_blob(
                        statement,
                        index,
                        bytes.baseAddress,
                        Int32(bytes.count),
                        sqliteTransientDestructor()
                    )
                }
            }
            guard result == SQLITE_OK else {
                throw SQLiteStoreError.bindingFailed(code: result, index: index)
            }
        }
    }

    private func statementError(code: Int32, sql: String) -> SQLiteStoreError {
        let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "Connection is closed"
        return .executionFailed(code: code, message: message, statement: sql)
    }
}

private func sqliteTransientDestructor() -> sqlite3_destructor_type {
    unsafeBitCast(-1, to: sqlite3_destructor_type.self)
}

enum SQLitePayloadCodec {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw SQLiteStoreError.invalidPayload(String(describing: error))
        }
    }

    static func blob(from statement: OpaquePointer, column: Int32) throws -> Data {
        let count = Int(sqlite3_column_bytes(statement, column))
        if count == 0 { return Data() }
        guard let bytes = sqlite3_column_blob(statement, column) else {
            throw SQLiteStoreError.unexpectedRow
        }
        return Data(bytes: bytes, count: count)
    }
}

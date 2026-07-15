import Foundation
import CSQLite

struct SQLiteMigration {
    let version: Int
    let name: String
    let statements: [String]

    var checksum: String {
        let material = ([String(version), name] + statements).joined(separator: "\u{0}")
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in material.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(format: "%016llx", hash)
    }
}

enum SQLiteMigrator {
    static let currentVersion = 3

    static let migrations: [SQLiteMigration] = [
        SQLiteMigration(
            version: 1,
            name: "initial browser and profile data",
            statements: [
                """
                CREATE TABLE profiles (
                    id TEXT PRIMARY KEY NOT NULL,
                    name TEXT NOT NULL,
                    updated_at REAL NOT NULL,
                    payload BLOB NOT NULL
                )
                """,
                """
                CREATE TABLE windows (
                    id TEXT PRIMARY KEY NOT NULL,
                    profile_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
                    updated_at REAL NOT NULL,
                    payload BLOB NOT NULL
                )
                """,
                """
                CREATE TABLE tabs (
                    id TEXT PRIMARY KEY NOT NULL,
                    window_id TEXT NOT NULL REFERENCES windows(id) ON DELETE CASCADE,
                    profile_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
                    url TEXT,
                    updated_at REAL NOT NULL,
                    payload BLOB NOT NULL
                )
                """,
                """
                CREATE TABLE history (
                    id TEXT PRIMARY KEY NOT NULL,
                    profile_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
                    visited_at REAL NOT NULL,
                    url TEXT NOT NULL,
                    title TEXT NOT NULL,
                    payload BLOB NOT NULL
                )
                """,
                """
                CREATE TABLE bookmarks (
                    id TEXT PRIMARY KEY NOT NULL,
                    profile_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
                    parent_id TEXT REFERENCES bookmarks(id) ON DELETE SET NULL,
                    sort_order INTEGER NOT NULL,
                    title TEXT NOT NULL,
                    url TEXT,
                    updated_at REAL NOT NULL,
                    payload BLOB NOT NULL
                )
                """,
                """
                CREATE TABLE downloads (
                    id TEXT PRIMARY KEY NOT NULL,
                    profile_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
                    state TEXT NOT NULL,
                    source_url TEXT NOT NULL,
                    updated_at REAL NOT NULL,
                    payload BLOB NOT NULL
                )
                """,
                """
                CREATE TABLE permission_grants (
                    id TEXT PRIMARY KEY NOT NULL,
                    profile_id TEXT REFERENCES profiles(id) ON DELETE CASCADE,
                    subject_key TEXT NOT NULL,
                    scope TEXT NOT NULL,
                    decision TEXT NOT NULL,
                    expires_at REAL,
                    payload BLOB NOT NULL
                )
                """,
                """
                CREATE TABLE url_rules (
                    id TEXT PRIMARY KEY NOT NULL,
                    profile_id TEXT REFERENCES profiles(id) ON DELETE SET NULL,
                    priority INTEGER NOT NULL,
                    is_enabled INTEGER NOT NULL CHECK (is_enabled IN (0, 1)),
                    updated_at REAL NOT NULL,
                    payload BLOB NOT NULL
                )
                """,
                """
                CREATE TABLE dashboards (
                    id TEXT PRIMARY KEY NOT NULL,
                    profile_id TEXT NOT NULL UNIQUE REFERENCES profiles(id) ON DELETE CASCADE,
                    schema_version INTEGER NOT NULL CHECK (schema_version > 0),
                    updated_at REAL NOT NULL,
                    payload BLOB NOT NULL
                )
                """,
                """
                CREATE TABLE extensions (
                    id TEXT PRIMARY KEY NOT NULL,
                    name TEXT NOT NULL,
                    format TEXT NOT NULL,
                    updated_at REAL NOT NULL,
                    payload BLOB NOT NULL
                )
                """,
                """
                CREATE TABLE arbitrary_data (
                    id TEXT PRIMARY KEY NOT NULL,
                    profile_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
                    namespace TEXT NOT NULL,
                    owner_kind TEXT NOT NULL,
                    owner_id TEXT NOT NULL,
                    record_key TEXT NOT NULL,
                    schema_version INTEGER NOT NULL CHECK (schema_version > 0),
                    updated_at REAL NOT NULL,
                    payload BLOB NOT NULL,
                    UNIQUE (profile_id, namespace, owner_kind, owner_id, record_key)
                )
                """,
                """
                CREATE TABLE settings (
                    key TEXT PRIMARY KEY NOT NULL,
                    payload BLOB NOT NULL
                )
                """,
                """
                CREATE TABLE audit_log (
                    sequence INTEGER PRIMARY KEY AUTOINCREMENT,
                    id TEXT NOT NULL UNIQUE,
                    timestamp REAL NOT NULL,
                    actor_key TEXT NOT NULL,
                    action TEXT NOT NULL,
                    resource_kind TEXT NOT NULL,
                    resource_id TEXT NOT NULL,
                    profile_id TEXT,
                    outcome TEXT NOT NULL,
                    payload BLOB NOT NULL
                )
                """
            ]
        ),
        SQLiteMigration(
            version: 2,
            name: "query indexes and immutable audit records",
            statements: [
                "CREATE INDEX idx_windows_profile ON windows(profile_id)",
                "CREATE INDEX idx_tabs_window ON tabs(window_id)",
                "CREATE INDEX idx_tabs_profile ON tabs(profile_id)",
                "CREATE INDEX idx_history_profile_time ON history(profile_id, visited_at DESC)",
                "CREATE INDEX idx_bookmarks_profile_order ON bookmarks(profile_id, parent_id, sort_order)",
                "CREATE INDEX idx_downloads_profile_time ON downloads(profile_id, updated_at DESC)",
                "CREATE INDEX idx_permissions_subject ON permission_grants(subject_key, profile_id, scope)",
                "CREATE INDEX idx_url_rules_priority ON url_rules(is_enabled, priority DESC)",
                "CREATE INDEX idx_arbitrary_lookup ON arbitrary_data(profile_id, namespace, owner_kind, owner_id)",
                "CREATE INDEX idx_audit_time ON audit_log(timestamp DESC)",
                "CREATE INDEX idx_audit_actor ON audit_log(actor_key, timestamp DESC)",
                """
                CREATE TRIGGER audit_log_no_update
                BEFORE UPDATE ON audit_log
                BEGIN
                    SELECT RAISE(ABORT, 'audit_log is append-only');
                END
                """,
                """
                CREATE TRIGGER audit_log_no_delete
                BEFORE DELETE ON audit_log
                BEGIN
                    SELECT RAISE(ABORT, 'audit_log is append-only');
                END
                """
            ]
        ),
        SQLiteMigration(
            version: 3,
            name: "profile launcher items",
            statements: [
                """
                CREATE TABLE launcher_items (
                    id TEXT PRIMARY KEY NOT NULL,
                    profile_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
                    sort_order INTEGER NOT NULL,
                    title TEXT NOT NULL,
                    url TEXT NOT NULL,
                    updated_at REAL NOT NULL,
                    payload BLOB NOT NULL
                )
                """,
                "CREATE INDEX idx_launcher_items_profile_order ON launcher_items(profile_id, sort_order, id)",
            ]
        )
    ]

    static func migrate(_ connection: SQLiteConnection) throws {
        try connection.execute(
            """
            CREATE TABLE IF NOT EXISTS schema_migrations (
                version INTEGER PRIMARY KEY NOT NULL,
                name TEXT NOT NULL,
                checksum TEXT NOT NULL,
                applied_at REAL NOT NULL
            )
            """
        )
        let migrationColumns: [String] = try connection.query("PRAGMA table_info(schema_migrations)") {
            guard let text = sqlite3_column_text($0, 1) else { throw SQLiteStoreError.unexpectedRow }
            return String(cString: text)
        }
        if !migrationColumns.contains("checksum") {
            // Compatibility with pre-release developer databases created before checksums existed.
            try connection.execute("ALTER TABLE schema_migrations ADD COLUMN checksum TEXT")
            for migration in migrations {
                try connection.execute(
                    "UPDATE schema_migrations SET checksum = ? WHERE version = ?",
                    bindings: [.text(migration.checksum), .integer(Int64(migration.version))]
                )
            }
        }
        let versions: [Int] = try connection.query("SELECT COALESCE(MAX(version), 0) FROM schema_migrations") {
            Int(sqlite3_column_int64($0, 0))
        }
        let found = versions.first ?? 0
        guard found <= currentVersion else {
            throw SQLiteStoreError.unsupportedSchemaVersion(found: found, supported: currentVersion)
        }
        let applied: [(Int, String, String)] = try connection.query(
            "SELECT version, name, COALESCE(checksum, '') FROM schema_migrations ORDER BY version"
        ) { statement in
            guard let name = sqlite3_column_text(statement, 1),
                  let checksum = sqlite3_column_text(statement, 2) else {
                throw SQLiteStoreError.unexpectedRow
            }
            return (
                Int(sqlite3_column_int64(statement, 0)),
                String(cString: name),
                String(cString: checksum)
            )
        }
        for (version, name, checksum) in applied {
            guard let migration = migrations.first(where: { $0.version == version }) else { continue }
            let expected = migration.checksum
            guard name == migration.name, checksum == expected else {
                throw SQLiteStoreError.migrationChecksumMismatch(
                    version: version,
                    expected: expected,
                    actual: checksum
                )
            }
        }

        for migration in migrations where migration.version > found {
            try connection.transaction {
                // Another Gargantua process may have completed this migration while this
                // connection waited for the rollback-journal write lock.
                let currentVersions: [Int] = try connection.query(
                    "SELECT COALESCE(MAX(version), 0) FROM schema_migrations"
                ) { Int(sqlite3_column_int64($0, 0)) }
                if (currentVersions.first ?? 0) >= migration.version { return }
                for statement in migration.statements { try connection.execute(statement) }
                try connection.execute(
                    "INSERT INTO schema_migrations(version, name, checksum, applied_at) VALUES (?, ?, ?, ?)",
                    bindings: [
                        .integer(Int64(migration.version)),
                        .text(migration.name),
                        .text(migration.checksum),
                        .real(Date().timeIntervalSince1970)
                    ]
                )
            }
        }
    }
}

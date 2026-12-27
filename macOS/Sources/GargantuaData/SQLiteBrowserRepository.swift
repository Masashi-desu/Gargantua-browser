import Foundation
import GargantuaCore
import CSQLite

/// Actor-confined SQLite repository. The single connection is intentionally not pooled.
public actor SQLiteBrowserRepository: BrowserRepository {
    private let connection: SQLiteConnection
    private static let externalOpenPolicyKey = "external-open-policy"

    public init(databaseURL: URL) throws {
        let directory = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let connection = try SQLiteConnection(path: databaseURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: databaseURL.path)
        try SQLiteMigrator.migrate(connection)
        self.connection = connection
    }

    /// Primarily useful for unit tests and short-lived tools.
    public init(inMemory: Void) throws {
        let connection = try SQLiteConnection(path: ":memory:")
        try SQLiteMigrator.migrate(connection)
        self.connection = connection
    }

    public func databaseConfiguration() async throws -> SQLiteDatabaseConfiguration {
        let version = try scalarInteger("SELECT COALESCE(MAX(version), 0) FROM schema_migrations")
        let journal = try scalarText("PRAGMA journal_mode")
        let synchronous = try scalarInteger("PRAGMA synchronous")
        let foreignKeys = try scalarInteger("PRAGMA foreign_keys")
        return SQLiteDatabaseConfiguration(
            schemaVersion: version,
            journalMode: journal.lowercased(),
            synchronousLevel: synchronous,
            foreignKeysEnabled: foreignKeys == 1
        )
    }

    public func databaseOverview(profileID: ProfileID) async throws -> ProfileDatabaseOverview {
        let logicalSchemas: [StructuredDataSchemaSummary] = try connection.query(
            """
            SELECT namespace, owner_kind, schema_version, COUNT(*)
            FROM arbitrary_data
            WHERE profile_id = ?
            GROUP BY namespace, owner_kind, schema_version
            ORDER BY namespace COLLATE NOCASE, owner_kind, schema_version
            """,
            bindings: [.text(profileID.description)]
        ) { statement in
            guard let namespace = sqlite3_column_text(statement, 0),
                  let ownerKind = sqlite3_column_text(statement, 1) else {
                throw SQLiteStoreError.unexpectedRow
            }
            let rawSchemaVersion = sqlite3_column_int64(statement, 2)
            guard rawSchemaVersion > 0 else { throw SQLiteStoreError.unexpectedRow }
            return StructuredDataSchemaSummary(
                namespace: String(cString: namespace),
                ownerKind: String(cString: ownerKind),
                schemaVersion: UInt(rawSchemaVersion),
                recordCount: Int(sqlite3_column_int64(statement, 3))
            )
        }

        let tableDefinitions: [(name: String, creationSQL: String)] = try connection.query(
            """
            SELECT name, COALESCE(sql, '')
            FROM main.sqlite_schema
            WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
            ORDER BY name COLLATE NOCASE
            """
        ) { statement in
            guard let name = sqlite3_column_text(statement, 0),
                  let sql = sqlite3_column_text(statement, 1) else {
                throw SQLiteStoreError.unexpectedRow
            }
            return (String(cString: name), String(cString: sql))
        }

        var tables: [SQLiteTableSummary] = []
        for definition in tableDefinitions {
            let quotedName = Self.quotedIdentifier(definition.name)
            let columns: [SQLiteTableColumnSummary] = try connection.query(
                "PRAGMA main.table_info(\(quotedName))"
            ) { statement in
                guard let name = sqlite3_column_text(statement, 1),
                      let declaredType = sqlite3_column_text(statement, 2) else {
                    throw SQLiteStoreError.unexpectedRow
                }
                let defaultValue = sqlite3_column_type(statement, 4) == SQLITE_NULL
                    ? nil
                    : sqlite3_column_text(statement, 4).map { String(cString: $0) }
                return SQLiteTableColumnSummary(
                    position: Int(sqlite3_column_int64(statement, 0)),
                    name: String(cString: name),
                    declaredType: String(cString: declaredType),
                    isRequired: sqlite3_column_int(statement, 3) != 0,
                    defaultValue: defaultValue,
                    primaryKeyPosition: Int(sqlite3_column_int64(statement, 5))
                )
            }

            let countSQL: String
            if definition.name == "profiles" {
                countSQL = "SELECT COUNT(*) FROM main.\(quotedName) WHERE id = ?"
            } else if columns.contains(where: { $0.name == "profile_id" }) {
                countSQL = "SELECT COUNT(*) FROM main.\(quotedName) WHERE profile_id = ?"
            } else {
                continue
            }
            let counts: [Int] = try connection.query(
                countSQL,
                bindings: [.text(profileID.description)]
            ) { Int(sqlite3_column_int64($0, 0)) }
            guard let count = counts.first else { throw SQLiteStoreError.unexpectedRow }
            tables.append(SQLiteTableSummary(
                schemaName: "main",
                name: definition.name,
                profileRowCount: count,
                columns: columns,
                creationSQL: definition.creationSQL
            ))
        }

        return ProfileDatabaseOverview(
            structuredDataSchemas: logicalSchemas,
            tables: tables,
            foreignKeys: try tables.flatMap { try foreignKeys(from: $0, in: tables) }
        )
    }

    private func foreignKeys(
        from source: SQLiteTableSummary,
        in tables: [SQLiteTableSummary]
    ) throws -> [SQLiteForeignKeySummary] {
        typealias Part = (id: Int, table: String, from: String, to: String?)
        let parts: [Part] = try connection.query(
            """
            SELECT id, "table", "from", "to"
            FROM pragma_foreign_key_list(?, 'main')
            ORDER BY id, seq
            """,
            bindings: [.text(source.name)]
        ) { statement in
            guard let table = sqlite3_column_text(statement, 1),
                  let from = sqlite3_column_text(statement, 2) else {
                throw SQLiteStoreError.unexpectedRow
            }
            return (
                Int(sqlite3_column_int64(statement, 0)),
                String(cString: table),
                String(cString: from),
                sqlite3_column_text(statement, 3).map { String(cString: $0) }
            )
        }

        // Match visible identifiers using SQLite's own case rules. REFERENCES
        // without a column list uses the parent's primary key in constraint order.
        let constraints = Dictionary(grouping: parts, by: \.id)
        return constraints.keys.sorted().compactMap { id in
            guard let parts = constraints[id], let first = parts.first,
                  let target = tables.first(where: { sqlite3_stricmp($0.name, first.table) == 0 })
            else { return nil }

            var columns: [SQLiteForeignKeySummary.ColumnPair] = []
            for (index, part) in parts.enumerated() {
                guard let from = source.columns.first(where: { sqlite3_stricmp($0.name, part.from) == 0 }),
                      let to = target.columns.first(where: { column in
                          if let name = part.to { return sqlite3_stricmp(column.name, name) == 0 }
                          return column.primaryKeyPosition == index + 1
                      }) else { return nil }
                columns.append(.init(source: from.name, target: to.name))
            }
            return SQLiteForeignKeySummary(sourceTableID: source.id, targetTableID: target.id, columns: columns)
        }
    }

    public func saveProfile(_ value: BrowserProfile) async throws {
        try saveProfileSynchronously(value)
    }

    public func profile(id: ProfileID) async throws -> BrowserProfile? {
        try entity(BrowserProfile.self, table: "profiles", id: id.description)
    }

    public func profiles() async throws -> [BrowserProfile] {
        try entities(
            BrowserProfile.self,
            sql: "SELECT payload FROM profiles ORDER BY name COLLATE NOCASE, id"
        )
    }

    public func deleteProfile(id: ProfileID) async throws {
        try connection.transaction {
            let installed: [BrowserExtensionMetadata] = try entities(
                BrowserExtensionMetadata.self,
                sql: "SELECT payload FROM extensions ORDER BY id"
            )
            for var metadata in installed {
                let before = metadata.profileBindings.count
                metadata.profileBindings.removeAll { $0.profileID == id }
                if metadata.profileBindings.count != before { try saveExtensionSynchronously(metadata) }
            }
            try connection.execute("DELETE FROM url_rules WHERE profile_id = ?", bindings: [.text(id.description)])
            if case .explicitlySelected(id) = try externalOpenPolicySynchronously().defaultProfile {
                try saveSetting(ExternalOpenPolicy(), key: Self.externalOpenPolicyKey)
            }
            try connection.execute("DELETE FROM profiles WHERE id = ?", bindings: [.text(id.description)])
        }
    }

    public func saveWindow(_ value: BrowserWindow) async throws {
        try saveWindowSynchronously(value)
    }

    private func saveWindowSynchronously(_ value: BrowserWindow) throws {
        try connection.execute(
            """
            INSERT INTO windows(id, profile_id, updated_at, payload) VALUES (?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                profile_id = excluded.profile_id,
                updated_at = excluded.updated_at,
                payload = excluded.payload
            """,
            bindings: [
                .text(value.id.description), .text(value.profileID.description),
                .real(value.updatedAt.timeIntervalSince1970), .blob(try SQLitePayloadCodec.encode(value))
            ]
        )
    }

    public func window(id: WindowID) async throws -> BrowserWindow? {
        try entity(BrowserWindow.self, table: "windows", id: id.description)
    }

    public func windows(profileID: ProfileID) async throws -> [BrowserWindow] {
        try entities(
            BrowserWindow.self,
            sql: "SELECT payload FROM windows WHERE profile_id = ? ORDER BY updated_at, id",
            bindings: [.text(profileID.description)]
        )
    }

    public func deleteWindow(id: WindowID) async throws {
        try delete(table: "windows", id: id.description)
    }

    public func saveTab(_ value: BrowserTab) async throws {
        try saveTabSynchronously(value)
    }

    public func saveTab(_ tab: BrowserTab, with window: BrowserWindow) async throws {
        try connection.transaction {
            // The window must exist first to satisfy the tab foreign key. Keeping both writes in
            // one transaction also means a fresh window can never become durably half-created.
            try saveWindowSynchronously(window)
            try saveTabSynchronously(tab)
        }
    }

    private func saveTabSynchronously(_ value: BrowserTab) throws {
        try connection.execute(
            """
            INSERT INTO tabs(id, window_id, profile_id, url, updated_at, payload) VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                window_id = excluded.window_id,
                profile_id = excluded.profile_id,
                url = excluded.url,
                updated_at = excluded.updated_at,
                payload = excluded.payload
            """,
            bindings: [
                .text(value.id.description), .text(value.windowID.description),
                .text(value.profileID.description), binding(value.url?.absoluteString),
                .real(value.updatedAt.timeIntervalSince1970), .blob(try SQLitePayloadCodec.encode(value))
            ]
        )
    }

    public func tab(id: TabID) async throws -> BrowserTab? {
        try entity(BrowserTab.self, table: "tabs", id: id.description)
    }

    public func tabs(windowID: WindowID) async throws -> [BrowserTab] {
        try entities(
            BrowserTab.self,
            sql: "SELECT payload FROM tabs WHERE window_id = ? ORDER BY updated_at, id",
            bindings: [.text(windowID.description)]
        )
    }

    public func deleteTab(id: TabID) async throws { try delete(table: "tabs", id: id.description) }

    public func deleteTab(id: TabID, saving window: BrowserWindow) async throws {
        try connection.transaction {
            try connection.execute("DELETE FROM tabs WHERE id = ?", bindings: [.text(id.description)])
            try saveWindowSynchronously(window)
        }
    }

    public func saveNavigation(_ tab: BrowserTab, historyEntry: HistoryEntry?) async throws {
        try connection.transaction {
            try saveTabSynchronously(tab)
            if let historyEntry { try saveHistoryEntrySynchronously(historyEntry) }
        }
    }

    public func restoreNavigation(
        _ tab: BrowserTab,
        previousHistoryEntry: HistoryEntry?,
        removingHistoryEntry id: HistoryEntryID?
    ) async throws {
        try connection.transaction {
            if let id {
                try connection.execute("DELETE FROM history WHERE id = ?", bindings: [.text(id.description)])
            }
            if let previousHistoryEntry { try saveHistoryEntrySynchronously(previousHistoryEntry) }
            try saveTabSynchronously(tab)
        }
    }

    public func saveHistoryEntry(_ value: HistoryEntry) async throws {
        try saveHistoryEntrySynchronously(value)
    }

    private func saveHistoryEntrySynchronously(_ value: HistoryEntry) throws {
        try connection.execute(
            """
            INSERT INTO history(id, profile_id, visited_at, url, title, payload) VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                profile_id = excluded.profile_id,
                visited_at = excluded.visited_at,
                url = excluded.url,
                title = excluded.title,
                payload = excluded.payload
            """,
            bindings: [
                .text(value.id.description), .text(value.profileID.description),
                .real(value.visitedAt.timeIntervalSince1970), .text(value.url.absoluteString),
                .text(value.title), .blob(try SQLitePayloadCodec.encode(value))
            ]
        )
    }

    public func history(profileID: ProfileID, limit: Int = 1_000) async throws -> [HistoryEntry] {
        try entities(
            HistoryEntry.self,
            sql: "SELECT payload FROM history WHERE profile_id = ? ORDER BY visited_at DESC, id LIMIT ?",
            bindings: [.text(profileID.description), .integer(Int64(bounded(limit)))]
        )
    }

    public func deleteHistory(profileID: ProfileID) async throws {
        try connection.execute("DELETE FROM history WHERE profile_id = ?", bindings: [.text(profileID.description)])
    }

    public func saveBookmark(_ value: Bookmark) async throws { try saveBookmarkSynchronously(value) }

    public func saveBookmarks(_ values: [Bookmark]) async throws {
        try connection.transaction {
            for value in values {
                try saveBookmarkSynchronously(value)
            }
        }
    }

    public func saveLauncherItem(_ value: LauncherItem) async throws {
        try connection.execute(
            """
            INSERT INTO launcher_items(id, profile_id, sort_order, title, url, updated_at, payload)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                profile_id = excluded.profile_id,
                sort_order = excluded.sort_order,
                title = excluded.title,
                url = excluded.url,
                updated_at = excluded.updated_at,
                payload = excluded.payload
            """,
            bindings: [
                .text(value.id.description), .text(value.profileID.description),
                .integer(Int64(value.sortOrder)), .text(value.title), .text(value.url.absoluteString),
                .real(value.updatedAt.timeIntervalSince1970), .blob(try SQLitePayloadCodec.encode(value)),
            ]
        )
    }

    public func launcherItem(id: LauncherItemID) async throws -> LauncherItem? {
        try entity(LauncherItem.self, table: "launcher_items", id: id.description)
    }

    public func launcherItems(profileID: ProfileID) async throws -> [LauncherItem] {
        try entities(
            LauncherItem.self,
            sql: "SELECT payload FROM launcher_items WHERE profile_id = ? ORDER BY sort_order, id",
            bindings: [.text(profileID.description)]
        )
    }

    public func deleteLauncherItem(id: LauncherItemID) async throws {
        try delete(table: "launcher_items", id: id.description)
    }

    public func bookmark(id: BookmarkID) async throws -> Bookmark? {
        try entity(Bookmark.self, table: "bookmarks", id: id.description)
    }

    public func bookmarks(profileID: ProfileID) async throws -> [Bookmark] {
        try entities(
            Bookmark.self,
            sql: "SELECT payload FROM bookmarks WHERE profile_id = ? ORDER BY parent_id, sort_order, id",
            bindings: [.text(profileID.description)]
        )
    }

    public func deleteBookmark(id: BookmarkID) async throws {
        try connection.transaction {
            let children: [Bookmark] = try entities(
                Bookmark.self,
                sql: "SELECT payload FROM bookmarks WHERE parent_id = ?",
                bindings: [.text(id.description)]
            )
            for var child in children {
                child.parentID = nil
                try saveBookmarkSynchronously(child)
            }
            try connection.execute("DELETE FROM bookmarks WHERE id = ?", bindings: [.text(id.description)])
        }
    }

    public func saveDownload(_ value: BrowserDownload) async throws {
        try connection.execute(
            """
            INSERT INTO downloads(id, profile_id, state, source_url, updated_at, payload) VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                profile_id = excluded.profile_id,
                state = excluded.state,
                source_url = excluded.source_url,
                updated_at = excluded.updated_at,
                payload = excluded.payload
            """,
            bindings: [
                .text(value.id.description), .text(value.profileID.description), .text(value.state.rawValue),
                .text(value.sourceURL.absoluteString), .real(value.updatedAt.timeIntervalSince1970),
                .blob(try SQLitePayloadCodec.encode(value))
            ]
        )
    }

    public func download(id: DownloadID) async throws -> BrowserDownload? {
        try entity(BrowserDownload.self, table: "downloads", id: id.description)
    }

    public func downloads(profileID: ProfileID, limit: Int = 1_000) async throws -> [BrowserDownload] {
        try entities(
            BrowserDownload.self,
            sql: "SELECT payload FROM downloads WHERE profile_id = ? ORDER BY updated_at DESC, id LIMIT ?",
            bindings: [.text(profileID.description), .integer(Int64(bounded(limit)))]
        )
    }

    public func savePermissionGrant(_ value: PermissionGrant) async throws {
        try savePermissionGrantSynchronously(value)
    }

    public func savePermissionGrants(_ values: [PermissionGrant]) async throws {
        guard !values.isEmpty else { return }
        try connection.transaction {
            for value in values {
                try savePermissionGrantSynchronously(value)
            }
        }
    }

    private func savePermissionGrantSynchronously(_ value: PermissionGrant) throws {
        try connection.execute(
            """
            INSERT INTO permission_grants(id, profile_id, subject_key, scope, decision, expires_at, payload)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                profile_id = excluded.profile_id,
                subject_key = excluded.subject_key,
                scope = excluded.scope,
                decision = excluded.decision,
                expires_at = excluded.expires_at,
                payload = excluded.payload
            """,
            bindings: [
                .text(value.id.description), binding(value.profileID?.description), .text(value.subject.stableKey),
                .text(value.scope.rawValue), .text(value.decision.rawValue),
                value.expiresAt.map { .real($0.timeIntervalSince1970) } ?? .null,
                .blob(try SQLitePayloadCodec.encode(value))
            ]
        )
    }

    public func permissionGrants() async throws -> [PermissionGrant] {
        try entities(
            PermissionGrant.self,
            sql: "SELECT payload FROM permission_grants ORDER BY subject_key, scope, id"
        )
    }

    public func permissionGrants(subject: ActorIdentity, profileID: ProfileID?) async throws -> [PermissionGrant] {
        let profileClause = profileID == nil ? "profile_id IS NULL" : "(profile_id IS NULL OR profile_id = ?)"
        let bindings: [SQLiteBinding] = profileID.map { [.text(subject.stableKey), .text($0.description)] }
            ?? [.text(subject.stableKey)]
        return try entities(
            PermissionGrant.self,
            sql: "SELECT payload FROM permission_grants WHERE subject_key = ? AND \(profileClause) ORDER BY scope, id",
            bindings: bindings
        )
    }

    public func deletePermissionGrant(id: PermissionGrantID) async throws {
        try delete(table: "permission_grants", id: id.description)
    }

    public func saveURLRule(_ value: URLRoutingRule) async throws {
        try connection.execute(
            """
            INSERT INTO url_rules(id, profile_id, priority, is_enabled, updated_at, payload) VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                profile_id = excluded.profile_id,
                priority = excluded.priority,
                is_enabled = excluded.is_enabled,
                updated_at = excluded.updated_at,
                payload = excluded.payload
            """,
            bindings: [
                .text(value.id.description), binding(value.profileID?.description), .integer(Int64(value.priority)),
                .integer(value.isEnabled ? 1 : 0), .real(value.updatedAt.timeIntervalSince1970),
                .blob(try SQLitePayloadCodec.encode(value))
            ]
        )
    }

    public func urlRules() async throws -> [URLRoutingRule] {
        try entities(
            URLRoutingRule.self,
            sql: "SELECT payload FROM url_rules ORDER BY priority DESC, updated_at DESC, id"
        )
    }

    public func deleteURLRule(id: URLRuleID) async throws { try delete(table: "url_rules", id: id.description) }

    public func saveExternalOpenPolicy(_ value: ExternalOpenPolicy) async throws {
        if case .explicitlySelected(let profileID) = value.defaultProfile,
           try entity(BrowserProfile.self, table: "profiles", id: profileID.description) == nil {
            throw SQLiteStoreError.invalidPayload("Explicit default profile does not exist")
        }
        try saveSetting(value, key: Self.externalOpenPolicyKey)
    }

    public func externalOpenPolicy() async throws -> ExternalOpenPolicy {
        try externalOpenPolicySynchronously()
    }

    public func saveDashboard(_ value: DashboardDefinition) async throws {
        try connection.execute(
            """
            INSERT INTO dashboards(id, profile_id, schema_version, updated_at, payload) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(profile_id) DO UPDATE SET
                id = excluded.id,
                schema_version = excluded.schema_version,
                updated_at = excluded.updated_at,
                payload = excluded.payload
            """,
            bindings: [
                .text(value.id.description), .text(value.profileID.description), .integer(Int64(value.schemaVersion)),
                .real(value.updatedAt.timeIntervalSince1970), .blob(try SQLitePayloadCodec.encode(value))
            ]
        )
    }

    public func dashboard(profileID: ProfileID) async throws -> DashboardDefinition? {
        try entities(
            DashboardDefinition.self,
            sql: "SELECT payload FROM dashboards WHERE profile_id = ? LIMIT 1",
            bindings: [.text(profileID.description)]
        ).first
    }

    public func saveExtension(_ value: BrowserExtensionMetadata) async throws {
        try saveExtensionSynchronously(value)
    }

    public func extensions(profileID: ProfileID? = nil) async throws -> [BrowserExtensionMetadata] {
        let values: [BrowserExtensionMetadata] = try entities(
            BrowserExtensionMetadata.self,
            sql: "SELECT payload FROM extensions ORDER BY name COLLATE NOCASE, id"
        )
        guard let profileID else { return values }
        return values.filter { metadata in metadata.profileBindings.contains { $0.profileID == profileID } }
    }

    public func deleteExtension(id: ExtensionID) async throws { try delete(table: "extensions", id: id.rawValue) }

    public func putArbitraryData(_ value: ArbitraryDataRecord) async throws {
        guard !value.key.isEmpty, value.key.utf8.count <= 512, !value.key.contains("\0") else {
            throw SQLiteStoreError.invalidPayload("Arbitrary data key must contain 1...512 non-NUL UTF-8 bytes")
        }
        guard value.schemaVersion > 0 else {
            throw SQLiteStoreError.invalidPayload("Arbitrary data schema version must be greater than zero")
        }
        try connection.execute(
            """
            INSERT INTO arbitrary_data(
                id, profile_id, namespace, owner_kind, owner_id, record_key,
                schema_version, updated_at, payload
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                profile_id = excluded.profile_id,
                namespace = excluded.namespace,
                owner_kind = excluded.owner_kind,
                owner_id = excluded.owner_id,
                record_key = excluded.record_key,
                schema_version = excluded.schema_version,
                updated_at = excluded.updated_at,
                payload = excluded.payload
            """,
            bindings: [
                .text(value.id.description), .text(value.profileID.description), .text(value.namespace.rawValue),
                .text(value.owner.kind), .text(value.owner.identifier), .text(value.key),
                .integer(Int64(value.schemaVersion)), .real(value.updatedAt.timeIntervalSince1970),
                .blob(try SQLitePayloadCodec.encode(value))
            ]
        )
    }

    public func arbitraryData(
        profileID: ProfileID,
        namespace: DataNamespace,
        owner: StructuredDataOwner,
        key: String
    ) async throws -> ArbitraryDataRecord? {
        try entities(
            ArbitraryDataRecord.self,
            sql: """
                SELECT payload FROM arbitrary_data
                WHERE profile_id = ? AND namespace = ? AND owner_kind = ? AND owner_id = ? AND record_key = ?
                LIMIT 1
                """,
            bindings: [
                .text(profileID.description), .text(namespace.rawValue), .text(owner.kind),
                .text(owner.identifier), .text(key)
            ]
        ).first
    }

    public func arbitraryData(matching query: StructuredDataQuery) async throws -> [ArbitraryDataRecord] {
        var clauses = ["profile_id = ?"]
        var bindings: [SQLiteBinding] = [.text(query.profileID.description)]
        if let namespace = query.namespace {
            clauses.append("namespace = ?")
            bindings.append(.text(namespace.rawValue))
        }
        if let owner = query.owner {
            clauses.append("owner_kind = ?")
            clauses.append("owner_id = ?")
            bindings.append(.text(owner.kind))
            bindings.append(.text(owner.identifier))
        }
        if let version = query.minimumSchemaVersion {
            clauses.append("schema_version >= ?")
            bindings.append(.integer(Int64(version)))
        }
        bindings.append(.integer(Int64(bounded(query.limit))))
        return try entities(
            ArbitraryDataRecord.self,
            sql: "SELECT payload FROM arbitrary_data WHERE \(clauses.joined(separator: " AND ")) ORDER BY updated_at DESC, id LIMIT ?",
            bindings: bindings
        )
    }

    public func deleteArbitraryData(id: ArbitraryDataRecordID) async throws {
        try delete(table: "arbitrary_data", id: id.description)
    }

    public func appendAuditEvent(_ value: AuditEvent) async throws {
        try connection.execute(
            """
            INSERT INTO audit_log(
                id, timestamp, actor_key, action, resource_kind, resource_id, profile_id, outcome, payload
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            bindings: [
                .text(value.id.description), .real(value.timestamp.timeIntervalSince1970),
                .text(value.actor.stableKey), .text(value.action), .text(value.resource.kind),
                .text(value.resource.identifier), binding(value.profileID?.description),
                .text(value.outcome.rawValue), .blob(try SQLitePayloadCodec.encode(value))
            ]
        )
    }

    public func auditEvents(matching query: AuditQuery = AuditQuery()) async throws -> [AuditEvent] {
        var clauses: [String] = []
        var bindings: [SQLiteBinding] = []
        if let profileID = query.profileID {
            clauses.append("profile_id = ?")
            bindings.append(.text(profileID.description))
        }
        if let actor = query.actor {
            clauses.append("actor_key = ?")
            bindings.append(.text(actor.stableKey))
        }
        if let action = query.action {
            clauses.append("action = ?")
            bindings.append(.text(action))
        }
        if let kind = query.resourceKind {
            clauses.append("resource_kind = ?")
            bindings.append(.text(kind))
        }
        if let since = query.since {
            clauses.append("timestamp >= ?")
            bindings.append(.real(since.timeIntervalSince1970))
        }
        if let until = query.until {
            clauses.append("timestamp <= ?")
            bindings.append(.real(until.timeIntervalSince1970))
        }
        let whereClause = clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")
        bindings.append(.integer(Int64(bounded(query.limit))))
        return try entities(
            AuditEvent.self,
            sql: "SELECT payload FROM audit_log\(whereClause) ORDER BY timestamp DESC, sequence DESC LIMIT ?",
            bindings: bindings
        )
    }

    private func saveProfileSynchronously(_ value: BrowserProfile) throws {
        try connection.execute(
            """
            INSERT INTO profiles(id, name, updated_at, payload) VALUES (?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name,
                updated_at = excluded.updated_at,
                payload = excluded.payload
            """,
            bindings: [
                .text(value.id.description), .text(value.name), .real(value.updatedAt.timeIntervalSince1970),
                .blob(try SQLitePayloadCodec.encode(value))
            ]
        )
    }

    private func saveBookmarkSynchronously(_ value: Bookmark) throws {
        try connection.execute(
            """
            INSERT INTO bookmarks(id, profile_id, parent_id, sort_order, title, url, updated_at, payload)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                profile_id = excluded.profile_id,
                parent_id = excluded.parent_id,
                sort_order = excluded.sort_order,
                title = excluded.title,
                url = excluded.url,
                updated_at = excluded.updated_at,
                payload = excluded.payload
            """,
            bindings: [
                .text(value.id.description), .text(value.profileID.description), binding(value.parentID?.description),
                .integer(Int64(value.sortOrder)), .text(value.title), binding(value.url?.absoluteString),
                .real(value.updatedAt.timeIntervalSince1970), .blob(try SQLitePayloadCodec.encode(value))
            ]
        )
    }

    private func saveExtensionSynchronously(_ value: BrowserExtensionMetadata) throws {
        try connection.execute(
            """
            INSERT INTO extensions(id, name, format, updated_at, payload) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name,
                format = excluded.format,
                updated_at = excluded.updated_at,
                payload = excluded.payload
            """,
            bindings: [
                .text(value.id.rawValue), .text(value.name), .text(value.format.rawValue),
                .real(value.updatedAt.timeIntervalSince1970), .blob(try SQLitePayloadCodec.encode(value))
            ]
        )
    }

    private func externalOpenPolicySynchronously() throws -> ExternalOpenPolicy {
        let payloads: [Data] = try connection.query(
            "SELECT payload FROM settings WHERE key = ? LIMIT 1",
            bindings: [.text(Self.externalOpenPolicyKey)]
        ) { try SQLitePayloadCodec.blob(from: $0, column: 0) }
        guard let payload = payloads.first else { return ExternalOpenPolicy() }
        return try SQLitePayloadCodec.decode(ExternalOpenPolicy.self, from: payload)
    }

    private func saveSetting<T: Encodable>(_ value: T, key: String) throws {
        try connection.execute(
            """
            INSERT INTO settings(key, payload) VALUES (?, ?)
            ON CONFLICT(key) DO UPDATE SET payload = excluded.payload
            """,
            bindings: [.text(key), .blob(try SQLitePayloadCodec.encode(value))]
        )
    }

    private func entity<T: Decodable>(_ type: T.Type, table: String, id: String) throws -> T? {
        try entities(
            type,
            sql: "SELECT payload FROM \(table) WHERE id = ? LIMIT 1",
            bindings: [.text(id)]
        ).first
    }

    private func entities<T: Decodable>(
        _ type: T.Type,
        sql: String,
        bindings: [SQLiteBinding] = []
    ) throws -> [T] {
        try connection.query(sql, bindings: bindings) { statement in
            let payload = try SQLitePayloadCodec.blob(from: statement, column: 0)
            return try SQLitePayloadCodec.decode(type, from: payload)
        }
    }

    private func delete(table: String, id: String) throws {
        try connection.execute("DELETE FROM \(table) WHERE id = ?", bindings: [.text(id)])
    }

    private func scalarInteger(_ sql: String) throws -> Int {
        let values: [Int] = try connection.query(sql) { Int(sqlite3_column_int64($0, 0)) }
        guard let value = values.first else { throw SQLiteStoreError.unexpectedRow }
        return value
    }

    private func scalarText(_ sql: String) throws -> String {
        let values: [String] = try connection.query(sql) {
            guard let text = sqlite3_column_text($0, 0) else { throw SQLiteStoreError.unexpectedRow }
            return String(cString: text)
        }
        guard let value = values.first else { throw SQLiteStoreError.unexpectedRow }
        return value
    }

    private func bounded(_ value: Int) -> Int { min(max(value, 0), 10_000) }

    private func binding(_ value: String?) -> SQLiteBinding {
        value.map(SQLiteBinding.text) ?? .null
    }

    private nonisolated static func quotedIdentifier(_ value: String) -> String {
        "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
    }
}

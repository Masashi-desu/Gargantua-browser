import Foundation
import GargantuaCore

public struct StructuredDataQuery: Hashable, Codable, Sendable {
    public var profileID: ProfileID
    public var namespace: DataNamespace?
    public var owner: StructuredDataOwner?
    public var minimumSchemaVersion: UInt?
    public var limit: Int

    public init(
        profileID: ProfileID,
        namespace: DataNamespace? = nil,
        owner: StructuredDataOwner? = nil,
        minimumSchemaVersion: UInt? = nil,
        limit: Int = 1_000
    ) {
        self.profileID = profileID
        self.namespace = namespace
        self.owner = owner
        self.minimumSchemaVersion = minimumSchemaVersion
        self.limit = limit
    }
}

public struct AuditQuery: Hashable, Codable, Sendable {
    public var profileID: ProfileID?
    public var actor: ActorIdentity?
    public var action: String?
    public var resourceKind: String?
    public var since: Date?
    public var until: Date?
    public var limit: Int

    public init(
        profileID: ProfileID? = nil,
        actor: ActorIdentity? = nil,
        action: String? = nil,
        resourceKind: String? = nil,
        since: Date? = nil,
        until: Date? = nil,
        limit: Int = 1_000
    ) {
        self.profileID = profileID
        self.actor = actor
        self.action = action
        self.resourceKind = resourceKind
        self.since = since
        self.until = until
        self.limit = limit
    }
}

public struct SQLiteDatabaseConfiguration: Hashable, Codable, Sendable {
    public var schemaVersion: Int
    public var journalMode: String
    public var synchronousLevel: Int
    public var foreignKeysEnabled: Bool

    public init(schemaVersion: Int, journalMode: String, synchronousLevel: Int, foreignKeysEnabled: Bool) {
        self.schemaVersion = schemaVersion
        self.journalMode = journalMode
        self.synchronousLevel = synchronousLevel
        self.foreignKeysEnabled = foreignKeysEnabled
    }
}

/// A logical structured-data schema stored for one profile.
public struct StructuredDataSchemaSummary: Hashable, Sendable, Identifiable {
    public var namespace: String
    public var ownerKind: String
    public var schemaVersion: UInt
    public var recordCount: Int

    public var id: String { "\(namespace)\u{0}\(ownerKind)\u{0}\(schemaVersion)" }

    public init(namespace: String, ownerKind: String, schemaVersion: UInt, recordCount: Int) {
        self.namespace = namespace
        self.ownerKind = ownerKind
        self.schemaVersion = schemaVersion
        self.recordCount = recordCount
    }
}

/// One column in a profile-visible SQLite table definition.
public struct SQLiteTableColumnSummary: Hashable, Sendable, Identifiable {
    public var position: Int
    public var name: String
    public var declaredType: String
    public var isRequired: Bool
    public var defaultValue: String?
    public var primaryKeyPosition: Int

    public var id: Int { position }

    public init(
        position: Int,
        name: String,
        declaredType: String,
        isRequired: Bool,
        defaultValue: String?,
        primaryKeyPosition: Int
    ) {
        self.position = position
        self.name = name
        self.declaredType = declaredType
        self.isRequired = isRequired
        self.defaultValue = defaultValue
        self.primaryKeyPosition = primaryKeyPosition
    }
}

/// A declared foreign key between two tables visible to the profile inspector.
public struct SQLiteForeignKeySummary: Hashable, Sendable {
    public struct ColumnPair: Hashable, Sendable {
        public let source: String
        public let target: String

        public init(source: String, target: String) {
            self.source = source
            self.target = target
        }
    }

    public let sourceTableID: SQLiteTableSummary.ID
    public let targetTableID: SQLiteTableSummary.ID
    /// In constraint order, including each part of a composite key.
    public let columns: [ColumnPair]

    public init(sourceTableID: SQLiteTableSummary.ID, targetTableID: SQLiteTableSummary.ID, columns: [ColumnPair]) {
        self.sourceTableID = sourceTableID
        self.targetTableID = targetTableID
        self.columns = columns
    }
}

/// Read-only metadata for a SQLite table whose rows belong to the selected profile.
public struct SQLiteTableSummary: Hashable, Sendable, Identifiable {
    public var schemaName: String
    public var name: String
    public var profileRowCount: Int
    public var columns: [SQLiteTableColumnSummary]
    public var creationSQL: String

    public var id: String { "\(schemaName).\(name)" }

    public init(
        schemaName: String,
        name: String,
        profileRowCount: Int,
        columns: [SQLiteTableColumnSummary],
        creationSQL: String
    ) {
        self.schemaName = schemaName
        self.name = name
        self.profileRowCount = profileRowCount
        self.columns = columns
        self.creationSQL = creationSQL
    }
}

/// Profile-isolated metadata used by the read-only database inspector in Settings.
public struct ProfileDatabaseOverview: Hashable, Sendable {
    public var structuredDataSchemas: [StructuredDataSchemaSummary]
    public var tables: [SQLiteTableSummary]
    public var foreignKeys: [SQLiteForeignKeySummary]

    public init(
        structuredDataSchemas: [StructuredDataSchemaSummary],
        tables: [SQLiteTableSummary],
        foreignKeys: [SQLiteForeignKeySummary] = []
    ) {
        self.structuredDataSchemas = structuredDataSchemas
        self.tables = tables
        self.foreignKeys = foreignKeys
    }
}

/// Persistence interface consumed by Browser Core services, independent of SQLite implementation details.
public protocol BrowserRepository: Sendable {
    func databaseConfiguration() async throws -> SQLiteDatabaseConfiguration
    func databaseOverview(profileID: ProfileID) async throws -> ProfileDatabaseOverview

    func saveProfile(_ value: BrowserProfile) async throws
    func profile(id: ProfileID) async throws -> BrowserProfile?
    func profiles() async throws -> [BrowserProfile]
    func deleteProfile(id: ProfileID) async throws

    func saveWindow(_ value: BrowserWindow) async throws
    func window(id: WindowID) async throws -> BrowserWindow?
    func windows(profileID: ProfileID) async throws -> [BrowserWindow]
    func deleteWindow(id: WindowID) async throws

    func saveTab(_ value: BrowserTab) async throws
    /// Atomically persists the tab row and the window payload that references it.
    func saveTab(_ tab: BrowserTab, with window: BrowserWindow) async throws
    func tab(id: TabID) async throws -> BrowserTab?
    func tabs(windowID: WindowID) async throws -> [BrowserTab]
    func deleteTab(id: TabID) async throws
    /// Atomically removes a tab and persists the owning window's updated tab list.
    func deleteTab(id: TabID, saving window: BrowserWindow) async throws

    /// Atomically persists the visible tab state and its optional idempotent history entry.
    func saveNavigation(_ tab: BrowserTab, historyEntry: HistoryEntry?) async throws
    /// Compensates a Core-side apply failure after a durable navigation write.
    func restoreNavigation(
        _ tab: BrowserTab,
        previousHistoryEntry: HistoryEntry?,
        removingHistoryEntry id: HistoryEntryID?
    ) async throws

    func saveHistoryEntry(_ value: HistoryEntry) async throws
    func history(profileID: ProfileID, limit: Int) async throws -> [HistoryEntry]
    func deleteHistory(profileID: ProfileID) async throws

    func saveBookmark(_ value: Bookmark) async throws
    /// Atomically persists a bookmark subtree or sibling reorder.
    func saveBookmarks(_ values: [Bookmark]) async throws
    func bookmark(id: BookmarkID) async throws -> Bookmark?
    func bookmarks(profileID: ProfileID) async throws -> [Bookmark]
    func deleteBookmark(id: BookmarkID) async throws

    func saveLauncherItem(_ value: LauncherItem) async throws
    func launcherItem(id: LauncherItemID) async throws -> LauncherItem?
    func launcherItems(profileID: ProfileID) async throws -> [LauncherItem]
    func deleteLauncherItem(id: LauncherItemID) async throws

    func saveDownload(_ value: BrowserDownload) async throws
    func download(id: DownloadID) async throws -> BrowserDownload?
    func downloads(profileID: ProfileID, limit: Int) async throws -> [BrowserDownload]

    func savePermissionGrant(_ value: PermissionGrant) async throws
    /// Atomically persists all grants, or none if any row fails validation or storage.
    func savePermissionGrants(_ values: [PermissionGrant]) async throws
    func permissionGrants() async throws -> [PermissionGrant]
    func permissionGrants(subject: ActorIdentity, profileID: ProfileID?) async throws -> [PermissionGrant]
    func deletePermissionGrant(id: PermissionGrantID) async throws

    func saveURLRule(_ value: URLRoutingRule) async throws
    func urlRules() async throws -> [URLRoutingRule]
    func deleteURLRule(id: URLRuleID) async throws
    func saveExternalOpenPolicy(_ value: ExternalOpenPolicy) async throws
    func externalOpenPolicy() async throws -> ExternalOpenPolicy

    func saveDashboard(_ value: DashboardDefinition) async throws
    func dashboard(profileID: ProfileID) async throws -> DashboardDefinition?

    func saveExtension(_ value: BrowserExtensionMetadata) async throws
    func extensions(profileID: ProfileID?) async throws -> [BrowserExtensionMetadata]
    func deleteExtension(id: ExtensionID) async throws

    func putArbitraryData(_ value: ArbitraryDataRecord) async throws
    func arbitraryData(
        profileID: ProfileID,
        namespace: DataNamespace,
        owner: StructuredDataOwner,
        key: String
    ) async throws -> ArbitraryDataRecord?
    func arbitraryData(matching query: StructuredDataQuery) async throws -> [ArbitraryDataRecord]
    func deleteArbitraryData(id: ArbitraryDataRecordID) async throws

    func appendAuditEvent(_ value: AuditEvent) async throws
    func auditEvents(matching query: AuditQuery) async throws -> [AuditEvent]
}

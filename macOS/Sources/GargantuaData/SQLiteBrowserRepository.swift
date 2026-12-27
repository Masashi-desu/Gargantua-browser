import Foundation
import GargantuaCore
import GargantuaBridge

/// Typed access to the single Rust-owned store. Clients cannot issue SQL.
public struct SQLiteBrowserRepository: BrowserRepository {
    public let connection: RustCoreConnection

    public init(databaseURL: URL) throws {
        connection = try RustCoreConnection(databaseURL: databaseURL)
    }

    public init(inMemory: Void) throws {
        connection = try RustCoreConnection()
    }

    public func databaseConfiguration() async throws -> SQLiteDatabaseConfiguration {
        try await connection.request("database.configuration")
    }

    public func databaseOverview(profileID: ProfileID) async throws -> ProfileDatabaseOverview {
        try await connection.request("database.overview", ["profileId": .init(profileID)])
    }

    public func saveProfile(_ value: BrowserProfile) async throws {
        try await connection.perform("profile.save", ["value": .init(value)])
    }

    public func profile(id: ProfileID) async throws -> BrowserProfile? {
        try await connection.request("profile.get", ["id": .init(id)])
    }

    public func profiles() async throws -> [BrowserProfile] {
        try await connection.request("profile.list")
    }

    public func deleteProfile(id: ProfileID) async throws {
        try await connection.perform("profile.delete", ["id": .init(id)])
    }

    public func saveWindow(_ value: BrowserWindow) async throws {
        try await connection.perform("window.save", ["value": .init(value)])
    }

    public func window(id: WindowID) async throws -> BrowserWindow? {
        try await connection.request("window.get", ["id": .init(id)])
    }

    public func windows(profileID: ProfileID) async throws -> [BrowserWindow] {
        try await connection.request("window.list", ["profileId": .init(profileID)])
    }

    public func deleteWindow(id: WindowID) async throws {
        try await connection.perform("window.delete", ["id": .init(id)])
    }

    public func saveTab(_ value: BrowserTab) async throws {
        try await connection.perform("tab.save", ["value": .init(value)])
    }

    public func saveTab(_ tab: BrowserTab, with window: BrowserWindow) async throws {
        try await connection.perform("tab.save", ["value": .init(tab), "window": .init(window)])
    }

    public func tab(id: TabID) async throws -> BrowserTab? {
        try await connection.request("tab.get", ["id": .init(id)])
    }

    public func tabs(windowID: WindowID) async throws -> [BrowserTab] {
        try await connection.request("tab.list", ["windowId": .init(windowID)])
    }

    public func deleteTab(id: TabID) async throws {
        try await connection.perform("tab.delete", ["id": .init(id)])
    }

    public func deleteTab(id: TabID, saving window: BrowserWindow) async throws {
        try await connection.perform("tab.delete", ["id": .init(id), "window": .init(window)])
    }

    public func saveNavigation(_ tab: BrowserTab, historyEntry: HistoryEntry?) async throws {
        try await connection.perform("navigation.save", ["value": .init(tab), "historyEntry": .init(historyEntry)])
    }

    public func saveHistoryEntry(_ value: HistoryEntry) async throws {
        try await connection.perform("history.save", ["value": .init(value)])
    }

    public func history(profileID: ProfileID, limit: Int = 1_000) async throws -> [HistoryEntry] {
        try await connection.request("history.list", ["profileId": .init(profileID), "limit": .init(limit)])
    }

    public func deleteHistory(profileID: ProfileID) async throws {
        try await connection.perform("history.clear", ["profileId": .init(profileID)])
    }

    public func saveBookmark(_ value: Bookmark) async throws {
        try await connection.perform("bookmark.save", ["value": .init(value)])
    }

    public func saveBookmarks(_ values: [Bookmark]) async throws {
        try await connection.perform("bookmark.saveAll", ["values": .init(values)])
    }

    public func bookmark(id: BookmarkID) async throws -> Bookmark? {
        try await connection.request("bookmark.get", ["id": .init(id)])
    }

    public func bookmarks(profileID: ProfileID) async throws -> [Bookmark] {
        try await connection.request("bookmark.list", ["profileId": .init(profileID)])
    }

    public func deleteBookmark(id: BookmarkID) async throws {
        try await connection.perform("bookmark.delete", ["id": .init(id)])
    }

    public func saveLauncherItem(_ value: LauncherItem) async throws {
        try await connection.perform("launcher.save", ["value": .init(value)])
    }

    public func launcherItem(id: LauncherItemID) async throws -> LauncherItem? {
        try await connection.request("launcher.get", ["id": .init(id)])
    }

    public func launcherItems(profileID: ProfileID) async throws -> [LauncherItem] {
        try await connection.request("launcher.list", ["profileId": .init(profileID)])
    }

    public func deleteLauncherItem(id: LauncherItemID) async throws {
        try await connection.perform("launcher.delete", ["id": .init(id)])
    }

    public func saveDownload(_ value: BrowserDownload) async throws {
        try await connection.perform("download.save", ["value": .init(value)])
    }

    public func download(id: DownloadID) async throws -> BrowserDownload? {
        try await connection.request("download.get", ["id": .init(id)])
    }

    public func downloads(profileID: ProfileID, limit: Int = 1_000) async throws -> [BrowserDownload] {
        try await connection.request("download.list", ["profileId": .init(profileID), "limit": .init(limit)])
    }

    public func savePermissionGrant(_ value: PermissionGrant) async throws {
        try await connection.perform("permission.save", ["value": .init(value)])
    }

    public func savePermissionGrants(_ values: [PermissionGrant]) async throws {
        try await connection.perform("permission.saveAll", ["values": .init(values)])
    }

    public func permissionGrants() async throws -> [PermissionGrant] {
        try await connection.request("permission.list")
    }

    public func permissionGrants(subject: ActorIdentity, profileID: ProfileID?) async throws -> [PermissionGrant] {
        try await connection.request("permission.list", ["subject": .init(subject), "profileId": .init(profileID)])
    }

    public func deletePermissionGrant(id: PermissionGrantID) async throws {
        try await connection.perform("permission.delete", ["id": .init(id)])
    }

    public func saveURLRule(_ value: URLRoutingRule) async throws {
        try await connection.perform("rule.save", ["value": .init(value)])
    }

    public func urlRules() async throws -> [URLRoutingRule] {
        try await connection.request("rule.list")
    }

    public func deleteURLRule(id: URLRuleID) async throws {
        try await connection.perform("rule.delete", ["id": .init(id)])
    }

    public func saveExternalOpenPolicy(_ value: ExternalOpenPolicy) async throws {
        try await connection.perform("policy.save", ["value": .init(value)])
    }

    public func externalOpenPolicy() async throws -> ExternalOpenPolicy {
        try await connection.request("policy.get")
    }

    public func saveDashboard(_ value: DashboardDefinition) async throws {
        try await connection.perform("dashboard.save", ["value": .init(value)])
    }

    public func dashboard(profileID: ProfileID) async throws -> DashboardDefinition? {
        try await connection.request("dashboard.get", ["profileId": .init(profileID)])
    }

    public func saveExtension(_ value: BrowserExtensionMetadata) async throws {
        try await connection.perform("extension.save", ["value": .init(value)])
    }

    public func extensions(profileID: ProfileID? = nil) async throws -> [BrowserExtensionMetadata] {
        try await connection.request("extension.list", ["profileId": .init(profileID)])
    }

    public func deleteExtension(id: ExtensionID) async throws {
        try await connection.perform("extension.delete", ["id": .init(id)])
    }

    public func putArbitraryData(_ value: ArbitraryDataRecord) async throws {
        try await connection.perform("record.put", ["value": .init(value)])
    }

    public func arbitraryData(
        profileID: ProfileID,
        namespace: DataNamespace,
        owner: StructuredDataOwner,
        key: String
    ) async throws -> ArbitraryDataRecord? {
        try await connection.request("record.get", [
            "profileId": .init(profileID),
            "namespace": .init(namespace),
            "owner": .init(owner),
            "key": .init(key)
        ])
    }

    public func arbitraryData(matching query: StructuredDataQuery) async throws -> [ArbitraryDataRecord] {
        try await connection.request("record.list", ["query": .init(query)])
    }

    public func deleteArbitraryData(id: ArbitraryDataRecordID) async throws {
        try await connection.perform("record.delete", ["id": .init(id)])
    }

    public func appendAuditEvent(_ value: AuditEvent) async throws {
        try await connection.perform("audit.append", ["value": .init(value)])
    }

    public func auditEvents(matching query: AuditQuery = AuditQuery()) async throws -> [AuditEvent] {
        try await connection.request("audit.list", ["query": .init(query)])
    }
}

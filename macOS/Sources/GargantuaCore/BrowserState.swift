import Foundation
import GargantuaBridge

public enum BrowserCoreError: Error, Equatable, Sendable, LocalizedError {
    case duplicateEntity(kind: String, id: String)
    case missingProfile(ProfileID)
    case missingWindow(WindowID)
    case missingTab(TabID)
    case missingEntity(kind: String, id: String)
    case invalidReference(description: String)
    case tabHasNoURL(TabID)
    case engineAlreadyActive(RenderingEngineID)
    case revisionConflict(current: UInt64)
    case staleEngineSwitch(EngineSwitchID)
    case unsafeNavigationReplay(TabID, NavigationReplaySafety)

    public var errorDescription: String? {
        switch self {
        case .duplicateEntity(let kind, let id): "Duplicate \(kind): \(id)"
        case .missingProfile(let id): "Profile does not exist: \(id)"
        case .missingWindow(let id): "Window does not exist: \(id)"
        case .missingTab(let id): "Tab does not exist: \(id)"
        case .missingEntity(let kind, let id): "\(kind) does not exist: \(id)"
        case .invalidReference(let description): "Invalid reference: \(description)"
        case .tabHasNoURL(let id): "Tab has no URL: \(id)"
        case .engineAlreadyActive(let id): "Engine is already active: \(id)"
        case .revisionConflict:
            "操作中に内容が更新されました。現在の状態を確認してから、もう一度お試しください。"
        case .staleEngineSwitch:
            "元のタブが更新されたため、ブラウザの切替を中止しました。"
        case .unsafeNavigationReplay:
            "データを再送するおそれがあるため、このページではブラウザを切り替えられません。"
        }
    }
}

/// Immutable hand-off from Browser Core to an engine host process.
public struct EngineSwitchPlan: Hashable, Codable, Sendable, Identifiable {
    public var id: EngineSwitchID
    public var tabID: TabID
    public var profileID: ProfileID
    public var sourceEngineID: RenderingEngineID
    public var targetEngineID: RenderingEngineID
    public var url: URL
    /// Resources are cache keys served by the shared local Network Service.
    public var sharedResources: [SharedResourceReference]
    public var replaySafety: NavigationReplaySafety
    public var expectedRevision: UInt64
    public var tabRevision: Date
    public var createdAt: Date

    public init(
        id: EngineSwitchID = EngineSwitchID(),
        tabID: TabID,
        profileID: ProfileID,
        sourceEngineID: RenderingEngineID,
        targetEngineID: RenderingEngineID,
        url: URL,
        sharedResources: [SharedResourceReference],
        replaySafety: NavigationReplaySafety = .safeGET,
        tabRevision: Date,
        expectedRevision: UInt64 = 0,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.tabID = tabID
        self.profileID = profileID
        self.sourceEngineID = sourceEngineID
        self.targetEngineID = targetEngineID
        self.url = url
        self.sharedResources = sharedResources
        self.replaySafety = replaySafety
        self.expectedRevision = expectedRevision
        self.tabRevision = tabRevision
        self.createdAt = createdAt
    }
}

/// Optional executable-asset identity that must still be current when a dashboard engine switch
/// commits. Keeping this check inside Browser Core closes the revision race between an App-side
/// snapshot and the atomic tab-engine mutation.
public struct DashboardRevisionExpectation: Hashable, Codable, Sendable {
    public var profileID: ProfileID
    public var dashboardID: DashboardID
    public var assetRevision: String

    public init(profileID: ProfileID, dashboardID: DashboardID, assetRevision: String) {
        self.profileID = profileID
        self.dashboardID = dashboardID
        self.assetRevision = assetRevision
    }
}

public struct BrowserStateSnapshot: Hashable, Codable, Sendable {
    public var engines: [EngineDescriptor]
    public var profiles: [BrowserProfile]
    public var windows: [BrowserWindow]
    public var tabs: [BrowserTab]
    public var history: [HistoryEntry]
    public var bookmarks: [Bookmark]
    public var launcherItems: [LauncherItem]
    public var downloads: [BrowserDownload]
    public var permissions: [PermissionGrant]
    public var urlRules: [URLRoutingRule]
    public var dashboards: [DashboardDefinition]
    public var extensions: [BrowserExtensionMetadata]
    public var externalOpenPolicy: ExternalOpenPolicy

    public init(
        engines: [EngineDescriptor] = [],
        profiles: [BrowserProfile] = [],
        windows: [BrowserWindow] = [],
        tabs: [BrowserTab] = [],
        history: [HistoryEntry] = [],
        bookmarks: [Bookmark] = [],
        launcherItems: [LauncherItem] = [],
        downloads: [BrowserDownload] = [],
        permissions: [PermissionGrant] = [],
        urlRules: [URLRoutingRule] = [],
        dashboards: [DashboardDefinition] = [],
        extensions: [BrowserExtensionMetadata] = [],
        externalOpenPolicy: ExternalOpenPolicy = ExternalOpenPolicy()
    ) {
        self.engines = engines
        self.profiles = profiles
        self.windows = windows
        self.tabs = tabs
        self.history = history
        self.bookmarks = bookmarks
        self.launcherItems = launcherItems
        self.downloads = downloads
        self.permissions = permissions
        self.urlRules = urlRules
        self.dashboards = dashboards
        self.extensions = extensions
        self.externalOpenPolicy = externalOpenPolicy
    }
}

/// Only a native address field can request this result. Local paths must never
/// be handed to a renderer, stored as visits or treated as external URLs.
public enum NativeAddress: Decodable, Sendable, Equatable {
    case url(URL)
    case localPath(String)

    private enum CodingKeys: CodingKey { case url, localPath }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if values.contains(.localPath) {
            self = .localPath(try values.decode(String.self, forKey: .localPath))
        } else {
            self = .url(try values.decode(URL.self, forKey: .url))
        }
    }
}

/// Typed shell adapter. Rust owns all mutable browser state and the database transaction.
/// The last successful snapshot is a read-only fallback for a temporarily disconnected UI.
public actor EngineIndependentBrowserState {
    private let source: Result<RustCoreConnection, any Error>
    private var lastSnapshot = BrowserStateSnapshot()
    public private(set) var connectionError: String?

    public init(connection: RustCoreConnection) {
        source = .success(connection)
    }

    public init(externalOpenPolicy: ExternalOpenPolicy = ExternalOpenPolicy()) {
        source = Result {
            let connection = try RustCoreConnection()
            if externalOpenPolicy != ExternalOpenPolicy() {
                try connection.initialize("policy.save", ["value": .init(externalOpenPolicy)])
            }
            return connection
        }
    }

    public init(snapshot: BrowserStateSnapshot) throws {
        let connection = try RustCoreConnection()
        do { try connection.initialize("state.seed", ["value": .init(snapshot)]) }
        catch let fault as CoreFault { throw Self.translate(fault) }
        source = .success(connection)
    }

    private static func translate(_ fault: CoreFault) -> any Error {
        if fault.kind == "Conflict", let current = fault.currentRevision {
            return BrowserCoreError.revisionConflict(current: current)
        }
        if fault.kind == "InvalidReference" {
            return BrowserCoreError.invalidReference(description: fault.message)
        }
        guard let entity = fault.entity else { return fault }
        if fault.kind == "EngineAlreadyActive" { return BrowserCoreError.engineAlreadyActive(.init(rawValue: entity)) }
        if fault.kind == "DuplicateEntity" { return BrowserCoreError.duplicateEntity(kind: fault.message, id: entity) }
        if fault.kind == "MissingEntity" { return BrowserCoreError.missingEntity(kind: fault.message, id: entity) }
        guard let uuid = UUID(uuidString: entity) else { return fault }
        switch fault.kind {
        case "UnknownProfile": return BrowserCoreError.missingProfile(.init(rawValue: uuid))
        case "UnknownWindow": return BrowserCoreError.missingWindow(.init(rawValue: uuid))
        case "UnknownTab": return BrowserCoreError.missingTab(.init(rawValue: uuid))
        case "TabHasNoURL": return BrowserCoreError.tabHasNoURL(.init(rawValue: uuid))
        case "StaleEngineSwitch": return BrowserCoreError.staleEngineSwitch(.init(rawValue: uuid))
        case "UnsafeNavigationReplay":
            return BrowserCoreError.unsafeNavigationReplay(
                .init(rawValue: uuid), NavigationReplaySafety(rawValue: fault.message) ?? .prohibited
            )
        default: return fault
        }
    }

    private func request<T: Decodable & Sendable>(
        _ method: String, _ params: CoreParameters = [:], operation: UUID? = nil
    ) async throws -> T {
        do {
            let value: T = try await source.get().request(method, params, operation: operation)
            connectionError = nil
            return value
        } catch let fault as CoreFault {
            throw Self.translate(fault)
        } catch {
            connectionError = error.localizedDescription
            throw error
        }
    }

    private struct Acknowledgement: Decodable, Sendable {}
    private func perform(_ method: String, _ params: CoreParameters, operation: UUID? = nil) async throws {
        let _: Acknowledgement = try await request(method, params, operation: operation)
    }

    public func checkedSnapshot() async throws -> BrowserStateSnapshot {
        let snapshot: BrowserStateSnapshot = try await request("state.snapshot", ["limit": .init(10_000)])
        lastSnapshot = snapshot
        return snapshot
    }

    public func snapshot() async -> BrowserStateSnapshot {
        do { return try await checkedSnapshot() } catch { return lastSnapshot }
    }

    public func openTab(
        profileID: ProfileID, url: URL?, engineID: RenderingEngineID?
    ) async throws -> BrowserTab {
        try await request("tab.open", [
            "profileId": .init(profileID), "url": .init(url), "engineId": .init(engineID)
        ], operation: UUID())
    }

    public func recordNavigation(
        tabID: TabID, url: URL, title: String, loadingState: TabLoadingState,
        sharedResources: [SharedResourceReference]?, transition: HistoryTransition?,
        navigationID: UUID?, replaySafety: NavigationReplaySafety?
    ) async throws {
        try await perform("navigation.apply", [
            "tabId": .init(tabID), "url": .init(url), "title": .init(title), "loadingState": .init(loadingState),
            "sharedResources": .init(sharedResources), "transition": .init(transition),
            "navigationId": .init(navigationID), "replaySafety": .init(replaySafety)
        ])
    }

    public func bindSession(for tab: BrowserTab) async throws -> BrowserSessionBridge {
        try await BrowserSessionBridge.attach(tab: tab, connection: source.get())
    }

    public func commitLiveSwitch(
        _ plan: EngineSwitchPlan, expectedDashboard: DashboardRevisionExpectation?,
        document: UUID, url: URL, title: String, replaySafety: NavigationReplaySafety
    ) async throws -> BrowserSessionBridge {
        let surface: BrowserSessionBinding = try await request("switch.commitLive", [
            "plan": .init(plan), "expectedDashboard": .init(expectedDashboard),
            "navigationId": .init(document.uuidString.lowercased()),
            "url": .init(url), "title": .init(title), "replaySafety": .init(replaySafety)
        ])
        return .init(connection: try source.get(), binding: surface)
    }

    public func registerEngines(_ engines: [EngineDescriptor]) async throws {
        try await perform("engine.registerAll", ["values": .init(engines)])
    }

    public func engineDescriptor(for id: RenderingEngineID) async -> EngineDescriptor? {
        try? await request("engine.get", ["id": .init(id)])
    }

    public func addProfile(_ profile: BrowserProfile) async throws {
        try await perform("profile.add", ["value": .init(profile)])
    }

    /// Pass the version shown to the user so the core can preserve unrelated
    /// edits that arrived after the settings view was rendered.
    public func updateProfile(_ profile: BrowserProfile, original: BrowserProfile? = nil) async throws {
        try await perform("profile.update", ["value": .init(profile), "original": .init(original)])
    }

    public func profile(id: ProfileID) async -> BrowserProfile? {
        try? await request("profile.get", ["id": .init(id)])
    }

    public func allProfiles() async -> [BrowserProfile] {
        (try? await request("profile.list")) ?? []
    }

    public func removeProfile(id: ProfileID) async throws {
        try await perform("profile.delete", ["id": .init(id)])
    }

    @discardableResult
    public func createWindow(
        profileID: ProfileID,
        placement: WindowPlacement? = nil,
        at date: Date = Date()
    ) async throws -> BrowserWindow {
        try await request("window.create", [
            "profileId": .init(profileID),
            "placement": .init(placement),
            "at": .init(date)
        ])
    }

    public func upsertWindow(_ window: BrowserWindow) async throws {
        try await perform("window.update", ["value": .init(window)])
    }

    public func window(id: WindowID) async -> BrowserWindow? {
        try? await request("window.get", ["id": .init(id)])
    }

    public func removeWindow(id: WindowID) async throws {
        try await perform("window.remove", ["id": .init(id)])
    }

    @discardableResult
    public func openTab(
        in windowID: WindowID,
        url: URL? = nil,
        engineID: RenderingEngineID? = nil,
        select: Bool = true,
        at date: Date = Date()
    ) async throws -> BrowserTab {
        try await request("tab.open", [
            "windowId": .init(windowID),
            "url": .init(url),
            "engineId": .init(engineID),
            "select": .init(select),
            "at": .init(date)
        ], operation: UUID())
    }

    public func tab(id: TabID) async -> BrowserTab? {
        try? await request("tab.get", ["id": .init(id)])
    }

    public func selectTab(_ tabID: TabID, at date: Date = Date()) async throws {
        try await perform("tab.select", ["tabId": .init(tabID), "at": .init(date)])
    }

    public func reorderTab(
        _ tabID: TabID, before destination: TabID?, expectedOrder: [TabID], at date: Date = Date()
    ) async throws {
        try await perform("tab.reorder", [
            "tabId": .init(tabID), "beforeTabId": .init(destination),
            "expectedOrder": .init(expectedOrder), "at": .init(date)
        ], operation: UUID())
    }

    public func closeTab(_ tabID: TabID, at date: Date = Date()) async throws {
        try await perform("tab.close", ["tabId": .init(tabID), "at": .init(date)], operation: UUID())
    }

    public func updateNavigation(
        tabID: TabID,
        url: URL,
        title: String,
        loadingState: TabLoadingState,
        sharedResources: [SharedResourceReference],
        replaySafety: NavigationReplaySafety? = nil,
        at date: Date = Date()
    ) async throws {
        try await perform("navigation.apply", [
            "tabId": .init(tabID),
            "url": .init(url),
            "title": .init(title),
            "loadingState": .init(loadingState),
            "sharedResources": .init(sharedResources),
            "replaySafety": .init(replaySafety),
            "at": .init(date)
        ])
    }

    public func applyNavigation(
        tabID: TabID,
        url: URL,
        title: String,
        loadingState: TabLoadingState,
        sharedResources: [SharedResourceReference],
        replaySafety: NavigationReplaySafety?,
        historyEntry: HistoryEntry?,
        at date: Date = Date()
    ) async throws {
        try await perform("navigation.apply", [
            "tabId": .init(tabID),
            "url": .init(url),
            "title": .init(title),
            "loadingState": .init(loadingState),
            "sharedResources": .init(sharedResources),
            "replaySafety": .init(replaySafety),
            "historyEntry": .init(historyEntry),
            "at": .init(date)
        ])
    }

    public func prepareEngineSwitch(
        tabID: TabID,
        to targetEngineID: RenderingEngineID,
        expectedRevision: UInt64? = nil,
        sharedResources: [SharedResourceReference] = [],
        at date: Date = Date()
    ) async throws -> EngineSwitchPlan {
        var revision = expectedRevision
        if !sharedResources.isEmpty {
            let tab: BrowserTab = try await request("tab.get", ["id": .init(tabID)])
            // Cache references are best-effort metadata. A stale collection must
            // never restore the URL or title from before a user navigation.
            if tab.sharedResources != sharedResources, let url = tab.url {
                let updated: BrowserTab = try await request("navigation.apply", [
                    "tabId": .init(tabID), "expectedRevision": .init(revision ?? tab.revision),
                    "url": .init(url), "title": .init(tab.title), "loadingState": .init(tab.loadingState),
                    "sharedResources": .init(sharedResources)
                ])
                revision = updated.revision
            }
        }
        return try await request("switch.prepare", [
            "tabId": .init(tabID), "expectedRevision": .init(revision),
            "targetEngineId": .init(targetEngineID),
            "at": .init(date)
        ])
    }

    public func commitEngineSwitch(
        _ plan: EngineSwitchPlan,
        expectedDashboard: DashboardRevisionExpectation? = nil,
        at date: Date = Date()
    ) async throws {
        try await perform("switch.commit", [
            "plan": .init(plan),
            "expectedDashboard": .init(expectedDashboard),
            "at": .init(date)
        ], operation: UUID())
    }

    public func cancelEngineSwitch(id: EngineSwitchID) async {
        try? await perform("switch.cancel", ["id": .init(id)])
    }

    public func addHistoryEntry(_ entry: HistoryEntry) async throws {
        try await perform("history.save", ["value": .init(entry)])
    }

    public func historyEntry(id: HistoryEntryID) async -> HistoryEntry? {
        try? await request("history.get", ["id": .init(id)])
    }

    public func historyEntries(profileID: ProfileID, limit: Int = 1_000) async throws -> [HistoryEntry] {
        try await request("history.list", ["profileId": .init(profileID), "limit": .init(limit)])
    }

    public func clearHistory(profileID: ProfileID) async throws {
        try await perform("history.clear", ["profileId": .init(profileID)])
    }

    public func upsertBookmark(_ bookmark: Bookmark) async throws {
        try await perform("bookmark.save", ["value": .init(bookmark)])
    }

    public func upsertBookmarks(_ values: [Bookmark]) async throws {
        try await perform("bookmark.saveAll", ["values": .init(values)])
    }

    public func bookmarks(profileID: ProfileID) async throws -> [Bookmark] {
        try await request("bookmark.list", ["profileId": .init(profileID)])
    }

    public func removeBookmark(id: BookmarkID) async throws {
        try await perform("bookmark.delete", ["id": .init(id)])
    }

    public func recoverInterruptedTransfers() async throws {
        try await perform("runtime.recover", [:])
    }

    public func upsertDownload(_ download: BrowserDownload) async throws {
        try await perform("download.save", ["value": .init(download)])
    }

    public func downloads(profileID: ProfileID) async throws -> [BrowserDownload] {
        try await request("download.list", ["profileId": .init(profileID)])
    }

    public func upsertPermission(_ grant: PermissionGrant) async throws {
        try await perform("permission.save", ["value": .init(grant)])
    }

    public func upsertPermissions(_ grants: [PermissionGrant]) async throws {
        try await perform("permission.saveAll", ["values": .init(grants)])
    }

    public func permissionGrants(subject: ActorIdentity, profileID: ProfileID?) async -> [PermissionGrant] {
        (try? await request("permission.list", ["subject": .init(subject), "profileId": .init(profileID)])) ?? []
    }

    public func upsertURLRule(_ rule: URLRoutingRule, enableRouting: Bool = false) async throws {
        try await perform("rule.save", ["value": .init(rule), "enableRouting": .init(enableRouting)])
    }

    public func allURLRules() async -> [URLRoutingRule] {
        (try? await request("rule.list")) ?? []
    }

    public func removeURLRule(id: URLRuleID) async throws {
        try await perform("rule.delete", ["id": .init(id)])
    }

    public func upsertDashboard(_ dashboard: DashboardDefinition) async throws {
        try await perform("dashboard.save", ["value": .init(dashboard)])
    }

    public func dashboard(profileID: ProfileID) async -> DashboardDefinition? {
        try? await request("dashboard.get", ["profileId": .init(profileID)])
    }

    public func upsertExtension(_ metadata: BrowserExtensionMetadata) async throws {
        try await perform("extension.save", ["value": .init(metadata)])
    }

    public func allExtensions() async -> [BrowserExtensionMetadata] {
        (try? await request("extension.list")) ?? []
    }

    public func removeExtension(id: ExtensionID) async throws {
        try await perform("extension.delete", ["id": .init(id)])
    }

    public func setExternalOpenPolicy(_ policy: ExternalOpenPolicy) async throws {
        try await perform("policy.save", ["value": .init(policy)])
    }

    public func authorize(
        subject: ActorIdentity, profileID: ProfileID?, scope: PermissionScope, resource: PermissionResource
    ) async throws -> AuthorizationResult {
        try await request("policy.evaluate", [
            "subject": .init(subject), "profileId": .init(profileID), "scope": .init(scope), "resource": .init(resource)
        ])
    }

    public func parseAddress(_ text: String) async throws -> URL {
        try await request("address.parse", ["text": .init(text)])
    }

    public func resolveNativeAddress(_ text: String) async throws -> NativeAddress {
        try await request("address.resolve", ["text": .init(text)])
    }

    public func resolveEngine(
        ruledEngineID: RenderingEngineID?, currentProfileID: ProfileID, currentEngineID: RenderingEngineID,
        targetProfileID: ProfileID, targetPreferredEngineID: RenderingEngineID
    ) async throws -> RenderingEngineID {
        try await request("route.engine", [
            "rule": .init(ruledEngineID), "currentProfileId": .init(currentProfileID), "current": .init(currentEngineID),
            "targetProfileId": .init(targetProfileID), "preferred": .init(targetPreferredEngineID)
        ])
    }

    /// A pending URL belongs to the Rust queue. UI receives only its origin,
    /// stable choice ID and eligible destinations.
    public struct AddressChoice: Decodable, Sendable, Identifiable, Equatable {
        public let id: UUID
        public let origin: String
        public let availableProfileIDs: [ProfileID]
    }
    public enum AddressResult: Sendable {
        case opened(BrowserTab)
        case pending(AddressChoice)
    }
    private struct AddressReply: Decodable, Sendable {
        let tab: BrowserTab?
        let pending: AddressChoice?
    }

    public func openAddress(_ url: URL, receiver: ProfileID) async throws -> AddressResult {
        let reply: AddressReply = try await request("route.open", [
            "receiverId": .init(receiver), "url": .init(url)
        ])
        if let tab = reply.tab { return .opened(tab) }
        if let choice = reply.pending { return .pending(choice) }
        throw CoreTransportError.invalidResponse
    }

    public func pendingAddress(receiver: ProfileID) async throws -> AddressChoice? {
        struct Head: Decodable, Sendable {
            let id: UUID?
            let origin: String?
            let availableProfileIDs: [ProfileID]?
        }
        let head: Head = try await request("route.pending", ["receiverId": .init(receiver)])
        guard let id = head.id else { return nil }
        guard let origin = head.origin, let targets = head.availableProfileIDs else {
            throw CoreTransportError.invalidResponse
        }
        return .init(id: id, origin: origin, availableProfileIDs: targets)
    }

    public func chooseAddress(
        _ id: UUID, receiver: ProfileID, target: ProfileID, engine: RenderingEngineID? = nil
    ) async throws -> BrowserTab {
        let reply: AddressReply = try await request("route.choose", [
            "id": .init(id.uuidString.lowercased()), "receiverId": .init(receiver),
            "profileId": .init(target), "engineId": .init(engine)
        ])
        guard let tab = reply.tab else { throw CoreTransportError.invalidResponse }
        return tab
    }

    public func cancelAddress(_ id: UUID, receiver: ProfileID) async throws {
        try await perform("route.cancel", [
            "id": .init(id.uuidString.lowercased()), "receiverId": .init(receiver)
        ])
    }

    @discardableResult
    public func toggleBookmark(profileID: ProfileID, url: URL, title: String) async throws -> Bool {
        struct Result: Decodable, Sendable { let saved: Bool }
        let reply: Result = try await request("bookmark.toggle", [
            "profileId": .init(profileID), "url": .init(url), "title": .init(title)
        ], operation: UUID())
        return reply.saved
    }

    public func resolveExternalOpen(_ request: ExternalOpenRequest) async -> ProfileSelectionDecision {
        (try? await self.request("route.resolve", ["url": .init(request.url)])) ?? .requiresUserSelection(availableProfileIDs: [], suggestedEngineID: nil, matchedRuleID: nil)
    }

    public func resolveAddressNavigation(url: URL, currentProfileID: ProfileID) async -> AddressNavigationDecision {
        (try? await self.request("route.resolve", [
            "url": .init(url),
            "currentProfileId": .init(currentProfileID)
        ])) ?? .conflictingRules(availableProfileIDs: [], suggestedEngineID: nil)
    }
}

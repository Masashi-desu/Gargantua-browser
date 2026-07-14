import Foundation

public enum BrowserCoreError: Error, Equatable, Sendable, LocalizedError {
    case duplicateEntity(kind: String, id: String)
    case missingProfile(ProfileID)
    case missingWindow(WindowID)
    case missingTab(TabID)
    case missingEntity(kind: String, id: String)
    case invalidReference(description: String)
    case tabHasNoURL(TabID)
    case engineAlreadyActive(RenderingEngineID)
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
        case .staleEngineSwitch(let id): "Engine switch is stale or unknown: \(id)"
        case .unsafeNavigationReplay(let id, let safety):
            "Engine switch for tab \(id) is blocked because replay safety is \(safety.rawValue)."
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
        self.downloads = downloads
        self.permissions = permissions
        self.urlRules = urlRules
        self.dashboards = dashboards
        self.extensions = extensions
        self.externalOpenPolicy = externalOpenPolicy
    }
}

/// The engine-independent source of truth for active browser state.
///
/// UI and engine processes communicate with this actor through higher-level IPC services;
/// no WebKit or Chromium type is allowed into this module.
public actor EngineIndependentBrowserState {
    private var engines: [RenderingEngineID: EngineDescriptor]
    private var profiles: [ProfileID: BrowserProfile]
    private var windows: [WindowID: BrowserWindow]
    private var tabs: [TabID: BrowserTab]
    private var history: [HistoryEntryID: HistoryEntry]
    private var bookmarks: [BookmarkID: Bookmark]
    private var downloads: [DownloadID: BrowserDownload]
    private var permissions: [PermissionGrantID: PermissionGrant]
    private var urlRules: [URLRuleID: URLRoutingRule]
    private var dashboards: [DashboardID: DashboardDefinition]
    private var extensions: [ExtensionID: BrowserExtensionMetadata]
    private var externalOpenPolicy: ExternalOpenPolicy
    private var pendingEngineSwitches: [EngineSwitchID: EngineSwitchPlan] = [:]

    public init(externalOpenPolicy: ExternalOpenPolicy = ExternalOpenPolicy()) {
        self.engines = [:]
        self.profiles = [:]
        self.windows = [:]
        self.tabs = [:]
        self.history = [:]
        self.bookmarks = [:]
        self.downloads = [:]
        self.permissions = [:]
        self.urlRules = [:]
        self.dashboards = [:]
        self.extensions = [:]
        self.externalOpenPolicy = externalOpenPolicy
    }

    public init(snapshot: BrowserStateSnapshot) throws {
        try Self.validate(snapshot)
        self.engines = Dictionary(uniqueKeysWithValues: snapshot.engines.map { ($0.id, $0) })
        self.profiles = Dictionary(uniqueKeysWithValues: snapshot.profiles.map { ($0.id, $0) })
        self.windows = Dictionary(uniqueKeysWithValues: snapshot.windows.map { ($0.id, $0) })
        self.tabs = Dictionary(uniqueKeysWithValues: snapshot.tabs.map { ($0.id, $0) })
        self.history = Dictionary(uniqueKeysWithValues: snapshot.history.map { ($0.id, $0) })
        self.bookmarks = Dictionary(uniqueKeysWithValues: snapshot.bookmarks.map { ($0.id, $0) })
        self.downloads = Dictionary(uniqueKeysWithValues: snapshot.downloads.map { ($0.id, $0) })
        self.permissions = Dictionary(uniqueKeysWithValues: snapshot.permissions.map { ($0.id, $0) })
        self.urlRules = Dictionary(uniqueKeysWithValues: snapshot.urlRules.map { ($0.id, $0) })
        self.dashboards = Dictionary(uniqueKeysWithValues: snapshot.dashboards.map { ($0.id, $0) })
        self.extensions = Dictionary(uniqueKeysWithValues: snapshot.extensions.map { ($0.id, $0) })
        self.externalOpenPolicy = snapshot.externalOpenPolicy
    }

    public func snapshot() -> BrowserStateSnapshot {
        BrowserStateSnapshot(
            engines: engines.values.sorted { $0.id.rawValue < $1.id.rawValue },
            profiles: profiles.values.sorted { $0.createdAt < $1.createdAt },
            windows: windows.values.sorted { $0.createdAt < $1.createdAt },
            tabs: tabs.values.sorted { $0.createdAt < $1.createdAt },
            history: history.values.sorted { $0.visitedAt < $1.visitedAt },
            bookmarks: bookmarks.values.sorted {
                if $0.sortOrder == $1.sortOrder { return $0.createdAt < $1.createdAt }
                return $0.sortOrder < $1.sortOrder
            },
            downloads: downloads.values.sorted { $0.createdAt < $1.createdAt },
            permissions: permissions.values.sorted { $0.createdAt < $1.createdAt },
            urlRules: urlRules.values.sorted { $0.priority > $1.priority },
            dashboards: dashboards.values.sorted { $0.createdAt < $1.createdAt },
            extensions: extensions.values.sorted { $0.id.rawValue < $1.id.rawValue },
            externalOpenPolicy: externalOpenPolicy
        )
    }

    public func registerEngine(_ descriptor: EngineDescriptor) {
        engines[descriptor.id] = descriptor
    }

    public func engineDescriptor(for id: RenderingEngineID) -> EngineDescriptor? { engines[id] }

    public func addProfile(_ profile: BrowserProfile) throws {
        guard profiles[profile.id] == nil else {
            throw BrowserCoreError.duplicateEntity(kind: "profile", id: profile.id.description)
        }
        profiles[profile.id] = profile
    }

    public func updateProfile(_ profile: BrowserProfile) throws {
        guard profiles[profile.id] != nil else { throw BrowserCoreError.missingProfile(profile.id) }
        profiles[profile.id] = profile
    }

    public func profile(id: ProfileID) -> BrowserProfile? { profiles[id] }
    public func allProfiles() -> [BrowserProfile] { profiles.values.sorted { $0.createdAt < $1.createdAt } }

    public func removeProfile(id: ProfileID) throws {
        guard profiles.removeValue(forKey: id) != nil else { throw BrowserCoreError.missingProfile(id) }
        let removedWindowIDs = Set(windows.values.filter { $0.profileID == id }.map(\.id))
        windows = windows.filter { !removedWindowIDs.contains($0.key) }
        tabs = tabs.filter { $0.value.profileID != id }
        history = history.filter { $0.value.profileID != id }
        bookmarks = bookmarks.filter { $0.value.profileID != id }
        downloads = downloads.filter { $0.value.profileID != id }
        permissions = permissions.filter { $0.value.profileID != id }
        dashboards = dashboards.filter { $0.value.profileID != id }
        urlRules = urlRules.filter { $0.value.profileID != id }
        extensions = extensions.mapValues { metadata in
            var metadata = metadata
            metadata.profileBindings.removeAll { $0.profileID == id }
            return metadata
        }
        permissions = permissions.filter { _, grant in
            if case .profile(let resourceProfileID) = grant.resource, resourceProfileID == id { return false }
            return true
        }
        pendingEngineSwitches = pendingEngineSwitches.filter { $0.value.profileID != id }
        if case .explicitlySelected(id) = externalOpenPolicy.defaultProfile {
            externalOpenPolicy.defaultProfile = .alwaysAsk
        }
    }

    @discardableResult
    public func createWindow(
        profileID: ProfileID,
        placement: WindowPlacement? = nil,
        at date: Date = Date()
    ) throws -> BrowserWindow {
        guard profiles[profileID] != nil else { throw BrowserCoreError.missingProfile(profileID) }
        let window = BrowserWindow(
            profileID: profileID,
            placement: placement,
            createdAt: date,
            updatedAt: date
        )
        windows[window.id] = window
        return window
    }

    public func upsertWindow(_ window: BrowserWindow) throws {
        guard profiles[window.profileID] != nil else { throw BrowserCoreError.missingProfile(window.profileID) }
        for tabID in window.tabIDs {
            guard let tab = tabs[tabID], tab.windowID == window.id, tab.profileID == window.profileID else {
                throw BrowserCoreError.invalidReference(description: "window contains an unrelated tab")
            }
        }
        if let selected = window.selectedTabID, !window.tabIDs.contains(selected) {
            throw BrowserCoreError.invalidReference(description: "selected tab is not in the window")
        }
        windows[window.id] = window
    }

    public func window(id: WindowID) -> BrowserWindow? { windows[id] }

    /// Removes an empty window. This is primarily used to roll back a newly-created window when
    /// the atomic window/tab persistence transaction cannot be committed.
    public func removeWindow(id: WindowID) throws {
        guard let window = windows[id] else { throw BrowserCoreError.missingWindow(id) }
        guard window.tabIDs.isEmpty,
              !tabs.values.contains(where: { $0.windowID == id }) else {
            throw BrowserCoreError.invalidReference(description: "cannot remove a window that still owns tabs")
        }
        windows.removeValue(forKey: id)
    }

    @discardableResult
    public func openTab(
        in windowID: WindowID,
        url: URL? = nil,
        engineID: RenderingEngineID? = nil,
        select: Bool = true,
        at date: Date = Date()
    ) throws -> BrowserTab {
        guard var window = windows[windowID] else { throw BrowserCoreError.missingWindow(windowID) }
        guard let profile = profiles[window.profileID] else { throw BrowserCoreError.missingProfile(window.profileID) }
        let tab = BrowserTab(
            windowID: windowID,
            profileID: profile.id,
            engineID: engineID ?? profile.preferredEngine,
            url: url,
            createdAt: date,
            updatedAt: date
        )
        tabs[tab.id] = tab
        window.tabIDs.append(tab.id)
        if select || window.selectedTabID == nil { window.selectedTabID = tab.id }
        window.updatedAt = date
        windows[windowID] = window
        return tab
    }

    public func tab(id: TabID) -> BrowserTab? { tabs[id] }

    public func selectTab(_ tabID: TabID, at date: Date = Date()) throws {
        guard let tab = tabs[tabID] else { throw BrowserCoreError.missingTab(tabID) }
        guard var window = windows[tab.windowID] else { throw BrowserCoreError.missingWindow(tab.windowID) }
        window.selectedTabID = tabID
        window.updatedAt = date
        windows[window.id] = window
    }

    public func closeTab(_ tabID: TabID, at date: Date = Date()) throws {
        guard let tab = tabs.removeValue(forKey: tabID) else { throw BrowserCoreError.missingTab(tabID) }
        guard var window = windows[tab.windowID] else { throw BrowserCoreError.missingWindow(tab.windowID) }
        window.tabIDs.removeAll { $0 == tabID }
        if window.selectedTabID == tabID { window.selectedTabID = window.tabIDs.last }
        window.updatedAt = date
        windows[window.id] = window
        pendingEngineSwitches = pendingEngineSwitches.filter { $0.value.tabID != tabID }
    }

    public func updateNavigation(
        tabID: TabID,
        url: URL,
        title: String,
        loadingState: TabLoadingState,
        sharedResources: [SharedResourceReference],
        replaySafety: NavigationReplaySafety? = nil,
        at date: Date = Date()
    ) throws {
        try applyNavigation(
            tabID: tabID,
            url: url,
            title: title,
            loadingState: loadingState,
            sharedResources: sharedResources,
            replaySafety: replaySafety,
            historyEntry: nil,
            at: date
        )
    }

    /// Applies tab and history state inside one Core actor turn after the repository transaction
    /// succeeds. All validation happens before either in-memory collection is changed.
    public func applyNavigation(
        tabID: TabID,
        url: URL,
        title: String,
        loadingState: TabLoadingState,
        sharedResources: [SharedResourceReference],
        replaySafety: NavigationReplaySafety?,
        historyEntry: HistoryEntry?,
        at date: Date = Date()
    ) throws {
        guard var tab = tabs[tabID] else { throw BrowserCoreError.missingTab(tabID) }
        if let historyEntry {
            try requireProfile(historyEntry.profileID)
            guard historyEntry.profileID == tab.profileID,
                  historyEntry.tabID == nil || historyEntry.tabID == tabID else {
                throw BrowserCoreError.invalidReference(description: "History entry crosses the tab's profile boundary")
            }
        }
        tab.url = url
        tab.title = title
        tab.loadingState = loadingState
        tab.sharedResources = sharedResources
        if let replaySafety { tab.replaySafety = replaySafety }
        tab.updatedAt = date
        tabs[tabID] = tab
        if let historyEntry { history[historyEntry.id] = historyEntry }
        pendingEngineSwitches = pendingEngineSwitches.filter { $0.value.tabID != tabID }
    }

    public func prepareEngineSwitch(
        tabID: TabID,
        to targetEngineID: RenderingEngineID,
        at date: Date = Date()
    ) throws -> EngineSwitchPlan {
        guard let tab = tabs[tabID] else { throw BrowserCoreError.missingTab(tabID) }
        guard tab.engineID != targetEngineID else { throw BrowserCoreError.engineAlreadyActive(targetEngineID) }
        guard let url = tab.url else { throw BrowserCoreError.tabHasNoURL(tabID) }
        let replaySafety = tab.replaySafety ?? .requiresUserConfirmation
        guard replaySafety == .safeGET else {
            throw BrowserCoreError.unsafeNavigationReplay(tabID, replaySafety)
        }
        let plan = EngineSwitchPlan(
            tabID: tabID,
            profileID: tab.profileID,
            sourceEngineID: tab.engineID,
            targetEngineID: targetEngineID,
            url: url,
            sharedResources: tab.sharedResources,
            replaySafety: replaySafety,
            tabRevision: tab.updatedAt,
            createdAt: date
        )
        pendingEngineSwitches[plan.id] = plan
        return plan
    }

    /// Commits only after the target engine process has reconstructed the page.
    public func commitEngineSwitch(
        _ plan: EngineSwitchPlan,
        expectedDashboard: DashboardRevisionExpectation? = nil,
        at date: Date = Date()
    ) throws {
        let dashboardIsCurrent: Bool
        if let expectedDashboard {
            let dashboard = dashboards[expectedDashboard.dashboardID]
            dashboardIsCurrent = expectedDashboard.profileID == plan.profileID
                && dashboard?.profileID == expectedDashboard.profileID
                && dashboard?.assetRevision == expectedDashboard.assetRevision
        } else {
            dashboardIsCurrent = true
        }
        guard dashboardIsCurrent,
              pendingEngineSwitches.removeValue(forKey: plan.id) == plan,
              var tab = tabs[plan.tabID],
              tab.engineID == plan.sourceEngineID,
              tab.url == plan.url,
              tab.updatedAt == plan.tabRevision else {
            throw BrowserCoreError.staleEngineSwitch(plan.id)
        }
        tab.engineID = plan.targetEngineID
        tab.loadingState = .complete
        tab.updatedAt = date
        tabs[tab.id] = tab
    }

    public func cancelEngineSwitch(id: EngineSwitchID) {
        pendingEngineSwitches.removeValue(forKey: id)
    }

    public func addHistoryEntry(_ entry: HistoryEntry) throws {
        try requireProfile(entry.profileID)
        history[entry.id] = entry
    }

    public func historyEntry(id: HistoryEntryID) -> HistoryEntry? { history[id] }

    public func historyEntries(profileID: ProfileID, limit: Int = 1_000) throws -> [HistoryEntry] {
        try requireProfile(profileID)
        return history.values
            .filter { $0.profileID == profileID }
            .sorted { $0.visitedAt > $1.visitedAt }
            .prefix(min(max(limit, 0), 10_000))
            .map { $0 }
    }

    public func clearHistory(profileID: ProfileID) throws {
        try requireProfile(profileID)
        history = history.filter { $0.value.profileID != profileID }
    }

    public func upsertBookmark(_ bookmark: Bookmark) throws {
        try requireProfile(bookmark.profileID)
        var proposed = bookmarks
        proposed[bookmark.id] = bookmark
        try Self.validateBookmarkTree(proposed, profileIDs: Set(profiles.keys))
        bookmarks = proposed
    }

    public func upsertBookmarks(_ values: [Bookmark]) throws {
        var proposed = bookmarks
        for bookmark in values {
            try requireProfile(bookmark.profileID)
            proposed[bookmark.id] = bookmark
        }
        try Self.validateBookmarkTree(proposed, profileIDs: Set(profiles.keys))
        bookmarks = proposed
    }

    public func bookmarks(profileID: ProfileID) throws -> [Bookmark] {
        try requireProfile(profileID)
        return bookmarks.values.filter { $0.profileID == profileID }.sorted {
            if $0.sortOrder == $1.sortOrder { return $0.createdAt < $1.createdAt }
            return $0.sortOrder < $1.sortOrder
        }
    }

    public func removeBookmark(id: BookmarkID) throws {
        guard let removed = bookmarks.removeValue(forKey: id) else {
            throw BrowserCoreError.missingEntity(kind: "bookmark", id: id.description)
        }
        let childIDs = bookmarks.values.filter { $0.parentID == removed.id }.map(\.id)
        for childID in childIDs {
            guard var child = bookmarks[childID] else { continue }
            child.parentID = nil
            bookmarks[childID] = child
        }
    }

    public func upsertDownload(_ download: BrowserDownload) throws {
        try requireProfile(download.profileID)
        downloads[download.id] = download
    }

    public func downloads(profileID: ProfileID) throws -> [BrowserDownload] {
        try requireProfile(profileID)
        return downloads.values.filter { $0.profileID == profileID }.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func upsertPermission(_ grant: PermissionGrant) throws {
        if let profileID = grant.profileID { try requireProfile(profileID) }
        permissions[grant.id] = grant
    }

    /// Validates the complete batch before mutating Core state.
    public func upsertPermissions(_ grants: [PermissionGrant]) throws {
        for profileID in Set(grants.compactMap(\.profileID)) {
            try requireProfile(profileID)
        }
        for grant in grants { permissions[grant.id] = grant }
    }

    public func permissionGrants(subject: ActorIdentity, profileID: ProfileID?) -> [PermissionGrant] {
        permissions.values.filter {
            $0.subject == subject && ($0.profileID == nil || $0.profileID == profileID)
        }.sorted { $0.createdAt < $1.createdAt }
    }

    public func upsertURLRule(_ rule: URLRoutingRule) throws {
        if let profileID = rule.profileID { try requireProfile(profileID) }
        urlRules[rule.id] = rule
    }

    public func allURLRules() -> [URLRoutingRule] {
        urlRules.values.sorted {
            if $0.priority == $1.priority { return $0.createdAt < $1.createdAt }
            return $0.priority > $1.priority
        }
    }

    public func removeURLRule(id: URLRuleID) {
        urlRules.removeValue(forKey: id)
    }

    public func upsertDashboard(_ dashboard: DashboardDefinition) throws {
        try requireProfile(dashboard.profileID)
        dashboards = dashboards.filter { $0.value.profileID != dashboard.profileID || $0.key == dashboard.id }
        dashboards[dashboard.id] = dashboard
    }

    public func dashboard(profileID: ProfileID) -> DashboardDefinition? {
        dashboards.values.first { $0.profileID == profileID }
    }

    public func upsertExtension(_ metadata: BrowserExtensionMetadata) throws {
        for binding in metadata.profileBindings { try requireProfile(binding.profileID) }
        extensions[metadata.id] = metadata
    }

    public func allExtensions() -> [BrowserExtensionMetadata] {
        extensions.values.sorted { $0.id.rawValue < $1.id.rawValue }
    }

    public func removeExtension(id: ExtensionID) {
        extensions.removeValue(forKey: id)
    }

    public func setExternalOpenPolicy(_ policy: ExternalOpenPolicy) throws {
        if case .explicitlySelected(let id) = policy.defaultProfile { try requireProfile(id) }
        externalOpenPolicy = policy
    }

    public func resolveExternalOpen(_ request: ExternalOpenRequest) -> ProfileSelectionDecision {
        ExternalOpenResolver.resolve(
            request: request,
            profiles: profiles.values,
            rules: urlRules.values,
            policy: externalOpenPolicy
        )
    }

    public func resolveAddressNavigation(url: URL, currentProfileID: ProfileID) -> AddressNavigationDecision {
        AddressNavigationResolver.resolve(
            url: url,
            currentProfileID: currentProfileID,
            profiles: profiles.values,
            rules: urlRules.values,
            ruleHandling: externalOpenPolicy.urlRuleHandling
        )
    }

    private func requireProfile(_ id: ProfileID) throws {
        guard profiles[id] != nil else { throw BrowserCoreError.missingProfile(id) }
    }

    private static func validate(_ snapshot: BrowserStateSnapshot) throws {
        try rejectDuplicates(snapshot.engines.map { $0.id.rawValue }, kind: "engine")
        try rejectDuplicates(snapshot.profiles.map { $0.id.description }, kind: "profile")
        try rejectDuplicates(snapshot.windows.map { $0.id.description }, kind: "window")
        try rejectDuplicates(snapshot.tabs.map { $0.id.description }, kind: "tab")
        try rejectDuplicates(snapshot.history.map { $0.id.description }, kind: "history entry")
        try rejectDuplicates(snapshot.bookmarks.map { $0.id.description }, kind: "bookmark")
        try rejectDuplicates(snapshot.downloads.map { $0.id.description }, kind: "download")
        try rejectDuplicates(snapshot.permissions.map { $0.id.description }, kind: "permission grant")
        try rejectDuplicates(snapshot.urlRules.map { $0.id.description }, kind: "URL rule")
        try rejectDuplicates(snapshot.dashboards.map { $0.id.description }, kind: "dashboard")
        try rejectDuplicates(snapshot.extensions.map { $0.id.rawValue }, kind: "extension")

        let profileIDs = Set(snapshot.profiles.map(\.id))
        let windowsByID = Dictionary(uniqueKeysWithValues: snapshot.windows.map { ($0.id, $0) })
        let tabsByID = Dictionary(uniqueKeysWithValues: snapshot.tabs.map { ($0.id, $0) })
        for window in snapshot.windows {
            guard profileIDs.contains(window.profileID) else { throw BrowserCoreError.missingProfile(window.profileID) }
            guard Set(window.tabIDs).count == window.tabIDs.count else {
                throw BrowserCoreError.invalidReference(description: "window has duplicate tab IDs")
            }
            if let selected = window.selectedTabID, !window.tabIDs.contains(selected) {
                throw BrowserCoreError.invalidReference(description: "selected tab is not in its window")
            }
            for tabID in window.tabIDs {
                guard let tab = tabsByID[tabID], tab.windowID == window.id, tab.profileID == window.profileID else {
                    throw BrowserCoreError.invalidReference(description: "window contains a missing or unrelated tab")
                }
            }
        }
        for tab in snapshot.tabs {
            guard let window = windowsByID[tab.windowID] else { throw BrowserCoreError.missingWindow(tab.windowID) }
            guard window.profileID == tab.profileID, window.tabIDs.contains(tab.id), profileIDs.contains(tab.profileID) else {
                throw BrowserCoreError.invalidReference(description: "tab/window/profile ownership mismatch")
            }
            guard tabsByID[tab.id] != nil else { throw BrowserCoreError.missingTab(tab.id) }
        }
        if case .explicitlySelected(let defaultID) = snapshot.externalOpenPolicy.defaultProfile,
           !profileIDs.contains(defaultID) {
            throw BrowserCoreError.missingProfile(defaultID)
        }
        for rule in snapshot.urlRules where rule.profileID != nil && !profileIDs.contains(rule.profileID!) {
            throw BrowserCoreError.missingProfile(rule.profileID!)
        }
        for entry in snapshot.history where !profileIDs.contains(entry.profileID) {
            throw BrowserCoreError.missingProfile(entry.profileID)
        }
        let bookmarksByID = Dictionary(uniqueKeysWithValues: snapshot.bookmarks.map { ($0.id, $0) })
        try validateBookmarkTree(bookmarksByID, profileIDs: profileIDs)
        for download in snapshot.downloads where !profileIDs.contains(download.profileID) {
            throw BrowserCoreError.missingProfile(download.profileID)
        }
        for grant in snapshot.permissions where grant.profileID != nil && !profileIDs.contains(grant.profileID!) {
            throw BrowserCoreError.missingProfile(grant.profileID!)
        }
        var dashboardProfiles: Set<ProfileID> = []
        for dashboard in snapshot.dashboards {
            guard profileIDs.contains(dashboard.profileID) else { throw BrowserCoreError.missingProfile(dashboard.profileID) }
            guard dashboardProfiles.insert(dashboard.profileID).inserted else {
                throw BrowserCoreError.invalidReference(description: "profile has more than one dashboard")
            }
        }
        for metadata in snapshot.extensions {
            for binding in metadata.profileBindings where !profileIDs.contains(binding.profileID) {
                throw BrowserCoreError.missingProfile(binding.profileID)
            }
        }
    }

    private static func rejectDuplicates(_ values: [String], kind: String) throws {
        var seen: Set<String> = []
        for value in values where !seen.insert(value).inserted {
            throw BrowserCoreError.duplicateEntity(kind: kind, id: value)
        }
    }

    private static func validateBookmarkTree(
        _ bookmarks: [BookmarkID: Bookmark],
        profileIDs: Set<ProfileID>
    ) throws {
        for bookmark in bookmarks.values {
            guard profileIDs.contains(bookmark.profileID) else {
                throw BrowserCoreError.missingProfile(bookmark.profileID)
            }
            var ancestors: Set<BookmarkID> = [bookmark.id]
            var parentID = bookmark.parentID
            while let currentParentID = parentID {
                guard ancestors.insert(currentParentID).inserted else {
                    throw BrowserCoreError.invalidReference(description: "bookmark folders cannot contain a cycle")
                }
                guard let parent = bookmarks[currentParentID],
                      parent.profileID == bookmark.profileID,
                      parent.url == nil,
                      parent.root == bookmark.root else {
                    throw BrowserCoreError.invalidReference(
                        description: "bookmark parent must be a folder in the same profile and root collection"
                    )
                }
                parentID = parent.parentID
            }
        }
    }
}

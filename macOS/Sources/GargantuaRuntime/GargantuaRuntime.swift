import Foundation
import GargantuaCore
import GargantuaData
import GargantuaEngine
import GargantuaExtensions
import GargantuaWorkspace

public actor GargantuaRuntime {
    public let core: EngineIndependentBrowserState
    public let repository: any BrowserRepository
    public let workspaces: WorkspaceService
    public let workspaceTerminal: WorkspaceTerminalService
    public let workspaceEditor: OpenVSCodeServerController
    public let extensions: ExtensionManager
    public let downloadBroker: DownloadBroker
    public let applicationSupportRoot: URL
    let workspaceGrantStore: WorkspaceGrantStore
    private let rootLease: RuntimeRootLease

    private var eventContinuations: [UUID: AsyncStream<RuntimeEvent>.Continuation] = [:]
    var pageAutomation: (any RuntimePageAutomation)?
    private var profileLifecycle: (any RuntimeProfileLifecycle)?
    private var deletingProfileIDs: Set<ProfileID> = []
    var workspaceGrantMutations: [WorkspaceID: ProfileID] = [:]

    private init(
        core: EngineIndependentBrowserState,
        repository: any BrowserRepository,
        extensions: ExtensionManager,
        downloadBroker: DownloadBroker,
        rootLease: RuntimeRootLease,
        applicationSupportRoot: URL,
        workspaces: WorkspaceService,
        workspaceGrantStore: WorkspaceGrantStore
    ) {
        self.core = core
        self.repository = repository
        self.applicationSupportRoot = applicationSupportRoot
        self.workspaces = workspaces
        self.workspaceTerminal = WorkspaceTerminalService(workspaces: workspaces)
        self.workspaceEditor = OpenVSCodeServerController()
        self.workspaceGrantStore = workspaceGrantStore
        self.extensions = extensions
        self.downloadBroker = downloadBroker
        self.rootLease = rootLease
    }

    public static func open(at applicationSupportRoot: URL) async throws -> GargantuaRuntime {
        let rootLease = try RuntimeRootLease.acquire(root: applicationSupportRoot)
        let repository = try SQLiteBrowserRepository(
            databaseURL: applicationSupportRoot.appendingPathComponent("Gargantua.sqlite3")
        )
        let downloadBroker = try DownloadBroker(applicationSupportRoot: applicationSupportRoot)
        _ = try await downloadBroker.recoverOrphanedStaging()
        let profiles = try await repository.profiles()
        var windows: [BrowserWindow] = []
        var tabs: [BrowserTab] = []
        var history: [HistoryEntry] = []
        var bookmarks: [Bookmark] = []
        var downloads: [BrowserDownload] = []
        var dashboards: [DashboardDefinition] = []
        for profile in profiles {
            let profileWindows = try await repository.windows(profileID: profile.id)
            windows += profileWindows
            for window in profileWindows { tabs += try await repository.tabs(windowID: window.id) }
            history += try await repository.history(profileID: profile.id, limit: 10_000)
            bookmarks += try await repository.bookmarks(profileID: profile.id)
            var profileDownloads = try await repository.downloads(profileID: profile.id, limit: 10_000)
            for index in profileDownloads.indices where [.pending, .downloading].contains(profileDownloads[index].state) {
                profileDownloads[index].state = .failed
                profileDownloads[index].failureDescription = "Download interrupted by application restart"
                profileDownloads[index].updatedAt = Date()
                try await repository.saveDownload(profileDownloads[index])
            }
            downloads += profileDownloads
            if let dashboard = try await repository.dashboard(profileID: profile.id) { dashboards.append(dashboard) }
        }
        let extensionMetadata = try await repository.extensions(profileID: nil)
        let snapshot = BrowserStateSnapshot(
            profiles: profiles,
            windows: windows,
            tabs: tabs,
            history: history,
            bookmarks: bookmarks,
            downloads: downloads,
            permissions: try await repository.permissionGrants(),
            urlRules: try await repository.urlRules(),
            dashboards: dashboards,
            extensions: extensionMetadata,
            externalOpenPolicy: try await repository.externalOpenPolicy()
        )
        let state = try EngineIndependentBrowserState(snapshot: snapshot)
        let extensions = try ExtensionManager(repository: repository, restoring: extensionMetadata)
        let workspaces = WorkspaceService()
        let workspaceGrantStore = WorkspaceGrantStore(
            fileURL: applicationSupportRoot.appendingPathComponent("Workspaces", isDirectory: true)
                .appendingPathComponent("grants.json")
        )
        let profileIDs = Set(profiles.map(\.id))
        let allStoredWorkspaceGrants = try workspaceGrantStore.load()
        let storedWorkspaceGrants = allStoredWorkspaceGrants.filter { profileIDs.contains($0.profileID) }
        for grant in storedWorkspaceGrants {
            do {
                try await workspaces.register(grant)
            } catch WorkspaceError.staleSecurityScopedBookmark {
                await workspaces.retainUnavailable(grant)
            } catch CocoaError.fileNoSuchFile {
                await workspaces.retainUnavailable(grant)
            }
        }
        let restoredWorkspaceGrants = await workspaces.grants()
        if Set(restoredWorkspaceGrants) != Set(allStoredWorkspaceGrants) {
            // This also persists device/inode identity when a legacy path-only grant is first
            // restored successfully, closing pathname replacement across later app launches.
            try workspaceGrantStore.save(restoredWorkspaceGrants)
        }
        return GargantuaRuntime(
            core: state,
            repository: repository,
            extensions: extensions,
            downloadBroker: downloadBroker,
            rootLease: rootLease,
            applicationSupportRoot: applicationSupportRoot,
            workspaces: workspaces,
            workspaceGrantStore: workspaceGrantStore
        )
    }

    public func setPageAutomation(_ automation: (any RuntimePageAutomation)?) {
        pageAutomation = automation
    }

    public func setProfileLifecycle(_ lifecycle: (any RuntimeProfileLifecycle)?) {
        profileLifecycle = lifecycle
    }

    /// Establishes the persistent Core-side ceiling for the human owner CLI credential. Runtime
    /// command scopes are intersected with this live grant on every high-risk request; an explicit
    /// deny or removal takes effect without rotating the token.
    public func ensureLocalOwnerAutomationGrant(principalID: String = "local-owner") async throws {
        let subject = ActorIdentity.cli(clientID: principalID)
        let grants = try await repository.permissionGrants(subject: subject, profileID: nil)
        guard !grants.contains(where: {
            $0.scope == .all && $0.resource == .application && $0.decision == .allow && ($0.expiresAt == nil || $0.expiresAt! > Date())
        }) else { return }
        let grant = PermissionGrant(
            subject: subject,
            scope: .all,
            resource: .application,
            decision: .allow,
            grantedBy: .user("local-owner")
        )
        try await core.upsertPermission(grant)
        try await repository.savePermissionGrant(grant)
        await emitState()
    }

    public func events() -> AsyncStream<RuntimeEvent> {
        let id = UUID()
        // External-open and state-change producers must not create an unbounded in-memory queue
        // when the UI is stalled. State snapshots are self-contained, so keeping the newest
        // bounded window preserves recovery while resisting local request floods.
        return AsyncStream(bufferingPolicy: .bufferingNewest(256)) { continuation in
            eventContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeEventContinuation(id) }
            }
        }
    }

    public func snapshot() async -> BrowserStateSnapshot { await core.snapshot() }

    public func registerEngines(_ descriptors: [EngineDescriptor]) async {
        for descriptor in descriptors { await core.registerEngine(descriptor) }
        await extensions.registerEngines(descriptors)
        await emitState()
    }

    @discardableResult
    public func createProfile(
        name: String,
        preferredEngine: RenderingEngineID = .webkit,
        isEphemeral: Bool = false
    ) async throws -> BrowserProfile {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw GargantuaRuntimeError.missingArgument("profile name") }
        let profile = BrowserProfile(name: trimmed, preferredEngine: preferredEngine, isEphemeral: isEphemeral)
        try await core.addProfile(profile)
        try await repository.saveProfile(profile)
        try ensureProfileDirectories(profile.id)
        await emitState()
        return profile
    }

    public func updateProfile(_ profile: BrowserProfile) async throws {
        try ensureProfileIsActive(profile.id)
        try await core.updateProfile(profile)
        try await repository.saveProfile(profile)
        await emitState()
    }

    public func deleteProfile(_ id: ProfileID) async throws {
        let workspaceMutationID = WorkspaceID(rawValue: "profile-deletion-\(id.description)")
        guard workspaceGrantMutations.isEmpty else {
            throw GargantuaRuntimeError.unavailable("Another workspace grant mutation is in progress")
        }
        workspaceGrantMutations[workspaceMutationID] = id
        defer { workspaceGrantMutations.removeValue(forKey: workspaceMutationID) }
        guard await core.profile(id: id) != nil else { throw BrowserCoreError.missingProfile(id) }
        guard deletingProfileIDs.insert(id).inserted else {
            throw GargantuaRuntimeError.unavailable("Profile deletion is already in progress")
        }
        do {
            await workspaceTerminal.beginProfileDeletion(id)
            await workspaceEditor.beginProfileDeletion(id)
            try await profileLifecycle?.prepareForProfileDeletion(id)
            await abandonDownloads(profileID: id)

            // Privacy-sensitive state must be removed before the durable profile row. If any
            // deletion fails, the profile remains addressable so the user can retry instead of
            // being left with an orphaned engine store, download capability, or workspace bookmark.
            try await downloadBroker.removePrivateState(profileID: id)
            let storageRoot = profileStorageRoot(id)
            if FileManager.default.fileExists(atPath: storageRoot.path) {
                try FileManager.default.removeItem(at: storageRoot)
            }

            let existingWorkspaceGrants = await workspaces.grants()
            let remainingWorkspaceGrants = existingWorkspaceGrants.filter { $0.profileID != id }
            try workspaceGrantStore.save(remainingWorkspaceGrants)
            do {
                try await extensions.removeProfileBindings(id)
                try await repository.deleteProfile(id: id)
            } catch {
                // Keep the persisted grant set consistent with the still-existing profile when a
                // downstream durable deletion fails.
                try workspaceGrantStore.save(existingWorkspaceGrants)
                throw error
            }
            try await core.removeProfile(id: id)
            _ = await workspaces.revoke(profileID: id)
            await workspaceTerminal.finishProfileDeletion(id, succeeded: true)
            await workspaceEditor.finishProfileDeletion(id, succeeded: true)
            await profileLifecycle?.profileDeletionDidFinish(id, succeeded: true)
            deletingProfileIDs.remove(id)
            await emitState()
        } catch {
            await workspaceTerminal.finishProfileDeletion(id, succeeded: false)
            await workspaceEditor.finishProfileDeletion(id, succeeded: false)
            await profileLifecycle?.profileDeletionDidFinish(id, succeeded: false)
            deletingProfileIDs.remove(id)
            throw error
        }
    }

    @discardableResult
    public func openTab(
        profileID: ProfileID,
        url: URL? = nil,
        engineID: RenderingEngineID? = nil
    ) async throws -> BrowserTab {
        try ensureProfileIsActive(profileID)
        let profileWindows = (await core.snapshot()).windows.filter { $0.profileID == profileID }
        try ensureProfileIsActive(profileID)
        let window: BrowserWindow
        let createdWindow: Bool
        if let existing = profileWindows.last {
            window = existing
            createdWindow = false
        } else {
            window = try await core.createWindow(profileID: profileID)
            do { try ensureProfileIsActive(profileID) }
            catch {
                try? await core.removeWindow(id: window.id)
                throw error
            }
            createdWindow = true
        }
        var createdTab: BrowserTab?
        do {
            let tab = try await core.openTab(in: window.id, url: url, engineID: engineID)
            createdTab = tab
            try ensureProfileIsActive(profileID)
            guard let updatedWindow = await core.window(id: window.id) else {
                throw BrowserCoreError.missingWindow(window.id)
            }
            try ensureProfileIsActive(profileID)
            try await repository.saveTab(tab, with: updatedWindow)
            await emitState()
            return tab
        } catch {
            // Restore the actor state to the last durable window payload.
            if let createdTab { try? await core.closeTab(createdTab.id) }
            if createdWindow { try? await core.removeWindow(id: window.id) }
            else { try? await core.upsertWindow(window) }
            throw error
        }
    }

    public func closeTab(_ id: TabID) async throws {
        guard let old = await core.tab(id: id),
              let oldWindow = await core.window(id: old.windowID) else {
            throw BrowserCoreError.missingTab(id)
        }
        await abandonDownloads(tabID: id)
        var durableWindow = oldWindow
        durableWindow.tabIDs.removeAll { $0 == id }
        if durableWindow.selectedTabID == id { durableWindow.selectedTabID = durableWindow.tabIDs.last }
        durableWindow.updatedAt = Date()
        try await repository.deleteTab(id: id, saving: durableWindow)
        do {
            try await core.closeTab(id, at: durableWindow.updatedAt)
        } catch {
            // Core failure is not expected after the preflight lookup; make the DB whole if it occurs.
            try? await repository.saveTab(old, with: oldWindow)
            throw error
        }
        await emitState()
    }

    public func selectTab(_ id: TabID) async throws {
        if let tab = await core.tab(id: id) { try ensureProfileIsActive(tab.profileID) }
        try await core.selectTab(id)
        if let tab = await core.tab(id: id), let window = await core.window(id: tab.windowID) {
            try await repository.saveWindow(window)
        }
        await emitState()
    }

    public func updateNavigation(
        tabID: TabID,
        url: URL,
        title: String,
        loadingState: TabLoadingState,
        sharedResources: [SharedResourceReference]? = nil,
        transition: HistoryTransition? = nil,
        navigationID: UUID? = nil,
        replaySafety: NavigationReplaySafety? = nil
    ) async throws {
        guard let previousTab = await core.tab(id: tabID) else { throw BrowserCoreError.missingTab(tabID) }
        try ensureProfileIsActive(previousTab.profileID)
        let date = Date()
        var durableTab = previousTab
        durableTab.url = url
        durableTab.title = title
        durableTab.loadingState = loadingState
        durableTab.sharedResources = sharedResources ?? previousTab.sharedResources
        if let replaySafety { durableTab.replaySafety = replaySafety }
        durableTab.updatedAt = date

        let historyID = navigationID.map { HistoryEntryID(rawValue: $0) }
        let persistedPreviousHistoryEntry: HistoryEntry?
        if let historyID {
            persistedPreviousHistoryEntry = await core.historyEntry(id: historyID)
        } else {
            persistedPreviousHistoryEntry = nil
        }
        let entry: HistoryEntry?
        if let transition, loadingState == .complete {
            entry = HistoryEntry(
                id: historyID ?? HistoryEntryID(),
                profileID: durableTab.profileID,
                tabID: durableTab.id,
                url: url,
                title: title,
                visitedAt: persistedPreviousHistoryEntry?.visitedAt ?? date,
                transition: transition
            )
        } else {
            entry = nil
        }

        try await repository.saveNavigation(durableTab, historyEntry: entry)
        do {
            try await core.applyNavigation(
                tabID: tabID,
                url: url,
                title: title,
                loadingState: loadingState,
                sharedResources: durableTab.sharedResources,
                replaySafety: durableTab.replaySafety,
                historyEntry: entry,
                at: date
            )
        } catch {
            do {
                try await repository.restoreNavigation(
                    previousTab,
                    previousHistoryEntry: persistedPreviousHistoryEntry,
                    removingHistoryEntry: entry?.id
                )
            } catch let rollbackError {
                throw GargantuaRuntimeError.unavailable(
                    "Navigation apply failed (\(error.localizedDescription)); persistence rollback also failed (\(rollbackError.localizedDescription))"
                )
            }
            throw error
        }
        await emitState()
    }

    public func prepareEngineSwitch(tabID: TabID, to target: RenderingEngineID) async throws -> EngineSwitchPlan {
        if let tab = await core.tab(id: tabID) { try ensureProfileIsActive(tab.profileID) }
        guard !(await downloadBroker.hasActiveDownload(tabID: tabID)) else {
            throw GargantuaRuntimeError.unavailable(
                "Cancel or finish this tab's active download before switching rendering engines"
            )
        }
        return try await core.prepareEngineSwitch(tabID: tabID, to: target)
    }

    public func commitEngineSwitch(
        _ plan: EngineSwitchPlan,
        expectedDashboard: DashboardRevisionExpectation? = nil
    ) async throws {
        if let tab = await core.tab(id: plan.tabID) { try ensureProfileIsActive(tab.profileID) }
        guard !(await downloadBroker.hasActiveDownload(tabID: plan.tabID)) else {
            throw GargantuaRuntimeError.unavailable(
                "An active download started before engine-switch commit; cancel the switch or download"
            )
        }
        guard let source = await core.tab(id: plan.tabID) else { throw BrowserCoreError.missingTab(plan.tabID) }
        let commitDate = Date()
        var durableTarget = source
        durableTarget.engineID = plan.targetEngineID
        durableTarget.loadingState = .complete
        durableTarget.updatedAt = commitDate
        // Persist first. A crash after this point reconstructs the already-loaded target engine on
        // next launch; the reverse order could leave live Core and durable state disagreeing.
        try await repository.saveTab(durableTarget)
        do {
            try await core.commitEngineSwitch(
                plan,
                expectedDashboard: expectedDashboard,
                at: commitDate
            )
        } catch {
            try? await repository.saveTab(source)
            throw error
        }
        await emitState()
    }

    public func cancelEngineSwitch(_ plan: EngineSwitchPlan) async {
        await core.cancelEngineSwitch(id: plan.id)
    }

    public func requestExternalOpen(_ request: ExternalOpenRequest) async throws -> (BrowserTab?, UUID?) {
        try Self.validateExternalOpenRequest(request)
        let decision = await core.resolveExternalOpen(request)
        switch decision {
        case let .resolved(profileID, engineID, _, _):
            return (try await openTab(profileID: profileID, url: request.url, engineID: engineID), nil)
        case .requiresUserSelection:
            let id = UUID()
            emit(.profileSelectionRequired(id: id, request: request, decision: decision))
            return (nil, id)
        }
    }

    public func resolveAddressNavigation(
        url: URL,
        currentProfileID: ProfileID
    ) async -> AddressNavigationDecision {
        await core.resolveAddressNavigation(url: url, currentProfileID: currentProfileID)
    }

    public func completeExternalOpen(
        request: ExternalOpenRequest,
        profileID: ProfileID,
        engineID: RenderingEngineID?
    ) async throws -> BrowserTab {
        try Self.validateExternalOpenRequest(request)
        guard await core.profile(id: profileID) != nil else { throw BrowserCoreError.missingProfile(profileID) }
        return try await openTab(profileID: profileID, url: request.url, engineID: engineID)
    }

    private nonisolated static func validateExternalOpenRequest(_ request: ExternalOpenRequest) throws {
        let url = request.url
        guard url.absoluteString.utf8.count <= 8_192,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false,
              url.user == nil,
              url.password == nil else {
            throw GargantuaRuntimeError.boundaryViolation(
                "External opens require a bounded HTTP(S) URL without embedded credentials"
            )
        }
    }

    public func setExplicitDefaultProfile(_ profileID: ProfileID?) async throws {
        if let profileID { try ensureProfileIsActive(profileID) }
        let policy = ExternalOpenPolicy(
            defaultProfile: profileID.map(DefaultProfileRule.explicitlySelected) ?? .alwaysAsk,
            urlRuleHandling: (await core.snapshot()).externalOpenPolicy.urlRuleHandling
        )
        try await core.setExternalOpenPolicy(policy)
        try await repository.saveExternalOpenPolicy(policy)
        await emitState()
    }

    @discardableResult
    public func saveURLRule(_ rule: URLRoutingRule, enableRouting: Bool = true) async throws -> URLRoutingRule {
        if let profileID = rule.profileID { try ensureProfileIsActive(profileID) }
        try await core.upsertURLRule(rule)
        try await repository.saveURLRule(rule)
        if enableRouting {
            let current = (await core.snapshot()).externalOpenPolicy
            let policy = ExternalOpenPolicy(
                defaultProfile: current.defaultProfile,
                urlRuleHandling: .explicitlyEnabled
            )
            try await core.setExternalOpenPolicy(policy)
            try await repository.saveExternalOpenPolicy(policy)
        }
        await emitState()
        return rule
    }

    public func deleteURLRule(_ id: URLRuleID) async throws {
        await core.removeURLRule(id: id)
        try await repository.deleteURLRule(id: id)
        await emitState()
    }

    @discardableResult
    public func configureDashboard(
        profileID: ProfileID,
        name: String = "Home",
        entryPoint: String = "index.html",
        assetRevision: String,
        requestedPermissions: Set<PermissionScope> = [.bookmarksRead, .historyRead, .workspaceRead],
        grantedPermissions: Set<PermissionScope>? = nil
    ) async throws -> DashboardDefinition {
        try ensureProfileIsActive(profileID)
        let existing = try await repository.dashboard(profileID: profileID)
        let inheritedPermissions: Set<PermissionScope>
        if existing?.assetRevision == assetRevision {
            inheritedPermissions = existing?.grantedPermissions ?? []
        } else {
            // A newly imported asset revision is new executable code. Do not silently transfer
            // the previous dashboard's authority to it; every requested permission must be
            // approved again through the native settings UI.
            inheritedPermissions = []
        }
        let dashboard = DashboardDefinition(
            id: existing?.id ?? DashboardID(),
            profileID: profileID,
            name: name,
            entryPoint: entryPoint,
            assetRevision: assetRevision,
            requestedPermissions: requestedPermissions,
            grantedPermissions: (grantedPermissions ?? inheritedPermissions).intersection(requestedPermissions),
            schemaVersion: existing?.schemaVersion ?? 1,
            createdAt: existing?.createdAt ?? Date(),
            updatedAt: Date()
        )
        try await core.upsertDashboard(dashboard)
        try await repository.saveDashboard(dashboard)
        await emitState()
        return dashboard
    }

    public func setDashboardPermission(
        profileID: ProfileID,
        permission: PermissionScope,
        granted: Bool
    ) async throws {
        try ensureProfileIsActive(profileID)
        guard var dashboard = try await repository.dashboard(profileID: profileID),
              dashboard.requestedPermissions.contains(permission) else {
            throw GargantuaRuntimeError.unavailable("Dashboard did not request this permission")
        }
        if granted { dashboard.grantedPermissions.insert(permission) }
        else { dashboard.grantedPermissions.remove(permission) }
        dashboard.updatedAt = Date()
        try await core.upsertDashboard(dashboard)
        try await repository.saveDashboard(dashboard)
        await emitState()
    }

    public func pageAutomationHandler() -> (any RuntimePageAutomation)? { pageAutomation }

    public func profileStorageRoot(_ profileID: ProfileID) -> URL {
        applicationSupportRoot.appendingPathComponent("Profiles", isDirectory: true)
            .appendingPathComponent(profileID.description, isDirectory: true)
    }

    func ensureProfileIsActive(_ profileID: ProfileID) throws {
        guard !deletingProfileIDs.contains(profileID) else {
            throw GargantuaRuntimeError.unavailable("Profile deletion is in progress")
        }
    }

    func ensureWorkspaceGrantIsStable(_ workspaceID: WorkspaceID) throws {
        guard workspaceGrantMutations[workspaceID] == nil else {
            throw GargantuaRuntimeError.unavailable("Workspace grant update is in progress")
        }
    }

    private func ensureProfileDirectories(_ profileID: ProfileID) throws {
        for component in ["WebKit", "Chromium", "Dashboards", "Extensions", "Downloads", "Workspaces"] {
            try FileManager.default.createDirectory(
                at: profileStorageRoot(profileID).appendingPathComponent(component, isDirectory: true),
                withIntermediateDirectories: true
            )
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: profileStorageRoot(profileID).appendingPathComponent(component, isDirectory: true).path
            )
        }
    }

    private func emitState() async { emit(.stateChanged(await core.snapshot())) }

    func emit(_ event: RuntimeEvent) {
        for continuation in eventContinuations.values { continuation.yield(event) }
    }

    private func removeEventContinuation(_ id: UUID) { eventContinuations.removeValue(forKey: id) }
}

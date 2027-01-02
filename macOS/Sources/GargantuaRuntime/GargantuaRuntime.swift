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
    var updatingAvatars: Set<ProfileID> = []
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
        let applicationSupportRoot = applicationSupportRoot.standardizedFileURL
        let repository = try SQLiteBrowserRepository(
            databaseURL: applicationSupportRoot.appendingPathComponent("Gargantua.sqlite3")
        )
        let downloadBroker = try DownloadBroker(applicationSupportRoot: applicationSupportRoot)
        _ = try await downloadBroker.recoverOrphanedStaging()
        let profiles = try await repository.profiles()
        let state = EngineIndependentBrowserState(connection: repository.connection)
        try await state.recoverInterruptedTransfers()
        let extensionMetadata = try await state.checkedSnapshot().extensions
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
        let runtime = GargantuaRuntime(
            core: state,
            repository: repository,
            extensions: extensions,
            downloadBroker: downloadBroker,
            rootLease: rootLease,
            applicationSupportRoot: applicationSupportRoot,
            workspaces: workspaces,
            workspaceGrantStore: workspaceGrantStore
        )
        await runtime.reconcileAvatarSources(profiles)
        return runtime
    }

    /// Imported profiles participate in the same storage layout and event
    /// stream as native creations. The sync transaction never opens a window.
    public func refreshSynchronizedProfiles() async throws -> BrowserStateSnapshot {
        let state = try await core.checkedSnapshot()
        for profile in state.profiles where !profile.isEphemeral {
            try ensureProfileDirectories(profile.id)
        }
        reconcileAvatarSources(state.profiles)
        emit(.stateChanged(state))
        return state
    }

    public func waitForServiceExit() async -> UUID? {
        guard let repo = repository as? SQLiteBrowserRepository else { return nil }
        return await repo.connection.waitForServiceExit()
    }

    public func reconnect(after id: UUID, engines: [EngineDescriptor]) async throws -> BrowserStateSnapshot {
        guard let repo = repository as? SQLiteBrowserRepository else {
            throw GargantuaRuntimeError.unavailable("The browser store cannot be reopened")
        }
        try await repo.connection.reconnect(after: id)
        try await core.registerEngines(engines)
        await extensions.registerEngines(engines)
        await abandonDownloads()
        try await core.recoverInterruptedTransfers()
        return try await core.checkedSnapshot()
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

    public func registerEngines(_ descriptors: [EngineDescriptor]) async throws {
        try await core.registerEngines(descriptors)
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
        if !profile.isEphemeral { try ensureProfileDirectories(profile.id) }
        try await core.addProfile(profile)
        await emitState()
        return profile
    }

    public func updateProfile(_ profile: BrowserProfile, original: BrowserProfile? = nil) async throws {
        try ensureProfileIsActive(profile.id)
        try await core.updateProfile(profile, original: original)
        await emitState()
    }

    public func deleteProfile(_ id: ProfileID) async throws {
        guard let profile = await core.profile(id: id) else { throw BrowserCoreError.missingProfile(id) }
        if profile.isEphemeral {
            // A private profile owns no workspace grant, download folder or
            // persistent website data. Its last tab must never touch those stores.
            try ensureProfileIsActive(id)
            deletingProfileIDs.insert(id)
            defer { deletingProfileIDs.remove(id) }
            do {
                try await profileLifecycle?.prepareForProfileDeletion(id)
                try await core.removeProfile(id: id)
                await profileLifecycle?.profileDeletionDidFinish(id, succeeded: true)
                await emitState()
            } catch {
                await profileLifecycle?.profileDeletionDidFinish(id, succeeded: false)
                throw error
            }
            return
        }
        let workspaceMutationID = WorkspaceID(rawValue: "profile-deletion-\(id.description)")
        guard workspaceGrantMutations.isEmpty else {
            throw GargantuaRuntimeError.unavailable("Another workspace grant mutation is in progress")
        }
        workspaceGrantMutations[workspaceMutationID] = id
        defer { workspaceGrantMutations.removeValue(forKey: workspaceMutationID) }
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
                try await core.removeProfile(id: id)
            } catch {
                // Keep the persisted grant set consistent with the still-existing profile when a
                // downstream durable deletion fails.
                try workspaceGrantStore.save(existingWorkspaceGrants)
                throw error
            }
            await extensions.didDeleteProfile(id)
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
        let tab = try await core.openTab(profileID: profileID, url: url, engineID: engineID)
        await emitState()
        return tab
    }

    public func closeTab(_ id: TabID) async throws {
        guard let tab = await core.tab(id: id) else { throw BrowserCoreError.missingTab(id) }
        try ensureProfileIsActive(tab.profileID)
        await abandonDownloads(tabID: id)
        try await core.closeTab(id)
        await emitState()
    }

    public func reorderTab(_ id: TabID, before destination: TabID?, expectedOrder: [TabID]) async throws {
        if let tab = await core.tab(id: id) { try ensureProfileIsActive(tab.profileID) }
        try await core.reorderTab(id, before: destination, expectedOrder: expectedOrder)
        await emitState()
    }

    public func selectTab(_ id: TabID) async throws {
        if let tab = await core.tab(id: id) { try ensureProfileIsActive(tab.profileID) }
        try await core.selectTab(id)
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
        replaySafety: NavigationReplaySafety? = nil,
        session: BrowserSessionBridge? = nil
    ) async throws {
        guard let previousTab = await core.tab(id: tabID) else { throw BrowserCoreError.missingTab(tabID) }
        try ensureProfileIsActive(previousTab.profileID)
        if let session {
            guard session.tabID == tabID else { throw BrowserCoreError.missingTab(tabID) }
            try await session.publish(
                document: navigationID, url: url, title: title, state: loadingState,
                transition: transition, replaySafety: replaySafety
            )
        } else {
            try await core.recordNavigation(
                tabID: tabID, url: url, title: title, loadingState: loadingState, sharedResources: sharedResources,
                transition: transition, navigationID: navigationID, replaySafety: replaySafety
            )
        }
        await emitState()
    }

    public func prepareEngineSwitch(
        tabID: TabID, to target: RenderingEngineID, expectedRevision: UInt64? = nil,
        sharedResources: [SharedResourceReference] = []
    ) async throws -> EngineSwitchPlan {
        if let tab = await core.tab(id: tabID) { try ensureProfileIsActive(tab.profileID) }
        guard !(await downloadBroker.hasActiveDownload(tabID: tabID)) else {
            throw GargantuaRuntimeError.unavailable(
                "Cancel or finish this tab's active download before switching rendering engines"
            )
        }
        return try await core.prepareEngineSwitch(
            tabID: tabID, to: target, expectedRevision: expectedRevision, sharedResources: sharedResources
        )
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
        try await core.commitEngineSwitch(plan, expectedDashboard: expectedDashboard)
        await emitState()
    }

    public func commitLiveSwitch(
        _ plan: EngineSwitchPlan, expectedDashboard: DashboardRevisionExpectation?,
        navigation: EngineNavigation, title: String
    ) async throws -> BrowserSessionBridge {
        try ensureProfileIsActive(plan.profileID)
        guard !(await downloadBroker.hasActiveDownload(tabID: plan.tabID)) else {
            throw GargantuaRuntimeError.unavailable("An active download prevents switching engines")
        }
        let session = try await core.commitLiveSwitch(
            plan, expectedDashboard: expectedDashboard, document: navigation.id,
            url: navigation.url, title: title, replaySafety: navigation.replaySafety
        )
        await emitState()
        return session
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
        try await requirePersistentProfile(profileID)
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
        if let profileID { try await requirePersistentProfile(profileID) }
        let policy = ExternalOpenPolicy(
            defaultProfile: profileID.map(DefaultProfileRule.explicitlySelected) ?? .alwaysAsk,
            urlRuleHandling: (await core.snapshot()).externalOpenPolicy.urlRuleHandling
        )
        try await core.setExternalOpenPolicy(policy)
        await emitState()
    }

    @discardableResult
    public func saveURLRule(_ rule: URLRoutingRule, enableRouting: Bool = true) async throws -> URLRoutingRule {
        if let profileID = rule.profileID { try await requirePersistentProfile(profileID) }
        try await core.upsertURLRule(rule, enableRouting: enableRouting)
        await emitState()
        return rule
    }

    public func deleteURLRule(_ id: URLRuleID) async throws {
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
        try await requirePersistentProfile(profileID)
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
        await emitState()
    }

    public func pageAutomationHandler() -> (any RuntimePageAutomation)? { pageAutomation }

    public func profileStorageRoot(_ profileID: ProfileID) -> URL {
        applicationSupportRoot.appendingPathComponent("Profiles", isDirectory: true)
            .appendingPathComponent(profileID.description, isDirectory: true)
    }

    func requirePersistentProfile(_ profileID: ProfileID) async throws {
        guard let profile = await core.profile(id: profileID) else {
            throw BrowserCoreError.missingProfile(profileID)
        }
        try ensureProfileIsActive(profileID)
        guard !profile.isEphemeral else {
            throw GargantuaRuntimeError.boundaryViolation("This operation requires a persistent profile")
        }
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

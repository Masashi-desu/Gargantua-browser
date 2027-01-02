import AppKit
import Combine
import CryptoKit
import Foundation
import GargantuaAutomation
import GargantuaCore
import GargantuaWebKit
import GargantuaDashboard
import GargantuaData
import GargantuaEngine
import GargantuaFiles
import GargantuaExtensions
import GargantuaNetworkService
import GargantuaRuntime
import GargantuaSync
import GargantuaWorkspace
import WebKit

extension Notification.Name {
    static let focusGargantuaAddress = Notification.Name("org.gargantua.focus-address")
}

/// The overview is always at position zero. This history belongs to the
/// settings tab, never to a renderer, a browser tab or the profile database.
struct SettingsNavigation {
    var sourceAgent: TabID?
    var provider = AgentProvider.codex
    private var pages: [InternalSettingsPage] = []
    private var position = 0
    var page: InternalSettingsPage? { position == 0 ? nil : pages[position - 1] }
    var canGoBack: Bool { position > 0 }
    var canGoForward: Bool { position < pages.count }

    mutating func visit(_ destination: InternalSettingsPage?) {
        guard let destination else { position = 0; return }
        guard destination != page else { return }
        pages.removeSubrange(position...)
        pages.append(destination)
        if pages.count > 64 { pages.removeFirst() }
        position = pages.count
    }

    mutating func back() { if canGoBack { position -= 1 } }
    mutating func forward() { if canGoForward { position += 1 } }
}

enum TabPageTransitionDirection: Equatable {
    case none
    case towardLeading
    case towardTrailing
}

@MainActor
final class BrowserAppModel: ObservableObject, DashboardAPIHandling, RuntimePageAutomation,
    RuntimeProfileLifecycle, EnginePermissionHandling, EngineDownloadHandling {
    private static let bundledDashboardRevision = "starter-3"

    struct PendingExternalOpen: Identifiable {
        let id: UUID
        let request: ExternalOpenRequest
        let suggestedEngine: RenderingEngineID?
        let allowedProfileIDs: Set<ProfileID>
        let expiresAt: Date
    }

    struct NewTabEngineChoice: Identifiable {
        let id = UUID()
        let profileID: ProfileID
        let profileName: String
        let preferred: RenderingEngineID
        let reason: String
        let candidates: [EngineDescriptor]
    }

    struct WorkspaceEditorPresentation: Identifiable, Equatable {
        let id: UUID
        let workspaceID: WorkspaceID
        let profileID: ProfileID
        let displayName: String
        let endpoint: URL
    }

    enum MediaPermissionPromptChoice {
        case allowOnce
        case alwaysAllow
        case alwaysDeny
    }

    enum ProfileBrowserSetting {
        case webKitJavaScript
        case webKitLinkPreviews
        case webKitMediaAutoplay
        case webKitDeveloperTools
        case webKitExtensions
        case chromeJavaScript
        case chromeImages
        case chromeLocalStorage
        case chromeDeveloperTools
        case chromeExtensions

        var engineID: RenderingEngineID {
            switch self {
            case .webKitJavaScript, .webKitLinkPreviews, .webKitMediaAutoplay,
                 .webKitDeveloperTools, .webKitExtensions:
                .webkit
            case .chromeJavaScript, .chromeImages, .chromeLocalStorage,
                 .chromeDeveloperTools, .chromeExtensions:
                .chromium
            }
        }
    }

    private struct MediaPermissionWaiter {
        let request: EngineMediaPermissionRequest
        let continuation: CheckedContinuation<EnginePermissionDecision, Never>
        let timeoutTask: Task<Void, Never>
    }

    private struct ProxyCreation {
        let id: UUID
        let task: Task<(LoopbackHTTPProxy, LoopbackHTTPProxy.Endpoint), Error>
    }

    private struct DashboardBrokerLease {
        let dashboardID: DashboardID
        let assetRevision: String
        let root: URL
        let broker: DashboardAssetBroker
        let transport: DashboardTransport
    }

    private struct DashboardBrokerCreation {
        let id: UUID
        let dashboardID: DashboardID
        let assetRevision: String
        let root: URL
        let task: Task<(DashboardAssetBroker, DashboardTransport), Error>
    }

    private enum EngineSwitchPhase {
        case loading
        case ready
        case committing
    }

    private struct PendingEngineSwitch {
        let plan: EngineSwitchPlan
        let replacement: any RenderingEngineSession
        let documentID: UUID
        let deadline: ContinuousClock.Instant
        let timeout: Task<Void, Never>
        var phase: EngineSwitchPhase = .loading
    }

    private struct ChromiumExtensionSynchronization {
        let revision: String
        let task: Task<Void, any Error>
    }

    @Published private(set) var cloud: CloudSyncController?
    @Published private(set) var snapshot = BrowserStateSnapshot()
    @Published var activeProfileID: ProfileID? {
        didSet { if oldValue != activeProfileID { avatarSource = nil } }
    }
    // Cache just the editor thumbnail. A new entry also invalidates any in-flight
    // load, even when two profiles happen to use the same square PNG.
    struct AvatarEditorImage: Sendable {
        let id = UUID()
        let preview: Data
        let size: CGSize
        var crop: AvatarCrop

        nonisolated init?(_ image: CGImage, crop: AvatarCrop = .init()) {
            guard let png = BrowserAppModel.scaledAvatarPNG(from: image, maximumSide: 384) else { return nil }
            preview = png
            size = CGSize(width: image.width, height: image.height)
            self.crop = crop.clamped(to: size)
        }
    }

    private final class AvatarSourcePreview {
        let square: Data
        var image: AvatarEditorImage?

        init(square: Data, image: AvatarEditorImage? = nil) {
            self.square = square
            self.image = image
        }
    }
    private var avatarSource: AvatarSourcePreview?

    func avatarSourcePreview(for profile: BrowserProfile) -> AvatarEditorImage? {
        guard let runtime, profile.id == activeProfileID, !profile.isEphemeral,
              profile.appearance.avatar.kind == .image, let square = profile.appearance.avatar.imageData else { return nil }
        if let avatarSource, avatarSource.square == square { return avatarSource.image }
        let entry = AvatarSourcePreview(square: square)
        avatarSource = entry
        Task { [weak self, id = profile.id] in
            guard let source = await runtime.avatarSource(for: id, matching: square),
                  self?.avatarSource === entry else { return }
            let preview = await Task.detached(priority: .userInitiated) { () -> AvatarEditorImage? in
                guard let image = NSImage(data: source.bytes)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                    return nil
                }
                return AvatarEditorImage(image, crop: source.crop)
            }.value
            guard let self, let preview, self.avatarSource === entry,
                  self.activeProfile?.appearance.avatar.imageData == square else { return }
            self.objectWillChange.send()
            entry.image = preview
        }
        return nil
    }
    @Published var selectedTabID: TabID?
    @Published private(set) var tabPageTransitionDirection: TabPageTransitionDirection = .none
    // The core owns tab identity and order. Internal content lives only for this tab's lifetime.
    @Published private(set) var settingsTabs: [TabID: SettingsNavigation] = [:]
    @Published private(set) var agentTabs: [TabID: AgentWorkspace] = [:]
    var isSettingsTabSelected: Bool { selectedTabID.flatMap { settingsTabs[$0] } != nil }
    var isAgentTabSelected: Bool { agentTab != nil }
    var showingTool: Bool { isSettingsTabSelected || isAgentTabSelected }
    var agentTab: AgentWorkspace? { selectedTabID.flatMap { agentTabs[$0] } }
    var settingsWorkspace: AgentWorkspace? { settingsNavigation.sourceAgent.flatMap { agentTabs[$0] } }
    var providerSelection: AgentProvider {
        get { settingsNavigation.provider }
        set { settingsNavigation.provider = newValue }
    }
    var settingsNavigation: SettingsNavigation {
        get { selectedTabID.flatMap { settingsTabs[$0] } ?? SettingsNavigation() }
        set { if let id = selectedTabID, settingsTabs[id] != nil { settingsTabs[id] = newValue } }
    }
    var settingsPage: InternalSettingsPage { settingsNavigation.page ?? .profile }
    @Published var addressText = ""
    @Published private(set) var localFiles: [TabID: LocalFileBrowser] = [:]
    @Published var showsPrivateFileSettings = false
    @Published var showsAgentApproval = false
    private let usesDesktopUI: Bool
    var isEditingAddress = false {
        didSet { if !isEditingAddress { syncAddress() } }
    }
    @Published var showProfileChooser = false
    @Published var showCreateProfile = false
    @Published var newTabEngineChoice: NewTabEngineChoice?
    @Published var pendingExternalOpen: PendingExternalOpen?
    @Published var pendingMediaPermission: EngineMediaPermissionRequest?
    @Published var activeWorkspaceEditor: WorkspaceEditorPresentation?
    @Published var alertMessage: String?
    @Published private(set) var automationEndpoint: String?
    @Published private(set) var automationTokenFile: String?
    @Published private(set) var mcpTokenFile: String?
    @Published private(set) var workspaceGrants: [WorkspaceGrant] = []
    @Published private(set) var workspaceAvailability: [WorkspaceID: Bool] = [:]
    @Published private(set) var workspaceEditorStatuses: [OpenVSCodeServerStatus] = []
    @Published private(set) var managedExtensions: [ManagedExtension] = []
    @Published private(set) var isBootstrapping = true

    let engineRegistry = EngineRegistry()
    private(set) var runtime: GargantuaRuntime?
    /// Session replacement is UI state: Core may publish the committed engine before this
    /// dictionary is swapped, so the surface itself must emit a second observation.
    @Published private var sessions: [TabID: any RenderingEngineSession] = [:]
    private var loadedURLs: [TabID: URL] = [:]
    private var initialNavigationRequests: [TabID: EngineNavigationRequest] = [:]
    private var sessionBridges: [TabID: BrowserSessionBridge] = [:]
    private var activeNavigationIDs: [TabID: UUID] = [:]
    private var lastFinishedNavigations: [TabID: EngineNavigation] = [:]
    private var engineEventTasks: [TabID: Task<Void, Never>] = [:]
    @Published private var pendingSwitches: [TabID: PendingEngineSwitch] = [:]
    private var engineSwitchOperationTabIDs: Set<TabID> = []
    // The old document can keep updating its title while the candidate loads.
    // Never turn those display-only callbacks into source navigation writes.
    private var deferredSwitchTitles: [TabID: (session: UUID, document: UUID, title: String)] = [:]
    private var runtimeEventsTask: Task<Void, Never>?
    private var serviceMonitor: Task<Void, Never>?
    private var recoveringService = false
    private var isShuttingDown = false
    private var openingPrivateTab = false
    private var privateReturnProfileID: ProfileID?
    private var activeEngineSwitchCount = 0
    private var engineSwitchDrainWaiters: [CheckedContinuation<Void, Never>] = []
    private var automationServer: LocalAutomationServer?
    private var automationInstanceID: UUID?
    private var automationDiscoveryURL: URL?
    private var networkService: NetworkService?
    private var sharedNetworkCache: SharedHTTPCache?
    private var profileProxies: [ProfileID: LoopbackHTTPProxy] = [:]
    private var proxyEndpoints: [ProfileID: LoopbackHTTPProxy.Endpoint] = [:]
    private var proxyCreationTasks: [ProfileID: ProxyCreation] = [:]
    private var dashboardBrokers: [ProfileID: DashboardBrokerLease] = [:]
    private var launcherPalette: (profile: ProfileID, colors: LauncherColors)?
    private var dashboardBrokerCreationTasks: [ProfileID: DashboardBrokerCreation] = [:]
    private var dashboardAssetMonitors: [ProfileID: DashboardAssetChangeMonitor] = [:]
    private var deletingProfileIDs: Set<ProfileID> = []
    private var pendingInternalDestination: GargantuaInternalDestination?
    private var deferredExternalOpenRequests: [(URL, ExternalOpenSource)] = []
    private var externalSelectionQueue: [PendingExternalOpen] = []
    private var externalRequestAwaitingProfileCreation: ExternalOpenRequest?
    private static let maximumDeferredExternalOpens = 32
    private static let maximumPendingExternalSelections = 32
    private static let externalSelectionLifetime: TimeInterval = 2 * 60
    private var activeMediaPermissionWaiter: MediaPermissionWaiter?
    private var mediaPermissionQueue: [MediaPermissionWaiter] = []
    private static let maximumPendingMediaPermissions = 8
    private static let mediaPermissionPromptTimeout: Duration = .seconds(30)
    private var sessionCreationTasks: [TabID: (UUID, Task<Void, Error>)] = [:]
    private var chromiumExtensionSynchronizationTasks: [ProfileID: ChromiumExtensionSynchronization] = [:]
    private var chromiumExtensionSynchronizationRevisions: [ProfileID: String] = [:]

    var profiles: [BrowserProfile] { snapshot.profiles }
    var activeProfile: BrowserProfile? { profiles.first { $0.id == activeProfileID } }
    var activeTabs: [BrowserTab] {
        var tabs = Dictionary(uniqueKeysWithValues: snapshot.tabs
            .filter { $0.profileID == activeProfileID }.map { ($0.id, $0) })
        let ordered = snapshot.windows.filter { $0.profileID == activeProfileID }
            .flatMap(\.tabIDs).compactMap { tabs.removeValue(forKey: $0) }
        return ordered + tabs.values.sorted { $0.createdAt < $1.createdAt }
    }
    var selectedTab: BrowserTab? { snapshot.tabs.first { $0.id == selectedTabID } }
    var selectedSession: (any RenderingEngineSession)? { selectedTabID.flatMap { session(for: $0) } }
    var selectedLocalURL: URL? { selectedTabID.flatMap { localFiles[$0]?.url } }
    var cancellableEngineSwitch: EngineSwitchPlan? {
        guard let selectedTabID, let pending = pendingSwitches[selectedTabID],
              pending.phase != .committing else { return nil }
        return pending.plan
    }
    var availableEngines: [EngineDescriptor] { engineRegistry.availableDescriptors }
    var selectedBookmark: Bookmark? {
        guard selectedLocalURL == nil, let tab = selectedTab, let url = tab.url else { return nil }
        return snapshot.bookmarks.first { $0.profileID == tab.profileID && $0.url == url }
    }

    init(usesDesktopUI: Bool = false) {
        self.usesDesktopUI = usesDesktopUI
        engineRegistry.register(WebKitEngineAdapter())
        engineRegistry.register(ChromiumEngineAdapter(finalizeAfterEventLoop: usesDesktopUI))
    }

    func finishDesktopShutdown() {
        (engineRegistry.adapter(for: .chromium) as? ChromiumEngineAdapter)?.finishShutdown()
    }

    deinit {
        serviceMonitor?.cancel()
        runtimeEventsTask?.cancel()
    }

    func bootstrap() async {
        guard runtime == nil else { return }
        do {
            let runtime = try await GargantuaRuntime.open(at: Self.applicationSupportRoot())
            let root = await runtime.applicationSupportRoot
            let cache = try SharedHTTPCache(
                root: root.appendingPathComponent("Network/HTTP", isDirectory: true)
            )
            sharedNetworkCache = cache
            networkService = NetworkService(cache: cache)
            try await runtime.ensureLocalOwnerAutomationGrant()
            self.runtime = runtime
            await runtime.setPageAutomation(self)
            await runtime.setProfileLifecycle(self)
            try await runtime.registerEngines(engineRegistry.availableDescriptors)
            snapshot = await runtime.snapshot()
            for profile in snapshot.profiles { try await ensureDashboard(for: profile) }
            snapshot = await runtime.snapshot()
            observeRuntime(runtime)
            try await startAutomationServer(runtime: runtime, root: root)
            monitorService(runtime)
            await startCloudSync(runtime, root: root)
            showProfileChooser = true
            let deferred = deferredExternalOpenRequests
            deferredExternalOpenRequests.removeAll()
            for (url, source) in deferred { await handleExternalURL(url, source: source) }
            if let destination = pendingInternalDestination {
                await navigateInternal(destination)
            }
        } catch {
            runtimeEventsTask?.cancel()
            runtimeEventsTask = nil
            await automationServer?.stop()
            automationServer = nil
            await stopAllDashboardBrokers()
            if let automationInstanceID {
                LocalAutomationDiscovery.remove(ifOwnedBy: automationInstanceID, from: automationDiscoveryURL)
                self.automationInstanceID = nil
                automationDiscoveryURL = nil
            }
            if let runtime {
                await runtime.setPageAutomation(nil)
                await runtime.setProfileLifecycle(nil)
                await runtime.shutdownWorkspaceServices()
            }
            runtime = nil
            sharedNetworkCache = nil
            networkService = nil
            alertMessage = "起動に失敗しました: \(error.localizedDescription)"
        }
        isBootstrapping = false
    }

    private func monitorService(_ runtime: GargantuaRuntime) {
        serviceMonitor = Task { [weak self] in
            var lastExit: ContinuousClock.Instant?
            while let generation = await runtime.waitForServiceExit() {
                guard !Task.isCancelled, let self, !self.isShuttingDown else { return }
                let now = ContinuousClock.now
                let retry = lastExit.map { now - $0 > .seconds(15) } ?? true
                lastExit = now
                guard await self.recoverService(runtime, generation: generation, retry: retry) else { return }
            }
        }
    }

    private func recoverService(_ runtime: GargantuaRuntime, generation: UUID, retry: Bool) async -> Bool {
        guard !recoveringService, !isShuttingDown else { return false }
        recoveringService = true
        isBootstrapping = true
        defer { isBootstrapping = false; recoveringService = false }
        let previous = activeProfile?.isEphemeral == true ? privateReturnProfileID : activeProfileID
        runtimeEventsTask?.cancel()
        runtimeEventsTask = nil
        pendingExternalOpen = nil
        externalSelectionQueue.removeAll()
        externalRequestAwaitingProfileCreation = nil
        privateReturnProfileID = nil
        activeProfileID = nil
        clearSelectedTabInUI()
        snapshot = .init()
        await releaseSessions()
        guard !Task.isCancelled, !isShuttingDown else { return false }
        guard retry else {
            alertMessage = "コアが続けて停止しました。ブラウザを再起動してください。"
            return false
        }
        do {
            snapshot = try await runtime.reconnect(after: generation, engines: engineRegistry.availableDescriptors)
            guard !Task.isCancelled, !isShuttingDown else { return false }
            recoveringService = false
            observeRuntime(runtime)
            if let previous, snapshot.profiles.contains(where: { $0.id == previous && !$0.isEphemeral }) {
                do { try await activateProfile(previous) }
                catch {
                    showProfileChooser = true
                    alertMessage = error.localizedDescription
                }
            } else {
                showProfileChooser = true
            }
            return true
        } catch {
            if !isShuttingDown { alertMessage = "コアへの再接続に失敗しました。\(error.localizedDescription)" }
            return false
        }
    }

    private func releaseSessions() async {
        newTabEngineChoice = nil
        showsPrivateFileSettings = false
        cancelMediaPermissionRequests { _ in true }
        localFiles.removeAll()
        loadedURLs.removeAll()
        initialNavigationRequests.removeAll()
        activeNavigationIDs.removeAll()
        lastFinishedNavigations.removeAll()
        for operation in chromiumExtensionSynchronizationTasks.values { operation.task.cancel() }
        chromiumExtensionSynchronizationTasks.removeAll()
        chromiumExtensionSynchronizationRevisions.removeAll()
        for task in engineEventTasks.values { task.cancel() }
        engineEventTasks.removeAll()
        let creations = Array(sessionCreationTasks.values.map(\.1))
        sessionCreationTasks.removeAll()
        for task in creations { task.cancel() }
        let proxyCreations = Array(proxyCreationTasks.values)
        proxyCreationTasks.removeAll()
        for creation in proxyCreations { creation.task.cancel() }
        let activeSessions = Array(sessions.values) + pendingSwitches.values.map(\.replacement)
        for pending in pendingSwitches.values { pending.timeout.cancel() }
        pendingSwitches.removeAll()
        deferredSwitchTitles.removeAll()
        sessions.removeAll()
        let channels = Array(sessionBridges.values)
        sessionBridges.removeAll()
        for channel in channels { await channel.close() }
        engineSwitchOperationTabIDs.removeAll()
        for session in activeSessions { await session.close() }
        await stopAllDashboardBrokers()
        for creation in proxyCreations {
            if let (proxy, _) = try? await creation.task.value { await proxy.stop() }
        }
        for task in creations { _ = try? await task.value }
        await waitForEngineSwitchDrain()
        let proxies = Array(profileProxies.values)
        profileProxies.removeAll()
        proxyEndpoints.removeAll()
        for proxy in proxies { await proxy.stop() }
    }

    func shutdown() async {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        cloud?.suspend()
        runtimeEventsTask?.cancel()
        runtimeEventsTask = nil
        serviceMonitor?.cancel()
        await serviceMonitor?.value
        serviceMonitor = nil
        await releaseSessions()
        activeWorkspaceEditor = nil
        await runtime?.shutdownWorkspaceServices()
        await automationServer?.stop()
        automationServer = nil
        if let automationInstanceID {
            LocalAutomationDiscovery.remove(ifOwnedBy: automationInstanceID, from: automationDiscoveryURL)
            self.automationInstanceID = nil
            automationDiscoveryURL = nil
        }
        // Never run delayed application work after CEF has unloaded.
        await engineRegistry.shutdownAll()
    }

    @discardableResult
    func addProfile(name: String, engineID: RenderingEngineID) async throws -> BrowserProfile {
        guard let runtime else { throw GargantuaRuntimeError.unavailable("プロフィールを追加できません。") }
        try requireDashboardEngine(engineID)
        let profile = try await runtime.createProfile(name: name, preferredEngine: engineID)
        try await ensureDashboard(for: profile)
        snapshot = await runtime.snapshot()
        return profile
    }

    func createProfile(name: String, engineID: RenderingEngineID) async {
        guard let runtime else { return }
        do {
            let profile = try await addProfile(name: name, engineID: engineID)
            showCreateProfile = false
            try await activateProfile(profile.id)
            if let request = externalRequestAwaitingProfileCreation {
                externalRequestAwaitingProfileCreation = nil
                let tab = try await runtime.completeExternalOpen(
                    request: request,
                    profileID: profile.id,
                    engineID: engineID
                )
                activeProfileID = tab.profileID
                selectBrowserTabInUI(tab.id)
                initialNavigationRequests[tab.id] = .init(
                    url: request.url,
                    transition: .external,
                    historyPolicy: .record
                )
                try await ensureSession(for: tab.id)
            }
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func newPrivateTab() async {
        guard !openingPrivateTab, let runtime, !isShuttingDown else { return }
        openingPrivateTab = true
        defer { openingPrivateTab = false }
        if let current = activeProfile, !current.isEphemeral {
            privateReturnProfileID = current.id
        }
        var created: ProfileID?
        do {
            if let group = (await runtime.snapshot()).profiles.first(where: \.isEphemeral) {
                if activeProfileID != group.id { try await activateProfile(group.id) }
                await newTab()
            } else {
                let profile = try await runtime.createProfile(
                    name: "プライベート", preferredEngine: activeProfile?.preferredEngine ?? .webkit,
                    isEphemeral: true
                )
                created = profile.id
                try await activateProfile(profile.id)
            }
            NotificationCenter.default.post(name: .focusGargantuaAddress, object: nil)
        } catch {
            if let created { try? await runtime.deleteProfile(created) }
            alertMessage = error.localizedDescription
        }
    }

    // Offer a fresh dashboard only. Never replay an unavailable tab's URL
    // or silently migrate the user's preferred browser or site data.
    private func offerNewTabEngines(for profile: BrowserProfile) -> Bool {
        guard !profile.isEphemeral else { return false }
        let candidates = availableEngines.filter {
            $0.capabilities.isSuperset(of: [.dashboardRendering, .dashboardAPI, .persistentProfileStorage])
        }
        guard !candidates.isEmpty, !candidates.contains(where: { $0.id == profile.preferredEngine }) else {
            return false
        }
        let adapter = engineRegistry.adapter(for: profile.preferredEngine)
        newTabEngineChoice = .init(
            profileID: profile.id, profileName: profile.name, preferred: profile.preferredEngine,
            reason: adapter?.unavailabilityReason ?? "標準ブラウザでダッシュボードを開けません。",
            candidates: candidates
        )
        return true
    }

    func chooseNewTabEngine(_ engineID: RenderingEngineID, for choice: NewTabEngineChoice) async {
        guard newTabEngineChoice?.id == choice.id,
              choice.candidates.contains(where: { $0.id == engineID }) else { return }
        newTabEngineChoice = nil
        do {
            try await activateProfile(choice.profileID, newTabEngine: engineID, preferred: choice.preferred)
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func activateProfile(_ profileID: ProfileID, offerIfUnavailable: Bool = false) async throws {
        try await activateProfile(profileID, newTabEngine: nil, preferred: nil, offerIfUnavailable: offerIfUnavailable)
    }

    private func activateProfile(
        _ profileID: ProfileID, newTabEngine: RenderingEngineID?, preferred: RenderingEngineID?,
        offerIfUnavailable: Bool = false
    ) async throws {
        guard let runtime else { return }
        let liveSnapshot = await runtime.snapshot()
        guard let profile = liveSnapshot.profiles.first(where: { $0.id == profileID }) else {
            throw BrowserCoreError.missingProfile(profileID)
        }
        if let preferred, profile.preferredEngine != preferred || profile.isEphemeral {
            throw GargantuaRuntimeError.unavailable("プロフィールが変更されました。もう一度選択してください。")
        }
        let existingSelected = liveSnapshot.windows
            .filter({ $0.profileID == profileID })
            .sorted(by: { $0.updatedAt < $1.updatedAt })
            .last?.selectedTabID
        let profileTabs = liveSnapshot.tabs
            .filter { $0.profileID == profileID }
            .sorted(by: { $0.createdAt < $1.createdAt })
        let restorableSelectedTabID = existingSelected.flatMap { selectedTabID in
            profileTabs.first(where: { $0.id == selectedTabID && canRestoreSession(for: $0) })?.id
        }
        let fallbackTabID = profileTabs.last(where: canRestoreSession(for:))?.id
        let targetTabID: TabID
        var createdTabID: TabID?
        if let existing = restorableSelectedTabID ?? fallbackTabID, newTabEngine == nil {
            targetTabID = existing
        } else {
            if offerIfUnavailable && offerNewTabEngines(for: profile) { return }
            let engine = newTabEngine ?? profile.preferredEngine
            if !profile.isEphemeral { try requireDashboardEngine(engine) }
            let tab = try await runtime.openTab(
                profileID: profileID,
                url: profile.isEphemeral ? nil : dashboardURL(profileID),
                engineID: engine
            )
            targetTabID = tab.id
            createdTabID = tab.id
        }
        do {
            try await prepareSelection(targetTabID)
            try await runtime.selectTab(targetTabID)
        } catch {
            if let createdTabID {
                await sessionBridges.removeValue(forKey: createdTabID)?.close()
                if let session = sessions.removeValue(forKey: createdTabID) { await session.close() }
                try? await runtime.closeTab(createdTabID)
                snapshot = await runtime.snapshot()
            }
            throw error
        }
        snapshot = await runtime.snapshot()
        activeProfileID = profileID
        selectBrowserTabInUI(targetTabID)
        showProfileChooser = false
        syncAddress()
        await refreshProfileIntegrations()
        if pendingInternalDestination == .dashboard && !profile.isEphemeral {
            await navigateInternal(.dashboard)
        }
    }

    private func canRestoreSession(for tab: BrowserTab) -> Bool {
        guard let adapter = engineRegistry.adapter(for: tab.engineID), adapter.isAvailable else {
            return false
        }
        guard tab.url?.scheme?.lowercased() == "gargantua-dashboard" else { return true }
        let capabilities = adapter.descriptor.capabilities
        return capabilities.contains(.dashboardRendering) && capabilities.contains(.dashboardAPI)
    }

    func reorderTab(_ id: TabID, before destination: TabID?, expectedOrder: [TabID]) async {
        guard let runtime,
              let owner = snapshot.windows.first(where: { $0.profileID == activeProfileID && $0.tabIDs.contains(id) }),
              owner.tabIDs == expectedOrder else { return }
        do {
            try await runtime.reorderTab(id, before: destination, expectedOrder: expectedOrder)
            snapshot = await runtime.snapshot()
        } catch { alertMessage = error.localizedDescription }
    }

    private func prepareSelection(_ id: TabID) async throws {
        if settingsTabs[id] == nil && agentTabs[id] == nil { try await ensureSession(for: id) }
    }

    func selectTab(_ tabID: TabID) async {
        guard let runtime else { return }
        do {
            try await prepareSelection(tabID)
            try await runtime.selectTab(tabID)
            selectBrowserTabInUI(tabID)
            syncAddress()
        } catch { alertMessage = error.localizedDescription }
    }

    func newTab() async {
        guard let runtime, let profileID = activeProfileID else {
            showProfileChooser = true
            return
        }
        do {
            guard let profile = (await runtime.snapshot()).profiles.first(where: { $0.id == profileID }) else {
                throw BrowserCoreError.missingProfile(profileID)
            }
            if offerNewTabEngines(for: profile) { return }
            if !profile.isEphemeral { try requireDashboardEngine(profile.preferredEngine) }
            let tab = try await runtime.openTab(
                profileID: profileID,
                url: profile.isEphemeral ? nil : dashboardURL(profileID),
                engineID: profile.preferredEngine
            )
            do {
                try await ensureSession(for: tab.id)
            } catch {
                try? await runtime.closeTab(tab.id)
                snapshot = await runtime.snapshot()
                throw error
            }
            selectBrowserTabInUI(tab.id)
            syncAddress()
        } catch { alertMessage = error.localizedDescription }
    }

    private var tabOpeners: [TabID: TabID] = [:]

    private func newInternalTab(in profile: BrowserProfile) async -> TabID? {
        guard let runtime else { return nil }
        do {
            let opener = selectedTabID
            let tab = try await runtime.openTab(profileID: profile.id, url: nil, engineID: profile.preferredEngine)
            snapshot = await runtime.snapshot()
            guard activeProfileID == profile.id, activeTabs.contains(where: { $0.id == tab.id }) else {
                try? await runtime.closeTab(tab.id)
                return nil
            }
            tabOpeners[tab.id] = opener
            selectBrowserTabInUI(tab.id)
            return tab.id
        } catch {
            alertMessage = error.localizedDescription
            return nil
        }
    }

    func openAgentTab(provider: AgentProvider? = nil, inCurrentTab: Bool = false) async {
        guard let profile = activeProfile, !profile.isEphemeral, let cloud else {
            alertMessage = "エージェントは通常のプロフィールで利用できます。"
            return
        }
        let target = inCurrentTab ? selectedTabID : await newInternalTab(in: profile)
        guard let id = target else { return }
        if agentTabs[id] == nil {
            settingsTabs.removeValue(forKey: id)
            localFiles.removeValue(forKey: id)
            agentTabs[id] = AgentWorkspace(profile: profile.id, sync: cloud)
        }
        if let provider { agentTabs[id]?.selectProvider(provider) }
        showProfileChooser = false
        syncAddress()
    }

    func openSettingsTab(page: InternalSettingsPage? = nil, inCurrentTab: Bool = false) async {
        guard let profile = activeProfile else { showProfileChooser = true; return }
        if profile.isEphemeral {
            guard page == nil || page == .files else { showProfileChooser = true; return }
            guard usesDesktopUI else {
                if selectedLocalURL != nil { showsPrivateFileSettings = true }
                else { showProfileChooser = true }
                return
            }
        }
        let source = isAgentTabSelected ? selectedTabID : nil
        let provider = agentTab?.provider ?? .codex
        let destination = !usesDesktopUI && selectedLocalURL != nil && page == nil ? .files : page
        let reuse = inCurrentTab || (page != nil && isSettingsTabSelected)
        let target = reuse ? selectedTabID : await newInternalTab(in: profile)
        guard let id = target else { return }
        if settingsTabs[id] == nil {
            agentTabs.removeValue(forKey: id)
            localFiles.removeValue(forKey: id)
            var navigation = SettingsNavigation()
            navigation.sourceAgent = source
            navigation.provider = provider
            settingsTabs[id] = navigation
        }
        if !profile.isEphemeral { settingsNavigation.visit(destination) }
        showsAgentApproval = false
        showProfileChooser = false
        syncAddress()
    }

    private func clearInternalContent(_ id: TabID) {
        tabOpeners.removeValue(forKey: id)
        settingsTabs.removeValue(forKey: id)
        agentTabs.removeValue(forKey: id)
    }

    func selectSettingsPage(_ page: InternalSettingsPage?) {
        guard isSettingsTabSelected, activeProfile?.isEphemeral == false,
              settingsNavigation.page != page else { return }
        settingsNavigation.visit(page)
        syncAddress()
    }

    func closeTab(_ tabID: TabID) async {
        guard let runtime else { return }
        guard pendingSwitches[tabID]?.phase != .committing,
              !engineSwitchOperationTabIDs.contains(tabID) else {
            alertMessage = "ブラウザ切替の確定中です。完了後にタブを閉じてください。"
            return
        }
        do {
            let live = await runtime.snapshot()
            guard let tab = live.tabs.first(where: { $0.id == tabID }) else { return }
            let wasPrivate = live.profiles.contains { $0.id == tab.profileID && $0.isEphemeral }
            let opener = tabOpeners[tabID]
            let tabOrderBeforeClose = activeTabs.map(\.id)
            if selectedTabID == tabID { showsPrivateFileSettings = false }
            localFiles.removeValue(forKey: tabID)
            var releasedDashboardProfileID: ProfileID?
            cancelMediaPermissionRequests { $0.tabID == tabID }
            await discardEngineSwitch(tabID)
            await sessionBridges.removeValue(forKey: tabID)?.close()
            if let session = sessions.removeValue(forKey: tabID) {
                if session.configuration.dashboard != nil {
                    releasedDashboardProfileID = session.configuration.profileID
                }
                await session.close()
            }
            loadedURLs.removeValue(forKey: tabID)
            initialNavigationRequests.removeValue(forKey: tabID)
            activeNavigationIDs.removeValue(forKey: tabID)
            lastFinishedNavigations.removeValue(forKey: tabID)
            engineEventTasks.removeValue(forKey: tabID)?.cancel()
            try await runtime.closeTab(tabID)
            clearInternalContent(tabID)
            if let releasedDashboardProfileID {
                await stopDashboardBrokerIfUnused(for: releasedDashboardProfileID)
            }
            snapshot = await runtime.snapshot()
            if wasPrivate, !snapshot.tabs.contains(where: { $0.profileID == tab.profileID }),
               snapshot.profiles.contains(where: { $0.id == tab.profileID }) {
                let wasActive = activeProfileID == tab.profileID
                try await runtime.deleteProfile(tab.profileID)
                let previous = privateReturnProfileID
                privateReturnProfileID = nil
                snapshot = await runtime.snapshot()
                if wasActive, let previous, snapshot.profiles.contains(where: { $0.id == previous }) {
                    try await activateProfile(previous)
                }
                return
            }
            guard activeProfileID == tab.profileID else { return }
            let remaining = activeTabs.filter { $0.id != tabID }
            if selectedTabID == tabID {
                if let fallbackTabID = remaining.first(where: { $0.id == opener })?.id ?? remaining.last?.id {
                    selectBrowserTabInUI(fallbackTabID, orderedTabIDs: tabOrderBeforeClose)
                    try await prepareSelection(fallbackTabID)
                    try await runtime.selectTab(fallbackTabID)
                    syncAddress()
                } else {
                    selectedTabID = nil
                }
            }
            if remaining.isEmpty { await newTab() }
        } catch { alertMessage = error.localizedDescription }
    }

    func navigateAddress(_ input: String? = nil) async {
        let normalizedAddress = (input ?? addressText).trimmingCharacters(in: .whitespacesAndNewlines)
        if let candidate = URL(string: normalizedAddress),
           candidate.scheme?.lowercased() == GargantuaInternalURL.scheme {
            guard let destination = GargantuaInternalURL.destination(for: candidate) else {
                alertMessage = "Gargantua内のURLが正しくありません。"
                return
            }
            await navigateInternal(destination)
            return
        }
        guard let tab = selectedTab else { return }
        guard let destination = try? await runtime?.core.resolveNativeAddress(normalizedAddress) else {
            alertMessage = "URL、ローカルパス、または検索語を確認してください。"
            return
        }
        guard tab.id == selectedTabID else { return }
        guard pendingSwitches[tab.id] == nil,
              !engineSwitchOperationTabIDs.contains(tab.id) else {
            alertMessage = "ブラウザ切替の完了後に移動してください。"
            return
        }
        switch destination {
        case let .localPath(path):
            let browser = localFiles[tab.id] ?? LocalFileBrowser()
            await openLocalItem(browser.resolve(path), in: tab.id)
        case let .url(url):
            do {
                try await navigate(url, from: tab, transition: .typed)
            } catch { alertMessage = error.localizedDescription }
        }
    }

    /// Only the native picker starts a new folder tab. The URL stays in
    /// LocalFileBrowser, outside the core's persisted URLs and history.
    func openDirectoryTab(_ url: URL) async {
        guard url.isFileURL, url.host?.isEmpty != false, let runtime,
              let source = selectedTab, activeProfileID == source.profileID else { return }
        let sourceTool = (isAgentTabSelected, isSettingsTabSelected)
        do {
            let tab = try await runtime.openTab(profileID: source.profileID, url: nil, engineID: source.engineID)
            do {
                try await ensureSession(for: tab.id)
            } catch {
                try? await closeReplacedTab(tab.id)
                throw error
            }
            let current = await runtime.snapshot()
            guard activeProfileID == source.profileID, selectedTabID == source.id,
                  sourceTool == (isAgentTabSelected, isSettingsTabSelected) else {
                try await closeReplacedTab(tab.id)
                return
            }
            snapshot = current
            selectBrowserTabInUI(tab.id)
            await openLocalItem(url, in: tab.id)
        } catch { alertMessage = error.localizedDescription }
    }

    func openLocalItem(_ url: URL, in tabID: TabID) async {
        guard url.isFileURL, url.host?.isEmpty != false, selectedTab?.id == tabID,
              pendingSwitches[tabID] == nil, !engineSwitchOperationTabIDs.contains(tabID) else { return }
        var browser = localFiles[tabID] ?? LocalFileBrowser()
        browser.visit(url)
        clearInternalContent(tabID)
        selectBrowserTabInUI(tabID)
        await showLocalFiles(browser, in: tabID)
    }

    func goToParentFolder() async {
        guard !showingTool, let id = selectedTabID, let parent = localFiles[id]?.parent else { return }
        await openLocalItem(parent, in: id)
    }

    private func showLocalFiles(_ browser: LocalFileBrowser, in tabID: TabID) async {
        localFiles[tabID] = browser
        syncAddress()
        guard let url = browser.url else { return }
        cancelMediaPermissionRequests { $0.tabID == tabID }
        let content = await LocalFileBrowser.load(url)
        // A slower folder must not replace a subsequent page or resurrect a closed tab.
        guard localFiles[tabID]?.revision == browser.revision else { return }
        localFiles[tabID]?.content = content
    }

    private func navigateInternal(_ destination: GargantuaInternalDestination) async {
        switch destination {
        case .agents:
            await openAgentTab(inCurrentTab: true)
        case .settingsHome:
            pendingInternalDestination = nil
            await openSettingsTab(page: usesDesktopUI ? nil : .profile, inCurrentTab: true)
        case let .settings(page):
            pendingInternalDestination = nil
            await openSettingsTab(page: page, inCurrentTab: true)

        case .dashboard:
            guard runtime != nil else {
                pendingInternalDestination = .dashboard
                return
            }
            guard let tab = selectedTab, activeProfile?.isEphemeral != true else {
                pendingInternalDestination = .dashboard
                showProfileChooser = true
                return
            }
            guard pendingSwitches[tab.id] == nil,
                  !engineSwitchOperationTabIDs.contains(tab.id) else {
                alertMessage = "ブラウザ切替の完了後に移動してください。"
                return
            }
            pendingInternalDestination = nil
            if tab.url?.scheme?.lowercased() == "gargantua-dashboard" {
                localFiles.removeValue(forKey: tab.id)
                clearInternalContent(tab.id)
                selectBrowserTabInUI(tab.id)
                syncAddress()
                return
            }
            do {
                try await navigate(
                    dashboardURL(tab.profileID),
                    from: tab,
                    transition: .typed,
                    honorsURLRules: false
                )
            } catch {
                alertMessage = error.localizedDescription
            }
        }
    }

    private func navigate(
        _ url: URL,
        from tab: BrowserTab,
        transition: HistoryTransition,
        honorsURLRules: Bool = true
    ) async throws {
        guard let runtime else { return }
        let targetProfileID: ProfileID
        let ruledEngineID: RenderingEngineID?
        if honorsURLRules {
            let decision = await runtime.resolveAddressNavigation(url: url, currentProfileID: tab.profileID)
            switch decision {
            case let .resolved(profileID, engineID, _):
                targetProfileID = profileID
                ruledEngineID = engineID
            case .conflictingRules:
                throw GargantuaRuntimeError.unavailable(
                    "同じ優先度のURLルールが競合しています。設定で使用するプロフィールとブラウザを一意にしてください。"
                )
            }
        } else {
            targetProfileID = tab.profileID
            ruledEngineID = tab.engineID
        }
        guard let targetProfile = (await runtime.snapshot()).profiles.first(where: { $0.id == targetProfileID }) else {
            throw BrowserCoreError.missingProfile(targetProfileID)
        }
        let targetEngineID = try await runtime.core.resolveEngine(
            ruledEngineID: ruledEngineID,
            currentProfileID: tab.profileID,
            currentEngineID: tab.engineID,
            targetProfileID: targetProfileID,
            targetPreferredEngineID: targetProfile.preferredEngine
        )
        guard let adapter = engineRegistry.adapter(for: targetEngineID), adapter.isAvailable else {
            throw RenderingEngineError.unavailable(
                engineRegistry.adapter(for: targetEngineID)?.unavailabilityReason ?? "Engine unavailable"
            )
        }
        let request = EngineNavigationRequest(
            url: url,
            transition: transition,
            historyPolicy: .record,
            replaySafety: .safeGET
        )
        if targetProfileID == tab.profileID, targetEngineID == tab.engineID {
            try await navigateInTab(tab, request: request)
            clearInternalContent(tab.id)
            localFiles.removeValue(forKey: tab.id)
            if selectedTabID == tab.id, !isEditingAddress { syncAddress() }
            return
        }
        guard !(await runtime.hasActiveDownload(tabID: tab.id)) else {
            throw GargantuaRuntimeError.unavailable(
                "Finish or cancel the active download before routing this tab to another engine"
            )
        }

        let previousProfileID = activeProfileID
        let previousSelectedTabID = selectedTabID
        let replacement = try await runtime.openTab(
            profileID: targetProfileID,
            url: url,
            engineID: targetEngineID
        )
        initialNavigationRequests[replacement.id] = request
        activeProfileID = targetProfileID
        selectBrowserTabInUI(replacement.id)
        do {
            try await ensureSession(for: replacement.id)
        } catch {
            initialNavigationRequests.removeValue(forKey: replacement.id)
            await sessionBridges.removeValue(forKey: replacement.id)?.close()
            if let failedSession = sessions.removeValue(forKey: replacement.id) {
                await failedSession.close()
            }
            try? await runtime.closeTab(replacement.id)
            activeProfileID = previousProfileID
            if let previousSelectedTabID {
                selectBrowserTabInUI(previousSelectedTabID)
            } else {
                clearSelectedTabInUI()
            }
            snapshot = await runtime.snapshot()
            syncAddress()
            throw error
        }
        if targetProfileID == tab.profileID {
            if let order = (await runtime.snapshot()).windows.first(where: { $0.id == tab.windowID })?.tabIDs,
               order.contains(replacement.id), order.contains(tab.id) {
                try? await runtime.reorderTab(replacement.id, before: tab.id, expectedOrder: order)
            }
            try await closeReplacedTab(tab.id)
        }
    }

    private func navigateInTab(_ tab: BrowserTab, request: EngineNavigationRequest) async throws {
        try await ensureSession(for: tab.id)
        guard let source = sessions[tab.id], let runtime else { throw RenderingEngineError.sessionClosed }
        let dashboard = request.url.scheme?.lowercased() == "gargantua-dashboard"
        if (source.configuration.dashboard != nil) == dashboard {
            try await source.navigate(request)
            return
        }

        // The launcher and the web require separate engine surfaces. Keep the tab, its
        // position and the core session binding while replacing the privileged surface.
        guard !(await runtime.hasActiveDownload(tabID: tab.id)) else {
            throw GargantuaRuntimeError.unavailable("ダウンロードの完了後に移動してください。")
        }
        var destination = tab
        destination.url = request.url
        let replacement = try await makeSession(for: destination, engineID: tab.engineID)
        guard sessions[tab.id]?.sessionID == source.sessionID, pendingSwitches[tab.id] == nil,
              !engineSwitchOperationTabIDs.contains(tab.id), sessionBridges[tab.id] != nil else {
            await replacement.close()
            throw RenderingEngineError.sessionClosed
        }
        replacement.eventHandler = eventHandler(tabID: tab.id, sessionID: replacement.sessionID, pendingPlanID: nil)
        sessions[tab.id] = replacement
        (replacement as? any DashboardAPIEngineSession)?.isDashboardAPIEnabled = dashboard
        do {
            try await replacement.navigate(request)
        } catch {
            if sessions[tab.id]?.sessionID == replacement.sessionID { sessions[tab.id] = source }
            await replacement.close()
            await stopDashboardBrokerIfUnused(for: tab.profileID)
            throw error
        }
        cancelMediaPermissionRequests { $0.tabID == tab.id && $0.sessionID == source.sessionID }
        (source as? any DashboardAPIEngineSession)?.isDashboardAPIEnabled = false
        await source.close()
        if !dashboard { await stopDashboardBrokerIfUnused(for: tab.profileID) }
    }

    /// Closes a source tab after a routed replacement is already live. It deliberately avoids the
    /// user-close fallback that creates a dashboard based on a possibly stale published snapshot.
    private func closeReplacedTab(_ tabID: TabID) async throws {
        guard let runtime else { return }
        guard pendingSwitches[tabID]?.phase != .committing,
              !engineSwitchOperationTabIDs.contains(tabID) else {
            throw GargantuaRuntimeError.unavailable("Engine-switch commit is in progress")
        }
        cancelMediaPermissionRequests { $0.tabID == tabID }
        localFiles.removeValue(forKey: tabID)
        await discardEngineSwitch(tabID)
        var releasedDashboardProfileID: ProfileID?
        await sessionBridges.removeValue(forKey: tabID)?.close()
        if let session = sessions.removeValue(forKey: tabID) {
            if session.configuration.dashboard != nil {
                releasedDashboardProfileID = session.configuration.profileID
            }
            await session.close()
        }
        loadedURLs.removeValue(forKey: tabID)
        initialNavigationRequests.removeValue(forKey: tabID)
        activeNavigationIDs.removeValue(forKey: tabID)
        lastFinishedNavigations.removeValue(forKey: tabID)
        engineEventTasks.removeValue(forKey: tabID)?.cancel()
        try await runtime.closeTab(tabID)
        clearInternalContent(tabID)
        snapshot = await runtime.snapshot()
        if let releasedDashboardProfileID {
            await stopDashboardBrokerIfUnused(for: releasedDashboardProfileID)
        }
    }

    func reload() async {
        if let id = selectedTabID, var browser = localFiles[id], browser.url != nil {
            browser.reload()
            await showLocalFiles(browser, in: id)
            return
        }
        do { try await selectedSession?.reload() }
        catch { alertMessage = error.localizedDescription }
    }

    func goBack() async {
        if isSettingsTabSelected {
            settingsNavigation.back()
            syncAddress()
            return
        }
        if let id = selectedTabID, var browser = localFiles[id], browser.url != nil {
            browser.back()
            await showLocalFiles(browser, in: id)
            return
        }
        if let id = selectedTabID { localFiles.removeValue(forKey: id) }
        do { try await selectedSession?.goBack() }
        catch { alertMessage = error.localizedDescription }
    }

    func goForward() async {
        if isSettingsTabSelected {
            settingsNavigation.forward()
            syncAddress()
            return
        }
        if let id = selectedTabID, var browser = localFiles[id], browser.canGoForward {
            browser.forward()
            await showLocalFiles(browser, in: id)
            return
        }
        do { try await selectedSession?.goForward() }
        catch { alertMessage = error.localizedDescription }
    }

    func toggleBookmark() async {
        guard selectedLocalURL == nil, let runtime, let tab = selectedTab, let url = tab.url,
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        do {
            if let existing = selectedBookmark {
                try await runtime.deleteBookmark(existing.id)
            } else {
                _ = try await runtime.addBookmark(
                    profileID: tab.profileID,
                    url: url,
                    title: tab.title
                )
            }
        } catch { alertMessage = error.localizedDescription }
    }

    func deleteBookmark(_ id: BookmarkID) async {
        do { try await runtime?.deleteBookmark(id) }
        catch { alertMessage = error.localizedDescription }
    }

    @discardableResult
    func createBookmarkItem(
        title: String,
        urlText: String?,
        parentID: BookmarkID?,
        root: BookmarkRoot
    ) async -> Bool {
        guard let runtime, let profileID = activeProfileID else { return false }
        do {
            let url = try urlText.map(Self.bookmarkURL(from:))
            _ = try await runtime.createBookmark(
                profileID: profileID,
                title: title,
                url: url,
                parentID: parentID,
                root: root
            )
            return true
        } catch {
            alertMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func updateBookmarkItem(
        _ id: BookmarkID,
        title: String,
        urlText: String?,
        parentID: BookmarkID?,
        root: BookmarkRoot
    ) async -> Bool {
        guard let runtime else { return false }
        do {
            try await runtime.updateBookmark(
                id,
                title: title,
                url: try urlText.map(Self.bookmarkURL(from:)),
                parentID: parentID,
                root: root
            )
            return true
        } catch {
            alertMessage = error.localizedDescription
            return false
        }
    }

    func moveBookmark(_ id: BookmarkID, by offset: Int) async {
        do { try await runtime?.moveBookmark(id, by: offset) }
        catch { alertMessage = error.localizedDescription }
    }

    func clearHistory() async {
        guard let profileID = activeProfileID else { return }
        do { try await runtime?.clearHistory(profileID: profileID) }
        catch { alertMessage = error.localizedDescription }
    }

    private static func bookmarkURL(from text: String) throws -> URL {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: normalized),
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              url.host != nil else {
            throw GargantuaRuntimeError.unavailable("有効な http または https のURLを入力してください。")
        }
        return url
    }

    private func resumeSourceTitle(_ tabID: TabID) {
        guard pendingSwitches[tabID] == nil, !engineSwitchOperationTabIDs.contains(tabID),
              let update = deferredSwitchTitles.removeValue(forKey: tabID),
              let source = sessions[tabID], source.sessionID == update.session else { return }
        // Rejoin this tab's ordered queue. A subsequent navigation, close or
        // replacement invalidates the original document before the write.
        source.eventHandler?(.titleChanged(update.title, navigationID: update.document))
    }

    // Remove the candidate before suspending. Queued engine events and an
    // old timer must never cancel a more recent switch for this tab.
    private func discardEngineSwitch(_ tabID: TabID, expired: Bool = false) async {
        guard let pending = pendingSwitches.removeValue(forKey: tabID) else { return }
        if !expired { pending.timeout.cancel() }
        resumeSourceTitle(tabID)
        pending.replacement.eventHandler = nil
        (pending.replacement as? any DashboardAPIEngineSession)?.isDashboardAPIEnabled = false
        let owner = runtime
        await pending.replacement.close()
        await owner?.cancelEngineSwitch(pending.plan)
    }

    func cancelEngineSwitch(_ plan: EngineSwitchPlan) async {
        guard let pending = pendingSwitches[plan.tabID], pending.plan.id == plan.id,
              pending.phase != .committing else { return }
        await discardEngineSwitch(plan.tabID)
    }

    func switchEngine(to target: RenderingEngineID, timeout: Duration = .seconds(30)) async {
        guard !isShuttingDown, selectedLocalURL == nil, let runtime, let tab = selectedTab,
              !deletingProfileIDs.contains(tab.profileID), target != tab.engineID else { return }
        guard !(await runtime.hasActiveDownload(tabID: tab.id)) else {
            alertMessage = "ダウンロード中はブラウザを切り替えられません。完了またはキャンセル後に再試行してください。"
            return
        }
        guard let scheme = tab.url?.scheme?.lowercased(),
              ["http", "https", "gargantua-dashboard"].contains(scheme) else {
            alertMessage = "このページではブラウザを切り替えられません。"
            return
        }
        guard pendingSwitches[tab.id] == nil,
              !engineSwitchOperationTabIDs.contains(tab.id) else {
            alertMessage = "このタブではブラウザ切替がすでに進行中です。"
            return
        }
        guard let adapter = engineRegistry.adapter(for: target), adapter.isAvailable else {
            alertMessage = engineRegistry.adapter(for: target)?.unavailabilityReason ?? "Engine unavailable"
            return
        }
        if scheme == "gargantua-dashboard" {
            let capabilities = adapter.descriptor.capabilities
            guard capabilities.contains(.dashboardRendering), capabilities.contains(.dashboardAPI) else {
                alertMessage = "選択したブラウザはダッシュボードまたは権限機能に対応していません。"
                return
            }
        }
        engineSwitchOperationTabIDs.insert(tab.id)
        activeEngineSwitchCount += 1
        defer {
            engineSwitchOperationTabIDs.remove(tab.id)
            resumeSourceTitle(tab.id)
            activeEngineSwitchCount = max(0, activeEngineSwitchCount - 1)
            if activeEngineSwitchCount == 0 {
                let waiters = engineSwitchDrainWaiters
                engineSwitchDrainWaiters.removeAll()
                for waiter in waiters { waiter.resume() }
            }
        }
        var plan: EngineSwitchPlan?
        var replacement: (any RenderingEngineSession)?
        do {
            let source = sessions[tab.id]?.sessionID
            // Drain writes already in flight before sampling the revision. Later
            // engine events remain ordered and can invalidate this plan.
            await engineEventTasks[tab.id]?.value
            guard !isShuttingDown, !recoveringService, !Task.isCancelled, let source,
                  sessions[tab.id]?.sessionID == source,
                  let current = await runtime.core.tab(id: tab.id), current.engineID == tab.engineID,
                  current.url == tab.url, current.profileID == tab.profileID,
                  activeNavigationIDs[tab.id] == nil else {
                throw GargantuaRuntimeError.unavailable("元のページの読み込みが完了してから、もう一度お試しください。")
            }
            let sharedResources = await sharedNetworkCache?.references(
                partition: tab.profileID.description
            ) ?? []
            let createdPlan = try await runtime.prepareEngineSwitch(
                tabID: tab.id, to: target, expectedRevision: current.revision, sharedResources: sharedResources
            )
            plan = createdPlan
            let session = try await makeSession(for: current, engineID: target)
            replacement = session
            guard !isShuttingDown, !recoveringService, !deletingProfileIDs.contains(tab.profileID),
                  !Task.isCancelled, sessions[tab.id]?.sessionID == source,
                  activeNavigationIDs[tab.id] == nil else { throw CancellationError() }
            let request = EngineNavigationRequest(url: createdPlan.url, transition: .external, historyPolicy: .suppress)
            let deadline = ContinuousClock.now.advanced(by: timeout)
            let timer = Task { @MainActor [weak self, tabID = tab.id, planID = createdPlan.id] in
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard let self, let current = self.pendingSwitches[tabID],
                      current.plan.id == planID, current.phase != .committing else { return }
                await self.discardEngineSwitch(tabID, expired: true)
                guard !self.isShuttingDown, !self.recoveringService,
                      self.selectedTabID == tabID, self.pendingSwitches[tabID] == nil else { return }
                self.alertMessage = "切替先の読み込みが時間内に完了しなかったため、元のページを保持しました。"
            }
            pendingSwitches[tab.id] = PendingEngineSwitch(
                plan: createdPlan, replacement: session, documentID: request.id, deadline: deadline, timeout: timer
            )
            session.eventHandler = eventHandler(
                tabID: tab.id,
                sessionID: session.sessionID,
                pendingPlanID: createdPlan.id
            )
            try await session.navigate(request)
        } catch {
            if let plan, pendingSwitches[tab.id]?.plan.id == plan.id {
                await discardEngineSwitch(tab.id)
            } else {
                if let replacement { await replacement.close() }
                if let plan { await runtime.cancelEngineSwitch(plan) }
            }
            alertMessage = "ブラウザ切替に失敗しました: \(error.localizedDescription)"
        }
    }

    func handleExternalURL(_ url: URL, source: ExternalOpenSource = .externalApplication(bundleIdentifier: nil)) async {
        guard let runtime else {
            guard deferredExternalOpenRequests.count < Self.maximumDeferredExternalOpens else {
                alertMessage = "外部URL要求が上限に達したため、新しい要求を拒否しました。"
                return
            }
            deferredExternalOpenRequests.append((url, source))
            return
        }
        do {
            let result = try await runtime.requestExternalOpen(.init(url: url, source: source))
            if let tab = result.0 {
                activeProfileID = tab.profileID
                selectBrowserTabInUI(tab.id)
                showProfileChooser = false
                initialNavigationRequests[tab.id] = .init(
                    url: url,
                    transition: .external,
                    historyPolicy: .record
                )
                try await ensureSession(for: tab.id)
            }
        } catch { alertMessage = error.localizedDescription }
    }

    /// Resolves Finder/AirDrop internet-location documents without granting a page access to the
    /// local file. Only their bounded URL field is read before the normal profile chooser runs.
    func handleExternalInput(
        _ input: URL,
        source: ExternalOpenSource = .externalApplication(bundleIdentifier: nil)
    ) async {
        if input.scheme?.lowercased() == GargantuaInternalURL.scheme {
            guard let destination = GargantuaInternalURL.destination(for: input) else {
                alertMessage = "Gargantua内のURLが正しくありません。"
                return
            }
            // Opening an agent tab can start a provider CLI. Accept this route only
            // from native commands and the address field, never a deep link.
            guard destination != .agents else { return }
            guard runtime != nil else {
                pendingInternalDestination = destination
                return
            }
            await navigateInternal(destination)
            return
        }
        do {
            await handleExternalURL(try Self.externalWebURL(from: input), source: source)
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func completeExternalOpen(profileID: ProfileID, engineID: RenderingEngineID?) async {
        guard let runtime, let pending = pendingExternalOpen else { return }
        guard pending.expiresAt > Date() else {
            cancelExternalOpen(pending.id)
            alertMessage = "外部URL要求の有効期限が切れました。もう一度開いてください。"
            return
        }
        guard pending.allowedProfileIDs.contains(profileID) else {
            alertMessage = "この要求では選択できないプロフィールです。"
            return
        }
        do {
            let tab = try await runtime.completeExternalOpen(
                request: pending.request,
                profileID: profileID,
                engineID: engineID ?? pending.suggestedEngine
            )
            pendingExternalOpen = nil
            presentNextExternalSelection()
            activeProfileID = tab.profileID
            selectBrowserTabInUI(tab.id)
            initialNavigationRequests[tab.id] = .init(
                url: pending.request.url,
                transition: .external,
                historyPolicy: .record
            )
            try await ensureSession(for: tab.id)
        } catch { alertMessage = error.localizedDescription }
    }

    func cancelExternalOpen(_ requestID: UUID) {
        guard pendingExternalOpen?.id == requestID else { return }
        pendingExternalOpen = nil
        presentNextExternalSelection()
    }

    func createProfileForExternalOpen(_ requestID: UUID) {
        guard profiles.isEmpty,
              let pending = pendingExternalOpen,
              pending.id == requestID,
              pending.expiresAt > Date() else {
            cancelExternalOpen(requestID)
            return
        }
        externalRequestAwaitingProfileCreation = pending.request
        pendingExternalOpen = nil
        showProfileChooser = true
    }

    func externalOpenSourceDescription(_ source: ExternalOpenSource) -> String {
        switch source {
        case .airDrop: "AirDrop"
        case .externalApplication(let bundleIdentifier): bundleIdentifier ?? "外部アプリ"
        case .cli(let clientID): clientID.map { "CLI (\($0))" } ?? "CLI"
        case .httpAPI(let clientID): "HTTP API (\(clientID))"
        case .mcp(let agentID): "MCP (\(agentID))"
        case .extensionProcess(let id): "拡張機能 (\(id.rawValue))"
        case .other(let value): value
        }
    }

    func favicon(for tab: BrowserTab) -> String? {
        guard ["https", "http"].contains(tab.url?.scheme?.lowercased()),
              let surface = session(for: tab.id) as? any MacEngineSurfaceProviding else { return nil }
        return surface.faviconBase64
    }

    func session(for tabID: TabID) -> (any RenderingEngineSession)? {
        guard settingsTabs[tabID] == nil, agentTabs[tabID] == nil, localFiles[tabID]?.url == nil else { return nil }
        return sessions[tabID]
    }

    func setDashboardPermission(_ scope: PermissionScope, granted: Bool) async {
        guard let runtime, let profileID = activeProfileID else { return }
        do { try await runtime.setDashboardPermission(profileID: profileID, permission: scope, granted: granted) }
        catch { alertMessage = error.localizedDescription }
    }

    func launcherAssetRoot(profileID: ProfileID) async -> URL? {
        guard let runtime,
              let dashboard = (await runtime.snapshot()).dashboards.first(where: {
                  $0.profileID == profileID
              }) else { return nil }
        let profileRoot = await runtime.profileStorageRoot(profileID)
        return dashboardAssetRoot(profileRoot: profileRoot, dashboard: dashboard)
    }

    func dashboardsRoot(profileID: ProfileID) async -> URL? {
        guard let runtime else { return nil }
        return await runtime.profileStorageRoot(profileID)
            .appendingPathComponent("Dashboards", isDirectory: true)
    }

    func dashboardSources(profileID: ProfileID) async throws -> [ProfileDashboardSource] {
        guard let runtime else {
            throw GargantuaRuntimeError.unavailable("ダッシュボードをまだ開いていません。")
        }
        return try await runtime.dashboardSources(profileID: profileID)
    }

    func createDashboardSource(profileID: ProfileID, name: String) async throws -> ProfileDashboardSource {
        guard let runtime else {
            throw GargantuaRuntimeError.unavailable("ダッシュボードをまだ開いていません。")
        }
        return try await runtime.createDashboardSource(profileID: profileID, name: name)
    }

    func selectDashboardSource(profileID: ProfileID, source: ProfileDashboardSource) async throws {
        guard let runtime else {
            throw GargantuaRuntimeError.unavailable("ダッシュボードをまだ開いていません。")
        }
        try requireDashboardUpdateIsAvailable(profileID: profileID)
        _ = try await runtime.selectDashboardSource(
            profileID: profileID,
            assetRevision: source.assetRevision
        )
        try await refreshDashboardSessions(profileID: profileID)
    }

    func databaseOverview(profileID: ProfileID) async throws -> ProfileDatabaseOverview {
        guard let runtime else {
            throw GargantuaRuntimeError.unavailable("データベースをまだ開いていません。")
        }
        return try await runtime.databaseOverview(profileID: profileID)
    }

    func chooseDashboardDirectory() async {
        guard let runtime, let profileID = activeProfileID else { return }
        let panel = NSOpenPanel()
        panel.title = "ダッシュボードのHTML/CSS/JavaScriptを選択"
        panel.prompt = "検証して適用"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard await panel.begin() == .OK, let sourceRoot = panel.url else { return }
        do {
            try requireDashboardUpdateIsAvailable(profileID: profileID)
            _ = try await runtime.importDashboardAssets(profileID: profileID, from: sourceRoot)
            try await refreshDashboardSessions(profileID: profileID)
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    private func requireDashboardUpdateIsAvailable(profileID: ProfileID) throws {
        guard !pendingSwitches.values.contains(where: {
            $0.replacement.configuration.profileID == profileID
        }), !engineSwitchOperationTabIDs.contains(where: { tabID in
            snapshot.tabs.first(where: { $0.id == tabID })?.profileID == profileID
        }) else {
            throw GargantuaRuntimeError.unavailable(
                "ブラウザ切替の完了後にダッシュボードを更新してください。"
            )
        }
    }

    private func refreshDashboardSessions(profileID: ProfileID) async throws {
        guard let runtime else { return }
        let dashboardTabs = snapshot.tabs.filter {
            $0.profileID == profileID && $0.url?.scheme == "gargantua-dashboard"
        }.map(\.id)
        let configuredSessionTabs = sessions.compactMap { tabID, session in
            session.configuration.profileID == profileID && session.configuration.dashboard != nil
                ? tabID
                : nil
        }
        let tabsToRecreate = Set(dashboardTabs).union(configuredSessionTabs)
        // A dashboard-capable session can retain the old physical URL in its native back/forward
        // list. Recreate it before revoking the previous source's loopback capability.
        for tabID in tabsToRecreate {
            await sessionBridges.removeValue(forKey: tabID)?.close()
            if let session = sessions.removeValue(forKey: tabID) { await session.close() }
            loadedURLs.removeValue(forKey: tabID)
            initialNavigationRequests.removeValue(forKey: tabID)
            activeNavigationIDs.removeValue(forKey: tabID)
            lastFinishedNavigations.removeValue(forKey: tabID)
            engineEventTasks.removeValue(forKey: tabID)?.cancel()
        }
        await stopDashboardBroker(for: profileID)
        snapshot = await runtime.snapshot()
        if let selectedTabID, tabsToRecreate.contains(selectedTabID) {
            try await ensureSession(for: selectedTabID)
        }
    }

    func setSitePermission(origin: String, scope: PermissionScope, allowed: Bool) async {
        guard let runtime, let profileID = activeProfileID else { return }
        do {
            try await runtime.setSitePermission(
                profileID: profileID,
                origin: origin,
                scope: scope,
                decision: allowed ? .allow : .deny
            )
        } catch { alertMessage = error.localizedDescription }
    }

    func setDefaultProfile(_ profileID: ProfileID?) async {
        guard let runtime else { return }
        do { try await runtime.setExplicitDefaultProfile(profileID) }
        catch { alertMessage = error.localizedDescription }
    }

    func renameProfile(_ profileID: ProfileID, to name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let runtime, activeProfile?.isEphemeral == false,
              let original = profiles.first(where: { $0.id == profileID && !$0.isEphemeral }),
              !trimmed.isEmpty, trimmed != original.name else { return }
        var profile = original
        profile.name = trimmed
        profile.updatedAt = Date()
        do { try await runtime.updateProfile(profile, original: original) }
        catch { alertMessage = error.localizedDescription }
    }

    func setActiveProfileAvatarColor(_ colorHex: String) async {
        guard let normalizedColor = Self.normalizedHexColor(colorHex),
              let profile = activeProfile, !profile.isEphemeral, let runtime else { return }
        do {
            try await runtime.updateAvatar(.init(colorHex: normalizedColor), source: nil, for: profile.id)
            if activeProfileID == profile.id { avatarSource = nil }
            snapshot = await runtime.snapshot()
        } catch {
            alertMessage = "外観設定を保存できませんでした: \(error.localizedDescription)"
        }
    }

    /// The settings view owns the selection until the user confirms the crop.
    struct AvatarSelection {
        let image: AvatarEditorImage
        fileprivate let bytes: Data
        fileprivate let owner: ProfileID
        fileprivate let previous: ProfileAvatarAppearance
    }

    func prepareAvatarImage(from url: URL) -> AvatarSelection? {
        guard let profile = activeProfile, !profile.isEphemeral else { return nil }
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true else {
                throw AppearanceError.invalidAvatarImage
            }
            let limit = GargantuaRuntime.avatarSourceLimit
            guard (values.fileSize ?? 0) <= limit else {
                throw AppearanceError.avatarImageTooLarge
            }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            guard let bytes = try file.read(upToCount: limit + 1), bytes.count <= limit,
                  let source = NSImage(data: bytes)?.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  let image = AvatarEditorImage(source) else { throw AppearanceError.invalidAvatarImage }
            return AvatarSelection(image: image, bytes: bytes, owner: profile.id, previous: profile.appearance.avatar)
        } catch {
            alertMessage = "アバター画像を読み込めませんでした: \(error.localizedDescription)"
            return nil
        }
    }

    func setActiveProfileAvatarCrop(_ requested: AvatarCrop, sourceID: UUID, selection: AvatarSelection? = nil) async {
        guard requested.isValid, let profile = activeProfile, !profile.isEphemeral, let runtime,
              var image = selection?.image ?? avatarSource?.image, image.id == sourceID else { return }
        let crop = requested.clamped(to: image.size)
        let previous = profile.appearance.avatar
        let bytes: Data
        let priorSquare: Data?
        if let selection {
            guard selection.owner == profile.id, selection.previous == previous else { return }
            bytes = selection.bytes
            priorSquare = nil
        } else {
            guard crop != image.crop, let prior = previous.imageData, avatarSource?.square == prior,
                  let source = await runtime.avatarSource(for: profile.id, matching: prior) else { return }
            bytes = source.bytes
            priorSquare = prior
        }
        do {
            guard let square = await Task.detached(priority: .userInitiated, operation: { () -> Data? in
                guard let original = NSImage(data: bytes)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                else { return nil }
                return Self.squareAvatarPNG(from: original, crop: crop)
            }).value, square.count <= 4 * 1_024 * 1_024 else { throw AppearanceError.invalidAvatarImage }
            guard activeProfileID == profile.id, activeProfile?.appearance.avatar == previous,
                  selection != nil || avatarSource?.image?.id == sourceID else { return }
            let avatar = ProfileAvatarAppearance(kind: .image, colorHex: previous.colorHex, imageData: square)
            try await runtime.updateAvatar(avatar, source: selection?.bytes, for: profile.id, crop: crop, recropping: priorSquare)
            if activeProfileID == profile.id {
                image.crop = crop
                avatarSource = AvatarSourcePreview(square: square, image: image)
            }
            snapshot = await runtime.snapshot()
        } catch {
            alertMessage = "切り抜き範囲を保存できませんでした: \(error.localizedDescription)"
        }
    }

    func setActiveProfileTheme(identifier: String, colors: [String]) async {
        guard colors.count == 3, let original = activeProfile else { return }
        var profile = original
        let normalizedColors = colors.compactMap(Self.normalizedHexColor)
        guard normalizedColors.count == 3 else { return }
        profile.appearance.theme = ProfileThemeAppearance(
            identifier: identifier,
            colors: normalizedColors
        )
        profile.updatedAt = Date()
        guard let runtime else { return }
        do {
            try await runtime.updateProfile(profile, original: original)
            snapshot = await runtime.snapshot()
        } catch {
            alertMessage = "外観設定を保存できませんでした: \(error.localizedDescription)"
        }
    }

    private static func normalizedHexColor(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard digits.count == 6, digits.allSatisfy(\.isHexDigit) else { return nil }
        return "#" + digits.uppercased()
    }

    nonisolated static func squareAvatarPNG(from source: CGImage, maximumSide: Int = 512,
                                           crop: AvatarCrop = .init()) -> Data? {
        let cropRect = crop.pixelRect(in: CGSize(width: source.width, height: source.height))
        guard let cropped = source.cropping(to: cropRect) else { return nil }
        return scaledAvatarPNG(from: cropped, maximumSide: maximumSide)
    }

    nonisolated private static func scaledAvatarPNG(from source: CGImage, maximumSide: Int) -> Data? {
        let scale = min(1, Double(maximumSide) / Double(max(source.width, source.height)))
        let width = max(1, Int((Double(source.width) * scale).rounded()))
        let height = max(1, Int((Double(source.height) * scale).rounded()))
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let output = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: output).representation(using: .png, properties: [:])
    }

    private enum AppearanceError: LocalizedError {
        case avatarImageTooLarge
        case invalidAvatarImage

        var errorDescription: String? {
            switch self {
            case .avatarImageTooLarge:
                "20 MB以下の画像を選択してください。"
            case .invalidAvatarImage:
                "選択したファイルを画像として読み込めません。"
            }
        }
    }

    func setPreferredEngine(_ engineID: RenderingEngineID, for profileID: ProfileID? = nil) async {
        guard let runtime, let target = profileID ?? activeProfileID,
              let original = profiles.first(where: { $0.id == target }),
              profileID == nil || (activeProfile?.isEphemeral == false && !original.isEphemeral),
              original.preferredEngine != engineID,
              availableEngines.contains(where: { $0.id == engineID }) else { return }
        var profile = original
        profile.preferredEngine = engineID
        profile.updatedAt = Date()
        do { try await runtime.updateProfile(profile, original: original) }
        catch { alertMessage = error.localizedDescription }
    }

    func setProfileBrowserSetting(_ setting: ProfileBrowserSetting, enabled: Bool) async {
        guard let runtime, let original = activeProfile else { return }
        var profile = original
        switch setting {
        case .webKitJavaScript:
            profile.browserSettings.webKit.javaScriptEnabled = enabled
        case .webKitLinkPreviews:
            profile.browserSettings.webKit.linkPreviewsEnabled = enabled
        case .webKitMediaAutoplay:
            profile.browserSettings.webKit.mediaAutoplayEnabled = enabled
        case .webKitDeveloperTools:
            profile.browserSettings.webKit.developerToolsEnabled = enabled
        case .webKitExtensions:
            profile.browserSettings.webKit.extensionsEnabled = enabled
        case .chromeJavaScript:
            profile.browserSettings.chrome.javaScriptEnabled = enabled
        case .chromeImages:
            profile.browserSettings.chrome.imagesEnabled = enabled
        case .chromeLocalStorage:
            profile.browserSettings.chrome.localStorageEnabled = enabled
        case .chromeDeveloperTools:
            profile.browserSettings.chrome.developerToolsEnabled = enabled
        case .chromeExtensions:
            profile.browserSettings.chrome.extensionsEnabled = enabled
        }
        profile.updatedAt = Date()
        do {
            try await runtime.updateProfile(profile, original: original)
            snapshot = await runtime.snapshot()
            try await recreateSessions(profileID: profile.id, engineID: setting.engineID)
            await refreshProfileIntegrations()
        } catch {
            alertMessage = "ブラウザ設定を適用できませんでした: \(error.localizedDescription)"
        }
    }

    func extensionsEnabled(for engineID: RenderingEngineID, profileID: ProfileID?) -> Bool {
        guard let profileID,
              let profile = profiles.first(where: { $0.id == profileID }) else { return false }
        return !profile.isEphemeral && profile.browserSettings.extensionsEnabled(for: engineID)
    }

    func profileDeletionPrompt(for profile: BrowserProfile) -> String {
        let name = profile.displayName(in: profiles.filter { !$0.isEphemeral })
        return "「\(name)」を削除しますか？"
    }

    func profileDeletionDetails(for profile: BrowserProfile) -> String {
        let message = "この端末に保存されたプロフィールと閲覧データが削除されます。この操作は取り消せません。"
        return profile.id == activeProfileID ? message + "\n削除後はプロフィール選択画面に戻ります。" : message
    }

    func deleteProfile(_ id: ProfileID) async {
        guard let runtime, activeProfile?.isEphemeral == false,
              profiles.contains(where: { $0.id == id && !$0.isEphemeral }) else { return }
        do {
            try await runtime.deleteProfile(id)
        } catch { alertMessage = error.localizedDescription }
    }

    func addHostRule(host: String, profileID: ProfileID, engineID: RenderingEngineID?) async {
        guard let runtime else { return }
        let normalized = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty, !normalized.contains("/") else {
            alertMessage = "ホスト名を入力してください（例: example.com）。"
            return
        }
        do {
            _ = try await runtime.saveURLRule(.init(
                pattern: .host(normalized, includeSubdomains: true),
                profileID: profileID,
                engineID: engineID,
                priority: 100,
                wasExplicitlyApproved: true
            ))
        } catch { alertMessage = error.localizedDescription }
    }

    func deleteURLRule(_ id: URLRuleID) async {
        do { try await runtime?.deleteURLRule(id) }
        catch { alertMessage = error.localizedDescription }
    }

    // MARK: Workspace management

    func refreshProfileIntegrations() async {
        guard let runtime, let profileID = activeProfileID, activeProfile?.isEphemeral == false else {
            workspaceGrants = []
            workspaceAvailability = [:]
            workspaceEditorStatuses = []
            managedExtensions = []
            return
        }
        workspaceGrants = await runtime.workspaceGrants(profileID: profileID)
        var availability: [WorkspaceID: Bool] = [:]
        for grant in workspaceGrants {
            availability[grant.id] = await runtime.workspaces.isAvailable(grant.id)
        }
        workspaceAvailability = availability
        workspaceEditorStatuses = await runtime.workspaceEditorStatuses(profileID: profileID)
        do {
            // The common manager shows globally installed packages as well as the binding for the
            // selected profile. This lets a user attach one audited package to another profile
            // without importing an untracked duplicate.
            managedExtensions = try await runtime.extensionInventory()
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func chooseWorkspace(fullAccess: Bool) async {
        guard let runtime, let profileID = activeProfileID else { return }
        let panel = NSOpenPanel()
        panel.title = "ワークスペースを選択"
        panel.prompt = "このディレクトリを許可"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        guard await panel.begin() == .OK, let root = panel.url else { return }
        let permissions: WorkspacePermission = fullAccess
            ? [.list, .read, .search, .write, .terminal, .editor]
            : .readOnly
        do {
            _ = try await runtime.registerUserSelectedWorkspace(
                profileID: profileID,
                root: root,
                permissions: permissions
            )
            await refreshProfileIntegrations()
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func setWorkspaceFullAccess(_ workspaceID: WorkspaceID, enabled: Bool) async {
        guard let runtime else { return }
        let permissions: WorkspacePermission = enabled
            ? [.list, .read, .search, .write, .terminal, .editor]
            : .readOnly
        do {
            _ = try await runtime.updateWorkspaceGrant(id: workspaceID, permissions: permissions)
            await refreshProfileIntegrations()
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func revokeWorkspace(_ workspaceID: WorkspaceID) async {
        guard let runtime else { return }
        do {
            if activeWorkspaceEditor?.workspaceID == workspaceID { activeWorkspaceEditor = nil }
            try await runtime.revokeWorkspace(workspaceID)
            await refreshProfileIntegrations()
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func chooseWorkspaceEditorExecutable() async {
        guard let runtime else { return }
        let panel = NSOpenPanel()
        panel.title = "OpenVSCode Server実行ファイルを選択"
        panel.prompt = "検証して設定"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard await panel.begin() == .OK, let executable = panel.url else { return }
        do {
            let digest = try await Task.detached(priority: .utility) {
                SHA256.hash(data: try Data(contentsOf: executable, options: .mappedIfSafe))
                    .map { String(format: "%02x", $0) }
                    .joined()
            }.value
            try await runtime.configureWorkspaceEditor(executable: executable, expectedSHA256: digest)
        } catch WorkspaceError.editorAlreadyRunning {
            alertMessage = "すべてのワークスペースでエディタを停止してから、実行ファイルを変更してください。"
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func startWorkspaceEditor(_ grant: WorkspaceGrant) async {
        guard let runtime else { return }
        do {
            let session = try await runtime.startWorkspaceEditor(workspaceID: grant.id)
            activeWorkspaceEditor = WorkspaceEditorPresentation(
                id: session.id,
                workspaceID: grant.id,
                profileID: grant.profileID,
                displayName: grant.displayName,
                endpoint: session.endpoint
            )
            await refreshProfileIntegrations()
        } catch WorkspaceError.editorNotConfigured {
            alertMessage = "グローバル設定の「ワークスペースエディタ」で、OpenVSCode Server の実行ファイルを選択してください。"
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func stopWorkspaceEditor(_ workspaceID: WorkspaceID) async {
        guard let runtime else { return }
        await runtime.stopWorkspaceEditor(workspaceID: workspaceID)
        if activeWorkspaceEditor?.workspaceID == workspaceID { activeWorkspaceEditor = nil }
        await refreshProfileIntegrations()
    }

    func workspaceEditorIsRunning(_ workspaceID: WorkspaceID) -> Bool {
        workspaceEditorStatuses.contains { $0.workspaceID == workspaceID && $0.isRunning }
    }

    func workspaceIsAvailable(_ workspaceID: WorkspaceID) -> Bool {
        workspaceAvailability[workspaceID] == true
    }

    // MARK: Extension management

    func chooseAndInstallExtension(format: ExtensionFormat, identifier: String) async {
        guard let runtime, activeProfile?.isEphemeral == false else { return }
        let normalizedID = identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedID.isEmpty else {
            alertMessage = "拡張機能IDを入力してください（例: org.example.extension）。"
            return
        }
        let id = ExtensionID(rawValue: normalizedID)
        guard !managedExtensions.contains(where: { $0.installation.manifest.id == id }) else {
            alertMessage = "このパッケージは取り込み済みです。使いたいプロフィールの「拡張機能」で追加してください。"
            return
        }

        let panel = NSOpenPanel()
        panel.title = "拡張機能パッケージを選択"
        panel.prompt = "検証して取り込む"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard await panel.begin() == .OK, let packageRoot = panel.url else { return }
        do {
            _ = try await runtime.installExtension(
                format: format,
                id: id,
                from: packageRoot
            )
            await refreshProfileIntegrations()
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func attachExtension(_ id: ExtensionID) async {
        guard let runtime, let profileID = activeProfileID else { return }
        do {
            _ = try await runtime.installExtension(id, for: profileID)
            await refreshProfileIntegrations()
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func setExtensionEnabled(
        _ id: ExtensionID,
        enabled: Bool,
        engineID: RenderingEngineID
    ) async {
        guard let runtime, let profileID = activeProfileID else { return }
        do {
            if enabled {
                _ = try await runtime.enableExtension(id, profileID: profileID, engineID: engineID)
            } else {
                _ = try await runtime.disableExtension(id, profileID: profileID)
            }
            try await recreateSessions(profileID: profileID, engineID: engineID)
            await refreshProfileIntegrations()
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func setExtensionPermission(
        _ permission: ExtensionPermission,
        for id: ExtensionID,
        granted: Bool
    ) async {
        guard let runtime, let profileID = activeProfileID else { return }
        do {
            if granted {
                _ = try await runtime.grantExtensionPermission(permission, to: id, profileID: profileID)
            } else {
                _ = try await runtime.revokeExtensionPermission(permission, from: id, profileID: profileID)
            }
            await refreshProfileIntegrations()
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func removeExtensionFromActiveProfile(_ id: ExtensionID) async {
        guard let runtime, let profileID = activeProfileID else { return }
        do {
            if let item = managedExtensions.first(where: { $0.installation.manifest.id == id }),
               let binding = item.installation.binding(profileID: profileID),
               binding.isEnabled,
               let engineID = binding.engineID {
                _ = try await runtime.disableExtension(id, profileID: profileID)
                try await recreateSessions(profileID: profileID, engineID: engineID)
            }
            _ = try await runtime.uninstallExtension(id, from: profileID)
            await refreshProfileIntegrations()
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func uninstallExtensionGlobally(_ id: ExtensionID) async {
        guard let runtime else { return }
        do {
            try await runtime.uninstallExtension(id)
            await refreshProfileIntegrations()
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    // MARK: DashboardAPIHandling

    func handleDashboardCall(
        _ call: DashboardAPICall,
        context: DashboardAPICallContext
    ) async throws -> GargantuaCore.JSONValue {
        guard let runtime else { throw GargantuaRuntimeError.unavailable("Runtime unavailable") }
        let current = await runtime.snapshot()
        guard session(for: context.tabID)?.sessionID == context.sessionID,
              let tab = current.tabs.first(where: { $0.id == context.tabID }),
              tab.profileID == context.profileID,
              tab.url?.scheme?.lowercased() == "gargantua-dashboard",
              let dashboard = current.dashboards.first(where: { $0.profileID == context.profileID }),
              dashboard.id == context.dashboardID,
              dashboard.assetRevision == context.assetRevision else {
            throw GargantuaRuntimeError.unavailable("Dashboard is not registered")
        }
        let profileID = context.profileID
        func require(_ permission: PermissionScope) throws {
            guard dashboard.grantedPermissions.contains(permission) else {
                throw GargantuaRuntimeError.unavailable("Dashboard permission required: \(permission.rawValue)")
            }
        }
        switch call.method {
        case "launcher.list":
            try require(.launcherRead)
            return .array(try await runtime.launcherItems(profileID: profileID).map(Self.launcherJSON))
        case "launcher.save":
            try require(.launcherWrite)
            guard case let .object(arguments) = call.arguments,
                  case let .string(title)? = arguments["title"],
                  case let .string(url)? = arguments["url"] else {
                throw GargantuaRuntimeError.missingArgument("title/url")
            }
            let itemID: LauncherItemID?
            if case let .string(value)? = arguments["id"] {
                guard let uuid = UUID(uuidString: value) else {
                    throw GargantuaRuntimeError.invalidIdentifier(value)
                }
                itemID = LauncherItemID(rawValue: uuid)
            } else {
                itemID = nil
            }
            let item = try await runtime.saveLauncherItem(
                profileID: profileID,
                id: itemID,
                title: title,
                urlText: url
            )
            return Self.launcherJSON(item)
        case "launcher.delete":
            try require(.launcherWrite)
            let itemID = try Self.launcherItemID(from: call.arguments)
            try await runtime.deleteLauncherItem(id: itemID, profileID: profileID)
            return .object(["deleted": .bool(true)])
        case "launcher.open":
            try require(.launcherRead)
            let itemID = try Self.launcherItemID(from: call.arguments)
            guard let item = try await runtime.launcherItems(profileID: profileID).first(where: { $0.id == itemID }) else {
                throw GargantuaRuntimeError.invalidIdentifier(itemID.description)
            }
            scheduleDashboardNavigation(item.url, tabID: context.tabID, runtime: runtime)
            return .object(["opened": .bool(true)])
        case "launcher.navigate":
            try require(.launcherRead)
            guard case let .object(arguments) = call.arguments,
                  case let .string(query)? = arguments["query"],
                  let url = try? await runtime.core.parseAddress(query) else {
                throw GargantuaRuntimeError.missingArgument("query")
            }
            scheduleDashboardNavigation(url, tabID: context.tabID, runtime: runtime)
            return .object(["opened": .bool(true)])
        case "bookmarks.list":
            try require(.bookmarksRead)
            return .array(current.bookmarks.filter { $0.profileID == profileID }.map {
                .object(["title": .string($0.title), "url": $0.url.map { .string($0.absoluteString) } ?? .null])
            })
        case "history.list":
            try require(.historyRead)
            return .array(current.history.filter { $0.profileID == profileID }.suffix(100).reversed().map {
                .object(["title": .string($0.title), "url": .string($0.url.absoluteString)])
            })
        case "tabs.list":
            try require(.tabsRead)
            return .array(current.tabs.filter { $0.profileID == profileID }.map { tab in
                .object([
                    "id": .string(tab.id.description),
                    "windowId": .string(tab.windowID.description),
                    "title": .string(tab.title),
                    "url": tab.url.map { .string($0.absoluteString) } ?? .null,
                    "engineId": .string(tab.engineID.rawValue),
                    "loadingState": .string(tab.loadingState.rawValue),
                    "pinned": .bool(tab.isPinned),
                    "muted": .bool(tab.isMuted),
                ])
            })
        case "workspace.list":
            try require(.workspaceRead)
            return .array((await runtime.workspaceGrants(profileID: profileID)).map { grant in
                .object([
                    "id": .string(grant.id.rawValue),
                    "name": .string(grant.displayName),
                    "canWrite": .bool(grant.permissions.contains(.write)),
                    "canSearch": .bool(grant.permissions.contains(.search)),
                ])
            })
        case "workspace.tree":
            try require(.workspaceRead)
            guard case let .object(arguments) = call.arguments,
                  case let .string(workspaceValue)? = arguments["workspaceId"] else {
                throw GargantuaRuntimeError.missingArgument("workspaceId")
            }
            let workspaceID = WorkspaceID(rawValue: workspaceValue)
            guard (await runtime.workspaceGrants(profileID: profileID)).contains(where: { $0.id == workspaceID }) else {
                throw GargantuaRuntimeError.boundaryViolation("workspace does not belong to dashboard profile")
            }
            let relativePath: String
            if case let .string(value)? = arguments["path"] { relativePath = value }
            else { relativePath = "" }
            let entries = try await runtime.workspaces.tree(
                workspaceID,
                at: relativePath,
                maximumDepth: 4,
                limit: 500
            )
            return .array(entries.map { entry in
                .object([
                    "path": .string(entry.relativePath),
                    "isDirectory": .bool(entry.isDirectory),
                    "isSymbolicLink": .bool(entry.isSymbolicLink),
                    "byteCount": entry.byteCount.map { .number(Double($0)) } ?? .null,
                ])
            })
        case "workspace.read":
            try require(.workspaceRead)
            guard case let .object(arguments) = call.arguments,
                  case let .string(workspaceValue)? = arguments["workspaceId"],
                  case let .string(relativePath)? = arguments["path"] else {
                throw GargantuaRuntimeError.missingArgument("workspaceId/path")
            }
            let workspaceID = WorkspaceID(rawValue: workspaceValue)
            guard (await runtime.workspaceGrants(profileID: profileID)).contains(where: { $0.id == workspaceID }) else {
                throw GargantuaRuntimeError.boundaryViolation("workspace does not belong to dashboard profile")
            }
            let data = try await runtime.workspaces.read(workspaceID, relativePath: relativePath)
            if let string = String(data: data, encoding: .utf8) {
                return .object(["encoding": .string("utf8"), "data": .string(string)])
            }
            return .object(["encoding": .string("base64"), "data": .string(data.base64EncodedString())])
        case "workspace.search":
            try require(.workspaceRead)
            guard case let .object(arguments) = call.arguments,
                  case let .string(workspaceValue)? = arguments["workspaceId"],
                  case let .string(query)? = arguments["query"] else {
                throw GargantuaRuntimeError.missingArgument("workspaceId/query")
            }
            let workspaceID = WorkspaceID(rawValue: workspaceValue)
            guard (await runtime.workspaceGrants(profileID: profileID)).contains(where: { $0.id == workspaceID }) else {
                throw GargantuaRuntimeError.boundaryViolation("workspace does not belong to dashboard profile")
            }
            let matches = try await runtime.workspaces.search(workspaceID, query: query, limit: 100)
            return .array(matches.map { match in
                .object([
                    "path": .string(match.relativePath),
                    "line": .number(Double(match.line)),
                    "column": .number(Double(match.column)),
                    "preview": .string(match.preview),
                ])
            })
        case "workspace.write":
            try require(.workspaceWrite)
            guard case let .object(arguments) = call.arguments,
                  case let .string(workspaceValue)? = arguments["workspaceId"],
                  case let .string(relativePath)? = arguments["path"],
                  case let .string(contents)? = arguments["contents"] else {
                throw GargantuaRuntimeError.missingArgument("workspaceId/path/contents")
            }
            let workspaceID = WorkspaceID(rawValue: workspaceValue)
            guard (await runtime.workspaceGrants(profileID: profileID)).contains(where: { $0.id == workspaceID }) else {
                throw GargantuaRuntimeError.boundaryViolation("workspace does not belong to dashboard profile")
            }
            try await runtime.workspaces.write(
                workspaceID,
                relativePath: relativePath,
                data: Data(contents.utf8)
            )
            return .object(["written": .bool(true)])
        case "data.get":
            try require(.structuredDataRead)
            guard case let .object(arguments) = call.arguments,
                  case let .string(key)? = arguments["key"] else {
                throw GargantuaRuntimeError.missingArgument("key")
            }
            let namespaceText: String
            if case let .string(value)? = arguments["namespace"] { namespaceText = value }
            else { namespaceText = "dashboard.\(dashboard.id.description)" }
            let namespace = try DataNamespace(rawValue: namespaceText)
            let repository = await runtime.repository
            let record = try await repository.arbitraryData(
                profileID: profileID,
                namespace: namespace,
                owner: .dashboard(dashboard.id),
                key: key
            )
            return record?.value ?? .null
        case "data.put":
            try require(.structuredDataWrite)
            guard case let .object(arguments) = call.arguments,
                  case let .string(key)? = arguments["key"],
                  let value = arguments["value"] else {
                throw GargantuaRuntimeError.missingArgument("key/value")
            }
            let namespaceText: String
            if case let .string(namespace)? = arguments["namespace"] { namespaceText = namespace }
            else { namespaceText = "dashboard.\(dashboard.id.description)" }
            let namespace = try DataNamespace(rawValue: namespaceText)
            let repository = await runtime.repository
            let existing = try await repository.arbitraryData(
                profileID: profileID,
                namespace: namespace,
                owner: .dashboard(dashboard.id),
                key: key
            )
            let record = ArbitraryDataRecord(
                id: existing?.id ?? ArbitraryDataRecordID(),
                namespace: namespace,
                key: key,
                owner: .dashboard(dashboard.id),
                profileID: profileID,
                permissions: [.structuredDataRead, .structuredDataWrite],
                schemaVersion: existing?.schemaVersion ?? 1,
                value: value,
                createdAt: existing?.createdAt ?? Date(),
                updatedAt: Date()
            )
            try await repository.putArbitraryData(record)
            return .object(["id": .string(record.id.description)])
        case "agent.status":
            try require(.agentOperate)
            return .object([
                "endpoint": automationEndpoint.map(GargantuaCore.JSONValue.string) ?? .null,
                "connected": .bool(automationEndpoint != nil),
            ])
        default:
            throw GargantuaRuntimeError.unavailable("Unknown dashboard API method: \(call.method)")
        }
    }

    private static func launcherItemID(from arguments: GargantuaCore.JSONValue) throws -> LauncherItemID {
        guard case let .object(values) = arguments,
              case let .string(value)? = values["id"],
              let uuid = UUID(uuidString: value) else {
            throw GargantuaRuntimeError.missingArgument("id")
        }
        return LauncherItemID(rawValue: uuid)
    }

    private static func launcherJSON(_ item: LauncherItem) -> GargantuaCore.JSONValue {
        .object([
            "id": .string(item.id.description),
            "title": .string(item.title),
            "url": .string(item.url.absoluteString),
            "sortOrder": .number(Double(item.sortOrder)),
        ])
    }

    private func scheduleDashboardNavigation(
        _ url: URL,
        tabID: TabID,
        runtime: GargantuaRuntime
    ) {
        Task { [weak self] in
            guard let self,
                  let sourceTab = (await runtime.snapshot()).tabs.first(where: { $0.id == tabID }),
                  self.localFiles[tabID]?.url == nil else {
                return
            }
            do {
                try await self.navigate(url, from: sourceTab, transition: .link)
            } catch {
                self.alertMessage = error.localizedDescription
            }
        }
    }

    // MARK: RuntimePageAutomation

    func snapshot(tabID: TabID) async throws -> EnginePageSnapshot {
        guard let session = session(for: tabID) else { throw GargantuaRuntimeError.unavailable("Tab engine unavailable") }
        return try await session.snapshot()
    }

    func evaluate(tabID: TabID, source: String) async throws -> GargantuaCore.JSONValue {
        guard let session = session(for: tabID) else { throw GargantuaRuntimeError.unavailable("Tab engine unavailable") }
        return try await session.evaluateJavaScript(source)
    }

    func interact(tabID: TabID, action: GargantuaCore.JSONValue) async throws -> GargantuaCore.JSONValue {
        guard let session = session(for: tabID), case let .object(values) = action else {
            throw GargantuaRuntimeError.unavailable("Invalid interaction")
        }
        guard case let .string(operation)? = values["operation"] else {
            throw GargantuaRuntimeError.missingArgument("operation")
        }
        if operation == "click", case let .string(selector)? = values["selector"] {
            let encoded = String(data: try JSONEncoder().encode(selector), encoding: .utf8)!
            _ = try await session.evaluateJavaScript("document.querySelector(\(encoded))?.click(); true")
            return .object(["performed": .bool(true)])
        }
        if operation == "type",
           case let .string(selector)? = values["selector"],
           case let .string(value)? = values["value"] {
            let encodedSelector = String(data: try JSONEncoder().encode(selector), encoding: .utf8)!
            let encodedValue = String(data: try JSONEncoder().encode(value), encoding: .utf8)!
            _ = try await session.evaluateJavaScript(#"""
            (() => {
              const element = document.querySelector(\#(encodedSelector));
              if (!element) return false;
              element.focus(); element.value = \#(encodedValue);
              element.dispatchEvent(new Event('input', {bubbles:true}));
              element.dispatchEvent(new Event('change', {bubbles:true}));
              return true;
            })()
            """#)
            return .object(["performed": .bool(true)])
        }
        if operation == "scroll" {
            let amount: String
            if case let .string(value)? = values["value"], Double(value) != nil { amount = value }
            else { amount = "600" }
            _ = try await session.evaluateJavaScript("window.scrollBy({top: \(amount), behavior: 'smooth'}); true")
            return .object(["performed": .bool(true)])
        }
        throw GargantuaRuntimeError.unavailable("Supported interactions are click, type, and scroll")
    }

    func openDeveloperTools(tabID: TabID) async throws {
        guard let session = session(for: tabID) else {
            throw GargantuaRuntimeError.unavailable("Tab engine unavailable")
        }
        if let presenter = session as? any EngineDeveloperToolsPresenting {
            try presenter.showDeveloperTools()
            return
        }
        throw GargantuaRuntimeError.unavailable("This engine does not expose developer tools")
    }

    // MARK: EnginePermissionHandling

    func decideMediaCapturePermission(
        for request: EngineMediaPermissionRequest
    ) async -> EnginePermissionDecision {
        guard let channel = sessionBridges[request.tabID], mediaPermissionContextIsCurrent(request) else {
            return .deny
        }
        let scopes = Set(request.kinds.map(permissionScope(for:)))
        guard !scopes.isEmpty else { return .deny }
        await engineEventTasks[request.tabID]?.value
        do {
            guard mediaPermissionContextIsCurrent(request),
                  let prompt = try await channel.requestMedia(
                    origin: request.requestingOrigin.serialized, scopes: scopes
                  ) else { return .deny }
            let answer = await mediaDecisionFromSettingsOrUser(request, scopes: scopes)
            let approved = answer == .grant && mediaPermissionContextIsCurrent(request)
            let permitted = try await channel.answerMedia(prompt, approved: approved)
            return permitted && mediaPermissionContextIsCurrent(request) ? .grant : .deny
        } catch {
            if mediaPermissionContextIsCurrent(request) { alertMessage = error.localizedDescription }
            return .deny
        }
    }

    private func mediaDecisionFromSettingsOrUser(
        _ request: EngineMediaPermissionRequest, scopes: Set<PermissionScope>
    ) async -> EnginePermissionDecision {
        guard let runtime, mediaPermissionContextIsCurrent(request) else { return .deny }
        do {
            let dispositions = try await runtime.sitePermissionDecisions(
                profileID: request.profileID,
                origin: request.requestingOrigin.serialized,
                scopes: scopes
            )
            guard mediaPermissionContextIsCurrent(request) else { return .deny }
            if dispositions.values.contains(.deny) { return .deny }
            if scopes.allSatisfy({ dispositions[$0] == .allow }) { return .grant }
        } catch {
            alertMessage = error.localizedDescription
            return .deny
        }
        return await withCheckedContinuation { continuation in
            guard mediaPermissionContextIsCurrent(request) else {
                continuation.resume(returning: .deny)
                return
            }
            let pendingCount = mediaPermissionQueue.count + (activeMediaPermissionWaiter == nil ? 0 : 1)
            guard pendingCount < Self.maximumPendingMediaPermissions else {
                continuation.resume(returning: .deny)
                return
            }
            let timeoutTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: Self.mediaPermissionPromptTimeout)
                } catch {
                    return
                }
                self?.completeMediaPermission(requestID: request.id, decision: .deny)
            }
            let waiter = MediaPermissionWaiter(
                request: request,
                continuation: continuation,
                timeoutTask: timeoutTask
            )
            if activeMediaPermissionWaiter == nil {
                activeMediaPermissionWaiter = waiter
                pendingMediaPermission = request
            } else {
                mediaPermissionQueue.append(waiter)
            }
        }
    }

    func mediaCapturePermissionContextDidChange(
        sessionID: UUID,
        tabID: TabID,
        navigationGeneration: UInt64?
    ) {
        cancelMediaPermissionRequests { request in
            request.sessionID == sessionID
                && request.tabID == tabID
                && (navigationGeneration == nil || request.navigationGeneration != navigationGeneration)
        }
    }

    func resolveMediaPermission(_ choice: MediaPermissionPromptChoice) async {
        guard let waiter = activeMediaPermissionWaiter else { return }
        let request = waiter.request
        guard mediaPermissionContextIsCurrent(request) else {
            completeMediaPermission(requestID: request.id, decision: .deny)
            return
        }

        let decision: EnginePermissionDecision
        let persistentDecision: PermissionDecision?
        switch choice {
        case .allowOnce:
            decision = .grant
            persistentDecision = nil
        case .alwaysAllow:
            decision = .grant
            persistentDecision = .allow
        case .alwaysDeny:
            decision = .deny
            persistentDecision = .deny
        }

        if let persistentDecision {
            guard let runtime else {
                completeMediaPermission(requestID: request.id, decision: .deny)
                return
            }
            do {
                try await runtime.setSitePermissions(
                    profileID: request.profileID,
                    origin: request.requestingOrigin.serialized,
                    scopes: Set(request.kinds.map(permissionScope(for:))),
                    decision: persistentDecision
                )
            } catch {
                alertMessage = error.localizedDescription
                completeMediaPermission(requestID: request.id, decision: .deny)
                return
            }
        }

        guard activeMediaPermissionWaiter?.request.id == request.id else { return }
        guard mediaPermissionContextIsCurrent(request) else {
            completeMediaPermission(requestID: request.id, decision: .deny)
            return
        }
        completeMediaPermission(requestID: request.id, decision: decision)
    }

    private func permissionScope(for kind: EngineMediaCaptureKind) -> PermissionScope {
        switch kind {
        case .camera: .cameraCapture
        case .microphone: .microphoneCapture
        }
    }

    private func mediaPermissionContextIsCurrent(_ request: EngineMediaPermissionRequest) -> Bool {
        guard NSApp.isActive, !showProfileChooser, pendingExternalOpen == nil,
              request.isTopLevelSameOriginRequest, selectedTabID == request.tabID, !showingTool,
              let session = session(for: request.tabID),
              session.sessionID == request.sessionID,
              session.engineID == request.engineID,
              let context = session as? any EngineMediaPermissionContextProviding,
              context.navigationGeneration == request.navigationGeneration,
              context.isMediaCapturePermissionContextCurrent(request),
              let tab = snapshot.tabs.first(where: { $0.id == request.tabID }),
              tab.profileID == request.profileID,
              tab.engineID == request.engineID,
              let currentURL = loadedURLs[request.tabID] ?? tab.url,
              EngineWebOrigin(url: currentURL) == request.topLevelOrigin else { return false }
        return true
    }

    private func completeMediaPermission(requestID: UUID, decision: EnginePermissionDecision) {
        if let active = activeMediaPermissionWaiter, active.request.id == requestID {
            active.timeoutTask.cancel()
            activeMediaPermissionWaiter = nil
            pendingMediaPermission = nil
            active.continuation.resume(returning: decision)
            promoteNextMediaPermission()
            return
        }
        guard let index = mediaPermissionQueue.firstIndex(where: { $0.request.id == requestID }) else { return }
        let queued = mediaPermissionQueue.remove(at: index)
        queued.timeoutTask.cancel()
        queued.continuation.resume(returning: decision)
    }

    private func promoteNextMediaPermission() {
        while activeMediaPermissionWaiter == nil, !mediaPermissionQueue.isEmpty {
            let next = mediaPermissionQueue.removeFirst()
            guard mediaPermissionContextIsCurrent(next.request) else {
                next.timeoutTask.cancel()
                next.continuation.resume(returning: .deny)
                continue
            }
            activeMediaPermissionWaiter = next
            pendingMediaPermission = next.request
        }
    }

    // MARK: EngineDownloadHandling

    func lease(for request: EngineDownloadRequest) async -> EngineDownloadLease? {
        guard let runtime,
              selectedTabID == request.tabID, !showingTool, !showProfileChooser,
              session(for: request.tabID)?.sessionID == request.sessionID,
              sessions[request.tabID]?.engineID == request.engineID,
              sessions[request.tabID]?.configuration.isEphemeral == false else { return nil }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = request.suggestedFilename
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.title = "ダウンロード先を選択"
        let response = await panel.begin()
        guard selectedTabID == request.tabID, !showingTool, !showProfileChooser,
              session(for: request.tabID)?.sessionID == request.sessionID else { return nil }
        guard response == .OK, let destination = panel.url else {
            await runtime.declineDownload(request)
            return nil
        }
        do {
            let bookmark = try? destination.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            return try await runtime.beginDownload(
                request,
                destination: destination,
                securityScopedBookmarkData: bookmark
            )
        } catch {
            alertMessage = error.localizedDescription
            return nil
        }
    }

    func download(
        _ request: EngineDownloadRequest,
        leaseToken: String,
        didProgressTo receivedBytes: Int64,
        totalBytes: Int64?
    ) async {
        guard let runtime else { return }
        do {
            try await runtime.updateDownloadProgress(
                id: request.id,
                leaseToken: leaseToken,
                receivedBytes: receivedBytes,
                totalBytes: totalBytes
            )
        } catch DownloadBrokerError.unknownOrConsumedLease {
            // A late KVO update after finish/cancel carries no authority and is intentionally ignored.
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func downloadDidFinish(_ request: EngineDownloadRequest, leaseToken: String) async {
        guard let runtime else { return }
        do { try await runtime.finishDownload(id: request.id, leaseToken: leaseToken) }
        catch { alertMessage = "ダウンロードの保存に失敗しました: \(error.localizedDescription)" }
    }

    func download(
        _ request: EngineDownloadRequest,
        leaseToken: String,
        didFail message: String,
        resumeData: Data?
    ) async {
        guard let runtime else { return }
        do {
            try await runtime.failDownload(
                id: request.id,
                leaseToken: leaseToken,
                message: message,
                resumeData: resumeData
            )
        } catch { alertMessage = error.localizedDescription }
    }

    func downloadDidCancel(
        _ request: EngineDownloadRequest,
        leaseToken: String,
        resumeData: Data?
    ) async {
        guard let runtime else { return }
        do {
            try await runtime.cancelDownload(
                id: request.id,
                leaseToken: leaseToken,
                resumeData: resumeData
            )
        } catch DownloadBrokerError.unknownOrConsumedLease {
            // Runtime teardown may already have fail-closed the lease.
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    // MARK: RuntimeProfileLifecycle

    func prepareForProfileDeletion(_ profileID: ProfileID) async throws {
        guard !pendingSwitches.values.contains(where: {
            $0.replacement.configuration.profileID == profileID && $0.phase == .committing
        }), !engineSwitchOperationTabIDs.contains(where: { tabID in
            snapshot.tabs.first(where: { $0.id == tabID })?.profileID == profileID
        }) else {
            throw GargantuaRuntimeError.unavailable(
                "Engine-switch commit is in progress for this profile"
            )
        }
        deletingProfileIDs.insert(profileID)
        if newTabEngineChoice?.profileID == profileID { newTabEngineChoice = nil }
        cancelMediaPermissionRequests { $0.profileID == profileID }
        let liveSnapshot = await runtime?.snapshot() ?? snapshot
        let tabIDs = Set(liveSnapshot.tabs.filter { $0.profileID == profileID }.map(\.id))
        let creations = tabIDs.compactMap { tabID -> Task<Void, Error>? in
            guard let creation = sessionCreationTasks.removeValue(forKey: tabID) else { return nil }
            creation.1.cancel()
            return creation.1
        }
        for tabID in tabIDs {
            localFiles.removeValue(forKey: tabID)
            await discardEngineSwitch(tabID)
            await sessionBridges.removeValue(forKey: tabID)?.close()
            if let session = sessions.removeValue(forKey: tabID) { await session.close() }
            loadedURLs.removeValue(forKey: tabID)
            initialNavigationRequests.removeValue(forKey: tabID)
            activeNavigationIDs.removeValue(forKey: tabID)
            lastFinishedNavigations.removeValue(forKey: tabID)
            engineEventTasks.removeValue(forKey: tabID)?.cancel()
        }
        chromiumExtensionSynchronizationTasks.removeValue(forKey: profileID)?.task.cancel()
        chromiumExtensionSynchronizationRevisions.removeValue(forKey: profileID)
        if let creation = proxyCreationTasks.removeValue(forKey: profileID) {
            creation.task.cancel()
            if let (proxy, _) = try? await creation.task.value { await proxy.stop() }
        }
        for creation in creations { _ = try? await creation.value }
        await waitForEngineSwitchDrain()
        await stopDashboardBroker(for: profileID)
        if let proxy = profileProxies.removeValue(forKey: profileID) { await proxy.stop() }
        proxyEndpoints.removeValue(forKey: profileID)
        if liveSnapshot.profiles.contains(where: { $0.id == profileID && !$0.isEphemeral }) {
            try await sharedNetworkCache?.removePartition(profileID.description)
            try await WebKitProfileStorage.removePersistentStore(profileID: profileID.rawValue)
        }
    }

    func profileDeletionDidFinish(_ profileID: ProfileID, succeeded: Bool) async {
        if succeeded, let runtime {
            let remaining = await runtime.snapshot()
            if activeProfileID == profileID {
                activeProfileID = nil
                clearSelectedTabInUI()
                showProfileChooser = true
            }
            if privateReturnProfileID == profileID { privateReturnProfileID = nil }
            snapshot = remaining
            let live = Set(remaining.tabs.map(\.id))
            settingsTabs = settingsTabs.filter { live.contains($0.key) }
            agentTabs = agentTabs.filter { live.contains($0.key) }
            tabOpeners = tabOpeners.filter { live.contains($0.key) }
        }
        deletingProfileIDs.remove(profileID)
    }

    private func cancelMediaPermissionRequests(
        where shouldCancel: (EngineMediaPermissionRequest) -> Bool
    ) {
        let activeIDs = activeMediaPermissionWaiter.map { shouldCancel($0.request) ? [$0.request.id] : [] } ?? []
        let queuedIDs = mediaPermissionQueue.filter { shouldCancel($0.request) }.map(\.request.id)
        for requestID in activeIDs + queuedIDs {
            completeMediaPermission(requestID: requestID, decision: .deny)
        }
    }

    // MARK: Internals

    private func observeRuntime(_ runtime: GargantuaRuntime) {
        runtimeEventsTask = Task { [weak self] in
            let stream = await runtime.events()
            for await event in stream {
                guard !Task.isCancelled, let self, !self.recoveringService else { return }
                switch event {
                case let .stateChanged(snapshot):
                    self.cloud?.localChange()
                    self.snapshot = snapshot
                    if !self.isEditingAddress { self.syncAddress() }
                    await self.applyRemoteNavigationIfNeeded(snapshot)
                case let .profileSelectionRequired(id, request, decision):
                    let suggested: RenderingEngineID?
                    let allowed: Set<ProfileID>
                    if case let .requiresUserSelection(profileIDs, engine, _) = decision {
                        suggested = engine
                        allowed = Set(profileIDs)
                    } else {
                        suggested = nil
                        allowed = []
                    }
                    let pending = PendingExternalOpen(
                        id: id,
                        request: request,
                        suggestedEngine: suggested,
                        allowedProfileIDs: allowed,
                        expiresAt: Date().addingTimeInterval(Self.externalSelectionLifetime)
                    )
                    if self.pendingExternalOpen == nil {
                        // A cold launch may already be presenting the ordinary profile chooser.
                        // Show exactly one consent surface; the external chooser provides its own
                        // explicit create-profile path when no profile exists yet.
                        self.showProfileChooser = false
                        self.pendingExternalOpen = pending
                    } else if self.externalSelectionQueue.count + 1 < Self.maximumPendingExternalSelections {
                        self.externalSelectionQueue.append(pending)
                    } else {
                        self.alertMessage = "外部URL選択要求が上限に達したため、新しい要求を拒否しました。"
                    }
                case .serverStopRequested:
                    await self.automationServer?.stop()
                    self.automationServer = nil
                    self.automationEndpoint = nil
                    if let instanceID = self.automationInstanceID {
                        LocalAutomationDiscovery.remove(ifOwnedBy: instanceID, from: self.automationDiscoveryURL)
                        self.automationInstanceID = nil
                        self.automationDiscoveryURL = nil
                    }
                }
            }
        }
    }

    private func applyRemoteNavigationIfNeeded(_ snapshot: BrowserStateSnapshot) async {
        for tab in snapshot.tabs where tab.loadingState == .loading && tab.replaySafety == .safeGET {
            guard let url = tab.url, loadedURLs[tab.id] != url else { continue }
            do {
                if sessions[tab.id] == nil {
                    initialNavigationRequests[tab.id] = .init(
                        url: url,
                        transition: .external,
                        historyPolicy: .record
                    )
                    try await ensureSession(for: tab.id)
                } else {
                    loadedURLs[tab.id] = url
                    try await sessions[tab.id]?.navigate(.init(
                        url: url,
                        transition: .external,
                        historyPolicy: .record
                    ))
                }
            } catch { alertMessage = error.localizedDescription }
        }
    }

    private func ensureSession(for tabID: TabID) async throws {
        guard !isShuttingDown, !recoveringService else { throw RenderingEngineError.sessionClosed }
        if let profileID = snapshot.tabs.first(where: { $0.id == tabID })?.profileID,
           deletingProfileIDs.contains(profileID) {
            throw RenderingEngineError.sessionClosed
        }
        if sessions[tabID] != nil { return }
        if let existing = sessionCreationTasks[tabID] {
            try await existing.1.value
            return
        }
        let operationID = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { throw CancellationError() }
            try Task.checkCancellation()
            try await self.createSession(for: tabID)
        }
        sessionCreationTasks[tabID] = (operationID, task)
        do {
            try await task.value
            if sessionCreationTasks[tabID]?.0 == operationID {
                sessionCreationTasks.removeValue(forKey: tabID)
            }
        } catch {
            if sessionCreationTasks[tabID]?.0 == operationID {
                sessionCreationTasks.removeValue(forKey: tabID)
            }
            if let runtime,
               let tab = (await runtime.snapshot()).tabs.first(where: { $0.id == tabID }),
               tab.url?.scheme?.lowercased() == "gargantua-dashboard" {
                await stopDashboardBrokerIfUnused(for: tab.profileID)
            }
            throw error
        }
    }

    private func requireDashboardEngine(_ engineID: RenderingEngineID) throws {
        guard let adapter = engineRegistry.adapter(for: engineID), adapter.isAvailable else {
            throw RenderingEngineError.unavailable(
                engineRegistry.adapter(for: engineID)?.unavailabilityReason ?? "Engine unavailable"
            )
        }
        let capabilities = adapter.descriptor.capabilities
        guard capabilities.contains(.dashboardRendering), capabilities.contains(.dashboardAPI) else {
            throw RenderingEngineError.unsupportedCapability(.dashboardRendering)
        }
    }

    private func createSession(for tabID: TabID) async throws {
        guard let runtime, let tab = (await runtime.snapshot()).tabs.first(where: { $0.id == tabID }) else {
            throw BrowserCoreError.missingTab(tabID)
        }
        let session = try await makeSession(for: tab, engineID: tab.engineID)
        guard !isShuttingDown, !Task.isCancelled else {
            await session.close()
            throw RenderingEngineError.sessionClosed
        }
        do {
            let channel = try await runtime.core.bindSession(for: tab)
            guard !isShuttingDown, !Task.isCancelled, !deletingProfileIDs.contains(tab.profileID) else {
                await channel.close()
                throw RenderingEngineError.sessionClosed
            }
            sessionBridges[tabID] = channel
        } catch {
            await session.close()
            throw error
        }
        session.eventHandler = eventHandler(tabID: tabID, sessionID: session.sessionID, pendingPlanID: nil)
        sessions[tabID] = session
        if session.configuration.dashboard != nil {
            (session as? any DashboardAPIEngineSession)?.isDashboardAPIEnabled = true
        }
        do {
            if let url = tab.url {
                loadedURLs[tabID] = url
                let initial = initialNavigationRequests.removeValue(forKey: tabID)
                guard initial != nil || tab.replaySafety == .safeGET else {
                    alertMessage = "フォームを自動で再送しません。アドレスを確認してから開き直してください。"
                    return
                }
                let request = initial ?? EngineNavigationRequest(url: url, historyPolicy: .suppress)
                try await session.navigate(request)
            }
        } catch {
            (session as? any DashboardAPIEngineSession)?.isDashboardAPIEnabled = false
            await sessionBridges.removeValue(forKey: tabID)?.close()
            sessions.removeValue(forKey: tabID)
            loadedURLs.removeValue(forKey: tabID)
            await session.close()
            throw error
        }
    }

    private func makeSession(for tab: BrowserTab, engineID: RenderingEngineID) async throws -> any RenderingEngineSession {
        guard !isShuttingDown, !deletingProfileIDs.contains(tab.profileID), let runtime else {
            throw RenderingEngineError.sessionClosed
        }
        let liveSnapshot = await runtime.snapshot()
        guard let profile = liveSnapshot.profiles.first(where: { $0.id == tab.profileID }),
              let adapter = engineRegistry.adapter(for: engineID), adapter.isAvailable else {
            throw RenderingEngineError.unavailable(engineRegistry.adapter(for: engineID)?.unavailabilityReason ?? "Engine unavailable")
        }
        let profileRoot = await runtime.profileStorageRoot(profile.id)
        let dashboardConfiguration: EngineDashboardConfiguration?
        if tab.url?.scheme?.lowercased() == "gargantua-dashboard" {
            let capabilities = adapter.descriptor.capabilities
            guard capabilities.contains(.dashboardRendering), capabilities.contains(.dashboardAPI),
                  let dashboard = liveSnapshot.dashboards.first(where: { $0.profileID == profile.id }) else {
                throw RenderingEngineError.unsupportedCapability(.dashboardRendering)
            }
            let root = dashboardAssetRoot(profileRoot: profileRoot, dashboard: dashboard)
            let transport = try await dashboardTransport(
                profileID: profile.id,
                dashboard: dashboard,
                root: root
            )
            guard let value = EngineDashboardConfiguration(
                dashboardID: dashboard.id,
                profileID: profile.id,
                assetRevision: dashboard.assetRevision,
                logicalBaseURL: transport.logicalBaseURL,
                transportBaseURL: transport.transportBaseURL
            ) else {
                throw RenderingEngineError.invalidResponse
            }
            dashboardConfiguration = value
        } else {
            dashboardConfiguration = nil
        }
        let proxy = profile.isEphemeral ? nil : try await engineProxy(for: profile.id)
        var contentPreferences = EngineContentPreferences(profile: profile, engineID: engineID)
        if profile.isEphemeral { contentPreferences.extensionsEnabled = false }
        let developerToolsEnabled = engineID == .chromium
            ? profile.browserSettings.chrome.developerToolsEnabled
            : profile.browserSettings.webKit.developerToolsEnabled
        let session = try await adapter.makeSession(configuration: .init(
            tabID: tab.id,
            profileID: profile.id,
            isEphemeral: profile.isEphemeral,
            storageRoot: profileRoot,
            proxy: proxy,
            enablesDeveloperTools: developerToolsEnabled && !profile.isEphemeral,
            contentPreferences: contentPreferences,
            dashboard: dashboardConfiguration
        ))
        do {
            try await synchronizeChromiumExtensions(
                in: session,
                profile: profile,
                dashboardConfiguration: dashboardConfiguration,
                runtime: runtime
            )
        } catch {
            await session.close()
            throw error
        }
        guard !isShuttingDown, !deletingProfileIDs.contains(tab.profileID), !Task.isCancelled else {
            await session.close()
            throw RenderingEngineError.sessionClosed
        }
        if dashboardConfiguration != nil {
            guard let dashboardSession = session as? any DashboardAPIEngineSession else {
                await session.close()
                throw RenderingEngineError.unsupportedCapability(.dashboardAPI)
            }
            dashboardSession.dashboardAPIHandler = self
            dashboardSession.isDashboardAPIEnabled = false
        }
        if let webKit = session as? WebKitEngineSession {
            webKit.permissionHandler = self
            if !profile.isEphemeral { webKit.downloadHandler = self }
        } else if let chromium = session as? ChromiumEngineSession {
            chromium.permissionHandler = self
            if !profile.isEphemeral { chromium.downloadHandler = self }
        }
        return session
    }

    private func synchronizeChromiumExtensions(
        in session: any RenderingEngineSession,
        profile: BrowserProfile,
        dashboardConfiguration: EngineDashboardConfiguration?,
        runtime: GargantuaRuntime
    ) async throws {
        guard session.engineID == .chromium,
              !profile.isEphemeral,
              dashboardConfiguration == nil,
              let loader = session as? any ChromiumExtensionLoadingSession,
              engineRegistry.adapter(for: .chromium)?.descriptor.capabilities
                .contains(.chromiumExtensionLoading) == true else { return }

        let inventory = try await runtime.extensionInventory(profileID: profile.id)
        let nativeExtensions = inventory.filter { item in
            item.installation.manifest.format == .chromium
                && item.profileBinding?.engineID == .chromium
        }.sorted {
            $0.installation.manifest.id.rawValue < $1.installation.manifest.id.rawValue
        }
        let revision = ([profile.browserSettings.chrome.extensionsEnabled.description] + nativeExtensions.map { item in
            let binding = item.profileBinding
            return [
                item.installation.manifest.id.rawValue,
                item.installation.root.standardizedFileURL.path,
                String(item.installation.updatedAt.timeIntervalSinceReferenceDate),
                binding?.isEnabled.description ?? "false",
                binding?.engineID?.rawValue ?? "none",
            ].joined(separator: "|")
        }).joined(separator: "\n")
        if chromiumExtensionSynchronizationRevisions[profile.id] == revision { return }
        if let pending = chromiumExtensionSynchronizationTasks[profile.id] {
            try await pending.task.value
            if pending.revision == revision,
               chromiumExtensionSynchronizationRevisions[profile.id] == revision {
                return
            }
        }

        let task = Task { @MainActor in
            try await loader.disableAllUnpackedExtensions()
            for item in nativeExtensions {
                let enabled = profile.browserSettings.chrome.extensionsEnabled
                    && item.profileBinding?.isEnabled == true
                _ = try await loader.setUnpackedExtension(
                    at: item.installation.root,
                    enabled: enabled
                )
            }
            chromiumExtensionSynchronizationRevisions[profile.id] = revision
        }
        chromiumExtensionSynchronizationTasks[profile.id] = .init(revision: revision, task: task)
        defer {
            if chromiumExtensionSynchronizationTasks[profile.id]?.revision == revision {
                chromiumExtensionSynchronizationTasks.removeValue(forKey: profile.id)
            }
        }
        try await task.value
    }

    private func waitForEngineSwitchDrain() async {
        guard activeEngineSwitchCount > 0 else { return }
        await withCheckedContinuation { continuation in
            engineSwitchDrainWaiters.append(continuation)
        }
    }

    private func recreateSessions(profileID: ProfileID, engineID: RenderingEngineID) async throws {
        guard !pendingSwitches.values.contains(where: {
            $0.replacement.configuration.profileID == profileID
                && $0.replacement.engineID == engineID
        }), !engineSwitchOperationTabIDs.contains(where: { tabID in
            snapshot.tabs.first(where: { $0.id == tabID })?.profileID == profileID
        }) else {
            throw GargantuaRuntimeError.unavailable("ブラウザ切替の完了後に設定を変更してください。")
        }

        let liveSnapshot = await runtime?.snapshot() ?? snapshot
        let affectedTabIDs: Set<TabID> = Set(liveSnapshot.tabs.compactMap { tab -> TabID? in
            guard tab.profileID == profileID,
                  tab.engineID == engineID,
                  sessions[tab.id] != nil || sessionCreationTasks[tab.id] != nil else { return nil }
            return tab.id
        })
        let creations: [Task<Void, Error>] = affectedTabIDs.compactMap { tabID -> Task<Void, Error>? in
            guard let creation = sessionCreationTasks.removeValue(forKey: tabID) else { return nil }
            creation.1.cancel()
            return creation.1
        }
        for tabID in affectedTabIDs {
            await sessionBridges.removeValue(forKey: tabID)?.close()
            if let session = sessions.removeValue(forKey: tabID) { await session.close() }
            loadedURLs.removeValue(forKey: tabID)
            initialNavigationRequests.removeValue(forKey: tabID)
            activeNavigationIDs.removeValue(forKey: tabID)
            lastFinishedNavigations.removeValue(forKey: tabID)
            engineEventTasks.removeValue(forKey: tabID)?.cancel()
        }
        for creation in creations { _ = try? await creation.value }
        snapshot = await runtime?.snapshot() ?? snapshot
        for tabID in affectedTabIDs where snapshot.tabs.contains(where: { $0.id == tabID }) {
            try await ensureSession(for: tabID)
        }
    }

    private func engineProxy(for profileID: ProfileID) async throws -> EngineProxyConfiguration? {
        guard !isShuttingDown, !deletingProfileIDs.contains(profileID) else {
            throw RenderingEngineError.sessionClosed
        }
        if let endpoint = proxyEndpoints[profileID] {
            return .init(host: endpoint.host, port: endpoint.port, bearerToken: endpoint.bearerToken)
        }
        guard let networkService else { return nil }
        let creation: ProxyCreation
        if let existing = proxyCreationTasks[profileID] {
            creation = existing
        } else {
            let id = UUID()
            let task = Task { @MainActor () throws -> (LoopbackHTTPProxy, LoopbackHTTPProxy.Endpoint) in
                let proxy = LoopbackHTTPProxy(
                    networkService: networkService,
                    profilePartition: profileID.description
                )
                do {
                    let endpoint = try await proxy.start()
                    try Task.checkCancellation()
                    return (proxy, endpoint)
                } catch {
                    await proxy.stop()
                    throw error
                }
            }
            creation = ProxyCreation(id: id, task: task)
            proxyCreationTasks[profileID] = creation
        }
        do {
            let (proxy, endpoint) = try await creation.task.value
            if let installed = profileProxies[profileID],
               let installedEndpoint = proxyEndpoints[profileID] {
                if installed !== proxy { await proxy.stop() }
                return .init(
                    host: installedEndpoint.host,
                    port: installedEndpoint.port,
                    bearerToken: installedEndpoint.bearerToken
                )
            }
            guard proxyCreationTasks[profileID]?.id == creation.id,
                  !isShuttingDown,
                  !deletingProfileIDs.contains(profileID) else {
                await proxy.stop()
                throw RenderingEngineError.sessionClosed
            }
            proxyCreationTasks.removeValue(forKey: profileID)
            profileProxies[profileID] = proxy
            proxyEndpoints[profileID] = endpoint
            return .init(host: endpoint.host, port: endpoint.port, bearerToken: endpoint.bearerToken)
        } catch {
            if proxyCreationTasks[profileID]?.id == creation.id {
                proxyCreationTasks.removeValue(forKey: profileID)
            }
            throw error
        }
    }

    private func eventHandler(
        tabID: TabID,
        sessionID: UUID,
        pendingPlanID: EngineSwitchID?
    ) -> EngineEventHandler {
        { [weak self] event in
            guard let self else { return }
            let predecessor = self.engineEventTasks[tabID]
            let task = Task { @MainActor [weak self] in
                await predecessor?.value
                guard let self else { return }
                await self.handleEngineEvent(
                    event,
                    tabID: tabID,
                    sessionID: sessionID,
                    pendingPlanID: pendingPlanID
                )
            }
            self.engineEventTasks[tabID] = task
        }
    }

    private func handleEngineEvent(
        _ event: EngineEvent,
        tabID: TabID,
        sessionID: UUID,
        pendingPlanID: EngineSwitchID?
    ) async {
        guard !isShuttingDown, !recoveringService, !Task.isCancelled, let runtime else { return }
        let pendingSwitch = pendingPlanID != nil && sessions[tabID]?.sessionID != sessionID
        let channel = sessionBridges[tabID]
        if !pendingSwitch, sessions[tabID]?.sessionID != sessionID || channel == nil { return }
        if let pendingPlanID, pendingSwitch {
            guard let pending = pendingSwitches[tabID],
                  pending.plan.id == pendingPlanID,
                  pending.replacement.sessionID == sessionID else { return }
        }
        switch event {
        case let .navigationStarted(navigation):
            if !pendingSwitch, let channel,
               let tab = (await runtime.snapshot()).tabs.first(where: { $0.id == tabID }) {
                // A new link from the original page replaces its local forward history.
                if navigation.transition != .reload, let browser = localFiles[tabID], browser.url == nil {
                    localFiles.removeValue(forKey: tabID)
                }
                // Following a link in the original page retires its candidate immediately.
                if let candidate = pendingSwitches[tabID], candidate.phase != .committing {
                    await discardEngineSwitch(tabID)
                    guard sessions[tabID]?.sessionID == sessionID else { return }
                }
                activeNavigationIDs[tabID] = navigation.id
                // Mark this as engine-originated before publishing Core state; otherwise the state
                // observer would mistake it for an automation command and navigate a second time.
                loadedURLs[tabID] = navigation.url
                do {
                    try await channel.begin(navigation.id, replaySafety: navigation.replaySafety)
                    try await runtime.updateNavigation(
                        tabID: tabID,
                        url: navigation.url,
                        title: tab.title,
                        loadingState: .loading,
                        navigationID: navigation.id,
                        replaySafety: navigation.replaySafety,
                        session: channel
                    )
                } catch { alertMessage = error.localizedDescription }
            }

        case let .navigationRedirected(navigation, _):
            guard !pendingSwitch, activeNavigationIDs[tabID] == navigation.id,
                  let tab = (await runtime.snapshot()).tabs.first(where: { $0.id == tabID }) else { break }
            loadedURLs[tabID] = navigation.url
            do {
                try await runtime.updateNavigation(
                    tabID: tabID,
                    url: navigation.url,
                    title: tab.title,
                    loadingState: .loading,
                    navigationID: navigation.id,
                    replaySafety: navigation.replaySafety,
                    session: channel
                )
            } catch { alertMessage = error.localizedDescription }

        case let .navigationCommitted(navigation) where pendingSwitch:
            guard var pending = pendingSwitches[tabID], pending.phase == .loading,
                  navigation.id == pending.documentID, navigation.url == pending.plan.url,
                  navigation.replaySafety == .safeGET else {
                await discardEngineSwitch(tabID)
                alertMessage = "切替先が予定したページと異なるため、元のページを保持しました。"
                return
            }
            pending.phase = .ready
            pendingSwitches[tabID] = pending

        case let .navigationCommitted(navigation):
            guard !pendingSwitch, activeNavigationIDs[tabID] == navigation.id,
                  let tab = (await runtime.snapshot()).tabs.first(where: { $0.id == tabID }) else { break }
            loadedURLs[tabID] = navigation.url
            do {
                try await runtime.updateNavigation(
                    tabID: tabID,
                    url: navigation.url,
                    title: tab.title,
                    loadingState: .interactive,
                    navigationID: navigation.id,
                    replaySafety: navigation.replaySafety,
                    session: channel
                )
            } catch { alertMessage = error.localizedDescription }

        case let .navigationFinished(navigation, title):
            if let pendingPlanID,
               var pending = pendingSwitches[tabID],
               pending.plan.id == pendingPlanID,
               pending.replacement.sessionID == sessionID,
               pending.phase != .committing {
                guard pending.phase == .ready, navigation.id == pending.documentID,
                      navigation.url == pending.plan.url, navigation.replaySafety == .safeGET,
                      ContinuousClock.now < pending.deadline,
                      (pending.replacement as? any MacEngineSurfaceProviding)?.nativeView != nil else {
                    await discardEngineSwitch(tabID)
                    alertMessage = "切替先の表示を確認できなかったため、元のページを保持しました。"
                    return
                }
                pending.timeout.cancel()
                pending.phase = .committing
                pendingSwitches[tabID] = pending
                let plan = pending.plan
                let replacement = pending.replacement
                do {
                    let currentSnapshot = await runtime.snapshot()
                    let resolvedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let committedTitle = resolvedTitle?.isEmpty == false
                        ? resolvedTitle!
                        : (currentSnapshot.tabs.first(where: { $0.id == tabID })?.title
                            ?? navigation.url.host ?? "")
                    let dashboardExpectation = replacement.configuration.dashboard.map {
                        DashboardRevisionExpectation(
                            profileID: $0.profileID,
                            dashboardID: $0.dashboardID,
                            assetRevision: $0.assetRevision
                        )
                    }
                    let targetChannel = try await runtime.commitLiveSwitch(
                        plan, expectedDashboard: dashboardExpectation, navigation: navigation, title: committedTitle
                    )
                    guard !isShuttingDown,
                          let current = pendingSwitches[tabID],
                          current.plan.id == plan.id,
                          current.replacement.sessionID == replacement.sessionID,
                          current.phase == .committing else {
                        return
                    }
                    let old = sessions[tabID]
                    (old as? any DashboardAPIEngineSession)?.isDashboardAPIEnabled = false
                    sessionBridges[tabID] = targetChannel
                    replacement.eventHandler = eventHandler(
                        tabID: tabID, sessionID: replacement.sessionID, pendingPlanID: nil
                    )
                    sessions[tabID] = replacement
                    (replacement as? any DashboardAPIEngineSession)?.isDashboardAPIEnabled = true
                    loadedURLs[tabID] = navigation.url
                    activeNavigationIDs.removeValue(forKey: tabID)
                    lastFinishedNavigations[tabID] = navigation
                    pendingSwitches.removeValue(forKey: tabID)
                    deferredSwitchTitles.removeValue(forKey: tabID)
                    if let old { await old.close() }
                } catch {
                    if let current = pendingSwitches[tabID],
                       current.plan.id == plan.id,
                       current.replacement.sessionID == replacement.sessionID {
                        await discardEngineSwitch(tabID)
                    }
                    alertMessage = error.localizedDescription
                }
            } else {
                guard activeNavigationIDs[tabID] == navigation.id else { break }
                let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedTitle = trimmedTitle?.isEmpty == false
                    ? trimmedTitle!
                    : (navigation.url.host ?? navigation.url.absoluteString)
                let recordable = ["http", "https"].contains(navigation.url.scheme?.lowercased() ?? "")
                let transition = navigation.historyPolicy == .record && recordable
                    ? navigation.transition
                    : nil
                do {
                    try await runtime.updateNavigation(
                        tabID: tabID,
                        url: navigation.url,
                        title: resolvedTitle,
                        loadingState: .complete,
                        transition: transition,
                        navigationID: navigation.id,
                        replaySafety: navigation.replaySafety,
                        session: channel
                    )
                    lastFinishedNavigations[tabID] = navigation
                    activeNavigationIDs.removeValue(forKey: tabID)
                    loadedURLs[tabID] = navigation.url
                } catch { alertMessage = error.localizedDescription }
            }

        case let .navigationFailed(navigation, message):
            if let pendingPlanID,
               let pending = pendingSwitches[tabID],
               pending.plan.id == pendingPlanID,
               pending.replacement.sessionID == sessionID {
                await discardEngineSwitch(tabID)
            } else if let navigation, !pendingSwitch,
                      activeNavigationIDs[tabID] == navigation.id,
                      let tab = (await runtime.snapshot()).tabs.first(where: { $0.id == tabID }) {
                do {
                    try await runtime.updateNavigation(
                        tabID: tabID,
                        url: navigation.url,
                        title: tab.title,
                        loadingState: .failed,
                        navigationID: navigation.id,
                        replaySafety: navigation.replaySafety,
                        session: channel
                    )
                    activeNavigationIDs.removeValue(forKey: tabID)
                } catch { alertMessage = error.localizedDescription }
            }
            alertMessage = message

        case let .processTerminated(reason):
            if let pending = pendingSwitches[tabID], pending.phase != .committing {
                await discardEngineSwitch(tabID)
            }
            if !pendingSwitch, let tab = snapshot.tabs.first(where: { $0.id == tabID }),
               let url = loadedURLs[tabID] ?? tab.url {
                do {
                    try await runtime.updateNavigation(
                        tabID: tabID, url: url, title: tab.title, loadingState: .crashed,
                        navigationID: activeNavigationIDs[tabID] ?? lastFinishedNavigations[tabID]?.id,
                        replaySafety: tab.replaySafety, session: channel
                    )
                } catch { alertMessage = error.localizedDescription }
            }
            alertMessage = reason

        case let .stateChanged(state) where pendingSwitch && (state == .crashed || state == .closed):
            if let pendingPlanID,
               let pending = pendingSwitches[tabID],
               pending.plan.id == pendingPlanID,
               pending.replacement.sessionID == sessionID {
                await discardEngineSwitch(tabID)
                alertMessage = "切替先のブラウザが読み込み中に終了しました。"
            }

        case .faviconChanged:
            if !pendingSwitch { objectWillChange.send() }

        case let .titleChanged(title, navigationID):
            guard !pendingSwitch, !title.isEmpty, let navigationID,
                  navigationID == (activeNavigationIDs[tabID] ?? lastFinishedNavigations[tabID]?.id) else { return }
            if pendingSwitches[tabID] != nil || engineSwitchOperationTabIDs.contains(tabID) {
                deferredSwitchTitles[tabID] = (sessionID, navigationID, title)
                return
            }
            guard let tab = await runtime.core.tab(id: tabID),
                  sessions[tabID]?.sessionID == sessionID, let url = tab.url, title != tab.title else { return }
            let finished = lastFinishedNavigations[tabID]
            let updatesRecordedHistory = finished?.id == navigationID
                && finished?.historyPolicy == .record
                && ["http", "https"].contains(url.scheme?.lowercased() ?? "")
            do {
                try await runtime.updateNavigation(
                    tabID: tabID,
                    url: url,
                    title: title,
                    loadingState: tab.loadingState,
                    transition: updatesRecordedHistory ? finished?.transition : nil,
                    navigationID: navigationID,
                    replaySafety: finished?.id == navigationID ? finished?.replaySafety : nil,
                    session: channel
                )
            } catch { alertMessage = error.localizedDescription }

        case let .popupRequested(url):
            guard !pendingSwitch,
                  let sourceTab = (await runtime.snapshot()).tabs.first(where: { $0.id == tabID }),
                  !showingTool, selectedTabID == tabID, localFiles[tabID]?.url == nil, url.user == nil, url.password == nil,
                  ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { break }
            do {
                let tab = try await runtime.openTab(
                    profileID: sourceTab.profileID,
                    url: url,
                    engineID: sourceTab.engineID
                )
                initialNavigationRequests[tab.id] = .init(
                    url: url,
                    transition: .link,
                    historyPolicy: .record
                )
                selectBrowserTabInUI(tab.id)
                try await ensureSession(for: tab.id)
            } catch { alertMessage = error.localizedDescription }

        default:
            break
        }
    }

    private func startCloudSync(_ runtime: GargantuaRuntime, root: URL) async {
        guard let repository = await runtime.repository as? SQLiteBrowserRepository else { return }
        let sync = CloudSyncController(connection: repository.connection, root: root)
        sync.didReceive = { [weak self] in
            guard let self else { return }
            let incoming = try await runtime.refreshSynchronizedProfiles()
            if let cached = self.avatarSource,
               incoming.profiles.first(where: { $0.id == self.activeProfileID })?.appearance.avatar.imageData != cached.square {
                self.avatarSource = nil
            }
            for profile in incoming.profiles where !profile.isEphemeral {
                if !incoming.dashboards.contains(where: { $0.profileID == profile.id }) {
                    try await self.ensureDashboard(for: profile)
                }
            }
            self.snapshot = try await runtime.core.checkedSnapshot()
            await self.refreshProfileIntegrations()
        }
        sync.localHomes = {
            let state = try await runtime.core.checkedSnapshot()
            let resources = Self.applicationResourceBundle
            var homes = [LocalHome]()
            for profile in state.profiles where !profile.isEphemeral {
                guard let dashboard = state.dashboards.first(where: { $0.profileID == profile.id }) else { continue }
                let root = await runtime.profileStorageRoot(profile.id)
                let assets = ProfileDashboardSource.rootURL(profileRoot: root, assetRevision: dashboard.assetRevision)
                try Task.checkCancellation()
                do {
                    let package = try await Task.detached {
                        try HomePackage.capture(root: assets, name: dashboard.name, template: resources)
                    }.value
                    homes.append(.captured(profile.id, package))
                } catch {
                    homes.append(.unavailable)
                }
            }
            return homes
        }
        sync.installHome = { [weak self] home, package in
            guard let self else { throw CancellationError() }
            try self.requireDashboardUpdateIsAvailable(profileID: home.id)
            let staging = try await Task.detached { try package.extract() }.value
            defer { try? FileManager.default.removeItem(at: staging) }
            _ = try await runtime.importDashboardAssets(profileID: home.id, from: staging, name: package.name)
            try await self.refreshDashboardSessions(profileID: home.id)
        }
        cloud = sync
        sync.resume()
    }

    func openSharedTab(_ profileID: ProfileID, url: URL) async {
        guard let runtime, let profile = snapshot.profiles.first(where: { $0.id == profileID && !$0.isEphemeral }),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.user == nil, url.password == nil else { return }
        do {
            let tab = try await runtime.openTab(profileID: profileID, url: url, engineID: profile.preferredEngine)
            initialNavigationRequests[tab.id] = .init(url: url, transition: .link, historyPolicy: .record)
            do {
                try await ensureSession(for: tab.id)
                try await runtime.selectTab(tab.id)
            } catch {
                initialNavigationRequests.removeValue(forKey: tab.id)
                await sessionBridges.removeValue(forKey: tab.id)?.close()
                if let session = sessions.removeValue(forKey: tab.id) { await session.close() }
                try? await runtime.closeTab(tab.id)
                throw error
            }
            snapshot = await runtime.snapshot()
            activeProfileID = profileID
            selectBrowserTabInUI(tab.id)
            showProfileChooser = false
            syncAddress()
            await refreshProfileIntegrations()
        } catch { alertMessage = error.localizedDescription }
    }

    /// Only RGB bytes and a resolved mode cross from the shared shell.
    /// The starter's editable HTML, JS and CSS stay byte-identical on disk.
    @MainActor struct LauncherColors: Equatable {
        let dark: Bool
        let accent: [UInt8]
        let surface: [UInt8]
        let text: [UInt8]

        init?(_ values: [String: Any]) {
            guard let dark = values["dark"] as? Bool,
                  let accent = values["accent"] as? [UInt8], accent.count == 3,
                  let surface = values["surface"] as? [UInt8], surface.count == 3,
                  let text = values["text"] as? [UInt8], text.count == 3 else { return nil }
            self.dark = dark
            self.accent = accent
            self.surface = surface
            self.text = text
        }

        private static let assets: [String: Data] = {
            let bundle = BrowserAppModel.applicationResourceBundle
            var result = [String: Data]()
            for name in ["index.html", "dashboard.js", "dashboard.css", "appearance.css"] {
                if let url = bundle.url(forResource: name, withExtension: nil, subdirectory: "DefaultDashboard")
                    ?? bundle.url(forResource: name, withExtension: nil) {
                    result[name] = try? Data(contentsOf: url)
                }
            }
            return result
        }()

        var stylesheet: DashboardAssetBroker.StarterStylesheet? {
            guard let html = Self.assets["index.html"], let script = Self.assets["dashboard.js"],
                  let css = Self.assets["dashboard.css"], let rules = Self.assets["appearance.css"] else { return nil }
            func rgb(_ channels: [UInt8]) -> String {
                "rgb(\(channels.map(String.init).joined(separator: ",")))"
            }
            var addition = Data("""

            :root {
              color-scheme: \(dark ? "dark" : "light");
              --accent: \(rgb(accent));
              --surface: \(rgb(surface));
              --text: \(rgb(text));
            }

            """.utf8)
            addition.append(rules)
            return .init(html: html, script: script, css: css, addition: addition)
        }
    }

    func updateLauncherColors(_ colors: LauncherColors, profileID: ProfileID) {
        guard usesDesktopUI, profileID == activeProfileID,
              launcherPalette?.profile != profileID || launcherPalette?.colors != colors else { return }
        launcherPalette = (profileID, colors)
        guard let lease = dashboardBrokers[profileID], lease.assetRevision == Self.bundledDashboardRevision,
              let stylesheet = colors.stylesheet else { return }
        Task { [weak self] in
            guard let self, self.launcherPalette?.profile == profileID, self.launcherPalette?.colors == colors,
                  await lease.broker.setStarterStylesheet(stylesheet), !self.isShuttingDown,
                  self.dashboardBrokers[profileID]?.broker === lease.broker else { return }
            // Refresh only the matching local stylesheet. No CSS or paths
            // enter this fixed script. A search or open site editor survives.
            let openLaunchers = self.sessions.values.filter {
                $0.configuration.profileID == profileID &&
                    $0.configuration.dashboard?.dashboardID == lease.dashboardID &&
                    $0.configuration.dashboard?.assetRevision == lease.assetRevision
            }
            for session in openLaunchers {
                await (session as? any DashboardAPIEngineSession)?.refreshLauncherStylesheet()
            }
        }
    }

    private func ensureDashboard(for profile: BrowserProfile) async throws {
        guard let runtime, !profile.isEphemeral else { return }
        let requestedPermissions: Set<PermissionScope> = [
            .bookmarksRead, .historyRead, .launcherRead, .launcherWrite,
            .workspaceRead, .workspaceWrite, .tabsRead,
            .structuredDataRead, .structuredDataWrite, .agentOperate,
        ]
        if let existing = (await runtime.snapshot()).dashboards.first(where: { $0.profileID == profile.id }) {
            if requestedPermissions.isSubset(of: existing.requestedPermissions) { return }
            _ = try await runtime.configureDashboard(
                profileID: profile.id,
                name: existing.name,
                entryPoint: existing.entryPoint,
                assetRevision: existing.assetRevision,
                requestedPermissions: existing.requestedPermissions.union(requestedPermissions),
                grantedPermissions: existing.assetRevision.hasPrefix("starter-")
                    ? existing.grantedPermissions.union([.launcherRead, .launcherWrite])
                    : nil
            )
            return
        }
        try await installBundledDashboardAssets(profileID: profile.id)
        _ = try await runtime.configureDashboard(
            profileID: profile.id,
            assetRevision: Self.bundledDashboardRevision,
            requestedPermissions: requestedPermissions,
            grantedPermissions: [.launcherRead, .launcherWrite]
        )
    }

    /// Seeds a profile that has no dashboard yet. Existing profiles keep their editable source
    /// tree and are never overwritten by a later bundled-template revision.
    private func installBundledDashboardAssets(profileID: ProfileID) async throws {
        guard let runtime else { return }
        let resourceBundle = Self.applicationResourceBundle
        let profileRoot = await runtime.profileStorageRoot(profileID)
        let target = profileRoot.appendingPathComponent("Dashboards/Default", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        for (name, ext) in [("index", "html"), ("dashboard", "css"), ("dashboard", "js")] {
            let destination = target.appendingPathComponent("\(name).\(ext)")
            guard let source = resourceBundle.url(
                forResource: name,
                withExtension: ext,
                subdirectory: "DefaultDashboard"
            ) ?? resourceBundle.url(forResource: name, withExtension: ext) else {
                throw GargantuaRuntimeError.unavailable("Bundled dashboard resource is missing: \(name).\(ext)")
            }
            try Data(contentsOf: source).write(to: destination, options: .atomic)
        }
    }

    private func dashboardAssetRoot(profileRoot: URL, dashboard: DashboardDefinition) -> URL {
        ProfileDashboardSource.rootURL(
            profileRoot: profileRoot,
            assetRevision: dashboard.assetRevision
        )
    }

    private func dashboardTransport(
        profileID: ProfileID,
        dashboard: DashboardDefinition,
        root: URL
    ) async throws -> DashboardTransport {
        let normalizedRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        if let lease = dashboardBrokers[profileID],
           lease.dashboardID == dashboard.id,
           lease.assetRevision == dashboard.assetRevision,
           lease.root == normalizedRoot {
            return lease.transport
        }

        if let creation = dashboardBrokerCreationTasks[profileID],
           creation.dashboardID == dashboard.id,
           creation.assetRevision == dashboard.assetRevision,
           creation.root == normalizedRoot {
            let result = try await creation.task.value
            if let lease = dashboardBrokers[profileID],
               lease.dashboardID == dashboard.id,
               lease.assetRevision == dashboard.assetRevision,
               lease.root == normalizedRoot {
                return lease.transport
            }
            guard dashboardBrokerCreationTasks[profileID]?.id == creation.id else {
                await result.0.stop()
                throw RenderingEngineError.sessionClosed
            }
            return try await installDashboardBroker(
                result,
                profileID: profileID,
                dashboard: dashboard,
                root: normalizedRoot,
                creationID: creation.id
            )
        }

        if let stale = dashboardBrokerCreationTasks.removeValue(forKey: profileID) {
            stale.task.cancel()
            if let result = try? await stale.task.value { await result.0.stop() }
        }
        let creationID = UUID()
        let entryPoint = dashboard.entryPoint
        let task = Task { () throws -> (DashboardAssetBroker, DashboardTransport) in
            let broker = DashboardAssetBroker(
                profileID: profileID,
                root: normalizedRoot,
                entryPoint: entryPoint
            )
            do {
                return (broker, try await broker.start())
            } catch {
                await broker.stop()
                throw error
            }
        }
        dashboardBrokerCreationTasks[profileID] = DashboardBrokerCreation(
            id: creationID,
            dashboardID: dashboard.id,
            assetRevision: dashboard.assetRevision,
            root: normalizedRoot,
            task: task
        )
        do {
            let result = try await task.value
            if let lease = dashboardBrokers[profileID],
               lease.dashboardID == dashboard.id,
               lease.assetRevision == dashboard.assetRevision,
               lease.root == normalizedRoot {
                return lease.transport
            }
            return try await installDashboardBroker(
                result,
                profileID: profileID,
                dashboard: dashboard,
                root: normalizedRoot,
                creationID: creationID
            )
        } catch {
            if dashboardBrokerCreationTasks[profileID]?.id == creationID {
                dashboardBrokerCreationTasks.removeValue(forKey: profileID)
            }
            throw error
        }
    }

    private func installDashboardBroker(
        _ result: (DashboardAssetBroker, DashboardTransport),
        profileID: ProfileID,
        dashboard: DashboardDefinition,
        root: URL,
        creationID: UUID
    ) async throws -> DashboardTransport {
        guard dashboardBrokerCreationTasks[profileID]?.id == creationID,
              !isShuttingDown,
              !deletingProfileIDs.contains(profileID),
              let runtime,
              let current = (await runtime.snapshot()).dashboards.first(where: { $0.profileID == profileID }),
              current.id == dashboard.id,
              current.assetRevision == dashboard.assetRevision else {
            await result.0.stop()
            throw RenderingEngineError.sessionClosed
        }
        dashboardBrokerCreationTasks.removeValue(forKey: profileID)
        let previous = dashboardBrokers.updateValue(
            DashboardBrokerLease(
                dashboardID: dashboard.id,
                assetRevision: dashboard.assetRevision,
                root: root,
                broker: result.0,
                transport: result.1
            ),
            forKey: profileID
        )
        if dashboard.assetRevision == Self.bundledDashboardRevision, launcherPalette?.profile == profileID,
           let stylesheet = launcherPalette?.colors.stylesheet {
            await result.0.setStarterStylesheet(stylesheet)
        }
        if let previous, previous.broker !== result.0 { await previous.broker.stop() }
        startDashboardAssetMonitor(profileID: profileID, root: root)
        return result.1
    }

    private func startDashboardAssetMonitor(profileID: ProfileID, root: URL) {
        let normalizedRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        if dashboardAssetMonitors[profileID]?.root == normalizedRoot { return }
        dashboardAssetMonitors.removeValue(forKey: profileID)?.stop()
        let monitor = DashboardAssetChangeMonitor(root: normalizedRoot) { [weak self] in
            Task { @MainActor [weak self] in
                await self?.reloadDashboardSessions(profileID: profileID, root: normalizedRoot)
            }
        }
        guard monitor.start() else {
            alertMessage = "ランチャー正本の変更監視を開始できませんでした。手動の再読み込みは利用できます。"
            return
        }
        dashboardAssetMonitors[profileID] = monitor
    }

    private func reloadDashboardSessions(profileID: ProfileID, root: URL) async {
        guard !isShuttingDown,
              let lease = dashboardBrokers[profileID],
              lease.root == root else { return }
        let liveSnapshot = await runtime?.snapshot() ?? snapshot
        let tabIDs = liveSnapshot.tabs.compactMap { tab in
            tab.profileID == profileID && tab.url?.scheme?.lowercased() == "gargantua-dashboard"
                ? tab.id
                : nil
        }
        for tabID in tabIDs {
            guard let session = sessions[tabID],
                  session.configuration.dashboard?.assetRevision == lease.assetRevision else { continue }
            try? await session.reload()
        }
    }

    private func stopDashboardBrokerIfUnused(for profileID: ProfileID) async {
        guard dashboardBrokers[profileID] != nil || dashboardBrokerCreationTasks[profileID] != nil,
              !sessions.values.contains(where: {
                  $0.configuration.profileID == profileID && $0.configuration.dashboard != nil
              }),
              !pendingSwitches.values.contains(where: {
                  $0.replacement.configuration.profileID == profileID
                      && $0.replacement.configuration.dashboard != nil
              }) else { return }
        let liveSnapshot = await runtime?.snapshot() ?? snapshot
        let creatingDashboardSession = sessionCreationTasks.keys.contains { tabID in
            liveSnapshot.tabs.contains(where: {
                $0.id == tabID
                    && $0.profileID == profileID
                    && $0.url?.scheme?.lowercased() == "gargantua-dashboard"
            })
        }
        let switchingDashboardTab = engineSwitchOperationTabIDs.contains { tabID in
            liveSnapshot.tabs.contains(where: {
                $0.id == tabID
                    && $0.profileID == profileID
                    && $0.url?.scheme?.lowercased() == "gargantua-dashboard"
            })
        }
        guard !creatingDashboardSession,
              !switchingDashboardTab,
              !sessions.values.contains(where: {
                  $0.configuration.profileID == profileID && $0.configuration.dashboard != nil
              }),
              !pendingSwitches.values.contains(where: {
                  $0.replacement.configuration.profileID == profileID
                      && $0.replacement.configuration.dashboard != nil
              }) else { return }
        await stopDashboardBroker(for: profileID)
    }

    private func stopDashboardBroker(for profileID: ProfileID) async {
        dashboardAssetMonitors.removeValue(forKey: profileID)?.stop()
        if let creation = dashboardBrokerCreationTasks.removeValue(forKey: profileID) {
            creation.task.cancel()
            if let result = try? await creation.task.value { await result.0.stop() }
        }
        if let lease = dashboardBrokers.removeValue(forKey: profileID) {
            await lease.broker.stop()
        }
    }

    private func stopAllDashboardBrokers() async {
        let monitors = Array(dashboardAssetMonitors.values)
        dashboardAssetMonitors.removeAll()
        for monitor in monitors { monitor.stop() }
        let creations = Array(dashboardBrokerCreationTasks.values)
        dashboardBrokerCreationTasks.removeAll()
        for creation in creations { creation.task.cancel() }
        for creation in creations {
            if let result = try? await creation.task.value { await result.0.stop() }
        }
        let leases = Array(dashboardBrokers.values)
        dashboardBrokers.removeAll()
        for lease in leases { await lease.broker.stop() }
    }

    private func startAutomationServer(runtime: GargantuaRuntime, root: URL) async throws {
        let tokenURL = root.appendingPathComponent("automation-token")
        let mcpTokenURL = root.appendingPathComponent("automation-mcp-token")
        let token = try SecureTokenFile.loadOrCreate(at: tokenURL)
        let mcpToken = try SecureTokenFile.loadOrCreate(at: mcpTokenURL)
        let principal = AutomationPrincipal(
            id: "local-owner",
            kind: .commandLine,
            displayName: "Local Gargantua owner",
            scopes: [.all]
        )
        let mcpPrincipal = AutomationPrincipal(
            id: "local-mcp-readonly",
            kind: .mcpAgent,
            displayName: "Local Gargantua MCP (read only)",
            scopes: [
                .serverRead, .profileRead, .tabRead, .pageRead, .pageCapture,
                .dataRead, .workspaceRead,
            ]
        )
        let authenticator = try InMemoryBearerTokenAuthenticator(tokens: [
            (token, principal), (mcpToken, mcpPrincipal),
        ])
        let repository = await runtime.repository
        let audit = RuntimeAutomationAuditSink(repository: repository)
        let dispatcher = AutomationRPCDispatcher(handler: runtime, auditSink: audit)
        let configuredPort = ProcessInfo.processInfo.environment["GARGANTUA_API_PORT"].flatMap(UInt16.init) ?? 0
        let instanceID = UUID()
        let server = LocalAutomationServer(
            configuration: .init(port: configuredPort, requiredInstanceID: instanceID),
            authenticator: authenticator,
            dispatcher: dispatcher,
            auditSink: audit
        )
        let endpoint = try await server.start()
        automationServer = server
        automationInstanceID = instanceID
        automationEndpoint = endpoint.url.absoluteString
        automationTokenFile = tokenURL.path
        mcpTokenFile = mcpTokenURL.path
        let discoveryURL = root.appendingPathComponent("automation.json")
        try LocalAutomationDiscovery.write(
            .init(instanceID: instanceID, endpoint: endpoint.url),
            to: discoveryURL
        )
        automationDiscoveryURL = discoveryURL
    }

    private func syncAddress() {
        let address: String
        if isAgentTabSelected {
            address = GargantuaInternalURL.agents.absoluteString
        } else if isSettingsTabSelected {
            address = usesDesktopUI && settingsNavigation.page == nil
                ? GargantuaInternalURL.settingsHome.absoluteString
                : GargantuaInternalURL.settings(settingsPage).absoluteString
        } else if let url = selectedLocalURL {
            address = url.path
        } else if let tab = selectedTab {
            address = tab.url?.scheme?.lowercased() == "gargantua-dashboard"
                ? GargantuaInternalURL.dashboard.absoluteString
                : tab.url?.absoluteString ?? ""
        } else {
            address = ""
        }
        guard addressText != address else { return }
        addressText = address
    }

    private func selectBrowserTabInUI(_ tabID: TabID, orderedTabIDs: [TabID]? = nil) {
        showsPrivateFileSettings = false
        preparePageTransition(to: tabID, orderedTabIDs: orderedTabIDs)
        selectedTabID = tabID
    }

    private func clearSelectedTabInUI() {
        tabPageTransitionDirection = .none
        selectedTabID = nil
    }

    private func preparePageTransition(
        to target: TabID,
        orderedTabIDs: [TabID]? = nil
    ) {
        var tabIDs = orderedTabIDs ?? activeTabs.map(\.id)
        // New tabs may be selected before the runtime publishes their creation.
        if !tabIDs.contains(target) { tabIDs.append(target) }
        guard let current = selectedTabID, current != target,
              let currentPosition = tabIDs.firstIndex(of: current),
              let targetPosition = tabIDs.firstIndex(of: target) else {
            tabPageTransitionDirection = .none
            return
        }
        tabPageTransitionDirection = targetPosition < currentPosition
            ? .towardLeading
            : .towardTrailing
    }

    private func presentNextExternalSelection() {
        repeat {
            pendingExternalOpen = externalSelectionQueue.isEmpty ? nil : externalSelectionQueue.removeFirst()
        } while (pendingExternalOpen?.expiresAt ?? .distantFuture) <= Date()
    }

    private func dashboardURL(_ profileID: ProfileID) -> URL {
        URL(string: "gargantua-dashboard://\(profileID.description)/index.html")!
    }

    private static func externalWebURL(from input: URL) throws -> URL {
        if let scheme = input.scheme?.lowercased(), ["http", "https"].contains(scheme) {
            return input
        }
        guard input.isFileURL else {
            throw GargantuaRuntimeError.unavailable("外部入力はHTTP(S) URLのみ開けます。")
        }
        let values = try input.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, (values.fileSize ?? 0) <= 1_024 * 1_024 else {
            throw GargantuaRuntimeError.unavailable("Internet Locationファイルが無効か大きすぎます。")
        }
        let data = try Data(contentsOf: input, options: .mappedIfSafe)
        let candidate: String?
        switch input.pathExtension.lowercased() {
        case "webloc":
            let value = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            candidate = (value as? [String: Any])?["URL"] as? String
        case "url":
            let text = String(data: data, encoding: .utf8)
            candidate = text?.split(whereSeparator: \.isNewline).first(where: {
                $0.lowercased().hasPrefix("url=")
            }).map { String($0.dropFirst(4)) }
        default:
            candidate = nil
        }
        guard let candidate,
              candidate.utf8.count <= 16 * 1_024,
              let url = URL(string: candidate.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            throw GargantuaRuntimeError.unavailable("Internet Locationに有効なHTTP(S) URLがありません。")
        }
        return url
    }

    static func applicationSupportRoot() throws -> URL {
        if let override = ProcessInfo.processInfo.environment["GARGANTUA_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true).standardizedFileURL
        }
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return base.appendingPathComponent("Gargantua-v2", isDirectory: true)
    }

    static var applicationResourceBundle: Bundle {
        #if SWIFT_PACKAGE
        if Bundle.main.bundleURL.pathExtension != "app" { return Bundle.module }
        #endif
        return Bundle.main
    }

}

import Foundation
import SwiftUI
import WebKit
import GargantuaBridge
import GargantuaCore
import GargantuaFiles
import GargantuaSync
import GargantuaWebKit

enum Panel: String, Identifiable {
    case tabs, profiles, favorites, history, downloads, settings, routing, devices, sync
    var id: String { rawValue }
}

enum ShellIssue: LocalizedError {
    case unavailable, noTarget, lastProfile, unsafeRestore, wrongProfile, badAddress, outsideFolder
    var errorDescription: String? {
        switch self {
        case .unavailable: "このページを開けるブラウザエンジンがありません。"
        case .noTarget: "表示先がありません。プロフィールを選択してください。"
        case .lastProfile: "通常プロフィールを少なくとも 1 つ残してください。"
        case .unsafeRestore: "フォーム送信の可能性があるページです。アドレス欄から開き直してください。"
        case .wrongProfile: "このページを開くプロフィールを特定できません。URL ルールを確認してください。"
        case .outsideFolder: "この場所を開くには、メニューの「フォルダを開く」からフォルダを選択してください。"
        case .badAddress: "HTTP または HTTPS のアドレスを指定してください。"
        }
    }
}

@MainActor
final class BrowserStore: ObservableObject {
    @Published private(set) var cloud: CloudSyncController?
    @Published private(set) var snapshot = BrowserStateSnapshot()
    @Published private(set) var profileID: ProfileID?
    @Published private(set) var page: WebSession? {
        didSet {
            if oldValue !== page {
                oldValue?.setVisible(false)
                page?.setVisible(!showingFiles && agentTab == nil)
            }
        }
    }
    @Published private(set) var ready = false
    @Published var message: String?
    @Published var panel: Panel? {
        didSet { if panel != nil { page?.cancelPrompt() } }
    }
    @Published private(set) var incoming: EngineIndependentBrowserState.AddressChoice?
    private var receiver: ProfileID?
    private var pendingExpiry: Task<Void, Never>?
    let documents: LocalFolder
    @Published var localFiles: [TabID: MobileFiles] = [:]
    @Published private(set) var agentTabs: [TabID: AgentWorkspace] = [:]
    var agentTab: AgentWorkspace? { page.flatMap { agentTabs[$0.tab.id] } }
    var fileReads: [TabID: Task<Void, Never>] = [:]
    @Published var showsHidden: Bool {
        didSet { defaults.set(showsHidden, forKey: LocalFileBrowser.hiddenFilesKey) }
    }
    @Published var address = ""
    @Published var editing = false

    private var connection: RustCoreConnection?
    private var core: EngineIndependentBrowserState?
    private var sessions: [TabID: WebSession] = [:]
    private var stores: [ProfileID: WKWebsiteDataStore] = [:]
    private var pending: Task<Void, Never>?
    private var starting = false
    private let defaults: UserDefaults
    private let downloadRoot: URL
    private(set) var databaseURL: URL?
    @Published var homeRevision = UUID()
    private static let selectedKey = "browser.activeProfile"
    private var selectedID: TabID? { snapshot.windows.last { $0.profileID == profileID }?.selectedTabID }

    var profile: BrowserProfile? { snapshot.profiles.first { $0.id == profileID } }
    var tabs: [BrowserTab] { snapshot.tabs.filter { $0.profileID == profileID } }
    var selected: BrowserTab? { tabs.first { $0.id == selectedID } }
    var favorites: [LauncherItem] { snapshot.launcherItems.filter { $0.profileID == profileID } }
    var bookmarks: [Bookmark] { snapshot.bookmarks.filter { $0.profileID == profileID && $0.url != nil } }
    var visits: [HistoryEntry] { snapshot.history.reversed().filter { $0.profileID == profileID } }
    var downloads: [BrowserDownload] { snapshot.downloads.reversed().filter { $0.profileID == profileID } }
    var isPrivate: Bool { profile?.isEphemeral == true }
    var isFavorite: Bool { page?.committedURL.map { url in favorites.contains { $0.url == url } } ?? false }

    init(root: URL? = nil, defaults: UserDefaults = .standard, documents: URL = LocalFileBrowser.home) {
        self.documents = LocalFolder(documents: documents)
        showsHidden = defaults.bool(forKey: LocalFileBrowser.hiddenFilesKey)
        let root = root ?? URL.applicationSupportDirectory.appending(path: "Gargantua", directoryHint: .isDirectory)
        self.defaults = defaults
        databaseURL = root.appending(path: "Browser.sqlite3")
        downloadRoot = root.appending(path: "Downloads", directoryHint: .isDirectory)
    }

    /// Serialize complete UI actions. The connection independently serializes I/O on its own queue.
    func run(_ action: @escaping @MainActor () async throws -> Void) {
        let previous = pending
        pending = Task { [weak self] in
            await previous?.value
            do { try await action() }
            catch is CancellationError {}
            catch { self?.message = error.localizedDescription }
        }
    }

    func waitForPendingActions() async {
        await pending?.value
    }

    func start() async throws {
        guard !ready, !starting else { return }
        starting = true
        defer { starting = false }
        let url = databaseURL
        let transport = try await Task.detached { try RustCoreConnection(databaseURL: url) }.value
        let state = EngineIndependentBrowserState(connection: transport)
        let engine = EngineDescriptor(
            id: .webkit, displayName: "WebKit", version: ProcessInfo.processInfo.operatingSystemVersionString,
            capabilities: [.nativeSurface, .ephemeralProfileStorage, .persistentProfileStorage, .downloads, .mediaCapturePermissions]
        )
        try await state.registerEngines([engine])
        var initial = try await state.checkedSnapshot()
        if initial.profiles.isEmpty {
            try await state.addProfile(.init(name: "個人", preferredEngine: .webkit))
            initial = try await state.checkedSnapshot()
        }
        for download in initial.downloads where [.downloading, .pending, .paused].contains(download.state) {
            let partial = downloadRoot.appending(path: download.profileID.description).appending(path: download.id.description)
            if FileManager.default.fileExists(atPath: partial.path) { try FileManager.default.removeItem(at: partial) }
        }
        try await state.recoverInterruptedTransfers()
        connection = transport
        core = state
        snapshot = try await state.checkedSnapshot()
        let last = defaults.string(forKey: Self.selectedKey)
        guard let target = initial.profiles.first(where: { $0.id.description == last }) ?? initial.profiles.first else {
            throw ShellIssue.noTarget
        }
        try await activate(target.id)
        ready = true
        if let root = databaseURL?.deletingLastPathComponent() {
            let sync = CloudSyncController(connection: transport, root: root)
            sync.didReceive = { [weak self] in
                self?.run { [weak self] in try await self?.refresh(syncChanges: false) }
            }
            sync.installHome = { [weak self] home, package in
                guard let self, self.snapshot.profiles.contains(where: { $0.id == home.id && !$0.isEphemeral })
                else { throw ShellIssue.noTarget }
                try self.installHome(package, for: home.id)
            }
            cloud = sync
            sync.resume()
        }
    }

    func refresh(syncChanges: Bool = true) async throws {
        guard let core else { throw ShellIssue.unavailable }
        snapshot = try await core.checkedSnapshot()
        for id in agentTabs.keys where !snapshot.tabs.contains(where: { $0.id == id }) { agentTabs.removeValue(forKey: id) }
        for id in localFiles.keys where !snapshot.tabs.contains(where: { $0.id == id }) { clearFiles(id) }
        if syncChanges { cloud?.localChange() }
    }

    func openShared(_ profile: ProfileID, _ url: URL) {
        run { [weak self] in
            guard let self, let core = self.core, WebSession.canOpen(url),
                  self.snapshot.profiles.contains(where: { $0.id == profile && !$0.isEphemeral }) else {
                throw ShellIssue.noTarget
            }
            let tab = try await core.openTab(profileID: profile, url: url, engineID: .webkit)
            try await self.showOpened(tab, transition: .link)
        }
    }

    func createProfile(name: String, isPrivate: Bool) async throws {
        guard let core else { throw ShellIssue.unavailable }
        let value = BrowserProfile(name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                   preferredEngine: .webkit, isEphemeral: isPrivate)
        try await core.addProfile(value)
        try await refresh()
        try await activate(value.id)
    }

    func activate(_ id: ProfileID) async throws {
        guard let value = snapshot.profiles.first(where: { $0.id == id }) else { throw ShellIssue.noTarget }
        profileID = id
        page = nil
        editing = false
        address = ""
        if !value.isEphemeral { defaults.set(id.description, forKey: Self.selectedKey) }
        if selected == nil { try await newTab() }
        else { try await display() }
        panel = nil
    }

    func openAgentTab() async throws {
        guard let profileID, !isPrivate, let cloud, let core else { throw ShellIssue.noTarget }
        if let existing = tabs.first(where: { agentTabs[$0.id] != nil }) {
            try await select(existing.id)
            return
        }
        // The core gets an empty tab. The PC's path, prompt and transcript
        // never become navigation, history, a sync URL or a WebKit request.
        let tab = try await core.openTab(profileID: profileID, url: nil, engineID: .webkit)
        agentTabs[tab.id] = AgentWorkspace(profile: profileID, sync: cloud)
        try await refresh()
        try await display()
        panel = nil
    }

    func leaveAgent(_ id: TabID) {
        if agentTabs.removeValue(forKey: id) != nil && page?.tab.id == id {
            page?.setVisible(true)
            address = displayAddress
        }
    }

    func newTab(url: URL? = nil) async throws {
        guard let profileID, let core else { throw ShellIssue.noTarget }
        _ = try await core.openTab(profileID: profileID, url: url, engineID: .webkit)
        try await refresh()
        try await display(transition: .link)
        panel = nil
    }

    func select(_ id: TabID) async throws {
        guard let core, tabs.contains(where: { $0.id == id }) else { throw ShellIssue.noTarget }
        try await core.selectTab(id)
        try await refresh()
        try await display()
        panel = nil
    }

    func close(_ id: TabID) async throws {
        guard let core, tabs.contains(where: { $0.id == id }) else { throw ShellIssue.noTarget }
        try await core.closeTab(id)
        await sessions.removeValue(forKey: id)?.stop()
        if page?.tab.id == id { page = nil }
        try await refresh()
        if tabs.isEmpty {
            if let profileID, isPrivate { try await deleteProfile(profileID) }
            else { try await newTab() }
        } else { try await display() }
    }

    func removeInactivePages() async {
        // A form result, a provisional navigation or an in-flight file cannot
        // be recreated by loading the tab's last committed URL.
        for tab in snapshot.tabs {
            guard let candidate = sessions[tab.id], candidate !== page,
                  !candidate.isDownloading, !candidate.loading,
                  candidate.committedURL == tab.url,
                  tab.url == nil || tab.replaySafety == .safeGET else { continue }
            sessions.removeValue(forKey: tab.id)
            await candidate.stop()
        }
    }

    func deleteProfile(_ id: ProfileID) async throws {
        guard let value = snapshot.profiles.first(where: { $0.id == id }), let core else { throw ShellIssue.noTarget }
        guard let fallback = snapshot.profiles.first(where: { !$0.isEphemeral && $0.id != id }) else {
            throw ShellIssue.lastProfile
        }
        if profileID == id { page = nil }
        for tab in snapshot.tabs where tab.profileID == id { await sessions.removeValue(forKey: tab.id)?.stop() }
        stores[id] = nil
        if !value.isEphemeral {
            do { try await WebKitProfileStorage.removePersistentStore(profileID: id.rawValue) }
            catch {
                if profileID == id { try? await display() }
                throw error
            }
            let files = downloadRoot.appending(path: id.description)
            if FileManager.default.fileExists(atPath: files.path) { try FileManager.default.removeItem(at: files) }
        }
        try removeHome(for: id)
        try await core.removeProfile(id: id)
        try await refresh()
        if profileID == id { try await activate(fallback.id) }
    }

    func changeSettings(_ value: BrowserProfile, original: BrowserProfile) async throws {
        guard let core, value.id == profileID, original.id == value.id else { throw ShellIssue.noTarget }
        var draft = value
        draft.updatedAt = Date()
        try await core.updateProfile(draft, original: original)
        for tab in tabs { await sessions.removeValue(forKey: tab.id)?.stop() }
        page = nil
        try await refresh()
        try await display()
    }

    func display(transition: HistoryTransition? = nil) async throws {
        guard let tab = selected, let profile, let connection else { throw ShellIssue.noTarget }
        guard tab.engineID == .webkit else { throw ShellIssue.unavailable }
        editing = false
        if let existing = sessions[tab.id] {
            page = existing
            address = displayAddress
            return
        }
        let store = stores[profile.id] ?? WebKitProfileStorage.makeStore(
            profileID: profile.id.rawValue, ephemeral: profile.isEphemeral
        )
        stores[profile.id] = store
        let session = try await WebSession(
            tab: tab, profile: profile, dataStore: store, connection: connection,
            owner: self, downloadRoot: downloadRoot
        )
        sessions[tab.id] = session
        page = session
        address = agentTab == nil ? (files?.address ?? tab.url?.absoluteString ?? "") : GargantuaInternalURL.agents.absoluteString
        if let url = tab.url {
            guard tab.replaySafety == .safeGET else { message = ShellIssue.unsafeRestore.localizedDescription; return }
            session.open(url, transition: transition)
        }
    }

    func submit(_ text: String) async throws {
        guard let core else { throw ShellIssue.unavailable }
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if typed.lowercased().hasPrefix("gargantua://agents") {
            guard let url = URL(string: typed), GargantuaInternalURL.destination(for: url) == .agents, !isPrivate else {
                throw ShellIssue.badAddress
            }
            try await openAgentTab()
            return
        }
        if typed.lowercased().hasPrefix("gargantua://devices") {
            try await submitDevicePath(typed)
            return
        }
        switch try await core.resolveNativeAddress(text) {
        case let .url(url): try await navigate(url)
        case let .localPath(path): try openLocalPath(path)
        }
    }

    func navigate(_ url: URL) async throws {
        guard let core, let profileID else { throw ShellIssue.noTarget }
        let decision = await core.resolveAddressNavigation(url: url, currentProfileID: profileID)
        guard case let .resolved(target, engine, _) = decision else { throw ShellIssue.wrongProfile }
        guard engine == nil || engine == .webkit else { throw ShellIssue.unavailable }
        if target != profileID {
            let tab = try await core.openTab(profileID: target, url: url, engineID: .webkit)
            try await showOpened(tab, transition: .typed)
        } else {
            guard let page else { throw ShellIssue.noTarget }
            editing = false
            panel = nil
            leaveAgent(page.tab.id)
            clearFiles(page.tab.id)
            page.open(url)
        }
    }

    func receive(_ url: URL) async throws {
        guard WebSession.canOpen(url) else { throw ShellIssue.badAddress }
        if !ready { try await start() }
        guard let core, let receiver = receiver ?? snapshot.profiles.first(where: { !$0.isEphemeral })?.id
        else { throw ShellIssue.noTarget }
        switch try await core.openAddress(url, receiver: receiver) {
        case .opened(let tab):
            try await showOpened(tab, transition: .external)
        case .pending:
            self.receiver = receiver
            try await updateIncoming()
        }
    }

    private func showOpened(_ tab: BrowserTab, transition: HistoryTransition) async throws {
        try await refresh()
        guard snapshot.profiles.contains(where: { $0.id == tab.profileID && !$0.isEphemeral }),
              tab.engineID == .webkit else { throw ShellIssue.wrongProfile }
        profileID = tab.profileID
        defaults.set(tab.profileID.description, forKey: Self.selectedKey)
        try await display(transition: transition)
        if incoming == nil { panel = nil }
    }

    private func updateIncoming() async throws {
        guard let receiver, let core else { return }
        let head = try await core.pendingAddress(receiver: receiver)
        guard head != incoming || head == nil else { return }
        pendingExpiry?.cancel()
        incoming = head
        if head == nil {
            self.receiver = nil
            if panel == .profiles { panel = nil }
            return
        }
        panel = .profiles
        pendingExpiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(120)) } catch { return }
            self?.run { [weak self] in try await self?.updateIncoming() }
        }
    }

    func openExternal(_ choice: UUID, in id: ProfileID) async throws {
        guard let receiver, let core, incoming?.id == choice else { throw ShellIssue.noTarget }
        do {
            let tab = try await core.chooseAddress(choice, receiver: receiver, target: id, engine: .webkit)
            try await showOpened(tab, transition: .external)
        } catch {
            try await updateIncoming()
            throw error
        }
        try await updateIncoming()
    }

    func cancelIncoming(_ choice: UUID) async throws {
        guard let receiver, let core, incoming?.id == choice else { return }
        do {
            try await core.cancelAddress(choice, receiver: receiver)
        } catch {
            try await updateIncoming()
            if incoming?.id == choice { throw error }
            return
        }
        try await updateIncoming()
    }

    func panelDismissed() {
        guard let id = incoming?.id else { return }
        run { [weak self] in try await self?.cancelIncoming(id) }
    }

    func toggleFavorite() async throws {
        guard let page = visiblePage, let url = page.committedURL, let profileID, !isPrivate, let connection else {
            throw ShellIssue.noTarget
        }
        try await connection.perform("launcher.toggle", [
            "profileId": .init(profileID), "url": .init(url), "title": .init(page.title)
        ], operation: UUID())
        try await refresh()
    }

    func removeFavorite(_ id: LauncherItemID) async throws {
        guard let connection, favorites.contains(where: { $0.id == id }) else { throw ShellIssue.noTarget }
        try await connection.perform("launcher.delete", ["id": .init(id)], operation: UUID())
        try await refresh()
    }

    func toggleBookmark() async throws {
        guard let page = visiblePage, let url = page.committedURL, let profileID, !isPrivate, let core else {
            throw ShellIssue.noTarget
        }
        try await core.toggleBookmark(profileID: profileID, url: url, title: page.title)
        try await refresh()
    }

    func removeBookmark(_ id: BookmarkID) async throws {
        try await core?.removeBookmark(id: id)
        try await refresh()
    }
    func clearHistory() async throws {
        guard let profileID, let core else { throw ShellIssue.noTarget }
        try await core.clearHistory(profileID: profileID)
        try await refresh()
    }
    func addRule(host: String) async throws {
        guard let profileID, let core, !isPrivate else { throw ShellIssue.noTarget }
        let raw = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let url = URL(string: "https://\(raw)"), url.host == raw, WebSession.canOpen(url) else {
            throw ShellIssue.badAddress
        }
        let rule = URLRoutingRule(pattern: .host(raw, includeSubdomains: false), profileID: profileID,
                                  engineID: .webkit, wasExplicitlyApproved: true)
        try await core.upsertURLRule(rule, enableRouting: true)
        try await refresh()
    }
    func deleteRule(_ id: URLRuleID) async throws {
        try await core?.removeURLRule(id: id)
        try await refresh()
    }
    func file(_ download: BrowserDownload) -> URL? {
        guard download.state == .completed, let token = download.destinationToken,
              token == download.id.description, download.profileID == profileID,
              let name = download.suggestedFilename, name == WebSession.safeName(name) else { return nil }
        let url = downloadRoot.appending(path: download.profileID.description)
            .appending(path: token).appending(path: name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}

import AppKit
import GargantuaCore
import GargantuaData
import GargantuaFiles
import GargantuaRuntime
import GargantuaSync
import UniformTypeIdentifiers

/// State scoped to the selected profile and settings page. Durable writes
/// always go through the same services as the platform's other entry points.
@MainActor
final class DesktopSettings {
    unowned let model: BrowserAppModel
    let prompts: DesktopProtectedSheets
    let changed: @MainActor () -> Void
    private var page: InternalSettingsPage?
    private var profileID: ProfileID?
    private enum ProfileEditor { case closed, editing, saving }
    private var profileEditor = ProfileEditor.closed
    private var avatarSelection: BrowserAppModel.AvatarSelection?
    private var avatarImages: [ProfileID: (source: Data, side: Int, thumbnail: String)] = [:]
    private var task: Task<Void, Never>?
    private var services: DesktopServiceSettings?
    private(set) var database: ProfileDatabaseOverview?
    private(set) var sources: [ProfileDashboardSource] = []
    private(set) var dashboards: URL?
    private(set) var assets: URL?
    private(set) var status = ""
    var showBookmarkSettings = false
    var bookmarkRoot = BookmarkRoot.bar
    var bookmarkFolder: BookmarkID?
    struct BookmarkEditor {
        let item: BookmarkID?
        let folder: Bool
        let draftID = UUID().uuidString
    }
    var bookmarkEditor: BookmarkEditor?
    var showDownloads = false
    var historyLimit = 100
    var downloadLimit = 100
    var selectedTable: String?
    var databaseDiagram = true
    var showAllColumns = false
    var diagramScale = 90
    var extensionEngines: [String: RenderingEngineID] = [:]

    init(model: BrowserAppModel, prompts: DesktopProtectedSheets, changed: @escaping @MainActor () -> Void) {
        self.model = model
        self.prompts = prompts
        self.changed = changed
    }

    func stop() {
        avatarSelection = nil
        task?.cancel()
        services?.stop()
    }

    func activate(_ next: InternalSettingsPage?) {
        guard page != next || profileID != model.activeProfileID else { return }
        avatarImages = avatarImages.filter { $0.key == model.activeProfileID }
        task?.cancel()
        profileID = model.activeProfileID
        page = next
        profileEditor = .closed
        avatarSelection = nil
        showBookmarkSettings = false
        bookmarkRoot = .bar
        bookmarkFolder = nil
        bookmarkEditor = nil
        showDownloads = false
        historyLimit = 100
        downloadLimit = 100
        extensionEngines.removeAll()
        selectedTable = nil
        databaseDiagram = true
        showAllColumns = false
        diagramScale = 90
        status = ""
        database = nil
        sources = []
        dashboards = nil
        assets = nil
        services?.stop()
        services = nil
        prompts.close()
        reload()
    }

    func reload() {
        guard let profileID, let page else { return }
        task?.cancel()
        switch page {
        case .sync, .providers:
            services?.refresh()
            return
        case .database, .launcher, .extensions, .packages, .workspace:
            status = "読み込み中…"
        default: return
        }
        task = Task { [weak self, model] in
            do {
                switch page {
                case .database:
                    let overview = try await model.databaseOverview(profileID: profileID)
                    try Task.checkCancellation()
                    self?.database = overview
                case .launcher:
                    let root = await model.dashboardsRoot(profileID: profileID)
                    let assets = await model.launcherAssetRoot(profileID: profileID)
                    let sources = try await model.dashboardSources(profileID: profileID)
                    try Task.checkCancellation()
                    self?.dashboards = root
                    self?.assets = assets
                    self?.sources = sources
                case .extensions, .packages, .workspace:
                    await model.refreshProfileIntegrations()
                default: return
                }
                guard !Task.isCancelled else { return }
                self?.status = ""
            } catch {
                guard !Task.isCancelled else { return }
                self?.status = error.localizedDescription
            }
            self?.changed()
        }
    }

    // Snapshots are republished as tabs load. Resize a photo only when it changes.
    func avatar(for profile: BrowserProfile, maximumSide: Int = 64) -> [String: String] {
        let appearance = profile.appearance.avatar
        var badge = ["colorHex": appearance.colorHex]
        guard !profile.isEphemeral, appearance.kind == .image, let data = appearance.imageData else {
            avatarImages[profile.id] = nil
            return badge
        }
        if avatarImages[profile.id]?.source != data || avatarImages[profile.id]?.side != maximumSide {
            avatarImages[profile.id] = nil
            if let image = NSImage(data: data)?.cgImage(forProposedRect: nil, context: nil, hints: nil),
               let png = BrowserAppModel.squareAvatarPNG(from: image, maximumSide: maximumSide) {
                avatarImages[profile.id] = (data, maximumSide, png.base64EncodedString())
            }
        }
        badge["imageData"] = avatarImages[profile.id]?.thumbnail
        return badge
    }

    func document(_ page: InternalSettingsPage, profile: BrowserProfile) -> DesktopSettingsDocument {
        let doc = DesktopSettingsDocument(page: page.rawValue, summary: "")
        if !status.isEmpty {
            doc.group("status", status, icon: "recovery")
        }
        switch page {
        case .profile: identity(doc, profile)
        case .profiles: profiles(doc, profile)
        case .design: break // The common UI owns both the palette and the design files.
        case .browser: browser(doc, profile)
        case .permissions: permissions(doc, profile)
        case .launcher: launcher(doc, profile)
        case .bookmarks: bookmarks(doc, profile)
        case .activity: activity(doc, profile)
        case .database: databaseSettings(doc)
        case .workspace: workspace(doc)
        case .editor: workspaceEditor(doc)
        case .packages: packages(doc)
        case .extensions: extensions(doc, profile)
        case .files: files(doc)
        case .routing: routing(doc, profile)
        case .automation: automation(doc)
        case .sync, .providers:
            guard let cloud = model.cloud else {
                doc.group("unavailable", "接続の準備中です")
                return doc
            }
            if services == nil {
                services = DesktopServiceSettings(cloud: cloud, profile: profile.id, prompts: prompts,
                                                  provider: page == .providers ? model.providerSelection : nil, notify: changed)
                services?.refresh()
            }
            if page == .sync {
                services?.syncSettings(doc, profiles: model.profiles) { [model] id, url in
                    await model.openSharedTab(id, url: url)
                }
            } else {
                services?.providerSettings(doc, workspace: model.settingsWorkspace) { [model] provider in
                    model.providerSelection = provider
                    Task { await model.openAgentTab(provider: provider) }
                }
            }
        }
        return doc
    }

    func selectAvatarImage(from url: URL) {
        guard page == .profile, profileID == model.activeProfileID,
              let selection = model.prepareAvatarImage(from: url) else { return }
        avatarSelection = selection
        changed()
    }

    func discardAvatarSelection() {
        avatarSelection = nil
    }

    private func identity(_ doc: DesktopSettingsDocument, _ profile: BrowserProfile) {
        doc.group("identity", "プロフィール", icon: "profile")
        doc.row("名前", controls: [doc.text("名前を保存", profile.name) { [model] value in
            await model.renameProfile(profile.id, to: value)
        }])
        var preview = avatar(for: profile, maximumSide: 384)
        var controls = [
            doc.form("アバターの色", [doc.input("色", profile.appearance.avatar.colorHex, kind: "color")]) { [model] fields in
                guard model.activeProfileID == profile.id else { return }
                await model.setActiveProfileAvatarColor(fields[0])
            },
            doc.button("画像を選択…", kind: "secure") { [weak self, model] in
                let panel = NSOpenPanel()
                panel.title = "アバター画像を選択"
                panel.prompt = "選択"
                panel.allowedContentTypes = [.image]
                guard panel.runModal() == .OK, let url = panel.url,
                      model.activeProfileID == profile.id else { return }
                self?.selectAvatarImage(from: url)
            }
        ]
        if let image = avatarSelection?.image ?? model.avatarSourcePreview(for: profile) {
            var crop = doc.form("アバターの切り抜き", [
                doc.input("中心 X", String(image.crop.x)),
                doc.input("中心 Y", String(image.crop.y)),
                doc.input("倍率", String(image.crop.zoom))
            ], draftID: image.id.uuidString) { [weak self, model, sourceID = image.id] values in
                guard let self, model.activeProfileID == profile.id, let x = Double(values[0]),
                      let y = Double(values[1]), let zoom = Double(values[2]) else { return }
                let selection = self.avatarSelection
                guard selection == nil || selection?.image.id == sourceID else { return }
                self.avatarSelection = nil
                await model.setActiveProfileAvatarCrop(AvatarCrop(x: x, y: y, zoom: zoom),
                                                       sourceID: sourceID, selection: selection)
            }
            crop["role"] = "avatarCrop"
            crop["width"] = image.size.width
            crop["height"] = image.size.height
            if avatarSelection != nil {
                var cancel = doc.button("キャンセル", kind: "link") { [weak self, id = image.id] in
                    if self?.avatarSelection?.image.id == id { self?.discardAvatarSelection() }
                }
                cancel["role"] = "avatarCancel"
                controls.append(cancel)
                crop["selection"] = image.preview.base64EncodedString()
            } else {
                preview["sourceImage"] = image.preview.base64EncodedString()
            }
            controls.append(crop)
        }
        doc.row("アバター", avatar: preview, role: "avatarEditor", controls: controls)
    }

    private func profiles(_ doc: DesktopSettingsDocument, _ profile: BrowserProfile) {
        doc.group("profiles", "プロフィール一覧", "閲覧エンジンの変更は、新しく開くタブに適用されます。", icon: "profile")
        let regular = model.profiles.filter { !$0.isEphemeral }
        for candidate in regular {
            let active = profile.id == candidate.id
            doc.row(candidate.displayName(in: regular), key: candidate.id.description,
                    avatar: self.avatar(for: candidate), controls: [
                doc.text("プロフィール名を変更", candidate.name, placeholder: "プロフィール名") { [model] value in
                    await model.renameProfile(candidate.id, to: value)
                },
                enginePicker(doc, for: candidate),
                doc.button("開く", enabled: !active) { [model] in
                    try await model.activateProfile(candidate.id, offerIfUnavailable: true)
                },
                doc.button("削除", kind: "secure") { [weak self] in
                    await self?.confirmDeletion(of: candidate, from: profile.id)
                }
            ])
        }
        let engines = model.availableEngines
        if profileEditor == .closed {
            doc.row("", controls: [
                doc.button("プロフィールを追加", kind: "link", enabled: !engines.isEmpty) { [weak self] in
                    self?.profileEditor = .editing
                }
            ])
        } else if let preferred = engines.first(where: { $0.id == profile.preferredEngine }) ?? engines.first {
            let options = engines.map { ($0.id.rawValue, $0.displayName) }
            let fields = [doc.input("プロフィール名"), doc.input("閲覧エンジン", preferred.id.rawValue, options: options)]
            doc.row("", controls: [
                doc.form("確定", fields, enabled: profileEditor == .editing) { [weak self] fields in
                    let name = fields[0].trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let self, self.profileEditor == .editing, !name.isEmpty,
                          let engine = engines.first(where: { $0.id.rawValue == fields[1] }) else { return }
                    self.profileEditor = .saving
                    self.changed()
                    do {
                        try await self.model.addProfile(name: name, engineID: engine.id)
                        self.profileEditor = .closed
                    } catch {
                        self.profileEditor = .editing
                        throw error
                    }
                },
                doc.button("取消", kind: "link", enabled: profileEditor == .editing) { [weak self] in
                    self?.profileEditor = .closed
                }
            ])
        }
        doc.group("privateBrowsing", "プライベート閲覧", icon: "privateBrowsing")
        doc.row("", controls: [
            doc.button("プライベートで開く") { [model] in await model.newPrivateTab() }
        ])
    }

    // The host owns the sheet and the target. A custom design cannot replace
    // the warning, confirm a different row, or bypass the confirmation.
    private func confirmDeletion(of candidate: BrowserProfile, from owner: ProfileID) async {
        guard let window = DesktopUI.instance?.window, window.attachedSheet == nil,
              let tab = model.selectedTabID, model.settingsPage == .profiles,
              model.activeProfileID == owner else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = model.profileDeletionPrompt(for: candidate)
        alert.informativeText = model.profileDeletionDetails(for: candidate)
        alert.addButton(withTitle: "キャンセル").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "削除").hasDestructiveAction = true
        guard await alert.beginSheetModal(for: window) == .alertSecondButtonReturn,
              model.selectedTabID == tab, model.settingsPage == .profiles, model.activeProfileID == owner,
              let current = model.profiles.first(where: { $0.id == candidate.id }),
              model.profileDeletionPrompt(for: current) == alert.messageText else { return }
        await model.deleteProfile(candidate.id)
    }

    private func enginePicker(_ doc: DesktopSettingsDocument, for profile: BrowserProfile) -> DesktopSettingsDocument.Control {
        let engines = model.availableEngines
        var options = engines.map { ($0.id.rawValue, $0.displayName) }
        if !engines.contains(where: { $0.id == profile.preferredEngine }) {
            options.insert((profile.preferredEngine.rawValue, "利用できません"), at: 0)
        }
        return doc.select("閲覧エンジン", profile.preferredEngine.rawValue, options, enabled: !engines.isEmpty) { [model] id in
            if let engine = engines.first(where: { $0.id.rawValue == id }) {
                await model.setPreferredEngine(engine.id, for: profile.id)
            }
        }
    }

    private func browser(_ doc: DesktopSettingsDocument, _ profile: BrowserProfile) {
        let engines = model.availableEngines
        doc.group("engine", "新しいタブ", "タブごとに後から閲覧エンジンを切り替えられます。", icon: "browser")
        doc.row("既定の閲覧エンジン", controls: [enginePicker(doc, for: profile)])
        let webKit = profile.browserSettings.webKit
        let chrome = profile.browserSettings.chrome
        func option(_ key: BrowserAppModel.ProfileBrowserSetting, _ title: String, _ enabled: Bool) {
            doc.row(title, controls: [doc.toggle(title, enabled) { [model] in
                await model.setProfileBrowserSetting(key, enabled: $0)
            }])
        }
        for engine in engines {
            doc.group(engine.id.rawValue, engine.displayName, "変更すると対象のタブを再読み込みします。", icon: "browser")
            if engine.id == .webkit {
                option(.webKitJavaScript, "JavaScript", webKit.javaScriptEnabled)
                option(.webKitLinkPreviews, "リンクのプレビュー", webKit.linkPreviewsEnabled)
                option(.webKitMediaAutoplay, "メディアの自動再生", webKit.mediaAutoplayEnabled)
                option(.webKitDeveloperTools, "開発者ツール", webKit.developerToolsEnabled)
                if engine.capabilities.contains(.webKitExtensionLoading) {
                    option(.webKitExtensions, "拡張機能", webKit.extensionsEnabled)
                }
            } else if engine.id == .chromium {
                option(.chromeJavaScript, "JavaScript", chrome.javaScriptEnabled)
                option(.chromeImages, "画像の読み込み", chrome.imagesEnabled)
                option(.chromeLocalStorage, "ローカルストレージ", chrome.localStorageEnabled)
                option(.chromeDeveloperTools, "開発者ツール", chrome.developerToolsEnabled)
                if engine.capabilities.contains(.chromiumExtensionLoading) {
                    option(.chromeExtensions, "拡張機能", chrome.extensionsEnabled)
                }
            }
        }
    }

    private func files(_ doc: DesktopSettingsDocument) {
        let key = LocalFileBrowser.hiddenFilesKey
        doc.summary = "すべてのプロフィールに適用されます。"
        doc.group("directory", "フォルダの表示", icon: "directory")
        doc.row("隠しファイル", controls: [
            doc.toggle("隠しファイルを表示", UserDefaults.standard.bool(forKey: key)) { enabled in
                UserDefaults.standard.set(enabled, forKey: key)
            }
        ])
    }

    private func automation(_ doc: DesktopSettingsDocument) {
        doc.summary = "この端末のすべてのプロフィールで共通の接続先です。"
        doc.group("connection", "ローカルAPI", "ローカル接続に限定し、Bearer認証とスコープごとの権限を確認します。")
        doc.row("エンドポイント", model.automationEndpoint ?? "準備中")
        var controls: [DesktopSettingsDocument.Control] = []
        if let path = model.automationTokenFile {
            controls.append(doc.button("コマンドをコピー") {
                let quoted = path.replacingOccurrences(of: "'", with: "'\\''")
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("gargantua --token-file '\(quoted)' server status", forType: .string)
            })
        }
        doc.row("CLI · フル権限", model.automationTokenFile ?? "未作成", controls: controls)
        doc.row("MCP · 読み取り専用", model.mcpTokenFile ?? "未作成")
        doc.row("WebSocket", "同じローカルAPIで双方向通信を利用できます。")
    }
}

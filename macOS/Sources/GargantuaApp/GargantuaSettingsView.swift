import AppKit
import GargantuaCore
import SwiftUI

struct AdvancedSettingsView: View {
    @EnvironmentObject private var model: BrowserAppModel
    @State private var profileName = ""
    @State private var confirmProfileDeletion = false

    var body: some View {
        TabView {
            Form {
                Section("現在のプロフィール") {
                    HStack {
                        TextField("プロフィール名", text: $profileName)
                        Button("名前を保存") { Task { await model.renameActiveProfile(to: profileName) } }
                            .disabled(profileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    Picker("標準ブラウザ", selection: Binding(
                        get: { model.activeProfile?.preferredEngine ?? .webkit },
                        set: { engine in Task { await model.setPreferredEngine(engine) } }
                    )) {
                        ForEach(model.availableEngines, id: \.id) { engine in
                            Text(engine.displayName).tag(engine.id)
                        }
                    }
                    Button("このプロフィールを削除", role: .destructive) {
                        confirmProfileDeletion = true
                    }
                    .disabled(model.activeProfileID == nil)
                }
                Section("ブラウザ別設定") {
                    DisclosureGroup("WebKit") {
                        Toggle(
                            "JavaScriptを許可",
                            isOn: browserSettingBinding(.webKitJavaScript)
                        )
                        Toggle(
                            "リンクのプレビューを表示",
                            isOn: browserSettingBinding(.webKitLinkPreviews)
                        )
                        Toggle(
                            "メディアの自動再生を許可",
                            isOn: browserSettingBinding(.webKitMediaAutoplay)
                        )
                        Toggle(
                            "デベロッパーツールを許可",
                            isOn: browserSettingBinding(.webKitDeveloperTools)
                        )
                        Toggle(
                            "拡張機能を使用",
                            isOn: browserSettingBinding(.webKitExtensions)
                        )
                    }
                    DisclosureGroup("Chrome") {
                        Toggle(
                            "JavaScriptを許可",
                            isOn: browserSettingBinding(.chromeJavaScript)
                        )
                        Toggle(
                            "画像を表示",
                            isOn: browserSettingBinding(.chromeImages)
                        )
                        Toggle(
                            "サイトデータを保存",
                            isOn: browserSettingBinding(.chromeLocalStorage)
                        )
                        Toggle(
                            "デベロッパーツールを許可",
                            isOn: browserSettingBinding(.chromeDeveloperTools)
                        )
                        Toggle(
                            "拡張機能を使用",
                            isOn: browserSettingBinding(.chromeExtensions)
                        )
                    }
                    Text("設定はこのプロフィールだけに保存され、開いている対象ブラウザのタブにも再読み込みして適用されます。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("外部URL") {
                    Toggle("現在のプロフィールを明示的な既定にする", isOn: Binding(
                        get: {
                            guard let id = model.activeProfileID else { return false }
                            if case .explicitlySelected(id) = model.snapshot.externalOpenPolicy.defaultProfile { return true }
                            return false
                        },
                        set: { enabled in Task { await model.setDefaultProfile(enabled) } }
                    ))
                    Text("無効時、AirDrop・外部アプリ・CLI・MCPからのURLは毎回選択画面を表示します。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                URLRuleSettingsSection()
            }
            .padding(20)
            .onAppear { profileName = model.activeProfile?.name ?? "" }
            .onChange(of: model.activeProfileID) { _, _ in profileName = model.activeProfile?.name ?? "" }
            .confirmationDialog(
                "プロフィールとCookie、履歴、ダッシュボード、キャッシュを削除しますか？",
                isPresented: $confirmProfileDeletion,
                titleVisibility: .visible
            ) {
                Button("プロフィールを削除", role: .destructive) { Task { await model.deleteActiveProfile() } }
                Button("キャンセル", role: .cancel) {}
            }
            .tabItem { Label("プロフィール", systemImage: "person.crop.circle") }

            Form {
                Section("ホーム／ダッシュボード") {
                    LabeledContent("Asset revision", value: activeDashboard?.assetRevision ?? "—")
                    Button("HTML/CSS/JavaScriptディレクトリを適用…") {
                        Task { await model.chooseDashboardDirectory() }
                    }
                    .disabled(model.activeProfileID == nil)
                    Text("index.htmlを含むディレクトリを、プロフィール専用のimmutable revisionとして取り込みます。symbolic linkや上限超過資源は拒否され、権限は下の設定から別に付与します。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("ダッシュボード権限") {
                    ForEach(dashboardPermissions, id: \.rawValue) { scope in
                        Toggle(scope.rawValue, isOn: permissionBinding(scope))
                    }
                    Text("ダッシュボードJavaScriptはこの許可APIだけを利用でき、直接の外部通信とローカルファイルアクセスはCSPで遮断されます。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("サイト権限") {
                    if sitePermissionGrants.isEmpty {
                        Text("カメラまたはマイクを要求したサイトはありません。")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(sitePermissionGrants) { grant in
                        if case let .host(origin) = grant.resource {
                            Toggle(isOn: Binding(
                                get: { grant.decision == .allow },
                                set: { allowed in
                                    Task {
                                        await model.setSitePermission(
                                            origin: origin,
                                            scope: grant.scope,
                                            allowed: allowed
                                        )
                                    }
                                }
                            )) {
                                VStack(alignment: .leading) {
                                    Text(grant.scope == .cameraCapture ? "カメラ" : "マイク")
                                    Text(origin).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    Text("許可はプロフィールとorigin単位です。エージェントがこの設定を自動承認することはありません。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(20)
            .tabItem { Label("権限", systemImage: "hand.raised") }

            Form {
                Section("ブックマーク") {
                    if profileBookmarks.isEmpty {
                        Text("このプロフィールにはブックマークがありません。")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(profileBookmarks) { bookmark in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(bookmark.title).lineLimit(1)
                                Text(bookmark.url?.absoluteString ?? "フォルダ")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                Task { await model.deleteBookmark(bookmark.id) }
                            } label: { Image(systemName: "trash") }
                            .buttonStyle(.plain)
                        }
                    }
                }
                Section("履歴") {
                    HStack {
                        Text("最新 \(profileHistory.count) 件")
                        Spacer()
                        Button("履歴を消去", role: .destructive) { Task { await model.clearHistory() } }
                            .disabled(profileHistory.isEmpty)
                    }
                    ForEach(profileHistory.prefix(50)) { entry in
                        VStack(alignment: .leading) {
                            Text(entry.title.isEmpty ? (entry.url.host ?? entry.url.absoluteString) : entry.title)
                                .lineLimit(1)
                            HStack {
                                Text(entry.url.absoluteString).lineLimit(1)
                                Spacer()
                                Text(entry.visitedAt, style: .relative)
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                }
                Section("ダウンロード") {
                    if profileDownloads.isEmpty {
                        Text("ダウンロードはありません。").foregroundStyle(.secondary)
                    }
                    ForEach(profileDownloads.prefix(30)) { download in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(download.suggestedFilename ?? download.sourceURL.lastPathComponent)
                                    .lineLimit(1)
                                Spacer()
                                Text(download.state.rawValue)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if download.state == .downloading,
                               let total = download.totalBytes,
                               total > 0 {
                                ProgressView(
                                    value: Double(download.receivedBytes),
                                    total: Double(total)
                                )
                            }
                            HStack {
                                Text(byteCount(download.receivedBytes))
                                if let total = download.totalBytes { Text("/ \(byteCount(total))") }
                                if let hash = download.contentHash {
                                    Spacer()
                                    Text("SHA-256 \(hash.prefix(12))…").monospaced()
                                }
                            }
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            if let failure = download.failureDescription, !failure.isEmpty {
                                Text(failure).font(.caption).foregroundStyle(.red)
                            }
                        }
                    }
                }
            }
            .padding(20)
            .tabItem { Label("ライブラリ", systemImage: "books.vertical") }

            WorkspaceSettingsView()
                .tabItem { Label("ワークスペース", systemImage: "folder.badge.gearshape") }

            ExtensionSettingsView()
                .tabItem { Label("拡張機能", systemImage: "puzzlepiece.extension") }

            Form {
                Section("localhost Automation API") {
                    LabeledContent("Endpoint", value: model.automationEndpoint ?? "停止中")
                    LabeledContent("Token file", value: model.automationTokenFile ?? "—")
                    LabeledContent("MCP read-only token", value: model.mcpTokenFile ?? "—")
                    if let path = model.automationTokenFile {
                        Button("CLIコマンドをコピー") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString("gargantua --token-file '\(path)' server status", forType: .string)
                        }
                    }
                    Text("loopback限定、Bearer認証、scope認可、監査ログ付き。WebSocketとMCPも同じ権限モデルを使用します。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(20)
            .tabItem { Label("Automation", systemImage: "network") }
        }
        .frame(minWidth: 780, minHeight: 620)
    }

    private var dashboardPermissions: [PermissionScope] {
        [
            .bookmarksRead, .historyRead, .launcherRead, .launcherWrite, .structuredDataRead,
            .structuredDataWrite, .workspaceRead, .workspaceWrite, .tabsRead,
            .agentOperate,
        ]
    }

    private var activeDashboard: DashboardDefinition? {
        guard let profileID = model.activeProfileID else { return nil }
        return model.snapshot.dashboards.first { $0.profileID == profileID }
    }

    private var profileBookmarks: [Bookmark] {
        guard let profileID = model.activeProfileID else { return [] }
        return model.snapshot.bookmarks.filter { $0.profileID == profileID }
    }

    private var profileHistory: [HistoryEntry] {
        guard let profileID = model.activeProfileID else { return [] }
        return model.snapshot.history.filter { $0.profileID == profileID }.sorted { $0.visitedAt > $1.visitedAt }
    }

    private var profileDownloads: [BrowserDownload] {
        guard let profileID = model.activeProfileID else { return [] }
        return model.snapshot.downloads.filter { $0.profileID == profileID }.sorted { $0.updatedAt > $1.updatedAt }
    }

    private var sitePermissionGrants: [PermissionGrant] {
        guard let profileID = model.activeProfileID else { return [] }
        return model.snapshot.permissions.filter {
            $0.profileID == profileID
                && $0.subject == .user("local-owner")
                && ($0.scope == .cameraCapture || $0.scope == .microphoneCapture)
        }
    }

    private func permissionBinding(_ scope: PermissionScope) -> Binding<Bool> {
        Binding(
            get: {
                guard let profileID = model.activeProfileID else { return false }
                return model.snapshot.dashboards.first { $0.profileID == profileID }?.grantedPermissions.contains(scope) == true
            },
            set: { value in Task { await model.setDashboardPermission(scope, granted: value) } }
        )
    }

    private func browserSettingBinding(
        _ setting: BrowserAppModel.ProfileBrowserSetting
    ) -> Binding<Bool> {
        Binding(
            get: {
                guard let profile = model.activeProfile else { return false }
                switch setting {
                case .webKitJavaScript: return profile.browserSettings.webKit.javaScriptEnabled
                case .webKitLinkPreviews: return profile.browserSettings.webKit.linkPreviewsEnabled
                case .webKitMediaAutoplay: return profile.browserSettings.webKit.mediaAutoplayEnabled
                case .webKitDeveloperTools: return profile.browserSettings.webKit.developerToolsEnabled
                case .webKitExtensions: return profile.browserSettings.webKit.extensionsEnabled
                case .chromeJavaScript: return profile.browserSettings.chrome.javaScriptEnabled
                case .chromeImages: return profile.browserSettings.chrome.imagesEnabled
                case .chromeLocalStorage: return profile.browserSettings.chrome.localStorageEnabled
                case .chromeDeveloperTools: return profile.browserSettings.chrome.developerToolsEnabled
                case .chromeExtensions: return profile.browserSettings.chrome.extensionsEnabled
                }
            },
            set: { enabled in
                Task { await model.setProfileBrowserSetting(setting, enabled: enabled) }
            }
        )
    }

    private func byteCount(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
}

private struct URLRuleSettingsSection: View {
    @EnvironmentObject private var model: BrowserAppModel
    @State private var host = ""
    @State private var profileID: ProfileID?
    @State private var engineID: RenderingEngineID?

    var body: some View {
        Section("URL別ルール（明示設定）") {
            HStack {
                TextField("example.com", text: $host)
                Picker("プロフィール", selection: $profileID) {
                    Text("選択").tag(ProfileID?.none)
                    ForEach(model.profiles) { Text($0.name).tag(Optional($0.id)) }
                }
                .labelsHidden()
                Picker("ブラウザ", selection: $engineID) {
                    Text("Profile設定").tag(RenderingEngineID?.none)
                    ForEach(model.availableEngines, id: \.id) { Text($0.displayName).tag(Optional($0.id)) }
                }
                .labelsHidden()
                Button("追加") {
                    guard let profileID else { return }
                    Task {
                        await model.addHostRule(host: host, profileID: profileID, engineID: engineID)
                        host = ""
                    }
                }
                .disabled(host.isEmpty || profileID == nil)
            }
            ForEach(model.snapshot.urlRules) { rule in
                HStack {
                    Text(ruleLabel(rule.pattern)).lineLimit(1)
                    Spacer()
                    Text(model.profiles.first { $0.id == rule.profileID }?.name ?? "選択")
                        .foregroundStyle(.secondary)
                    Text(rule.engineID == .chromium ? "Chrome" : rule.engineID == .webkit ? "WebKit" : "Profile")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Button(role: .destructive) {
                        Task { await model.deleteURLRule(rule.id) }
                    } label: { Image(systemName: "trash") }
                    .buttonStyle(.plain)
                }
            }
        }
        .onAppear { profileID = model.activeProfileID }
    }

    private func ruleLabel(_ pattern: URLMatchPattern) -> String {
        switch pattern {
        case let .exact(url): url.absoluteString
        case let .origin(scheme, host, port): "\(scheme)://\(host)\(port.map { ":\($0)" } ?? "")"
        case let .host(host, includeSubdomains): includeSubdomains ? "*.\(host)" : host
        case let .pathPrefix(host, path): host + path
        case let .scheme(scheme): scheme + ":"
        }
    }
}

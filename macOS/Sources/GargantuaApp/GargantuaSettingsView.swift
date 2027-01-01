import AppKit
import GargantuaCore
import SwiftUI

struct ProfileBrowserSettingsView: View {
    @EnvironmentObject private var model: BrowserAppModel

    var body: some View {
        SettingsPage(
            title: "ブラウザ",
            description: "このプロフィールで使うブラウザを設定します。",
            profileScoped: true
        ) {
            SettingsSurface {
                SettingsSectionHeader(
                    title: "標準ブラウザ",
                    description: "新しいタブを開くときの既定エンジン",
                    systemImage: "safari"
                )

                SettingsDivider()

                HStack(spacing: 18) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("新しいタブ")
                            .font(.body.weight(.medium))
                        Text("タブごとに後からブラウザを切り替えることもできます。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("新しいタブで使用", selection: Binding(
                        get: { model.activeProfile?.preferredEngine ?? .webkit },
                        set: { engine in Task { await model.setPreferredEngine(engine) } }
                    )) {
                        if let preferred = model.activeProfile?.preferredEngine,
                           !model.availableEngines.contains(where: { $0.id == preferred }) {
                            Text("利用できません").tag(preferred)
                        }
                        ForEach(model.availableEngines, id: \.id) { engine in
                            Text(engine.displayName).tag(engine.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 150)
                    .disabled(model.activeProfileID == nil)
                }
            }

            SettingsSurface {
                SettingsSectionHeader(
                    title: "ブラウザ別設定",
                    description: "設定は対象ブラウザのタブへ再読み込みして適用されます。",
                    systemImage: "slider.horizontal.3"
                )

                SettingsDivider()

                HStack(alignment: .top, spacing: 18) {
                    BrowserCapabilityColumn(
                        title: "WebKit",
                        description: "Safariと同じシステムエンジン",
                        systemImage: "safari"
                    ) {
                        BrowserCapabilityToggle(
                            title: "JavaScript",
                            description: "ページのスクリプトを実行",
                            isOn: browserSettingBinding(.webKitJavaScript)
                        )
                        BrowserCapabilityToggle(
                            title: "リンクプレビュー",
                            description: "リンク先をプレビュー表示",
                            isOn: browserSettingBinding(.webKitLinkPreviews)
                        )
                        BrowserCapabilityToggle(
                            title: "メディアの自動再生",
                            description: "音声・動画の自動再生を許可",
                            isOn: browserSettingBinding(.webKitMediaAutoplay)
                        )
                        BrowserCapabilityToggle(
                            title: "デベロッパーツール",
                            description: "Web Inspectorを利用",
                            isOn: browserSettingBinding(.webKitDeveloperTools)
                        )
                        extensionControl(
                            for: model.availableEngines.first { $0.id == .webkit },
                            requires: .webKitExtensionLoading, setting: .webKitExtensions
                        )
                    }

                    Divider()

                    BrowserCapabilityColumn(
                        title: "Chromium",
                        description: chromium?.version ?? "このビルドには CEF が含まれていません",
                        systemImage: "globe"
                    ) {
                        BrowserCapabilityToggle(
                            title: "JavaScript",
                            description: "ページのスクリプトを実行",
                            isOn: browserSettingBinding(.chromeJavaScript)
                        )
                        BrowserCapabilityToggle(
                            title: "画像",
                            description: "ページ内の画像を表示",
                            isOn: browserSettingBinding(.chromeImages)
                        )
                        BrowserCapabilityToggle(
                            title: "サイトデータ",
                            description: "ローカルストレージを保存",
                            isOn: browserSettingBinding(.chromeLocalStorage)
                        )
                        BrowserCapabilityToggle(
                            title: "デベロッパーツール",
                            description: "Chrome DevToolsを利用",
                            isOn: browserSettingBinding(.chromeDeveloperTools)
                        )
                        extensionControl(
                            for: chromium, requires: .chromiumExtensionLoading, setting: .chromeExtensions
                        )
                    }
                    .disabled(chromium == nil)
                }
                .disabled(model.activeProfileID == nil)
            }
        }
    }

    private var chromium: EngineDescriptor? { model.availableEngines.first { $0.id == .chromium } }

    @ViewBuilder
    private func extensionControl(
        for engine: EngineDescriptor?, requires capability: EngineCapability,
        setting: BrowserAppModel.ProfileBrowserSetting
    ) -> some View {
        if engine?.capabilities.contains(capability) == true {
            BrowserCapabilityToggle(
                title: "拡張機能",
                description: "このブラウザで許可済みの拡張機能を利用",
                isOn: browserSettingBinding(setting),
                showsDivider: false
            )
        } else {
            Label("このビルドでは拡張機能の読み込みに対応していません。", systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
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
}

struct GlobalURLRoutingSettingsView: View {
    @EnvironmentObject private var model: BrowserAppModel

    var body: some View {
        SettingsPage(
            title: "URLルーティング",
            description: "外部URLとURL別ルールを、すべてのプロフィールに共通する設定として管理します。"
        ) {
            SettingsSurface {
                SettingsSectionHeader(
                    title: "外部URL",
                    description: "アプリ外から届いたURLを開くプロフィールを決めます。",
                    systemImage: "arrow.up.forward.app"
                )

                SettingsDivider()

                SettingsRelationRow(steps: [
                    .init(title: "外部アプリ・CLI・MCP", systemImage: "square.and.arrow.down"),
                    .init(title: "URLルール", systemImage: "arrow.triangle.branch"),
                    .init(title: "プロフィールとブラウザ", systemImage: "person.crop.circle"),
                ])

                SettingsDivider()

                HStack(spacing: 18) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("既定のプロフィール")
                            .font(.body.weight(.medium))
                        Text("「開くたびに選択」では、ルールに一致しないURLごとにプロフィールを選びます。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("既定のプロフィール", selection: defaultProfileBinding) {
                        Text("開くたびに選択").tag(ProfileID?.none)
                        ForEach(model.profiles) { profile in
                            Text(profile.displayName(in: model.profiles)).tag(Optional(profile.id))
                        }
                    }
                    .labelsHidden()
                    .frame(width: 190)
                }
            }

            URLRuleSettingsView()
        }
    }

    private var defaultProfileBinding: Binding<ProfileID?> {
        Binding(
            get: {
                if case let .explicitlySelected(profileID) = model.snapshot.externalOpenPolicy.defaultProfile {
                    return profileID
                }
                return nil
            },
            set: { profileID in Task { await model.setDefaultProfile(profileID) } }
        )
    }
}

struct ProfilePermissionSettingsView: View {
    @EnvironmentObject private var model: BrowserAppModel

    var body: some View {
        SettingsPage(
            title: "権限",
            description: "ランチャーとWebサイトに許可する機能を管理します。",
            profileScoped: true
        ) {
            SettingsNumberedSection(number: 1, title: "ランチャー資源") {
                HStack(alignment: .center, spacing: 24) {
                    SettingsKeyValue(
                        label: "Asset revision",
                        value: activeDashboard?.assetRevision ?? "未設定"
                    )
                    SettingsKeyValue(
                        label: "Entry point",
                        value: activeDashboard?.entryPoint ?? "未設定"
                    )
                    Spacer(minLength: 20)
                    VStack(alignment: .trailing, spacing: 5) {
                        Button("ディレクトリを適用…") {
                            Task { await model.chooseDashboardDirectory() }
                        }
                        .buttonStyle(.bordered)
                        .disabled(model.activeProfileID == nil)
                        Text("HTML/CSS/JavaScriptディレクトリを適用")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Text("index.htmlを含むディレクトリをプロフィール専用のimmutable revisionとして取り込みます。symbolic linkと上限超過資源は拒否されます。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            SettingsNumberedSection(number: 2, title: "ランチャー権限") {
                HStack(alignment: .center) {
                    Text("プロフィールのデータやブラウザに対して、ランチャーが利用できる操作を分類しています。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    SettingsTag(
                        "\(grantedPermissionCount) / \(dashboardPermissions.count) を許可",
                        color: .accentColor
                    )
                }

                VStack(spacing: 0) {
                    DashboardPermissionTableGroup(
                        title: "閲覧",
                        description: "読み取りのみを許可します",
                        systemImage: "eye",
                        permissions: readingPermissions,
                        binding: permissionBinding
                    )

                    Divider()

                    DashboardPermissionTableGroup(
                        title: "ランチャーとデータ",
                        description: "表示内容と保存データを利用します",
                        systemImage: "pencil",
                        permissions: dataPermissions,
                        binding: permissionBinding
                    )

                    Divider()

                    DashboardPermissionTableGroup(
                        title: "ワークスペースと操作",
                        description: "ローカル資源とブラウザを操作します",
                        systemImage: "square.grid.2x2",
                        permissions: operationPermissions,
                        binding: permissionBinding
                    )
                }
                .background(Color.primary.opacity(0.02))
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                }
                .disabled(model.activeProfileID == nil)

                Label(
                    "ランチャーJavaScriptは許可したAPIだけを利用できます。外部通信とローカルファイルへの直接アクセスはCSPで遮断されます。",
                    systemImage: "shield.lefthalf.filled"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            SettingsNumberedSection(number: 3, title: "サイト権限") {
                HStack {
                    Text("カメラとマイクの許可はWebサイトのoriginごとに保存されます。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    SettingsTag("\(sitePermissionGrants.count) 件")
                }

                if sitePermissionGrants.isEmpty {
                    SettingsEmptyState(
                        title: "カメラまたはマイクの要求はありません",
                        description: "Webサイトがアクセスを要求すると、サイトごとの許可がここに表示されます。",
                        systemImage: "video.slash"
                    )
                } else {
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
                                HStack(spacing: 12) {
                                    Image(systemName: grant.scope == .cameraCapture ? "video" : "mic")
                                        .foregroundStyle(.secondary)
                                        .frame(width: 22)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(grant.scope == .cameraCapture ? "カメラ" : "マイク")
                                            .font(.body.weight(.medium))
                                        Text(origin)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .toggleStyle(.switch)
                        }
                    }
                }
            }
        }
    }

    private var dashboardPermissions: [PermissionScope] {
        readingPermissions.map(\.scope) + dataPermissions.map(\.scope) + operationPermissions.map(\.scope)
    }

    private var readingPermissions: [DashboardPermissionItem] { Self.readingPermissions }
    static var readingPermissions: [DashboardPermissionItem] {
        [
            .init(scope: .bookmarksRead, title: "ブックマークの閲覧", description: "保存されたブックマークを読み取ります"),
            .init(scope: .historyRead, title: "履歴の閲覧", description: "閲覧履歴を読み取ります"),
            .init(scope: .tabsRead, title: "開いているタブの閲覧", description: "現在のタブ情報を読み取ります"),
        ]
    }

    private var dataPermissions: [DashboardPermissionItem] { Self.dataPermissions }
    static var dataPermissions: [DashboardPermissionItem] {
        [
            .init(scope: .launcherRead, title: "ランチャーの閲覧", description: "ランチャーの表示内容を読み取ります"),
            .init(scope: .launcherWrite, title: "ランチャーの変更", description: "ランチャーの表示内容を更新します"),
            .init(scope: .structuredDataRead, title: "保存データの閲覧", description: "プロフィールに保存したデータを読み取ります"),
            .init(scope: .structuredDataWrite, title: "保存データの変更", description: "プロフィールに保存するデータを更新します"),
        ]
    }

    private var operationPermissions: [DashboardPermissionItem] { Self.operationPermissions }
    static var operationPermissions: [DashboardPermissionItem] {
        [
            .init(scope: .workspaceRead, title: "ワークスペースの閲覧", description: "許可済みワークスペースを読み取ります"),
            .init(scope: .workspaceWrite, title: "ワークスペースの変更", description: "ワークスペースの内容を更新します"),
            .init(scope: .agentOperate, title: "ブラウザの操作", description: "タブの作成・切り替えなどを操作します"),
        ]
    }

    private var grantedPermissionCount: Int {
        guard let dashboard = activeDashboard else { return 0 }
        return dashboardPermissions.filter(dashboard.grantedPermissions.contains).count
    }

    private var activeDashboard: DashboardDefinition? {
        guard let profileID = model.activeProfileID else { return nil }
        return model.snapshot.dashboards.first { $0.profileID == profileID }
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
}

struct ProfileActivitySettingsView: View {
    @EnvironmentObject private var model: BrowserAppModel

    var body: some View {
        SettingsPage(
            title: "履歴とダウンロード",
            description: "このプロフィールの閲覧履歴とダウンロード状況を確認します。",
            profileScoped: true
        ) {
            HStack(spacing: 14) {
                SettingsMetric(
                    title: "閲覧履歴",
                    value: "\(profileHistory.count)",
                    unit: "件",
                    systemImage: "clock.arrow.circlepath"
                )
                SettingsMetric(
                    title: "ダウンロード",
                    value: "\(profileDownloads.count)",
                    unit: "件",
                    systemImage: "arrow.down.circle"
                )
            }

            SettingsSurface {
                SettingsSectionHeader(
                    title: "履歴",
                    description: "新しい順に最大50件を表示",
                    systemImage: "clock.arrow.circlepath"
                ) {
                    Button("履歴を消去", role: .destructive) {
                        Task { await model.clearHistory() }
                    }
                    .disabled(profileHistory.isEmpty)
                }

                SettingsDivider()

                if profileHistory.isEmpty {
                    SettingsEmptyState(
                        title: "閲覧履歴はありません",
                        description: "このプロフィールで開いたWebページがここに表示されます。",
                        systemImage: "clock.badge.questionmark"
                    )
                } else {
                    ForEach(profileHistory.prefix(50)) { entry in
                        HistorySettingsRow(entry: entry)
                        if entry.id != profileHistory.prefix(50).last?.id {
                            Divider().padding(.leading, 38)
                        }
                    }
                }
            }

            SettingsSurface {
                SettingsSectionHeader(
                    title: "ダウンロード",
                    description: "ファイルの状態と検証情報",
                    systemImage: "arrow.down.circle"
                ) {
                    SettingsTag("\(profileDownloads.count) 件")
                }

                SettingsDivider()

                if profileDownloads.isEmpty {
                    SettingsEmptyState(
                        title: "ダウンロードはありません",
                        description: "ダウンロードを開始すると進捗とファイル情報がここに表示されます。",
                        systemImage: "tray"
                    )
                } else {
                    ForEach(profileDownloads.prefix(30)) { download in
                        DownloadSettingsRow(download: download)
                        if download.id != profileDownloads.prefix(30).last?.id {
                            Divider().padding(.leading, 38)
                        }
                    }
                }
            }
        }
    }

    private var profileHistory: [HistoryEntry] {
        guard let profileID = model.activeProfileID else { return [] }
        return model.snapshot.history.filter { $0.profileID == profileID }.sorted { $0.visitedAt > $1.visitedAt }
    }

    private var profileDownloads: [BrowserDownload] {
        guard let profileID = model.activeProfileID else { return [] }
        return model.snapshot.downloads.filter { $0.profileID == profileID }.sorted { $0.updatedAt > $1.updatedAt }
    }
}

struct AutomationSettingsView: View {
    @EnvironmentObject private var model: BrowserAppModel

    var body: some View {
        SettingsPage(
            title: "Automation",
            description: "CLI、MCP、ローカルAutomation APIの接続情報を確認します。"
        ) {
            SettingsSurface {
                SettingsSectionHeader(
                    title: "localhost Automation API",
                    description: "このMacだけから接続できるローカルAPI",
                    systemImage: "network"
                ) {
                    SettingsTag(
                        model.automationEndpoint == nil ? "停止中" : "稼働中",
                        color: model.automationEndpoint == nil ? .secondary : .green
                    )
                }

                SettingsDivider()

                AutomationValueRow(
                    title: "Endpoint",
                    value: model.automationEndpoint ?? "停止中",
                    systemImage: "link"
                )
                SettingsDivider()
                AutomationValueRow(
                    title: "CLI token file",
                    value: model.automationTokenFile ?? "未作成",
                    systemImage: "terminal"
                )
                SettingsDivider()
                AutomationValueRow(
                    title: "MCP read-only token",
                    value: model.mcpTokenFile ?? "未作成",
                    systemImage: "lock"
                )
            }

            SettingsSurface {
                SettingsSectionHeader(
                    title: "接続方法",
                    description: "クライアントごとに異なる権限で同じローカルAPIへ接続します。",
                    systemImage: "point.3.connected.trianglepath.dotted"
                )

                SettingsDivider()

                AutomationClientRow(
                    title: "CLI",
                    description: "フル権限tokenでコマンドラインから操作",
                    systemImage: "terminal"
                ) {
                    if let path = model.automationTokenFile {
                        Button("コマンドをコピー") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(
                                "gargantua --token-file '\(path)' server status",
                                forType: .string
                            )
                        }
                    }
                }
                SettingsDivider()
                AutomationClientRow(
                    title: "MCP",
                    description: "読み取り専用tokenでAIクライアントから参照",
                    systemImage: "server.rack"
                )
                SettingsDivider()
                AutomationClientRow(
                    title: "WebSocket",
                    description: "Bearer認証とscope認可を維持した双方向接続",
                    systemImage: "arrow.left.arrow.right"
                )

                SettingsDivider()

                Label(
                    "loopback限定・Bearer認証・scope認可・監査ログがすべての接続方法に適用されます。",
                    systemImage: "shield.checkered"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }
}

struct SettingsPage<Content: View>: View {
    @EnvironmentObject private var model: BrowserAppModel
    let title: String
    let description: String
    let profileScoped: Bool
    private let content: Content

    init(
        title: String,
        description: String,
        profileScoped: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.description = description
        self.profileScoped = profileScoped
        self.content = content()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                SettingsPageHeader(title: title, description: description)

                if profileScoped {
                    SettingsProfileCaption(profileName: model.activeProfile?.name)
                }

                content
            }
            .padding(30)
            .frame(maxWidth: 1120, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

struct SettingsSurface<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            content
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
        }
    }
}

struct SettingsSectionHeader<Trailing: View>: View {
    let title: String
    let description: String
    let systemImage: String
    private let trailing: Trailing

    init(
        title: String,
        description: String,
        systemImage: String,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.description = description
        self.systemImage = systemImage
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.tint)
                .frame(width: 32, height: 32)
                .background(Color.accentColor.opacity(0.12), in: Circle())

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline)
                Text(description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)
            trailing
        }
    }
}

extension SettingsSectionHeader where Trailing == EmptyView {
    init(title: String, description: String, systemImage: String) {
        self.init(title: title, description: description, systemImage: systemImage) { EmptyView() }
    }
}

struct SettingsTag: View {
    let text: String
    let color: Color

    init(_ text: String, color: Color = .secondary) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(color.opacity(0.12), in: Capsule())
    }
}

struct SettingsDivider: View {
    var body: some View {
        Divider().opacity(0.7)
    }
}

struct SettingsProfileCaption: View {
    let profileName: String?

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "person.crop.circle")
            Text(
                profileName.map { "この設定は「\($0)」プロフィールだけに保存されます" }
                    ?? "プロフィールが選択されていません"
            )
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

struct SettingsNumberedSection<Content: View>: View {
    let number: Int
    let title: String
    private let content: Content

    init(number: Int, title: String, @ViewBuilder content: () -> Content) {
        self.number = number
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider()
            Text("\(number). \(title)")
                .font(.headline)
            content
        }
    }
}

struct SettingsPageHeader: View {
    let title: String
    let description: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 28, weight: .semibold))
            Text(description)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

struct SettingsEmptyState: View {
    let title: String
    let description: String
    let systemImage: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 24))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(.body.weight(.medium))
            Text(description)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 22)
        .frame(maxWidth: .infinity)
    }
}

struct SettingsRelationStep {
    let title: String
    let systemImage: String
}

struct SettingsRelationRow: View {
    let steps: [SettingsRelationStep]

    var body: some View {
        HStack(spacing: 10) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                HStack(spacing: 7) {
                    Image(systemName: step.systemImage)
                        .foregroundStyle(.secondary)
                    Text(step.title)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))

                if index < steps.count - 1 {
                    Image(systemName: "chevron.right")
                        .font(.caption.bold())
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct BrowserCapabilityColumn<Content: View>: View {
    let title: String
    let description: String
    let systemImage: String
    private let content: Content

    init(
        title: String,
        description: String,
        systemImage: String,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.description = description
        self.systemImage = systemImage
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .foregroundStyle(.tint)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline.bold())
                    Text(description).font(.caption2).foregroundStyle(.secondary)
                }
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

private struct BrowserCapabilityToggle: View {
    let title: String
    let description: String
    @Binding var isOn: Bool
    var showsDivider = true

    var body: some View {
        VStack(spacing: 9) {
            Toggle(isOn: $isOn) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.callout.weight(.medium))
                    Text(description).font(.caption2).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            if showsDivider { Divider() }
        }
    }
}

private struct SettingsKeyValue: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.body.weight(.medium)).textSelection(.enabled)
        }
    }
}

struct DashboardPermissionItem: Identifiable {
    let scope: PermissionScope
    let title: String
    let description: String
    var id: String { scope.rawValue }
}

private struct DashboardPermissionTableGroup: View {
    let title: String
    let description: String
    let systemImage: String
    let permissions: [DashboardPermissionItem]
    let binding: (PermissionScope) -> Binding<Bool>

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 0) {
                heading.frame(width: 230, alignment: .topLeading)
                Divider()
                rows.frame(minWidth: 440)
            }
            VStack(alignment: .leading, spacing: 0) {
                heading
                Divider()
                rows
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var heading: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.callout.weight(.semibold))
                Text(description)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
    }

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(Array(permissions.enumerated()), id: \.element.id) { index, permission in
                HStack(alignment: .center, spacing: 14) {
                    Text(permission.title)
                        .font(.callout.weight(.medium))
                        .frame(width: 190, alignment: .leading)
                    Text(permission.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Toggle(permission.title, isOn: binding(permission.scope))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)

                if index < permissions.count - 1 {
                    Divider()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

private struct SettingsMetric: View {
    let title: String
    let value: String
    let unit: String
    let systemImage: String

    var body: some View {
        SettingsSurface {
            HStack(spacing: 14) {
                Image(systemName: systemImage)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.tint)
                    .frame(width: 38, height: 38)
                    .background(Color.accentColor.opacity(0.12), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.caption).foregroundStyle(.secondary)
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(value).font(.title2.bold())
                        Text(unit).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
        }
    }
}

private struct HistorySettingsRow: View {
    let entry: HistoryEntry

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "globe")
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 26)
                .background(Color.primary.opacity(0.045), in: Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.title.isEmpty ? (entry.url.host ?? entry.url.absoluteString) : entry.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Text(entry.url.absoluteString)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 12)
            Text(entry.visitedAt, style: .relative)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .monospacedDigit()
        }
        .padding(.vertical, 2)
    }
}

private struct DownloadSettingsRow: View {
    let download: BrowserDownload

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: download.state == .downloading ? "arrow.down.circle" : "doc")
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 26)
                .background(Color.primary.opacity(0.045), in: Circle())
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(download.suggestedFilename ?? download.sourceURL.lastPathComponent)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Spacer()
                    SettingsTag(download.state.rawValue)
                }
                if download.state == .downloading,
                   let total = download.totalBytes,
                   total > 0 {
                    ProgressView(value: Double(download.receivedBytes), total: Double(total))
                }
                HStack(spacing: 5) {
                    Text(ByteCountFormatter.string(fromByteCount: download.receivedBytes, countStyle: .file))
                    if let total = download.totalBytes {
                        Text("/ \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))")
                    }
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
        .padding(.vertical, 2)
    }
}

private struct AutomationValueRow: View {
    let title: String
    let value: String
    let systemImage: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: systemImage)
                .foregroundStyle(.secondary)
                .frame(width: 22)
            Text(title)
                .font(.callout.weight(.medium))
                .frame(width: 150, alignment: .leading)
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct AutomationClientRow<Accessory: View>: View {
    let title: String
    let description: String
    let systemImage: String
    private let accessory: Accessory

    init(
        title: String,
        description: String,
        systemImage: String,
        @ViewBuilder accessory: () -> Accessory
    ) {
        self.title = title
        self.description = description
        self.systemImage = systemImage
        self.accessory = accessory()
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .foregroundStyle(.secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.callout.weight(.medium))
                Text(description).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            accessory
        }
    }
}

extension AutomationClientRow where Accessory == EmptyView {
    init(title: String, description: String, systemImage: String) {
        self.init(title: title, description: description, systemImage: systemImage) { EmptyView() }
    }
}

struct URLRuleSettingsView: View {
    @EnvironmentObject private var model: BrowserAppModel
    @State private var host = ""
    @State private var profileID: ProfileID?
    @State private var engineID: RenderingEngineID?

    var body: some View {
        SettingsSurface {
            SettingsSectionHeader(
                title: "URL別ルール",
                description: "一致したホストを指定したプロフィールとブラウザへ送ります。",
                systemImage: "arrow.triangle.branch"
            ) {
                SettingsTag("\(model.snapshot.urlRules.count) 件")
            }

            SettingsDivider()

            HStack(alignment: .bottom, spacing: 10) {
                URLRuleFieldLabel(title: "ホスト") {
                    TextField("example.com", text: $host)
                        .textFieldStyle(.roundedBorder)
                }
                .frame(maxWidth: .infinity)

                URLRuleFieldLabel(title: "プロフィール") {
                    Picker("プロフィール", selection: $profileID) {
                        Text("選択").tag(ProfileID?.none)
                        ForEach(model.profiles) { Text($0.displayName(in: model.profiles)).tag(Optional($0.id)) }
                    }
                    .labelsHidden()
                }
                .frame(width: 160)

                URLRuleFieldLabel(title: "ブラウザ") {
                    Picker("ブラウザ", selection: $engineID) {
                        Text("プロフィール設定").tag(RenderingEngineID?.none)
                        ForEach(model.availableEngines, id: \.id) {
                            Text($0.displayName).tag(Optional($0.id))
                        }
                    }
                    .labelsHidden()
                }
                .frame(width: 160)

                Button("追加") {
                    guard let profileID else { return }
                    Task {
                        await model.addHostRule(host: host, profileID: profileID, engineID: engineID)
                        host = ""
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || profileID == nil)
            }

            if model.snapshot.urlRules.isEmpty {
                SettingsDivider()
                SettingsEmptyState(
                    title: "URLルールはありません",
                    description: "追加したルールはホスト、プロフィール、ブラウザの関係としてここに表示されます。",
                    systemImage: "arrow.triangle.branch"
                )
            } else {
                SettingsDivider()
                ForEach(model.snapshot.urlRules) { rule in
                    HStack(spacing: 12) {
                        Image(systemName: "globe")
                            .foregroundStyle(.secondary)
                            .frame(width: 22)
                        Text(Self.ruleLabel(rule.pattern))
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        Spacer()
                        SettingsTag(model.profiles.first { $0.id == rule.profileID }?.name ?? "未選択")
                        Image(systemName: "chevron.right")
                            .font(.caption.bold())
                            .foregroundStyle(.tertiary)
                        SettingsTag(
                            rule.engineID == .chromium
                                ? "Chromium"
                                : rule.engineID == .webkit ? "WebKit" : "プロフィール設定"
                        )
                        Button(role: .destructive) {
                            Task { await model.deleteURLRule(rule.id) }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.plain)
                        .help("このルールを削除")
                    }
                }
            }
        }
        .onAppear { profileID = model.activeProfileID }
        .onChange(of: model.activeProfileID) { _, newValue in profileID = newValue }
    }

    static func ruleLabel(_ pattern: URLMatchPattern) -> String {
        switch pattern {
        case let .exact(url): url.absoluteString
        case let .origin(scheme, host, port): "\(scheme)://\(host)\(port.map { ":\($0)" } ?? "")"
        case let .host(host, includeSubdomains): includeSubdomains ? "*.\(host)" : host
        case let .pathPrefix(host, path): host + path
        case let .scheme(scheme): scheme + ":"
        }
    }
}

private struct URLRuleFieldLabel<Content: View>: View {
    let title: String
    private let content: Content

    init(title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            content
        }
    }
}

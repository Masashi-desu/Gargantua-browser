import GargantuaCore
import GargantuaExtensions
import GargantuaWorkspace
import SwiftUI

struct WorkspaceSettingsView: View {
    @EnvironmentObject private var model: BrowserAppModel
    @State private var grantFullAccess = false

    var body: some View {
        SettingsPage(
            title: "ワークスペース",
            description: "許可するディレクトリとアプリ内エディタへのアクセスを管理します。",
            profileScoped: true
        ) {
            SettingsSurface {
                SettingsSectionHeader(
                    title: "ディレクトリアクセス",
                    description: "追加時に与える権限を選んでからディレクトリを登録します。",
                    systemImage: "folder.badge.plus"
                )

                SettingsDivider()

                HStack(spacing: 18) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("追加時のアクセスレベル")
                            .font(.body.weight(.medium))
                        Text("後からワークスペースごとに変更できます。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("追加時のアクセスレベル", selection: $grantFullAccess) {
                        Text("読み取りのみ").tag(false)
                        Text("フルアクセス").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 240)
                }

                SettingsRelationRow(steps: [
                    .init(title: "選択したディレクトリ", systemImage: "folder"),
                    .init(title: "Workspace Broker", systemImage: "lock.shield"),
                    .init(title: "現在のプロフィール", systemImage: "person.crop.circle"),
                ])

                Button("ワークスペースを追加…") {
                    Task { await model.chooseWorkspace(fullAccess: grantFullAccess) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.activeProfileID == nil)

                Text("選択したディレクトリだけをプロフィール単位のWorkspace Brokerへ登録します。Webページや拡張機能が絶対パスやbookmarkを直接受け取ることはありません。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            SettingsSurface {
                SettingsSectionHeader(
                    title: "許可済みワークスペース",
                    description: "このプロフィールからアクセスできるディレクトリ",
                    systemImage: "folder.badge.gearshape"
                ) {
                    SettingsTag("\(model.workspaceGrants.count) 件")
                }

                SettingsDivider()

                if model.workspaceGrants.isEmpty {
                    SettingsEmptyState(
                        title: "許可したディレクトリはありません",
                        description: "ワークスペースを追加すると、アクセス範囲とエディタの状態がここに表示されます。",
                        systemImage: "folder.badge.questionmark"
                    )
                } else {
                    ForEach(Array(model.workspaceGrants.enumerated()), id: \.element.id) { index, grant in
                        WorkspaceGrantRow(grant: grant)
                        if index < model.workspaceGrants.count - 1 {
                            SettingsDivider()
                        }
                    }
                }
            }
        }
        .task { await model.refreshProfileIntegrations() }
        .onChange(of: model.activeProfileID) { _, _ in
            Task { await model.refreshProfileIntegrations() }
        }
    }
}

struct WorkspaceEditorSettingsView: View {
    @EnvironmentObject private var model: BrowserAppModel

    var body: some View {
        SettingsPage(
            title: InternalSettingsPage.editor.title,
            description: "このアプリの起動中、すべてのプロフィールで同じ実行ファイルを使います。"
        ) {
            SettingsSurface {
                SettingsSectionHeader(
                    title: "OpenVSCode Server",
                    description: "選択したワークスペースをアプリ内エディタで開きます。",
                    systemImage: "chevron.left.forwardslash.chevron.right"
                )

                SettingsDivider()

                SettingsRelationRow(steps: [
                    .init(title: "検証済み実行ファイル", systemImage: "checkmark.seal"),
                    .init(title: "workspace別localhost", systemImage: "network"),
                    .init(title: "アプリ内エディタ", systemImage: "rectangle.inset.filled"),
                ])

                Button("検証済み実行ファイルを設定…") {
                    Task { await model.chooseWorkspaceEditorExecutable() }
                }
                .buttonStyle(.bordered)

                Text("自動ダウンロードやPATH探索は行いません。明示選択した実行ファイルだけを、workspace別のloopback portとランダムtokenで起動します。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct WorkspaceGrantRow: View {
    @EnvironmentObject private var model: BrowserAppModel
    let grant: WorkspaceGrant
    @State private var confirmRevoke = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "folder.fill")
                    .foregroundStyle(.tint)
                    .frame(width: 26, height: 26)
                    .background(Color.accentColor.opacity(0.1), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(grant.displayName).font(.headline)
                    Text(grant.root.path)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                if !model.workspaceIsAvailable(grant.id) {
                    Label("再選択が必要", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if model.workspaceEditorIsRunning(grant.id) {
                    Label("実行中", systemImage: "circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }
            HStack(spacing: 12) {
                SettingsTag(grant.permissions.contains(.write) ? "フルアクセス" : "読み取りのみ")
                Spacer()
                Toggle("書き込み・ターミナル・エディタ", isOn: Binding(
                    get: { grant.permissions.contains(.write) },
                    set: { enabled in
                        Task { await model.setWorkspaceFullAccess(grant.id, enabled: enabled) }
                    }
                ))
                .toggleStyle(.switch)
                .disabled(!model.workspaceIsAvailable(grant.id))
            }
            HStack {
                if model.workspaceEditorIsRunning(grant.id) {
                    Button("エディタを停止") {
                        Task { await model.stopWorkspaceEditor(grant.id) }
                    }
                } else {
                    Button("エディタをアプリ内で開く") {
                        Task { await model.startWorkspaceEditor(grant) }
                    }
                    .disabled(!grant.permissions.contains(.editor) || !model.workspaceIsAvailable(grant.id))
                }
                Spacer()
                Button("許可を取り消す", role: .destructive) { confirmRevoke = true }
            }
        }
        .padding(.vertical, 4)
        .confirmationDialog(
            "「\(grant.displayName)」へのアクセスを取り消しますか？",
            isPresented: $confirmRevoke,
            titleVisibility: .visible
        ) {
            Button("アクセスを取り消す", role: .destructive) {
                Task { await model.revokeWorkspace(grant.id) }
            }
            Button("キャンセル", role: .cancel) {}
        }
    }
}

struct ExtensionPackageSettingsView: View {
    @EnvironmentObject private var model: BrowserAppModel
    @State private var format: ExtensionFormat = .gargantua
    @State private var identifier = ""

    var body: some View {
        SettingsPage(
            title: InternalSettingsPage.packages.title,
            description: "すべてのプロフィールで利用できるパッケージを管理します。"
        ) {
            SettingsSurface {
                SettingsSectionHeader(
                    title: "パッケージを取り込む",
                    description: "検証したパッケージを管理領域へコピーします。",
                    systemImage: "shippingbox"
                )

                SettingsDivider()

                SettingsRelationRow(steps: [
                    .init(title: "パッケージ", systemImage: "shippingbox"),
                    .init(title: "Manifest検証", systemImage: "checkmark.shield"),
                    .init(title: "共通管理領域", systemImage: "externaldrive"),
                ])

                HStack(alignment: .bottom, spacing: 10) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("形式")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Picker("形式", selection: $format) {
                            Text("Gargantua").tag(ExtensionFormat.gargantua)
                            Text("Chrome拡張機能").tag(ExtensionFormat.chromium)
                            Text("WebKit WebExtension").tag(ExtensionFormat.webKit)
                        }
                        .labelsHidden()
                    }
                    .frame(width: 190)

                    VStack(alignment: .leading, spacing: 5) {
                        Text("拡張機能ID")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        TextField("org.example.extension", text: $identifier)
                            .textFieldStyle(.roundedBorder)
                    }
                    .frame(maxWidth: .infinity)

                    Button("ディレクトリを選択…") {
                        Task { await model.chooseAndInstallExtension(format: format, identifier: identifier) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        model.activeProfileID == nil
                            || identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                }

                Text("取り込み後、使いたいプロフィールの「拡張機能」で追加してください。権限は自動で付与されません。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            SettingsSurface {
                SettingsSectionHeader(
                    title: "取り込み済みのパッケージ",
                    description: "アンインストールすると、すべてのプロフィールから削除されます。",
                    systemImage: "puzzlepiece.extension"
                )
                if model.managedExtensions.isEmpty {
                    Text("取り込み済みのパッケージはありません")
                }
                ForEach(model.managedExtensions, id: \.installation.manifest.id) { item in
                    SettingsDivider()
                    ExtensionPackageRow(item: item)
                }
            }
        }
        .task { await model.refreshProfileIntegrations() }
    }
}

private struct ExtensionPackageRow: View {
    @EnvironmentObject private var model: BrowserAppModel
    let item: ManagedExtension
    @State private var confirmGlobalUninstall = false

    var body: some View {
        let manifest = item.installation.manifest
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(manifest.name).font(.headline)
                Text("\(manifest.id.rawValue) · \(manifest.version) · \(ExtensionLabels.formatLabel(manifest.format))")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("アンインストール…", role: .destructive) { confirmGlobalUninstall = true }
        }
        .confirmationDialog(
            "「\(manifest.name)」をすべてのプロフィールから削除しますか？",
            isPresented: $confirmGlobalUninstall,
            titleVisibility: .visible
        ) {
            Button("完全にアンインストール", role: .destructive) {
                Task { await model.uninstallExtensionGlobally(manifest.id) }
            }
            Button("キャンセル", role: .cancel) {}
        }
    }
}

struct ExtensionSettingsView: View {
    @EnvironmentObject private var model: BrowserAppModel

    var body: some View {
        SettingsPage(
            title: "拡張機能",
            description: "このプロフィールで使う拡張機能と権限を管理します。",
            profileScoped: true
        ) {
            SettingsSurface {
                SettingsSectionHeader(
                    title: "利用できる拡張機能",
                    description: "使いたい拡張機能をこのプロフィールに追加できます。",
                    systemImage: "puzzlepiece.extension"
                ) {
                    SettingsTag("\(model.managedExtensions.count) 件")
                }

                SettingsDivider()

                if model.managedExtensions.isEmpty {
                    SettingsEmptyState(
                        title: "インストール済みの拡張機能はありません",
                        description: "グローバル設定の「拡張機能パッケージ」で取り込んでください。",
                        systemImage: "puzzlepiece.extension"
                    )
                } else {
                    ForEach(Array(model.managedExtensions.enumerated()), id: \.element.installation.manifest.id) { index, item in
                        ExtensionManagementRow(item: item, profileID: model.activeProfileID)
                            .id("\(item.installation.manifest.id.rawValue)-\(model.activeProfileID?.description ?? "none")")
                        if index < model.managedExtensions.count - 1 {
                            SettingsDivider()
                        }
                    }
                }
            }
        }
        .task { await model.refreshProfileIntegrations() }
        .onChange(of: model.activeProfileID) { _, _ in
            Task { await model.refreshProfileIntegrations() }
        }
    }
}

private struct ExtensionManagementRow: View {
    @EnvironmentObject private var model: BrowserAppModel
    let item: ManagedExtension
    let profileID: ProfileID?
    @State private var selectedEngine: RenderingEngineID

    init(item: ManagedExtension, profileID: ProfileID?) {
        self.item = item
        self.profileID = profileID
        let bindingEngine = profileID.flatMap { item.installation.binding(profileID: $0)?.engineID }
        let supported = item.compatibility.first(where: \.canEnable)?.engineID
        _selectedEngine = State(initialValue: bindingEngine ?? supported ?? .webkit)
    }

    var body: some View {
        let manifest = item.installation.manifest
        let binding = profileID.flatMap { item.installation.binding(profileID: $0) }
        let selectedBrowserAllowsExtensions = model.extensionsEnabled(
            for: selectedEngine,
            profileID: profileID
        )
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(manifest.name).font(.headline)
                    Text("\(manifest.id.rawValue) · \(manifest.version) · \(ExtensionLabels.formatLabel(manifest.format))")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if binding == nil {
                    Button("このプロフィールに追加") {
                        Task { await model.attachExtension(manifest.id) }
                    }
                    .disabled(profileID == nil)
                }
            }

            ForEach(item.compatibility, id: \.engineID) { report in
                HStack(spacing: 6) {
                    Image(systemName: report.canEnable ? "checkmark.circle.fill" : "xmark.circle")
                        .foregroundStyle(report.canEnable ? .green : .secondary)
                    Text("\(ExtensionLabels.engineLabel(report.engineID)): \(report.message)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let binding {
                Picker("使用するブラウザ", selection: $selectedEngine) {
                    ForEach(item.compatibility.filter(\.canEnable), id: \.engineID) { report in
                        Text(ExtensionLabels.engineLabel(report.engineID)).tag(report.engineID)
                    }
                }
                .disabled(item.compatibility.filter(\.canEnable).isEmpty)
                Toggle("このプロフィールで有効", isOn: Binding(
                    get: { binding.isEnabled },
                    set: { enabled in
                        Task {
                            await model.setExtensionEnabled(
                                manifest.id,
                                enabled: enabled,
                                engineID: selectedEngine
                            )
                        }
                    }
                ))
                .disabled(
                    !selectedBrowserAllowsExtensions
                        || item.compatibility.first(where: { $0.engineID == selectedEngine })?.canEnable != true
                )
                if !selectedBrowserAllowsExtensions {
                    Text("このプロフィールの\(ExtensionLabels.engineLabel(selectedEngine))設定で拡張機能が無効です。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if manifest.requestedPermissions.isEmpty {
                    Text("追加のGargantua権限要求はありません。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("プロフィール別の権限").font(.subheadline.bold())
                    ForEach(manifest.requestedPermissions.sorted(by: { $0.rawValue < $1.rawValue }), id: \.rawValue) { permission in
                        Toggle(ExtensionLabels.permissionLabel(permission), isOn: Binding(
                            get: { binding.grantedPermissions.contains(permission.scope) },
                            set: { granted in
                                Task {
                                    await model.setExtensionPermission(
                                        permission,
                                        for: manifest.id,
                                        granted: granted
                                    )
                                }
                            }
                        ))
                    }
                }
                Button("プロフィールから削除", role: .destructive) {
                    Task { await model.removeExtensionFromActiveProfile(manifest.id) }
                }
            }
        }
        .padding(.vertical, 6)
    }
}

enum ExtensionLabels {
    static func engineLabel(_ id: RenderingEngineID) -> String {
        id == .webkit ? "WebKit" : id == .chromium ? "Chromium" : id.rawValue
    }

    static func formatLabel(_ format: ExtensionFormat) -> String {
        switch format {
        case .chromium: "Chrome"
        case .webKit: "WebKit"
        case .gargantua: "Gargantua"
        }
    }

    static func permissionLabel(_ permission: ExtensionPermission) -> String {
        switch permission {
        case .profileRead: "プロフィール情報の読み取り"
        case .dataRead: "拡張機能データの読み取り"
        case .dataWrite: "拡張機能データの書き込み"
        case .pageRead: "ページ内容の読み取り"
        case .pageModify: "ページの操作・変更"
        case .localFilesRead: "許可済みワークスペースの読み取り"
        case .localFilesWrite: "許可済みワークスペースの書き込み"
        case .externalNetwork: "外部ネットワーク通信"
        case .agentOperate: "エージェント操作"
        case .devTools: "開発者ツール"
        }
    }
}

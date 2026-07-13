import GargantuaCore
import GargantuaExtensions
import GargantuaWorkspace
import SwiftUI

struct WorkspaceSettingsView: View {
    @EnvironmentObject private var model: BrowserAppModel
    @State private var grantFullAccess = false

    var body: some View {
        Form {
            Section("ディレクトリアクセス") {
                Toggle("書き込み・ターミナル・エディタも許可", isOn: $grantFullAccess)
                Button("ワークスペースを追加…") {
                    Task { await model.chooseWorkspace(fullAccess: grantFullAccess) }
                }
                .disabled(model.activeProfileID == nil)
                Text("選択したディレクトリだけをプロフィール単位のWorkspace Brokerへ登録します。Webページや拡張機能が絶対パスやbookmarkを直接受け取ることはありません。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("許可済みワークスペース") {
                if model.workspaceGrants.isEmpty {
                    Text("このプロフィールに許可したディレクトリはありません。")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.workspaceGrants, id: \.id) { grant in
                    WorkspaceGrantRow(grant: grant)
                }
            }

            Section("OpenVSCode Server") {
                Button("検証済み実行ファイルを設定…") {
                    Task { await model.chooseWorkspaceEditorExecutable() }
                }
                Text("自動ダウンロードやPATH探索は行いません。明示選択した実行ファイルだけを、workspace別のloopback portとランダムtokenで起動します。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .task { await model.refreshProfileIntegrations() }
        .onChange(of: model.activeProfileID) { _, _ in
            Task { await model.refreshProfileIntegrations() }
        }
    }
}

private struct WorkspaceGrantRow: View {
    @EnvironmentObject private var model: BrowserAppModel
    let grant: WorkspaceGrant
    @State private var confirmRevoke = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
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
            Toggle("書き込み・ターミナル・エディタ", isOn: Binding(
                get: { grant.permissions.contains(.write) },
                set: { enabled in
                    Task { await model.setWorkspaceFullAccess(grant.id, enabled: enabled) }
                }
            ))
            .disabled(!model.workspaceIsAvailable(grant.id))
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

struct ExtensionSettingsView: View {
    @EnvironmentObject private var model: BrowserAppModel
    @State private var format: ExtensionFormat = .gargantua
    @State private var identifier = ""

    var body: some View {
        Form {
            Section("パッケージを取り込む") {
                Picker("形式", selection: $format) {
                    Text("Gargantua").tag(ExtensionFormat.gargantua)
                    Text("Chrome拡張機能").tag(ExtensionFormat.chromium)
                    Text("WebKit WebExtension").tag(ExtensionFormat.webKit)
                }
                TextField("org.example.extension", text: $identifier)
                Button("パッケージディレクトリを選択…") {
                    Task { await model.chooseAndInstallExtension(format: format, identifier: identifier) }
                }
                .disabled(model.activeProfileID == nil || identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Text("manifestの権限は要求として表示され、現在のプロフィールへ自動付与されません。取り込んだパッケージは管理領域へ検証付きでコピーされます。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("共通拡張機能マネージャ") {
                if model.managedExtensions.isEmpty {
                    Text("インストール済みの拡張機能はありません。")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.managedExtensions, id: \.installation.manifest.id) { item in
                    ExtensionManagementRow(item: item, profileID: model.activeProfileID)
                        .id("\(item.installation.manifest.id.rawValue)-\(model.activeProfileID?.description ?? "none")")
                }
            }
        }
        .padding(20)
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
    @State private var confirmGlobalUninstall = false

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
                    Text("\(manifest.id.rawValue) · \(manifest.version) · \(formatLabel(manifest.format))")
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
                    Text("\(engineLabel(report.engineID)): \(report.message)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let binding {
                Picker("使用するブラウザ", selection: $selectedEngine) {
                    ForEach(item.compatibility.filter(\.canEnable), id: \.engineID) { report in
                        Text(engineLabel(report.engineID)).tag(report.engineID)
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
                    Text("このプロフィールの\(engineLabel(selectedEngine))設定で拡張機能が無効です。")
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
                        Toggle(permissionLabel(permission), isOn: Binding(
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
                HStack {
                    Button("プロフィールから削除", role: .destructive) {
                        Task { await model.removeExtensionFromActiveProfile(manifest.id) }
                    }
                    Spacer()
                    Button("すべてからアンインストール…", role: .destructive) {
                        confirmGlobalUninstall = true
                    }
                }
            } else {
                HStack {
                    Spacer()
                    Button("すべてからアンインストール…", role: .destructive) {
                        confirmGlobalUninstall = true
                    }
                }
            }
        }
        .padding(.vertical, 6)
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

    private func engineLabel(_ id: RenderingEngineID) -> String {
        id == .webkit ? "WebKit" : id == .chromium ? "Chrome" : id.rawValue
    }

    private func formatLabel(_ format: ExtensionFormat) -> String {
        switch format {
        case .chromium: "Chrome"
        case .webKit: "WebKit"
        case .gargantua: "Gargantua"
        }
    }

    private func permissionLabel(_ permission: ExtensionPermission) -> String {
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

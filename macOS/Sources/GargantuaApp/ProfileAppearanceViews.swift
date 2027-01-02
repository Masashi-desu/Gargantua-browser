import AppKit
import GargantuaCore
import GargantuaData
import GargantuaRuntime
import GargantuaSync
import SwiftUI
import UniformTypeIdentifiers

extension InternalSettingsPage {
    var title: String {
        switch self {
        case .profile: "プロフィール"
        case .profiles: "プロフィールの管理"
        case .packages: "拡張機能パッケージ"
        case .editor: "ワークスペースエディタ"
        case .design: "デザイン"
        case .browser: "閲覧エンジン"
        case .permissions: "権限"
        case .launcher: "ランチャー"
        case .bookmarks: "ブックマーク"
        case .activity: "履歴とダウンロード"
        case .database: "データベース"
        case .workspace: "ワークスペース"
        case .extensions: "拡張機能"
        case .files: "ローカルファイル"
        case .routing: "URL の振り分け"
        case .automation: "Automation"
        case .sync: "クラウド同期"
        case .providers: "エージェントハーネス"
        }
    }
}

struct GargantuaSettingsView: View {
    private enum Scope: String, CaseIterable {
        case profile = "プロフィール"
        case global = "グローバル"
    }

    @EnvironmentObject private var model: BrowserAppModel

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            detail
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Keep action colors independent from the decorative profile palette. Some valid
        // profile colors are intentionally dark and otherwise make enabled controls look disabled.
        .tint(Color(nsColor: .controlAccentColor))
    }

    private var sidebar: some View {
        VStack(spacing: 10) {
            Picker("設定範囲", selection: scopeBinding) {
                ForEach(Scope.allCases, id: \.self) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.top, 14)

            List(selection: settingsPageSelection) {
                if scopeBinding.wrappedValue == .profile {
                    Section("プロフィール") {
                        Label("プロフィール", systemImage: "person.crop.circle")
                            .tag(InternalSettingsPage.profile)
                        Label("デザイン", systemImage: "paintpalette")
                            .tag(InternalSettingsPage.design)
                    }

                    Section("ブラウザ") {
                        Label("ブラウザ", systemImage: "safari")
                            .tag(InternalSettingsPage.browser)
                        Label("権限", systemImage: "hand.raised")
                            .tag(InternalSettingsPage.permissions)
                    }

                    Section("コンテンツ") {
                        Label("ランチャー", systemImage: "square.grid.2x2")
                            .tag(InternalSettingsPage.launcher)
                        Label("ブックマーク", systemImage: "book")
                            .tag(InternalSettingsPage.bookmarks)
                        Label("履歴とダウンロード", systemImage: "clock.arrow.circlepath")
                            .tag(InternalSettingsPage.activity)
                    }

                    Section("データと連携") {
                        Label("データベース", systemImage: "cylinder.split.1x2")
                            .tag(InternalSettingsPage.database)
                        Label("ワークスペース", systemImage: "folder.badge.gearshape")
                            .tag(InternalSettingsPage.workspace)
                        Label("拡張機能", systemImage: "puzzlepiece.extension")
                            .tag(InternalSettingsPage.extensions)
                    }
                } else {
                    Label(InternalSettingsPage.profiles.title, systemImage: "person.2")
                        .tag(InternalSettingsPage.profiles)
                    Label(InternalSettingsPage.packages.title, systemImage: "shippingbox")
                        .tag(InternalSettingsPage.packages)
                    Label(InternalSettingsPage.editor.title, systemImage: "chevron.left.forwardslash.chevron.right")
                        .tag(InternalSettingsPage.editor)
                    Label("ローカルファイル", systemImage: "folder")
                        .tag(InternalSettingsPage.files)
                    Label("クラウド同期", systemImage: "icloud")
                        .tag(InternalSettingsPage.sync)
                    Label("エージェントハーネス", systemImage: "cpu")
                        .tag(InternalSettingsPage.providers)
                    Label("URLルーティング", systemImage: "arrow.triangle.branch")
                        .tag(InternalSettingsPage.routing)
                    Label("Automation", systemImage: "network")
                        .tag(InternalSettingsPage.automation)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
        }
        .frame(width: 218)
        .background(.regularMaterial)
    }

    @ViewBuilder
    private var detail: some View {
        switch model.settingsPage {
        case .profile:
            ProfileIdentitySettingsView()
                .environmentObject(model)
        case .design:
            ProfileDesignSettingsView()
                .environmentObject(model)
        case .browser:
            ProfileBrowserSettingsView()
                .environmentObject(model)
        case .permissions:
            ProfilePermissionSettingsView()
                .environmentObject(model)
        case .launcher:
            ProfileLauncherSettingsView()
                .environmentObject(model)
        case .database:
            ProfileDatabaseSettingsView()
                .id(model.activeProfileID)
                .environmentObject(model)
        case .bookmarks:
            ProfileBookmarkManagerView()
                .environmentObject(model)
        case .activity:
            ProfileActivitySettingsView()
                .environmentObject(model)
        case .workspace:
            WorkspaceSettingsView()
                .environmentObject(model)
        case .extensions:
            ExtensionSettingsView()
                .environmentObject(model)
        case .profiles:
            ProfileChooserView(managingProfiles: true)
                .id(model.activeProfileID)
                .environmentObject(model)
        case .packages:
            ExtensionPackageSettingsView()
                .environmentObject(model)
        case .editor:
            WorkspaceEditorSettingsView()
                .environmentObject(model)
        case .files:
            SettingsPage(
                title: "ローカルファイル",
                description: "この Mac のすべてのプロフィールとプライベートタブに適用します。"
            ) {
                SettingsSurface { LocalFileSettings() }
            }
        case .sync:
            if let cloud = model.cloud {
                CloudSettingsView(sync: cloud, profiles: model.snapshot.profiles) { id, url in
                    Task { await model.openSharedTab(id, url: url) }
                }
            } else {
                ContentUnavailableView("同期を利用できません", systemImage: "icloud.slash")
            }
        case .providers:
            if let cloud = model.cloud, let profile = model.activeProfile, !profile.isEphemeral {
                ProviderSettingsView(sync: cloud, profile: profile.id, selection: $model.providerSelection) { provider in
                    Task { await model.openAgentTab(provider: provider) }
                }
            } else {
                ContentUnavailableView("通常のプロフィールで設定できます", systemImage: "cpu")
            }
        case .routing:
            GlobalURLRoutingSettingsView()
                .environmentObject(model)
        case .automation:
            AutomationSettingsView()
                .environmentObject(model)
        }
    }

    private var scopeBinding: Binding<Scope> {
        Binding(
            get: {
                switch model.settingsPage {
                case .profiles, .packages, .editor, .routing, .automation, .sync, .files, .providers: .global
                default: .profile
                }
            },
            set: { scope in
                scheduleSettingsPageSelection(scope == .profile ? .profile : .profiles)
            }
        )
    }

    private var settingsPageSelection: Binding<InternalSettingsPage?> {
        Binding(
            get: { model.settingsPage },
            set: { page in
                if let page { scheduleSettingsPageSelection(page) }
            }
        )
    }

    private func scheduleSettingsPageSelection(_ page: InternalSettingsPage) {
        guard page != model.settingsPage else { return }

        // Picker and List can reconcile their selection while SwiftUI is updating this view.
        // Publish the resulting model change after that update has completed.
        Task { @MainActor [model] in
            guard page != model.settingsPage else { return }
            model.selectSettingsPage(page)
        }
    }
}

private struct ProfileLauncherSettingsView: View {
    @EnvironmentObject private var model: BrowserAppModel
    @State private var assetRoot: URL?
    @State private var dashboardsRoot: URL?
    @State private var sources: [ProfileDashboardSource] = []
    @State private var isLoading = false
    @State private var isMutating = false
    @State private var didCopyDashboardsPath = false
    @State private var sourceError: String?
    @State private var showingCreateDashboard = false
    @State private var newDashboardName = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                settingsTitle(
                    "ランチャー",
                    description: "このプロフィールで使うダッシュボードの作成・選択と、正本の確認ができます。"
                )

                if let dashboardsRoot {
                    HStack(spacing: 12) {
                        Button {
                            copyDashboardsPath(dashboardsRoot.path)
                        } label: {
                            Label("Dashboardsパスをコピー", systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.borderedProminent)

                        if didCopyDashboardsPath {
                            Label("コピーしました", systemImage: "checkmark.circle.fill")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(dashboardsRoot.path)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }

                if model.activeProfile == nil {
                    ContentUnavailableView(
                        "プロフィールが選択されていません",
                        systemImage: "square.grid.2x2"
                    )
                    .frame(maxWidth: .infinity, minHeight: 360)
                } else if isLoading {
                    ProgressView("ランチャー情報を読み込んでいます…")
                        .frame(maxWidth: .infinity, minHeight: 260)
                } else if let assetRoot {
                    dashboardSelection

                    GroupBox {
                        VStack(alignment: .leading, spacing: 16) {
                            HStack(spacing: 12) {
                                Image(systemName: "doc.on.doc.fill")
                                    .font(.system(size: 30))
                                    .foregroundStyle(.tint)
                                    .frame(width: 42, height: 42)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("選択中の正本")
                                        .font(.headline)
                                    Text(launcherKindDescription)
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                }
                            }

                            Text(assetRoot.path)
                                .font(.system(.callout, design: .monospaced))
                                .textSelection(.enabled)
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))

                            HStack(spacing: 12) {
                                Button {
                                    NSWorkspace.shared.open(assetRoot)
                                } label: {
                                    Label("Finderで開く", systemImage: "folder")
                                }
                                .buttonStyle(.bordered)
                            }

                            Text("Gargantuaはこのフォルダを配信元として直接参照します。HTML・CSS・JavaScriptを保存すると、開いているランチャータブが自動的に再読み込みされます。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        .padding(8)
                    }
                } else {
                    ContentUnavailableView(
                        "ランチャー資源が見つかりません",
                        systemImage: "folder.badge.questionmark",
                        description: Text("ランチャーを開き直してから再度確認してください。")
                    )
                    .frame(maxWidth: .infinity, minHeight: 360)
                }
            }
            .padding(30)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(settingsBackground)
        .task(id: loadIdentifier) { await loadLauncherSettings() }
        .sheet(isPresented: $showingCreateDashboard) {
            createDashboardSheet
        }
    }

    private var dashboardSelection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(sources) { source in
                    if source.isSelected {
                        dashboardSourceRow(source)
                            .accessibilityElement(children: .combine)
                            .accessibilityValue("選択中")
                    } else {
                        Button {
                            Task { await selectDashboard(source) }
                        } label: {
                            dashboardSourceRow(source)
                        }
                        .buttonStyle(.plain)
                        .disabled(!source.isValid || isMutating)
                    }

                    if source.id != sources.last?.id { Divider() }
                }

                Divider()
                Button {
                    newDashboardName = ""
                    sourceError = nil
                    showingCreateDashboard = true
                } label: {
                    Label("新規ダッシュボード…", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .padding(10)
                .disabled(isMutating)

                if let sourceError {
                    Label(sourceError, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 10)
                }
            }
        } label: {
            Label("ダッシュボードを選択", systemImage: "rectangle.stack")
        }
    }

    private func dashboardSourceRow(_ source: ProfileDashboardSource) -> some View {
        HStack(spacing: 12) {
            Image(systemName: source.isDefault ? "house.fill" : "rectangle.stack")
                .foregroundStyle(source.isSelected ? Color.accentColor : Color.secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(source.displayName)
                        .font(.body.weight(.medium))
                    if source.isDefault {
                        Text("デフォルト")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                    }
                }
                Text("/Dashboards/\(source.relativePath)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                if !source.isValid {
                    Text("index.htmlがないか、安全に参照できないため選択できません。")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            Spacer()
            if source.isSelected {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.tint)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .background(
            Color.accentColor.opacity(source.isSelected ? 0.12 : 0),
            in: RoundedRectangle(cornerRadius: 8)
        )
    }

    private var createDashboardSheet: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("新規ダッシュボード")
                .font(.title2.weight(.semibold))
            Text("Defaultを複製し、プロフィールのDashboards直下に編集可能な正本を作成します。")
                .font(.callout)
                .foregroundStyle(.secondary)
            TextField("ダッシュボード名", text: $newDashboardName)
                .textFieldStyle(.roundedBorder)
                .onSubmit { createDashboardIfPossible() }

            if let sourceError {
                Label(sourceError, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("キャンセル") { showingCreateDashboard = false }
                    .disabled(isMutating)
                Button("作成") { createDashboardIfPossible() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmedNewDashboardName.isEmpty || isMutating)
            }
        }
        .padding(24)
        .frame(width: 440)
        .interactiveDismissDisabled(isMutating)
    }

    private var activeDashboard: DashboardDefinition? {
        guard let profileID = model.activeProfileID else { return nil }
        return model.snapshot.dashboards.first { $0.profileID == profileID }
    }

    private var loadIdentifier: String {
        "\(model.activeProfileID?.description ?? "none"):" + (activeDashboard?.assetRevision ?? "none")
    }

    private var launcherKindDescription: String {
        sources.first(where: \.isSelected)?.isDefault == true
            ? "Defaultダッシュボード"
            : "カスタムダッシュボード"
    }

    private var trimmedNewDashboardName: String {
        newDashboardName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func loadLauncherSettings() async {
        guard let profileID = model.activeProfileID else {
            assetRoot = nil
            dashboardsRoot = nil
            sources = []
            isLoading = false
            didCopyDashboardsPath = false
            sourceError = nil
            return
        }
        isLoading = true
        assetRoot = nil
        dashboardsRoot = nil
        sources = []
        didCopyDashboardsPath = false
        sourceError = nil
        let loadedDashboardsRoot = await model.dashboardsRoot(profileID: profileID)
        let loadedRoot = await model.launcherAssetRoot(profileID: profileID)
        let loadedSources: [ProfileDashboardSource]
        do {
            loadedSources = try await model.dashboardSources(profileID: profileID)
        } catch {
            loadedSources = []
            sourceError = error.localizedDescription
        }
        guard model.activeProfileID == profileID else { return }
        dashboardsRoot = loadedDashboardsRoot
        assetRoot = loadedRoot
        sources = loadedSources
        isLoading = false
    }

    private func selectDashboard(_ source: ProfileDashboardSource) async {
        guard let profileID = model.activeProfileID else { return }
        isMutating = true
        sourceError = nil
        do {
            try await model.selectDashboardSource(profileID: profileID, source: source)
            await loadLauncherSettings()
        } catch {
            sourceError = error.localizedDescription
        }
        isMutating = false
    }

    private func createDashboardIfPossible() {
        guard !trimmedNewDashboardName.isEmpty else { return }
        Task { await createDashboard() }
    }

    private func createDashboard() async {
        guard let profileID = model.activeProfileID else { return }
        isMutating = true
        sourceError = nil
        do {
            _ = try await model.createDashboardSource(
                profileID: profileID,
                name: trimmedNewDashboardName
            )
            showingCreateDashboard = false
            newDashboardName = ""
            await loadLauncherSettings()
        } catch {
            sourceError = error.localizedDescription
        }
        isMutating = false
    }

    private func copyDashboardsPath(_ path: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        didCopyDashboardsPath = pasteboard.setString(path, forType: .string)
    }
}

private struct ProfileDatabaseSettingsView: View {
    private enum DisplayMode: String {
        case diagram, text
    }

    @EnvironmentObject private var model: BrowserAppModel
    @SceneStorage("settings.database.displayMode") private var displayMode = DisplayMode.diagram
    @State private var selectedTableID: SQLiteTableSummary.ID?
    @State private var expandedTableIDs: Set<SQLiteTableSummary.ID> = []
    @State private var overview: ProfileDatabaseOverview?
    @State private var isLoading = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    Text("データベース")
                        .font(.system(size: 28, weight: .semibold))
                    Spacer()
                    Picker("データベースの表示方法", selection: $displayMode) {
                        Text("ER図").tag(DisplayMode.diagram)
                        Text("テキスト").tag(DisplayMode.text)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 174)
                    Button {
                        Task { await loadOverview() }
                    } label: {
                        Label("再読み込み", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .disabled(isLoading || model.activeProfile == nil)
                }
                if let overview {
                    HStack {
                        Text("このプロフィールのSQLiteテーブル \(overview.tables.count)件 ・ 外部キー \(overview.foreignKeys.count)件 ・ 読み取り専用")
                            .foregroundStyle(.secondary)
                        Spacer()
                        if displayMode == .diagram, let table = overview.tables.first(where: { $0.id == selectedTableID }) {
                            Button("\(table.name) の定義を表示") { displayMode = .text }
                                .buttonStyle(.link)
                                .lineLimit(1)
                        }
                    }
                    .font(.callout)
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 24)

            GeometryReader { geometry in
                if model.activeProfile == nil {
                    ContentUnavailableView(
                        "プロフィールが選択されていません",
                        systemImage: "cylinder.split.1x2"
                    )
                } else if isLoading, overview == nil {
                    ProgressView("データベース情報を読み込んでいます…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage, overview == nil {
                    ContentUnavailableView(
                        "データベース情報を読み込めませんでした",
                        systemImage: "exclamationmark.triangle",
                        description: Text(errorMessage)
                    )
                } else if let overview {
                    databaseContents(overview, height: geometry.size.height)
                        .id(displayMode)
                }
            }
        }
        .background(settingsBackground)
        .task(id: model.activeProfileID) { await loadOverview() }
    }

    private func databaseContents(_ overview: ProfileDatabaseOverview, height: CGFloat) -> some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if displayMode == .diagram {
                        DatabaseRelationshipDiagram(overview: overview, selectedID: $selectedTableID)
                            .frame(height: max(415, min(840, height - 24)))
                    } else {
                        sqliteTables(overview.tables)
                        sqliteRelations(overview.foreignKeys)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
                .frame(maxWidth: displayMode == .text ? 760 : .infinity, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onAppear {
                if displayMode == .text, let selectedTableID {
                    scroll.scrollTo(selectedTableID, anchor: .top)
                }
            }
        }
    }

    private func isExpanded(_ id: SQLiteTableSummary.ID) -> Binding<Bool> {
        Binding(
            get: { selectedTableID == id || expandedTableIDs.contains(id) },
            set: { expanded in
                if expanded {
                    expandedTableIDs.insert(id)
                } else {
                    expandedTableIDs.remove(id)
                    if selectedTableID == id { selectedTableID = nil }
                }
            }
        )
    }

    @ViewBuilder
    private func sqliteTables(_ tables: [SQLiteTableSummary]) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 0) {
                if tables.isEmpty {
                    Text("このプロフィールに属するSQLiteテーブルはありません。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(8)
                } else {
                    ForEach(Array(tables.enumerated()), id: \.element.id) { index, table in
                        DisclosureGroup(isExpanded: isExpanded(table.id)) {
                            VStack(alignment: .leading, spacing: 14) {
                                VStack(alignment: .leading, spacing: 7) {
                                    Text("列")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    ForEach(table.columns) { column in
                                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                                            Text(column.name)
                                                .font(.system(.callout, design: .monospaced).weight(.medium))
                                                .frame(minWidth: 150, alignment: .leading)
                                                .textSelection(.enabled)
                                            Text(column.declaredType.isEmpty ? "—" : column.declaredType)
                                                .font(.system(.caption, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                                .frame(minWidth: 80, alignment: .leading)
                                            Text(columnConstraintDescription(column))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }

                                VStack(alignment: .leading, spacing: 7) {
                                    Text("CREATE文")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    Text(table.creationSQL)
                                        .font(.system(.caption, design: .monospaced))
                                        .textSelection(.enabled)
                                        .padding(10)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
                                }
                            }
                            .padding(.top, 12)
                        } label: {
                            Text(table.id)
                                .font(.system(.body, design: .monospaced).weight(.medium))
                        }
                        .padding(8)
                        .id(table.id)
                        if index < tables.count - 1 { Divider() }
                    }
                }
            }
        } label: {
            Label("テーブルの定義", systemImage: "tablecells")
        }
    }

    private func sqliteRelations(_ keys: [SQLiteForeignKeySummary]) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                if keys.isEmpty {
                    Text("外部キーはありません")
                        .foregroundStyle(.secondary)
                }
                ForEach(keys.indices, id: \.self) { index in
                    let key = keys[index]
                    if index > 0 { Divider() }
                    Text("\(key.sourceTableID) → \(key.targetTableID)")
                    Text(key.columns.map { "\($0.source) → \($0.target)" }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        } label: {
            Label("リレーション", systemImage: "link")
        }
    }

    private func loadOverview() async {
        guard let profileID = model.activeProfileID else {
            overview = nil
            errorMessage = nil
            isLoading = false
            return
        }
        isLoading = true
        errorMessage = nil
        do {
            let loadedOverview = try await model.databaseOverview(profileID: profileID)
            guard model.activeProfileID == profileID else { return }
            overview = loadedOverview
        } catch {
            guard model.activeProfileID == profileID else { return }
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func columnConstraintDescription(_ column: SQLiteTableColumnSummary) -> String {
        var values: [String] = []
        if column.primaryKeyPosition > 0 { values.append("PRIMARY KEY") }
        if column.isRequired { values.append("NOT NULL") }
        if let defaultValue = column.defaultValue { values.append("DEFAULT \(defaultValue)") }
        return values.isEmpty ? "—" : values.joined(separator: " · ")
    }
}

private struct ProfileIdentitySettingsView: View {
    @EnvironmentObject private var model: BrowserAppModel
    @State private var profileName = ""
    @State private var showImage = false
    @State private var avatarColor = Color(profileHex: "#3D8B63")
    @State private var pendingColorSave: Task<Void, Never>?
    @State private var editingAvatar = false
    @State private var avatarSelection: BrowserAppModel.AvatarSelection?
    @State private var draftCrop: AvatarCrop?
    @State private var dragOrigin: AvatarCrop?
    @State private var pinchOrigin: Double?
    private let editorSize: CGFloat = 384

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                settingsTitle(
                    "プロフィール",
                    description: "このプロフィールの名称とアバターを設定します。"
                )

                if let profile = model.activeProfile {
                    let source = showImage ? model.avatarSourcePreview(for: profile) : nil
                    GroupBox {
                        HStack(alignment: .top, spacing: 22) {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("アバター").font(.headline)
                                if let source {
                                    Button { editingAvatar = true } label: {
                                        if avatarSelection == nil, let draftCrop {
                                            transformedImage(source, crop: draftCrop, diameter: 80)
                                                .frame(width: 80, height: 80).clipShape(Circle())
                                        } else {
                                            ProfileAvatarBadge(profile: profile, size: 80)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("プレビューからアバターを編集")
                                } else {
                                    ProfileAvatarBadge(profile: previewProfile(profile), size: 80)
                                }
                            }
                            Spacer()
                            VStack(spacing: 12) {
                                Picker("アバターの種類", selection: $showImage) {
                                    Text("色").tag(false)
                                    Text("画像").tag(true)
                                }
                                .labelsHidden()
                                .pickerStyle(.segmented)
                                if showImage {
                                    if let source {
                                        Button { editingAvatar = true } label: {
                                            sourcePreview(source, crop: source.crop, edge: 208)
                                                .overlay(alignment: .bottomTrailing) {
                                                    Image(systemName: "pencil").padding(6)
                                                        .background(.regularMaterial, in: Circle()).padding(8)
                                                }
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("アバターを編集")
                                    } else if let data = profile.appearance.avatar.imageData,
                                              let image = NSImage(data: data) {
                                        Image(nsImage: image).resizable().scaledToFit()
                                            .frame(width: 208, height: 208)
                                            .clipShape(RoundedRectangle(cornerRadius: 8))
                                    } else {
                                        Text("画像未選択").foregroundStyle(.secondary)
                                            .frame(width: 208, height: 208)
                                    }
                                    Button("画像を選択…", action: chooseAvatarImage)
                                } else {
                                    ColorPicker("アバターの色", selection: Binding(
                                        get: { avatarColor },
                                        set: { selectColor($0, for: profile.id) }
                                    ), supportsOpacity: false)
                                    .labelsHidden()
                                }
                            }
                            .frame(width: 208)
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .sheet(isPresented: $editingAvatar, onDismiss: resetEditor) {
                        if let image = avatarSelection?.image ?? source { cropSheet(image) }
                    }

                    GroupBox {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("名称")
                                .font(.headline)
                            HStack(spacing: 10) {
                                TextField("プロフィール名", text: $profileName)
                                    .textFieldStyle(.roundedBorder)
                                Button("保存") {
                                    Task { await model.renameProfile(profile.id, to: profileName) }
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(profileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }
                        .padding(8)
                    }
                } else {
                    ContentUnavailableView(
                        "プロフィールが選択されていません",
                        systemImage: "person.crop.circle.badge.questionmark"
                    )
                    .frame(maxWidth: .infinity, minHeight: 360)
                }
            }
            .padding(30)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(settingsBackground)
        .onAppear(perform: synchronizeFields)
        .onChange(of: model.activeProfileID) { _, _ in synchronizeFields() }
        .onChange(of: model.activeProfile?.appearance.avatar) { _, _ in synchronizeAvatarColor() }
    }

    private func selectColor(_ color: Color, for profileID: ProfileID) {
        avatarColor = color
        let hex = NSColor(color).profileHexString
        pendingColorSave?.cancel()
        pendingColorSave = Task { [model] in
            // The native picker reports every drag step. Save the last selection.
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, model.activeProfileID == profileID else { return }
            await model.setActiveProfileAvatarColor(hex)
        }
    }

    private func previewProfile(_ profile: BrowserProfile) -> BrowserProfile {
        guard !showImage else { return profile }
        var preview = profile
        preview.appearance.avatar.kind = .color
        preview.appearance.avatar.colorHex = NSColor(avatarColor).profileHexString
        return preview
    }

    @ViewBuilder
    private func transformedImage(_ source: BrowserAppModel.AvatarEditorImage, crop: AvatarCrop, diameter: CGFloat) -> some View {
        if let image = NSImage(data: source.preview) {
            let scale = diameter * crop.zoom / min(source.size.width, source.size.height)
            let width = source.size.width * scale, height = source.size.height * scale
            Image(nsImage: image).resizable()
                .frame(width: width, height: height)
                .offset(x: (0.5 - crop.x) * width, y: (0.5 - crop.y) * height)
        }
    }

    private func sourcePreview(_ source: BrowserAppModel.AvatarEditorImage, crop: AvatarCrop, edge: CGFloat) -> some View {
        let size = source.size
        let ratio = min(size.width, size.height) / max(size.width, size.height)
        return transformedImage(source, crop: crop, diameter: edge * ratio)
            .frame(width: edge, height: edge)
            .background(Color(nsColor: .textBackgroundColor))
            .overlay {
                Rectangle().fill(.black.opacity(0.5))
                    .overlay { Circle().scaleEffect(ratio).blendMode(.destinationOut) }
                    .compositingGroup()
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
    }

    private func cropSheet(_ source: BrowserAppModel.AvatarEditorImage) -> some View {
        let size = source.size
        let crop = draftCrop ?? source.crop
        return VStack(alignment: .leading, spacing: 16) {
            Text("アバターを編集").font(.headline)
            HStack(spacing: 24) {
                VStack {
                    Text("プレビュー")
                    transformedImage(source, crop: crop, diameter: 108)
                        .frame(width: 108, height: 108).clipShape(Circle())
                }
                VStack(spacing: 12) {
                    sourcePreview(source, crop: crop, edge: editorSize)
                        .gesture(DragGesture().onChanged { value in
                            let start = dragOrigin ?? crop
                            dragOrigin = start
                            let factor = max(size.width, size.height) / (editorSize * start.zoom)
                            draftCrop = AvatarCrop(x: start.x - value.translation.width * factor / size.width,
                                                   y: start.y - value.translation.height * factor / size.height,
                                                   zoom: start.zoom).clamped(to: size)
                        }.onEnded { _ in dragOrigin = nil })
                        .gesture(MagnifyGesture().onChanged { value in
                            let start = pinchOrigin ?? crop.zoom
                            pinchOrigin = start
                            setZoom(start * value.magnification, for: source)
                        }.onEnded { _ in pinchOrigin = nil })
                    cropControls(source)
                }
                .frame(width: editorSize)
            }
            HStack {
                Spacer()
                Button("キャンセル") { editingAvatar = false }.keyboardShortcut(.cancelAction)
                Button("完了") {
                    let selection = avatarSelection
                    editingAvatar = false
                    Task { await model.setActiveProfileAvatarCrop(crop, sourceID: source.id, selection: selection) }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
    }

    private func setZoom(_ value: Double, for source: BrowserAppModel.AvatarEditorImage) {
        var crop = draftCrop ?? source.crop
        crop.zoom = min(4, max(1, (value * 100).rounded() / 100))
        draftCrop = crop.clamped(to: source.size)
    }

    private func cropControls(_ source: BrowserAppModel.AvatarEditorImage) -> some View {
        let crop = draftCrop ?? source.crop
        return HStack {
            Slider(value: Binding(get: { crop.zoom }, set: { setZoom($0, for: source) }),
                   in: 1...4, step: 0.01)
            .accessibilityLabel("アバターの拡大率")
            Text(crop.zoom.formatted(.percent)).monospacedDigit()
            Button {
                draftCrop = AvatarCrop()
            } label: { Image(systemName: "arrow.counterclockwise") }
            .help("位置と倍率をリセット")
            .disabled(crop == AvatarCrop())
        }
    }

    private func resetEditor() {
        avatarSelection = nil
        draftCrop = nil
        dragOrigin = nil
        pinchOrigin = nil
    }

    private func chooseAvatarImage() {
        let panel = NSOpenPanel()
        panel.title = "アバター画像を選択"
        panel.prompt = "選択"
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url,
              let selection = model.prepareAvatarImage(from: url) else { return }
        pendingColorSave?.cancel()
        draftCrop = nil
        avatarSelection = selection
        editingAvatar = true
    }

    private func synchronizeFields() {
        profileName = model.activeProfile?.name ?? ""
        editingAvatar = false
        resetEditor()
        synchronizeAvatarColor()
    }

    private func synchronizeAvatarColor() {
        showImage = model.activeProfile?.appearance.avatar.kind == .image
        avatarColor = Color(profileHex: model.activeProfile?.appearance.avatar.colorHex ?? "#3D8B63")
    }
}

private struct ProfileDesignSettingsView: View {
    @EnvironmentObject private var model: BrowserAppModel
    @State private var customPrimary = Color(profileHex: "#3D68A3")
    @State private var customSecondary = Color(profileHex: "#B5CCF2")
    @State private var customTertiary = Color(profileHex: "#7D8798")

    private let columns = [GridItem(.adaptive(minimum: 126, maximum: 150), spacing: 16)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                settingsTitle(
                    "デザイン",
                    description: "ブラウザの配色を選択します。"
                )

                if model.activeProfile != nil {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                        ForEach(BrowserThemePalette.presets) { palette in
                            ThemeChoiceCard(
                                palette: palette,
                                isSelected: selectedThemeIdentifier == palette.id,
                                isCustom: false
                            ) {
                                Task {
                                    await model.setActiveProfileTheme(
                                        identifier: palette.id,
                                        colors: palette.colors
                                    )
                                }
                            }
                        }

                        ThemeChoiceCard(
                            palette: BrowserThemePalette(
                                id: "custom",
                                name: "カスタム",
                                colors: customColorHexes
                            ),
                            isSelected: selectedThemeIdentifier == "custom",
                            isCustom: true
                        ) {
                            Task {
                                await model.setActiveProfileTheme(
                                    identifier: "custom",
                                    colors: customColorHexes
                                )
                            }
                        }
                    }

                    if selectedThemeIdentifier == "custom" {
                        GroupBox {
                            VStack(alignment: .leading, spacing: 14) {
                                Text("カスタムカラー")
                                    .font(.headline)
                                Text("ブラウザ上部、操作部、アクセントに使う3色を選択します。")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                HStack(spacing: 12) {
                                    AnchoredColorPicker("メイン", selection: $customPrimary)
                                    AnchoredColorPicker("サブ", selection: $customSecondary)
                                    AnchoredColorPicker("アクセント", selection: $customTertiary)
                                }
                                Button("3色を適用") {
                                    Task {
                                        await model.setActiveProfileTheme(
                                            identifier: "custom",
                                            colors: customColorHexes
                                        )
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                            }
                            .padding(8)
                        }
                    }
                } else {
                    ContentUnavailableView(
                        "プロフィールが選択されていません",
                        systemImage: "paintpalette"
                    )
                    .frame(maxWidth: .infinity, minHeight: 360)
                }
            }
            .padding(30)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(settingsBackground)
        .onAppear(perform: synchronizeCustomColors)
        .onChange(of: model.activeProfileID) { _, _ in synchronizeCustomColors() }
        .onChange(of: model.activeProfile?.appearance.theme) { _, theme in
            guard theme?.identifier == "custom" else { return }
            synchronizeCustomColors()
        }
    }

    private var selectedThemeIdentifier: String {
        BrowserThemePalette.theme(for: model.activeProfile).identifier
    }

    private var customColorHexes: [String] {
        [customPrimary, customSecondary, customTertiary].map { NSColor($0).profileHexString }
    }

    private func synchronizeCustomColors() {
        let colors = BrowserThemeColors(profile: model.activeProfile).hexColors
        customPrimary = Color(profileHex: colors[0])
        customSecondary = Color(profileHex: colors[1])
        customTertiary = Color(profileHex: colors[2])
    }
}

private struct ThemeChoiceCard: View {
    let palette: BrowserThemePalette
    let isSelected: Bool
    let isCustom: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 9) {
                ZStack(alignment: .topTrailing) {
                    ThemePaletteSwatch(colors: palette.colors)
                        .frame(width: 82, height: 82)

                    if isCustom {
                        Image(systemName: "eyedropper")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(.white)
                            .frame(width: 82, height: 82)
                    }

                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(Color(profileHex: "#17385F"))
                            .frame(width: 27, height: 27)
                            .background(Color(profileHex: "#A9CCFF"), in: Circle())
                            .offset(x: 8, y: -8)
                    }
                }
                Text(palette.name)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity)
            .background(
                Color.primary.opacity(isSelected ? 0.105 : 0.055),
                in: RoundedRectangle(cornerRadius: 14)
            )
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(Color(profileHex: palette.colors[0]).opacity(0.65), lineWidth: 1.5)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("テーマ: \(palette.name)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct ThemePaletteSwatch: View {
    let colors: [String]

    var body: some View {
        let safeColors = BrowserThemePalette.safeColors(colors)
        VStack(spacing: 0) {
            Color(profileHex: safeColors[0])
            HStack(spacing: 0) {
                Color(profileHex: safeColors[1])
                Color(profileHex: safeColors[2])
            }
        }
        .clipShape(Circle())
        .overlay { Circle().strokeBorder(.white.opacity(0.08), lineWidth: 1) }
    }
}

private struct AnchoredColorPicker: View {
    let title: String
    @Binding var selection: Color
    @State private var isPresented = false

    init(_ title: String, selection: Binding<Color>) {
        self.title = title
        _selection = selection
    }

    var body: some View {
        Button {
            isPresented = true
        } label: {
            HStack(spacing: 7) {
                Text(title)
                RoundedRectangle(cornerRadius: 5)
                    .fill(selection)
                    .frame(width: 34, height: 18)
                    .overlay {
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(.white.opacity(0.28), lineWidth: 1)
                    }
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.bordered)
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            SpectrumColorPopover(title: title, selection: $selection)
        }
        .accessibilityLabel("\(title)の色を選択")
    }
}

private struct SpectrumColorPopover: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    @Binding var selection: Color
    @State private var hue = 0.0
    @State private var saturation = 0.0
    @State private var brightness = 1.0
    @State private var hexValue = "#000000"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 8)
                    .fill(selection)
                    .frame(width: 42, height: 42)
                    .overlay {
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(.white.opacity(0.24), lineWidth: 1)
                    }
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.headline)
                    Text("カラーコード")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("#RRGGBB", text: hexInputBinding)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                        .onSubmit { applyHexValue(hexValue) }
                        .accessibilityLabel("\(title)のカラーコード")
                }
            }

            HueSaturationSpectrum(
                hue: $hue,
                saturation: $saturation,
                brightness: brightness,
                colorDescription: hexValue
            )
            .frame(height: 178)

            HStack(spacing: 8) {
                Image(systemName: "sun.min")
                    .foregroundStyle(.secondary)
                Slider(value: $brightness, in: 0...1)
                    .tint(Color(hue: hue, saturation: saturation, brightness: 1))
                    .accessibilityLabel("明度")
                    .accessibilityValue("\(Int((brightness * 100).rounded()))パーセント")
                Image(systemName: "sun.max.fill")
                    .foregroundStyle(.secondary)
                Text("\(Int((brightness * 100).rounded()))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 34, alignment: .trailing)
            }

            HStack {
                Spacer()
                Button("完了") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 330)
        .onAppear(perform: loadSelection)
        .onChange(of: hue) { _, _ in updateSelectionFromSpectrum() }
        .onChange(of: saturation) { _, _ in updateSelectionFromSpectrum() }
        .onChange(of: brightness) { _, _ in updateSelectionFromSpectrum() }
    }

    private var hexInputBinding: Binding<String> {
        Binding(
            get: { hexValue },
            set: { newValue in
                hexValue = newValue
                if normalizedHexValue(newValue) != nil {
                    applyHexValue(newValue)
                }
            }
        )
    }

    private func loadSelection() {
        let color = NSColor(selection).usingColorSpace(.sRGB) ?? NSColor(profileHex: "#505154")
        var loadedHue: CGFloat = 0
        var loadedSaturation: CGFloat = 0
        var loadedBrightness: CGFloat = 0
        var alpha: CGFloat = 0
        color.getHue(
            &loadedHue,
            saturation: &loadedSaturation,
            brightness: &loadedBrightness,
            alpha: &alpha
        )
        hue = Double(loadedHue)
        saturation = Double(loadedSaturation)
        brightness = Double(loadedBrightness)
        hexValue = color.profileHexString
    }

    private func updateSelectionFromSpectrum() {
        let color = NSColor(
            calibratedHue: CGFloat(hue),
            saturation: CGFloat(saturation),
            brightness: CGFloat(brightness),
            alpha: 1
        )
        selection = Color(nsColor: color)
        hexValue = color.profileHexString
    }

    private func applyHexValue(_ rawValue: String) {
        guard let normalizedValue = normalizedHexValue(rawValue) else { return }
        let color = NSColor(profileHex: normalizedValue)
        var loadedHue: CGFloat = 0
        var loadedSaturation: CGFloat = 0
        var loadedBrightness: CGFloat = 0
        var alpha: CGFloat = 0
        color.getHue(
            &loadedHue,
            saturation: &loadedSaturation,
            brightness: &loadedBrightness,
            alpha: &alpha
        )
        hue = Double(loadedHue)
        saturation = Double(loadedSaturation)
        brightness = Double(loadedBrightness)
        selection = Color(nsColor: color)
        hexValue = color.profileHexString
    }

    private func normalizedHexValue(_ rawValue: String) -> String? {
        let digits = rawValue.hasPrefix("#") ? String(rawValue.dropFirst()) : rawValue
        guard digits.count == 6, digits.allSatisfy(\.isHexDigit) else { return nil }
        return "#" + digits.uppercased()
    }
}

private struct HueSaturationSpectrum: View {
    @Binding var hue: Double
    @Binding var saturation: Double
    let brightness: Double
    let colorDescription: String

    private let hueStops = stride(from: 0.0, through: 1.0, by: 1.0 / 12.0).map {
        Color(hue: $0, saturation: 1, brightness: 1)
    }

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let height = max(proxy.size.height, 1)

            ZStack {
                LinearGradient(colors: hueStops, startPoint: .leading, endPoint: .trailing)
                LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .bottom)
                Color.black.opacity(1 - brightness)

                Circle()
                    .stroke(.black.opacity(0.75), lineWidth: 4)
                    .overlay { Circle().stroke(.white, lineWidth: 2) }
                    .frame(width: 15, height: 15)
                    .position(
                        x: min(max(hue * width, 7.5), width - 7.5),
                        y: min(max(saturation * height, 7.5), height - 7.5)
                    )
                    .allowsHitTesting(false)
            }
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(.white.opacity(0.18), lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 9))
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        hue = min(max(value.location.x / width, 0), 1)
                        saturation = min(max(value.location.y / height, 0), 1)
                    }
            )
        }
        .accessibilityElement()
        .accessibilityLabel("色相と彩度のスペクトラム")
        .accessibilityValue(colorDescription)
        .accessibilityHint("ポインタで色相と彩度を選択します。カラーコード欄からも入力できます。")
    }
}

struct ProfileAvatarBadge: View {
    let profile: BrowserProfile?
    let size: CGFloat

    var body: some View {
        ZStack {
            Circle()
                .fill(Color(profileHex: profile?.appearance.avatar.colorHex ?? "#3D8B63"))

            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
            } else {
                Text(initial)
                    .font(.system(size: size * 0.38, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .overlay { Circle().strokeBorder(.white.opacity(0.25), lineWidth: 1) }
        .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
        .accessibilityLabel("\(profile?.name ?? "未選択")のアバター")
    }

    private var image: NSImage? {
        guard profile?.appearance.avatar.kind == .image,
              let data = profile?.appearance.avatar.imageData else { return nil }
        return NSImage(data: data)
    }

    private var initial: String {
        guard let first = profile?.name.first else { return "?" }
        return String(first).uppercased()
    }
}

struct BrowserThemeColors {
    let hexColors: [String]

    init(profile: BrowserProfile?) {
        hexColors = BrowserThemePalette.safeColors(BrowserThemePalette.theme(for: profile).colors)
    }

    var primary: Color { Color(profileHex: hexColors[0]) }
    var secondary: Color { Color(profileHex: hexColors[1]) }
    var tertiary: Color { Color(profileHex: hexColors[2]) }
}

struct BrowserThemePalette: Identifiable {
    let id: String
    let name: String
    let colors: [String]

    static let presets: [BrowserThemePalette] = [
        .init(id: ProfileThemeAppearance().identifier, name: "ガルガンチュア", colors: ProfileThemeAppearance().colors),
        .init(id: "graphite", name: "グラファイト", colors: ["#505154", "#A8C5F4", "#85868A"]),
        .init(id: "blue", name: "ブルー", colors: ["#2D568E", "#AFCBFA", "#7D899E"]),
        .init(id: "slate", name: "スレート", colors: ["#465570", "#B7C6E3", "#858995"]),
        .init(id: "steel", name: "スチール", colors: ["#435759", "#C0D3D5", "#7E8B8C"]),
        .init(id: "teal", name: "ティール", colors: ["#00665C", "#78D5CE", "#76908D"]),
        .init(id: "forest", name: "フォレスト", colors: ["#225A1C", "#A7DA96", "#7E9079"]),
        .init(id: "sage", name: "セージ", colors: ["#475643", "#C4D0BB", "#838B7E"]),
        .init(id: "gold", name: "ゴールド", colors: ["#655600", "#E8D36B", "#958D6B"]),
        .init(id: "orange", name: "オレンジ", colors: ["#894300", "#FFB482", "#9A877C"]),
        .init(id: "sand", name: "サンド", colors: ["#684B3D", "#DFC0AF", "#95877F"]),
        .init(id: "berry", name: "ベリー", colors: ["#87344C", "#F5A9BC", "#9A7A83"]),
        .init(id: "rose", name: "ローズ", colors: ["#684F53", "#DDBFC5", "#938589"]),
        .init(id: "plum", name: "プラム", colors: ["#713873", "#EAA6E8", "#9A8199"]),
        .init(id: "violet", name: "バイオレット", colors: ["#584188", "#C8AEFA", "#877F96"]),
    ]

    // The native fallback still reads the three-color profile format.
    static func theme(for profile: BrowserProfile?) -> ProfileThemeAppearance {
        guard let theme = profile?.appearance.theme, theme.identifier != "black-hole" else {
            return ProfileThemeAppearance()
        }
        return theme
    }

    static func safeColors(_ colors: [String]) -> [String] {
        guard colors.count == 3 else { return ProfileThemeAppearance().colors }
        return colors
    }
}

extension Color {
    init(profileHex: String) {
        self.init(nsColor: NSColor(profileHex: profileHex))
    }
}

private extension NSColor {
    convenience init(profileHex: String) {
        let digits = profileHex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        var value: UInt64 = 0
        guard digits.count == 6, Scanner(string: digits).scanHexInt64(&value) else {
            self.init(srgbRed: 0.31, green: 0.32, blue: 0.33, alpha: 1)
            return
        }
        self.init(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }

    var profileHexString: String {
        guard let color = usingColorSpace(.sRGB) else { return "#505154" }
        return String(
            format: "#%02X%02X%02X",
            Int((color.redComponent * 255).rounded()),
            Int((color.greenComponent * 255).rounded()),
            Int((color.blueComponent * 255).rounded())
        )
    }
}

@ViewBuilder
private func settingsTitle(_ title: String, description: String) -> some View {
    VStack(alignment: .leading, spacing: 6) {
        Text(title)
            .font(.system(size: 28, weight: .semibold))
        Text(description)
            .font(.callout)
            .foregroundStyle(.secondary)
    }
}

private var settingsBackground: some View {
    Color(nsColor: .windowBackgroundColor)
}

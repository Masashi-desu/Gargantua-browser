import SwiftUI
#if os(macOS)
import AppKit
#endif

/// The agent surface never hosts web content. A narrow window uses the same
/// project list as a first screen, with a back button above the transcript.
public struct AgentTabView: View {
    @ObservedObject private var workspace: AgentWorkspace
    @ObservedObject private var sync: CloudSyncController
    private let settings: () -> Void
    @Environment(\.scenePhase) private var scenePhase

    public init(workspace: AgentWorkspace, sync: CloudSyncController, settings: @escaping () -> Void) {
        self.workspace = workspace
        self.sync = sync
        self.settings = settings
    }

    private var computers: [DeviceFiles.Peer] {
        guard sync.enabled, sync.devices.enabled else { return [] }
        return sync.devices.peers.filter(\.desktop)
    }

    public var body: some View {
        Group {
            #if os(iOS)
            if computers.isEmpty {
                ContentUnavailableView {
                    Label("PC に接続", systemImage: "desktopcomputer")
                } description: {
                    Text("クラウド同期でこの端末を登録し、両端末で「外部操作」をオンにします。PC で「自分の端末として登録」を選び、同じ LAN または VPN に接続してください。")
                } actions: {
                    Button("クラウド同期を開く", action: settings).buttonStyle(.borderedProminent)
                    Button("接続先を更新") { Task { await sync.refreshDevices() } }
                }
                .task { workspace.selectPeer(nil) }
            } else {
                split.task(id: computers.map(\.id)) {
                    if !computers.contains(where: { $0.id == workspace.peer }) {
                        workspace.selectPeer(computers.first?.id)
                    }
                }
            }
            #else
            split
            #endif
        }
        .accessibilityIdentifier("agents.tab")
        #if os(iOS)
        .task { await sync.refreshDevices() }
        #endif
    }

    private var split: some View {
        GeometryReader { proxy in
            let compact = proxy.size.width < 700
            HStack(spacing: 0) {
                if !compact || !workspace.showingDetail {
                    AgentSidebar(workspace: workspace, computers: computers, settings: settings)
                        .frame(width: compact ? nil : min(320, max(245, proxy.size.width * 0.27)))
                        .frame(maxWidth: compact ? .infinity : nil, maxHeight: .infinity)
                        .background(Color.primary.opacity(0.035))
                }
                if !compact { Divider() }
                if !compact || workspace.showingDetail {
                    AgentConversation(workspace: workspace, compact: compact)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .task(id: workspace.scope) {
            #if os(iOS)
            guard workspace.peer != nil else { return }
            #endif
            await workspace.load()
        }
        .task(id: scenePhase == .background || workspace.issue != nil ? nil : workspace.current.turn) {
            if scenePhase != .background, workspace.issue == nil { await workspace.follow() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, workspace.peer != nil, workspace.current.turn == nil || workspace.issue != nil {
                Task { await workspace.load() }
            }
        }
    }
}

private struct AgentSidebar: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var workspace: AgentWorkspace
    let computers: [DeviceFiles.Peer]
    let settings: () -> Void
    @FocusState private var searching: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("プロジェクト").font(.headline)
                Spacer(minLength: 0)
                if workspace.busy { ProgressView().controlSize(.small) }
                Button { Task { await workspace.load() } } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 26, height: 30)
                }
                .accessibilityLabel("一覧を更新").help("一覧を更新")
                #if os(macOS)
                Button(action: chooseFolder) {
                    Image(systemName: "folder.badge.plus").frame(width: 26, height: 30)
                }
                .help("プロジェクトフォルダを追加")
                .accessibilityLabel("プロジェクトフォルダを追加")
                .accessibilityIdentifier("agents.addProject")
                #endif
            }
            .buttonStyle(.plain)
            .disabled(workspace.busy)
            .padding(.horizontal, 16).padding(.top, 10)
            #if os(iOS)
            Menu {
                ForEach(computers) { pc in
                    Button { workspace.selectPeer(pc.id) } label: {
                        Label(pc.name, systemImage: workspace.peer == pc.id ? "checkmark" : "desktopcomputer")
                    }
                }
                Divider()
                Button("接続設定", systemImage: "gearshape", action: settings)
            } label: {
                HStack {
                    Image(systemName: "desktopcomputer")
                    Text(computers.first { $0.id == workspace.peer }?.name ?? "接続する PC").lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            #endif
            HStack(spacing: 8) {
                Menu {
                    Picker("エージェントハーネス", selection: Binding(get: { workspace.provider }, set: workspace.selectProvider)) {
                        ForEach(AgentProvider.allCases, id: \.self) { provider in
                            Label {
                                Text(provider.title)
                            } icon: {
                                ProviderArtwork.image(provider, scheme: scheme)?.renderingMode(.original)
                            }.tag(provider)
                        }
                    }
                } label: {
                    ProviderName(provider: workspace.provider)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    #if os(iOS)
                    Image(systemName: "chevron.down").font(.caption2)
                    #endif
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("agents.provider")
                .disabled(workspace.busy)
                #if os(macOS)
                Button(action: settings) {
                    Image(systemName: "gearshape").frame(width: 26, height: 28)
                }
                .buttonStyle(.plain)
                .help("ハーネス設定")
                .accessibilityLabel("ハーネス設定")
                .accessibilityIdentifier("agents.providerSettings")
                #endif
            }
            .padding(.horizontal, 12).padding(.top, 8)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("プロジェクト・セッション", text: $workspace.filter)
                    .textFieldStyle(.plain).focused($searching)
                if !workspace.filter.isEmpty {
                    Button { workspace.filter = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("検索をクリア")
                }
            }
            .padding(.horizontal, 9).padding(.vertical, 7)
            .background(Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 8))
            .padding(12)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if let issue = workspace.issue, !workspace.showingDetail {
                        AgentFailure(text: issue) { Task { await workspace.load() } }
                        #if os(iOS)
                        Button("接続設定を開く", action: settings).padding(.horizontal, 8)
                        #else
                        Button("ハーネス設定を開く", action: settings).padding(.horizontal, 8)
                        #endif
                    }
                    ForEach(workspace.catalog) { project in
                        projectRow(project)
                        if !workspace.collapsed.contains(project.id) || !workspace.filter.isEmpty {
                            ForEach(project.sessions) { session in
                                sessionRow(project, session)
                            }
                        }
                    }
                    if workspace.catalog.isEmpty && !workspace.busy && workspace.issue == nil {
                        Text(emptyLabel).foregroundStyle(.secondary).font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.vertical, 12).padding(.horizontal, 8)
                        #if os(macOS)
                        if workspace.projects.isEmpty {
                            Button("フォルダを選択…", systemImage: "folder.badge.plus", action: chooseFolder)
                                .padding(.horizontal, 8)
                        }
                        #endif
                    }
                    if workspace.cursor != nil {
                        Button("さらに読み込む") { Task { await workspace.load(more: true) } }
                            .buttonStyle(.plain).foregroundStyle(Color.accentColor)
                            .padding(12)
                    }
                }
                .disabled(workspace.busy)
                .padding(8)
            }
            .scrollDismissesKeyboard(.interactively)
            Divider()
            controls
        }
    }

    private var emptyLabel: String {
        if !workspace.filter.isEmpty { return "一致する項目がありません。" }
        if !workspace.projects.isEmpty { return "表示する項目がありません。「表示設定」で再表示できます。" }
        #if os(macOS)
        return "フォルダを追加するか、\(workspace.provider.title) でプロジェクトを開いてください。"
        #else
        return "PC でプロジェクトを追加してから、一覧を更新してください。"
        #endif
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            if workspace.managing {
                Toggle("全プロフィールで共通", isOn: Binding(get: { workspace.visibility.shared }, set: { value in
                    Task { await workspace.display(shared: value) }
                }))
                .toggleStyle(.switch).controlSize(.small)
                .accessibilityIdentifier("agents.visibility.shared")
                Text(workspace.visibility.shared ? "すべてのプロフィールの表示を変更します。非表示にしても権限は変わりません。" :
                     "このプロフィールの表示だけを変更します。非表示にしても権限は変わりません。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                workspace.managing.toggle()
                if workspace.managing {
                    workspace.filter = ""
                    workspace.collapsed.removeAll()
                    searching = false
                }
            } label: {
                HStack {
                    Label(workspace.managing ? "完了" : "表示設定", systemImage: workspace.managing ? "checkmark" : "eye")
                    Spacer()
                    Text(workspace.visibility.shared ? "全プロフィール" : "このプロフィール")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("agents.visibility")
        }
        .padding(14)
        .disabled(workspace.busy)
    }

    private func projectRow(_ project: AgentProject) -> some View {
        let closed = workspace.collapsed.contains(project.id) && workspace.filter.isEmpty
        return HStack(spacing: 6) {
            Button {
                if closed { workspace.collapsed.remove(project.id) }
                else { workspace.collapsed.insert(project.id) }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: closed ? "chevron.right" : "chevron.down")
                        .font(.caption2.weight(.semibold)).foregroundStyle(.secondary).frame(width: 10)
                    Image(systemName: closed ? "folder" : "folder.fill").foregroundStyle(Color.accentColor)
                    Text(verbatim: project.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 2)
                }
                .contentShape(Rectangle())
            }
            .help(project.location)
            if workspace.managing {
                eye(project.id, name: project.name)
            } else {
                Button {
                    searching = false
                    workspace.newSession(project.id)
                } label: {
                    Image(systemName: "square.and.pencil").frame(width: 30, height: 30)
                }
                .accessibilityLabel("\(project.name) で新しいセッション")
                .accessibilityIdentifier("agents.newSession")
                .help("新しいセッション")
            }
        }
        .buttonStyle(.plain)
        .padding(.leading, 6).padding(.trailing, 3)
        .frame(minHeight: rowHeight)
        .background(workspace.projectID == project.id && workspace.sessionID == nil ? Color.accentColor.opacity(0.15) : .clear,
                    in: RoundedRectangle(cornerRadius: 8))
    }

    private func sessionRow(_ project: AgentProject, _ session: AgentSession) -> some View {
        let active = workspace.sessionID == session.id
        return HStack(spacing: 4) {
            Button {
                searching = false
                Task { await workspace.open(project.id, session: session.id) }
            } label: {
                HStack(spacing: 6) {
                    if session.running {
                        Circle().fill(Color.accentColor).frame(width: 6, height: 6).accessibilityLabel("実行中")
                    }
                    Text(verbatim: session.title).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                    if !workspace.managing, session.updatedAt > 0 {
                        Text(Date(timeIntervalSince1970: TimeInterval(session.updatedAt)), format: .relative(presentation: .numeric, unitsStyle: .narrow))
                            .foregroundStyle(.secondary).font(.caption2)
                    }
                }
                .contentShape(Rectangle())
            }
            .disabled(workspace.managing)
            .help(session.title)
            if workspace.managing { eye(session.visibilityKey, name: session.title) }
        }
        .buttonStyle(.plain)
        .font(.callout)
        .padding(.leading, 30).padding(.trailing, 7)
        .frame(minHeight: rowHeight)
        .background(active ? Color.accentColor.opacity(0.17) : .clear, in: RoundedRectangle(cornerRadius: 8))
    }

    private var rowHeight: CGFloat {
        #if os(iOS)
        44
        #else
        31
        #endif
    }

    private func eye(_ key: String, name: String) -> some View {
        let hidden = workspace.visibility.hidden.contains(key)
        return Button {
            Task { await workspace.display(item: key, hidden: !hidden) }
        } label: {
            Image(systemName: hidden ? "eye.slash" : "eye")
                .foregroundStyle(hidden ? Color.secondary : Color.accentColor)
                .frame(width: 30, height: 30)
        }
        .accessibilityLabel("\(name) を\(hidden ? "表示" : "非表示")")
        .help(hidden ? "表示する" : "非表示にする")
    }

    #if os(macOS)
    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "追加"
        panel.message = "追加したフォルダはすべてのハーネスと「自分の端末」にも表示されます。"
        guard panel.runModal() == .OK, let path = panel.url?.path else { return }
        Task { await workspace.add(path) }
    }
    #endif
}

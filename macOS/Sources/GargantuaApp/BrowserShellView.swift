import GargantuaCore
import GargantuaEngine
import SwiftUI

struct BrowserShellView: View {
    @EnvironmentObject private var model: BrowserAppModel
    @FocusState private var addressFocused: Bool

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                profileAndTabBar
                navigationBar
                Divider().opacity(0.55)
                content
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            if model.isBootstrapping {
                ZStack {
                    Color(nsColor: .windowBackgroundColor)
                    ProgressView("Gargantuaを準備中…")
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(isPresented: $model.showProfileChooser) {
            ProfileChooserView()
                .environmentObject(model)
                .interactiveDismissDisabled(model.activeProfileID == nil)
        }
        .sheet(item: $model.pendingExternalOpen) { pending in
            ExternalOpenChooserView(pending: pending)
                .environmentObject(model)
                .interactiveDismissDisabled()
        }
        .sheet(item: $model.pendingMediaPermission) { request in
            MediaPermissionView(request: request)
                .environmentObject(model)
                .interactiveDismissDisabled()
        }
        .sheet(item: $model.activeWorkspaceEditor) { presentation in
            WorkspaceEditorView(presentation: presentation)
                .environmentObject(model)
        }
        .alert(
            "Gargantua",
            isPresented: Binding(
                get: { model.alertMessage != nil },
                set: { if !$0 { model.alertMessage = nil } }
            )
        ) {
            Button("OK") { model.alertMessage = nil }
        } message: {
            Text(model.alertMessage ?? "")
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusGargantuaAddress)) { _ in
            addressFocused = true
        }
    }

    private var profileAndTabBar: some View {
        HStack(spacing: 8) {
            Button {
                model.showProfileChooser = true
            } label: {
                HStack(spacing: 7) {
                    Circle()
                        .fill(Color.green.opacity(0.72))
                        .frame(width: 9, height: 9)
                    Text(model.activeProfile?.name ?? "プロフィール")
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 10)
            .frame(maxWidth: 170, alignment: .leading)

            Divider().frame(height: 20)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(model.activeTabs) { tab in
                        TabChip(
                            tab: tab,
                            isSelected: model.selectedTabID == tab.id,
                            select: { Task { await model.selectTab(tab.id) } },
                            close: { Task { await model.closeTab(tab.id) } }
                        )
                    }
                }
                .padding(.vertical, 7)
            }

            Button { Task { await model.newTab() } } label: {
                Image(systemName: "plus").frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help("新しいタブ")
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .background(.ultraThinMaterial)
    }

    private var navigationBar: some View {
        HStack(spacing: 10) {
            Group {
                Button { Task { await model.goBack() } } label: { Image(systemName: "chevron.left") }
                Button { Task { await model.goForward() } } label: { Image(systemName: "chevron.right") }
                Button { Task { await model.reload() } } label: { Image(systemName: "arrow.clockwise") }
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .frame(width: 24, height: 24)

            HStack(spacing: 8) {
                Image(systemName: secureIcon)
                    .foregroundStyle(.secondary)
                    .font(.caption)
                TextField("検索またはURLを入力", text: $model.addressText)
                    .textFieldStyle(.plain)
                    .focused($addressFocused)
                    .onSubmit { Task { await model.navigateAddress() } }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 9))

            Button { Task { await model.toggleBookmark() } } label: {
                Image(systemName: model.selectedBookmark == nil ? "star" : "star.fill")
                    .foregroundStyle(model.selectedBookmark == nil ? Color.secondary : Color.yellow)
            }
            .buttonStyle(.plain)
            .frame(width: 24, height: 24)
            .disabled(!isBookmarkable)
            .help(model.selectedBookmark == nil ? "ブックマークに追加" : "ブックマークを削除")

            Menu {
                ForEach(model.availableEngines, id: \.id) { engine in
                    Button {
                        Task { await model.switchEngine(to: engine.id) }
                    } label: {
                        if engine.id == model.selectedTab?.engineID {
                            Label(engine.displayName, systemImage: "checkmark")
                        } else {
                            Text(engine.displayName)
                        }
                    }
                }
                Divider()
                Text("このタブを選択したブラウザで開き直します")
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: model.selectedTab?.engineID == .chromium ? "circle.hexagongrid" : "safari")
                    Text(engineShortName)
                }
                .font(.caption)
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.ultraThinMaterial)
    }

    @ViewBuilder
    private var content: some View {
        if let session = model.selectedSession {
            EngineContentView(session: session)
                .id(session.sessionID)
        } else if model.activeProfileID == nil {
            ContentUnavailableView(
                "プロフィールを選択",
                systemImage: "person.crop.circle.badge.questionmark",
                description: Text("外部URLも明示的なプロフィール選択後に開きます。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var secureIcon: String {
        switch model.selectedTab?.url?.scheme {
        case "https": "lock.fill"
        case "gargantua-dashboard": "house.fill"
        default: "info.circle"
        }
    }

    private var engineShortName: String {
        model.selectedTab?.engineID == .chromium ? "Chrome" : "WebKit"
    }

    private var isBookmarkable: Bool {
        guard let scheme = model.selectedTab?.url?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }
}

private struct MediaPermissionView: View {
    @EnvironmentObject private var model: BrowserAppModel
    let request: EngineMediaPermissionRequest

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Image(systemName: "video.badge.ellipsis")
                .font(.system(size: 34))
                .foregroundStyle(.orange)
            Text("サイトのメディア権限")
                .font(.title2.bold())
            Text(request.requestingOrigin.serialized)
                .font(.headline)
            Text("このサイトが\(kindLabel)を使用しようとしています。「今回のみ許可」は保存されず、常時設定はこのプロフィールとoriginにだけ保存されます。")
                .foregroundStyle(.secondary)
            HStack {
                Button("常に拒否", role: .destructive) {
                    Task { await model.resolveMediaPermission(.alwaysDeny) }
                }
                Spacer()
                Button("今回のみ許可") {
                    Task { await model.resolveMediaPermission(.allowOnce) }
                }
                Button("常に許可") {
                    Task { await model.resolveMediaPermission(.alwaysAllow) }
                }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(28)
        .frame(width: 520)
    }

    private var kindLabel: String {
        let names = request.kinds.sorted { $0.rawValue < $1.rawValue }.map {
            $0 == .camera ? "カメラ" : "マイク"
        }
        return names.joined(separator: "と")
    }
}

private struct TabChip: View {
    let tab: BrowserTab
    let isSelected: Bool
    let select: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: tab.engineID == .chromium ? "circle.hexagongrid" : "safari")
                .font(.caption)
                .foregroundStyle(isSelected ? .primary : .secondary)
            Text(tab.title.isEmpty ? (tab.url?.host ?? "新しいタブ") : tab.title)
                .font(.caption)
                .lineLimit(1)
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
            }
            .buttonStyle(.plain)
            .opacity(isSelected ? 0.8 : 0.35)
        }
        .padding(.horizontal, 10)
        .frame(width: 178, height: 30)
        .background(isSelected ? Color.primary.opacity(0.11) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
    }
}

import GargantuaCore
import GargantuaEngine
import SwiftUI

struct BrowserShellView: View {
    @EnvironmentObject private var model: BrowserAppModel
    @FocusState private var addressFocused: Bool

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                VStack(spacing: 0) {
                    titleBar(width: geometry.size.width)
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
        .ignoresSafeArea(.container, edges: .top)
    }

    private func titleBar(width: CGFloat) -> some View {
        HStack(alignment: .bottom, spacing: 12) {
            titleBarTabs
            Spacer(minLength: 12)
            profileButton
                .padding(.bottom, 5)
        }
        .padding(.leading, 84)
        .padding(.trailing, 12)
        .frame(width: width, height: 40, alignment: .bottom)
        .background(.ultraThinMaterial)
    }

    private var titleBarTabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .bottom, spacing: 0) {
                ForEach(model.activeTabs) { tab in
                    TabChip(
                        tab: tab,
                        isSelected: model.selectedTabID == tab.id,
                        select: { Task { await model.selectTab(tab.id) } },
                        close: { Task { await model.closeTab(tab.id) } }
                    )
                    .padding(.top, 4)
                }

                Button { Task { await model.newTab() } } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.leading, 2)
                .padding(.trailing, 8)
                .padding(.top, 4)
                .padding(.bottom, 4)
                .help("新しいタブ")
            }
        }
        .frame(minWidth: 260, idealWidth: 560, maxWidth: 720, minHeight: 38, maxHeight: 38)
    }

    private var profileButton: some View {
        Button {
            model.showProfileChooser = true
        } label: {
            Text(profileInitial)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(Color.green)
                .frame(width: 28, height: 28)
                .background(Color.green.opacity(0.16), in: Circle())
                .overlay {
                    Circle().strokeBorder(Color.green.opacity(0.38), lineWidth: 1)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("プロフィールを選択")
        .help("プロフィールを選択")
    }

    private var profileInitial: String {
        guard let first = model.activeProfile?.name.first else { return "?" }
        return String(first).uppercased()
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
        .padding(.vertical, 5)
        .background(Color(nsColor: .windowBackgroundColor))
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
        .padding(.horizontal, 18)
        .frame(width: 176, height: 34)
        .background {
            if isSelected {
                ConnectedTabShape()
                    .fill(Color(nsColor: .windowBackgroundColor))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
    }
}

private struct ConnectedTabShape: Shape {
    func path(in rect: CGRect) -> Path {
        let shoulder: CGFloat = 12
        let radius: CGFloat = 9
        var path = Path()

        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addCurve(
            to: CGPoint(x: rect.minX + shoulder, y: rect.maxY - radius),
            control1: CGPoint(x: rect.minX + shoulder * 0.55, y: rect.maxY),
            control2: CGPoint(x: rect.minX + shoulder, y: rect.maxY - radius * 0.35)
        )
        path.addLine(to: CGPoint(x: rect.minX + shoulder, y: rect.minY + radius))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX + shoulder + radius, y: rect.minY),
            control: CGPoint(x: rect.minX + shoulder, y: rect.minY)
        )
        path.addLine(to: CGPoint(x: rect.maxX - shoulder - radius, y: rect.minY))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX - shoulder, y: rect.minY + radius),
            control: CGPoint(x: rect.maxX - shoulder, y: rect.minY)
        )
        path.addLine(to: CGPoint(x: rect.maxX - shoulder, y: rect.maxY - radius))
        path.addCurve(
            to: CGPoint(x: rect.maxX, y: rect.maxY),
            control1: CGPoint(x: rect.maxX - shoulder, y: rect.maxY - radius * 0.35),
            control2: CGPoint(x: rect.maxX - shoulder * 0.55, y: rect.maxY)
        )
        path.closeSubpath()
        return path
    }
}

import AppKit
import GargantuaCore
import GargantuaEngine
import GargantuaFiles
import GargantuaSync
import SwiftUI

private enum BrowserContentIdentity: Hashable {
    case settings
    case agents(ProfileID)
    case tab(TabID)
    case profileRequired
    case loading
}

struct BrowserShellView: View {
    var embedded = false
    @EnvironmentObject private var model: BrowserAppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var addressFocused: Bool
    @Namespace private var selectedTabBackgroundNamespace

    var body: some View {
        ZStack {
            if model.showProfileChooser && !model.isBootstrapping {
                ProfileChooserView()
                    .environmentObject(model)
                    .transition(.asymmetric(insertion: .opacity, removal: profileChooserRemovalTransition))
                    .zIndex(1)
            } else if embedded {
                embeddedContent
            } else {
                browserContent
                    .transition(.opacity)
                    .zIndex(0)
            }
        }
        .animation(profileTransitionAnimation, value: model.showProfileChooser)
        .sheet(isPresented: $model.showsAgentApproval) {
            if let workspace = model.agentTab {
                DesktopAgentApproval(workspace: workspace)
            }
        }
        .sheet(isPresented: $model.showsPrivateFileSettings) {
            VStack(alignment: .trailing, spacing: 16) {
                LocalFileSettings()
                Button("完了") { model.showsPrivateFileSettings = false }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(24)
            .frame(width: 420)
        }
        .sheet(item: $model.newTabEngineChoice) { choice in
            VStack(alignment: .leading, spacing: 16) {
                Text("「\(choice.profileName)」で新しいタブを開く")
                    .font(.headline)
                Text(choice.reason)
                Text("今回だけ使用するブラウザを選択してください。保存済みのタブと標準ブラウザの設定はそのまま残ります。")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("キャンセル", role: .cancel) { model.newTabEngineChoice = nil }
                        .keyboardShortcut(.cancelAction)
                    Spacer()
                    ForEach(choice.candidates, id: \.id) { engine in
                        Button("\(engine.displayName) で開く") {
                            Task { await model.chooseNewTabEngine(engine.id, for: choice) }
                        }
                    }
                }
            }
            .padding(24)
            .frame(width: 456)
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

    @ViewBuilder private var embeddedContent: some View {
        if model.isBootstrapping {
            ProgressView("Gargantuaを準備中…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
        } else if model.showingTool || model.desktopDirectory != nil {
            // The sibling WebView renders this tab. Keep the trusted sheets
            // attached to the same NSWindow throughout the transition.
            Color.clear
        } else {
            content
        }
    }

    private var profileChooserRemovalTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .opacity.combined(with: .scale(scale: 0.985))
    }

    private var profileTransitionAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.12) : .easeInOut(duration: 0.32)
    }

    private var browserContent: some View {
        GeometryReader { geometry in
            ZStack {
                VStack(spacing: 0) {
                    titleBar(width: geometry.size.width)
                    navigationBar
                    Divider().opacity(0.55)
                    animatedContent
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
            // Profile colors decorate the browser chrome. Interactive controls keep the
            // system accent so enabled and disabled states remain visually distinct.
            .tint(Color(nsColor: .controlAccentColor))
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    private func titleBar(width: CGFloat) -> some View {
        HStack(alignment: .bottom, spacing: 12) {
            titleBarTabs
                .layoutPriority(1)
            profileButton
                .padding(.bottom, 5)
        }
        .padding(.leading, 84)
        .padding(.trailing, 12)
        .frame(width: width, height: BrowserChromeStyle.titleBarHeight, alignment: .bottom)
        .background {
            ZStack {
                Rectangle().fill(.ultraThinMaterial)
                LinearGradient(
                    colors: [themeColors.primary.opacity(0.18), themeColors.secondary.opacity(0.08)],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                WindowButtonCenteringView(titleBarHeight: BrowserChromeStyle.titleBarHeight)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }
        }
    }

    private var titleBarTabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .bottom, spacing: 0) {
                HStack(alignment: .bottom, spacing: BrowserChromeStyle.tabSpacing) {
                    ForEach(model.activeTabs) { tab in
                        TabChip(
                            tab: tab,
                            localBrowser: model.localFiles[tab.id],
                            isSelected: !model.showingTool && model.selectedTabID == tab.id,
                            selectedBackgroundNamespace: selectedTabBackgroundNamespace,
                            select: { Task { await model.selectTab(tab.id) } },
                            close: { Task { await model.closeTab(tab.id) } }
                        )
                        .padding(.top, 4)
                        .transition(tabLifecycleTransition)
                        .zIndex(!model.showingTool && model.selectedTabID == tab.id ? 1 : 0)
                    }

                    if model.agentTab != nil {
                        ToolTabChip(
                            title: "エージェント", symbol: "terminal",
                            isSelected: model.isAgentTabSelected,
                            selectedBackgroundNamespace: selectedTabBackgroundNamespace,
                            select: model.openAgentTab,
                            close: model.closeAgentTab
                        )
                        .padding(.top, 4)
                        .transition(tabLifecycleTransition)
                        .zIndex(model.isAgentTabSelected ? 1 : 0)
                    }
                    if model.isSettingsTabOpen {
                        ToolTabChip(
                            title: "設定", symbol: "gearshape.fill",
                            isSelected: model.isSettingsTabSelected,
                            selectedBackgroundNamespace: selectedTabBackgroundNamespace,
                            select: model.selectSettingsTab,
                            close: model.closeSettingsTab
                        )
                        .padding(.top, 4)
                        .transition(tabLifecycleTransition)
                        .zIndex(model.isSettingsTabSelected ? 1 : 0)
                    }
                }
                .animation(tabLifecycleAnimation, value: model.activeTabs.map(\.id))
                .animation(tabLifecycleAnimation, value: model.agentTab != nil)
                .animation(tabLifecycleAnimation, value: model.isSettingsTabOpen)
                .animation(tabSelectionAnimation, value: selectedTabAnimationKey)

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
                if model.activeProfile?.isEphemeral == false && model.agentTab == nil {
                    Button(action: model.openAgentTab) {
                        Image(systemName: "terminal").font(.system(size: 13, weight: .medium))
                            .frame(width: 30, height: 30).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, 4)
                    .accessibilityLabel("エージェントタブを開く")
                    .accessibilityIdentifier("agents.open")
                    .help("エージェントタブを開く（⇧⌘J）")
                }
            }
        }
        .frame(minWidth: 260, maxWidth: .infinity, minHeight: 38, maxHeight: 38)
    }

    private var profileButton: some View {
        Button {
            model.showProfileChooser = true
        } label: {
            if model.activeProfile?.isEphemeral == true {
                Image(systemName: "lock.shield.fill")
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(Color.indigo, in: Circle())
                    .accessibilityLabel("プライベート閲覧中")
            } else {
                ProfileAvatarBadge(profile: model.activeProfile, size: 28)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("プロフィールを選択")
        .help("プロフィールを選択")
    }

    private var navigationBar: some View {
        HStack(spacing: 10) {
            if !model.showingTool {
                navigationButtons
                if model.activeProfile?.isEphemeral == true {
                    Label("プライベート", systemImage: "lock.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.indigo)
                        .fixedSize()
                }
            }
            addressField
            if model.showingTool {
                if let profile = model.activeProfile {
                    ProfileAvatarBadge(profile: profile, size: 24)
                    Text(profile.displayName(in: model.profiles))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else {
                if model.selectedLocalURL == nil {
                    if isBookmarkable && model.activeProfile?.isEphemeral != true {
                        Button { Task { await model.toggleBookmark() } } label: {
                            Image(systemName: model.selectedBookmark == nil ? "star" : "star.fill")
                                .foregroundStyle(model.selectedBookmark == nil ? Color.secondary : Color.yellow)
                        }
                        .buttonStyle(.plain)
                        .frame(width: 24, height: 24)
                        .help(model.selectedBookmark == nil ? "ブックマークに追加" : "ブックマークを削除")
                    }
                    engineControl
                }
                if model.activeProfile?.isEphemeral != true || model.selectedLocalURL != nil {
                    Button {
                        model.openSettingsTab(page: model.selectedLocalURL == nil ? nil : .files)
                    } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 14, weight: .medium))
                            .frame(width: 30, height: 30)
                            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("設定を開く")
                    .help(model.selectedLocalURL == nil ? "設定を開く" : "ローカルファイルの設定を開く")
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .background(BrowserChromeStyle.connectedBackground)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("browser.navigationBar")
    }

    private var navigationButtons: some View {
        Group {
            if model.selectedLocalURL != nil {
                Button { Task { await model.goToParentFolder() } } label: {
                    Image(systemName: "arrow.up")
                }
                .keyboardShortcut(.upArrow, modifiers: .command)
                .disabled(model.selectedLocalURL?.path == "/")
                .accessibilityLabel("上のフォルダ")
                .help("上のフォルダへ移動（⌘↑）")
            }
            Button { Task { await model.goBack() } } label: { Image(systemName: "chevron.left") }
                .accessibilityLabel("戻る")
                .help("戻る")
                .keyboardShortcut("[", modifiers: .command)
            Button { Task { await model.goForward() } } label: { Image(systemName: "chevron.right") }
                .accessibilityLabel("進む")
                .help("進む")
                .keyboardShortcut("]", modifiers: .command)
                .disabled(model.selectedLocalURL != nil && !canGoForwardLocally)
            Button { Task { await model.reload() } } label: { Image(systemName: "arrow.clockwise") }
                .accessibilityLabel("再読み込み")
                .help("再読み込み")
                .keyboardShortcut("r", modifiers: .command)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .frame(width: 24, height: 24)
    }

    @ViewBuilder
    private var engineControl: some View {
        if let plan = model.cancellableEngineSwitch {
            Button {
                Task { await model.cancelEngineSwitch(plan) }
            } label: {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("切替を中止")
                    Image(systemName: "xmark")
                }
                .font(.caption)
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
            }
            .fixedSize()
            .buttonStyle(.plain)
            .help("切り替えを中止して元のページを保持")
        } else {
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
    }

    private var addressField: some View {
        HStack(spacing: 8) {
            Image(systemName: secureIcon)
                .foregroundStyle(.secondary)
                .font(.caption)
            TextField("検索語、URL、ローカルパスを入力", text: $model.addressText)
                .textFieldStyle(.plain)
                .focused($addressFocused)
                .onChange(of: addressFocused) { _, focused in model.isEditingAddress = focused }
                .onSubmit {
                    let input = model.addressText
                    addressFocused = false
                    Task { await model.navigateAddress(input) }
                }
                .onExitCommand { addressFocused = false }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(themeColors.tertiary.opacity(0.11), in: RoundedRectangle(cornerRadius: 9))
    }

    @ViewBuilder
    private var content: some View {
        if model.isAgentTabSelected, let workspace = model.agentTab, let sync = model.cloud {
            AgentTabView(workspace: workspace, sync: sync) {
                model.providerSelection = workspace.provider
                model.openSettingsTab(page: .providers)
            }
        } else if model.isSettingsTabSelected {
            GargantuaSettingsView()
                .environmentObject(model)
        } else if let id = model.selectedTabID, let browser = model.localFiles[id], let url = browser.url {
            LocalFileBrowserView(url: url, browser: browser, addressFocused: $addressFocused) { destination in
                Task { await model.openLocalItem(destination, in: id) }
            } reload: {
                Task { await model.reload() }
            }
        } else if model.activeProfile?.isEphemeral == true, model.selectedTab?.url == nil {
            ContentUnavailableView(
                "プライベートブラウズ",
                systemImage: "lock.shield.fill",
                description: Text("上のアドレス欄から検索や移動ができます。\n最後のプライベートタブを閉じると、\n履歴とサイトデータを破棄します。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let session = model.selectedSession {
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

    private var animatedContent: some View {
        ZStack {
            content
                .id(contentIdentity)
                .transition(pageTransition)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .animation(pageTransitionAnimation, value: contentIdentity)
    }

    private var contentIdentity: BrowserContentIdentity {
        if model.isAgentTabSelected, let profileID = model.activeProfileID { return .agents(profileID) }
        if model.isSettingsTabSelected { return .settings }
        if let selectedTabID = model.selectedTabID { return .tab(selectedTabID) }
        return model.activeProfileID == nil ? .profileRequired : .loading
    }

    private var selectedTabAnimationKey: String {
        if model.isAgentTabSelected { return "agents" }
        if model.isSettingsTabSelected { return "settings" }
        return model.selectedTabID?.description ?? "none"
    }

    private var tabLifecycleTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .opacity
                .combined(with: .scale(scale: 0.82, anchor: .leading))
                .combined(with: .offset(y: 5)),
            removal: .opacity
                .combined(with: .scale(scale: 0.9, anchor: .leading))
                .combined(with: .offset(y: 3))
        )
    }

    private var tabLifecycleAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.12) : .spring(duration: 0.3, bounce: 0.16)
    }

    private var tabSelectionAnimation: Animation? {
        reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.14)
    }

    private var pageTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        let leading = AnyTransition.offset(x: -52).combined(with: .opacity)
        let trailing = AnyTransition.offset(x: 52).combined(with: .opacity)
        switch model.tabPageTransitionDirection {
        case .towardLeading:
            return .asymmetric(insertion: leading, removal: trailing)
        case .towardTrailing:
            return .asymmetric(insertion: trailing, removal: leading)
        case .none:
            return .opacity
        }
    }

    private var pageTransitionAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.12) : .easeInOut(duration: 0.24)
    }

    private var secureIcon: String {
        if model.isAgentTabSelected { return "terminal" }
        if model.isSettingsTabSelected { return "gearshape.fill" }
        if let id = model.selectedTabID, let browser = model.localFiles[id], browser.url != nil {
            return browser.symbol
        }
        return switch model.selectedTab?.url?.scheme {
        case "https": "lock.fill"
        case "gargantua-dashboard": "house.fill"
        default: "info.circle"
        }
    }

    private var engineShortName: String {
        model.selectedTab?.engineID == .chromium ? "Chromium" : "WebKit"
    }

    private var isBookmarkable: Bool {
        guard model.selectedLocalURL == nil, let scheme = model.selectedTab?.url?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    private var canGoForwardLocally: Bool {
        guard let id = model.selectedTabID else { return false }
        return model.localFiles[id]?.canGoForward == true
    }

    private var themeColors: BrowserThemeColors {
        BrowserThemeColors(profile: model.activeProfile)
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
    let localBrowser: LocalFileBrowser?
    let isSelected: Bool
    let selectedBackgroundNamespace: Namespace.ID
    let select: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(.caption)
                    .foregroundStyle(isSelected ? .primary : .secondary)
                Text(localBrowser?.url?.lastPathComponent ?? (tab.title.isEmpty ? (tab.url?.host ?? "新しいタブ") : tab.title))
                    .font(.caption)
                    .lineLimit(1)
            }
            .layoutPriority(1)
            Spacer(minLength: 8)
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .opacity(isSelected ? 0.8 : 0.35)
        }
        .padding(.horizontal, BrowserChromeStyle.tabHorizontalInset)
        .frame(width: BrowserChromeStyle.tabWidth, height: 34)
        .background {
            if isSelected {
                ConnectedTabShape()
                    .fill(BrowserChromeStyle.connectedBackground)
                    .matchedGeometryEffect(
                        id: BrowserChromeStyle.selectedTabBackgroundID,
                        in: selectedBackgroundNamespace
                    )
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
    }

    private var symbol: String {
        if let localBrowser, localBrowser.url != nil { return localBrowser.symbol }
        return tab.engineID == .chromium ? "circle.hexagongrid" : "safari"
    }
}

private struct ToolTabChip: View {
    let title: String
    let symbol: String
    let isSelected: Bool
    let selectedBackgroundNamespace: Namespace.ID
    let select: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(.caption)
                    .foregroundStyle(isSelected ? .primary : .secondary)
                Text(title)
                    .font(.caption)
                    .lineLimit(1)
            }
            .layoutPriority(1)
            Spacer(minLength: 8)
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .opacity(isSelected ? 0.8 : 0.35)
        }
        .padding(.horizontal, BrowserChromeStyle.tabHorizontalInset)
        .frame(width: BrowserChromeStyle.tabWidth, height: 34)
        .background {
            if isSelected {
                ConnectedTabShape()
                    .fill(BrowserChromeStyle.connectedBackground)
                    .matchedGeometryEffect(
                        id: BrowserChromeStyle.selectedTabBackgroundID,
                        in: selectedBackgroundNamespace
                    )
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(title)タブ")
    }
}

private enum BrowserChromeStyle {
    static let titleBarHeight: CGFloat = 40
    static let connectedBackground = Color(nsColor: .windowBackgroundColor)
    static let tabWidth: CGFloat = 200
    static let tabSpacing: CGFloat = -8
    static let tabHorizontalInset: CGFloat = 12
    static let connectedTabShoulder: CGFloat = 8
    static let selectedTabBackgroundID = "selected-tab-background"
}

private struct WindowButtonCenteringView: NSViewRepresentable {
    let titleBarHeight: CGFloat

    func makeNSView(context: Context) -> WindowButtonCenteringNSView {
        let view = WindowButtonCenteringNSView()
        view.titleBarHeight = titleBarHeight
        return view
    }

    func updateNSView(_ nsView: WindowButtonCenteringNSView, context: Context) {
        nsView.titleBarHeight = titleBarHeight
    }
}

private final class WindowButtonCenteringNSView: NSView {
    fileprivate var titleBarHeight: CGFloat = 0 {
        didSet {
            guard abs(oldValue - titleBarHeight) > 0.25 else { return }
            scheduleCentering()
        }
    }

    private var isCenteringScheduled = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scheduleCentering()
    }

    override func layout() {
        super.layout()
        // Keep the custom and AppKit title-bar layouts in the same transaction. Deferring this
        // until the next run loop makes both positions visible on alternating live-resize frames.
        centerWindowButtons()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    fileprivate func scheduleCentering() {
        guard !isCenteringScheduled else { return }
        isCenteringScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            isCenteringScheduled = false
            centerWindowButtons()
        }
    }

    private func centerWindowButtons() {
        guard let window, titleBarHeight > 0 else { return }

        let titleBarCenterInWindow = convert(
            NSPoint(x: bounds.midX, y: bounds.midY),
            to: nil
        )
        WindowButtonLayout.center(in: window, at: titleBarCenterInWindow)
    }
}

// Both hosts keep AppKit's standard buttons and their native hit targets.
@MainActor
enum WindowButtonLayout {
    static let types: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]

    static func center(in window: NSWindow, at titleBarCenterInWindow: NSPoint) {
        for buttonType in types {
            guard let button = window.standardWindowButton(buttonType),
                  let buttonSuperview = button.superview else { continue }
            let centerInSuperview = buttonSuperview.convert(titleBarCenterInWindow, from: nil)
            let targetOriginY = centerInSuperview.y - button.frame.height / 2
            guard abs(button.frame.minY - targetOriginY) > 0.25 else { continue }
            button.setFrameOrigin(NSPoint(x: button.frame.minX, y: targetOriginY))
        }
    }
}

private struct ConnectedTabShape: Shape {
    func path(in rect: CGRect) -> Path {
        let shoulder = BrowserChromeStyle.connectedTabShoulder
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

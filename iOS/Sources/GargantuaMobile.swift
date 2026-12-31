import SwiftUI
import UniformTypeIdentifiers
import WebKit
import GargantuaCore
import GargantuaSync

@main
struct GargantuaMobile: App {
    @StateObject private var browser = BrowserStore()
    @Environment(\.scenePhase) private var phase
    init() {
        DevicePreview.discardInterruptedPreviews()
    }

    var body: some Scene {
        WindowGroup {
            BrowserRoot(browser: browser)
                .task {
                    browser.run { try await browser.start() }
                }
                .onOpenURL { url in browser.run { try await browser.receive(url) } }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                    browser.run { await browser.removeInactivePages() }
                }
                .onChange(of: phase) { _, state in
                    if state != .active { browser.page?.cancelPrompt() }
                    if state == .background { browser.cloud?.suspend() }
                    if state == .active { browser.cloud?.resume() }
                    browser.visiblePage?.setVisible(state == .active)
                }
                .overlay {
                    if phase != .active, browser.isPrivate {
                        Color(uiColor: .systemBackground).ignoresSafeArea().overlay {
                            Label("プライベート", systemImage: "lock.fill")
                        }
                    }
                }
        }
    }
}

private struct BrowserRoot: View {
    @ObservedObject var browser: BrowserStore
    @Environment(\.horizontalSizeClass) private var width
    @State private var sidebar = true
    private var regular: Bool { width == .regular }

    var body: some View {
        Group {
            if let session = browser.page, browser.ready {
                HStack(spacing: 0) {
                    if regular && sidebar {
                        TabRail(browser: browser)
                            .frame(width: 260)
                        Divider()
                    }
                    BrowserPage(browser: browser, session: session, regular: regular, sidebar: $sidebar)
                        .id(session.tab.id)
                }
                .sheet(item: $browser.panel, onDismiss: { browser.panelDismissed() }) { panel in
                    LibraryPanel(browser: browser, panel: panel)
                }
            } else if let message = browser.message {
                ContentUnavailableView {
                    Label("ブラウザを開けません", systemImage: "exclamationmark.triangle")
                } description: { Text(message) } actions: {
                    Button("再試行") {
                        browser.message = nil
                        browser.run { try await browser.start() }
                    }.buttonStyle(.borderedProminent)
                }
            } else { ProgressView("Gargantua") }
        }
        .tint(browser.isPrivate ? Color.purple : Color.accentBlue)
        .alert("操作を完了できませんでした", isPresented: Binding(
            get: { browser.ready && browser.message != nil && browser.panel == nil },
            set: { if !$0 { browser.message = nil } }
        )) {
            Button("閉じる", role: .cancel) { browser.message = nil }
        } message: { Text(browser.message ?? "") }
    }
}

struct BrowserPage: View {
    @ObservedObject var browser: BrowserStore
    @ObservedObject var session: WebSession
    let regular: Bool
    @Binding var sidebar: Bool
    @FocusState private var focus: Bool
    @State private var choosingFolder = false
    @Environment(\.colorScheme) private var colorScheme

    private var hasPage: Bool { browser.agentTab != nil || browser.showingFiles || session.committedURL != nil || session.loading || session.failure != nil }
    private var loading: Bool { !browser.showingFiles && session.loading }
    var body: some View {
        VStack(spacing: 0) {
            if regular || hasPage {
                HStack(spacing: 8) {
                    if regular && !focus {
                        Button("サイドバー", systemImage: "sidebar.left") { sidebar.toggle() }
                        if browser.agentTab == nil { historyButtons }
                    }
                    addressBar
                    if !focus {
                        if browser.showingFiles {
                            Button("ファイルの設定", systemImage: "gearshape") {
                                browser.panel = browser.files?.folder.device != nil ? .devices : .settings
                            }
                                .frame(minWidth: 40, minHeight: 44)
                        } else if session.committedURL != nil && !browser.isPrivate {
                            Button(browser.isFavorite ? "お気に入りを解除" : "お気に入りに追加",
                                   systemImage: browser.isFavorite ? "star.fill" : "star") {
                                browser.run { try await browser.toggleFavorite() }
                            }
                        }
                        if regular || browser.agentTab != nil { actions }
                    }
                }
                .labelStyle(.iconOnly)
                .padding(.horizontal, 14).padding(.vertical, 9)
                Divider()
            }
            if let workspace = browser.agentTab, let sync = browser.cloud {
                AgentTabView(workspace: workspace, sync: sync) { browser.panel = .sync }
            } else if let state = browser.files, let url = state.browser.url {
                LocalFileView(store: browser, state: state, url: url) { choosingFolder = true }
            } else {
                webPage
            }
            if !regular && !focus && browser.agentTab == nil {
                Divider()
                HStack {
                    historyButtons
                    Spacer()
                    actions
                }
                .labelStyle(.iconOnly)
                .font(.title3)
                .padding(.horizontal, 16).padding(.vertical, 6)
            }
        }
        .buttonStyle(.borderless)
        .background(Color(uiColor: .systemBackground))
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            guard browser.page === session else { return }
            do { try browser.openFolder(result.get()) }
            catch { browser.message = error.localizedDescription }
        }
        .confirmationDialog(session.prompt?.title ?? "", isPresented: Binding(
            get: { session.prompt != nil },
            set: { _ in }
        ), titleVisibility: .visible, presenting: session.prompt) { prompt in
            Button(prompt.button) { session.answer(prompt.id, approved: true) }
            Button("キャンセル", role: .cancel) { session.answer(prompt.id, approved: false) }
        } message: { prompt in Text(prompt.detail) }
        .onChange(of: focus) { _, active in
            browser.editing = active
            if !active { browser.address = browser.displayAddress }
        }
        .onChange(of: browser.editing) { _, value in if !value { focus = false } }
        .onDisappear { session.cancelPrompt() }
    }

    private var webPage: some View {
        ZStack {
            WebContent(view: session.view)
            if !hasPage {
                StartPage(browser: browser, regular: regular) {
                    if !regular { addressBar }
                }
            }
            if let failure = session.failure {
                Color(uiColor: .systemBackground)
                ContentUnavailableView {
                    Label("ページを表示できません", systemImage: "globe")
                } description: { Text(failure) } actions: {
                    Button("再読み込み") { session.view.reload() }.buttonStyle(.bordered)
                }
            }
            if session.loading {
                VStack(spacing: 0) { ProgressView().progressViewStyle(.linear); Spacer() }
                    .allowsHitTesting(false)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var addressIcon: String {
        if focus || !hasPage { return "magnifyingglass" }
        if browser.agentTab != nil { return "terminal" }
        if let state = browser.files, state.browser.url != nil { return state.folder.device == nil ? state.browser.symbol : "desktopcomputer" }
        return session.committedURL?.scheme == "https" ? "lock.fill" : "exclamationmark.triangle"
    }

    private var addressBar: some View {
        HStack(spacing: 8) {
            Image(systemName: addressIcon)
                .foregroundStyle(.secondary).font(.callout)
            TextField("検索、URL またはパスを入力", text: $browser.address)
                .focused($focus)
                .keyboardType(.webSearch).textInputAutocapitalization(.never)
                .autocorrectionDisabled().submitLabel(.go)
                .onSubmit {
                    let text = browser.address
                    focus = false
                    browser.run { try await browser.submit(text) }
                }
                .accessibilityIdentifier("browser.address")
                .foregroundStyle(!focus && browser.showingFiles && browser.files?.folder.device != nil ? Color.clear : Color.primary)
                .overlay(alignment: .leading) {
                    if !focus, let files = browser.files, files.folder.device != nil, let title = files.title {
                        Text(verbatim: title).lineLimit(1).truncationMode(.middle).allowsHitTesting(false)
                    }
                }
            if !focus, browser.showingFiles, let route = browser.files?.network {
                Text(route).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            }
            if focus {
                Button("消去", systemImage: "xmark.circle.fill") { browser.address = "" }
                    .foregroundStyle(.secondary)
            } else if hasPage && browser.agentTab == nil {
                Button(loading ? "停止" : "再読み込み", systemImage: loading ? "xmark" : "arrow.clockwise") {
                    browser.reloadOrStop()
                }
            }
        }
        .labelStyle(.iconOnly).font(.body)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: hasPage || regular ? 44 : 54)
        .background(hasPage || regular ? Color(uiColor: .secondarySystemBackground) : Color(uiColor: .systemBackground),
                    in: RoundedRectangle(cornerRadius: 17))
        .overlay(RoundedRectangle(cornerRadius: 17).stroke(focus ? Color.accentBlue : .secondary.opacity(0.15), lineWidth: 1))
        .shadow(color: .black.opacity(hasPage || regular || colorScheme == .dark ? 0 : 0.05), radius: 15, y: 5)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var historyButtons: some View {
        if browser.showingFiles {
            Button("上のフォルダ", systemImage: "arrow.up") {
                if let parent = browser.files?.parent { browser.openLocalItem(parent) }
            }
            .keyboardShortcut(.upArrow, modifiers: .command)
            .disabled(browser.files?.parent == nil)
            .frame(minWidth: 40, minHeight: 44)
            .accessibilityIdentifier("files.up")
            if !regular { Spacer(minLength: 0) }
        }
        Button("戻る", systemImage: "chevron.left") { browser.goBack() }
            .keyboardShortcut("[", modifiers: .command).disabled(!browser.showingFiles && !session.back)
            .frame(minWidth: 40, minHeight: 44)
        if !regular { Spacer() }
        Button("進む", systemImage: "chevron.right") { browser.goForward() }
            .keyboardShortcut("]", modifiers: .command)
            .disabled(browser.files?.browser.canGoForward != true && (browser.showingFiles || !session.forward))
            .frame(minWidth: 40, minHeight: 44)
    }

    @ViewBuilder private var actions: some View {
        if (!regular && browser.agentTab == nil) || (regular && !sidebar) {
            Button("新しいタブ", systemImage: "plus") { browser.run { try await browser.newTab() } }
                .keyboardShortcut("t").frame(minWidth: 40, minHeight: 44)
            if !regular { Spacer() }
            Button {
                browser.panel = .tabs
            } label: {
                Text("\(browser.tabs.count)").font(.subheadline.weight(.semibold))
                    .frame(minWidth: 23, minHeight: 23)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(lineWidth: 1.7))
            }.accessibilityLabel("タブ \(browser.tabs.count) 件").frame(minWidth: 40, minHeight: 44)
            if !regular { Spacer() }
        }
        if !regular, browser.agentTab != nil {
            Button("タブ一覧", systemImage: "square.on.square") { browser.panel = .tabs }
                .frame(minWidth: 40, minHeight: 44)
        }
        Menu {
            if !regular, browser.agentTab != nil {
                Button("新しいタブ", systemImage: "plus") { browser.run { try await browser.newTab() } }
            }
            Button("フォルダを開く", systemImage: "folder") { choosingFolder = true }
            if !browser.isPrivate {
                Button("エージェントタブを開く", systemImage: "terminal") {
                    browser.run { try await browser.openAgentTab() }
                }
                .accessibilityIdentifier("agents.open")
                Button("ほかの端末のファイル", systemImage: "desktopcomputer") { browser.panel = .devices }
            }
            if !browser.showingFiles, let url = session.committedURL, !browser.isPrivate {
                Button(browser.bookmarks.contains { $0.url == url } ? "ブックマークを外す" : "ブックマークに追加",
                       systemImage: "bookmark") { browser.run { try await browser.toggleBookmark() } }
                ShareLink(item: url) { Label("ページを共有", systemImage: "square.and.arrow.up") }
            }
            Button("プロフィール", systemImage: "person.crop.circle") { browser.panel = .profiles }
            Button("お気に入りとブックマーク", systemImage: "star") { browser.panel = .favorites }
            Button("履歴", systemImage: "clock") { browser.panel = .history }
            Button("ダウンロード", systemImage: "arrow.down.circle") { browser.panel = .downloads }
            Divider()
            Button("新しいプライベートタブ", systemImage: "hand.raised") {
                browser.run {
                    if browser.isPrivate { try await browser.newTab() }
                    else { try await browser.createProfile(name: "プライベート", isPrivate: true) }
                }
            }
            Button("設定", systemImage: "gearshape") { browser.panel = .settings }
            Button("このタブを閉じる", systemImage: "xmark", role: .destructive) {
                browser.run { try await browser.close(session.tab.id) }
            }.keyboardShortcut("w")
        } label: { Image(systemName: "ellipsis.circle").frame(width: 42, height: 44) }
        .accessibilityLabel("メニュー")
    }
}

private struct WebContent: UIViewRepresentable {
    let view: WKWebView
    func makeUIView(context: Context) -> WKWebView { view }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

extension Color {
    static let accentBlue = Color(red: 0.25, green: 0.38, blue: 0.86)
}

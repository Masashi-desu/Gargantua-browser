import SwiftUI
import WebKit
import GargantuaCore
import GargantuaSync

@main
struct GargantuaMobile: App {
    @StateObject private var browser = BrowserStore()
    @Environment(\.scenePhase) private var phase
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
                    browser.page?.setVisible(state == .active)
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
    @Environment(\.colorScheme) private var colorScheme

    private var hasPage: Bool { session.committedURL != nil || session.loading || session.failure != nil }
    var body: some View {
        VStack(spacing: 0) {
            if regular || hasPage {
                HStack(spacing: 8) {
                    if regular {
                        Button("サイドバー", systemImage: "sidebar.left") { sidebar.toggle() }
                        historyButtons
                    }
                    addressBar
                    if !focus {
                        Button(browser.isFavorite ? "お気に入りを解除" : "お気に入りに追加",
                               systemImage: browser.isFavorite ? "star.fill" : "star") {
                            browser.run { try await browser.toggleFavorite() }
                        }.disabled(session.committedURL == nil || browser.isPrivate)
                        if regular { actions }
                    }
                }
                .labelStyle(.iconOnly)
                .padding(.horizontal, 14).padding(.vertical, 9)
                Divider()
            }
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
            if !regular && !focus {
                Divider()
                HStack {
                    historyButtons
                    Spacer()
                    actions
                }
                .labelStyle(.iconOnly)
                .font(.title3)
                .padding(.horizontal, 20).padding(.vertical, 6)
            }
        }
        .buttonStyle(.borderless)
        .background(Color(uiColor: .systemBackground))
        .confirmationDialog(session.prompt?.title ?? "", isPresented: Binding(
            get: { session.prompt != nil },
            set: { _ in }
        ), titleVisibility: .visible, presenting: session.prompt) { prompt in
            Button(prompt.button) { session.answer(prompt.id, approved: true) }
            Button("キャンセル", role: .cancel) { session.answer(prompt.id, approved: false) }
        } message: { prompt in Text(prompt.detail) }
        .onChange(of: focus) { _, active in
            browser.editing = active
            if !active { browser.address = session.committedURL?.absoluteString ?? "" }
        }
        .onChange(of: browser.editing) { _, value in if !value { focus = false } }
        .onDisappear { session.cancelPrompt() }
    }

    private var addressBar: some View {
        HStack(spacing: 8) {
            Image(systemName: focus || !hasPage ? "magnifyingglass" : session.committedURL?.scheme == "https" ? "lock.fill" : "exclamationmark.triangle")
                .foregroundStyle(.secondary).font(.callout)
            TextField("検索または URL を入力", text: $browser.address)
                .focused($focus)
                .keyboardType(.webSearch).textInputAutocapitalization(.never)
                .autocorrectionDisabled().submitLabel(.go)
                .onSubmit {
                    let text = browser.address
                    focus = false
                    browser.run { try await browser.submit(text) }
                }
                .accessibilityIdentifier("browser.address")
            if focus {
                Button("消去", systemImage: "xmark.circle.fill") { browser.address = "" }
                    .foregroundStyle(.secondary)
            } else if hasPage {
                Button(session.loading ? "停止" : "再読み込み", systemImage: session.loading ? "xmark" : "arrow.clockwise") {
                    if session.loading { session.view.stopLoading() } else { session.view.reload() }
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
        Button("戻る", systemImage: "chevron.left") { session.view.goBack() }
            .keyboardShortcut("[", modifiers: .command).disabled(!session.back).frame(minWidth: 40, minHeight: 44)
        if !regular { Spacer() }
        Button("進む", systemImage: "chevron.right") { session.view.goForward() }
            .keyboardShortcut("]", modifiers: .command).disabled(!session.forward).frame(minWidth: 40, minHeight: 44)
    }

    @ViewBuilder private var actions: some View {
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
        Menu {
            if let url = session.committedURL, !browser.isPrivate {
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

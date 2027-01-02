import SwiftUI
import GargantuaCore
import GargantuaSync

struct LibraryPanel: View {
    @ObservedObject var browser: BrowserStore
    let panel: Panel
    @State private var name = ""
    @State private var host = ""
    @State private var deleting: BrowserProfile?
    @State private var clearHistory = false
    @State private var settings: BrowserProfile?
    @State private var original: BrowserProfile?

    var body: some View {
        NavigationStack {
            Group {
                switch panel {
                case .tabs: tabList
                case .profiles: profileList
                case .favorites: favoriteList
                case .history: historyList
                case .downloads: downloadList
                case .settings: settingsPage
                case .routing: rules
                case .sync:
                    if let sync = browser.cloud, !browser.isPrivate {
                        CloudSettingsView(sync: sync, profiles: browser.snapshot.profiles, open: browser.openShared)
                    }
                case .devices:
                    if let sync = browser.cloud, !browser.isPrivate {
                        DeviceFolders(browser: browser, sync: sync)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color(.browserBackground))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完了") { browser.panel = nil }
                }
            }
            .alert("操作を完了できませんでした", isPresented: Binding(
                get: { browser.message != nil }, set: { if !$0 { browser.message = nil } }
            )) { Button("閉じる", role: .cancel) { browser.message = nil } } message: {
                Text(browser.message ?? "")
            }
        }
        .presentationDragIndicator(.visible)
    }

    private var tabList: some View {
        List {
            Section(browser.profile?.displayName(in: browser.snapshot.profiles) ?? "") {
                ForEach(browser.tabs) { tab in TabRow(browser: browser, tab: tab) }
            }
            if let sync = browser.cloud, !browser.isPrivate {
                CloudTabsSection(sync: sync, profiles: browser.snapshot.profiles, open: browser.openShared)
            }
            Button("新しいタブ", systemImage: "plus") { browser.run { try await browser.newTab() } }
            if !browser.isPrivate {
                Button("エージェントタブを開く", systemImage: "terminal") { browser.run { try await browser.openAgentTab() } }
            }
            Button("プロフィールを切り替える", systemImage: "person.crop.circle") { browser.panel = .profiles }
        }.navigationTitle("タブ")
    }

    private var profileList: some View {
        List {
            if let choice = browser.incoming {
                Section("外部リンクの送信先") {
                    Text(choice.origin).font(.callout).textSelection(.enabled)
                    Button("このリンクを開かない", role: .cancel) {
                        browser.run { try await browser.cancelIncoming(choice.id) }
                    }
                }
            }
            Section("プロフィール") {
                ForEach(browser.snapshot.profiles.filter { profile in
                    browser.incoming?.availableProfileIDs.contains(profile.id) ?? true
                }) { profile in
                    let choice = browser.incoming?.id
                    Button {
                        browser.run {
                            if let choice { try await browser.openExternal(choice, in: profile.id) }
                            else { try await browser.activate(profile.id) }
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: profile.isEphemeral ? "hand.raised.fill" : "person.crop.circle.fill")
                                .font(.title2).foregroundStyle(profile.isEphemeral ? Color.purple : Color.accentColor)
                            Text(profile.displayName(in: browser.snapshot.profiles)).foregroundStyle(Color(.browserText))
                            Spacer()
                            if profile.id == browser.profileID { Image(systemName: "checkmark") }
                        }.frame(minHeight: 40)
                    }.swipeActions {
                        if browser.incoming == nil && (profile.isEphemeral || browser.snapshot.profiles.filter({ !$0.isEphemeral }).count > 1) {
                            Button("削除", role: .destructive) { deleting = profile }
                        }
                    }
                }
            }
            if browser.incoming == nil {
                Section("追加") {
                    TextField("新しいプロフィール名", text: $name)
                    Button("プロフィールを作成", systemImage: "person.badge.plus") {
                        browser.run { try await browser.createProfile(name: name, isPrivate: false) }
                    }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("プライベートで開く", systemImage: "hand.raised") {
                        browser.run { try await browser.createProfile(name: "プライベート", isPrivate: true) }
                    }
                }
            }
        }
        .navigationTitle(browser.incoming == nil ? "プロフィール" : "開くプロフィールを選択")
        .confirmationDialog("この端末のプロフィールと閲覧データを削除しますか？", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible, presenting: deleting) { item in
            Button("「\(item.displayName(in: browser.snapshot.profiles))」を削除", role: .destructive) { browser.run { try await browser.deleteProfile(item.id) } }
            Button("キャンセル", role: .cancel) {}
        }
    }

    private var favoriteList: some View {
        List {
            if !browser.favorites.isEmpty {
                Section("お気に入り") {
                    ForEach(browser.favorites) { item in
                        Button { browser.run { try await browser.navigate(item.url) } } label: {
                            LinkRow(title: item.title, url: item.url)
                        }.foregroundStyle(Color(.browserText)).swipeActions {
                            Button("削除", role: .destructive) { browser.run { try await browser.removeFavorite(item.id) } }
                        }
                    }
                }
            }
            if !browser.bookmarks.isEmpty {
                Section("ブックマーク") {
                    ForEach(browser.bookmarks) { item in
                        if let url = item.url {
                            Button { browser.run { try await browser.navigate(url) } } label: {
                                LinkRow(title: item.title, url: url)
                            }.foregroundStyle(Color(.browserText)).swipeActions {
                                Button("削除", role: .destructive) { browser.run { try await browser.removeBookmark(item.id) } }
                            }
                        }
                    }
                }
            }
        }.overlay {
            if browser.favorites.isEmpty && browser.bookmarks.isEmpty {
                ContentUnavailableView("お気に入りはありません", systemImage: "star",
                                       description: Text("ページを開いて星をタップすると、ここに保存されます。"))
            }
        }.navigationTitle("お気に入りとブックマーク")
    }

    private var historyList: some View {
        List {
            ForEach(browser.visits) { item in
                Button { browser.run { try await browser.navigate(item.url) } } label: {
                    VStack(alignment: .leading) {
                        LinkRow(title: item.title, url: item.url)
                        Text(item.visitedAt, format: .dateTime.month().day().hour().minute())
                            .font(.caption2).foregroundStyle(Color(.browserMuted)).padding(.leading, 48)
                    }
                }.foregroundStyle(Color(.browserText))
            }
            if !browser.visits.isEmpty {
                Button("履歴を消去", role: .destructive) { clearHistory = true }
            }
        }.overlay {
            if browser.visits.isEmpty { ContentUnavailableView("履歴はありません", systemImage: "clock") }
        }
        .navigationTitle("閲覧履歴")
        .confirmationDialog("このプロフィールの閲覧履歴を消去しますか？", isPresented: $clearHistory, titleVisibility: .visible) {
            Button("消去", role: .destructive) { browser.run { try await browser.clearHistory() } }
        }
    }

    private var downloadList: some View {
        List(browser.downloads) { item in
            HStack {
                Image(systemName: "doc").foregroundStyle(.secondary)
                VStack(alignment: .leading) {
                    Text(item.suggestedFilename ?? "ファイル").foregroundStyle(Color(.browserText)).lineLimit(1)
                    Text(item.failureDescription ?? ByteCountFormatter.string(fromByteCount: item.receivedBytes, countStyle: .file))
                        .font(.caption).foregroundStyle(Color(.browserMuted))
                }
                Spacer()
                if let url = browser.file(item) {
                    ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                        .accessibilityLabel("ファイルに保存または共有")
                }
            }
        }.overlay {
            if browser.downloads.isEmpty {
                ContentUnavailableView("ダウンロードはありません", systemImage: "arrow.down.circle")
            }
        }.navigationTitle("ダウンロード")
    }

    private var settingsPage: some View {
        Form {
            Section("ローカルファイル") {
                Toggle("隠しファイルを表示", isOn: $browser.showsHidden)
                    .accessibilityIdentifier("files.showHidden")
            }
            if let value = Binding($settings) {
                Section("プロフィール") {
                    TextField("名前", text: value.name)
                    LabeledContent("エンジン", value: "WebKit")
                }
                Section("ページ表示") {
                    Toggle("JavaScript", isOn: value.browserSettings.webKit.javaScriptEnabled)
                    Toggle("リンクプレビュー", isOn: value.browserSettings.webKit.linkPreviewsEnabled)
                    Toggle("メディアの自動再生", isOn: value.browserSettings.webKit.mediaAutoplayEnabled)
                }
                Section {
                    Button("保存してページを再読み込み") {
                        if let settings, let original {
                            browser.run {
                                try await browser.changeSettings(settings, original: original)
                                browser.panel = nil
                            }
                        }
                    }.disabled(value.wrappedValue.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if !browser.isPrivate {
                    if let sync = browser.cloud {
                        NavigationLink {
                            CloudSettingsView(sync: sync, profiles: browser.snapshot.profiles, open: browser.openShared)
                        } label: { Label("クラウド同期", systemImage: "icloud") }
                    }
                    NavigationLink("URL の振り分け") { rules }
                }
            }
        }
        .onAppear { if settings == nil { original = browser.profile; settings = browser.profile } }
        .onChange(of: browser.profile) { _, latest in
            if settings == original { original = latest; settings = latest }
        }
        .navigationTitle("設定")
    }

    private var rules: some View {
        Form {
            Section("このプロフィールで開くホスト") {
                TextField("example.org", text: $host).keyboardType(.URL)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("このホストを登録") {
                    browser.run { try await browser.addRule(host: host); host = "" }
                }.disabled(host.isEmpty)
            }
            Section("登録済み") {
                ForEach(browser.snapshot.urlRules.filter { $0.profileID == browser.profileID }) { rule in
                    if case let .host(name, _) = rule.pattern {
                        Text(name).swipeActions {
                            Button("削除", role: .destructive) { browser.run { try await browser.deleteRule(rule.id) } }
                        }
                    }
                }
            }
        }.navigationTitle("URL の振り分け")
    }
}

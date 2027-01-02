import SwiftUI
import GargantuaCore

struct StartPage<Address: View>: View {
    @ObservedObject var browser: BrowserStore
    let regular: Bool
    @ViewBuilder let address: () -> Address
    private var accent: Color { browser.isPrivate ? .purple : .accentColor }

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                if !regular {
                    HStack {
                        Button { browser.panel = .profiles } label: {
                            HStack(spacing: 8) {
                                Image(systemName: browser.isPrivate ? "hand.raised.fill" : "person.crop.circle.fill")
                                    .foregroundStyle(accent).font(.title3)
                                Text(browser.profile?.displayName(in: browser.snapshot.profiles) ?? "プロフィール").font(.subheadline.weight(.medium)).lineLimit(1)
                                Image(systemName: "chevron.down").font(.caption2.bold()).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button("設定", systemImage: "gearshape") { browser.panel = .settings }
                            .labelStyle(.iconOnly).font(.title3).frame(minWidth: 44, minHeight: 44)
                    }.foregroundStyle(Color(.browserText))
                }
                VStack(spacing: 6) {
                    Image(decorative: "GargantuaMark")
                        .renderingMode(.template).resizable().foregroundStyle(.primary)
                        .frame(width: 84, height: 84)
                    Text("Gargantua").font(.system(size: 32, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color(.browserText))
                    if browser.isPrivate {
                        Label("プライベートブラウズ", systemImage: "lock.fill").font(.subheadline).foregroundStyle(.purple)
                    }
                }.padding(.top, regular ? 48 : 22)
                address()
                HStack(spacing: 10) {
                    shortcut("お気に入り", image: "star", panel: .favorites)
                    shortcut("履歴", image: "clock", panel: .history)
                    shortcut("ダウンロード", image: "arrow.down.circle", panel: .downloads)
                }
                if browser.isPrivate {
                    Label("最後のプライベートタブを閉じると、このプロフィールの閲覧履歴とサイトデータは消去されます。", systemImage: "hand.raised")
                        .font(.subheadline).foregroundStyle(Color(.browserMuted)).padding(.vertical, 8)
                }
                if let id = browser.profileID, !browser.isPrivate {
                    MobileHome(browser: browser, profile: id).id(id.description + browser.homeRevision.uuidString)
                }
                if !browser.favorites.isEmpty {
                    sectionTitle("お気に入り", panel: .favorites)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 12)], spacing: 18) {
                        ForEach(browser.favorites.prefix(12)) { bookmark in
                            let url = bookmark.url
                            Button {
                                browser.run { try await browser.navigate(url) }
                            } label: {
                                VStack(spacing: 8) {
                                    SiteInitial(url: url, size: 48)
                                    Text(bookmark.title).lineLimit(1).font(.caption)
                                }.frame(maxWidth: .infinity)
                            }.foregroundStyle(Color(.browserText))
                        }
                    }
                }
                if !browser.visits.isEmpty && !browser.isPrivate {
                    sectionTitle("最近見たページ", panel: .history)
                    VStack(spacing: 0) {
                        ForEach(browser.visits.prefix(4)) { item in
                            Button { browser.run { try await browser.navigate(item.url) } } label: {
                                LinkRow(title: item.title, url: item.url)
                            }.foregroundStyle(Color(.browserText)).padding(.horizontal, 14).padding(.vertical, 9)
                        }
                    }
                    .background(Color(.browserPanel), in: RoundedRectangle(cornerRadius: 19))
                } else if !browser.isPrivate {
                    Button {
                        browser.run { try await browser.createProfile(name: "プライベート", isPrivate: true) }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "hand.raised").font(.title3)
                                .foregroundStyle(.purple).frame(width: 38, height: 38)
                                .background(.purple.opacity(0.11), in: Circle())
                            VStack(alignment: .leading, spacing: 4) {
                                Text("プライベートで開く").font(.subheadline.weight(.semibold))
                                Text("履歴を端末に残さずに閲覧").font(.caption).foregroundStyle(Color(.browserMuted))
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
                        }.padding(16)
                            .background(Color(.browserPanel), in: RoundedRectangle(cornerRadius: 19))
                    }.foregroundStyle(Color(.browserText)).padding(.top, 12)
                }
            }.frame(maxWidth: 620).padding(.horizontal, 22).padding(.vertical, 12)
                .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background {
            Color(.browserBackground).ignoresSafeArea()
            if browser.isPrivate {
                LinearGradient(colors: [accent.opacity(0.09), .clear], startPoint: .topTrailing, endPoint: .center)
                    .ignoresSafeArea()
            }
        }
    }

    private func shortcut(_ title: String, image: String, panel: Panel) -> some View {
        Button { browser.panel = panel } label: {
            VStack(spacing: 10) {
                Image(systemName: image).font(.title2).foregroundStyle(accent)
                Text(title).font(.caption.weight(.medium)).lineLimit(1).minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity, minHeight: 88)
            .background(Color(.browserPanel), in: RoundedRectangle(cornerRadius: 18))
        }.foregroundStyle(Color(.browserText))
    }

    private func sectionTitle(_ title: String, panel: Panel) -> some View {
        HStack {
            Text(title).font(.headline).foregroundStyle(Color(.browserText))
            Spacer()
            Button("すべて表示") { browser.panel = panel }.font(.subheadline)
        }.padding(.bottom, -8)
    }
}

struct SiteInitial: View {
    let url: URL
    var size: CGFloat = 36
    var body: some View {
        Text(String((url.host ?? "G").prefix(1)).uppercased())
            .font(.system(size: size * 0.43, weight: .semibold, design: .rounded))
            .frame(width: size, height: size).foregroundStyle(Color.accentColor)
            .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: size * 0.29))
            .accessibilityHidden(true)
    }
}

struct LinkRow: View {
    let title: String
    let url: URL
    var body: some View {
        HStack(spacing: 12) {
            SiteInitial(url: url)
            VStack(alignment: .leading, spacing: 4) {
                Text(title.isEmpty ? url.host ?? url.absoluteString : title).font(.body).lineLimit(1)
                Text(url.absoluteString).font(.caption).foregroundStyle(Color(.browserMuted)).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
        }.contentShape(Rectangle())
    }
}

struct TabRail: View {
    @ObservedObject var browser: BrowserStore
    var body: some View {
        VStack(spacing: 0) {
            Button { browser.panel = .profiles } label: {
                HStack {
                    Image(systemName: browser.isPrivate ? "hand.raised.fill" : "person.crop.circle.fill").font(.title)
                    Text(browser.profile?.displayName(in: browser.snapshot.profiles) ?? "").font(.headline).lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }.padding(18)
            }
            List {
                Section {
                    Button("お気に入り", systemImage: "star") { browser.panel = .favorites }
                    Button("履歴", systemImage: "clock") { browser.panel = .history }
                    Button("ダウンロード", systemImage: "arrow.down.circle") { browser.panel = .downloads }
                }
                Section("タブ") {
                    ForEach(browser.tabs) { tab in TabRow(browser: browser, tab: tab) }
                    Button("新しいタブ", systemImage: "plus") { browser.run { try await browser.newTab() } }
                        .keyboardShortcut("t")
                    if !browser.isPrivate {
                        Button("エージェントタブを開く", systemImage: "terminal") { browser.run { try await browser.openAgentTab() } }
                            .keyboardShortcut("j", modifiers: [.command, .shift])
                    }
                    Button("タブ一覧", systemImage: "square.on.square") { browser.panel = .tabs }
                }
            }.listStyle(.sidebar).scrollContentBackground(.hidden)
            Button("設定", systemImage: "gearshape") { browser.panel = .settings }
                .frame(maxWidth: .infinity, alignment: .leading).padding(20)
        }.background(Color(.browserPanel))
    }
}

struct TabRow: View {
    @ObservedObject var browser: BrowserStore
    let tab: BrowserTab
    var body: some View {
        HStack {
            Button {
                browser.run { try await browser.select(tab.id) }
            } label: {
                HStack {
                    let files = browser.localFiles[tab.id]
                    let agents = browser.agentTabs[tab.id] != nil
                    if agents { Image(systemName: "terminal").frame(width: 28) }
                    else if let files, files.title != nil { Image(systemName: files.browser.symbol).frame(width: 28) }
                    else if let url = tab.url { SiteInitial(url: url, size: 28) }
                    else { Image(systemName: "globe").frame(width: 28) }
                    Text(agents ? "エージェント" : files?.title ?? (tab.title.isEmpty ? tab.url?.host ?? "新しいタブ" : tab.title))
                        .foregroundStyle(Color(.browserText)).lineLimit(1)
                    Spacer()
                }.contentShape(Rectangle())
            }
            Button("閉じる", systemImage: "xmark") { browser.run { try await browser.close(tab.id) } }
                .font(.subheadline).labelStyle(.iconOnly).foregroundStyle(.secondary).frame(width: 32, height: 36)
        }.buttonStyle(.borderless)
            .listRowBackground(browser.selected?.id == tab.id ? Color.accentColor.opacity(0.13) : Color.clear)
    }
}

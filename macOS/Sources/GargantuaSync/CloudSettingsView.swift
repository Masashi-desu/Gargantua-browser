import GargantuaCore
import SwiftUI
import UniformTypeIdentifiers

public struct CloudSettingsView: View {
    @ObservedObject var sync: CloudSyncController
    let profiles: [BrowserProfile]
    let open: (ProfileID, URL) -> Void
    @Environment(\.scenePhase) private var phase
    @State private var showFolder = false
    @State private var useFolderForICloud = false
    @State private var enableAfterPicking = false
    @State private var showServer = false
    @State private var showKey = false
    @State private var revealed: String?
    @State private var pairKey = ""
    @State private var confirmingPair = false
    @State private var deviceName = ""
    @State private var home: SharedHome?
    @State private var removing: Destination?

    public init(sync: CloudSyncController, profiles: [BrowserProfile], open: @escaping (ProfileID, URL) -> Void) {
        self.sync = sync
        self.profiles = profiles.filter { !$0.isEphemeral }
        self.open = open
    }

    public var body: some View {
        Form {
            status
            destinations
            Section {
                ForEach(SyncSection.allCases, id: \.self) { item in
                    Toggle(item.label, isOn: Binding(
                        get: { sync.configuration.sections.contains(item) },
                        set: { sync.select(item, $0) }
                    ))
                }
            } header: {
                Text("同期する項目")
            } footer: {
                Text("通常のプロフィール名と外観は常に同期します。プライベート閲覧、Cookie、パスワード、端末の権限は含みません。カスタムホームは HTML やスクリプトを含む公開用ファイルを送信します。")
            }
            keys
            if sync.enabled {
                if Set(profiles.map(\.name)).count < profiles.count {
                    Section("同じ名前のプロフィール") {
                        Text("名前の後ろの英数字はプロフィール ID の先頭です。別の端末でも同じ ID を選んでください。")
                            .font(.callout).foregroundStyle(.secondary)
                        ForEach(profiles.filter { $0.displayName(in: profiles) != $0.name }) { profile in
                            Text(profile.displayName(in: profiles))
                        }
                    }
                }
                if sync.configuration.sections.contains(.tabs) {
                    CloudTabsSection(sync: sync, profiles: profiles, open: open)
                }
                homes
                retired
            }
        }
        .formStyle(.grouped)
        .navigationTitle("クラウド同期")
        .onAppear { deviceName = sync.configuration.deviceName }
        .onDisappear { revealed = nil; pairKey = "" }
        .onChange(of: phase) { _, phase in
            if phase != .active { revealed = nil; pairKey = "" }
        }
        .fileImporter(isPresented: $showFolder, allowedContentTypes: [.folder]) { result in
            defer { useFolderForICloud = false; enableAfterPicking = false }
            if let url = try? result.get(), sync.addFolder(url, replacingICloud: useFolderForICloud), enableAfterPicking {
                sync.setEnabled(true)
            }
        }
        .sheet(isPresented: $showServer) { ServerEditor(sync: sync) }
        .alert("同期キーを表示しますか？", isPresented: $showKey) {
            Button("表示") { revealed = sync.reveal() }
            Button("キャンセル", role: .cancel) {}
        } message: { Text("このキーと同期ファイルがあれば閲覧データを復元できます。人に見せないでください。") }
        .alert("入力したキーを使いますか？", isPresented: $confirmingPair) {
            Button("キーを設定") { Task { if await sync.pair(pairKey) { pairKey = "" } } }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("以前のキーは端末から削除されます。必要なら先に保管してください。次に同期をオンにすると、この端末のデータと統合します。")
        }
        .alert("同期先を外しますか？", isPresented: present($removing), presenting: removing) { target in
            Button("外す", role: .destructive) { sync.remove(target) }
            Button("キャンセル", role: .cancel) {}
        } message: { target in Text("\(target.label) にある暗号化ファイルは残ります。") }
        .alert("カスタムホームを適用しますか？", isPresented: present($home), presenting: home) { item in
            Button("この端末に適用") { Task { await sync.apply(item) } }
            Button("キャンセル", role: .cancel) {}
        } message: { item in
            Text("\(name(item.id)) のホームを「\(item.name)」に変更します。信頼できる端末のファイルだけを適用してください。サイトやブラウザへの権限は引き継ぎません。")
        }
    }

    private func present<T>(_ value: Binding<T?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }

    private func name(_ id: ProfileID) -> String { profiles.first { $0.id == id }?.displayName(in: profiles) ?? "プロフィール" }

    private func pickFolder(defaultCloud: Bool = false, thenEnable: Bool = false) {
        useFolderForICloud = defaultCloud
        enableAfterPicking = thenEnable
        showFolder = true
    }

    private func toggle(_ value: Bool) {
        if value, !CloudFolder.hasContainer, sync.configuration.usesICloud, sync.configuration.destinations.count == 1 {
            pickFolder(defaultCloud: true, thenEnable: true)
        } else {
            sync.setEnabled(value)
        }
    }

    private var status: some View {
        Section {
            Toggle(isOn: Binding(get: { sync.enabled }, set: { toggle($0) })) {
                Label("クラウド同期", systemImage: "icloud")
            }
            HStack {
                TextField("この端末の名前", text: $deviceName).onSubmit { sync.changeName(deviceName) }
                if deviceName != sync.configuration.deviceName {
                    Button("保存") { sync.changeName(deviceName) }.buttonStyle(.borderless)
                }
            }
            if sync.enabled {
                HStack {
                    Button("今すぐ同期", systemImage: "arrow.triangle.2.circlepath") { sync.synchronize() }
                        .disabled(sync.isSyncing)
                    Spacer()
                    if sync.isSyncing { ProgressView().controlSize(.small) }
                }
            }
            if let issue = sync.issue { Text(issue).foregroundStyle(.red).font(.callout) }
        } footer: {
            Text("選んだすべての同期先に暗号化して保存します。別の端末に参加する場合は、同じ同期先とキーを使います。同期をオフにしても保存済みのデータは残ります。")
        }
    }

    private var destinations: some View {
        Section("同期先") {
            ForEach(sync.configuration.destinations) { target in
                HStack {
                    Image(systemName: symbol(target.location)).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(target.label).lineLimit(2)
                        if target.location == .iCloud, !CloudFolder.hasContainer || sync.failures[target.id] != nil {
                            Button("iCloud Drive の同期フォルダを選択…") { pickFolder(defaultCloud: true) }
                                .buttonStyle(.borderless)
                            Text("同じフォルダをすべての端末で選んでください。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if case let .webDAV(url, _) = target.location {
                            Text(url.path).lineLimit(1).font(.caption).foregroundStyle(.secondary)
                        }
                        if let error = sync.failures[target.id] { Text(error).font(.caption).foregroundStyle(.red) }
                        if let date = sync.configuration.completed[target.id] {
                            Text("前回の同期 \(date.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("外す", role: .destructive) { removing = target }.buttonStyle(.borderless)
                        .accessibilityLabel("\(target.label) を外す")
                }
            }
            if !sync.configuration.usesICloud {
                Button("iCloud Drive を追加", systemImage: "icloud") {
                    if CloudFolder.hasContainer { sync.addICloud() } else { pickFolder() }
                }
            }
            Button("同期フォルダを選択", systemImage: "folder.badge.plus") {
                pickFolder(defaultCloud: !CloudFolder.hasContainer)
            }
            Button("WebDAV を追加", systemImage: "server.rack") { showServer = true }
            Text("iCloud Drive、Dropbox、OneDrive などで、同じフォルダを選んでください。フォルダ選択に対応するサービスを使えます。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func symbol(_ location: Destination.Location) -> String {
        switch location {
        case .iCloud: "icloud"
        case .folder: "folder"
        case .webDAV: "server.rack"
        }
    }

    private var keys: some View {
        Section {
            if sync.configuration.keyID != nil {
                if let revealed {
                    Text(verbatim: revealed).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        .privacySensitive().fixedSize(horizontal: false, vertical: true)
                    Button("キーを隠す") { self.revealed = nil }
                } else {
                    Button("同期キーを表示", systemImage: "key") { showKey = true }
                }
            }
            if !sync.enabled {
                SecureField("別の端末の同期キー", text: $pairKey)
                    .autocorrectionDisabled().privacySensitive()
                Button("入力したキーで参加") {
                    revealed = nil
                    if sync.configuration.keyID != nil { confirmingPair = true }
                    else { Task { if await sync.pair(pairKey) { pairKey = "" } } }
                }.disabled(pairKey.isEmpty)
            }
        } header: {
            Text("端末の追加と復元")
        } footer: {
            Text("初回は同期キーが自動作成されます。iCloud キーチェーンで共有できないときは、同期をオフにして既存端末のキーを入力してください。紛失に備えて安全な場所に保管してください。")
        }
    }

    @ViewBuilder private var homes: some View {
        if sync.configuration.sections.contains(.home), sync.installHome != nil {
            Section("カスタムホーム") {
                #if os(iOS)
                Text("この端末ではホームの HTML・画像・スタイルを表示します。スクリプトや外部通信は無効です。")
                    .font(.caption).foregroundStyle(.secondary)
                #endif
                if sync.library.homes.isEmpty { Text("同期されたホームはありません").foregroundStyle(.secondary) }
                ForEach(sync.library.homes) { item in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(name(item.id))
                            Text("\(item.name) · \(item.count) ファイル").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(item.local ? "再適用" : "確認して適用") { home = item }.buttonStyle(.borderless)
                    }
                }
            }
        }
    }

    @ViewBuilder private var retired: some View {
        let kept = profiles.filter { sync.library.retiredProfiles.contains($0.id) }
        if !kept.isEmpty {
            Section("この端末のみに保持") {
                ForEach(kept) { profile in Text(profile.displayName(in: profiles)) }
                Text("別の端末で削除されたプロフィールです。以後は同期しません。不要な場合はプロフィール設定から削除してください。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

public struct CloudTabsSection: View {
    @ObservedObject var sync: CloudSyncController
    let profiles: [BrowserProfile]
    let open: (ProfileID, URL) -> Void

    public init(sync: CloudSyncController, profiles: [BrowserProfile], open: @escaping (ProfileID, URL) -> Void) {
        self.sync = sync
        self.profiles = profiles.filter { !$0.isEphemeral }
        self.open = open
    }

    public var body: some View {
        if sync.enabled, sync.configuration.sections.contains(.tabs) {
            Section("ほかの端末のタブ") {
                if sync.library.groups.isEmpty { Text("共有中のタブはありません").foregroundStyle(.secondary) }
                ForEach(sync.library.groups) { group in
                    if let profile = profiles.first(where: { $0.id == group.profileId }) {
                        DisclosureGroup("\(group.deviceName) · \(profile.displayName(in: profiles))（\(group.tabs.count)）") {
                            ForEach(group.tabs) { tab in
                                Button { open(profile.id, tab.url) } label: {
                                    HStack {
                                        Image(systemName: tab.selected ? "rectangle.inset.filled" : tab.pinned ? "pin" : "doc")
                                        VStack(alignment: .leading) {
                                            Text(tab.title.isEmpty ? tab.url.absoluteString : tab.title).lineLimit(1)
                                            Text(tab.url.host ?? "").lineLimit(1).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }.buttonStyle(.borderless)
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct ServerEditor: View {
    @ObservedObject var sync: CloudSyncController
    @Environment(\.dismiss) var dismiss
    @State private var url = ""
    @State private var user = ""
    @State private var password = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                TextField("https://example.org/dav/Gargantua/", text: $url)
                TextField("ユーザー名", text: $user)
                SecureField("アプリパスワード", text: $password).privacySensitive()
                Text("WebDAV サーバーで作成済みの専用フォルダの URL を入力してください。")
                    .font(.callout).foregroundStyle(.secondary)
                if let error { Text(error).foregroundStyle(.red) }
            }
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .formStyle(.grouped)
            .navigationTitle("WebDAV を追加")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("追加") {
                        if sync.addWebDAV(url, user: user, password: password) { dismiss() }
                        else { error = sync.issue }
                    }.disabled(url.isEmpty || user.isEmpty || password.isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 310)
        #endif
    }
}

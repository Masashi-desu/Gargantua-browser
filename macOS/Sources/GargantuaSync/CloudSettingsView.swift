import GargantuaCore
import SwiftUI
import UniformTypeIdentifiers

public struct CloudSettingsView: View {
    @ObservedObject var sync: CloudSyncController
    let profiles: [BrowserProfile]
    let open: (ProfileID, URL) -> Void
    @Environment(\.scenePhase) private var phase
    @State private var showFolder = false
    @State private var showServer = false
    @State private var showSharingSetup = false
    @State private var pairKey = ""
    @State private var registered = false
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
            keys
            if sync.isSecondaryPC {
                Section("LAN・VPN") {
                    Text("モバイル端末へのファイル共有は管理 PC で設定してください。")
                        .foregroundStyle(.secondary)
                }
            } else {
                DeviceSettings(sync: sync) { showSharingSetup = true }
            }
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
        .task { await sync.refreshPairing() }
        .task(id: sync.enabled && sync.pairing?.waiting == true && phase == .active) {
            guard sync.enabled, sync.pairing?.waiting == true, phase == .active else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                if !sync.isSyncing { sync.synchronize() }
            }
        }
        .onDisappear { pairKey = "" }
        .onChange(of: phase) { _, phase in
            if phase != .active { pairKey = "" }
        }
        .onChange(of: sync.enabled) { _, _ in registered = false; pairKey = "" }
        .fileImporter(isPresented: $showFolder, allowedContentTypes: [.folder]) { result in
            if let url = try? result.get() { sync.addFolder(url) }
        }
        .sheet(isPresented: $showServer) { ServerEditor(sync: sync) }
        .sheet(isPresented: $showSharingSetup) {
            FileSharingSetup(sync: sync, initialKey: pairKey) { pairKey = "" }
        }
        .alert("この登録コードを使いますか？", isPresented: $confirmingPair) {
            Button("この端末を登録") { registerInput() }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("この端末の以前のキーを置き換えます。以前の PC で登録を解除するには、その PC でキーを削除してください。")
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

    private var status: some View {
        Section {
            Toggle(isOn: Binding(get: { sync.enabled }, set: { sync.setEnabled($0) })) {
                Label("クラウド同期", systemImage: "icloud")
            }
            .accessibilityIdentifier("cloud.enabled")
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
            Text("同じ同期先を使い、PC で承認した端末とだけ同期します。同期をオフにしても保存済みのデータは残ります。")
        }
    }

    private var destinations: some View {
        Section("同期先") {
            ForEach(sync.configuration.destinations) { target in
                HStack {
                    Image(systemName: symbol(target.location)).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 3) {
                        if target.location == .iCloud {
                            ICloudDestinationLabel(area: sync.iCloudArea)
                        } else {
                            Text(target.label).lineLimit(2)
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
                    if !sync.configuration.isDefaultDestination {
                        Button("外す", role: .destructive) { removing = target }.buttonStyle(.borderless)
                            .accessibilityLabel("\(target.label) を外す")
                    }
                }
            }
            if !sync.configuration.usesICloud, sync.iCloudArea != nil {
                Button("iCloud を追加", systemImage: "icloud") { sync.addICloud() }
            }
            if sync.needsDestination || (sync.configuration.isDefaultDestination && sync.issue != nil) {
                otherDestinations
            } else {
                DisclosureGroup(sync.configuration.isDefaultDestination ? "別の同期先を使う" : "同期先を追加") {
                    otherDestinations
                }
            }
        }
    }

    @ViewBuilder private var otherDestinations: some View {
        Button("同期フォルダを選択…", systemImage: "folder.badge.plus") { showFolder = true }
            .accessibilityIdentifier("cloud.chooseFolder")
        Button("WebDAV を追加…", systemImage: "server.rack") { showServer = true }
        Text(sync.configuration.isDefaultDestination && !sync.needsDestination
             ? "指定した同期先だけを使います。同期の開始後に別の同期先を追加することもできます。"
             : "iCloud Drive、Dropbox、OneDrive などで、ほかの端末と同じ同期フォルダを選べます。")
            .font(.caption).foregroundStyle(.secondary)
    }

    private func symbol(_ location: Destination.Location) -> String {
        switch location {
        case .iCloud: "icloud"
        case .folder: "folder"
        case .webDAV: "server.rack"
        }
    }

    @ViewBuilder private var keys: some View {
        #if os(macOS)
        if let pairing = sync.pairing, pairing.client == nil, sync.enabled || !pairing.canJoin {
            SyncDeviceSettings(sync: sync, plan: pairing)
        }
        #endif
        if let client = sync.pairing?.client {
            Section("この端末の登録") { ClientStatus(client: client, enabled: sync.enabled) }
        }
        if !sync.enabled && sync.pairing?.canJoin != false {
            Section {
                #if os(iOS)
                SyncKeyScanButton(sync: sync, purpose: .register) { _ in
                    pairKey = ""
                    registered = true
                }
                #endif
                if registered {
                    Label("同じ同期先を確認し、クラウド同期をオンにしてください。", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary).accessibilityIdentifier("cloud.key.registered")
                }
                #if os(macOS)
                DisclosureGroup("別の PC に参加する") {
                    Text("管理する PC の「QRコードを表示」から登録コードを確認してください。")
                        .font(.callout).foregroundStyle(.secondary)
                    registrationInput
                }
                #else
                DisclosureGroup("登録コードを手入力") { registrationInput }
                #endif
            } footer: {
                #if os(macOS)
                if sync.pairing?.client == nil {
                    Text("この Mac で端末を管理するには、クラウド同期をオンにしてください。")
                } else {
                    Text("別の PC に参加するときは、その PC の登録コードを入力してください。")
                }
                #else
                Text("登録には PC が必要です。PC で「クラウド同期」→「QRコードを表示」を選んでください。")
                #endif
            }
        }
    }

    @ViewBuilder private var registrationInput: some View {
        SecureField("PC の登録コード", text: $pairKey)
            .autocorrectionDisabled().privacySensitive()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .onChange(of: pairKey) { _, value in if !value.isEmpty { registered = false } }
        Button("入力したコードで登録") {
            if sync.configuration.keyID != nil { confirmingPair = true }
            else { registerInput() }
        }.disabled(pairKey.isEmpty || sync.changingPairing)
    }

    private func registerInput() {
        Task {
            if await sync.pair(pairKey) {
                pairKey = ""
                registered = true
            }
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

struct ICloudDestinationLabel: View {
    let area: ICloudStorage.Area?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(area?.title ?? "同期先を選択してください")
                .accessibilityIdentifier("cloud.automaticDestination")
            Text(area?.detail ?? "このアプリでは iCloud の専用領域を利用できません。同期フォルダか WebDAV を指定してください。")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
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

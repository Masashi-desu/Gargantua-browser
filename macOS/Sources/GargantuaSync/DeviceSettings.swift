import SwiftUI
#if os(macOS)
import AppKit
#endif

struct DeviceSettings: View {
    @ObservedObject var sync: CloudSyncController
    let showSetup: () -> Void
    private var state: DeviceFiles { sync.devices }

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { state.enabled }, set: { toggle($0) })) {
                Label("外部操作（ファイル・エージェント）", systemImage: "folder.badge.person.crop")
            }
            .disabled(sync.editingDevices || sync.preparingFileSharing)
            .accessibilityIdentifier("devices.enabled")
            if sync.preparingFileSharing {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("同期先と同期キーを確認しています…")
                }
            } else if !sync.enabled {
                Text("スイッチを押すと、端末の確認に必要なクラウド同期を設定できます。")
                    .font(.callout).foregroundStyle(.secondary)
            } else if !state.enabled && sync.isSyncing && sync.configuration.keyID == nil {
                Text("同期キーを準備中です。今オンにすると初回の同期後に共有を開始します。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if state.enabled {
                LabeledContent("外部操作の確認コード") {
                    Text(state.code).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                }
                #if os(macOS)
                if !state.grants.isEmpty {
                    Button("外部操作の許可をすべて取り消す", systemImage: "stop.circle", role: .destructive) {
                        Task { await sync.revokeAllDeviceGrants() }
                    }
                    .disabled(sync.editingDevices)
                    if state.routes.isEmpty {
                        Text("接続待ちです。LAN または VPN に接続して同期してください。").foregroundStyle(.secondary)
                    } else {
                        ForEach(state.routes, id: \.address) { route in
                            LabeledContent(route.network.uppercased(), value: route.address).font(.caption)
                        }
                    }
                }
                let mobilePeers = state.peers.filter { !$0.desktop }
                if mobilePeers.isEmpty {
                    Text("「端末ごとの同期キー」で相手の登録を承認し、両端末で外部操作をオンにします。相手の端末、この Mac の順に「今すぐ同期」を押してください。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                ForEach(mobilePeers) { peer in
                    ShareControls(sync: sync, peer: peer)
                }
                #else
                Text("この端末 → PC の順に「今すぐ同期」を押し、PC に表示されたこの端末のコードを照合します。PC で許可したら、PC → この端末の順に同期して「ほかの端末のファイル」を開きます。")
                    .font(.callout).foregroundStyle(.secondary)
                #endif
            }
            if let issue = sync.deviceIssue, issue != sync.issue { Text(issue).font(.callout).foregroundStyle(.red) }
        } header: {
            Text("LAN・VPN")
        } footer: {
            #if os(macOS)
            if state.enabled {
                Text("相手の確認コードを照合してから許可してください。許可後はこの Mac、相手の端末の順に同期します。「自分の端末」にはファイルと有効なエージェントハーネス の操作を許可します。一時共有はファイルだけで、アプリの終了時に失効します。")
            } else {
                Text("同じ LAN または接続済みの VPN 経由で接続します。この Mac で「自分の端末」に登録するとファイルと有効なエージェントハーネス を操作できます。一時共有はファイルのみです。")
            }
            #else
            Text("同じ LAN または接続済みの VPN を使います。端末名と公開鍵などを暗号化して同期します。PC で「自分の端末」に登録するとファイルと有効なエージェントハーネス を操作できます。一時共有はファイルのみです。")
            #endif
        }
        .task { await sync.refreshDevices() }
    }

    private func toggle(_ enabled: Bool) {
        if !enabled {
            Task { await sync.changeDevices("configure", options: ["enabled": .init(false)]) }
        } else if sync.enabled {
            Task { await sync.startFileSharing() }
        } else {
            showSetup()
        }
    }
}

#if os(macOS)
private struct ShareControls: View {
    @ObservedObject var sync: CloudSyncController
    let peer: DeviceFiles.Peer
    private enum Choice { case trust, read, write }
    @State private var confirm: Choice?
    private var grants: [DeviceFiles.Grant] { sync.devices.grants.filter { $0.peer == peer.id } }
    private var trusted: Bool { grants.contains { $0.trusted } }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(peer.name, systemImage: "iphone").font(.headline).lineLimit(2)
            Text(peer.id).font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
            if !trusted {
                Button("自分の端末として登録…", systemImage: "checkmark.shield") { confirm = .trust }
                    .buttonStyle(.borderedProminent)
                Text("ホーム全体の読み書きと、ゴミ箱への移動ができます。次回の起動時にも有効です。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Menu("一時共有…", systemImage: "folder.badge.plus") {
                Button("フォルダを選択…　読み取りのみ") { choose(writable: false) }
                Button("フォルダを選択…　読み書き") { choose(writable: true) }
                if !trusted {
                    Divider()
                    Button("ホームフォルダ全体…　読み取りのみ") { confirm = .read }
                    Button("ホームフォルダ全体…　読み書き") { confirm = .write }
                }
            }
            .fixedSize()
            ForEach(grants) { grant in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Label(grant.home ? "ホームフォルダ全体" : grant.name,
                              systemImage: grant.trusted ? "checkmark.shield" : (grant.home ? "house" : "folder"))
                        Text(grant.trusted ? "自分の端末 · 読み書きとエージェント · 次回も有効" :
                                (grant.writable ? "一時共有 · 読み書き" : "一時共有 · 読み取りのみ"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(grant.trusted ? "登録を解除" : "許可を取り消す", role: .destructive) {
                        Task { await sync.changeDevices("revoke", options: ["id": .init(grant.id)]) }
                    }
                    .buttonStyle(.borderless)
                }
            }
            if grants.count > 1 {
                Text("個別に取り消しても、ほかの許可に含まれる項目には引き続きアクセスできます。")
                    .font(.callout).foregroundStyle(.secondary)
                Button("この端末のアクセスをすべて解除", role: .destructive) {
                    Task { await sync.changeDevices("forget", options: ["peer": .init(peer.id)]) }
                }
                .buttonStyle(.borderless)
            }
        }
        .disabled(sync.editingDevices)
        .padding(.vertical, 4)
        .alert(confirm == .trust ? "自分の端末として登録しますか？" : "ホームフォルダ全体を共有しますか？",
               isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
               presenting: confirm) { choice in
            Button(choice == .trust ? "ファイルとエージェントを許可" : (choice == .write ? "読み書きを許可" : "読み取りを許可"),
                   role: .destructive) {
                Task { await sync.changeDevices(choice == .trust ? "trust" : "grant", options: [
                    "peer": .init(peer.id), "home": .init(true), "writable": .init(choice != .read),
                    "external": .init(choice == .trust)
                ]) }
            }
            Button("キャンセル", role: .cancel) {}
        } message: { choice in
            let access = choice == .read ? "読み取り・保存" : "読み取り・追加・上書き・名前変更・移動・ゴミ箱への移動"
            let duration = choice == .trust ? "登録を解除するまで再起動後も有効です。" : "一時共有はファイルのみで、Gargantua の終了時に失効します。"
            let agent = choice == .trust ? "\n\nこの Mac で有効なすべてのハーネス（Codex・Grok Build・OpenCode）で、全プロジェクトと会話の閲覧・送信も許可します。各エージェントは自身の権限でコマンドを実行し、共有範囲外のファイルも変更できます。" : ""
            Text("「\(peer.name)」の確認コード \(peer.id) を照合してください。ホーム内の項目の\(access)を許可します。書類・デスクトップ・ダウンロードなどに今後作るファイルも対象です。\(duration)隠し項目、Library、リンク、代表的な鍵ファイルなどは除外しますが、通常の書類の個人情報やパスワードも読めます。\(agent)")
        }
    }

    private func choose(writable: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        let access = writable ? "読み書き（上書き・名前変更・移動・ゴミ箱への移動を含む）" : "読み取りのみ"
        panel.prompt = writable ? "読み書きを許可" : "読み取りを許可"
        panel.message = "「\(peer.name)」(\(peer.id)) に、選択したフォルダと今後追加する項目の\(access)を許可します。Gargantua を終了するまで有効です。"
        panel.begin { result in
            guard result == .OK else { return }
            let urls = panel.urls
            Task { @MainActor in
                for url in urls where url.isFileURL {
                    await sync.changeDevices("grant", options: [
                        "peer": .init(peer.id), "path": .init(url.path), "writable": .init(writable)
                    ])
                }
            }
        }
    }
}
#endif

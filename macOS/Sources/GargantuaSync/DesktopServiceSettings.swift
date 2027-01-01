#if os(macOS)
import AppKit
import Combine
import GargantuaBridge
import GargantuaCore
import SwiftUI

/// Secrets never pass through the customizable settings document. The native
/// parent window owns a short-lived prompt, dismissed on profile/page changes.
@MainActor
public final class DesktopProtectedSheets: ObservableObject {
    struct Prompt: Identifiable {
        let id = UUID()
        let content: AnyView
    }
    @Published var current: Prompt?
    public init() {}
    public func present(_ content: some View) {
        guard current == nil else { return }
        current = Prompt(content: AnyView(content))
    }
    public func close() { current = nil }
}

public struct DesktopProtectedPresenter: ViewModifier {
    @ObservedObject var prompts: DesktopProtectedSheets
    public init(_ prompts: DesktopProtectedSheets) { self.prompts = prompts }
    public func body(content: Content) -> some View {
        content.sheet(item: $prompts.current) { $0.content }
    }
}

@MainActor
public final class DesktopServiceSettings {
    let cloud: CloudSyncController
    let profile: ProfileID
    let prompts: DesktopProtectedSheets
    let notify: @MainActor () -> Void
    var provider: AgentProvider?
    var modelFilter = ""
    var connectionFilter = ""
    var addingConnection = false
    var manager: ProviderManager { cloud.providerManager }
    private var observations: Set<AnyCancellable> = []
    private var jobs: [Task<Void, Never>] = []
    weak var workspace: AgentWorkspace?
    var workspaceObservation: AnyCancellable?

    public init(cloud: CloudSyncController, profile: ProfileID, prompts: DesktopProtectedSheets,
                provider: AgentProvider?, notify: @escaping @MainActor () -> Void) {
        self.cloud = cloud
        self.profile = profile
        self.prompts = prompts
        self.provider = provider
        self.notify = notify
        cloud.objectWillChange.sink { notify() }.store(in: &observations)
        if provider != nil { manager.objectWillChange.sink { notify() }.store(in: &observations) }
    }

    public func stop() {
        for job in jobs { job.cancel() }
        jobs.removeAll()
    }

    public func refresh() {
        stop()
        if provider != nil {
            manager.refresh(profile)
        } else {
            jobs.append(Task { [cloud] in
                await cloud.refreshPairing()
                if !Task.isCancelled { await cloud.refreshDevices() }
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    if NSApp.isActive, cloud.enabled, cloud.pairing?.waiting == true, !cloud.isSyncing {
                        cloud.synchronize()
                    }
                }
            })
        }
    }

    public func syncSettings(_ doc: DesktopSettingsDocument, profiles: [BrowserProfile],
                             open: @escaping @MainActor (ProfileID, URL) async -> Void) {
        let profiles = profiles.filter { !$0.isEphemeral }
        let config = cloud.configuration
        doc.summary = "通常のプロフィールで共有します。プライベート閲覧、Cookie、パスワード、端末の権限は同期しません。"
        doc.group("sync", "この端末", cloud.issue ?? "", icon: "recovery")
        doc.row("クラウド同期", cloud.isSyncing ? "同期中…" : "", controls: [
            doc.toggle("同期を有効にする", cloud.enabled,
                       confirm: cloud.enabled ? "この端末の同期を停止しますか？" : "プロフィールの名前、外観、選択した項目を同期しますか？") { [cloud] in
                cloud.setEnabled($0)
            },
            doc.button("今すぐ同期", enabled: cloud.enabled && !cloud.isSyncing) { [cloud] in cloud.synchronize() }
        ])
        doc.row("端末名", controls: [doc.text("名前を保存", config.deviceName) { [cloud] in cloud.changeName($0) }])
        registration(doc)
        sharing(doc)
        doc.group("destinations", "同期先", cloud.needsDestination ? "同期先を追加してください。" : "", icon: "directory")
        for target in config.destinations {
            var status: [String] = []
            if case let .webDAV(url, _) = target.location { status.append(url.path) }
            if let date = config.completed[target.id] { status.append("前回の同期 \(date.formatted())") }
            if let error = cloud.failures[target.id] { status.append(error) }
            let controls = config.isDefaultDestination ? [] : [
                doc.button("外す", kind: "danger", confirm: "\(target.label) を外しますか？ 同期先にある暗号化ファイルは残ります。") { [cloud] in
                    cloud.remove(target)
                }
            ]
            doc.row(target.label, status.joined(separator: " · "), key: target.id.uuidString, controls: controls)
        }
        var choices: [DesktopSettingsDocument.Control] = []
        if !config.usesICloud, cloud.iCloudArea != nil {
            choices.append(doc.button("iCloud を追加", confirm: "iCloud Drive に同期しますか？") { [cloud] in cloud.addICloud() })
        }
        choices.append(doc.button("フォルダを選択…", kind: "secure") { [cloud] in
            let panel = NSOpenPanel()
            panel.message = "Gargantua の同期フォルダを選択してください。"
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            if panel.runModal() == .OK, let url = panel.url { _ = cloud.addFolder(url) }
        })
        choices.append(doc.button("WebDAV を追加…", kind: "secure") { [prompts, cloud] in
            prompts.present(ServerEditor(sync: cloud))
        })
        doc.row("同期先を追加", controls: choices)
        doc.group("categories", "同期する項目", "プロフィールの名前と外観は常に同期します。")
        for section in SyncSection.allCases {
            let detail = section == .home ? "カスタムホームのHTMLやスクリプトを含む公開用ファイルを送ります。" : ""
            let enabled = config.sections.contains(section)
            doc.row(section.label, detail, controls: [
                doc.toggle(section.label, enabled, confirm: enabled ? nil : "「\(section.label)」を同期しますか？\(detail)") { [cloud] in
                    cloud.select(section, $0)
                }
            ])
        }
        guard cloud.enabled else { return }
        if Set(profiles.map(\.name)).count < profiles.count {
            doc.row("同じ名前のプロフィールがあります", "プロフィールごとに異なる名前を設定すると区別しやすくなります。")
        }
        let kept = profiles.filter { cloud.library.retiredProfiles.contains($0.id) }
        for profile in kept { doc.row(profile.name, "別の端末で削除されました。この端末のデータは保持しています。") }
        if config.sections.contains(.home), cloud.installHome != nil {
            doc.group("homes", "同期したホーム", icon: "newTab")
            if cloud.library.homes.isEmpty { doc.row("同期されたホームはありません") }
            for item in cloud.library.homes {
                let name = profiles.first { $0.id == item.id }?.displayName(in: profiles) ?? "プロフィール"
                let message = "\(name) のホームを「\(item.name)」に変更しますか？ 信頼できる端末のファイルだけを適用してください。権限は引き継ぎません。"
                doc.row(name, "\(item.name) · \(item.count) ファイル", key: item.id.description, controls: [
                    doc.button(item.local ? "再適用" : "確認して適用", confirm: message) { [cloud] in await cloud.apply(item) }
                ])
            }
        }
        if config.sections.contains(.tabs) {
            doc.group("tabs", "ほかの端末のタブ", icon: "browser")
            if cloud.library.groups.isEmpty { doc.row("共有中のタブはありません") }
            for group in cloud.library.groups {
                guard let profile = profiles.first(where: { $0.id == group.profileId }) else { continue }
                for tab in group.tabs {
                    doc.row(tab.title.isEmpty ? tab.url.absoluteString : tab.title,
                            "\(group.deviceName) · \(profile.displayName(in: profiles)) · \(tab.url.host ?? "")",
                            key: tab.url.absoluteString + profile.id.description, controls: [
                        doc.button("新しいタブで開く", kind: "link") { await open(profile.id, tab.url) }
                    ])
                }
            }
        }
    }
}

extension DesktopServiceSettings {
    private func verify(_ title: String, _ text: String, action: String? = nil) -> Bool {
        let prompt = NSAlert()
        prompt.messageText = title
        prompt.informativeText = text
        prompt.addButton(withTitle: action ?? "閉じる")
        if action != nil { prompt.addButton(withTitle: "キャンセル") }
        return prompt.runModal() == .alertFirstButtonReturn
    }

    private func registration(_ doc: DesktopSettingsDocument) {
        doc.group("registration", "端末ごとの同期キー", icon: "profile")
        let available = !cloud.changingPairing
        if let client = cloud.pairing?.client {
            let state = client.stopReason ?? (client.status == .approved ? "承認済み" :
                (client.status == .expired ? "登録の有効期限が切れました" : "管理 PC での承認をお待ちください"))
            doc.row("この端末の登録", state, key: client.code, controls: [
                doc.button("確認コードを表示", kind: "secure") {
                    _ = self.verify("この端末の確認コード", client.code.uppercased())
                }
            ])
        }
        if !cloud.enabled && cloud.pairing?.canJoin != false {
            doc.row("別の PC に参加する", "管理 PC の「QRコードを表示」で登録コードを確認してください。", controls: [
                doc.button("登録コードを入力…", kind: "secure", enabled: available) { [cloud] in
                    let prompt = NSAlert()
                    prompt.messageText = "PC の登録コードを入力してください"
                    prompt.informativeText = cloud.configuration.keyID == nil ? "登録後、同じ同期先を指定して同期をオンにしてください。" :
                        "以前のキーを置き換えます。以前の PC で登録を解除するには、その PC でキーを削除してください。"
                    let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
                    prompt.accessoryView = field
                    prompt.window.initialFirstResponder = field
                    prompt.addButton(withTitle: "登録")
                    prompt.addButton(withTitle: "キャンセル")
                    defer { field.stringValue = "" }
                    guard prompt.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty, !cloud.enabled else { return }
                    _ = await cloud.pair(field.stringValue)
                }
            ])
        }
        guard let plan = cloud.pairing, plan.client == nil, cloud.enabled || !plan.canJoin else { return }
        if let device = plan.pending {
            doc.row(device.name, "登録申請があります。確認コードを照合してください。", key: device.id + device.code, controls: [
                doc.button("確認して承認…", kind: "secure", enabled: available) { [cloud] in
                    let warning = device.replacing == nil ? "" : "\n以前のキーと外部操作の許可を取り消して再登録します。"
                    let message = "「\(device.name)」の確認コードが \(device.code.uppercased()) と一致することを確認してください。\(warning)"
                    if self.verify("同期を承認しますか？", message, action: "承認"),
                       cloud.pairing?.pending?.id == device.id, cloud.pairing?.pending?.code == device.code {
                        await cloud.managePairing("approve", device: device)
                    }
                },
                doc.button("拒否", kind: "danger", enabled: available, confirm: "「\(device.name)」の登録を拒否しますか？") { [cloud] in
                    await cloud.managePairing("cancel", device: device)
                }
            ])
        } else {
            var actions = [doc.button("QRコードを表示", kind: "secure", enabled: cloud.enabled && available) { [prompts, cloud] in
                prompts.present(SyncKeyQRSheet(sync: cloud))
            }]
            if plan.expires != nil {
                actions.append(doc.button("登録コードを無効にする", kind: "danger", enabled: available) { [cloud] in
                    await cloud.managePairing("cancel")
                })
            }
            let detail = plan.expires.map { "有効期限 \(Date(timeIntervalSince1970: $0).formatted())" } ?? ""
            doc.row("端末を登録", detail, controls: actions)
        }
        for device in plan.devices {
            let message = "「\(device.name)」との同期と外部操作を停止します。取得済みのデータは相手に残ります。再登録には新しいQRコードが必要です。"
            doc.row(device.name, key: device.id + device.code, controls: [
                doc.button("確認コードを表示", kind: "secure") { _ = self.verify(device.name, device.code.uppercased()) },
                doc.button("キーを削除", kind: "danger", enabled: available, confirm: message) { [cloud] in
                    await cloud.managePairing("revoke", device: device)
                }
            ])
        }
    }

    private func sharing(_ doc: DesktopSettingsDocument) {
        let state = cloud.devices
        doc.group("devices", "LAN・VPN での外部操作", cloud.deviceIssue ?? "", icon: "directory")
        if cloud.isSecondaryPC {
            doc.row("モバイル端末へのファイル共有は管理 PC で設定してください。")
            return
        }
        let available = !cloud.editingDevices && !cloud.preparingFileSharing
        doc.row("外部操作", cloud.preparingFileSharing ? "準備中…" : "相手の端末を登録してから共有範囲を選びます。", controls: [
            doc.toggle("外部操作を有効にする", state.enabled, enabled: available,
                       confirm: state.enabled ? "外部操作を停止しますか？" : "LAN・VPN での外部操作を設定しますか？") { [cloud, prompts] enabled in
                if !enabled {
                    await cloud.changeDevices("configure", options: ["enabled": .init(false)])
                } else if cloud.enabled {
                    await cloud.startFileSharing()
                } else {
                    prompts.present(FileSharingSetup(sync: cloud, initialKey: "") {})
                }
            }
        ])
        guard state.enabled else { return }
        var actions = [doc.button("確認コードを表示", kind: "secure") {
            _ = self.verify("外部操作の確認コード", state.code)
        }]
        if !state.grants.isEmpty {
            actions.append(doc.button("許可をすべて取り消す", kind: "danger", enabled: available,
                                      confirm: "すべての端末からの外部操作の許可を取り消しますか？") { [cloud] in
                await cloud.revokeAllDeviceGrants()
            })
        }
        let routes = state.routes.map { "\($0.network.uppercased()) · \($0.address)" }
        doc.row("この端末", routes.isEmpty ? "接続待ち" : routes.joined(separator: "\n"), controls: actions)
        let peers = state.peers.filter { !$0.desktop }
        if peers.isEmpty { doc.row("端末を登録し、相手の端末、この Mac の順に同期してください。") }
        for peer in peers {
            let grants = state.grants.filter { $0.peer == peer.id }
            let trusted = grants.contains { $0.trusted }
            doc.group("peer", peer.name, peer.connections, icon: "profile")
            var controls: [DesktopSettingsDocument.Control] = []
            if !trusted {
                controls.append(doc.button("自分の端末として登録…", kind: "secure", enabled: available) {
                    await self.shareHome(peer, writable: true, trust: true)
                })
            } else {
                controls.append(doc.button("登録を解除", kind: "danger", enabled: available,
                                           confirm: "\(peer.name) の外部操作の登録を解除しますか？") { [cloud] in
                    await cloud.changeDevices("forget", options: ["peer": .init(peer.id)])
                })
            }
            doc.row("外部操作の許可", key: peer.id, controls: controls)
            for writable in [false, true] {
                var actions = [doc.button("フォルダを選択…", kind: "secure", enabled: available) {
                    await self.shareFolder(peer, writable: writable)
                }]
                if !trusted {
                    actions.append(doc.button("ホームフォルダ全体…", kind: "secure", enabled: available) {
                        await self.shareHome(peer, writable: writable, trust: false)
                    })
                }
                doc.row(writable ? "一時共有 · 読み書き" : "一時共有 · 読み取りのみ", key: peer.id, controls: actions)
            }
            for grant in grants {
                let label = grant.home ? "ホームフォルダ全体" : grant.name
                doc.row(label, grant.writable ? "読み書き" : "読み取りのみ", key: grant.id.uuidString, controls: [
                    doc.button("取り消す", kind: "danger", enabled: available,
                               confirm: "\(peer.name) への「\(label)」の共有を取り消しますか？") { [cloud] in
                        await cloud.changeDevices("revoke", options: ["id": .init(grant.id)])
                    }
                ])
            }
        }
    }

    private func shareHome(_ peer: DeviceFiles.Peer, writable: Bool, trust: Bool) async {
        let access = writable ? "読み取り・追加・上書き・名前変更・移動・ゴミ箱への移動" : "読み取り・保存"
        let warning = trust ?
            "登録解除まで再起動後も有効です。有効なすべてのハーネスで全プロジェクトと会話の閲覧・送信も許可します。エージェントはコマンドの実行や共有範囲外のファイルの変更ができます。" :
            "一時共有はファイルのみで、Gargantua の終了時に失効します。"
        let message = "「\(peer.name)」の確認コード \(peer.id) を照合してください。ホームフォルダ全体で今後作成する項目を含む\(access)を許可します。書類の個人情報も読めます。\n\n\(warning)"
        guard verify("ホームフォルダ全体を共有しますか？", message, action: trust ? "ファイルとエージェントを許可" : "共有する") else { return }
        await cloud.changeDevices(trust ? "trust" : "grant", options: [
            "peer": .init(peer.id), "home": .init(true), "writable": .init(writable), "external": .init(trust)
        ])
    }

    private func shareFolder(_ peer: DeviceFiles.Peer, writable: Bool) async {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        let access = writable ? "読み書き（上書き・名前変更・移動・ゴミ箱への移動を含む）" : "読み取りのみ"
        panel.prompt = writable ? "読み書きを許可" : "読み取りを許可"
        panel.message = "「\(peer.name)」(\(peer.id)) に、選択したフォルダと今後追加する項目の\(access)を許可します。Gargantua を終了するまで有効です。"
        guard panel.runModal() == .OK else { return }
        for url in panel.urls where url.isFileURL {
            await cloud.changeDevices("grant", options: [
                "peer": .init(peer.id), "path": .init(url.path), "writable": .init(writable)
            ])
        }
    }
}
#endif

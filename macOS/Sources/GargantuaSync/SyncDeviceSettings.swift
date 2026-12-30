import SwiftUI

private struct VerificationCode: View {
    let value: String

    var body: some View {
        let digits = Array(value.uppercased())
        let groups = stride(from: 0, to: digits.count, by: 4).map { String(digits[$0..<min($0 + 4, digits.count)]) }
        Text(verbatim: groups.joined(separator: " "))
            .font(.system(.body, design: .monospaced).weight(.medium))
            .accessibilityLabel("確認コード " + digits.map { String($0) }.joined(separator: " "))
    }
}

struct ClientStatus: View {
    let client: SyncPairing.Client
    let enabled: Bool

    var body: some View {
        if let reason = client.stopReason {
            Label(reason, systemImage: "key.slash")
        } else if client.status == .approved {
            Label("この端末は PC で承認済みです。", systemImage: "checkmark.circle")
            VerificationCode(value: client.code)
        } else if client.status == .expired {
            Label("登録の有効期限が切れました。同期をオフにして新しい QRコードを読み取ってください。", systemImage: "clock")
        } else {
            Label(enabled ? "PC の承認待ち" : "同期をオンにして PC に登録を申請", systemImage: "desktopcomputer")
            VerificationCode(value: client.code).accessibilityIdentifier("cloud.registration.code")
            Text("同じ同期先を使い、PC の「クラウド同期」で確認コードが一致したら承認してください。承認前に閲覧データは送信されません。")
                .font(.callout).foregroundStyle(.secondary)
        }
    }
}

#if os(macOS)
struct SyncDeviceSettings: View {
    @ObservedObject var sync: CloudSyncController
    let plan: SyncPairing
    @State private var approve: SyncPairing.Device?
    @State private var remove: SyncPairing.Device?
    @State private var showQR = false

    var body: some View {
        Section {
            if let pending = plan.pending {
                Label("「\(pending.name)」からの登録申請", systemImage: "person.badge.clock")
                VerificationCode(value: pending.code)
                HStack {
                    Button("確認コードを照合して承認") { approve = pending }
                        .accessibilityIdentifier("cloud.registration.approve")
                    Button("拒否", role: .destructive) {
                        Task { await sync.managePairing("cancel", device: pending) }
                    }
                }
            } else {
                Button("QRコードを表示", systemImage: "qrcode") { showQR = true }
                    .disabled(!sync.enabled)
                    .accessibilityIdentifier("cloud.qr.show")
                if let expires = plan.expires {
                    LabeledContent("登録申請を待っています") { Text(Date(timeIntervalSince1970: expires), style: .timer) }
                    Button("登録コードを無効にする") { Task { await sync.managePairing("cancel") } }
                }
            }
            ForEach(plan.devices) { device in
                HStack {
                    VStack(alignment: .leading) {
                        Text(verbatim: device.name)
                        VerificationCode(value: device.code).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("キーを削除", role: .destructive) { remove = device }
                        .accessibilityLabel("\(device.name) のキーを削除")
                        .accessibilityIdentifier("cloud.registration.revoke")
                }
            }
            if plan.devices.isEmpty && plan.pending == nil && plan.expires == nil {
                Text("登録済みの端末はありません。").foregroundStyle(.secondary)
            }
        } header: {
            Text("端末ごとの同期キー")
        } footer: {
            Text(sync.enabled
                 ? "1 台ずつ QRコードで登録します。キーを削除すると、その端末との同期とファイル共有がすぐに止まります。"
                 : "端末を追加するときは、クラウド同期をオンにしてください。キーの削除はオフでもできます。")
        }
        .disabled(sync.changingPairing)
        .sheet(isPresented: $showQR) { SyncKeyQRSheet(sync: sync) }
        .alert("この端末の同期を承認しますか？", isPresented: present($approve), presenting: approve) { device in
            Button("承認") { Task { await sync.managePairing("approve", device: device) } }
            Button("キャンセル", role: .cancel) {}
        } message: { device in
            let warning = device.replacing != nil ? "\n\nこの端末の以前のキーとファイル共有の許可を取り消して再登録します。" : ""
            Text("「\(device.name)」の確認コードが \(device.code.uppercased()) と一致することを確認してください。\(warning)")
        }
        .alert("同期キーを削除しますか？", isPresented: present($remove), presenting: remove) { device in
            Button("キーを削除", role: .destructive) { Task { await sync.managePairing("revoke", device: device) } }
            Button("キャンセル", role: .cancel) {}
        } message: { device in
            Text("「\(device.name)」との同期とファイル共有をこの PC ですぐに停止します。取得済みのデータは相手に残ります。再登録には新しい QRコードが必要です。")
        }
    }

    private func present(_ value: Binding<SyncPairing.Device?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }
}
#endif

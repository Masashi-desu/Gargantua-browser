#if os(macOS)
import SwiftUI

/// The PC core supplies a 37 × 37 QR with a white border of four modules.
/// Render at integer scale, without interpolation, color inversion or a file.
struct SyncKeyQR: Decodable, Sendable {
    let modules: String
    let code: String
    let expires: TimeInterval

    func image() throws -> CGImage {
        let side = 45
        let bits = modules.utf8
        guard bits.count == side * side, bits.allSatisfy({ $0 == 48 || $0 == 49 }) else {
            throw SyncError.invalidFile
        }
        let data = Data(bits.map { $0 == 49 ? 0 : 255 })
        guard let source = CGDataProvider(data: data as CFData),
              let image = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 8,
                                  bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                  provider: source, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw SyncError.invalidFile }
        return image
    }
}

struct SyncKeyQRSheet: View {
    @ObservedObject var sync: CloudSyncController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var image: CGImage?
    @State private var registration: SyncKeyQR?
    @State private var failed = false

    var body: some View {
        VStack(spacing: 16) {
            Text("端末登録用のQRコード").font(.title2.bold())
            Text("モバイルの Gargantua で「クラウド同期」を開き、\n「QRコードを読み取る」を選んでください。")
                .multilineTextAlignment(.center)
            Group {
                if let image, phase == .active {
                    Image(decorative: image, scale: 1).interpolation(.none).resizable()
                        .accessibilityElement().accessibilityLabel("端末登録用のQRコード")
                        .accessibilityIdentifier("cloud.qr.code")
                        .privacySensitive()
                } else if failed {
                    Text("QRコードを表示できません。クラウド同期の設定を確認してください。")
                        .foregroundStyle(.red)
                } else {
                    ProgressView()
                }
            }
            .frame(width: 270, height: 270)
            if let registration, phase == .active {
                Text("登録は 1 台のみ · 有効期限 \(Date(timeIntervalSince1970: registration.expires), style: .time)")
                DisclosureGroup("カメラを使わずに入力する") {
                    Text(verbatim: registration.code).font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled).privacySensitive().fixedSize(horizontal: false, vertical: true)
                }
            }
            Label("申請が届いたら確認コードを照合してください。画面は60秒後に閉じます。", systemImage: "lock")
                .foregroundStyle(.secondary).font(.callout)
            Button("閉じる") { close() }.keyboardShortcut(.cancelAction)
        }
        .padding(24)
        .frame(width: 416)
        .task {
            do {
                let code = try await sync.keyQR()
                try Task.checkCancellation()
                image = try code.image()
                registration = code
                try await Task.sleep(for: .seconds(max(0, min(60, code.expires - Date().timeIntervalSince1970))))
                close()
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .onChange(of: phase) { _, state in if state != .active { close() } }
        .onChange(of: sync.configuration.keyID) { _, _ in close() }
        .onChange(of: sync.pairing?.pending?.id) { _, pending in if pending != nil { close() } }
        .onDisappear { image = nil; registration = nil }
    }

    private func close() {
        image = nil
        dismiss()
    }
}
#endif

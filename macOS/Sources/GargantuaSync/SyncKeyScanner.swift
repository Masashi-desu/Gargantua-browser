#if os(iOS)
import AVFoundation
import SwiftUI

struct SyncKeyScanButton: View {
    enum Purpose { case register, fileSharing }
    @ObservedObject var sync: CloudSyncController
    let purpose: Purpose
    let completion: (String) -> Void
    @State private var scanning = false

    var body: some View {
        Button("QRコードを読み取る", systemImage: "qrcode.viewfinder") { scanning = true }
            .accessibilityIdentifier("cloud.qr.scan")
            .sheet(isPresented: $scanning) {
                SyncKeyScanner(sync: sync, purpose: purpose, completion: completion)
            }
    }
}

private struct SyncKeyScanner: View {
    enum Step { case starting, camera, checking, confirm, invalid, denied, unavailable, failed }
    @ObservedObject var sync: CloudSyncController
    let purpose: SyncKeyScanButton.Purpose
    let completion: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var step = Step.starting
    @State private var device: AVCaptureDevice?
    @State private var candidate = ""
    @State private var saving = false

    var body: some View {
        NavigationStack {
            Group {
                switch step {
                case .starting, .checking:
                    ProgressView(step == .starting ? "カメラを準備中…" : "登録コードを確認中…")
                case .camera:
                    if let device, phase == .active {
                        ZStack(alignment: .bottom) {
                            SyncKeyCamera(device: device, onRead: check, onFailure: { step = .unavailable })
                            Text("PC の Gargantua で「クラウド同期」→「QRコードを表示」を選び、コード全体を映してください。")
                                .font(.callout).foregroundStyle(.white).multilineTextAlignment(.center)
                                .padding().background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 14))
                                .padding()
                        }
                    }
                case .confirm:
                    confirmation
                case .invalid:
                    ContentUnavailableView {
                        Label("登録コードを確認できません", systemImage: "qrcode")
                    } description: {
                        Text("PC の Gargantua で表示した QRコードを 1 つだけ映してください。")
                    } actions: {
                        Button("もう一度読み取る") { step = .camera }.buttonStyle(.borderedProminent)
                    }
                case .denied, .unavailable, .failed:
                    ContentUnavailableView {
                        Label(step == .failed ? "登録できませんでした" : "カメラを使用できません", systemImage: "exclamationmark.circle")
                    } description: {
                        Text(failureMessage)
                    } actions: {
                        Button("閉じる") { dismiss() }
                    }
                }
            }
            .navigationTitle("QRコードを読み取る")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }.disabled(saving)
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .task { await start() }
        .onChange(of: phase) { _, value in
            if value == .background { candidate = ""; dismiss() }
        }
        .onChange(of: sync.enabled) { _, enabled in if enabled { dismiss() } }
        .onChange(of: sync.configuration.keyID) { _, _ in if !saving { dismiss() } }
        .onDisappear { candidate = "" }
    }

    private var failureMessage: String {
        if step == .failed { return sync.issue ?? "クラウド同期の設定を確認してください。" }
        if step == .denied {
            return "「設定」で Gargantua のカメラへのアクセスを許可するか、PC の登録コードを手入力してください。"
        }
        return "カメラの状態を確認するか、PC の登録コードを手入力してください。"
    }

    private var confirmation: some View {
        ContentUnavailableView {
            Label("登録コードを読み取りました", systemImage: "checkmark.circle")
        } description: {
            Text("ご自身の PC に表示したコードであることを確認してください。")
            if sync.configuration.keyID != nil {
                Text("登録すると、以前の同期キーはこの端末から削除されます。以前の登録を解除するには PC でキーを削除してください。")
            }
            Text(purpose == .register
                 ? "同じ同期先で同期をオンにし、PC で確認コードを照合して承認してください。"
                 : "「同期と共有をオンにする」を押すまで登録されません。")
        } actions: {
            Button(purpose == .register ? "この端末を登録" : "このコードを使う") { accept() }
                .buttonStyle(.borderedProminent).disabled(saving)
                .accessibilityIdentifier("cloud.qr.accept")
        }
    }

    private func start() async {
        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(for: .video) else { step = .unavailable; return }
        let allowed = await AVCaptureDevice.requestAccess(for: .video)
        guard !Task.isCancelled else { return }
        device = camera
        step = allowed ? .camera : .denied
    }

    private func check(_ value: String) {
        guard step == .camera, phase == .active else { return }
        step = .checking
        Task {
            do {
                try await sync.validateScannedKey(value)
                guard phase == .active, !sync.enabled else { dismiss(); return }
                candidate = value
                step = .confirm
            } catch { step = .invalid }
        }
    }

    private func accept() {
        guard step == .confirm, !candidate.isEmpty, phase == .active, !sync.enabled, !saving else { return }
        saving = true
        let value = candidate
        candidate = ""
        Task {
            defer { saving = false }
            if purpose == .register, !(await sync.pair(value)) { step = .failed; return }
            completion(value)
            dismiss()
        }
    }
}
#endif

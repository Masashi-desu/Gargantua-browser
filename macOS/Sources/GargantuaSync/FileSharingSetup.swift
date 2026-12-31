import SwiftUI
import UniformTypeIdentifiers

/// A local draft. Dismissing the sheet or the folder picker never opts
/// the browser into sync, and picking a sync folder grants no file access.
struct FileSharingSetup: View {
    @ObservedObject var sync: CloudSyncController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var picking = false
    @State private var folder: URL?
    @State private var key: String
    @State private var submitting = false
    @State private var issue: String?
    private let didStart: () -> Void

    init(sync: CloudSyncController, initialKey: String, didStart: @escaping () -> Void) {
        self.sync = sync
        self.didStart = didStart
        _key = State(initialValue: initialKey)
    }

    private var enterKey: Bool {
        #if os(iOS)
        sync.needsRegistration
        #else
        false
        #endif
    }
    private var folderButton: String {
        if folder != nil { return "同期フォルダを変更…" }
        return sync.needsDestination ? "同期フォルダを選択…" : "別の同期フォルダを使う…"
    }
    private var ready: Bool {
        !submitting && !sync.enabled && !sync.isSecondaryPC && (!sync.needsDestination || folder != nil)
            && (!enterKey || !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var body: some View {
        VStack(spacing: 0) {
            Label("外部操作を設定", systemImage: "folder.badge.person.crop")
                .font(.title2.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20).padding(.top, 20)
            Form {
                destination
                credentials
                Section {
                    let items = SyncSection.allCases.filter { sync.configuration.sections.contains($0) }
                    Text((["通常のプロフィール名と外観"] + items.map(\.label)).joined(separator: "、"))
                        .fixedSize(horizontal: false, vertical: true)
                } header: {
                    Text("クラウド同期の対象")
                } footer: {
                    Text("ファイルとエージェントの操作を許可するか、ファイルだけを一時共有するかは、端末の確認後に PC で選びます。")
                }
            }
            .formStyle(.grouped)
            .disabled(submitting)
            Divider()
            if let issue {
                Text(issue).font(.callout).foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal).padding(.top, 8)
            }
            HStack {
                Button("キャンセル") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if submitting { ProgressView().controlSize(.small) }
                Button("同期と共有をオンにする") { start() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!ready)
                    .accessibilityIdentifier("devices.start")
            }
            .disabled(submitting)
            .padding()
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 540, minHeight: 510, idealHeight: 610)
        #endif
        .interactiveDismissDisabled(submitting)
        .onChange(of: phase) { _, state in if state == .background { key = "" } }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            do {
                folder = try result.get()
                issue = nil
            } catch let error as CocoaError where error.code == .userCancelled {
                return
            } catch { issue = SyncError.folder.localizedDescription }
        }
    }

    private var destination: some View {
        Section {
            if let folder {
                Label(folder.lastPathComponent, systemImage: "folder")
                if sync.configuration.isDefaultDestination, sync.iCloudArea != nil {
                    Button("自動設定に戻す", systemImage: "icloud") {
                        self.folder = nil
                    }
                }
            } else if !sync.needsDestination {
                ForEach(sync.configuration.destinations) { target in
                    if target.location == .iCloud {
                        Label { ICloudDestinationLabel(area: sync.iCloudArea) } icon: { Image(systemName: "icloud") }
                    } else {
                        Label(target.label, systemImage: "folder")
                    }
                }
            }
            if sync.needsDestination || sync.configuration.isDefaultDestination {
                Button(folderButton, systemImage: "folder.badge.plus") { picking = true }
                    .accessibilityIdentifier("devices.chooseFolder")
            }
        } header: {
            Text("同期先")
        } footer: {
            if folder != nil || sync.needsDestination || !sync.configuration.usesICloud {
                Text("両方の端末で同じ同期先を使います。ファイルの共有範囲はここでは設定しません。")
            }
            #if os(iOS)
            if folder == nil && sync.configuration.isDefaultDestination {
                Text("Mac で同期フォルダを指定した場合は、同じフォルダを選びます。")
            }
            #endif
        }
    }

    private var credentials: some View {
        Section("端末の登録") {
            if !sync.needsRegistration {
                Text("この端末に保存した登録情報を使います。")
            } else {
                #if os(iOS)
                SyncKeyScanButton(sync: sync, purpose: .fileSharing) { value in
                    key = value
                    issue = nil
                }
                SecureField("PC の登録コード", text: $key)
                    .autocorrectionDisabled().privacySensitive()
                    .textInputAutocapitalization(.never)
                Text("PC の「クラウド同期」で QRコードを表示し、登録後に両端末の確認コードを照合してください。")
                    .font(.callout).foregroundStyle(.secondary)
                #else
                Text("この Mac で端末を管理します。同期をオンにした後で、端末ごとに QRコードを発行できます。")
                    .font(.callout).foregroundStyle(.secondary)
                #endif
            }
        }
    }

    private func start() {
        guard ready else { return }
        submitting = true
        issue = nil
        Task { @MainActor in
            defer { submitting = false }
            if enterKey, !(await sync.pair(key)) {
                issue = sync.issue
                return
            }
            if let folder, !sync.addFolder(folder) {
                issue = sync.issue
                return
            }
            key = ""
            didStart()
            dismiss()
            await sync.startFileSharing(enableSync: true)
        }
    }
}

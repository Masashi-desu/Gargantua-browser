import Foundation
import GargantuaSync
import SwiftUI
import UIKit

private extension DeviceFiles.Item {
    var destinationID: Data { Data(name.utf8) }
}

struct DeviceItemRequest: Identifiable {
    enum Kind: String {
        case rename = "名前を変更"
        case move = "移動"
        case copy = "コピー"
        case save = "端末に保存"
        case trash = "ゴミ箱に移動"
    }
    let id = UUID()
    let kind: Kind
    let revision: UUID
    let parts: [String]
    let version: String?
    let directory: Bool
    let current: Bool
    var name: String { parts.last ?? "" }

    static func validName(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !value.hasPrefix(".")
            && !value.hasSuffix(".") && !value.hasSuffix(" ") && value.utf8.count <= 768
            && value.rangeOfCharacter(from: .controlCharacters.union(CharacterSet(charactersIn: "/\\:"))) == nil
    }

    var copyName: String {
        let suffix = directory ? "" : (name as NSString).pathExtension
        return suffix.isEmpty ? name + " のコピー" : String(name.dropLast(suffix.count + 1)) + " のコピー." + suffix
    }
}

/// The list's long-press menu and the footer act on the same immutable item.
struct DeviceItemActions: View {
    let state: MobileFiles
    let url: URL
    let directory: Bool
    var version: String?
    @Binding var request: DeviceItemRequest?

    var body: some View {
        if let device = state.folder.device, let current = state.browser.url,
           url.pathComponents.starts(with: device.root.pathComponents), url.path != device.root.path,
           url.path == current.path || url.deletingLastPathComponent().path == current.path {
            let opened = url.path == current.path
            let stamp = opened ? (state.deviceVersion ?? state.preview?.version) : version
            let select: (DeviceItemRequest.Kind) -> Void = { kind in
                request = .init(kind: kind, revision: state.browser.revision,
                                parts: Array(url.pathComponents.dropFirst(device.root.pathComponents.count)),
                                version: stamp, directory: directory, current: opened)
            }
            Section {
                Button("端末に保存…", systemImage: "square.and.arrow.down") { select(.save) }
                if stamp != nil {
                    Button("コピー…", systemImage: "doc.on.doc") { select(.copy) }
                    if device.writable {
                        Button("移動…", systemImage: "folder") { select(.move) }
                        Button("名前を変更…", systemImage: "pencil") { select(.rename) }
                        Button("PC のゴミ箱に移動…", systemImage: "trash", role: .destructive) { select(.trash) }
                    }
                }
            }
        }
    }
}

/// Folder selection stays inside this PC's current grants and is independent
/// of the browser's tab history. The host checks both grants again on commit.
struct DeviceDestination: View {
    let request: DeviceItemRequest
    let device: DeviceFolder
    let cloud: CloudSyncController
    let busy: Bool
    @Binding var issue: String?
    let cancel: () -> Void
    let commit: (DeviceFiles.Change) -> Void

    struct Location: Equatable {
        var share: UUID?
        var label = ""
        var parts = [String]()

        static func == (lhs: Location, rhs: Location) -> Bool {
            lhs.share == rhs.share && lhs.parts.elementsEqual(rhs.parts) { $0.utf8.elementsEqual($1.utf8) }
        }
    }
    @State private var location = Location()
    @State private var loaded: Location?
    @State private var items = [DeviceFiles.Item]()
    @State private var name = ""
    @State private var edited = false
    @State private var loadError: String?
    @State private var retry = UUID()

    private var source: Location {
        .init(share: device.id, label: device.name, parts: Array(request.parts.dropLast()))
    }
    private var renaming: Bool { request.kind == .rename }
    private var ready: Bool {
        if !DeviceItemRequest.validName(name) || busy { return false }
        if renaming { return name != request.name }
        return loaded == location && location.share != nil && (location != source || name != request.name)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(request.directory ? "フォルダ名" : "ファイル名", text: Binding(
                        get: { name }, set: { edited = true; name = $0; issue = nil }
                    )).autocorrectionDisabled().textInputAutocapitalization(.never)
                } header: {
                    Text(verbatim: device.computer + " / " + request.name).textCase(nil)
                } footer: {
                    if !name.isEmpty, !DeviceItemRequest.validName(name) {
                        Text("この名前は使用できません。先頭のドットやパスの区切り文字などを取り除いてください。")
                    } else if request.directory && request.kind == .copy {
                        Text("共有で表示できるファイルとフォルダをコピーします。")
                    }
                }
                if let issue { Text(issue).foregroundStyle(.red) }
                if busy { ProgressView("PC で処理中…") }
                if !renaming { destination }
            }
            .disabled(busy)
            .navigationTitle(renaming ? "名前を変更" : request.kind.rawValue + "先を選択")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル", action: cancel) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(renaming ? "変更" : request.kind.rawValue) { submit() }.disabled(!ready)
                }
            }
            .interactiveDismissDisabled(busy)
            .onAppear {
                if name.isEmpty && !edited {
                    location = device.writable ? source : Location()
                    suggestName()
                }
            }
            .task(id: location) { if !renaming { await load(location) } }
            .task(id: retry) { if !renaming && loadError != nil { await load(location) } }
        }
        .presentationDetents(renaming ? [.medium] : [.large])
    }

    private var destination: some View {
        Section {
            if location.share != nil {
                Button("上の階層へ", systemImage: "arrow.up") {
                    var parent = location
                    if parent.parts.isEmpty { parent = Location() } else { parent.parts.removeLast() }
                    navigate(parent)
                }
            }
            if let loadError {
                Text(loadError).foregroundStyle(.red)
                Button("再読み込み") { retry = UUID() }
            } else if loaded != location {
                ProgressView("読み込み中…")
            } else if items.isEmpty {
                Text(location.share == nil ? "この PC に書き込み可能な共有フォルダがありません。" : "下位フォルダはありません。")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(items, id: \.destinationID) { row in
                    let next = row.share.map { Location(share: $0, label: row.name) }
                        ?? Location(share: location.share, label: location.label, parts: location.parts + [row.name])
                    Button { navigate(next) } label: {
                        HStack {
                            Label(row.name, systemImage: "folder")
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                        }.contentShape(Rectangle())
                    }
                    .disabled(request.directory && next.share == device.id &&
                              next.parts.starts(with: request.parts, by: { $0.utf8.elementsEqual($1.utf8) }))
                }
            }
        } header: {
            Text(verbatim: location.share == nil ? "書き込み可能な共有フォルダ"
                 : ([location.label] + location.parts).joined(separator: " / ")).textCase(nil)
        }
    }

    private func suggestName() {
        if !edited { name = request.kind == .copy && location == source ? request.copyName : request.name }
    }

    private func navigate(_ next: Location) {
        issue = nil
        loadError = nil
        location = next
        suggestName()
    }

    private func load(_ place: Location) async {
        loaded = nil
        loadError = nil
        do {
            let response = try await cloud.fetchDevice(device.peer, share: place.share, parts: place.parts)
            guard !Task.isCancelled, place == location else { return }
            guard case let .directory(rows) = response.content else { throw ShellIssue.noTarget }
            items = rows.filter { $0.directory && (place.share != nil || $0.writable == true) }
            loaded = place
        } catch {
            if !Task.isCancelled && place == location { loadError = error.localizedDescription }
        }
    }

    private func submit() {
        guard ready else { return }
        if renaming { commit(.rename(name)) }
        else if let share = location.share {
            let parts = location.parts + [name]
            commit(request.kind == .move ? .move(share: share, parts: parts) : .copy(share: share, parts: parts))
        }
    }
}

struct DeviceExport: UIViewControllerRepresentable, Identifiable {
    let id = UUID()
    let download: DeviceFiles.Download
    let finish: () -> Void

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: DeviceExport
        init(_ parent: DeviceExport) { self.parent = parent }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { parent.finish() }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { parent.finish() }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [download.url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}

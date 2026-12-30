import Foundation
import GargantuaFiles
import GargantuaSync
import SwiftUI
import UniformTypeIdentifiers

/// This menu is part of the breadcrumb footer, and is scoped to one revision
/// of a remote tab. A picker result must never write into a different tab.
struct DeviceCommands: View {
    @ObservedObject var store: BrowserStore
    let device: DeviceFolder
    let state: MobileFiles
    let url: URL
    @Binding var request: DeviceItemRequest?
    @State private var organizing: DeviceItemRequest?
    @State private var recycling: DeviceItemRequest?
    @State private var exported: DeviceFiles.Download?
    @State private var picking = false
    @State private var replacement: URL?
    @State private var draft: Draft?
    @State private var name = ""
    @State private var text = ""
    @State private var progress: DeviceProgress?
    @State private var transfer: Task<Void, Never>?
    @State private var issue: String?

    private enum Draft: String, Identifiable {
        case folder = "新規フォルダ"
        case text = "新規テキスト"
        case edit = "テキストを編集"
        var id: String { rawValue }
    }

    var body: some View {
        Group {
            if transfer != nil {
                Button { transfer?.cancel() } label: {
                    HStack(spacing: 6) {
                        if let progress {
                            Text(progress.fraction, format: .percent.precision(.fractionLength(0)))
                                .font(.caption.monospacedDigit())
                        } else { ProgressView().controlSize(.small) }
                        Image(systemName: "stop.circle")
                    }.frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("操作をキャンセル")
            } else {
                Menu {
                    if let copy = state.preview {
                        ShareLink(item: copy.url) { Label("共有・ほかのアプリで開く", systemImage: "square.and.arrow.up") }
                        if device.writable {
                            if case let .file(.text(content)) = state.browser.content {
                                Button(state.textPage == nil ? "テキストを編集" : "このページを編集", systemImage: "square.and.pencil") {
                                    present(.edit, content: content)
                                }
                            }
                            Button("ファイルを置き換える…", systemImage: "arrow.triangle.2.circlepath") { picking = true }
                        }
                    } else if device.writable {
                        Button("ファイルを追加…", systemImage: "doc.badge.plus") { picking = true }
                        Button("新規フォルダ", systemImage: "folder.badge.plus") { present(.folder) }
                        Button("新規テキスト", systemImage: "square.and.pencil") { present(.text) }
                    } else {
                        Text("読み取り専用")
                    }
                    DeviceItemActions(state: state, url: url, directory: state.preview == nil, request: $request)
                    Button("パスをコピー", systemImage: "link") {
                        UIPasteboard.general.setItems([["public.utf8-plain-text": state.path(url)]], options: [.localOnly: true])
                    }
                } label: {
                    Image(systemName: device.writable && state.preview == nil ? "plus.circle" : "ellipsis.circle")
                        .font(.title3).frame(width: 44, height: 44)
                }
                .accessibilityLabel("PC のファイル操作")
            }
        }
        .padding(.trailing, 6)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data]) { result in
            do {
                let file = try result.get()
                if state.preview != nil { replacement = file }
                else { send(.file(file), newName: file.lastPathComponent) }
            } catch { store.message = error.localizedDescription }
        }
        .alert("PC のファイルを置き換えますか？", isPresented: Binding(
            get: { replacement != nil }, set: { if !$0 { replacement = nil } }
        ), presenting: replacement) { file in
            Button("置き換える", role: .destructive) { send(.file(file)) }
            Button("キャンセル", role: .cancel) {}
        } message: { file in
            Text("\(device.computer) の「\(url.lastPathComponent)」を「\(file.lastPathComponent)」の内容で上書きします。")
        }
        .sheet(item: $draft) { kind in editor(kind) }
        .onChange(of: request?.id) { _, _ in
            guard let selected = request else { return }
            request = nil
            guard transfer == nil, selected.revision == state.browser.revision else { return }
            issue = nil
            switch selected.kind {
            case .save: save(selected)
            case .trash: recycling = selected
            default: organizing = selected
            }
        }
        .sheet(item: $organizing) { selected in
            if let cloud = store.cloud {
                DeviceDestination(request: selected, device: device, cloud: cloud, busy: transfer != nil,
                                  issue: $issue) {
                    if let transfer { transfer.cancel() } else { organizing = nil }
                } commit: { change(selected, $0) }
            }
        }
        .alert("PC のゴミ箱に移動しますか？", isPresented: Binding(
            get: { recycling != nil }, set: { if !$0 { recycling = nil } }
        ), presenting: recycling) { selected in
            Button("ゴミ箱に移動", role: .destructive) { change(selected, .trash) }
            Button("キャンセル", role: .cancel) {}
        } message: { selected in
            Text(verbatim: "\(device.computer) の「\(selected.name)」\(selected.directory ? "とその中身" : "")を PC のゴミ箱へ移動します。")
        }
        .sheet(isPresented: Binding(
            get: { exported != nil }, set: { if !$0 { exported = nil } }
        )) {
            if let exported { DeviceExport(download: exported) { self.exported = nil } }
        }
        .onDisappear { transfer?.cancel() }
    }

    private func present(_ kind: Draft, content: String = "") {
        name = kind == .edit ? url.lastPathComponent : ""
        text = content
        issue = nil
        draft = kind
    }

    private func editor(_ kind: Draft) -> some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text(device.computer).font(.caption).foregroundStyle(.secondary)
                if kind != .edit {
                    TextField(kind == .folder ? "フォルダ名" : "ファイル名（例 メモ.txt）", text: $name)
                        .textFieldStyle(.roundedBorder).autocorrectionDisabled().textInputAutocapitalization(.never)
                } else { Text(verbatim: name).font(.headline).lineLimit(2) }
                if kind == .edit, let page = state.textPage {
                    Text("\(page.index + 1) / \(page.count) ページを編集中です。ほかのページはそのまま保存します。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if kind != .folder {
                    TextEditor(text: $text).font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
                }
                if let issue { Text(issue).font(.callout).foregroundStyle(.red) }
                if let progress { ProgressView(value: progress.fraction) }
                Spacer(minLength: 0)
            }
            .padding().disabled(transfer != nil)
            .navigationTitle(kind.rawValue)
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(transfer != nil)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") {
                        if let transfer { transfer.cancel() } else { draft = nil }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(kind == .edit ? "上書き保存" : "作成") {
                        if kind == .edit, let page = state.textPage {
                            send(.edit(page, text))
                        } else {
                            send(kind == .folder ? .folder : .text(text), newName: kind == .edit ? nil : name)
                        }
                    }.disabled(transfer != nil || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents(kind == .folder ? [.medium] : [.large])
    }

    private func send(_ source: DeviceFiles.Source, newName: String? = nil) {
        guard transfer == nil, device.writable, let cloud = store.cloud, !store.isPrivate,
              store.files?.browser.revision == state.browser.revision else { return }
        let version = state.preview?.version
        var parts = Array(url.pathComponents.dropFirst(device.root.pathComponents.count))
        if let newName {
            guard version == nil, DeviceItemRequest.validName(newName) else {
                report("PC で使用できる名前を指定してください。")
                return
            }
            parts.append(newName)
        } else if version == nil { return }
        let target = parts
        issue = nil
        transfer = Task { @MainActor in
            defer { transfer = nil; progress = nil }
            do {
                try await cloud.sendDevice(device.peer, share: device.id, parts: target,
                                           source: source, version: version) { bytes, size in
                    await update(bytes, size)
                }
                draft = nil
                if store.files?.browser.revision == state.browser.revision { store.reloadOrStop() }
            } catch is CancellationError {
                report("送信を中止しました。保存先の状態を再読み込みして確認できます。")
            } catch { report(error.localizedDescription) }
        }
    }

    private func save(_ item: DeviceItemRequest) {
        guard transfer == nil, !store.isPrivate, store.files?.browser.revision == item.revision,
              let cloud = store.cloud else { return }
        if item.current, let preview = state.preview { exported = preview; return }
        transfer = Task { @MainActor in
            defer { transfer = nil; progress = nil }
            do {
                let download = try await cloud.exportDevice(device.peer, share: device.id, parts: item.parts,
                                                            version: item.version, directory: item.directory) { bytes, size in
                    await update(bytes, size)
                }
                guard !Task.isCancelled, store.files?.browser.revision == item.revision else { return }
                exported = download
            } catch is CancellationError {
                return
            } catch { report(error.localizedDescription) }
        }
    }

    private func change(_ item: DeviceItemRequest, _ action: DeviceFiles.Change) {
        guard transfer == nil, !store.isPrivate, device.writable || item.kind == .copy,
              store.files?.browser.revision == item.revision,
              let version = item.version, let cloud = store.cloud else { return }
        issue = nil
        transfer = Task { @MainActor in
            defer { transfer = nil }
            do {
                try await cloud.changeDevice(device.peer, share: device.id, parts: item.parts, version: version, action: action)
                guard store.files?.browser.revision == item.revision else { return }
                organizing = nil
                switch action {
                case .copy: if !item.current { store.reloadOrStop() }
                case let .rename(name): store.updateDeviceHistory(item, renamedTo: name)
                case .move, .trash: store.updateDeviceHistory(item)
                }
            } catch is CancellationError {
                report("操作を中止しました。PC のフォルダを再読み込みして結果を確認してください。")
            } catch { report(error.localizedDescription) }
        }
    }

    @MainActor private func update(_ bytes: Int, _ total: Int) {
        progress = DeviceProgress(bytes: bytes, total: total)
    }

    private func report(_ message: String) {
        guard store.files?.browser.revision == state.browser.revision else { return }
        if draft == nil && organizing == nil { store.message = message } else { issue = message }
    }
}

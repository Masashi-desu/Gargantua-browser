import GargantuaFiles
import QuickLook
import SwiftUI

struct LocalFileView: View {
    @ObservedObject var store: BrowserStore
    let state: MobileFiles
    let url: URL
    let choose: () -> Void
    @State private var request: DeviceItemRequest?

    var body: some View {
        let entries = state.browser.entries(showHidden: store.showsHidden)
        VStack(spacing: 0) {
            Group {
                switch state.browser.content {
                case nil:
                    VStack(spacing: 14) {
                        if let progress = state.progress {
                            ProgressView(value: progress.fraction) { Text("受信中…") }
                            Text(progress.description).font(.caption).monospacedDigit()
                        } else { ProgressView("読み込み中…") }
                        if state.folder.device != nil {
                            Button("キャンセル") { store.cancelDeviceDownload() }
                        }
                    }
                    .frame(maxWidth: 280).padding()
                case let .directory(all):
                    if let entries, !entries.isEmpty {
                        List(entries) { row in
                            Button { store.openLocalItem(row.url) } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: row.isDirectory ? "folder.fill" : "doc")
                                        .font(.title3).frame(width: 28).foregroundStyle(.tint)
                                    Text(verbatim: row.name).lineLimit(2).truncationMode(.middle)
                                    Spacer(minLength: 8)
                                    if row.isDirectory {
                                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                                    } else if let size = row.size {
                                        Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                                            .font(.caption).foregroundStyle(Color(.browserMuted))
                                    }
                                }
                                .foregroundStyle(Color(.browserText))
                                .opacity(row.isHidden ? 0.65 : 1)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .listRowBackground(Color(.browserBackground))
                            .contextMenu {
                                Button("開く", systemImage: "arrow.right") { store.openLocalItem(row.url) }
                                actions(row.url, share: !row.isDirectory, version: row.version)
                            }
                        }
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                    } else {
                        ContentUnavailableView {
                            Label(all.isEmpty ? "このフォルダは空です" : "隠しファイルのみです", systemImage: "folder")
                        } actions: {
                            chooseLocation
                        }
                        .contextMenu { actions(url) }
                    }
                case let .file(preview):
                    document(preview)
                        .id(state.textPage?.index)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .contextMenu { actions(url, share: true) }
                case let .unavailable(message):
                    ContentUnavailableView {
                        Label("項目を開けません", systemImage: "exclamationmark.triangle")
                    } description: { Text(message) } actions: {
                        Button("再読み込み") { store.reloadOrStop() }
                        chooseLocation
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .id(state.browser.revision)
            if let page = state.textPage, page.count > 1 {
                TextPageNavigation(index: page.index, count: page.count, open: store.readTextPage)
            }
            Divider()
            HStack(spacing: 0) {
                LocalFileFooter(url: url, root: state.folder.url, rootLabel: state.folder.label,
                                count: entries?.count, open: { store.openLocalItem($0) }) { actions($0) }
                .contextMenu {
                    if case .file = state.browser.content { actions(url, share: true) }
                    else { actions(url) }
                }
                if let device = state.folder.device, state.preview != nil || entries != nil {
                    DeviceCommands(store: store, device: device, state: state, url: url, request: $request)
                        .id(state.browser.revision)
                }
            }
        }
    }

    @ViewBuilder private var chooseLocation: some View {
        if state.folder.device == nil { Button("フォルダを開く", action: choose) }
        else { Button("ほかの端末のファイル") { store.panel = .devices } }
    }

    @ViewBuilder
    private func actions(_ item: URL, share: Bool = false, version: String? = nil) -> some View {
        if share, let source = state.folder.device == nil ? item : (item == url ? state.preview?.url : nil) {
            ShareLink(item: source) { Label("共有・ほかのアプリで開く", systemImage: "square.and.arrow.up") }
        }
        if state.folder.device != nil && (state.preview != nil || state.deviceVersion != nil) {
            DeviceItemActions(state: state, url: item, directory: !share && !(item.path == url.path && state.preview != nil),
                              version: version, request: $request)
        }
        Button("パスをコピー", systemImage: "doc.on.doc") {
            UIPasteboard.general.setItems([["public.utf8-plain-text": state.path(item)]], options: [.localOnly: true])
        }
    }

    @ViewBuilder
    private func document(_ preview: LocalFileBrowser.Preview) -> some View {
        switch preview {
        case let .text(text):
            if text.isEmpty {
                ContentUnavailableView("空のファイルです", systemImage: "doc")
            } else {
                ScrollView {
                    Text(verbatim: text)
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(Color(.browserText))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
            }
        case let .quickLook(target) where QLPreviewController.canPreview(target as NSURL):
            FilePreview(url: target)
        default:
            ContentUnavailableView("プレビューできません", systemImage: "doc",
                                   description: Text("下のパスを長押しすると、ほかのアプリで開けます。"))
        }
    }
}

private struct TextPageNavigation: View {
    let index: Int
    let count: Int
    let open: (Int) -> Void
    @State private var jump = false
    @State private var number = ""

    var body: some View {
        HStack {
            Button { open(index - 1) } label: {
                Image(systemName: "chevron.left").frame(width: 44, height: 44)
            }
            .disabled(index == 0).accessibilityLabel("前のページ")
            Button {
                number = ""
                jump = true
            } label: {
                Text("\(index + 1) / \(count)").monospacedDigit().frame(minWidth: 110, minHeight: 44)
            }
            .accessibilityHint("ページを指定して移動")
            Button { open(index + 1) } label: {
                Image(systemName: "chevron.right").frame(width: 44, height: 44)
            }
            .disabled(index + 1 == count).accessibilityLabel("次のページ")
        }
        .font(.callout)
        .alert("ページを指定", isPresented: $jump) {
            TextField("1 〜 \(count)", text: $number).keyboardType(.numberPad)
            Button("移動") {
                if let page = Int(number), (1...count).contains(page) { open(page - 1) }
            }.disabled(!(1...count).contains(Int(number) ?? 0))
            Button("キャンセル", role: .cancel) {}
        }
    }
}

private struct FilePreview: UIViewControllerRepresentable {
    let url: URL

    final class Coordinator: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
        let item: NSURL
        init(_ url: URL) { item = url as NSURL }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem { item }
        nonisolated func previewController(_ controller: QLPreviewController, shouldOpen url: URL, for item: any QLPreviewItem) -> Bool { false }
    }

    func makeCoordinator() -> Coordinator { Coordinator(url) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let view = QLPreviewController()
        view.dataSource = context.coordinator
        view.delegate = context.coordinator
        return view
    }
    func updateUIViewController(_ view: QLPreviewController, context: Context) {}
}

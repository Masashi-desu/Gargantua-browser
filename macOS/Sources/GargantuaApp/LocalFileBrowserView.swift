import AppKit
import GargantuaFiles
import QuickLookUI
import SwiftUI
import UniformTypeIdentifiers

struct LocalFileSettings: View {
    @AppStorage(LocalFileBrowser.hiddenFilesKey) private var showsHidden = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("フォルダの表示", systemImage: "folder")
                .font(.headline)
            Toggle("隠しファイルを表示", isOn: $showsHidden)
                .toggleStyle(.switch)
                .accessibilityIdentifier("files.showHidden")
            Text("隠しファイルと、名前が「.」で始まる項目を一覧に含めます。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct LocalFileBrowserView: View {
    let url: URL
    let browser: LocalFileBrowser
    @FocusState.Binding var addressFocused: Bool
    let open: (URL) -> Void
    let reload: () -> Void
    @AppStorage(LocalFileBrowser.hiddenFilesKey) private var showsHidden = false
    @State private var openFailed = false

    var body: some View {
        let entries = browser.entries(showHidden: showsHidden)
        VStack(spacing: 0) {
            Group {
                switch browser.content {
                case nil:
                    ProgressView("読み込み中…")
                case let .directory(all):
                    FileList(folder: url, entries: entries ?? [], hasHidden: !all.isEmpty, addressFocused: $addressFocused,
                             open: open, openFailed: $openFailed)
                case let .file(preview):
                    document(preview)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .contextMenu { currentMenu }
                case let .unavailable(message):
                    ContentUnavailableView {
                        Label("項目を開けません", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(message)
                    } actions: {
                        Button("再読み込み", action: reload)
                    }
                }
            }
            .id(browser.revision)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            LocalFileFooter(url: url, count: entries?.count, open: open) { ancestor in
                FileActions(url: ancestor, file: false, openFailed: $openFailed)
            }
            .contextMenu { currentMenu }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .alert("このファイルを開けるアプリが見つかりません。", isPresented: $openFailed) {
            Button("OK") {}
        }
    }

    @ViewBuilder
    private var currentMenu: some View {
        switch browser.content {
        case .directory:
            FileActions(url: url, file: false, openFailed: $openFailed)
        case .file:
            FileActions(url: url, file: true, openFailed: $openFailed)
        default:
            Button(FileAction.copyPath.rawValue) {
                FileAction.copyPath.perform(url, openFailed: $openFailed)
            }
        }
    }

    @ViewBuilder
    private func document(_ preview: LocalFileBrowser.Preview) -> some View {
        switch preview {
        case let .quickLook(target):
            FilePreview(target: target, url: url, openFailed: $openFailed)
        case let .text(text):
            if text.isEmpty {
                ContentUnavailableView("空のファイルです", systemImage: "doc")
            } else {
                PlainTextPreview(text: text, url: url, openFailed: $openFailed)
            }
        case .unsupported:
            ContentUnavailableView(
                "このファイルはプレビューできません",
                systemImage: "doc",
                description: Text("右クリックして「既定のアプリで開く」を選んでください。")
            )
        }
    }
}

private struct FileList: View {
    let folder: URL
    let entries: [LocalFileBrowser.Entry]
    let hasHidden: Bool
    @FocusState.Binding var addressFocused: Bool
    let open: (URL) -> Void
    @Binding var openFailed: Bool
    @State private var selection: URL?
    @FocusState private var focused: Bool

    var body: some View {
        Table(entries, selection: $selection) {
            TableColumn("名前") { entry in
                HStack(spacing: 8) {
                    Image(nsImage: NSWorkspace.shared.icon(for: entry.isDirectory ? .folder :
                        UTType(filenameExtension: entry.url.pathExtension) ?? .data))
                        .resizable()
                        .frame(width: 20, height: 20)
                    Text(verbatim: entry.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(entry.name)
                }
                .opacity(entry.isHidden ? 0.65 : 1)
                .padding(.vertical, 3)
            }
            TableColumn("変更日") { entry in
                Group {
                    if let modified = entry.modified {
                        Text(modified, format: Date.FormatStyle(date: .abbreviated, time: .shortened))
                    } else {
                        Text("—")
                    }
                }
                .foregroundStyle(.secondary)
            }
            .width(ideal: 180, max: 240)
            TableColumn("サイズ") { entry in
                Text(!entry.isDirectory ? entry.size.map { $0.formatted(.byteCount(style: .file)) } ?? "—" : "—")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(ideal: 100, max: 140)
        }
        .focused($focused)
        .onAppear {
            // Loading a directory can finish while the next path is being typed.
            if !addressFocused { focused = true }
        }
        .onChange(of: entries.count) { selection = nil }
        .contextMenu(forSelectionType: URL.self) { selected in
            if let target = selected.first, let entry = entries.first(where: { $0.id == target }) {
                Button("開く") { open(target) }
                FileActions(url: target, file: !entry.isDirectory, openFailed: $openFailed)
            }
        } primaryAction: { selected in
            if let target = selected.first { open(target) }
        }
        // A secondary click below the last row has no row view. Let the
        // table background handle it instead of asking AppKit for row -1.
        .contextMenu {
            FileActions(url: folder, file: false, openFailed: $openFailed)
        }
        .onKeyPress(.return) { openSelection() }
        .onKeyPress(.downArrow, phases: .down) { press in
            press.modifiers == .command ? openSelection() : .ignored
        }
        .overlay {
            if entries.isEmpty {
                ContentUnavailableView(
                    hasHidden ? "隠しファイルのみです" : "このフォルダは空です",
                    systemImage: "folder"
                )
                .allowsHitTesting(false)
            }
        }
    }

    private func openSelection() -> KeyPress.Result {
        guard let selection else { return .ignored }
        open(selection)
        return .handled
    }
}

enum FileAction: String, CaseIterable {
    case launch = "既定のアプリで開く"
    case reveal = "Finder で表示"
    case copyPath = "パスをコピー"

    @MainActor func perform(_ url: URL, openFailed: Binding<Bool>) {
        if !perform(url) { openFailed.wrappedValue = true }
    }

    @MainActor func perform(_ url: URL) -> Bool {
        switch self {
        case .launch:
            return NSWorkspace.shared.open(url)
        case .reveal:
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case .copyPath:
            NSPasteboard.general.clearContents()
            return NSPasteboard.general.setString(url.path, forType: .string)
        }
        return true
    }
}

private struct FileActions: View {
    let url: URL
    let file: Bool
    @Binding var openFailed: Bool

    var body: some View {
        ForEach(FileAction.allCases, id: \.self) { action in
            if file || action != .launch {
                Button(action.rawValue) { action.perform(url, openFailed: $openFailed) }
            }
        }
    }
}

/// The native preview receives secondary clicks before SwiftUI can display
/// the surrounding view's context menu.
@MainActor
private final class PreviewMenu: NSObject, NSTextViewDelegate {
    let url: URL
    let openFailed: Binding<Bool>

    init(url: URL, openFailed: Binding<Bool>) {
        self.url = url
        self.openFailed = openFailed
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        for action in FileAction.allCases {
            let item = menu.addItem(withTitle: action.rawValue, action: #selector(performAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = action
        }
        return menu
    }

    @objc private func performAction(_ item: NSMenuItem) {
        (item.representedObject as? FileAction)?.perform(url, openFailed: openFailed)
    }

    func textView(_ textView: NSTextView, menu: NSMenu, for event: NSEvent, at index: Int) -> NSMenu? {
        let result = makeMenu()
        if textView.selectedRange().length > 0 {
            result.insertItem(.separator(), at: 0)
            result.insertItem(withTitle: "コピー", action: #selector(NSText.copy(_:)), keyEquivalent: "", at: 0)
                .target = textView
        }
        return result
    }
}

private struct PlainTextPreview: NSViewRepresentable {
    let text: String
    let url: URL
    @Binding var openFailed: Bool

    func makeCoordinator() -> PreviewMenu { PreviewMenu(url: url, openFailed: $openFailed) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        if let view = scroll.documentView as? NSTextView {
            view.delegate = context.coordinator
            view.isRichText = false
            view.isEditable = false
            view.isSelectable = true
            view.isAutomaticLinkDetectionEnabled = false
            view.isAutomaticDataDetectionEnabled = false
            view.textContainerInset = NSSize(width: 16, height: 14)
            view.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
            view.string = text
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {}
}

private struct FilePreview: NSViewRepresentable {
    let target: URL
    let url: URL
    @Binding var openFailed: Bool

    func makeCoordinator() -> PreviewMenu { PreviewMenu(url: url, openFailed: $openFailed) }

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal)!
        view.shouldCloseWithWindow = false
        view.autostarts = false
        view.menu = context.coordinator.makeMenu()
        view.previewItem = target as NSURL
        return view
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {}

    static func dismantleNSView(_ view: QLPreviewView, coordinator: PreviewMenu) {
        view.close()
    }
}

struct DesktopQuickLook: View {
    let target: URL
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var openFailed = false

    var body: some View {
        VStack(spacing: 12) {
            FilePreview(target: target, url: url, openFailed: $openFailed)
            HStack {
                Text(verbatim: url.lastPathComponent).lineLimit(1)
                Spacer()
                Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .frame(minWidth: 480, idealWidth: 750, minHeight: 320, idealHeight: 510)
        .padding()
        .alert("このファイルを開けませんでした。", isPresented: $openFailed) {}
    }
}

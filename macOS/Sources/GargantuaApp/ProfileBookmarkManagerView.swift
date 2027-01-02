import Foundation
import GargantuaCore
import SwiftUI

struct ProfileBookmarkManagerView: View {
    @EnvironmentObject private var model: BrowserAppModel
    @State private var showSettings = false
    @State private var selectedRoot: BookmarkRoot = .bar
    @State private var selectedBookmarkID: BookmarkID?
    @State private var editor: BookmarkEditorPresentation?
    @State private var pendingDeletion: Bookmark?

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 6) {
                Text("ブックマークマネージャー")
                    .font(.system(size: 28, weight: .semibold))
                Text("ブックマークバーとその他のブックマークを整理します。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if model.activeProfile != nil {
                Picker("表示形式", selection: $showSettings) {
                    Text("一覧").tag(false)
                    Text("設定").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)

                if showSettings {
                    HStack {
                        Label("保存先", systemImage: "folder")
                        Spacer()
                        rootPicker
                    }
                    .padding(14)
                    .background(.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 12))
                    .frame(maxWidth: 900)
                } else {
                    manager
                }
            } else {
                ContentUnavailableView(
                    "プロフィールが選択されていません",
                    systemImage: "book.closed"
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: selectedRoot) { _, _ in selectedBookmarkID = nil }
        .onChange(of: model.activeProfileID) { _, _ in
            showSettings = false
            selectedRoot = .bar
            selectedBookmarkID = nil
        }
        .sheet(item: $editor) { presentation in
            BookmarkEditorView(
                presentation: presentation,
                bookmarks: profileBookmarks
            ) { root in
                selectedRoot = root
                showSettings = false
            }
            .environmentObject(model)
        }
        .alert(
            "「\(pendingDeletion?.title ?? "")」を削除しますか？",
            isPresented: Binding(
                get: { pendingDeletion != nil },
                set: { if !$0 { pendingDeletion = nil } }
            )
        ) {
            Button("キャンセル", role: .cancel) { pendingDeletion = nil }
            Button("削除", role: .destructive) {
                guard let bookmark = pendingDeletion else { return }
                pendingDeletion = nil
                if selectedBookmarkID == bookmark.id { selectedBookmarkID = nil }
                Task { await model.deleteBookmark(bookmark.id) }
            }
        } message: {
            if pendingDeletion?.url == nil {
                Text("フォルダ内の項目は現在の保存先の直下へ移動します。")
            }
        }
    }

    private var rootPicker: some View {
        Picker("保存先", selection: $selectedRoot) {
            ForEach(BookmarkRoot.allCases, id: \.self) { root in
                Text(root.localizedTitle).tag(root)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(maxWidth: 430)
    }

    private var addMenu: some View {
        Menu {
            Button("新しいブックマーク", systemImage: "bookmark") {
                presentNewEditor(isFolder: false)
            }
            Button("新しいフォルダ", systemImage: "folder.badge.plus") {
                presentNewEditor(isFolder: true)
            }
        } label: {
            Label("追加", systemImage: "plus")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var bookmarkActions: some View {
        HStack(spacing: 10) {
            Button {
                guard let selectedBookmark else { return }
                editor = .edit(selectedBookmark)
            } label: {
                Image(systemName: "pencil")
            }
            .disabled(selectedBookmark == nil)
            .help("選択した項目を編集")
            .accessibilityLabel("選択した項目を編集")

            Button {
                pendingDeletion = selectedBookmark
            } label: {
                Image(systemName: "trash")
            }
            .disabled(selectedBookmark == nil)
            .help("選択した項目を削除")
            .accessibilityLabel("選択した項目を削除")

            Divider().frame(height: 18)

            Button {
                guard let selectedBookmarkID else { return }
                Task { await model.moveBookmark(selectedBookmarkID, by: -1) }
            } label: {
                Image(systemName: "arrow.up")
            }
            .disabled(!canMoveSelected(by: -1))
            .help("上へ移動")
            .accessibilityLabel("選択した項目を上へ移動")

            Button {
                guard let selectedBookmarkID else { return }
                Task { await model.moveBookmark(selectedBookmarkID, by: 1) }
            } label: {
                Image(systemName: "arrow.down")
            }
            .disabled(!canMoveSelected(by: 1))
            .help("下へ移動")
            .accessibilityLabel("選択した項目を下へ移動")
        }
    }

    private var manager: some View {
        VStack(spacing: 0) {
            HStack {
                Text(selectedRoot.localizedTitle).font(.headline)
                Spacer()
                addMenu
                bookmarkActions
            }
            .padding(14)

            Divider()

            if tree.isEmpty {
                ContentUnavailableView(
                    selectedRoot.localizedTitle + "は空です",
                    systemImage: selectedRoot == .bar ? "bookmark.slash" : "folder"
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(tree) { node in
                        BookmarkTreeNodeView(
                            node: node,
                            selectedBookmarkID: $selectedBookmarkID,
                            onEdit: { editor = .edit($0) },
                            onDelete: { pendingDeletion = $0 }
                        )
                    }
                }
                .listStyle(.inset)
            }
        }
        .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
        }
        .frame(maxWidth: 900, maxHeight: .infinity)
    }

    private var profileBookmarks: [Bookmark] {
        guard let profileID = model.activeProfileID else { return [] }
        return model.snapshot.bookmarks.filter { $0.profileID == profileID }
    }

    private var selectedBookmark: Bookmark? {
        guard let selectedBookmarkID else { return nil }
        return profileBookmarks.first { $0.id == selectedBookmarkID }
    }

    private var tree: [BookmarkTreeNode] {
        BookmarkTreeNode.makeTree(from: profileBookmarks, root: selectedRoot)
    }

    private func presentNewEditor(isFolder: Bool) {
        let parentID: BookmarkID?
        if selectedBookmark?.url == nil {
            parentID = selectedBookmark?.id
        } else {
            parentID = selectedBookmark?.parentID
        }
        editor = .create(isFolder: isFolder, parentID: parentID, root: selectedRoot)
    }

    private func canMoveSelected(by offset: Int) -> Bool {
        guard let selectedBookmark else { return false }
        let siblings = profileBookmarks.filter {
            $0.parentID == selectedBookmark.parentID &&
                (selectedBookmark.parentID != nil || $0.root == selectedBookmark.root)
        }.sorted(by: BookmarkTreeNode.areInIncreasingOrder)
        guard let index = siblings.firstIndex(where: { $0.id == selectedBookmark.id }) else { return false }
        return siblings.indices.contains(index + offset)
    }
}

private struct BookmarkTreeNode: Identifiable {
    let bookmark: Bookmark
    let children: [BookmarkTreeNode]

    var id: BookmarkID { bookmark.id }

    static func makeTree(from bookmarks: [Bookmark], root: BookmarkRoot) -> [BookmarkTreeNode] {
        makeChildren(parentID: nil, root: root, bookmarks: bookmarks)
    }

    static func areInIncreasingOrder(_ lhs: Bookmark, _ rhs: Bookmark) -> Bool {
        if lhs.sortOrder == rhs.sortOrder { return lhs.createdAt < rhs.createdAt }
        return lhs.sortOrder < rhs.sortOrder
    }

    private static func makeChildren(
        parentID: BookmarkID?,
        root: BookmarkRoot,
        bookmarks: [Bookmark]
    ) -> [BookmarkTreeNode] {
        bookmarks.filter {
            $0.parentID == parentID && (parentID != nil || $0.root == root)
        }
        .sorted(by: areInIncreasingOrder)
        .map { bookmark in
            BookmarkTreeNode(
                bookmark: bookmark,
                children: bookmark.url == nil
                    ? makeChildren(parentID: bookmark.id, root: root, bookmarks: bookmarks)
                    : []
            )
        }
    }
}

private struct BookmarkTreeNodeView: View {
    let node: BookmarkTreeNode
    @Binding var selectedBookmarkID: BookmarkID?
    let onEdit: (Bookmark) -> Void
    let onDelete: (Bookmark) -> Void
    @State private var isExpanded = true

    var body: some View {
        if node.bookmark.url == nil {
            DisclosureGroup(isExpanded: $isExpanded) {
                ForEach(node.children) { child in
                    BookmarkTreeNodeView(
                        node: child,
                        selectedBookmarkID: $selectedBookmarkID,
                        onEdit: onEdit,
                        onDelete: onDelete
                    )
                }
            } label: {
                row
            }
        } else {
            row
        }
    }

    private var row: some View {
        HStack(spacing: 10) {
            Image(systemName: node.bookmark.url == nil ? "folder.fill" : "bookmark.fill")
                .foregroundStyle(node.bookmark.url == nil ? Color.accentColor : Color.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(node.bookmark.title)
                    .lineLimit(1)
                if let url = node.bookmark.url {
                    Text(url.absoluteString)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            Color.accentColor.opacity(selectedBookmarkID == node.id ? 0.18 : 0),
            in: RoundedRectangle(cornerRadius: 7)
        )
        .contentShape(Rectangle())
        .onTapGesture { selectedBookmarkID = node.id }
        .contextMenu {
            Button("編集…", systemImage: "pencil") { onEdit(node.bookmark) }
            Button("削除", systemImage: "trash", role: .destructive) { onDelete(node.bookmark) }
        }
        .accessibilityAddTraits(selectedBookmarkID == node.id ? .isSelected : [])
    }
}

private struct BookmarkEditorPresentation: Identifiable {
    enum Mode {
        case create(isFolder: Bool, parentID: BookmarkID?, root: BookmarkRoot)
        case edit(Bookmark)
    }

    let id = UUID()
    let mode: Mode

    static func create(
        isFolder: Bool,
        parentID: BookmarkID?,
        root: BookmarkRoot
    ) -> BookmarkEditorPresentation {
        BookmarkEditorPresentation(mode: .create(isFolder: isFolder, parentID: parentID, root: root))
    }

    static func edit(_ bookmark: Bookmark) -> BookmarkEditorPresentation {
        BookmarkEditorPresentation(mode: .edit(bookmark))
    }
}

private struct BookmarkEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: BrowserAppModel
    let presentation: BookmarkEditorPresentation
    let onSave: (BookmarkRoot) -> Void
    let bookmarks: [Bookmark]
    @State private var title: String
    @State private var urlText: String
    @State private var root: BookmarkRoot
    @State private var parentID: BookmarkID?

    init(presentation: BookmarkEditorPresentation, bookmarks: [Bookmark], onSave: @escaping (BookmarkRoot) -> Void) {
        self.onSave = onSave
        self.presentation = presentation
        self.bookmarks = bookmarks
        switch presentation.mode {
        case let .create(_, parentID, root):
            _title = State(initialValue: "")
            _urlText = State(initialValue: "https://")
            _root = State(initialValue: root)
            _parentID = State(initialValue: parentID)
        case let .edit(bookmark):
            _title = State(initialValue: bookmark.title)
            _urlText = State(initialValue: bookmark.url?.absoluteString ?? "")
            _root = State(initialValue: bookmark.root)
            _parentID = State(initialValue: bookmark.parentID)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(windowTitle)
                .font(.title2.bold())

            Form {
                TextField("名前", text: $title)
                if !isFolder {
                    TextField("URL", text: $urlText)
                        .textContentType(.URL)
                }
                Picker("保存先", selection: $root) {
                    ForEach(BookmarkRoot.allCases, id: \.self) { item in
                        Text(item.localizedTitle).tag(item)
                    }
                }
                Picker("フォルダ", selection: $parentID) {
                    Text("直下").tag(BookmarkID?.none)
                    ForEach(eligibleFolders) { folder in
                        Text(folder.title).tag(BookmarkID?.some(folder.id))
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("キャンセル") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存") {
                    Task {
                        if await save() {
                            onSave(root)
                            dismiss()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
        }
        .padding(24)
        .frame(width: 520)
        .onChange(of: root) { _, _ in
            if let parentID, !eligibleFolders.contains(where: { $0.id == parentID }) {
                self.parentID = nil
            }
        }
    }

    private var editedBookmark: Bookmark? {
        guard case let .edit(bookmark) = presentation.mode else { return nil }
        return bookmark
    }

    private var isFolder: Bool {
        switch presentation.mode {
        case let .create(isFolder, _, _): isFolder
        case let .edit(bookmark): bookmark.url == nil
        }
    }

    private var windowTitle: String {
        switch presentation.mode {
        case .create: isFolder ? "フォルダを追加" : "ブックマークを追加"
        case .edit: isFolder ? "フォルダを編集" : "ブックマークを編集"
        }
    }

    private var eligibleFolders: [Bookmark] {
        let excludedIDs = editedBookmark.map { descendantIDs(of: $0.id) } ?? []
        return bookmarks.filter {
            $0.url == nil && $0.root == root && !excludedIDs.contains($0.id)
        }.sorted(by: BookmarkTreeNode.areInIncreasingOrder)
    }

    private var canSave: Bool {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        guard !isFolder else { return true }
        let normalized = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: normalized), let scheme = url.scheme?.lowercased() else { return false }
        return ["http", "https"].contains(scheme) && url.host != nil
    }

    private func descendantIDs(of bookmarkID: BookmarkID) -> Set<BookmarkID> {
        var result: Set<BookmarkID> = [bookmarkID]
        var addedDescendant = true
        while addedDescendant {
            addedDescendant = false
            for bookmark in bookmarks
                where bookmark.parentID.map(result.contains) == true && !result.contains(bookmark.id) {
                result.insert(bookmark.id)
                addedDescendant = true
            }
        }
        return result
    }

    private func save() async -> Bool {
        let savedURL = isFolder ? nil : urlText
        switch presentation.mode {
        case .create:
            return await model.createBookmarkItem(
                title: title,
                urlText: savedURL,
                parentID: parentID,
                root: root
            )
        case let .edit(bookmark):
            return await model.updateBookmarkItem(
                bookmark.id,
                title: title,
                urlText: savedURL,
                parentID: parentID,
                root: root
            )
        }
    }
}

extension BookmarkRoot {
    var localizedTitle: String {
        switch self {
        case .bar: "ブックマークバー"
        case .other: "その他のブックマーク"
        }
    }
}

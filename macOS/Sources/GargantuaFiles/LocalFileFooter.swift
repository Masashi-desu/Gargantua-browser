import SwiftUI

/// Breadcrumbs follow the visible folder tree. A picker-granted root is the
/// first item, so the parent directories of an iOS provider are never exposed.
public struct LocalFileFooter<FolderMenu: View>: View {
    let url: URL
    let root: URL
    let rootLabel: String?
    let count: Int?
    let open: (URL) -> Void
    let folderMenu: (URL) -> FolderMenu

    public init(url: URL, root: URL = URL(fileURLWithPath: "/", isDirectory: true),
                rootLabel: String? = nil, count: Int?, open: @escaping (URL) -> Void,
                @ViewBuilder folderMenu: @escaping (URL) -> FolderMenu) {
        self.url = url
        self.root = root
        self.rootLabel = rootLabel
        self.count = count
        self.open = open
        self.folderMenu = folderMenu
    }

    private var trail: [URL] {
        guard url.pathComponents.starts(with: root.pathComponents) else { return [root] }
        var parts = [url]
        var node = url
        while node.pathComponents.count > root.pathComponents.count {
            node = node.deletingLastPathComponent()
            parts.append(node)
        }
        return parts.reversed()
    }

    public var body: some View {
        let parts = trail
        HStack(spacing: 14) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    ForEach(parts.indices, id: \.self) { index in
                        if index > 0 { separator }
                        component(parts, index)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
                if parts.count > 3 {
                    HStack(spacing: 6) {
                        component(parts, 0)
                        separator
                        ancestors(parts, 1..<(parts.count - 2))
                        separator
                        component(parts, parts.count - 2)
                        separator
                        component(parts, parts.count - 1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
                HStack(spacing: 6) {
                    if parts.count > 1 {
                        ancestors(parts, 0..<(parts.count - 1))
                        separator
                    }
                    component(parts, parts.count - 1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .lineLimit(1)
            if let count {
                Text("\(count) 項目")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
        .font(.callout)
        .padding(.horizontal, 14)
        #if os(macOS)
        .frame(height: 36)
        .background(Color(nsColor: .windowBackgroundColor))
        #else
        .frame(minHeight: 44)
        .background(.bar)
        #endif
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("files.breadcrumbs")
    }

    private var separator: some View {
        Image(systemName: "chevron.right")
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func component(_ parts: [URL], _ index: Int) -> some View {
        let item = parts[index]
        if index == parts.count - 1 {
            label(item, at: index)
                .fontWeight(.semibold)
                .accessibilityAddTraits(.isSelected)
        } else {
            Button { open(item) } label: { label(item, at: index) }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .contextMenu {
                    Button("開く") { open(item) }
                    folderMenu(item)
                }
        }
    }

    private func ancestors(_ parts: [URL], _ indices: Range<Int>) -> some View {
        Menu {
            ForEach(indices.reversed(), id: \.self) { index in
                Button { open(parts[index]) } label: {
                    Text(verbatim: index == 0 ? rootLabel ?? "/" : parts[index].lastPathComponent)
                }
            }
        } label: {
            Label("上位フォルダを選択", systemImage: "ellipsis")
                .labelStyle(.iconOnly)
                .frame(minWidth: 24, minHeight: 24)
                .contentShape(Rectangle())
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        #endif
        .menuIndicator(.hidden)
        .fixedSize()
    }

    @ViewBuilder
    private func label(_ item: URL, at index: Int) -> some View {
        if index == 0 {
            if let rootLabel {
                Label(rootLabel, systemImage: "folder")
                    .labelStyle(.titleAndIcon)
                    .frame(minHeight: 40)
            } else {
                Label("ルート", systemImage: "internaldrive").labelStyle(.iconOnly)
            }
        } else {
            Text(verbatim: item.lastPathComponent)
                #if os(iOS)
                .frame(minHeight: 40)
                #endif
        }
    }
}

import Foundation

/// A tab's web session remains at position zero. Only the native shell knows
/// about the local pages on top of it, including their back/forward history.
public struct LocalFileBrowser: Sendable {
    public static let hiddenFilesKey = "Gargantua.showHiddenFiles"
    public static var home: URL {
        #if os(macOS)
        FileManager.default.homeDirectoryForCurrentUser
        #else
        URL.documentsDirectory
        #endif
    }

    public init() {}

    private var locations: [URL] = []
    private var position = 0
    public private(set) var revision = UUID()
    public var content: Content?

    public var url: URL? { position == 0 ? nil : locations[position - 1] }
    public var parent: URL? {
        guard let url, url.path != "/" else { return nil }
        return url.deletingLastPathComponent()
    }
    public var canGoForward: Bool { position < locations.count }
    public var symbol: String {
        switch content {
        case .file: "doc"
        case .unavailable: "exclamationmark.triangle"
        default: "folder"
        }
    }

    public func resolve(_ path: String, home: URL = LocalFileBrowser.home) -> URL {
        if path == "~" { return home }
        if path.hasPrefix("~/") {
            return home.appendingPathComponent(String(path.dropFirst(2)), isDirectory: false).standardized
        }
        var base = url ?? home
        if case .file = content { base.deleteLastPathComponent() }
        if !home.isFileURL && !path.hasPrefix("/") {
            return base.appendingPathComponent(path, isDirectory: false).standardized
        }
        return URL(fileURLWithPath: path, isDirectory: false,
                   relativeTo: URL(fileURLWithPath: base.path, isDirectory: true)).absoluteURL.standardized
    }

    public mutating func visit(_ destination: URL) {
        if url?.path.utf8.elementsEqual(destination.path.utf8) != true {
            locations.removeSubrange(position...)
            locations.append(destination)
            if locations.count > 100 { locations.removeFirst() }
            position = locations.count
        }
        reload()
    }

    public mutating func back() {
        guard position > 0 else { return }
        position -= 1
        reload()
    }

    public mutating func forward() {
        guard canGoForward else { return }
        position += 1
        reload()
    }

    /// Rewrite descendants on rename. A removed location falls back to its
    /// parent only when it is currently displayed, never as an extra visit.
    public mutating func itemChanged(_ item: URL, renamedTo name: String?) {
        guard position > 0 else { return }
        let prefix = item.pathComponents
        let parent = item.deletingLastPathComponent()
        var revised = [URL]()
        var cursor = 0
        for (index, previous) in locations.enumerated() {
            var next = previous
            if previous.pathComponents.starts(with: prefix, by: { $0.utf8.elementsEqual($1.utf8) }) {
                if let name {
                    next = previous.pathComponents.dropFirst(prefix.count)
                        .reduce(parent.appendingPathComponent(name, isDirectory: item.hasDirectoryPath)) {
                            $0.appendingPathComponent($1, isDirectory: false)
                        }
                } else if index == position - 1 { next = parent }
                else { continue }
            }
            if revised.last?.path.utf8.elementsEqual(next.path.utf8) != true { revised.append(next) }
            if index < position { cursor = revised.count }
        }
        locations = revised
        position = cursor
        reload()
    }

    public mutating func reload() {
        content = nil
        revision = UUID()
    }

    public struct Entry: Identifiable, Sendable {
        public let url: URL
        public let isDirectory: Bool
        public let isHidden: Bool
        public let size: Int?
        public let modified: Date?
        public let version: String?
        public init(url: URL, isDirectory: Bool, isHidden: Bool, size: Int?, modified: Date?, version: String? = nil) {
            self.url = url
            self.isDirectory = isDirectory
            self.isHidden = isHidden
            self.size = size
            self.modified = modified
            self.version = version
        }
        public var id: URL { url }
        public var name: String { url.lastPathComponent }
    }

    public enum Preview: Sendable {
        case text(String)
        case quickLook(URL)
        case unsupported
    }

    public enum Content: Sendable {
        case directory([Entry])
        case file(Preview)
        case unavailable(String)
    }

    public func entries(showHidden: Bool) -> [Entry]? {
        guard case let .directory(entries) = content else { return nil }
        return showHidden ? entries : entries.filter { !$0.isHidden }
    }

    /// Read only one level, outside the main actor. Never recurse into links
    /// or hand devices, pipes or sockets to a file previewer.
    public static func load(_ url: URL, within root: URL? = nil) async -> Content {
        let manager = FileManager.default
        do {
            let target = url.resolvingSymlinksInPath()
            if let root {
                // A link inside an approved folder must not expand the allowed tree.
                let base = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents
                guard target.standardizedFileURL.pathComponents.starts(with: base) else {
                    return .unavailable("このフォルダの外には移動できません。")
                }
            }
            let attributes = try manager.attributesOfItem(atPath: target.path)
            guard manager.isReadableFile(atPath: target.path) else {
                return .unavailable("この項目を読み取る権限がありません。")
            }
            switch attributes[.type] as? FileAttributeType {
            case .typeRegular:
                return .file(try preview(target, size: attributes[.size] as? Int))
            case .typeDirectory:
                let keys: Set<URLResourceKey> = [.isDirectoryKey, .isHiddenKey, .fileSizeKey,
                                                 .contentModificationDateKey, .isSymbolicLinkKey]
                let children = try manager.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys))
                var entries: [Entry] = []
                for child in children {
                    try Task.checkCancellation()
                    let values = try? child.resourceValues(forKeys: keys)
                    // Picker-scoped rows can also be handed to the system share
                    // sheet. Do not offer links to files outside the grant.
                    if root != nil && values?.isSymbolicLink != false { continue }
                    entries.append(Entry(
                        url: child, isDirectory: values?.isDirectory == true,
                        isHidden: values?.isHidden == true || child.lastPathComponent.hasPrefix("."),
                        size: values?.fileSize, modified: values?.contentModificationDate
                    ))
                }
                entries.sort {
                    if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                    return $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }
                return .directory(entries)
            default:
                return .unavailable("通常のファイルとフォルダのみ開けます。")
            }
        } catch let error as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) {
            return .unavailable("項目が見つかりません。パスを確認してください。")
        } catch let error as CocoaError where error.code == .fileReadNoPermission {
            return .unavailable("この項目を読み取る権限がありません。")
        } catch {
            return .unavailable(error.localizedDescription)
        }
    }

    private static func preview(_ target: URL, size: Int?) throws -> Preview {
        // Quick Look can fetch external resources for HTML. Treat arbitrary
        // text, including HTML, SVG and scripts, as inert UTF-8 instead.
        let limit = 1_048_576
        if let size, size <= limit {
            let handle = try FileHandle(forReadingFrom: target)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: limit + 1) ?? Data()
            if data.count <= limit, !data.contains(0), !data.starts(with: "%PDF-".utf8),
               let text = String(data: data, encoding: .utf8) {
                return .text(text)
            }
        }
        switch target.pathExtension.lowercased() {
        case "pdf", "png", "jpg", "jpeg", "gif", "webp", "avif", "heic", "heif", "tif", "tiff", "bmp",
             "mp4", "m4v", "mov", "mp3", "m4a", "wav", "aiff":
            return .quickLook(target)
        default:
            return .unsupported
        }
    }
}

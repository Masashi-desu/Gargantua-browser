import Foundation

extension HomePackage {
    private static let limit = 8 * 1024 * 1024
    private static let extensions: Set<String> = [
        "html", "htm", "css", "js", "mjs", "json", "svg", "png", "jpg", "jpeg", "webp",
        "gif", "ico", "avif", "woff", "woff2", "ttf", "otf"
    ]

    static func accepts(_ path: String) -> Bool {
        guard !path.contains("\\"), !path.contains(":"), path.utf8.count <= 512,
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              extensions.contains((path as NSString).pathExtension.lowercased()) else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasSuffix(".") && !$0.hasSuffix(" ")
        }
    }

    /// The selected home, never the containing profile, backups, workspace,
    /// grants, dotfiles or other installed revisions. Unedited starter files
    /// are local defaults and should not shadow a received custom home.
    public static func capture(root: URL, name: String, template: Bundle? = nil) throws -> Self? {
        let manager = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .linkCountKey]
        let values = try root.resourceValues(forKeys: Set(keys))
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw SyncError.home }
        var failed = false
        guard let enumerator = manager.enumerator(at: root, includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles], errorHandler: { _, _ in failed = true; return false })
        else { throw SyncError.home }
        let prefix = root.standardizedFileURL.path + "/"
        var assets = [String: Data]()
        var remaining = limit
        var count = 0
        for case let item as URL in enumerator {
            count += 1
            let attributes = try item.resourceValues(forKeys: Set(keys))
            guard count <= 2048, attributes.isSymbolicLink != true else { throw SyncError.home }
            if attributes.isDirectory == true { continue }
            let path = item.standardizedFileURL.path
            guard path.hasPrefix(prefix), attributes.isRegularFile == true else { throw SyncError.home }
            let relative = String(path.dropFirst(prefix.count))
            guard accepts(relative) else { continue }
            guard let size = attributes.fileSize, size <= remaining, attributes.linkCount == 1,
                  assets.count < 512 else { throw SyncError.home }
            let file = try FileHandle(forReadingFrom: item)
            defer { try? file.close() }
            let data = try file.read(upToCount: remaining + 1) ?? Data()
            guard data.count == size else { throw SyncError.home }
            remaining -= data.count
            assets[relative] = data
        }
        guard !failed, assets["index.html"] != nil else { throw SyncError.home }
        if let template, assets.count == 3, ["index.html", "dashboard.css", "dashboard.js"].allSatisfy({ filename in
            guard let source = template.url(forResource: filename, withExtension: nil, subdirectory: "DefaultDashboard")
                    ?? template.url(forResource: filename, withExtension: nil),
                  let original = try? Data(contentsOf: source) else { return false }
            return original == assets[filename]
        }) { return nil }
        return Self(name: name, files: assets)
    }

    /// Fresh private directory only. No archives, shell extraction, symbolic
    /// links, inherited permissions, or writes into the active home.
    public func extract() throws -> URL {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard files["index.html"] != nil, files.count <= 512 else { throw SyncError.home }
        try manager.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            var remaining = Self.limit
            for (path, data) in files {
                guard Self.accepts(path), data.count <= remaining else { throw SyncError.home }
                remaining -= data.count
                let item = root.appendingPathComponent(path)
                try manager.createDirectory(at: item.deletingLastPathComponent(), withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
                try data.write(to: item, options: .withoutOverwriting)
            }
            return root
        } catch {
            try? manager.removeItem(at: root)
            throw SyncError.home
        }
    }
}

import Foundation
import GargantuaCore
import GargantuaFiles
import GargantuaSync

extension InternalSettingsPage {
    static let management: [Self] = [
        .browser, .bookmarks, .activity, .permissions, .sync, .providers, .extensions, .workspace, .routing
    ]
}

/// An item is addressed only within the host's current listing. A full path
/// or a file URL supplied by a webview is never resolved.
struct DesktopDirectory {
    let entries: [LocalFileBrowser.Entry]
    let crumbs: [URL]
    let revision: String
    let folder: URL
    let preview: String?
    let quickLook: URL?
    let file: Bool

    init?(_ browser: LocalFileBrowser?) {
        guard let browser, let url = browser.url else { return nil }
        let hidden = UserDefaults.standard.bool(forKey: LocalFileBrowser.hiddenFilesKey)
        folder = url
        entries = browser.entries(showHidden: hidden) ?? []
        var target: URL?
        if case .file = browser.content { file = true } else { file = false }
        switch browser.content {
        case .directory: preview = nil
        case let .file(.text(text)): preview = text.isEmpty ? "空のファイルです。" : text
        case let .file(.quickLook(url)):
            target = url
            preview = "クイックルックでプレビューできます。"
        case .file(.unsupported): preview = "プレビューできません。右クリックでファイルの操作を選べます。"
        case let .unavailable(message): preview = message
        case nil: preview = "読み込み中…"
        }
        quickLook = target
        revision = "\(browser.revision.uuidString).\(hidden)"
        var ancestors = [url]
        var parent = url
        while parent.path != "/" {
            let next = parent.deletingLastPathComponent()
            guard next.path != parent.path else { break }
            ancestors.append(next)
            parent = next
        }
        crumbs = ancestors.reversed()
    }

    func resolve(_ id: String, revision: String, crumb: Bool) -> URL? {
        guard revision == self.revision, let index = Int(id) else { return nil }
        if crumb { return crumbs.indices.contains(index) ? crumbs[index] : nil }
        return entries.indices.contains(index) ? entries[index].url : nil
    }

    var display: [String: Any] {
        let items: [[String: Any]] = entries.enumerated().map { index, entry in
            let size = entry.size.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
            return ["id": String(index), "name": entry.name, "folder": entry.isDirectory,
                    "file": !entry.isDirectory, "detail": entry.isDirectory ? "" : size ?? ""]
        }
        let path: [[String: Any]] = crumbs.enumerated().map {
            ["id": String($0.offset), "name": $0.element.lastPathComponent, "file": file && $0.offset == crumbs.count - 1]
        }
        var result: [String: Any] = ["title": folder.lastPathComponent, "revision": revision, "canParent": folder.path != "/",
                                     "openOnDoubleClick": true,
                                     "items": items, "crumbs": path, "summary": preview == nil ? "\(entries.count)項目" : ""]
        if let preview { result["preview"] = preview }
        if quickLook != nil {
            result["hasDetail"] = true
            result["detailTitle"] = "クイックルック"
        }
        return result
    }

    /// Only bounded raster files go to the built-in canvas. Web documents,
    /// SVG, paths, and Quick Look content never become webview resources.
    static func raster(_ target: URL) async -> String? {
        guard ["jpg", "jpeg", "png", "gif", "bmp", "webp", "avif"].contains(target.pathExtension.lowercased()),
              let values = try? target.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= 16 * 1024 * 1024,
              let handle = try? FileHandle(forReadingFrom: target) else { return nil }
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: size), bytes.count == size else { return nil }
        return bytes.base64EncodedString()
    }
}

extension BrowserAppModel {
    var desktopDirectory: LocalFileBrowser? {
        guard !showingTool, let id = selectedTabID, let browser = localFiles[id],
              browser.url != nil else { return nil }
        return browser
    }

    var desktopSelection: String {
        if isAgentTabSelected { return "agent" }
        if isSettingsTabSelected { return "settings" }
        return selectedTabID?.description ?? ""
    }

    private var desktopMode: String {
        if isBootstrapping || showProfileChooser || activeProfile == nil { return "native" }
        if isAgentTabSelected { return "agent" }
        if isSettingsTabSelected { return "settings" }
        return desktopDirectory == nil ? "browser" : "directory"
    }

    private var desktopTabs: [[String: String]] {
        var tabs = activeTabs.map { tab in
            let folder = localFiles[tab.id]?.url
            let title = folder?.lastPathComponent ?? (tab.title.isEmpty ? tab.url?.host ?? "新しいタブ" : tab.title)
            return ["id": tab.id.description, "window": tab.windowID.description,
                    "title": String(title.prefix(512)), "kind": folder == nil ? "browser" : "directory"]
        }
        if agentTab != nil { tabs.append(["id": "agent", "title": "エージェント", "kind": "agent"]) }
        if isSettingsTabOpen {
            let title = settingsNavigation.page.map { "設定 · " + $0.title } ?? "設定"
            tabs.append(["id": "settings", "title": title, "kind": "settings"])
        }
        return tabs
    }

    private var desktopPreferences: [String: Any] {
        if activeProfile?.isEphemeral == true {
            return ["localOnly": true, "showHidden": UserDefaults.standard.bool(forKey: LocalFileBrowser.hiddenFilesKey)]
        }
        let more = InternalSettingsPage.allCases.filter { !InternalSettingsPage.management.contains($0) }
        return ["showHidden": UserDefaults.standard.bool(forKey: LocalFileBrowser.hiddenFilesKey),
                "sections": InternalSettingsPage.management.map { ["id": $0.rawValue, "title": $0.title] },
                "more": more.map { ["id": $0.rawValue, "title": $0.title] }]
    }

    func desktopSnapshot() -> [String: Any] {
        let mode = desktopMode
        // Non-browser screens still need the host capabilities for the shell preview.
        let engines = mode == "browser" && selectedLocalURL != nil ? [] : availableEngines
        let current = engines.first { $0.id == selectedTab?.engineID }
        let browser = selectedTabID.flatMap { localFiles[$0] }
        var data: [String: Any] = [
            "profile": activeProfile?.id.description ?? "", "profileName": activeProfile?.name ?? "",
            "private": activeProfile?.isEphemeral ?? false, "mode": mode, "tabs": desktopTabs,
            "selected": desktopSelection, "canAgent": cloud != nil && activeProfile?.isEphemeral == false,
            "canBack": isSettingsTabSelected ? settingsNavigation.canGoBack : !showingTool,
            "canForward": isSettingsTabSelected ? settingsNavigation.canGoForward
                : !showingTool && (browser?.url == nil || browser?.canGoForward == true),
            "engine": current?.id.rawValue ?? "",
            "engines": engines.map { ["id": $0.id.rawValue, "title": $0.displayName] },
            "loading": mode == "browser" && selectedLocalURL == nil && selectedTab?.loadingState == .loading,
            "switching": mode == "browser" ? cancellableEngineSwitch?.id.description ?? "" : "",
            "settings": desktopPreferences
        ]
        if mode == "directory", let directory = DesktopDirectory(desktopDirectory) {
            data["directory"] = directory.display
        }
        if mode == "agent", let agentTab { data["agent"] = agentTab.desktopDisplay }
        return data
    }
}

import Foundation
import GargantuaCore
import GargantuaFiles
import GargantuaSync

/// A folder grant lasts only as long as this tab's local navigation history.
final class LocalFolder: Sendable {
    let url: URL
    private let grant: URL?
    let device: DeviceFolder?
    var label: String { device?.label ?? (grant == nil ? "書類" : url.lastPathComponent) }

    init(documents: URL) {
        device = nil
        url = documents.standardized
        grant = nil
    }

    init(picked: URL) throws {
        guard picked.isFileURL, picked.startAccessingSecurityScopedResource() else {
            throw CocoaError(.fileReadNoPermission)
        }
        device = nil
        url = picked.standardized
        grant = picked
    }

    init(device: DeviceFolder) {
        self.device = device
        grant = nil
        url = device.root
    }

    deinit { grant?.stopAccessingSecurityScopedResource() }
}

struct MobileFiles {
    let folder: LocalFolder
    var browser = LocalFileBrowser()
    var network: String?
    var preview: DevicePreview?
    var deviceVersion: String?
    var textPage: DeviceFiles.TextPage?
    var progress: DeviceProgress?
    var parent: URL? { browser.url?.path == folder.url.path ? nil : browser.parent }
    var title: String? {
        browser.url.map { $0.path == folder.url.path ? folder.label : $0.lastPathComponent }
    }

    func path(_ url: URL) -> String {
        let parts = Array(url.pathComponents.dropFirst(folder.url.pathComponents.count))
        return folder.device?.location(parts).absoluteString ?? (["~"] + parts).joined(separator: "/")
    }

    var address: String? { browser.url.map(path) }
}

extension BrowserStore {
    var files: MobileFiles? { page.flatMap { localFiles[$0.tab.id] } }
    var showingFiles: Bool { files?.browser.url != nil }
    var visiblePage: WebSession? { showingFiles || agentTab != nil ? nil : page }
    var displayAddress: String {
        if agentTab != nil { return GargantuaInternalURL.agents.absoluteString }
        return files?.address ?? page?.committedURL?.absoluteString ?? ""
    }

    func openFolder(_ picked: URL) throws {
        let folder = try LocalFolder(picked: picked)
        openLocalItem(folder.url, in: MobileFiles(folder: folder))
    }

    func openLocalPath(_ path: String) throws {
        let state = files ?? MobileFiles(folder: documents)
        let url = state.browser.resolve(path, home: state.folder.url)
        guard url.scheme == state.folder.url.scheme,
              url.pathComponents.starts(with: state.folder.url.pathComponents) else { throw ShellIssue.outsideFolder }
        openLocalItem(url, in: state)
    }

    func openLocalItem(_ url: URL, in state: MobileFiles? = nil) {
        guard var state = state ?? files else { return }
        let target = url.standardized
        let root = state.folder.url
        guard target.scheme == root.scheme, target.host == root.host,
              target.pathComponents.starts(with: root.pathComponents) else { return }
        state.browser.visit(target)
        showFiles(state)
    }

    func goBack() {
        if var state = files, state.browser.url != nil {
            state.browser.back()
            showFiles(state)
        } else if let page, page.back {
            clearFiles(page.tab.id)
            page.view.goBack()
        }
    }

    func goForward() {
        if var state = files, state.browser.canGoForward {
            state.browser.forward()
            showFiles(state)
        } else if let page = visiblePage, page.forward {
            page.view.goForward()
        }
    }

    func reloadOrStop() {
        if var state = files, state.browser.url != nil {
            state.browser.reload()
            showFiles(state, textIndex: state.textPage?.index ?? 0)
        } else if let page {
            if page.loading { page.view.stopLoading() } else { page.view.reload() }
        }
    }

    func updateDeviceHistory(_ item: DeviceItemRequest, renamedTo name: String? = nil) {
        guard var state = files, let device = state.folder.device,
              state.browser.revision == item.revision, !item.parts.isEmpty else { return }
        let target = device.location(item.parts)
        state.browser.itemChanged(target, renamedTo: name)
        showFiles(state)
    }

    func clearFiles(_ id: TabID) {
        guard localFiles[id] != nil else { return }
        fileReads.removeValue(forKey: id)?.cancel()
        if localFiles.removeValue(forKey: id)?.browser.url != nil, page?.tab.id == id {
            page?.setVisible(true)
            address = displayAddress
        }
    }

    private func showFiles(_ updated: MobileFiles, textIndex: Int = 0) {
        var state = updated
        state.preview = nil
        state.deviceVersion = nil
        state.textPage = nil
        state.progress = nil
        guard let page else { return }
        let id = page.tab.id
        leaveAgent(id)
        let wasLocal = showingFiles
        fileReads.removeValue(forKey: id)?.cancel()
        localFiles[id] = state
        editing = false
        address = displayAddress
        if wasLocal != showingFiles { page.setVisible(!showingFiles) }
        guard let url = state.browser.url else { return }
        let revision = state.browser.revision
        fileReads[id] = Task { [weak self, folder = state.folder] in
            if let device = folder.device {
                await self?.loadDevice(device, url: url, tab: id, revision: revision, textIndex: textIndex)
                return
            }
            let content = await LocalFileBrowser.load(url, within: folder.url)
            guard !Task.isCancelled, self?.localFiles[id]?.browser.revision == revision else { return }
            self?.localFiles[id]?.browser.content = content
            self?.fileReads[id] = nil
        }
    }
}

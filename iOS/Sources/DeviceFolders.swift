import Foundation
import GargantuaCore
import GargantuaFiles
import GargantuaSync
import SwiftUI

struct DeviceFolder: Sendable {
    let peer: String
    let computer: String
    let id: UUID
    let name: String
    var writable = false

    // Apple file URLs decompose names such as "コピー". Preserve the PC's
    // exact spelling in a non-file URL, including in history and breadcrumbs.
    var root: URL {
        URL(string: "gargantua://devices")!
            .appendingPathComponent(peer, isDirectory: false)
            .appendingPathComponent(id.uuidString.lowercased(), isDirectory: false)
    }
    var label: String { "\(computer) / \(name)" }

    func location(_ parts: [String]) -> URL {
        parts.reduce(root) { $0.appendingPathComponent($1, isDirectory: false) }
    }
}

typealias DevicePreview = DeviceFiles.Download

struct DeviceProgress: Sendable {
    let bytes: Int
    let total: Int
    var fraction: Double { total > 0 ? Double(bytes) / Double(total) : 0 }
    var description: String {
        [bytes, total].map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }.joined(separator: " / ")
    }
}

extension BrowserStore {
    func openDeviceFolder(_ device: DeviceFolder, parts: [String] = []) {
        guard !isPrivate, cloud?.devices.enabled == true else { return }
        let folder = LocalFolder(device: device)
        let target = device.location(parts)
        panel = nil
        let current = files?.folder.device
        let reuse = current?.peer == device.peer && current?.id == device.id && current?.writable == device.writable
        openLocalItem(target, in: reuse ? files : MobileFiles(folder: folder))
    }

    func submitDevicePath(_ input: String) async throws {
        guard !isPrivate, let cloud, let tab = page?.tab.id else { throw ShellIssue.unavailable }
        let parts = try DeviceFolder.components(input)
        guard !parts.isEmpty else { panel = .devices; return }
        guard parts.count >= 2, let id = UUID(uuidString: parts[1]) else { throw ShellIssue.badAddress }
        await cloud.refreshDevices()
        guard let device = cloud.devices.peers.first(where: { $0.id == parts[0] && $0.desktop })
        else { throw ShellIssue.noTarget }
        let response = try await cloud.fetchDevice(device.id)
        guard case let .directory(items) = response.content,
              let item = items.first(where: { $0.share == id }),
              page?.tab.id == tab else { throw ShellIssue.noTarget }
        openDeviceFolder(.init(peer: device.id, computer: device.name, id: id, name: item.name, writable: item.writable == true),
                         parts: Array(parts.dropFirst(2)))
    }

    func loadDevice(_ remote: DeviceFolder, url: URL, tab: GargantuaCore.TabID, revision: UUID, textIndex: Int) async {
        guard let cloud, !isPrivate else { return }
        do {
            let parts = Array(url.pathComponents.dropFirst(remote.root.pathComponents.count))
            let response = try await cloud.fetchDevice(remote.peer, share: remote.id, parts: parts) { [weak self] bytes, total in
                await self?.reportDownload(tab, revision, bytes: bytes, total: total)
            }
            try Task.checkCancellation()
            var content: LocalFileBrowser.Content
            var preview: DevicePreview?
            var textPage: DeviceFiles.TextPage?
            switch response.content {
            case let .directory(rows):
                content = .directory(rows.map { row in
                    .init(url: url.appendingPathComponent(row.name, isDirectory: row.directory),
                          isDirectory: row.directory, isHidden: false, size: row.directory ? nil : row.size,
                          modified: nil, version: row.version)
                })
            case let .file(copy):
                preview = copy
                content = await LocalFileBrowser.load(copy.url, within: copy.url.deletingLastPathComponent())
                if case .file(.unsupported) = content, let first = try? await copy.textPage(at: 0) {
                    textPage = first
                    if textIndex > 0, textIndex < first.count {
                        textPage = (try? await copy.textPage(at: textIndex)) ?? first
                    }
                    content = .file(.text(textPage?.text ?? first.text))
                }
            }
            guard !Task.isCancelled, localFiles[tab]?.browser.revision == revision else { return }
            localFiles[tab]?.network = response.network.uppercased()
            localFiles[tab]?.preview = preview
            localFiles[tab]?.deviceVersion = response.version
            localFiles[tab]?.textPage = textPage
            localFiles[tab]?.browser.content = content
        } catch {
            guard !Task.isCancelled, localFiles[tab]?.browser.revision == revision else { return }
            localFiles[tab]?.browser.content = .unavailable(error.localizedDescription)
        }
        localFiles[tab]?.progress = nil
        fileReads[tab] = nil
    }

    func readTextPage(_ index: Int) {
        guard let tab = page?.tab.id, let copy = files?.preview, let previous = files?.textPage,
              (0..<previous.count).contains(index), index != previous.index else { return }
        fileReads.removeValue(forKey: tab)?.cancel()
        fileReads[tab] = Task { [weak self] in
            let next = try? await copy.textPage(at: index)
            guard let self, !Task.isCancelled, localFiles[tab]?.preview === copy else { return }
            fileReads[tab] = nil
            guard let next else {
                message = "このページを UTF-8 で表示できません。「端末に保存」でファイル全体を保存できます。"
                return
            }
            localFiles[tab]?.textPage = next
            localFiles[tab]?.browser.content = .file(.text(next.text))
        }
    }

    private func reportDownload(_ tab: GargantuaCore.TabID, _ revision: UUID, bytes: Int, total: Int) {
        guard !Task.isCancelled, localFiles[tab]?.browser.revision == revision else { return }
        localFiles[tab]?.progress = DeviceProgress(bytes: bytes, total: total)
    }

    func cancelDeviceDownload() {
        guard let tab = page?.tab.id, localFiles[tab]?.folder.device != nil else { return }
        fileReads.removeValue(forKey: tab)?.cancel()
        localFiles[tab]?.progress = nil
        localFiles[tab]?.browser.content = .unavailable("転送を中止しました。")
    }
}

extension DeviceFolder {
    static func components(_ text: String) throws -> [String] {
        guard text.utf8.count <= 32_768, let url = URLComponents(string: text),
              url.scheme?.lowercased() == "gargantua", url.host?.lowercased() == "devices",
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil
        else { throw ShellIssue.badAddress }
        return try url.percentEncodedPath.split(separator: "/").map { raw in
            guard let part = String(raw).removingPercentEncoding,
                  !part.hasPrefix("."), !part.contains("/"), !part.contains("\\"),
                  !part.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { throw ShellIssue.badAddress }
            return part
        }
    }
}

struct DeviceFolders: View {
    @ObservedObject var browser: BrowserStore
    @ObservedObject var sync: CloudSyncController

    var body: some View {
        List {
            if sync.devices.enabled {
                let computers = sync.devices.peers.filter(\.desktop)
                Section("同期済みの PC") {
                    ForEach(computers) { peer in
                        NavigationLink {
                            SharedRoots(browser: browser, sync: sync, peer: peer)
                        } label: {
                            HStack {
                                Image(systemName: "desktopcomputer").foregroundStyle(.tint)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: peer.name).font(.headline)
                                    Text(peer.id).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(peer.routes.isEmpty ? "共有待ち" : peer.connections)
                                    .font(.caption).foregroundStyle(.secondary)
                            }.padding(.vertical, 4)
                        }
                    }
                    LabeledContent("この端末の確認コード", value: sync.devices.code).font(.callout)
                    if computers.isEmpty {
                        Text("PC でも共有をオンにし、この端末 → PC の順に「今すぐ同期」を押してください。")
                            .font(.callout).foregroundStyle(.secondary)
                    } else if computers.contains(where: { $0.routes.isEmpty }) {
                        Text("「共有待ち」の PC でこの端末の確認コードを照合し、端末登録か一時共有を選びます。許可後は PC → この端末の順に同期してください。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    HStack {
                        Button("今すぐ同期", systemImage: "arrow.triangle.2.circlepath") { sync.synchronize() }
                            .disabled(sync.isSyncing)
                        Spacer()
                        if sync.isSyncing { ProgressView().controlSize(.small) }
                    }
                }
            } else {
                Text("「クラウド同期」でこの端末を PC に登録し、両端末で「外部操作（ファイル・エージェント）」をオンにしてください。")
            }
            Section {
                NavigationLink {
                    CloudSettingsView(sync: sync, profiles: browser.snapshot.profiles, open: browser.openShared)
                } label: { Label("クラウド同期と外部操作", systemImage: "gearshape") }
            } footer: {
                Text("PC の Gargantua を起動したまま、同じ LAN または接続済みの VPN から開いてください。")
            }
        }
        .task { await sync.refreshDevices() }
        .navigationTitle("ほかの端末のファイル")
    }
}

private struct SharedRoots: View {
    @ObservedObject var browser: BrowserStore
    @ObservedObject var sync: CloudSyncController
    let peer: DeviceFiles.Peer
    @State private var rows: [DeviceFiles.Item]?
    @State private var issue: String?
    @State private var request = UUID()

    var body: some View {
        List {
            if let rows {
                Section("共有フォルダ") {
                    ForEach(rows, id: \.share) { row in
                        Button {
                            if let id = row.share {
                                browser.openDeviceFolder(.init(peer: peer.id, computer: peer.name, id: id,
                                                              name: row.name, writable: row.writable == true))
                            }
                        } label: {
                            HStack {
                                Label(row.name, systemImage: "folder.fill")
                                Spacer()
                                Text(row.writable == true ? "読み書き" : "読み取りのみ")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } else if let issue {
                Text(issue)
                Button("再接続") { request = UUID() }
            } else { ProgressView("接続中…") }
        }
        .navigationTitle(peer.name)
        .task(id: request) {
            rows = nil
            issue = nil
            do {
                let result = try await sync.fetchDevice(peer.id)
                if case let .directory(items) = result.content { rows = items }
            } catch { if !Task.isCancelled { issue = error.localizedDescription } }
        }
    }
}

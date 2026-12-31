import Foundation
import GargantuaBridge

public struct DeviceFiles: Decodable, Sendable, Equatable {
    public struct Route: Decodable, Sendable, Equatable {
        public let address: String
        public let network: String
    }
    public struct Peer: Decodable, Identifiable, Sendable, Equatable {
        public let id: String
        public let name: String
        public let desktop: Bool
        public let routes: [Route]
        public var connections: String {
            let kinds = Set(routes.map(\.network))
            return ["lan", "vpn"].filter(kinds.contains).map { $0.uppercased() }.joined(separator: " / ")
        }
    }
    public struct Grant: Decodable, Identifiable, Sendable, Equatable {
        public let id: UUID
        public let peer: String
        public let name: String
        public let home: Bool
        public let writable: Bool
        public let trusted: Bool
    }
    public let enabled: Bool
    public let code: String
    public let peers: [Peer]
    public let grants: [Grant]
    public let routes: [Route]
    static let off = DeviceFiles(enabled: false, code: "", peers: [], grants: [], routes: [])

    public struct Item: Decodable, Sendable {
        public let name: String
        public let directory: Bool
        public let share: UUID?
        public let size: Int
        public let writable: Bool?
        public let version: String?
    }
    public typealias Progress = @Sendable (_ bytes: Int, _ total: Int) async -> Void
    public enum Source: Sendable {
        case folder
        case text(String)
        case edit(TextPage, String)
        case file(URL)
    }
    public enum Change: Sendable {
        case rename(String)
        case move(share: UUID, parts: [String])
        case copy(share: UUID, parts: [String])
        case trash
    }

    /// Lifetime is tied to the preview. The source name never selects a
    /// directory on this device and existing documents are never overwritten.
    public final class Download: Sendable {
        public let url: URL
        public let version: String

        private static let prefix = "DevicePreview-"

        #if os(iOS)
        /// Called once at application launch, before any tabs can own a preview.
        public static func discardInterruptedPreviews() {
            removeInterrupted(in: FileManager.default.temporaryDirectory)
        }
        #endif

        static func removeInterrupted(in base: URL) {
            let manager = FileManager.default
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
            let entries = try? manager.contentsOfDirectory(at: base, includingPropertiesForKeys: Array(keys))
            for url in entries ?? [] {
                let name = url.lastPathComponent
                guard name.hasPrefix(prefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil,
                      let attributes = try? url.resourceValues(forKeys: keys),
                      attributes.isDirectory == true, attributes.isSymbolicLink == false else { continue }
                try? manager.removeItem(at: url)
            }
        }

        public init(data: Data = Data(), name: String, version: String = "", folder: Bool = false) throws {
            guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains("\\"),
                  !name.contains(":"), name.rangeOfCharacter(from: .controlCharacters) == nil
            else { throw SyncError.invalidFile }
            let directory = FileManager.default.temporaryDirectory
                .appending(path: Self.prefix + UUID().uuidString, directoryHint: .isDirectory)
            let manager = FileManager.default
            let destination = directory.appendingPathComponent(name, isDirectory: folder)
            try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
            do {
                if folder {
                    try manager.createDirectory(at: destination, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
                } else {
                    #if os(iOS)
                    try data.write(to: destination, options: [.withoutOverwriting, .completeFileProtection])
                    #else
                    // macOS can reject the mobile protection class with EPERM.
                    // The parent is private from the moment it is created.
                    try data.write(to: destination, options: .withoutOverwriting)
                    try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
                    #endif
                }
            } catch {
                try? manager.removeItem(at: directory)
                throw error
            }
            // Only a successfully created preview owns cleanup in deinit.
            self.url = destination
            self.version = version
        }

        deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    }
    public enum Content: Sendable {
        case directory([Item])
        case file(Download)
    }
    public struct Response: Sendable {
        public let network: String
        public let version: String
        public let content: Content
    }
}

struct DeviceIssue: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ text: String) { message = text }

    init(_ error: Error) {
        switch (error as? CoreFault)?.kind {
        case "PeerOffline", "DeadlineExceeded":
            message = "PC の Gargantua で共有を開始し、同じ LAN または VPN に接続してから同期してください。"
        case "ConfirmHome":
            message = "ホームを共有する場合は「ホームフォルダ全体…」から許可してください。"
        case "PeerBind":
            message = "利用できる LAN・VPN がありません。ネットワークと TCP 54182 番ポートを確認してください。"
        case "PeerChanged": message = "PC 側の内容が変わりました。再読み込みしてからやり直してください。"
        case "PeerReadOnly": message = "読み取り専用です。PC で読み書きを許可してください。"
        case "PeerExists": message = "同名の項目があります。別の名前か保存先を選んでください。"
        case "PeerTrashUnavailable": message = "PC のゴミ箱に移動できません。完全削除は行いません。"
        case "PeerProtectedContents": message = "共有対象外の項目を含むフォルダです。PC で操作してください。"
        case "PeerCopiedOnly": message = "コピーは完了しましたが、元の項目を PC のゴミ箱に移動できませんでした。両方の場所を確認してください。"
        case "PeerDifferentVolume": message = "この場所へは直接移動できません。コピーを使ってください。"
        case "PeerInsideSource": message = "フォルダの中に自分自身を移動・コピーすることはできません。"
        case "PeerLowSpace": message = "PC の空き容量が足りません。"
        case "PeerUnconfirmed": message = "操作結果を確認できません。PC のフォルダを再読み込みしてください。"
        case "PeerMissing": message = "項目が移動または削除されました。"
        case "Denied": message = "アクセスできません。PC で共有相手と対象の名前・範囲を確認してください。"
        default: message = "端末に接続できません。同期とネットワークの許可を確認してください。"
        }
    }
}

struct DevicePage: Decodable, Sendable {
    struct Body: Decodable, Sendable {
        let kind: String
        let version: String?
        let offset: Int?
        let entries: [DeviceFiles.Item]?
        let more: Bool?
        let data: Data?
        let size: Int?
    }
    let network: String
    let page: Body
}

struct DeviceWrite: Encodable, Sendable {
    struct Target: Encodable, Sendable {
        let share: UUID
        let parts: [String]
    }
    let kind: String
    var transfer: UUID?
    var data: Data?
    var last: Bool?
    var name: String?
    var destination: Target?

    static func operation(_ change: DeviceFiles.Change, transfer: UUID) -> Self {
        switch change {
        case let .rename(name): .init(kind: "rename", transfer: transfer, name: name)
        case let .move(share, parts): .init(kind: "move", transfer: transfer, destination: .init(share: share, parts: parts))
        case let .copy(share, parts): .init(kind: "copy", transfer: transfer, destination: .init(share: share, parts: parts))
        case .trash: .init(kind: "trash", transfer: transfer)
        }
    }
}

/// The Rust mailbox only starts or polls a job. No socket wait holds up
/// navigation on other tabs. Each page is tied to the same file version.
extension CloudCore {
    private func page(peer: String, share: UUID?, parts: [String], offset: Int, version: String?,
                      write: DeviceWrite? = nil) async throws -> DevicePage {
        struct Query: Encodable, Sendable {
            let share: UUID?
            let parts: [String]
            let offset: Int
            let version: String?
            let write: DeviceWrite?
        }
        struct Job: Codable, Sendable { let ticket: UUID }
        struct Poll: Decodable, Sendable { let result: DevicePage? }

        var p = params
        p["peer"] = .init(peer)
        p["query"] = .init(Query(share: share, parts: parts, offset: offset, version: version, write: write))
        let job: Job = try await connection.request("sync.files.start", p)
        let ticket: CoreParameters = ["ticket": .init(job.ticket)]
        do {
            while true {
                try await Task.sleep(for: .milliseconds(45))
                let poll: Poll = try await connection.request("sync.files.poll", ticket)
                if let result = poll.result { return result }
            }
        } catch {
            Task { try? await connection.perform("sync.files.cancel", ticket) }
            throw error
        }
    }

    func fetch(peer: String, share: UUID?, parts: [String], expected: String? = nil,
               progress: DeviceFiles.Progress?) async throws -> DeviceFiles.Response {
        try await DevicePage.collect(name: parts.last, progress: progress) { offset, version in
            try await page(peer: peer, share: share, parts: parts, offset: offset, version: version ?? expected)
        }
    }

    func change(peer: String, share: UUID, parts: [String], version: String, action: DeviceFiles.Change) async throws {
        guard !parts.isEmpty, !version.isEmpty else { throw SyncError.invalidFile }
        let transfer = UUID()
        let write = DeviceWrite.operation(action, transfer: transfer)
        var offset = 0
        do {
            while true {
                try Task.checkCancellation()
                let result = try await page(peer: peer, share: share, parts: parts, offset: offset,
                                            version: version, write: write)
                if result.page.kind == "written", result.page.offset == 0 { return }
                guard result.page.kind == "working", result.page.offset == offset + 1 else { throw SyncError.invalidFile }
                offset += 1
            }
        } catch {
            abort(peer: peer, share: share, parts: parts, transfer: transfer)
            throw error
        }
    }

    private func abort(peer: String, share: UUID, parts: [String], transfer: UUID) {
        // A cancelled caller cannot poll the abort itself. The server also
        // reclaims interrupted work after an idle timeout.
        Task {
            _ = try? await page(peer: peer, share: share, parts: parts, offset: 0, version: nil,
                                write: .init(kind: "abort", transfer: transfer))
        }
    }

    func send(peer: String, share: UUID, parts: [String], source: DeviceFiles.Source, version: String?,
              progress: DeviceFiles.Progress?) async throws {
        if case .folder = source {
            let result = try await page(peer: peer, share: share, parts: parts, offset: 0, version: nil,
                                        write: .init(kind: "createFolder"))
            guard result.page.kind == "written", result.page.offset == 0 else { throw SyncError.invalidFile }
            return
        }
        let transfer = UUID()
        do {
            try await DevicePage.stream(source) { offset, data, last, total in
                let result = try await page(peer: peer, share: share, parts: parts, offset: offset, version: version,
                                            write: .init(kind: "upload", transfer: transfer, data: data, last: last))
                guard result.page.kind == "written", result.page.offset == offset + data.count
                else { throw SyncError.invalidFile }
                await progress?(offset + data.count, total)
            }
        } catch {
            abort(peer: peer, share: share, parts: parts, transfer: transfer)
            throw error
        }
    }
}

extension DevicePage {
    private static let block = 1024 * 1024

    /// Assemble an export in private storage. Each child is already a
    /// streamed download. Moving it here does not load it back into memory.
    static func export(parts: [String], version: String?, directory: Bool,
                       read: @Sendable ([String], String?) async throws -> DeviceFiles.Response) async throws -> DeviceFiles.Download {
        try Task.checkCancellation()
        guard let name = parts.last, parts.count <= 128 else { throw SyncError.invalidFile }
        let result = try await read(parts, version)
        guard version == nil || version == result.version else { throw SyncError.invalidFile }
        switch result.content {
        case let .file(file):
            guard !directory, file.url.lastPathComponent == name else { throw SyncError.invalidFile }
            return file
        case let .directory(items):
            guard directory else { throw SyncError.invalidFile }
            let folder = try DeviceFiles.Download(name: name, version: result.version, folder: true)
            for item in items {
                let child = try await export(parts: parts + [item.name], version: item.version,
                                             directory: item.directory, read: read)
                let target = folder.url.appendingPathComponent(child.url.lastPathComponent, isDirectory: item.directory)
                try withExtendedLifetime(child) {
                    try FileManager.default.moveItem(at: child.url, to: target)
                }
            }
            return folder
        }
    }

    static func stream(_ source: DeviceFiles.Source, send: (Int, Data, Bool, Int) async throws -> Void) async throws {
        switch source {
        case .folder: throw SyncError.invalidFile
        case let .text(text):
            let data = Data(text.utf8)
            var offset = 0
            repeat {
                try Task.checkCancellation()
                let end = offset + min(block, data.count - offset)
                try await send(offset, data.subdata(in: offset..<end), end == data.count, data.count)
                offset = end
            } while offset < data.count
        case let .file(url):
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            try await streamFile(url, send: send)
        case let .edit(page, text):
            try await streamFile(page.download.url, page: page, insertion: Data(text.utf8), send: send)
        }
    }

    // Stream the unchanged prefix, edited bytes and unchanged suffix directly.
    // A full-file upload is the same operation with an empty insertion at byte 0.
    private static func streamFile(
        _ url: URL, page: DeviceFiles.TextPage? = nil, insertion: Data = Data(),
        send: (Int, Data, Bool, Int) async throws -> Void
    ) async throws {
        guard url.isFileURL else { throw SyncError.invalidFile }
        let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink != true else { throw SyncError.invalidFile }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let before = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = Int(exactly: try input.seekToEnd()), page == nil || page?.size == size
        else { throw SyncError.invalidFile }
        let range = page?.range ?? 0..<0
        let (total, overflow) = (size - range.count).addingReportingOverflow(insertion.count)
        guard !overflow else { throw SyncError.invalidFile }
        let insertedEnd = range.lowerBound + insertion.count
        try input.seek(toOffset: 0)
        var offset = 0
        repeat {
            try Task.checkCancellation()
            let bytes: Data
            if offset >= range.lowerBound, offset < insertedEnd {
                let start = offset - range.lowerBound
                bytes = insertion.subdata(in: start..<(start + min(block, insertedEnd - offset)))
            } else {
                if offset == insertedEnd { try input.seek(toOffset: UInt64(range.upperBound)) }
                let until = offset < range.lowerBound ? range.lowerBound : total
                let requested = min(block, until - offset)
                bytes = requested == 0 ? Data() : (try input.read(upToCount: requested) ?? Data())
                guard bytes.count == requested else { throw DeviceIssue("送信中にファイルが変更されました。") }
            }
            let last = offset + bytes.count == total
            if last {
                let after = try FileManager.default.attributesOfItem(atPath: url.path)
                guard after[.size] as? Int == size, after[.modificationDate] as? Date == before[.modificationDate] as? Date
                else { throw DeviceIssue("送信中にファイルが変更されました。") }
            }
            try await send(offset, bytes, last, total)
            offset += bytes.count
        } while offset < total
    }

    static func collect(name: String?, progress: DeviceFiles.Progress? = nil,
                        _ read: (Int, String?) async throws -> DevicePage) async throws -> DeviceFiles.Response {
        var entries = [DeviceFiles.Item]()
        var offset = 0
        var version: String?
        var kind: String?
        var size: Int?
        var copy: DeviceFiles.Download?
        var output: FileHandle?
        defer { try? output?.close() }
        while true {
            try Task.checkCancellation()
            let result = try await read(offset, version)
            let page = result.page
            guard let stamp = page.version,
                  kind == nil || (kind == page.kind && version == stamp && size == page.size)
            else { throw SyncError.invalidFile }
            version = stamp
            kind = page.kind
            size = page.size
            if page.kind == "directory", let items = page.entries, let more = page.more {
                guard (!more || !items.isEmpty), entries.count + items.count <= 32_768 else { throw SyncError.invalidFile }
                entries += items
                offset = entries.count
                if !more { return .init(network: result.network, version: stamp, content: .directory(entries)) }
            } else if page.kind == "file", let size, let bytes = page.data, let name {
                guard size >= offset, bytes.count == min(size - offset, block) else { throw SyncError.invalidFile }
                if copy == nil {
                    let download = try DeviceFiles.Download(name: name, version: stamp)
                    output = try FileHandle(forWritingTo: download.url)
                    copy = download
                }
                guard let file = output, let copy else { throw SyncError.invalidFile }
                let free = try? FileManager.default.attributesOfFileSystem(forPath: copy.url.path)[.systemFreeSize] as? Int
                if let free, size - offset > free - 64 * 1024 * 1024 {
                    throw DeviceIssue("この端末の空き容量が足りません。")
                }
                try file.write(contentsOf: bytes)
                offset += bytes.count
                await progress?(offset, size)
                if offset == size {
                    try file.close()
                    output = nil
                    return .init(network: result.network, version: stamp, content: .file(copy))
                }
            } else { throw SyncError.invalidFile }
        }
    }
}

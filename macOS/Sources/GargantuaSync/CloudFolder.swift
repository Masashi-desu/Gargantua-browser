import CryptoKit
import Foundation

struct CloudFolder: CloudTransport {
    static let container = "iCloud.org.gargantua.browser"
    static var hasContainer: Bool {
        Bundle.main.object(forInfoDictionaryKey: "GargantuaICloudContainer") as? String == container
    }
    let location: Destination.Location
    var account: Data?

    static func currentAccount() throws -> Data {
        guard hasContainer, let token = FileManager.default.ubiquityIdentityToken else { throw SyncError.unavailable }
        if token is any NSSecureCoding {
            return try NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)
        }
        // Foundation guarantees NSCoding, not NSSecureCoding. Never decode
        // an insecure archive. If its representation changes, require re-linking.
        let archived = try NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: false)
        return Data(SHA256.hash(data: archived))
    }

    private func checkAccount() throws {
        guard Self.hasContainer, let token = FileManager.default.ubiquityIdentityToken, let account
        else { throw SyncError.unavailable }
        if !(token is any NSSecureCoding) {
            guard try Self.currentAccount() == account else { throw SyncError.accountChanged }
            return
        }
        let typeOfToken: AnyClass = type(of: token as AnyObject)
        guard let saved = try? NSKeyedUnarchiver.unarchivedObject(ofClasses: [typeOfToken, NSData.self, NSString.self],
                                                                   from: account),
              token.isEqual(saved) else { throw SyncError.accountChanged }
    }

    static func bookmark(_ folder: URL) throws -> Data {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkCreationOptions = [.minimalBookmark]
        #endif
        do {
            return try folder.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch { throw SyncError.folder }
    }

    static func matches(_ location: Destination.Location, folder: URL) -> Bool {
        guard case .folder = location, let url = try? CloudFolder(location: location).resolve() else { return false }
        return url.standardizedFileURL.path == folder.standardizedFileURL.path
    }

    private func resolve() throws -> URL {
        switch location {
        case .iCloud:
            let manager = FileManager.default
            try checkAccount()
            guard let container = manager.url(forUbiquityContainerIdentifier: Self.container) else {
                throw SyncError.unavailable
            }
            let folder = container.appendingPathComponent("Documents", isDirectory: true)
                .appendingPathComponent("Gargantua Sync", isDirectory: true)
            try checkAccount()
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
        case .folder(let bookmark):
            #if os(macOS)
            let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
            #else
            let options: URL.BookmarkResolutionOptions = [.withoutUI]
            #endif
            var stale = false
            let url = try URL(resolvingBookmarkData: bookmark, options: options, relativeTo: nil,
                              bookmarkDataIsStale: &stale)
            guard !stale, url.isFileURL else { throw SyncError.folder }
            return url
        case .webDAV: throw SyncError.folder
        }
    }

    // Synchronous provider work runs off the UI thread. Hold the security
    // scope only during the coordinated read or compare-and-replace.
    private func access<T>(_ action: (URL) throws -> T) throws -> T {
        do {
            let root = try resolve()
            let scoped = root.startAccessingSecurityScopedResource()
            defer { if scoped { root.stopAccessingSecurityScopedResource() } }
            let attributes = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard attributes.isDirectory == true, attributes.isSymbolicLink != true else { throw SyncError.folder }
            try Task.checkCancellation()
            return try action(root)
        } catch let error as SyncError { throw error }
        catch is CancellationError { throw CancellationError() }
        catch { throw SyncError.folder }
    }

    private func coordinate<T>(_ url: URL, writing: Bool = false, _ action: (URL) throws -> T) throws -> T {
        var result: Result<T, Error>?
        var error: NSError?
        let coordinator = NSFileCoordinator()
        if writing {
            coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &error) { item in
                result = Result { try action(item) }
            }
        } else {
            coordinator.coordinate(readingItemAt: url, options: [], error: &error) { item in
                result = Result { try action(item) }
            }
        }
        guard error == nil, let result else { throw SyncError.folder }
        return try result.get()
    }

    func list() async throws -> [String] {
        try access { root in
            try coordinate(root) { folder in
                try FileManager.default.contentsOfDirectory(atPath: folder.path).compactMap { raw -> String? in
                    let name = raw.hasPrefix(".") && raw.hasSuffix(".icloud")
                        ? String(raw.dropFirst().dropLast(7)) : raw
                    return CloudFile.validName(name) ? name : nil
                }
            }
        }
    }

    private func load(_ file: URL) throws -> CloudFile {
        let attrs = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard attrs.isRegularFile == true, attrs.isSymbolicLink != true else { throw SyncError.folder }
        guard let size = attrs.fileSize, size <= CloudFile.maxSize else { throw SyncError.tooLarge }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: CloudFile.maxSize + 1) ?? Data()
        guard bytes.count == size else { throw SyncError.conflict }
        return try CloudFile(data: bytes)
    }

    func read(_ name: String) async throws -> CloudFile {
        guard CloudFile.validName(name) else { throw SyncError.invalidFile }
        return try access { root in
            let url = root.appendingPathComponent(name)
            let manager = FileManager.default
            if manager.isUbiquitousItem(at: url) {
                let status = try url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
                if status.ubiquitousItemDownloadingStatus != .current {
                    try manager.startDownloadingUbiquitousItem(at: url)
                    throw SyncError.download
                }
            }
            return try coordinate(url, load)
        }
    }

    func write(_ file: CloudCore.Export, replacing: CloudSignature?) async throws {
        guard CloudFile.validName(file.fileName) else { throw SyncError.invalidFile }
        try access { root in
            try coordinate(root.appendingPathComponent(file.fileName), writing: true) { url in
                if let replacing {
                    guard try load(url).signature.digest == replacing.digest else { throw SyncError.conflict }
                } else if FileManager.default.fileExists(atPath: url.path) { throw SyncError.conflict }
                try Task.checkCancellation()
                if location == .iCloud { try checkAccount() }
                try Data(file.payload.utf8).write(to: url, options: [.atomic])
            }
        }
    }
}

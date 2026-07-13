import CryptoKit
import Darwin
import Foundation
import GargantuaCore
import GargantuaEngine

public enum DownloadBrokerError: Error, LocalizedError, Equatable, Sendable {
    case duplicateDownload(DownloadID)
    case unknownOrConsumedLease
    case expiredLease
    case invalidDestination(String)
    case insecureStagingFile
    case byteCountMismatch(expected: Int64, actual: Int64)
    case digestMismatch(expected: String, actual: String)
    case staleDestinationBookmark
    case resumeDataTooLarge
    case insecureMetadataStore(String)
    case posix(operation: String, code: Int32)

    public var errorDescription: String? {
        switch self {
        case .duplicateDownload(let id): "A download lease already exists: \(id.description)"
        case .unknownOrConsumedLease: "The download lease is unknown, invalid, or already consumed."
        case .expiredLease: "The download lease expired."
        case .invalidDestination(let reason): "The download destination is invalid: \(reason)"
        case .insecureStagingFile: "The engine staging file is missing, linked, or outside its private profile directory."
        case .byteCountMismatch(let expected, let actual):
            "Downloaded size mismatch (expected \(expected), received \(actual))."
        case .digestMismatch(let expected, let actual):
            "Downloaded SHA-256 mismatch (expected \(expected), received \(actual))."
        case .staleDestinationBookmark: "The download destination authorization is stale; select it again."
        case .resumeDataTooLarge: "Download resume data exceeds the 64 MiB broker limit."
        case .insecureMetadataStore(let reason): "Refusing insecure download token storage: \(reason)"
        case .posix(let operation, let code): "\(operation) failed: \(String(cString: strerror(code)))"
        }
    }
}

public struct DownloadPreparation: Sendable, Hashable {
    public var lease: EngineDownloadLease
    /// Opaque Core-safe token. Only the owner-only broker file maps it to a bookmark/path.
    public var destinationToken: String

    public init(lease: EngineDownloadLease, destinationToken: String) {
        self.lease = lease
        self.destinationToken = destinationToken
    }
}

public struct DownloadProgressUpdate: Sendable, Hashable {
    public var receivedBytes: Int64
    public var totalBytes: Int64?
}

public struct DownloadFinalization: Sendable, Hashable {
    public var byteCount: Int64
    public var sha256: String
    public var quarantineValue: String
}

public struct DownloadInterruption: Sendable, Hashable {
    public var resumeDataToken: String?
}

/// App-owned download authority. Engine processes receive a one-time staging lease but never the
/// user destination, bookmark bytes, destination token mapping, or atomic replacement path.
public actor DownloadBroker {
    private struct DestinationRecord: Codable, Sendable, Hashable {
        var token: String
        var profileID: ProfileID?
        var destinationPath: String
        var securityScopedBookmarkData: Data?
        var parentSecurityScopedBookmarkData: Data?
        var leafName: String?
        var createdAt: Date
    }

    private struct ActiveDownload: Sendable {
        var request: EngineDownloadRequest
        var lease: EngineDownloadLease
        var destinationToken: String
        var receivedBytes: Int64
        var totalBytes: Int64?
    }

    private let applicationSupportRoot: URL
    private let metadataRoot: URL
    private let destinationStoreURL: URL
    private let resumeRoot: URL
    private var destinations: [String: DestinationRecord]
    private var active: [DownloadID: ActiveDownload] = [:]

    public init(applicationSupportRoot: URL) throws {
        self.applicationSupportRoot = applicationSupportRoot.standardizedFileURL
        metadataRoot = self.applicationSupportRoot.appendingPathComponent("Downloads", isDirectory: true)
        destinationStoreURL = metadataRoot.appendingPathComponent("destinations.json")
        resumeRoot = metadataRoot.appendingPathComponent("Resume", isDirectory: true)
        destinations = try Self.loadDestinationRecords(from: destinationStoreURL)
    }

    public func prepare(
        request: EngineDownloadRequest,
        destination: URL,
        securityScopedBookmarkData: Data? = nil,
        parentSecurityScopedBookmarkData: Data? = nil,
        leaseLifetime: TimeInterval = 60 * 60
    ) throws -> DownloadPreparation {
        guard active[request.id] == nil else { throw DownloadBrokerError.duplicateDownload(request.id) }
        if let expected = request.expectedSHA256,
           expected.utf8.count != 64 || !expected.utf8.allSatisfy(Self.isLowercaseHex) {
            throw DownloadBrokerError.invalidDestination("expected SHA-256 is malformed")
        }
        let normalizedDestination = try Self.normalizedDestination(destination)
        let destinationToken = "dst_\(Self.randomToken())"
        let bookmark = securityScopedBookmarkData
        // NSSavePanel commonly returns a URL for a file that does not exist yet. A file bookmark
        // may therefore be unavailable; retain authority to the selected parent plus a separately
        // validated leaf name rather than falling back to an unrestricted path in sandbox builds.
        let parentBookmark = parentSecurityScopedBookmarkData ?? (try? normalizedDestination
            .deletingLastPathComponent().bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ))
        let destinationRecord = DestinationRecord(
            token: destinationToken,
            profileID: request.profileID,
            destinationPath: normalizedDestination.path,
            securityScopedBookmarkData: bookmark,
            parentSecurityScopedBookmarkData: parentBookmark,
            leafName: normalizedDestination.lastPathComponent,
            createdAt: Date()
        )

        let stagingRoot = try privateStagingRoot(profileID: request.profileID)
        let suffix = Self.safeFilenameExtension(request.suggestedFilename)
        let stagingURL = stagingRoot.appendingPathComponent(
            Self.randomToken() + (suffix.isEmpty ? "" : ".\(suffix)"),
            isDirectory: false
        )
        let lease = EngineDownloadLease(
            downloadID: request.id,
            leaseToken: Self.randomToken(),
            stagingURL: stagingURL,
            expiresAt: Date().addingTimeInterval(max(60, min(leaseLifetime, 24 * 60 * 60)))
        )

        destinations[destinationToken] = destinationRecord
        do { try persistDestinationRecords() }
        catch {
            destinations.removeValue(forKey: destinationToken)
            throw error
        }
        active[request.id] = ActiveDownload(
            request: request,
            lease: lease,
            destinationToken: destinationToken,
            receivedBytes: 0,
            totalBytes: request.expectedByteCount
        )
        return DownloadPreparation(lease: lease, destinationToken: destinationToken)
    }

    public func progress(
        downloadID: DownloadID,
        leaseToken: String,
        receivedBytes: Int64,
        totalBytes: Int64?
    ) throws -> DownloadProgressUpdate {
        var value = try validatedActive(downloadID: downloadID, leaseToken: leaseToken)
        guard receivedBytes >= value.receivedBytes,
              receivedBytes >= 0,
              totalBytes == nil || totalBytes! >= receivedBytes else {
            throw DownloadBrokerError.invalidDestination("non-monotonic download progress")
        }
        value.receivedBytes = receivedBytes
        value.totalBytes = totalBytes ?? value.totalBytes
        active[downloadID] = value
        return DownloadProgressUpdate(receivedBytes: receivedBytes, totalBytes: value.totalBytes)
    }

    /// Consumes the lease before verification. A failed digest/size/finalization cannot be retried
    /// against another destination using the same engine capability.
    public func finish(downloadID: DownloadID, leaseToken: String) throws -> DownloadFinalization {
        let value = try consume(downloadID: downloadID, leaseToken: leaseToken)
        guard let destinationRecord = destinations[value.destinationToken] else {
            try? FileManager.default.removeItem(at: value.lease.stagingURL)
            throw DownloadBrokerError.invalidDestination("destination token is missing")
        }
        do {
            let resolved = try resolveDestination(destinationRecord)
            let didAccess = resolved.scopeURL.startAccessingSecurityScopedResource()
            defer { if didAccess { resolved.scopeURL.stopAccessingSecurityScopedResource() } }
            let result = try Self.finalize(
                staging: value.lease.stagingURL,
                destination: resolved.destination,
                stagingRoot: privateStagingRoot(profileID: value.request.profileID),
                sourceURL: value.request.sourceURL,
                expectedByteCount: value.request.expectedByteCount,
                expectedSHA256: value.request.expectedSHA256
            )
            try? FileManager.default.removeItem(at: value.lease.stagingURL)
            return result
        } catch {
            try? FileManager.default.removeItem(at: value.lease.stagingURL)
            throw error
        }
    }

    public func fail(
        downloadID: DownloadID,
        leaseToken: String,
        resumeData: Data?
    ) throws -> DownloadInterruption {
        let value = try consume(downloadID: downloadID, leaseToken: leaseToken)
        try? FileManager.default.removeItem(at: value.lease.stagingURL)
        return DownloadInterruption(resumeDataToken: try persistResumeData(resumeData))
    }

    public func cancel(
        downloadID: DownloadID,
        leaseToken: String,
        resumeData: Data?
    ) throws -> DownloadInterruption {
        try fail(downloadID: downloadID, leaseToken: leaseToken, resumeData: resumeData)
    }

    public func resumeData(for token: String) throws -> Data {
        guard token.hasPrefix("resume_"),
              token.dropFirst("resume_".count).utf8.allSatisfy({ Self.isTokenByte($0) }) else {
            throw DownloadBrokerError.unknownOrConsumedLease
        }
        return try Self.readOwnerOnlyFile(at: resumeRoot.appendingPathComponent(token + ".bin"), limit: 64 * 1_024 * 1_024)
    }

    public func hasActiveDownload(_ id: DownloadID) -> Bool { active[id] != nil }

    public func hasActiveDownload(tabID: TabID) -> Bool {
        active.values.contains { $0.request.tabID == tabID }
    }

    /// Runtime fallback for tab/profile teardown that bypasses a live engine session. A normal
    /// WebKit close supplies resume data through `cancel`; this path still consumes authority and
    /// guarantees that no late engine callback can commit a destination.
    public func abandon(tabID: TabID? = nil, profileID: ProfileID? = nil) -> [DownloadID] {
        let matches = active.values.filter { value in
            (tabID == nil || value.request.tabID == tabID)
                && (profileID == nil || value.request.profileID == profileID)
        }
        for value in matches {
            active.removeValue(forKey: value.request.id)
            try? FileManager.default.removeItem(at: value.lease.stagingURL)
        }
        return matches.map(\.request.id)
    }

    /// Removes private engine staging left by a previous crash. No destination is ever scanned or
    /// inferred from Core metadata.
    @discardableResult
    public func recoverOrphanedStaging() throws -> Int {
        let profilesRoot = applicationSupportRoot.appendingPathComponent("Profiles", isDirectory: true)
        guard FileManager.default.fileExists(atPath: profilesRoot.path) else { return 0 }
        var removed = 0
        for profileURL in try FileManager.default.contentsOfDirectory(
            at: profilesRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) {
            let values = try profileURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
            let staging = profileURL.appendingPathComponent("Downloads/Staging", isDirectory: true)
            guard FileManager.default.fileExists(atPath: staging.path) else { continue }
            for item in try FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil) {
                try FileManager.default.removeItem(at: item)
                removed += 1
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: staging.path)
        }
        return removed
    }

    public func removePrivateState(profileID: ProfileID) throws {
        active = active.filter { $0.value.request.profileID != profileID }
        destinations = destinations.filter { $0.value.profileID != profileID }
        try persistDestinationRecords()
        let root = applicationSupportRoot.appendingPathComponent("Profiles", isDirectory: true)
            .appendingPathComponent(profileID.description, isDirectory: true)
            .appendingPathComponent("Downloads", isDirectory: true)
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }

    private func validatedActive(downloadID: DownloadID, leaseToken: String) throws -> ActiveDownload {
        guard let value = active[downloadID],
              Self.constantTimeEqual(value.lease.leaseToken, leaseToken) else {
            throw DownloadBrokerError.unknownOrConsumedLease
        }
        guard value.lease.expiresAt > Date() else {
            active.removeValue(forKey: downloadID)
            try? FileManager.default.removeItem(at: value.lease.stagingURL)
            throw DownloadBrokerError.expiredLease
        }
        return value
    }

    private func consume(downloadID: DownloadID, leaseToken: String) throws -> ActiveDownload {
        let value = try validatedActive(downloadID: downloadID, leaseToken: leaseToken)
        active.removeValue(forKey: downloadID)
        return value
    }

    private func privateStagingRoot(profileID: ProfileID) throws -> URL {
        let root = applicationSupportRoot.appendingPathComponent("Profiles", isDirectory: true)
            .appendingPathComponent(profileID.description, isDirectory: true)
            .appendingPathComponent("Downloads/Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        let standardized = root.standardizedFileURL
        let resolved = standardized.resolvingSymlinksInPath()
        var status = stat()
        guard standardized.path == resolved.path,
              lstat(standardized.path, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == geteuid(),
              (status.st_mode & 0o077) == 0 else {
            throw DownloadBrokerError.insecureMetadataStore("private staging directory is linked or not owner-only")
        }
        return resolved
    }

    private func resolveDestination(_ record: DestinationRecord) throws -> (destination: URL, scopeURL: URL) {
        if let bookmark = record.securityScopedBookmarkData {
            do {
                var stale = false
                let resolved = try URL(
                    resolvingBookmarkData: bookmark,
                    options: [.withSecurityScope, .withoutUI],
                    relativeTo: nil,
                    bookmarkDataIsStale: &stale
                )
                if !stale { return (try Self.normalizedDestination(resolved), resolved) }
            } catch {
                // A bookmark for a not-yet-created leaf can fail after restart. The parent-scoped
                // fallback below retains only the explicitly selected directory authority.
            }
        }
        if let bookmark = record.parentSecurityScopedBookmarkData,
           let leafName = record.leafName,
           !leafName.isEmpty,
           leafName != ".", leafName != "..",
           !leafName.contains("/") {
            var stale = false
            let parent = try URL(
                resolvingBookmarkData: bookmark,
                options: [.withSecurityScope, .withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            )
            guard !stale else { throw DownloadBrokerError.staleDestinationBookmark }
            return (
                try Self.normalizedDestination(parent.appendingPathComponent(leafName, isDirectory: false)),
                parent
            )
        }
        if record.securityScopedBookmarkData != nil {
            throw DownloadBrokerError.staleDestinationBookmark
        }
        let destination = try Self.normalizedDestination(URL(fileURLWithPath: record.destinationPath))
        return (destination, destination)
    }

    private func persistResumeData(_ data: Data?) throws -> String? {
        guard let data, !data.isEmpty else { return nil }
        guard data.count <= 64 * 1_024 * 1_024 else { throw DownloadBrokerError.resumeDataTooLarge }
        try FileManager.default.createDirectory(at: resumeRoot, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: resumeRoot.path)
        let token = "resume_\(Self.randomToken())"
        try Self.writeOwnerOnlyFile(data, at: resumeRoot.appendingPathComponent(token + ".bin"))
        return token
    }

    private func persistDestinationRecords() throws {
        try FileManager.default.createDirectory(at: metadataRoot, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: metadataRoot.path)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let values = destinations.values.sorted { $0.token < $1.token }
        let data = try encoder.encode(values)
        guard data.count <= 16 * 1_024 * 1_024 else {
            throw DownloadBrokerError.insecureMetadataStore("destination token store exceeds 16 MiB")
        }
        try Self.atomicWriteOwnerOnly(data, to: destinationStoreURL)
    }

    private static func loadDestinationRecords(from url: URL) throws -> [String: DestinationRecord] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let values = try JSONDecoder().decode(
            [DestinationRecord].self,
            from: readOwnerOnlyFile(at: url, limit: 16 * 1_024 * 1_024)
        )
        var result: [String: DestinationRecord] = [:]
        for value in values {
            guard result[value.token] == nil else {
                throw DownloadBrokerError.insecureMetadataStore("duplicate destination token")
            }
            result[value.token] = value
        }
        return result
    }

    private static func normalizedDestination(_ destination: URL) throws -> URL {
        guard destination.isFileURL, !destination.lastPathComponent.isEmpty else {
            throw DownloadBrokerError.invalidDestination("a local file URL is required")
        }
        let standardized = destination.standardizedFileURL
        let parent = standardized.deletingLastPathComponent().resolvingSymlinksInPath()
        var parentStatus = stat()
        guard lstat(parent.path, &parentStatus) == 0,
              (parentStatus.st_mode & S_IFMT) == S_IFDIR else {
            throw DownloadBrokerError.invalidDestination("parent directory does not exist")
        }
        let candidate = parent.appendingPathComponent(standardized.lastPathComponent, isDirectory: false)
        var status = stat()
        if lstat(candidate.path, &status) == 0 {
            guard (status.st_mode & S_IFMT) == S_IFREG else {
                throw DownloadBrokerError.invalidDestination("existing destination is not a regular file")
            }
        } else if errno != ENOENT {
            throw DownloadBrokerError.posix(operation: "lstat destination", code: errno)
        }
        return candidate
    }

    private static func finalize(
        staging: URL,
        destination: URL,
        stagingRoot: URL,
        sourceURL: URL,
        expectedByteCount: Int64?,
        expectedSHA256: String?
    ) throws -> DownloadFinalization {
        let normalizedStaging = staging.standardizedFileURL
        let root = stagingRoot.standardizedFileURL
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard normalizedStaging.path.hasPrefix(rootPrefix) else { throw DownloadBrokerError.insecureStagingFile }
        var stagingStatus = stat()
        guard lstat(normalizedStaging.path, &stagingStatus) == 0,
              (stagingStatus.st_mode & S_IFMT) == S_IFREG,
              stagingStatus.st_uid == geteuid(),
              stagingStatus.st_nlink == 1 else {
            throw DownloadBrokerError.insecureStagingFile
        }

        let parent = destination.deletingLastPathComponent()
        let (sibling, siblingDescriptor) = try createSibling(in: parent)
        var shouldRemoveSibling = true
        defer {
            close(siblingDescriptor)
            if shouldRemoveSibling { unlink(sibling.path) }
        }
        let sourceDescriptor = open(normalizedStaging.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard sourceDescriptor >= 0 else {
            throw DownloadBrokerError.posix(operation: "open staging file", code: errno)
        }
        defer { close(sourceDescriptor) }

        var hasher = SHA256()
        var byteCount: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 1_024 * 1_024)
        while true {
            let count = Darwin.read(sourceDescriptor, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw DownloadBrokerError.posix(operation: "read staging file", code: errno)
            }
            if count == 0 { break }
            let chunk = Data(buffer.prefix(count))
            hasher.update(data: chunk)
            try writeAll(chunk, descriptor: siblingDescriptor)
            byteCount += Int64(count)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        if let expectedByteCount, expectedByteCount >= 0, expectedByteCount != byteCount {
            throw DownloadBrokerError.byteCountMismatch(expected: expectedByteCount, actual: byteCount)
        }
        if let expectedSHA256, !constantTimeEqual(expectedSHA256, digest) {
            throw DownloadBrokerError.digestMismatch(expected: expectedSHA256, actual: digest)
        }

        let quarantine = quarantineValue(sourceURL: sourceURL)
        let quarantineBytes = Data(quarantine.utf8)
        let xattrResult = quarantineBytes.withUnsafeBytes { bytes in
            fsetxattr(
                siblingDescriptor,
                "com.apple.quarantine",
                bytes.baseAddress,
                bytes.count,
                0,
                0
            )
        }
        guard xattrResult == 0 else {
            throw DownloadBrokerError.posix(operation: "set quarantine metadata", code: errno)
        }
        guard fsync(siblingDescriptor) == 0 else {
            throw DownloadBrokerError.posix(operation: "fsync destination sibling", code: errno)
        }

        try installSibling(sibling, at: destination)
        shouldRemoveSibling = false
        return DownloadFinalization(byteCount: byteCount, sha256: digest, quarantineValue: quarantine)
    }

    private static func createSibling(in parent: URL) throws -> (URL, Int32) {
        for _ in 0..<32 {
            let sibling = parent.appendingPathComponent(".gargantua-\(randomToken()).download")
            let descriptor = open(
                sibling.path,
                O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                S_IRUSR | S_IWUSR
            )
            if descriptor >= 0 { return (sibling, descriptor) }
            if errno != EEXIST {
                throw DownloadBrokerError.posix(operation: "create destination sibling", code: errno)
            }
        }
        throw DownloadBrokerError.invalidDestination("could not allocate a unique sibling")
    }

    private static func installSibling(_ sibling: URL, at destination: URL) throws {
        var destinationStatus = stat()
        if lstat(destination.path, &destinationStatus) == 0 {
            guard (destinationStatus.st_mode & S_IFMT) == S_IFREG else {
                throw DownloadBrokerError.invalidDestination("existing destination changed type")
            }
            guard renamex_np(sibling.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
                throw DownloadBrokerError.posix(operation: "atomic destination swap", code: errno)
            }
            do { try fsyncDirectory(destination.deletingLastPathComponent()) }
            catch {
                _ = renamex_np(sibling.path, destination.path, UInt32(RENAME_SWAP))
                try? fsyncDirectory(destination.deletingLastPathComponent())
                throw error
            }
            // The old destination now lives at the hidden sibling path. Failure to unlink does not
            // invalidate the already durable replacement. If cleanup fails, swap back when still
            // possible so a reported failure preserves the user's previous file.
            if unlink(sibling.path) != 0 {
                let cleanupError = errno
                if renamex_np(sibling.path, destination.path, UInt32(RENAME_SWAP)) == 0 {
                    try? fsyncDirectory(destination.deletingLastPathComponent())
                    unlink(sibling.path)
                    throw DownloadBrokerError.posix(
                        operation: "remove previous destination after swap",
                        code: cleanupError
                    )
                }
            }
            try? fsyncDirectory(destination.deletingLastPathComponent())
            return
        }
        guard errno == ENOENT else {
            throw DownloadBrokerError.posix(operation: "lstat destination before commit", code: errno)
        }
        if renamex_np(sibling.path, destination.path, UInt32(RENAME_EXCL)) != 0 {
            if errno == EEXIST { return try installSibling(sibling, at: destination) }
            throw DownloadBrokerError.posix(operation: "exclusive destination rename", code: errno)
        }
        do { try fsyncDirectory(destination.deletingLastPathComponent()) }
        catch {
            if renamex_np(destination.path, sibling.path, UInt32(RENAME_EXCL)) == 0 {
                try? fsyncDirectory(destination.deletingLastPathComponent())
            }
            throw error
        }
    }

    private static func fsyncDirectory(_ directory: URL) throws {
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw DownloadBrokerError.posix(operation: "open destination directory", code: errno)
        }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else {
            throw DownloadBrokerError.posix(operation: "fsync destination directory", code: errno)
        }
    }

    private static func quarantineValue(sourceURL: URL) -> String {
        let timestamp = String(UInt64(Date().timeIntervalSince1970), radix: 16)
        var components = URLComponents(url: sourceURL, resolvingAgainstBaseURL: false)
        components?.user = nil
        components?.password = nil
        components?.query = nil
        components?.fragment = nil
        let origin = String((components?.url?.absoluteString ?? sourceURL.absoluteString).prefix(2_048))
            .replacingOccurrences(of: ";", with: "%3B")
        return "0083;\(timestamp);Gargantua;\(origin)"
    }

    private static func safeFilenameExtension(_ filename: String) -> String {
        let value = URL(fileURLWithPath: filename).pathExtension.lowercased()
        guard value.utf8.count <= 16,
              value.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 122) }) else {
            return ""
        }
        return value
    }

    private static func randomToken() -> String {
        (UUID().uuidString + UUID().uuidString).lowercased().replacingOccurrences(of: "-", with: "")
    }

    private static func constantTimeEqual(_ first: String, _ second: String) -> Bool {
        let left = Array(first.utf8)
        let right = Array(second.utf8)
        var difference = UInt8(truncatingIfNeeded: left.count ^ right.count)
        let count = max(left.count, right.count)
        for index in 0..<count {
            difference |= (index < left.count ? left[index] : 0) ^ (index < right.count ? right[index] : 0)
        }
        return difference == 0
    }

    private static func isLowercaseHex(_ byte: UInt8) -> Bool {
        (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102)
    }

    private static func isTokenByte(_ byte: UInt8) -> Bool {
        (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102)
    }

    private static func writeAll(_ data: Data, descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw DownloadBrokerError.posix(operation: "write destination sibling", code: errno)
                }
                offset += count
            }
        }
    }

    private static func writeOwnerOnlyFile(_ data: Data, at url: URL) throws {
        let descriptor = open(
            url.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            S_IRUSR | S_IWUSR
        )
        guard descriptor >= 0 else {
            throw DownloadBrokerError.posix(operation: "create owner-only file", code: errno)
        }
        do {
            try writeAll(data, descriptor: descriptor)
            guard fsync(descriptor) == 0 else {
                throw DownloadBrokerError.posix(operation: "fsync owner-only file", code: errno)
            }
            close(descriptor)
            try fsyncDirectory(url.deletingLastPathComponent())
        } catch {
            close(descriptor)
            unlink(url.path)
            throw error
        }
    }

    private static func atomicWriteOwnerOnly(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(
            ".\(url.lastPathComponent).\(randomToken()).tmp"
        )
        try writeOwnerOnlyFile(data, at: temporary)
        defer { unlink(temporary.path) }
        var status = stat()
        if lstat(url.path, &status) == 0 {
            guard (status.st_mode & S_IFMT) == S_IFREG,
                  status.st_uid == geteuid(), status.st_nlink == 1,
                  (status.st_mode & 0o077) == 0 else {
                throw DownloadBrokerError.insecureMetadataStore("existing store is not owner-only")
            }
            guard renamex_np(temporary.path, url.path, UInt32(RENAME_SWAP)) == 0 else {
                throw DownloadBrokerError.posix(operation: "replace destination token store", code: errno)
            }
            unlink(temporary.path)
        } else {
            guard errno == ENOENT else {
                throw DownloadBrokerError.posix(operation: "lstat destination token store", code: errno)
            }
            guard renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL)) == 0 else {
                throw DownloadBrokerError.posix(operation: "install destination token store", code: errno)
            }
        }
        try fsyncDirectory(url.deletingLastPathComponent())
    }

    private static func readOwnerOnlyFile(at url: URL, limit: Int) throws -> Data {
        var status = stat()
        guard lstat(url.path, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == geteuid(), status.st_nlink == 1,
              (status.st_mode & 0o077) == 0,
              status.st_size >= 0, status.st_size <= limit else {
            throw DownloadBrokerError.insecureMetadataStore("file is linked, oversized, or not owner-only")
        }
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw DownloadBrokerError.posix(operation: "open owner-only file", code: errno)
        }
        defer { close(descriptor) }
        var opened = stat()
        guard fstat(descriptor, &opened) == 0,
              opened.st_dev == status.st_dev, opened.st_ino == status.st_ino else {
            throw DownloadBrokerError.insecureMetadataStore("file changed during validation")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        return try handle.readToEnd() ?? Data()
    }
}

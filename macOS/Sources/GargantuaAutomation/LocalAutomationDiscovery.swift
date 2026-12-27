import Darwin
import Foundation

public struct LocalAutomationDiscoveryRecord: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var instanceID: UUID
    public var processID: Int32
    public var endpoint: URL
    public var startedAt: Date

    public init(
        protocolVersion: Int = 1,
        instanceID: UUID,
        processID: Int32 = ProcessInfo.processInfo.processIdentifier,
        endpoint: URL,
        startedAt: Date = Date()
    ) {
        self.protocolVersion = protocolVersion
        self.instanceID = instanceID
        self.processID = processID
        self.endpoint = endpoint
        self.startedAt = startedAt
    }
}

public struct LocalAutomationDiscoveryResolution: Sendable, Equatable {
    public let record: LocalAutomationDiscoveryRecord
    public let fileURL: URL

    public init(record: LocalAutomationDiscoveryRecord, fileURL: URL) {
        self.record = record
        self.fileURL = fileURL
    }
}

public enum LocalAutomationDiscoveryError: Error, LocalizedError {
    case missing
    case insecure
    case stale
    case invalid
    case posix(Int32)

    public var errorDescription: String? {
        switch self {
        case .missing: "Gargantua automation discovery file is missing; start the app or pass --endpoint."
        case .insecure: "Gargantua automation discovery file is not owner-only."
        case .stale: "Gargantua automation discovery points to a process that is no longer running."
        case .invalid: "Gargantua automation discovery file is invalid."
        case let .posix(code): "Automation discovery I/O failed: \(String(cString: strerror(code)))"
        }
    }
}

public enum LocalAutomationDiscovery {
    public static func defaultURL() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return base.appendingPathComponent("Gargantua-v2/automation.json")
    }

    public static func load(from url: URL? = nil) throws -> LocalAutomationDiscoveryRecord {
        try resolve(from: url).record
    }

    /// Resolves both the normal development location and the signed App Sandbox container. This
    /// lets the non-sandboxed CLI discover a packaged app without placing credentials in the
    /// discovery record or weakening the app sandbox.
    public static func resolve(from url: URL? = nil) throws -> LocalAutomationDiscoveryResolution {
        if let url {
            return .init(record: try loadSingle(from: url), fileURL: url)
        }
        var resolutions: [LocalAutomationDiscoveryResolution] = []
        var preferredError: (any Error)?
        for candidate in try candidateURLs() {
            do {
                resolutions.append(.init(record: try loadSingle(from: candidate), fileURL: candidate))
            } catch LocalAutomationDiscoveryError.missing {
                continue
            } catch LocalAutomationDiscoveryError.stale {
                if preferredError == nil { preferredError = LocalAutomationDiscoveryError.stale }
            } catch {
                if preferredError == nil { preferredError = error }
            }
        }
        if let newest = resolutions.max(by: { $0.record.startedAt < $1.record.startedAt }) { return newest }
        if let preferredError { throw preferredError }
        throw LocalAutomationDiscoveryError.missing
    }

    public static func candidateURLs() throws -> [URL] {
        let normal = try defaultURL().standardizedFileURL
        let sandbox = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/org.gargantua.browser/Data/Library/Application Support/Gargantua-v2/automation.json")
            .standardizedFileURL
        return normal == sandbox ? [normal] : [normal, sandbox]
    }

    private static func loadSingle(from url: URL) throws -> LocalAutomationDiscoveryRecord {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0 else {
            if errno == ENOENT { throw LocalAutomationDiscoveryError.missing }
            throw LocalAutomationDiscoveryError.posix(errno)
        }
        guard (metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_uid == geteuid(),
              metadata.st_nlink == 1,
              (metadata.st_mode & 0o077) == 0,
              metadata.st_size > 0,
              metadata.st_size <= 16 * 1_024 else {
            throw LocalAutomationDiscoveryError.insecure
        }
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw LocalAutomationDiscoveryError.posix(errno) }
        defer { close(descriptor) }
        var openedMetadata = stat()
        guard fstat(descriptor, &openedMetadata) == 0 else {
            throw LocalAutomationDiscoveryError.posix(errno)
        }
        guard openedMetadata.st_dev == metadata.st_dev,
              openedMetadata.st_ino == metadata.st_ino,
              (openedMetadata.st_mode & S_IFMT) == S_IFREG,
              openedMetadata.st_uid == geteuid(),
              openedMetadata.st_nlink == 1,
              (openedMetadata.st_mode & 0o077) == 0,
              openedMetadata.st_size > 0,
              openedMetadata.st_size <= 16 * 1_024 else {
            throw LocalAutomationDiscoveryError.insecure
        }
        let bytes = try readExactly(descriptor, count: Int(openedMetadata.st_size))
        guard let record = try? JSONDecoder().decode(LocalAutomationDiscoveryRecord.self, from: Data(bytes)),
              record.protocolVersion == 1,
              record.endpoint.scheme == "http",
              ["127.0.0.1", "localhost", "::1"].contains(record.endpoint.host?.lowercased() ?? "") else {
            throw LocalAutomationDiscoveryError.invalid
        }
        guard kill(record.processID, 0) == 0 || errno == EPERM else { throw LocalAutomationDiscoveryError.stale }
        return record
    }

    public static func write(_ record: LocalAutomationDiscoveryRecord, to url: URL? = nil) throws {
        let url = try url ?? defaultURL()
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let temporary = directory.appendingPathComponent(".automation.\(UUID().uuidString).tmp")
        let descriptor = open(
            temporary.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            S_IRUSR | S_IWUSR
        )
        guard descriptor >= 0 else { throw LocalAutomationDiscoveryError.posix(errno) }
        var isClosed = false
        var shouldRemoveTemporary = true
        defer {
            if !isClosed { close(descriptor) }
            if shouldRemoveTemporary { unlink(temporary.path) }
        }
        do {
            let data = try JSONEncoder().encode(record)
            try writeAll(data, to: descriptor)
            guard fsync(descriptor) == 0 else {
                throw LocalAutomationDiscoveryError.posix(errno)
            }
            guard close(descriptor) == 0 else { throw LocalAutomationDiscoveryError.posix(errno) }
            isClosed = true
            guard rename(temporary.path, url.path) == 0 else {
                throw LocalAutomationDiscoveryError.posix(errno)
            }
            shouldRemoveTemporary = false
        } catch {
            throw error
        }
    }

    public static func remove(ifOwnedBy instanceID: UUID, from url: URL? = nil) {
        guard let resolution = try? resolve(from: url), resolution.record.instanceID == instanceID else { return }
        unlink(resolution.fileURL.path)
    }

    private static func readExactly(_ descriptor: Int32, count: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let amount = bytes.withUnsafeMutableBytes { buffer in
                Darwin.read(descriptor, buffer.baseAddress?.advanced(by: offset), count - offset)
            }
            if amount > 0 { offset += amount; continue }
            if amount < 0, errno == EINTR { continue }
            if amount < 0 { throw LocalAutomationDiscoveryError.posix(errno) }
            throw LocalAutomationDiscoveryError.invalid
        }
        return bytes
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) throws {
        var offset = 0
        try data.withUnsafeBytes { buffer in
            while offset < buffer.count {
                let amount = Darwin.write(
                    descriptor,
                    buffer.baseAddress?.advanced(by: offset),
                    buffer.count - offset
                )
                if amount > 0 { offset += amount; continue }
                if amount < 0, errno == EINTR { continue }
                if amount < 0 { throw LocalAutomationDiscoveryError.posix(errno) }
                throw LocalAutomationDiscoveryError.invalid
            }
        }
    }
}

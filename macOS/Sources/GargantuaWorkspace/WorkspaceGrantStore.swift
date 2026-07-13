import Darwin
import Foundation

/// Owner-only persistence for user-selected workspace grants. Security-scoped bookmark payloads
/// are never exposed through the automation API; only this broker-owned file stores them.
public struct WorkspaceGrantStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func load() throws -> [WorkspaceGrant] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let descriptor = open(fileURL.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw WorkspaceError.permissionDenied }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == getuid(),
              status.st_nlink == 1,
              (status.st_mode & 0o077) == 0,
              status.st_size >= 0,
              status.st_size <= 16 * 1_024 * 1_024
        else { throw WorkspaceError.permissionDenied }
        let data = try handle.readToEnd() ?? Data()
        return try JSONDecoder().decode([WorkspaceGrant].self, from: data)
    }

    public func save(_ grants: [WorkspaceGrant]) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(grants.sorted { $0.id.rawValue < $1.id.rawValue })
        let temporary = directory.appendingPathComponent(".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: temporary)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            var status = stat()
            guard lstat(fileURL.path, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else {
                throw WorkspaceError.permissionDenied
            }
            _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: fileURL)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}

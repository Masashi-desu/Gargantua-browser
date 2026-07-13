import Darwin
import Foundation
import Security

public enum SecureTokenFileError: Error, LocalizedError {
    case insecureExistingFile(String)
    case invalidToken
    case randomGenerationFailed
    case posix(operation: String, code: Int32)

    public var errorDescription: String? {
        switch self {
        case let .insecureExistingFile(reason): "Refusing insecure automation token file: \(reason)"
        case .invalidToken: "The automation token file does not contain a valid token."
        case .randomGenerationFailed: "Secure random token generation failed."
        case let .posix(operation, code): "\(operation) failed: \(String(cString: strerror(code)))"
        }
    }
}

/// Owner-only token-file helper for unsigned development builds. It never follows symlinks and
/// creates the file at mode 0600 in the same `open(2)` operation, avoiding a writable mode window.
public enum SecureTokenFile {
    public static func loadOrCreate(at url: URL) throws -> String {
        let path = url.standardizedFileURL.path
        let directory = url.deletingLastPathComponent().standardizedFileURL
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        if lstatExists(path) { return try readValidated(path: path) }

        var random = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else {
            throw SecureTokenFileError.randomGenerationFailed
        }
        let token = Data(random).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        if descriptor < 0 {
            if errno == EEXIST { return try readValidated(path: path) }
            throw SecureTokenFileError.posix(operation: "open token file", code: errno)
        }
        do {
            try writeAll(Data((token + "\n").utf8), to: descriptor)
            guard fsync(descriptor) == 0 else {
                throw SecureTokenFileError.posix(operation: "fsync token file", code: errno)
            }
            close(descriptor)
            return token
        } catch {
            close(descriptor)
            unlink(path)
            throw error
        }
    }

    private static func readValidated(path: String) throws -> String {
        var metadata = stat()
        guard lstat(path, &metadata) == 0 else {
            throw SecureTokenFileError.posix(operation: "lstat token file", code: errno)
        }
        guard (metadata.st_mode & S_IFMT) == S_IFREG else {
            throw SecureTokenFileError.insecureExistingFile("not a regular file")
        }
        guard metadata.st_uid == geteuid() else {
            throw SecureTokenFileError.insecureExistingFile("not owned by the current user")
        }
        guard metadata.st_nlink == 1 else {
            throw SecureTokenFileError.insecureExistingFile("unexpected hard links")
        }
        guard (metadata.st_mode & 0o077) == 0 else {
            throw SecureTokenFileError.insecureExistingFile("group/world permissions are present")
        }
        guard metadata.st_size > 0, metadata.st_size <= 4_096 else {
            throw SecureTokenFileError.insecureExistingFile("unexpected size")
        }

        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw SecureTokenFileError.posix(operation: "open token file", code: errno)
        }
        defer { close(descriptor) }
        var openedMetadata = stat()
        guard fstat(descriptor, &openedMetadata) == 0,
              openedMetadata.st_dev == metadata.st_dev,
              openedMetadata.st_ino == metadata.st_ino else {
            throw SecureTokenFileError.insecureExistingFile("file changed during validation")
        }
        var bytes = [UInt8](repeating: 0, count: Int(openedMetadata.st_size))
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeMutableBytes { buffer in
                Darwin.read(
                    descriptor,
                    buffer.baseAddress!.advanced(by: offset),
                    buffer.count - offset
                )
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw SecureTokenFileError.posix(operation: "read token file", code: errno)
            }
            if count == 0 { break }
            offset += count
        }
        let token = String(decoding: bytes.prefix(offset), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.utf8.count >= 32,
              token.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else {
            throw SecureTokenFileError.invalidToken
        }
        return token
    }

    private static func lstatExists(_ path: String) -> Bool {
        var metadata = stat()
        if lstat(path, &metadata) == 0 { return true }
        return errno != ENOENT
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw SecureTokenFileError.posix(operation: "write token file", code: errno)
                }
                offset += count
            }
        }
    }
}

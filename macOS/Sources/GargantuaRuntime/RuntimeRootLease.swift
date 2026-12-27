import Darwin
import Foundation

enum RuntimeRootOwnershipError: Error, LocalizedError, Equatable, Sendable {
    case alreadyOwned
    case insecureRoot(String)
    case posix(operation: String, code: Int32)

    var errorDescription: String? {
        switch self {
        case .alreadyOwned:
            "Another Gargantua Runtime already owns this data root. Connect through its automation gateway instead."
        case let .insecureRoot(reason):
            "The Gargantua data root ownership lock is insecure: \(reason)."
        case let .posix(operation, code):
            "The Gargantua data root ownership lock failed during \(operation): \(String(cString: strerror(code)))."
        }
    }
}

/// Keeps one advisory lock file description alive for every Runtime using a root in this process.
/// SQLite still serializes transactions, but this lease prevents separate Core snapshots in
/// different processes from writing stale state or treating live download staging as orphaned.
final class RuntimeRootLease: @unchecked Sendable {
    private struct RegistryEntry {
        var descriptor: Int32
    }

    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var registryProcessID = getpid()
    nonisolated(unsafe) private static var registry: [String: RegistryEntry] = [:]

    private let key: String

    private init(key: String) {
        self.key = key
    }

    static func acquire(root: URL) throws -> RuntimeRootLease {
        // Foundation normalizes /private/var to /var only for an existing
        // path. Compare both spellings after mkdir; keep the no-symlink check.
        try prepareRootIfNeeded(root.standardizedFileURL)
        let standardizedRoot = root.standardizedFileURL
        let resolvedRoot = standardizedRoot.resolvingSymlinksInPath()
        var rootMetadata = stat()
        guard standardizedRoot.path == resolvedRoot.path,
              lstat(standardizedRoot.path, &rootMetadata) == 0,
              (rootMetadata.st_mode & S_IFMT) == S_IFDIR,
              rootMetadata.st_uid == geteuid(),
              (rootMetadata.st_mode & 0o077) == 0 else {
            throw RuntimeRootOwnershipError.insecureRoot(
                "root is linked, not owned by the current user, or not mode 0700"
            )
        }

        let key = resolvedRoot.path
        registryLock.lock()
        defer { registryLock.unlock() }
        resetInheritedRegistryAfterForkIfNeeded()
        if registry[key] != nil {
            throw RuntimeRootOwnershipError.alreadyOwned
        }

        let lockPath = resolvedRoot.appendingPathComponent(".runtime.lock", isDirectory: false).path
        let descriptor = open(
            lockPath,
            O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC,
            S_IRUSR | S_IWUSR
        )
        guard descriptor >= 0 else {
            throw RuntimeRootOwnershipError.posix(operation: "open", code: errno)
        }
        do {
            var metadata = stat()
            guard fstat(descriptor, &metadata) == 0 else {
                throw RuntimeRootOwnershipError.posix(operation: "fstat", code: errno)
            }
            guard (metadata.st_mode & S_IFMT) == S_IFREG,
                  metadata.st_uid == geteuid(),
                  metadata.st_nlink == 1,
                  (metadata.st_mode & 0o077) == 0 else {
                throw RuntimeRootOwnershipError.insecureRoot(
                    "lock file is linked, not owner-only, or not a regular file"
                )
            }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                if errno == EWOULDBLOCK || errno == EAGAIN {
                    throw RuntimeRootOwnershipError.alreadyOwned
                }
                throw RuntimeRootOwnershipError.posix(operation: "flock", code: errno)
            }
            registry[key] = RegistryEntry(descriptor: descriptor)
            return RuntimeRootLease(key: key)
        } catch {
            close(descriptor)
            throw error
        }
    }

    deinit {
        Self.registryLock.lock()
        defer { Self.registryLock.unlock() }
        Self.resetInheritedRegistryAfterForkIfNeeded()
        guard let entry = Self.registry.removeValue(forKey: key) else { return }
        flock(entry.descriptor, LOCK_UN)
        close(entry.descriptor)
    }

    private static func prepareRootIfNeeded(_ root: URL) throws {
        var metadata = stat()
        if lstat(root.path, &metadata) == 0 { return }
        guard errno == ENOENT else {
            throw RuntimeRootOwnershipError.posix(operation: "lstat", code: errno)
        }
        guard mkdir(root.path, S_IRWXU) == 0 || errno == EEXIST else {
            throw RuntimeRootOwnershipError.posix(operation: "mkdir", code: errno)
        }
    }

    private static func resetInheritedRegistryAfterForkIfNeeded() {
        let currentProcessID = getpid()
        guard registryProcessID != currentProcessID else { return }
        for entry in registry.values { close(entry.descriptor) }
        registry.removeAll()
        registryProcessID = currentProcessID
    }
}

import Darwin
import Foundation
import GargantuaCore

public actor WorkspaceService {
    public struct RevocationToken: Sendable, Hashable {
        fileprivate let transactionID: UUID
    }

    /// Keeps the authority for a workspace attached to the directory object selected by the user,
    /// rather than to a pathname which can later be replaced by a symlink. Every descendant is
    /// opened relative to this descriptor with `O_NOFOLLOW` and must remain on the root device.
    private final class RootDirectory: @unchecked Sendable {
        let descriptor: Int32
        let device: dev_t
        let inode: ino_t
        var persistentDeviceID: UInt64 { UInt64(bitPattern: Int64(device)) }
        var persistentInodeID: UInt64 { UInt64(inode) }

        init(url: URL) throws {
            descriptor = Darwin.open(
                url.path,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            )
            guard descriptor >= 0 else { throw WorkspaceError.pathEscapesRoot }

            var information = stat()
            guard fstat(descriptor, &information) == 0,
                  Self.fileType(information.st_mode) == S_IFDIR else {
                Darwin.close(descriptor)
                throw WorkspaceError.pathEscapesRoot
            }
            device = information.st_dev
            inode = information.st_ino
        }

        deinit { Darwin.close(descriptor) }

        private static func fileType(_ mode: mode_t) -> mode_t { mode & S_IFMT }
    }

    private final class DirectoryDescriptor {
        private var descriptor: Int32?
        var value: Int32 { descriptor! }

        init(_ value: Int32) { descriptor = value }

        func relinquish() -> Int32 {
            let result = descriptor!
            descriptor = nil
            return result
        }

        deinit {
            if let descriptor { Darwin.close(descriptor) }
        }
    }

    private struct RevokedAuthority {
        let grant: WorkspaceGrant
        let rootDirectory: RootDirectory?
        let securityScopedRoot: URL?
        let wasUnavailable: Bool
    }

    private var grants: [WorkspaceID: WorkspaceGrant] = [:]
    private var rootDirectories: [WorkspaceID: RootDirectory] = [:]
    private var securityScopedRoots: [WorkspaceID: URL] = [:]
    private var unavailableWorkspaceIDs: Set<WorkspaceID> = []
    private var pendingRevocationIDs: Set<WorkspaceID> = []
    private var revokedAuthorities: [UUID: RevokedAuthority] = [:]
    private let maximumFileBytes: Int
    /// A deterministic race hook used only by the boundary regression suite. It runs after the
    /// parent directory descriptor has been acquired and before the final component is opened.
    private var pathOperationHookForTesting: (@Sendable () throws -> Void)?

    public init(maximumFileBytes: Int = 16 * 1_024 * 1_024) {
        self.maximumFileBytes = maximumFileBytes
    }

    @discardableResult
    public func register(_ grant: WorkspaceGrant) throws -> WorkspaceGrant {
        guard !grant.id.rawValue.isEmpty,
              grant.id.rawValue.count <= 128,
              grant.id.rawValue.allSatisfy({ $0.isLetter || $0.isNumber || "-_.".contains($0) })
        else { throw WorkspaceError.invalidWorkspaceIdentifier }
        guard grants[grant.id] == nil,
              !pendingRevocationIDs.contains(grant.id),
              !revokedAuthorities.values.contains(where: { $0.grant.id == grant.id }) else {
            throw WorkspaceError.workspaceAlreadyRegistered
        }
        guard !grant.requiresReselection else { throw WorkspaceError.staleSecurityScopedBookmark }

        var scopedURL: URL?
        let selectedRoot: URL
        if let bookmarkData = grant.bookmarkData {
            var stale = false
            let bookmarked = try URL(
                resolvingBookmarkData: bookmarkData,
                options: [.withSecurityScope, .withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            )
            guard !stale else { throw WorkspaceError.staleSecurityScopedBookmark }
            selectedRoot = bookmarked
            if bookmarked.startAccessingSecurityScopedResource() { scopedURL = bookmarked }
        } else {
            selectedRoot = grant.root
        }
        let root = selectedRoot.standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            if let scopedURL { scopedURL.stopAccessingSecurityScopedResource() }
            throw CocoaError(.fileNoSuchFile)
        }
        let rootDirectory: RootDirectory
        do {
            rootDirectory = try RootDirectory(url: root)
        } catch {
            if let scopedURL { scopedURL.stopAccessingSecurityScopedResource() }
            throw error
        }
        switch (grant.rootDeviceID, grant.rootInodeID) {
        case (nil, nil):
            break
        case let (expectedDevice?, expectedInode?):
            guard expectedDevice == rootDirectory.persistentDeviceID,
                  expectedInode == rootDirectory.persistentInodeID else {
                if let scopedURL { scopedURL.stopAccessingSecurityScopedResource() }
                throw WorkspaceError.staleSecurityScopedBookmark
            }
        default:
            if let scopedURL { scopedURL.stopAccessingSecurityScopedResource() }
            throw WorkspaceError.staleSecurityScopedBookmark
        }
        if let previous = securityScopedRoots.removeValue(forKey: grant.id) {
            previous.stopAccessingSecurityScopedResource()
        }
        if let scopedURL { securityScopedRoots[grant.id] = scopedURL }
        rootDirectories[grant.id] = rootDirectory
        unavailableWorkspaceIDs.remove(grant.id)
        let enriched = WorkspaceGrant(
            id: grant.id,
            profileID: grant.profileID,
            root: root,
            permissions: grant.permissions,
            bookmarkData: grant.bookmarkData,
            rootDeviceID: rootDirectory.persistentDeviceID,
            rootInodeID: rootDirectory.persistentInodeID,
            requiresReselection: false,
            displayName: grant.displayName,
            createdAt: grant.createdAt
        )
        grants[grant.id] = enriched
        return enriched
    }

    @discardableResult
    public func revoke(_ id: WorkspaceID) -> WorkspaceGrant? {
        guard !pendingRevocationIDs.contains(id) else { return nil }
        securityScopedRoots.removeValue(forKey: id)?.stopAccessingSecurityScopedResource()
        rootDirectories.removeValue(forKey: id)
        unavailableWorkspaceIDs.remove(id)
        return grants.removeValue(forKey: id)
    }

    /// Retains metadata for a stale/missing user-selected root so the native UI can show and
    /// revoke it. File operations remain denied until the user selects the root again.
    public func retainUnavailable(_ grant: WorkspaceGrant) {
        guard grants[grant.id] == nil, !pendingRevocationIDs.contains(grant.id) else { return }
        securityScopedRoots.removeValue(forKey: grant.id)?.stopAccessingSecurityScopedResource()
        rootDirectories.removeValue(forKey: grant.id)
        grants[grant.id] = WorkspaceGrant(
            id: grant.id,
            profileID: grant.profileID,
            root: grant.root,
            permissions: grant.permissions,
            bookmarkData: grant.bookmarkData,
            rootDeviceID: grant.rootDeviceID,
            rootInodeID: grant.rootInodeID,
            requiresReselection: true,
            displayName: grant.displayName,
            createdAt: grant.createdAt
        )
        unavailableWorkspaceIDs.insert(grant.id)
    }

    /// Mutates only user-facing grant metadata. The directory descriptor, security-scope lifetime,
    /// profile, root, bookmark and persistent identity remain attached to the original authority.
    @discardableResult
    public func updateMetadata(
        _ id: WorkspaceID,
        permissions: WorkspacePermission,
        displayName: String
    ) throws -> WorkspaceGrant {
        guard !pendingRevocationIDs.contains(id), let existing = grants[id] else {
            throw WorkspaceError.unknownWorkspace
        }
        let updated = WorkspaceGrant(
            id: existing.id,
            profileID: existing.profileID,
            root: existing.root,
            permissions: permissions,
            bookmarkData: existing.bookmarkData,
            rootDeviceID: existing.rootDeviceID,
            rootInodeID: existing.rootInodeID,
            requiresReselection: existing.requiresReselection,
            displayName: displayName,
            createdAt: existing.createdAt
        )
        grants[id] = updated
        return updated
    }

    /// Removes a grant from all content APIs while retaining its exact descriptor authority until
    /// persistence commits. Rollback restores the same objects without reopening the pathname.
    public func beginRevocation(_ id: WorkspaceID) throws -> RevocationToken {
        guard !pendingRevocationIDs.contains(id), let grant = grants.removeValue(forKey: id) else {
            throw WorkspaceError.unknownWorkspace
        }
        let transactionID = UUID()
        pendingRevocationIDs.insert(id)
        revokedAuthorities[transactionID] = RevokedAuthority(
            grant: grant,
            rootDirectory: rootDirectories.removeValue(forKey: id),
            securityScopedRoot: securityScopedRoots.removeValue(forKey: id),
            wasUnavailable: unavailableWorkspaceIDs.remove(id) != nil
        )
        return RevocationToken(transactionID: transactionID)
    }

    @discardableResult
    public func commitRevocation(_ token: RevocationToken) -> Bool {
        guard let authority = revokedAuthorities.removeValue(forKey: token.transactionID) else { return false }
        pendingRevocationIDs.remove(authority.grant.id)
        authority.securityScopedRoot?.stopAccessingSecurityScopedResource()
        return true
    }

    @discardableResult
    public func rollbackRevocation(_ token: RevocationToken) -> Bool {
        guard let authority = revokedAuthorities[token.transactionID],
              grants[authority.grant.id] == nil else { return false }
        revokedAuthorities.removeValue(forKey: token.transactionID)
        pendingRevocationIDs.remove(authority.grant.id)
        grants[authority.grant.id] = authority.grant
        if let rootDirectory = authority.rootDirectory {
            rootDirectories[authority.grant.id] = rootDirectory
        }
        if let securityScopedRoot = authority.securityScopedRoot {
            securityScopedRoots[authority.grant.id] = securityScopedRoot
        }
        if authority.wasUnavailable { unavailableWorkspaceIDs.insert(authority.grant.id) }
        return true
    }

    func setPathOperationHookForTesting(_ hook: (@Sendable () throws -> Void)?) {
        pathOperationHookForTesting = hook
    }

    public func isAvailable(_ id: WorkspaceID) -> Bool {
        grants[id] != nil && !unavailableWorkspaceIDs.contains(id)
    }

    public func grants(profileID: ProfileID? = nil) -> [WorkspaceGrant] {
        grants.values
            .filter { profileID == nil || $0.profileID == profileID }
            .sorted { lhs, rhs in
                lhs.createdAt == rhs.createdAt ? lhs.id.rawValue < rhs.id.rawValue : lhs.createdAt < rhs.createdAt
            }
    }

    @discardableResult
    public func revoke(profileID: ProfileID) -> [WorkspaceGrant] {
        let removed = grants.values.filter { $0.profileID == profileID }
        for grant in removed { _ = revoke(grant.id) }
        return removed
    }

    public func list(_ id: WorkspaceID, at relativePath: String = "", limit: Int = 2_000) throws -> [WorkspaceEntry] {
        let access = try authorizedRoot(id, requires: .list)
        let normalized = try Self.normalizedRelativePath(relativePath)
        let directory = try openDirectory(
            root: access.root,
            components: Self.components(normalized),
            createMissing: false
        )
        return try entries(
            in: directory.value,
            relativeBase: normalized,
            root: access.root,
            limit: max(0, limit)
        )
    }

    /// Returns a bounded recursive file tree. Symbolic links are represented but never traversed.
    public func tree(
        _ id: WorkspaceID,
        at relativePath: String = "",
        maximumDepth: Int = 8,
        limit: Int = 2_000
    ) throws -> [WorkspaceEntry] {
        guard maximumDepth >= 0, limit >= 0 else { throw WorkspaceError.invalidRelativePath }
        let access = try authorizedRoot(id, requires: .list)
        let normalized = try Self.normalizedRelativePath(relativePath)
        let initial = try openDirectory(
            root: access.root,
            components: Self.components(normalized),
            createMissing: false
        )
        var pending: [(DirectoryDescriptor, String, Int)] = [(initial, normalized, 0)]
        var result: [WorkspaceEntry] = []
        while let (directory, base, depth) = pending.popLast(), result.count < limit {
            let children = try entryRecords(in: directory.value, root: access.root)
            for child in children {
                if result.count >= limit { break }
                let relative = Self.join(base, child.name)
                result.append(workspaceEntry(relativePath: relative, record: child))
                if depth < maximumDepth, child.kind == .directory,
                   let opened = try? openChildDirectory(
                       parent: directory.value,
                       name: child.name,
                       root: access.root,
                       expectedInode: child.information.st_ino
                   ) {
                    pending.append((opened, relative, depth + 1))
                }
            }
        }
        return result
    }

    public func read(_ id: WorkspaceID, relativePath: String) throws -> Data {
        let access = try authorizedRoot(id, requires: .read)
        let path = try filePath(relativePath)
        let parent = try openDirectory(
            root: access.root,
            components: path.parentComponents,
            createMissing: false
        )
        try pathOperationHookForTesting?()
        let descriptor = try openRegularFile(
            parent: parent.value,
            name: path.name,
            root: access.root,
            flags: O_RDONLY
        )
        defer { Darwin.close(descriptor) }
        return try readBounded(descriptor, root: access.root)
    }

    public func write(_ id: WorkspaceID, relativePath: String, data: Data, atomically: Bool = true) throws {
        guard data.count <= maximumFileBytes else { throw WorkspaceError.payloadTooLarge }
        // Writes are always atomic at the broker boundary, even when a legacy caller passes false.
        // The temporary inode is owner-private and lives in the already-opened destination parent.
        _ = atomically
        let access = try authorizedRoot(id, requires: .write)
        let path = try filePath(relativePath)
        let parent = try openDirectory(
            root: access.root,
            components: path.parentComponents,
            createMissing: true
        )
        try pathOperationHookForTesting?()
        let existingMode = try validateReplaceableDestination(
            parent: parent.value,
            name: path.name,
            root: access.root
        )

        let temporaryName = ".gargantua-write-\(UUID().uuidString.lowercased())"
        let temporary = try withFileSystemName(temporaryName) { pointer in
            Darwin.openat(
                parent.value,
                pointer,
                O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
                S_IRUSR | S_IWUSR
            )
        }
        guard temporary >= 0 else { throw posixError() }
        var shouldRemoveTemporary = true
        defer {
            Darwin.close(temporary)
            if shouldRemoveTemporary {
                _ = temporaryName.withCString { unlinkat(parent.value, $0, 0) }
            }
        }

        try validateOpenedRegularFile(temporary, root: access.root)
        try writeAll(data, to: temporary)
        if let existingMode {
            guard fchmod(temporary, existingMode & mode_t(0o777)) == 0 else { throw posixError() }
        }
        guard fsync(temporary) == 0 else { throw posixError() }
        try validateOpenedRegularFile(temporary, root: access.root)
        let renameResult = try withTwoFileSystemNames(temporaryName, path.name) { temporaryPointer, targetPointer in
            renameat(parent.value, temporaryPointer, parent.value, targetPointer)
        }
        guard renameResult == 0 else { throw posixError() }
        shouldRemoveTemporary = false
        guard fsync(parent.value) == 0 else { throw posixError() }
    }

    public func search(
        _ id: WorkspaceID,
        at relativePath: String = "",
        query: String,
        fileExtensions: Set<String> = [],
        limit: Int = 500
    ) throws -> [WorkspaceSearchMatch] {
        let access = try authorizedRoot(id, requires: .search)
        guard !query.isEmpty else { return [] }
        let normalized = try Self.normalizedRelativePath(relativePath)
        let initial = try openDirectory(
            root: access.root,
            components: Self.components(normalized),
            createMissing: false
        )
        var pending: [(DirectoryDescriptor, String)] = [(initial, normalized)]
        var matches: [WorkspaceSearchMatch] = []
        while let (directory, base) = pending.popLast(), matches.count < max(0, limit) {
            for record in try entryRecords(in: directory.value, root: access.root) {
                let relative = Self.join(base, record.name)
                if record.kind == .directory,
                   let opened = try? openChildDirectory(
                       parent: directory.value,
                       name: record.name,
                       root: access.root,
                       expectedInode: record.information.st_ino
                   ) {
                    pending.append((opened, relative))
                    continue
                }
                guard record.kind == .regular,
                      Int64(record.information.st_size) <= Int64(maximumFileBytes) else { continue }
                let fileExtension = (record.name as NSString).pathExtension.lowercased()
                if !fileExtensions.isEmpty, !fileExtensions.contains(fileExtension) { continue }
                guard let descriptor = try? openRegularFile(
                    parent: directory.value,
                    name: record.name,
                    root: access.root,
                    flags: O_RDONLY,
                    expectedInode: record.information.st_ino
                ) else { continue }
                let data: Data
                do { data = try readBounded(descriptor, root: access.root) }
                catch { Darwin.close(descriptor); continue }
                Darwin.close(descriptor)
                guard let text = String(data: data, encoding: .utf8) else { continue }
                for (lineIndex, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                    let lineText = String(line)
                    guard let range = lineText.range(
                        of: query,
                        options: [.caseInsensitive, .diacriticInsensitive]
                    ) else { continue }
                    matches.append(WorkspaceSearchMatch(
                        relativePath: relative,
                        line: lineIndex + 1,
                        column: lineText.distance(from: lineText.startIndex, to: range.lowerBound) + 1,
                        preview: String(lineText.prefix(300))
                    ))
                    if matches.count >= max(0, limit) { break }
                }
            }
        }
        return matches
    }

    public func unifiedDiff(
        _ id: WorkspaceID,
        relativePath: String,
        replacement: String
    ) throws -> String {
        let original = String(decoding: try read(id, relativePath: relativePath), as: UTF8.self)
        let oldLines = original.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let newLines = replacement.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var output = ["--- a/\(relativePath)", "+++ b/\(relativePath)", "@@ -1,\(oldLines.count) +1,\(newLines.count) @@"]
        let count = max(oldLines.count, newLines.count)
        for index in 0..<count {
            let old = index < oldLines.count ? oldLines[index] : nil
            let new = index < newLines.count ? newLines[index] : nil
            if old == new { output.append(" " + (old ?? "")) }
            else {
                if let old { output.append("-" + old) }
                if let new { output.append("+" + new) }
            }
        }
        return output.joined(separator: "\n")
    }

    public func grant(_ id: WorkspaceID) -> WorkspaceGrant? { grants[id] }

    public func resolvedDirectory(
        _ id: WorkspaceID,
        relativePath: String = "",
        requires permission: WorkspacePermission
    ) throws -> URL {
        let access = try authorizedRoot(id, requires: permission)
        let normalized = try Self.normalizedRelativePath(relativePath)
        let directory = try openDirectory(
            root: access.root,
            components: Self.components(normalized),
            createMissing: false
        )
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(directory.value, F_GETPATH, &path) == 0 else { throw posixError() }
        let end = path.firstIndex(of: 0) ?? path.endIndex
        return URL(fileURLWithPath: String(decoding: path[..<end].map(UInt8.init(bitPattern:)), as: UTF8.self), isDirectory: true)
    }

    private func authorizedRoot(
        _ id: WorkspaceID,
        requires permission: WorkspacePermission
    ) throws -> (grant: WorkspaceGrant, root: RootDirectory) {
        guard let grant = grants[id] else { throw WorkspaceError.unknownWorkspace }
        guard !unavailableWorkspaceIDs.contains(id) else { throw WorkspaceError.staleSecurityScopedBookmark }
        guard grant.permissions.contains(permission) else { throw WorkspaceError.permissionDenied }
        guard let root = rootDirectories[id], try rootIdentityIsCurrent(root) else {
            throw WorkspaceError.staleSecurityScopedBookmark
        }
        return (grant, root)
    }

    private func rootIdentityIsCurrent(_ root: RootDirectory) throws -> Bool {
        var information = stat()
        guard fstat(root.descriptor, &information) == 0 else { throw posixError() }
        return Self.fileType(information.st_mode) == S_IFDIR
            && information.st_dev == root.device
            && information.st_ino == root.inode
    }

    private func openDirectory(
        root: RootDirectory,
        components: [String],
        createMissing: Bool
    ) throws -> DirectoryDescriptor {
        // `dup`/`F_DUPFD_CLOEXEC` would share the directory offset with the persistent authority
        // descriptor. Reopen `.` so every operation gets an independent open-file-description and
        // one `readdir` cannot leave later root enumerations at EOF.
        var current = try reopenDirectory(root.descriptor)

        for component in components {
            var opened = try withFileSystemName(component) { pointer in
                Darwin.openat(current.value, pointer, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            }
            if opened < 0, errno == ENOENT, createMissing {
                let createResult = try withFileSystemName(component) { pointer in
                    mkdirat(current.value, pointer, S_IRWXU)
                }
                guard createResult == 0 || errno == EEXIST else { throw posixError() }
                opened = try withFileSystemName(component) { pointer in
                    Darwin.openat(current.value, pointer, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                }
            }
            guard opened >= 0 else { throw pathError() }
            let next = DirectoryDescriptor(opened)
            try validateDirectory(next.value, root: root)
            current = next
        }
        return current
    }

    private func openChildDirectory(
        parent: Int32,
        name: String,
        root: RootDirectory,
        expectedInode: ino_t? = nil
    ) throws -> DirectoryDescriptor {
        let opened = try withFileSystemName(name) { pointer in
            Darwin.openat(parent, pointer, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard opened >= 0 else { throw pathError() }
        let directory = DirectoryDescriptor(opened)
        let information = try validateDirectory(directory.value, root: root)
        if let expectedInode, information.st_ino != expectedInode { throw WorkspaceError.pathEscapesRoot }
        return directory
    }

    @discardableResult
    private func validateDirectory(_ descriptor: Int32, root: RootDirectory) throws -> stat {
        var information = stat()
        guard fstat(descriptor, &information) == 0 else { throw posixError() }
        guard Self.fileType(information.st_mode) == S_IFDIR,
              information.st_dev == root.device else {
            // Mounts are a separate authority boundary. The initial implementation deliberately
            // refuses to cross devices until a grant can bind a second root identity explicitly.
            throw WorkspaceError.pathEscapesRoot
        }
        return information
    }

    private func openRegularFile(
        parent: Int32,
        name: String,
        root: RootDirectory,
        flags: Int32,
        expectedInode: ino_t? = nil
    ) throws -> Int32 {
        let descriptor = try withFileSystemName(name) { pointer in
            Darwin.openat(parent, pointer, flags | O_CLOEXEC | O_NOFOLLOW)
        }
        guard descriptor >= 0 else { throw pathError() }
        do {
            let information = try validateOpenedRegularFile(descriptor, root: root)
            if let expectedInode, information.st_ino != expectedInode {
                throw WorkspaceError.pathEscapesRoot
            }
            return descriptor
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    @discardableResult
    private func validateOpenedRegularFile(_ descriptor: Int32, root: RootDirectory) throws -> stat {
        var information = stat()
        guard fstat(descriptor, &information) == 0 else { throw posixError() }
        guard Self.fileType(information.st_mode) == S_IFREG else { throw WorkspaceError.notRegularFile }
        // A hard link cannot prove which pathname granted the inode's authority. Rejecting every
        // multi-link regular file is conservative, deterministic, and prevents an outside inode
        // from being smuggled into a selected tree.
        guard information.st_dev == root.device, information.st_nlink == 1 else {
            throw WorkspaceError.pathEscapesRoot
        }
        return information
    }

    private func validateReplaceableDestination(
        parent: Int32,
        name: String,
        root: RootDirectory
    ) throws -> mode_t? {
        var information = stat()
        let result = try withFileSystemName(name) { pointer in
            fstatat(parent, pointer, &information, AT_SYMLINK_NOFOLLOW)
        }
        if result < 0 {
            guard errno == ENOENT else { throw pathError() }
            return nil
        }
        guard Self.fileType(information.st_mode) == S_IFREG else {
            throw WorkspaceError.notRegularFile
        }
        guard information.st_dev == root.device, information.st_nlink == 1 else {
            throw WorkspaceError.pathEscapesRoot
        }
        return information.st_mode
    }

    private func readBounded(_ descriptor: Int32, root: RootDirectory) throws -> Data {
        let before = try validateOpenedRegularFile(descriptor, root: root)
        guard before.st_size >= 0, before.st_size <= off_t(maximumFileBytes) else {
            throw WorkspaceError.payloadTooLarge
        }
        var output = Data()
        output.reserveCapacity(Int(before.st_size))
        var buffer = [UInt8](repeating: 0, count: min(64 * 1_024, maximumFileBytes + 1))
        while true {
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(descriptor, bytes.baseAddress, bytes.count)
            }
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw posixError() }
            if count == 0 { break }
            guard output.count <= maximumFileBytes - count else { throw WorkspaceError.payloadTooLarge }
            output.append(buffer, count: count)
        }
        let after = try validateOpenedRegularFile(descriptor, root: root)
        guard after.st_ino == before.st_ino, after.st_dev == before.st_dev else {
            throw WorkspaceError.pathEscapesRoot
        }
        return output
    }

    private func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.write(
                    descriptor,
                    bytes.baseAddress?.advanced(by: offset),
                    bytes.count - offset
                )
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { throw posixError() }
                offset += written
            }
        }
    }

    private enum EntryKind {
        case directory
        case regular
        case symbolicLink
        case other
    }

    private struct EntryRecord {
        let name: String
        let kind: EntryKind
        let information: stat
    }

    private func entries(
        in directory: Int32,
        relativeBase: String,
        root: RootDirectory,
        limit: Int
    ) throws -> [WorkspaceEntry] {
        try entryRecords(in: directory, root: root).prefix(limit).map { record in
            workspaceEntry(relativePath: Self.join(relativeBase, record.name), record: record)
        }
    }

    private func entryRecords(in directory: Int32, root: RootDirectory) throws -> [EntryRecord] {
        let enumeration = try reopenDirectory(directory)
        let enumerationDescriptor = enumeration.relinquish()
        guard let stream = fdopendir(enumerationDescriptor) else {
            Darwin.close(enumerationDescriptor)
            throw posixError()
        }
        defer { closedir(stream) }
        var result: [EntryRecord] = []
        while let pointer = readdir(stream) {
            var entry = pointer.pointee
            let name = withUnsafePointer(to: &entry.d_name) { namePointer in
                namePointer.withMemoryRebound(to: CChar.self, capacity: Int(entry.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            guard name != ".", name != "..", !name.hasPrefix(".") else { continue }
            var information = stat()
            let status = try withFileSystemName(name) { namePointer in
                fstatat(directory, namePointer, &information, AT_SYMLINK_NOFOLLOW)
            }
            guard status == 0 else {
                if errno == ENOENT { continue }
                throw posixError()
            }
            guard information.st_dev == root.device else { continue }
            let type = Self.fileType(information.st_mode)
            let kind: EntryKind
            switch type {
            case S_IFDIR: kind = .directory
            case S_IFREG:
                // Do not advertise or consume a hard-linked inode through list/tree/search.
                guard information.st_nlink == 1 else { continue }
                kind = .regular
            case S_IFLNK: kind = .symbolicLink
            default: kind = .other
            }
            result.append(.init(name: name, kind: kind, information: information))
        }
        return result.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private func workspaceEntry(relativePath: String, record: EntryRecord) -> WorkspaceEntry {
        let seconds = TimeInterval(record.information.st_mtimespec.tv_sec)
        let nanoseconds = TimeInterval(record.information.st_mtimespec.tv_nsec) / 1_000_000_000
        return WorkspaceEntry(
            relativePath: relativePath,
            isDirectory: record.kind == .directory,
            isSymbolicLink: record.kind == .symbolicLink,
            byteCount: record.kind == .regular ? Int64(record.information.st_size) : nil,
            modifiedAt: Date(timeIntervalSince1970: seconds + nanoseconds)
        )
    }

    private func filePath(_ relativePath: String) throws -> (parentComponents: [String], name: String) {
        let normalized = try Self.normalizedRelativePath(relativePath)
        var components = Self.components(normalized)
        guard let name = components.popLast(), !name.isEmpty else { throw WorkspaceError.notRegularFile }
        return (components, name)
    }

    private static func components(_ normalizedPath: String) -> [String] {
        normalizedPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    private static func join(_ base: String, _ component: String) -> String {
        base.isEmpty ? component : base + "/" + component
    }

    private static func fileType(_ mode: mode_t) -> mode_t { mode & S_IFMT }

    private func reopenDirectory(_ descriptor: Int32) throws -> DirectoryDescriptor {
        let reopened = try withFileSystemName(".") { pointer in
            Darwin.openat(descriptor, pointer, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard reopened >= 0 else { throw pathError() }
        return DirectoryDescriptor(reopened)
    }

    private func pathError() -> any Error {
        switch errno {
        case ELOOP, ENOTDIR, EXDEV:
            WorkspaceError.pathEscapesRoot
        case ENOENT:
            CocoaError(.fileNoSuchFile)
        default:
            posixError()
        }
    }

    private func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private func withFileSystemName<T>(
        _ name: String,
        _ body: (UnsafePointer<CChar>) throws -> T
    ) throws -> T {
        try name.withCString(body)
    }

    private func withTwoFileSystemNames<T>(
        _ first: String,
        _ second: String,
        _ body: (UnsafePointer<CChar>, UnsafePointer<CChar>) throws -> T
    ) throws -> T {
        try first.withCString { firstPointer in
            try second.withCString { secondPointer in
                try body(firstPointer, secondPointer)
            }
        }
    }

    public nonisolated static func normalizedRelativePath(_ path: String) throws -> String {
        guard !path.contains("\0"), !path.hasPrefix("/"), !path.hasPrefix("~") else {
            throw WorkspaceError.pathEscapesRoot
        }
        var components: [Substring] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: true) {
            if component == "." { continue }
            guard component != ".." else { throw WorkspaceError.pathEscapesRoot }
            components.append(component)
        }
        return components.joined(separator: "/")
    }

}

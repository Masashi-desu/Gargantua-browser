import Foundation
import GargantuaCore

extension GargantuaRuntime {
    /// Imports a user-selected HTML/CSS/JavaScript dashboard into a profile-owned immutable
    /// revision. The caller supplies a directory selected by native UI; no dashboard/page bridge
    /// can call this API or choose an arbitrary destination path.
    @discardableResult
    public func importDashboardAssets(
        profileID: ProfileID,
        from sourceRoot: URL,
        requestedPermissions: Set<PermissionScope> = [
            .bookmarksRead, .historyRead, .workspaceRead, .workspaceWrite, .tabsRead,
            .structuredDataRead, .structuredDataWrite,
            .agentOperate,
        ]
    ) async throws -> DashboardDefinition {
        guard await core.profile(id: profileID) != nil else {
            throw BrowserCoreError.missingProfile(profileID)
        }
        let selected = sourceRoot.standardizedFileURL
        let selectedValues = try selected.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard selectedValues.isDirectory == true, selectedValues.isSymbolicLink != true else {
            throw GargantuaRuntimeError.boundaryViolation("Dashboard selection must be a directory, not a symbolic link")
        }
        let source = selected.resolvingSymlinksInPath()
        let didAccess = sourceRoot.startAccessingSecurityScopedResource()
        defer { if didAccess { sourceRoot.stopAccessingSecurityScopedResource() } }
        try Self.validateDashboardAssetTree(source)

        let revision = UUID().uuidString.lowercased()
        let revisionsRoot = profileStorageRoot(profileID)
            .appendingPathComponent("Dashboards/Revisions", isDirectory: true)
        try FileManager.default.createDirectory(at: revisionsRoot, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: revisionsRoot.path)
        let staging = revisionsRoot.appendingPathComponent(".staging-\(revision)", isDirectory: true)
        let destination = revisionsRoot.appendingPathComponent(revision, isDirectory: true)
        do {
            try FileManager.default.copyItem(at: source, to: staging)
            try Self.validateDashboardAssetTree(staging)
            try Self.hardenDashboardAssetPermissions(staging)
            try FileManager.default.moveItem(at: staging, to: destination)
            do {
                return try await configureDashboard(
                    profileID: profileID,
                    assetRevision: revision,
                    requestedPermissions: requestedPermissions
                )
            } catch {
                try? FileManager.default.removeItem(at: destination)
                throw error
            }
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    private nonisolated static func validateDashboardAssetTree(_ root: URL) throws {
        let rootValues = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard rootValues.isDirectory == true, rootValues.isSymbolicLink != true else {
            throw GargantuaRuntimeError.boundaryViolation("Dashboard package must be a directory, not a symbolic link")
        }
        let entryPoint = root.appendingPathComponent("index.html", isDirectory: false)
        let entryValues = try entryPoint.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard entryValues.isRegularFile == true, entryValues.isSymbolicLink != true else {
            throw GargantuaRuntimeError.boundaryViolation("Dashboard package requires a regular index.html")
        }
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [
                .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
            ],
            options: [.skipsPackageDescendants]
        ) else {
            throw GargantuaRuntimeError.boundaryViolation("Dashboard package cannot be enumerated")
        }
        var itemCount = 0
        var totalBytes: Int64 = 0
        for case let item as URL in enumerator {
            itemCount += 1
            guard itemCount <= 10_000 else {
                throw GargantuaRuntimeError.boundaryViolation("Dashboard package exceeds 10,000 items")
            }
            let values = try item.resourceValues(forKeys: [
                .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
            ])
            guard values.isSymbolicLink != true else {
                throw GargantuaRuntimeError.boundaryViolation("Dashboard package cannot contain symbolic links")
            }
            if values.isDirectory == true { continue }
            guard values.isRegularFile == true else {
                throw GargantuaRuntimeError.boundaryViolation("Dashboard package contains a non-regular file")
            }
            let size = Int64(values.fileSize ?? 0)
            guard size <= 16 * 1_024 * 1_024 else {
                throw GargantuaRuntimeError.boundaryViolation("A dashboard asset exceeds 16 MiB")
            }
            totalBytes += size
            guard totalBytes <= 64 * 1_024 * 1_024 else {
                throw GargantuaRuntimeError.boundaryViolation("Dashboard package exceeds 64 MiB")
            }
        }
    }

    private nonisolated static func hardenDashboardAssetPermissions(_ root: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: []
        ) else { return }
        for case let item as URL in enumerator {
            let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if values.isDirectory == true {
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: item.path)
            } else if values.isRegularFile == true {
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: item.path)
            }
        }
    }
}

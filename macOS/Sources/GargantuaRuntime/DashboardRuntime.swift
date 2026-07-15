import Foundation
import GargantuaCore

public struct ProfileDashboardSource: Hashable, Sendable, Identifiable {
    public static let defaultAssetRevision = "source-default"

    public var displayName: String
    public var relativePath: String
    public var assetRevision: String
    public var rootURL: URL
    public var isDefault: Bool
    public var isSelected: Bool
    public var isValid: Bool

    public var id: String { assetRevision }

    public init(
        displayName: String,
        relativePath: String,
        assetRevision: String,
        rootURL: URL,
        isDefault: Bool,
        isSelected: Bool,
        isValid: Bool
    ) {
        self.displayName = displayName
        self.relativePath = relativePath
        self.assetRevision = assetRevision
        self.rootURL = rootURL
        self.isDefault = isDefault
        self.isSelected = isSelected
        self.isValid = isValid
    }

    public static func assetRevision(forDirectoryName name: String) -> String {
        if name == "Default" { return defaultAssetRevision }
        let encoded = Data(name.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "source-\(encoded)"
    }

    public static func directDirectoryName(forAssetRevision revision: String) -> String? {
        if revision == defaultAssetRevision { return "Default" }
        guard revision.hasPrefix("source-") else { return nil }
        var encoded = String(revision.dropFirst("source-".count))
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padding = (4 - encoded.count % 4) % 4
        encoded += String(repeating: "=", count: padding)
        guard let data = Data(base64Encoded: encoded),
              let name = String(data: data, encoding: .utf8),
              isSafeDirectoryName(name),
              assetRevision(forDirectoryName: name) == revision else { return nil }
        return name
    }

    public static func rootURL(profileRoot: URL, assetRevision: String) -> URL {
        let dashboardsRoot = profileRoot.appendingPathComponent("Dashboards", isDirectory: true)
        if let directoryName = directDirectoryName(forAssetRevision: assetRevision) {
            return dashboardsRoot.appendingPathComponent(directoryName, isDirectory: true)
        }
        if let revision = UUID(uuidString: assetRevision) {
            return dashboardsRoot
                .appendingPathComponent("Revisions", isDirectory: true)
                .appendingPathComponent(revision.uuidString.lowercased(), isDirectory: true)
        }
        return dashboardsRoot.appendingPathComponent("Default", isDirectory: true)
    }

    fileprivate static func isSafeDirectoryName(_ name: String) -> Bool {
        !name.isEmpty
            && name.utf8.count <= 160
            && name != "."
            && name != ".."
            && !name.hasPrefix(".")
            && !name.contains("/")
            && !name.contains(":")
            && !name.contains("\0")
            && !["Default", "Revisions"].contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame })
    }
}

extension GargantuaRuntime {
    public func dashboardSources(profileID: ProfileID) async throws -> [ProfileDashboardSource] {
        try ensureProfileIsActive(profileID)
        guard await core.profile(id: profileID) != nil else {
            throw BrowserCoreError.missingProfile(profileID)
        }
        let profileRoot = profileStorageRoot(profileID)
        let dashboardsRoot = profileRoot.appendingPathComponent("Dashboards", isDirectory: true)
        try FileManager.default.createDirectory(at: dashboardsRoot, withIntermediateDirectories: true)
        let activeRevision = try await repository.dashboard(profileID: profileID)?.assetRevision ?? "starter"
        let activeRoot = ProfileDashboardSource.rootURL(
            profileRoot: profileRoot,
            assetRevision: activeRevision
        ).standardizedFileURL.resolvingSymlinksInPath()

        let defaultRoot = dashboardsRoot.appendingPathComponent("Default", isDirectory: true)
        var sources = [ProfileDashboardSource(
            displayName: "Default",
            relativePath: "Default",
            assetRevision: ProfileDashboardSource.defaultAssetRevision,
            rootURL: defaultRoot,
            isDefault: true,
            isSelected: defaultRoot.standardizedFileURL.resolvingSymlinksInPath() == activeRoot,
            isValid: (try? Self.validateDashboardAssetTree(defaultRoot)) != nil
        )]

        let children = try FileManager.default.contentsOfDirectory(
            at: dashboardsRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        )
        for child in children.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
            let name = child.lastPathComponent
            guard ProfileDashboardSource.isSafeDirectoryName(name) else { continue }
            let values = try child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
            let resolved = child.standardizedFileURL.resolvingSymlinksInPath()
            sources.append(ProfileDashboardSource(
                displayName: name,
                relativePath: name,
                assetRevision: ProfileDashboardSource.assetRevision(forDirectoryName: name),
                rootURL: child,
                isDefault: false,
                isSelected: resolved == activeRoot,
                isValid: (try? Self.validateDashboardAssetTree(child)) != nil
            ))
        }

        let revisionsRoot = dashboardsRoot.appendingPathComponent("Revisions", isDirectory: true)
        let revisions = (try? FileManager.default.contentsOfDirectory(
            at: revisionsRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        )) ?? []
        for revisionRoot in revisions.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let revision = UUID(uuidString: revisionRoot.lastPathComponent) else { continue }
            let values = try revisionRoot.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
            let revisionText = revision.uuidString.lowercased()
            let resolved = revisionRoot.standardizedFileURL.resolvingSymlinksInPath()
            sources.append(ProfileDashboardSource(
                displayName: "インポート \(revisionText.prefix(8))",
                relativePath: "Revisions/\(revisionText)",
                assetRevision: revisionText,
                rootURL: revisionRoot,
                isDefault: false,
                isSelected: resolved == activeRoot,
                isValid: (try? Self.validateDashboardAssetTree(revisionRoot)) != nil
            ))
        }
        return sources
    }

    @discardableResult
    public func createDashboardSource(profileID: ProfileID, name input: String) async throws -> ProfileDashboardSource {
        try ensureProfileIsActive(profileID)
        guard await core.profile(id: profileID) != nil else {
            throw BrowserCoreError.missingProfile(profileID)
        }
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
        guard ProfileDashboardSource.isSafeDirectoryName(name) else {
            throw GargantuaRuntimeError.boundaryViolation(
                "Dashboard names must contain 1 to 160 UTF-8 bytes and cannot use reserved path characters"
            )
        }
        let dashboardsRoot = profileStorageRoot(profileID)
            .appendingPathComponent("Dashboards", isDirectory: true)
        let existingNames = try FileManager.default.contentsOfDirectory(atPath: dashboardsRoot.path)
        guard !existingNames.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw GargantuaRuntimeError.boundaryViolation("A dashboard with this name already exists")
        }
        let seed = dashboardsRoot.appendingPathComponent("Default", isDirectory: true)
        try Self.validateDashboardAssetTree(seed)
        let staging = dashboardsRoot.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        let destination = dashboardsRoot.appendingPathComponent(name, isDirectory: true)
        do {
            try FileManager.default.copyItem(at: seed, to: staging)
            try Self.validateDashboardAssetTree(staging)
            try Self.hardenDashboardAssetPermissions(staging)
            try FileManager.default.moveItem(at: staging, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
        return ProfileDashboardSource(
            displayName: name,
            relativePath: name,
            assetRevision: ProfileDashboardSource.assetRevision(forDirectoryName: name),
            rootURL: destination,
            isDefault: false,
            isSelected: false,
            isValid: true
        )
    }

    @discardableResult
    public func selectDashboardSource(
        profileID: ProfileID,
        assetRevision: String
    ) async throws -> DashboardDefinition {
        try ensureProfileIsActive(profileID)
        let sources = try await dashboardSources(profileID: profileID)
        guard let source = sources.first(where: { $0.assetRevision == assetRevision }), source.isValid else {
            throw GargantuaRuntimeError.boundaryViolation("The selected dashboard source is unavailable or invalid")
        }
        if source.isSelected, let current = try await repository.dashboard(profileID: profileID) {
            return current
        }
        try Self.validateDashboardAssetTree(source.rootURL)
        let current = try await repository.dashboard(profileID: profileID)
        let requestedPermissions = current?.requestedPermissions ?? [
            .bookmarksRead, .historyRead, .launcherRead, .launcherWrite,
            .workspaceRead, .workspaceWrite, .tabsRead,
            .structuredDataRead, .structuredDataWrite, .agentOperate,
        ]
        return try await configureDashboard(
            profileID: profileID,
            name: source.displayName,
            entryPoint: "index.html",
            assetRevision: source.assetRevision,
            requestedPermissions: requestedPermissions,
            grantedPermissions: [.launcherRead, .launcherWrite]
        )
    }

    /// Imports user-selected HTML/CSS/JavaScript into a profile-owned editable source revision.
    /// The imported directory becomes the canonical source served to the browser. The caller
    /// supplies a directory selected by native UI; no dashboard/page bridge can choose an
    /// arbitrary destination path.
    @discardableResult
    public func importDashboardAssets(
        profileID: ProfileID,
        from sourceRoot: URL,
        requestedPermissions: Set<PermissionScope> = [
            .bookmarksRead, .historyRead, .launcherRead, .launcherWrite,
            .workspaceRead, .workspaceWrite, .tabsRead,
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

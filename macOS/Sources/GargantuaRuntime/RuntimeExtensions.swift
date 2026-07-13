import Foundation
import GargantuaCore
import GargantuaData
import GargantuaEngine
import GargantuaExtensions
import GargantuaWorkspace

extension GargantuaRuntime {
    // MARK: Common extension lifecycle

    /// Imports a format-native package manifest and installs it through the same managed-storage
    /// and consent path as an explicitly constructed common manifest.
    @discardableResult
    public func installExtension(
        format: GargantuaCore.ExtensionFormat,
        id: ExtensionID,
        from packageRoot: URL,
        for profileID: ProfileID? = nil
    ) async throws -> ExtensionInstallation {
        let manifest = try ExtensionPackageManifestLoader.load(
            format: format,
            id: id,
            packageRoot: packageRoot
        )
        return try await installExtension(manifest: manifest, from: packageRoot, for: profileID)
    }

    @discardableResult
    public func installExtension(
        manifest: GargantuaExtensionManifest,
        from packageRoot: URL,
        for profileID: ProfileID? = nil
    ) async throws -> ExtensionInstallation {
        if let profileID { try await requireExtensionProfile(profileID) }
        let managedRoot = try stageExtensionPackage(manifest: manifest, sourceRoot: packageRoot)
        var didInstall = false
        do {
            let installation = try await extensions.install(
                manifest: manifest,
                root: managedRoot,
                profileID: profileID
            )
            didInstall = true
            try await synchronizeExtension(installation)
            return installation
        } catch {
            if didInstall { try? await extensions.uninstall(manifest.id) }
            try? FileManager.default.removeItem(at: managedRoot)
            throw error
        }
    }

    @discardableResult
    public func installExtension(_ id: ExtensionID, for profileID: ProfileID) async throws -> ExtensionInstallation {
        try await requireExtensionProfile(profileID)
        let installation = try await extensions.install(id, for: profileID)
        try await synchronizeExtension(installation)
        return installation
    }

    @discardableResult
    public func updateExtension(
        manifest: GargantuaExtensionManifest,
        from packageRoot: URL
    ) async throws -> ExtensionInstallation {
        let oldRoot = await extensions.installation(manifest.id)?.root
        let managedRoot = try stageExtensionPackage(manifest: manifest, sourceRoot: packageRoot)
        var didUpdate = false
        do {
            let installation = try await extensions.update(manifest: manifest, root: managedRoot)
            didUpdate = true
            try await synchronizeExtension(installation)
            if let oldRoot, isManagedExtensionPackage(oldRoot) { try? FileManager.default.removeItem(at: oldRoot) }
            return installation
        } catch {
            // If persistence succeeded but Core projection failed, retain the newly referenced
            // package instead of leaving durable metadata pointing at a deleted directory.
            if !didUpdate { try? FileManager.default.removeItem(at: managedRoot) }
            throw error
        }
    }

    public func uninstallExtension(_ id: ExtensionID) async throws {
        let packageRoot = await extensions.installation(id)?.root
        try await extensions.uninstall(id)
        await core.removeExtension(id: id)
        if let packageRoot, isManagedExtensionPackage(packageRoot) {
            try? FileManager.default.removeItem(at: packageRoot)
        }
        emit(.stateChanged(await core.snapshot()))
    }

    @discardableResult
    public func uninstallExtension(
        _ id: ExtensionID,
        from profileID: ProfileID
    ) async throws -> ExtensionInstallation {
        try await requireExtensionProfile(profileID)
        let installation = try await extensions.uninstall(id, from: profileID)
        try await synchronizeExtension(installation)
        return installation
    }

    @discardableResult
    public func enableExtension(
        _ id: ExtensionID,
        profileID: ProfileID,
        engineID: RenderingEngineID
    ) async throws -> ExtensionInstallation {
        try await requireExtensionProfile(profileID)
        try await requireExtensionsEnabled(profileID: profileID, engineID: engineID)
        let installation = try await extensions.enable(id, profileID: profileID, engineID: engineID)
        try await synchronizeExtension(installation)
        return installation
    }

    @discardableResult
    public func disableExtension(
        _ id: ExtensionID,
        profileID: ProfileID
    ) async throws -> ExtensionInstallation {
        try await requireExtensionProfile(profileID)
        let installation = try await extensions.disable(id, profileID: profileID)
        try await synchronizeExtension(installation)
        return installation
    }

    @discardableResult
    public func grantExtensionPermission(
        _ permission: ExtensionPermission,
        to id: ExtensionID,
        profileID: ProfileID
    ) async throws -> ExtensionInstallation {
        try await requireExtensionProfile(profileID)
        let installation = try await extensions.grant(permission, to: id, profileID: profileID)
        try await synchronizeExtension(installation)
        return installation
    }

    @discardableResult
    public func setExtensionPermissions(
        _ permissions: Set<ExtensionPermission>,
        for id: ExtensionID,
        profileID: ProfileID
    ) async throws -> ExtensionInstallation {
        try await requireExtensionProfile(profileID)
        let installation = try await extensions.setGrantedPermissions(
            permissions,
            for: id,
            profileID: profileID
        )
        try await synchronizeExtension(installation)
        return installation
    }

    @discardableResult
    public func revokeExtensionPermission(
        _ permission: ExtensionPermission,
        from id: ExtensionID,
        profileID: ProfileID
    ) async throws -> ExtensionInstallation {
        try await requireExtensionProfile(profileID)
        let installation = try await extensions.revoke(permission, from: id, profileID: profileID)
        try await synchronizeExtension(installation)
        return installation
    }

    public func extensionInventory(profileID: ProfileID? = nil) async throws -> [ManagedExtension] {
        if let profileID { try await requireExtensionProfile(profileID) }
        return await extensions.inventory(profileID: profileID)
    }

    public func extensionCompatibility(
        _ id: ExtensionID,
        engineID: RenderingEngineID
    ) async throws -> ExtensionCompatibilityReport {
        try await extensions.compatibility(for: id, engineID: engineID)
    }

    public func extensionAuthorizationDecision(
        _ id: ExtensionID,
        profileID: ProfileID,
        permission: ExtensionPermission,
        engineID: RenderingEngineID
    ) async -> ExtensionAuthorizationDecision {
        do {
            try await requireExtensionsEnabled(profileID: profileID, engineID: engineID)
        } catch let error as ExtensionError {
            return .denied(error)
        } catch {
            return .denied(.permissionDenied)
        }
        return await extensions.authorizationDecision(
            id,
            profileID: profileID,
            permission: permission,
            engineID: engineID
        )
    }

    public func authorizeExtension(
        _ id: ExtensionID,
        profileID: ProfileID,
        permission: ExtensionPermission,
        engineID: RenderingEngineID
    ) async throws {
        try await requireExtensionProfile(profileID)
        try await requireExtensionsEnabled(profileID: profileID, engineID: engineID)
        try await extensions.authorize(
            id,
            profileID: profileID,
            permission: permission,
            engineID: engineID
        )
    }

    private func requireExtensionsEnabled(
        profileID: ProfileID,
        engineID: RenderingEngineID
    ) async throws {
        guard let profile = await core.profile(id: profileID) else {
            throw ExtensionError.profileUnavailable(profileID)
        }
        guard profile.browserSettings.extensionsEnabled(for: engineID) else {
            throw ExtensionError.extensionsDisabled(engineID)
        }
    }

    // MARK: Brokered data and local-file operations

    /// Reads only records owned by this extension in this profile; caller-provided owner values are
    /// intentionally not accepted.
    public func extensionData(
        extensionID: ExtensionID,
        profileID: ProfileID,
        engineID: RenderingEngineID,
        namespace: DataNamespace,
        key: String
    ) async throws -> ArbitraryDataRecord? {
        try await authorizeExtension(
            extensionID,
            profileID: profileID,
            permission: .dataRead,
            engineID: engineID
        )
        return try await repository.arbitraryData(
            profileID: profileID,
            namespace: namespace,
            owner: .extension(extensionID),
            key: key
        )
    }

    @discardableResult
    public func putExtensionData(
        extensionID: ExtensionID,
        profileID: ProfileID,
        engineID: RenderingEngineID,
        namespace: DataNamespace,
        key: String,
        schemaVersion: UInt,
        value: JSONValue
    ) async throws -> ArbitraryDataRecord {
        try await authorizeExtension(
            extensionID,
            profileID: profileID,
            permission: .dataWrite,
            engineID: engineID
        )
        let owner = StructuredDataOwner.extension(extensionID)
        let existing = try await repository.arbitraryData(
            profileID: profileID,
            namespace: namespace,
            owner: owner,
            key: key
        )
        let now = Date()
        let record = ArbitraryDataRecord(
            id: existing?.id ?? ArbitraryDataRecordID(),
            namespace: namespace,
            key: key,
            owner: owner,
            profileID: profileID,
            permissions: [.structuredDataRead, .structuredDataWrite],
            schemaVersion: schemaVersion,
            value: value,
            createdAt: existing?.createdAt ?? now,
            updatedAt: now
        )
        try await repository.putArbitraryData(record)
        return record
    }

    public func readWorkspaceForExtension(
        extensionID: ExtensionID,
        profileID: ProfileID,
        engineID: RenderingEngineID,
        workspaceID: WorkspaceID,
        relativePath: String
    ) async throws -> Data {
        try await authorizeExtension(
            extensionID,
            profileID: profileID,
            permission: .localFilesRead,
            engineID: engineID
        )
        guard let grant = await workspaces.grant(workspaceID), grant.profileID == profileID else {
            throw GargantuaRuntimeError.boundaryViolation("workspace does not belong to the extension profile")
        }
        return try await workspaces.read(workspaceID, relativePath: relativePath)
    }

    public func writeWorkspaceForExtension(
        extensionID: ExtensionID,
        profileID: ProfileID,
        engineID: RenderingEngineID,
        workspaceID: WorkspaceID,
        relativePath: String,
        data: Data
    ) async throws {
        try await authorizeExtension(
            extensionID,
            profileID: profileID,
            permission: .localFilesWrite,
            engineID: engineID
        )
        guard let grant = await workspaces.grant(workspaceID), grant.profileID == profileID else {
            throw GargantuaRuntimeError.boundaryViolation("workspace does not belong to the extension profile")
        }
        try await workspaces.write(workspaceID, relativePath: relativePath, data: data)
    }

    // MARK: Brokered page and privileged capability operations

    public func snapshotPageForExtension(
        extensionID: ExtensionID,
        profileID: ProfileID,
        tabID: TabID
    ) async throws -> EnginePageSnapshot {
        let tab = try await requireExtensionTab(tabID, profileID: profileID)
        try await authorizeExtension(
            extensionID,
            profileID: profileID,
            permission: .pageRead,
            engineID: tab.engineID
        )
        guard let pageAutomation else {
            throw GargantuaRuntimeError.unavailable("Page automation is unavailable")
        }
        return try await pageAutomation.snapshot(tabID: tabID)
    }

    public func interactWithPageForExtension(
        extensionID: ExtensionID,
        profileID: ProfileID,
        tabID: TabID,
        action: JSONValue
    ) async throws -> JSONValue {
        let tab = try await requireExtensionTab(tabID, profileID: profileID)
        try await authorizeExtension(
            extensionID,
            profileID: profileID,
            permission: .pageModify,
            engineID: tab.engineID
        )
        guard let pageAutomation else {
            throw GargantuaRuntimeError.unavailable("Page automation is unavailable")
        }
        return try await pageAutomation.interact(tabID: tabID, action: action)
    }

    public func openDeveloperToolsForExtension(
        extensionID: ExtensionID,
        profileID: ProfileID,
        tabID: TabID
    ) async throws {
        let tab = try await requireExtensionTab(tabID, profileID: profileID)
        try await authorizeExtension(
            extensionID,
            profileID: profileID,
            permission: .devTools,
            engineID: tab.engineID
        )
        guard let pageAutomation else {
            throw GargantuaRuntimeError.unavailable("Developer tools are unavailable")
        }
        try await pageAutomation.openDeveloperTools(tabID: tabID)
    }

    /// External networking and agent control are deliberately authorization gates. Their concrete
    /// clients receive this successful check as a prerequisite and never receive manager internals.
    public func authorizeExternalNetworkForExtension(
        extensionID: ExtensionID,
        profileID: ProfileID,
        engineID: RenderingEngineID
    ) async throws {
        try await authorizeExtension(
            extensionID,
            profileID: profileID,
            permission: .externalNetwork,
            engineID: engineID
        )
    }

    public func authorizeAgentOperationForExtension(
        extensionID: ExtensionID,
        profileID: ProfileID,
        engineID: RenderingEngineID
    ) async throws {
        try await authorizeExtension(
            extensionID,
            profileID: profileID,
            permission: .agentOperate,
            engineID: engineID
        )
    }

    private func synchronizeExtension(_ installation: ExtensionInstallation) async throws {
        guard let metadata = await extensions.metadata(installation.manifest.id) else {
            throw ExtensionError.notInstalled
        }
        try await core.upsertExtension(metadata)
        emit(.stateChanged(await core.snapshot()))
    }

    private func requireExtensionProfile(_ profileID: ProfileID) async throws {
        try ensureProfileIsActive(profileID)
        guard await core.profile(id: profileID) != nil else { throw BrowserCoreError.missingProfile(profileID) }
    }

    private func requireExtensionTab(_ tabID: TabID, profileID: ProfileID) async throws -> BrowserTab {
        guard let tab = await core.tab(id: tabID) else { throw BrowserCoreError.missingTab(tabID) }
        guard tab.profileID == profileID else {
            throw GargantuaRuntimeError.boundaryViolation("tab does not belong to the extension profile")
        }
        return tab
    }

    private func stageExtensionPackage(
        manifest: GargantuaExtensionManifest,
        sourceRoot: URL
    ) throws -> URL {
        let source = try ExtensionManager.validatePackage(manifest: manifest, root: sourceRoot)
        try FileManager.default.createDirectory(at: managedExtensionPackageBase, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: managedExtensionPackageBase.path
        )
        let packageBase = managedExtensionPackageBase.appendingPathComponent(
            manifest.id.rawValue,
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: packageBase, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: packageBase.path)
        let destination = packageBase.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.copyItem(at: source, to: destination)
        do {
            _ = try ExtensionManager.validatePackage(manifest: manifest, root: destination)
            try hardenExtensionPackagePermissions(destination)
            return destination
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    private var managedExtensionPackageBase: URL {
        applicationSupportRoot.appendingPathComponent("ExtensionPackages", isDirectory: true)
    }

    private func isManagedExtensionPackage(_ url: URL) -> Bool {
        let base = managedExtensionPackageBase.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = url.standardizedFileURL.resolvingSymlinksInPath()
        let prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
        return candidate.path.hasPrefix(prefix)
    }

    private func hardenExtensionPackagePermissions(_ root: URL) throws {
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

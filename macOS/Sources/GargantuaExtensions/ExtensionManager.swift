import Foundation
import GargantuaCore
import GargantuaData

/// Profile-aware common manager. Package execution stays in format-specific engine/host adapters;
/// this actor owns canonical metadata, lifecycle, capability checks and Gargantua authority grants.
public actor ExtensionManager {
    public static let currentAPIVersion = 1

    /// Validates a package before a trusted runtime copies it into managed storage. The manager
    /// validates again at commit to close source-mutation races as far as a local file copy allows.
    public nonisolated static func validatePackage(
        manifest: GargantuaExtensionManifest,
        root: URL
    ) throws -> URL {
        try validate(manifest: manifest, root: root)
    }

    private let repository: (any BrowserRepository)?
    private let operatingSystemVersion: OperatingSystemVersion
    private var installations: [ExtensionID: ExtensionInstallation]
    private var engineDescriptors: [RenderingEngineID: EngineDescriptor]

    public init(
        operatingSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) {
        repository = nil
        self.operatingSystemVersion = operatingSystemVersion
        installations = [:]
        engineDescriptors = [:]
    }

    /// Restores the manager from the same metadata rows loaded into Browser Core. Mutations are
    /// durably written before in-memory state changes become visible.
    public init(
        repository: any BrowserRepository,
        restoring metadata: [BrowserExtensionMetadata],
        operatingSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) throws {
        self.repository = repository
        self.operatingSystemVersion = operatingSystemVersion
        var restored: [ExtensionID: ExtensionInstallation] = [:]
        for value in metadata {
            guard restored[value.id] == nil else {
                throw ExtensionError.corruptedMetadata("duplicate extension ID \(value.id.rawValue)")
            }
            restored[value.id] = try Self.installation(from: value)
        }
        installations = restored
        engineDescriptors = [:]
    }

    public func registerEngines(_ descriptors: [EngineDescriptor]) {
        engineDescriptors.removeAll(keepingCapacity: true)
        for descriptor in descriptors { engineDescriptors[descriptor.id] = descriptor }
    }

    @discardableResult
    public func install(
        manifest: GargantuaExtensionManifest,
        root: URL,
        profileID: ProfileID? = nil
    ) async throws -> ExtensionInstallation {
        guard installations[manifest.id] == nil else { throw ExtensionError.alreadyInstalled }
        if let profileID { try await requireKnownProfile(profileID) }
        let normalizedRoot = try Self.validate(manifest: manifest, root: root)
        let bindings = profileID.map {
            [ExtensionProfileBinding(profileID: $0, isEnabled: false)]
        } ?? []
        let installation = ExtensionInstallation(
            manifest: manifest,
            root: normalizedRoot,
            profileBindings: bindings
        )
        try await persist(installation)
        installations[manifest.id] = installation
        return installation
    }

    /// Adds an already installed package to another profile without duplicating package metadata.
    @discardableResult
    public func install(_ id: ExtensionID, for profileID: ProfileID) async throws -> ExtensionInstallation {
        try await requireKnownProfile(profileID)
        guard var installation = installations[id] else { throw ExtensionError.notInstalled }
        guard installation.binding(profileID: profileID) == nil else { throw ExtensionError.alreadyInstalled }
        installation.profileBindings.append(.init(profileID: profileID, isEnabled: false))
        installation.updatedAt = Date()
        try await persist(installation)
        installations[id] = installation
        return installation
    }

    /// Updates package metadata. A newly requested permission pauses every enabled binding and is
    /// never auto-granted. Removed permissions are removed from existing grants.
    @discardableResult
    public func update(
        manifest: GargantuaExtensionManifest,
        root: URL
    ) async throws -> ExtensionInstallation {
        guard var installation = installations[manifest.id] else { throw ExtensionError.notInstalled }
        guard installation.manifest.format == manifest.format else { throw ExtensionError.formatChangeNotAllowed }
        let normalizedRoot = try Self.validate(manifest: manifest, root: root)
        let oldRequested = installation.manifest.requestedPermissions
        let added = manifest.requestedPermissions.subtracting(oldRequested)
        let requestedScopes = Set(manifest.requestedPermissions.map(\.scope))
        installation.profileBindings = installation.profileBindings.map { binding in
            var binding = binding
            binding.grantedPermissions.formIntersection(requestedScopes)
            if !added.isEmpty {
                binding.isEnabled = false
                binding.disabledReason = "requested-permissions-changed"
            }
            return binding
        }
        installation.manifest = manifest
        installation.root = normalizedRoot
        installation.updatedAt = Date()
        try await persist(installation)
        installations[manifest.id] = installation
        return installation
    }

    public func uninstall(_ id: ExtensionID) async throws {
        guard installations[id] != nil else { throw ExtensionError.notInstalled }
        try await repository?.deleteExtension(id: id)
        installations.removeValue(forKey: id)
    }

    /// Removes only the profile binding. The shared package remains installed for other profiles.
    @discardableResult
    public func uninstall(_ id: ExtensionID, from profileID: ProfileID) async throws -> ExtensionInstallation {
        try await requireKnownProfile(profileID)
        guard var installation = installations[id] else { throw ExtensionError.notInstalled }
        guard installation.binding(profileID: profileID) != nil else { throw ExtensionError.profileNotInstalled }
        installation.profileBindings.removeAll { $0.profileID == profileID }
        installation.updatedAt = Date()
        try await persist(installation)
        installations[id] = installation
        return installation
    }

    /// Called during profile deletion so the manager cannot retain a stale in-memory grant after
    /// GargantuaData has removed the corresponding Core profile.
    public func removeProfileBindings(_ profileID: ProfileID) async throws {
        for id in installations.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard var installation = installations[id], installation.binding(profileID: profileID) != nil else {
                continue
            }
            installation.profileBindings.removeAll { $0.profileID == profileID }
            installation.updatedAt = Date()
            try await persist(installation)
            installations[id] = installation
        }
    }

    @discardableResult
    public func enable(
        _ id: ExtensionID,
        profileID: ProfileID,
        engineID: RenderingEngineID
    ) async throws -> ExtensionInstallation {
        try await requireKnownProfile(profileID)
        guard var installation = installations[id] else { throw ExtensionError.notInstalled }
        _ = try Self.validate(manifest: installation.manifest, root: installation.root)
        let report = compatibility(for: installation.manifest, engineID: engineID)
        guard report.canEnable else { throw Self.error(for: report) }

        let index: Int
        if let existing = installation.profileBindings.firstIndex(where: { $0.profileID == profileID }) {
            index = existing
        } else {
            installation.profileBindings.append(.init(profileID: profileID, isEnabled: false))
            index = installation.profileBindings.index(before: installation.profileBindings.endIndex)
        }
        installation.profileBindings[index].isEnabled = true
        installation.profileBindings[index].engineID = installation.manifest.format == .gargantua ? nil : engineID
        installation.profileBindings[index].disabledReason = nil
        installation.updatedAt = Date()
        try await persist(installation)
        installations[id] = installation
        return installation
    }

    @discardableResult
    public func disable(_ id: ExtensionID, profileID: ProfileID) async throws -> ExtensionInstallation {
        try await requireKnownProfile(profileID)
        guard var installation = installations[id] else { throw ExtensionError.notInstalled }
        guard let index = installation.profileBindings.firstIndex(where: { $0.profileID == profileID }) else {
            throw ExtensionError.profileNotInstalled
        }
        installation.profileBindings[index].isEnabled = false
        installation.profileBindings[index].disabledReason = nil
        installation.updatedAt = Date()
        try await persist(installation)
        installations[id] = installation
        return installation
    }

    @discardableResult
    public func grant(
        _ permission: ExtensionPermission,
        to id: ExtensionID,
        profileID: ProfileID
    ) async throws -> ExtensionInstallation {
        try await requireKnownProfile(profileID)
        guard var installation = installations[id] else { throw ExtensionError.notInstalled }
        guard installation.manifest.requestedPermissions.contains(permission) else {
            throw ExtensionError.permissionNotRequested
        }
        guard let index = installation.profileBindings.firstIndex(where: { $0.profileID == profileID }) else {
            throw ExtensionError.profileNotInstalled
        }
        installation.profileBindings[index].grantedPermissions.insert(permission.scope)
        installation.updatedAt = Date()
        try await persist(installation)
        installations[id] = installation
        return installation
    }

    @discardableResult
    public func setGrantedPermissions(
        _ permissions: Set<ExtensionPermission>,
        for id: ExtensionID,
        profileID: ProfileID
    ) async throws -> ExtensionInstallation {
        try await requireKnownProfile(profileID)
        guard var installation = installations[id] else { throw ExtensionError.notInstalled }
        guard permissions.isSubset(of: installation.manifest.requestedPermissions) else {
            throw ExtensionError.permissionNotRequested
        }
        guard let index = installation.profileBindings.firstIndex(where: { $0.profileID == profileID }) else {
            throw ExtensionError.profileNotInstalled
        }
        installation.profileBindings[index].grantedPermissions = Set(permissions.map(\.scope))
        installation.updatedAt = Date()
        try await persist(installation)
        installations[id] = installation
        return installation
    }

    @discardableResult
    public func revoke(
        _ permission: ExtensionPermission,
        from id: ExtensionID,
        profileID: ProfileID
    ) async throws -> ExtensionInstallation {
        try await requireKnownProfile(profileID)
        guard var installation = installations[id] else { throw ExtensionError.notInstalled }
        guard let index = installation.profileBindings.firstIndex(where: { $0.profileID == profileID }) else {
            throw ExtensionError.profileNotInstalled
        }
        installation.profileBindings[index].grantedPermissions.remove(permission.scope)
        installation.updatedAt = Date()
        try await persist(installation)
        installations[id] = installation
        return installation
    }

    public func authorize(
        _ id: ExtensionID,
        profileID: ProfileID,
        permission: ExtensionPermission,
        engineID: RenderingEngineID
    ) throws {
        guard let installation = installations[id] else { throw ExtensionError.notInstalled }
        guard installation.manifest.requestedPermissions.contains(permission) else {
            throw ExtensionError.permissionNotRequested
        }
        guard let binding = installation.binding(profileID: profileID) else {
            throw ExtensionError.profileNotInstalled
        }
        guard binding.isEnabled, binding.grantedPermissions.contains(permission.scope) else {
            throw ExtensionError.permissionDenied
        }
        if let boundEngine = binding.engineID, boundEngine != engineID { throw ExtensionError.engineNotSupported }
        let report = compatibility(for: installation.manifest, engineID: engineID)
        guard report.canEnable else { throw Self.error(for: report) }
    }

    public func authorizationDecision(
        _ id: ExtensionID,
        profileID: ProfileID,
        permission: ExtensionPermission,
        engineID: RenderingEngineID
    ) -> ExtensionAuthorizationDecision {
        do {
            try authorize(id, profileID: profileID, permission: permission, engineID: engineID)
            return .allowed
        } catch let error as ExtensionError {
            return .denied(error)
        } catch {
            return .denied(.permissionDenied)
        }
    }

    public func compatibility(
        for id: ExtensionID,
        engineID: RenderingEngineID
    ) throws -> ExtensionCompatibilityReport {
        guard let installation = installations[id] else { throw ExtensionError.notInstalled }
        return compatibility(for: installation.manifest, engineID: engineID)
    }

    public func compatibility(
        for manifest: GargantuaExtensionManifest,
        engineID: RenderingEngineID
    ) -> ExtensionCompatibilityReport {
        guard let descriptor = engineDescriptors[engineID] else {
            return .init(
                extensionID: manifest.id,
                format: manifest.format,
                engineID: engineID,
                status: .engineUnavailable,
                message: "The rendering engine is not registered or available."
            )
        }
        if !manifest.supportedEngines.isEmpty, !manifest.supportedEngines.contains(engineID) {
            return .init(
                extensionID: manifest.id,
                format: manifest.format,
                engineID: engineID,
                status: .manifestExcludesEngine,
                message: "The package manifest does not include this rendering engine."
            )
        }

        var required: Set<EngineCapability> = []
        switch manifest.format {
        case .chromium:
            guard engineID == .chromium else {
                return unsupportedFormat(manifest, engineID: engineID, expected: .chromium)
            }
            required.formUnion([.extensions, .chromiumExtensionLoading])
        case .webKit:
            guard engineID == .webkit else {
                return unsupportedFormat(manifest, engineID: engineID, expected: .webkit)
            }
            guard Self.isAtLeastWebKitExtensionOS(operatingSystemVersion) else {
                return .init(
                    extensionID: manifest.id,
                    format: manifest.format,
                    engineID: engineID,
                    status: .operatingSystemUnavailable,
                    requiredCapabilities: [.extensions, .webKitExtensionLoading],
                    message: "WebKit WebExtensions require macOS 15.4 or later; the format is not silently converted."
                )
            }
            required.formUnion([.extensions, .webKitExtensionLoading])
        case .gargantua:
            if !manifest.requestedPermissions.isDisjoint(with: [.pageRead, .pageModify]) {
                required.insert(.pageAutomation)
            }
            if manifest.requestedPermissions.contains(.devTools) { required.insert(.developerTools) }
        }

        let missing = required.subtracting(descriptor.capabilities)
        guard missing.isEmpty else {
            return .init(
                extensionID: manifest.id,
                format: manifest.format,
                engineID: engineID,
                status: .missingEngineCapabilities,
                requiredCapabilities: required,
                missingCapabilities: missing,
                message: "\(descriptor.displayName) does not expose: \(missing.map(\.rawValue).sorted().joined(separator: ", "))."
            )
        }
        return .init(
            extensionID: manifest.id,
            format: manifest.format,
            engineID: engineID,
            status: .supported,
            requiredCapabilities: required,
            message: "The package format and requested engine capabilities are supported."
        )
    }

    public func installation(_ id: ExtensionID) -> ExtensionInstallation? { installations[id] }

    public func allInstallations(profileID: ProfileID? = nil) -> [ExtensionInstallation] {
        installations.values
            .filter { installation in
                guard let profileID else { return true }
                return installation.binding(profileID: profileID) != nil
            }
            .sorted { left, right in
                let order = left.manifest.name.localizedCaseInsensitiveCompare(right.manifest.name)
                return order == .orderedSame
                    ? left.manifest.id.rawValue < right.manifest.id.rawValue
                    : order == .orderedAscending
            }
    }

    public func inventory(profileID: ProfileID? = nil) -> [ManagedExtension] {
        allInstallations(profileID: profileID).map { installation in
            ManagedExtension(
                installation: installation,
                profileBinding: profileID.flatMap(installation.binding(profileID:)),
                compatibility: engineDescriptors.keys.sorted(by: { $0.rawValue < $1.rawValue }).map {
                    compatibility(for: installation.manifest, engineID: $0)
                }
            )
        }
    }

    public func metadata(_ id: ExtensionID) -> BrowserExtensionMetadata? {
        installations[id].map(Self.metadata(from:))
    }

    private func persist(_ installation: ExtensionInstallation) async throws {
        try await repository?.saveExtension(Self.metadata(from: installation))
    }

    private func requireKnownProfile(_ profileID: ProfileID) async throws {
        guard let repository else { return }
        guard try await repository.profile(id: profileID) != nil else {
            throw ExtensionError.profileUnavailable(profileID)
        }
    }

    private func unsupportedFormat(
        _ manifest: GargantuaExtensionManifest,
        engineID: RenderingEngineID,
        expected: RenderingEngineID
    ) -> ExtensionCompatibilityReport {
        .init(
            extensionID: manifest.id,
            format: manifest.format,
            engineID: engineID,
            status: .formatNotSupportedByEngine,
            message: "This format runs only on \(expected.rawValue); it is not translated to another extension format."
        )
    }

    private static func error(for report: ExtensionCompatibilityReport) -> ExtensionError {
        switch report.status {
        case .supported:
            .permissionDenied
        case .engineUnavailable:
            .engineUnavailable(report.engineID)
        case .missingEngineCapabilities:
            .missingEngineCapabilities(report.missingCapabilities.map(\.rawValue).sorted())
        case .operatingSystemUnavailable:
            .operatingSystemUnavailable(report.message)
        case .formatNotSupportedByEngine, .manifestExcludesEngine:
            .engineNotSupported
        }
    }

    private static func validate(
        manifest: GargantuaExtensionManifest,
        root: URL
    ) throws -> URL {
        guard isValidIdentifier(manifest.id.rawValue, format: manifest.format) else {
            throw ExtensionError.invalidIdentifier
        }
        guard !manifest.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              manifest.name.utf8.count <= 256,
              !manifest.version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              manifest.version.utf8.count <= 128 else {
            throw ExtensionError.invalidManifest("name and version must be non-empty and bounded")
        }
        guard manifest.minimumAPIVersion > 0,
              manifest.minimumAPIVersion <= Self.currentAPIVersion else {
            throw ExtensionError.unsupportedAPIVersion
        }
        guard root.isFileURL else { throw ExtensionError.invalidManifest("package root must be a file URL") }
        let normalizedRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: normalizedRoot.path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              !manifest.entryPoint.isEmpty,
              !manifest.entryPoint.hasPrefix("/"),
              !manifest.entryPoint.contains("\0") else {
            throw ExtensionError.missingEntryPoint
        }
        let entry = normalizedRoot.appendingPathComponent(manifest.entryPoint)
            .standardizedFileURL.resolvingSymlinksInPath()
        let prefix = normalizedRoot.path.hasSuffix("/") ? normalizedRoot.path : normalizedRoot.path + "/"
        var isEntryDirectory: ObjCBool = false
        guard entry.path.hasPrefix(prefix),
              FileManager.default.fileExists(atPath: entry.path, isDirectory: &isEntryDirectory),
              !isEntryDirectory.boolValue else {
            throw ExtensionError.missingEntryPoint
        }
        guard let enumerator = FileManager.default.enumerator(
            at: normalizedRoot,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey],
            options: []
        ) else {
            throw ExtensionError.invalidManifest("package cannot be enumerated")
        }
        var itemCount = 0
        var totalBytes: Int64 = 0
        for case let item as URL in enumerator {
            itemCount += 1
            guard itemCount <= 10_000 else {
                throw ExtensionError.invalidManifest("package contains more than 10,000 entries")
            }
            let values = try item.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
            guard values.isSymbolicLink != true else {
                enumerator.skipDescendants()
                throw ExtensionError.invalidManifest("symbolic links are not allowed in extension packages")
            }
            if values.isRegularFile == true {
                totalBytes += Int64(values.fileSize ?? 0)
                guard totalBytes <= 256 * 1_024 * 1_024 else {
                    throw ExtensionError.invalidManifest("package exceeds the 256 MiB size limit")
                }
            }
        }
        return normalizedRoot
    }

    private static func isValidIdentifier(
        _ value: String,
        format: GargantuaCore.ExtensionFormat
    ) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 255, !value.contains("/"), !value.contains("\0") else {
            return false
        }
        if format == .chromium,
           value.utf8.count == 32,
           value.utf8.allSatisfy({ $0 >= 97 && $0 <= 112 }) {
            return true
        }
        let components = value.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count >= 2 else { return false }
        return components.allSatisfy { component in
            !component.isEmpty && component.utf8.allSatisfy { byte in
                (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90)
                    || (byte >= 97 && byte <= 122) || byte == 45 || byte == 95
            }
        }
    }

    private static func isAtLeastWebKitExtensionOS(_ version: OperatingSystemVersion) -> Bool {
        version.majorVersion > 15 || (version.majorVersion == 15 && version.minorVersion >= 4)
    }

    private static func metadata(from installation: ExtensionInstallation) -> BrowserExtensionMetadata {
        let manifest = installation.manifest
        return BrowserExtensionMetadata(
            id: manifest.id,
            name: manifest.name,
            version: manifest.version,
            format: manifest.format,
            supportedEngines: manifest.supportedEngines,
            requestedPermissions: Set(manifest.requestedPermissions.map(\.scope)),
            profileBindings: installation.profileBindings.sorted { $0.profileID.description < $1.profileID.description },
            manifest: .object([
                "gargantuaMetadataVersion": .number(1),
                "entryPoint": .string(manifest.entryPoint),
                "minimumAPIVersion": .number(Double(manifest.minimumAPIVersion)),
                "packageRootURL": .string(installation.root.absoluteString),
                "requestedPermissions": .array(
                    manifest.requestedPermissions.map { .string($0.rawValue) }.sorted(by: { $0.stringValue! < $1.stringValue! })
                ),
                "nativeManifest": manifest.nativeManifest,
            ]),
            installedAt: installation.installedAt,
            updatedAt: installation.updatedAt
        )
    }

    private static func installation(from metadata: BrowserExtensionMetadata) throws -> ExtensionInstallation {
        guard case .object(let object) = metadata.manifest,
              case .number(let metadataVersion)? = object["gargantuaMetadataVersion"],
              metadataVersion == 1,
              case .string(let entryPoint)? = object["entryPoint"],
              case .number(let minimumAPIVersionValue)? = object["minimumAPIVersion"],
              minimumAPIVersionValue.rounded() == minimumAPIVersionValue,
              minimumAPIVersionValue > 0,
              case .string(let rootText)? = object["packageRootURL"],
              let root = URL(string: rootText), root.isFileURL,
              case .array(let permissionValues)? = object["requestedPermissions"] else {
            throw ExtensionError.corruptedMetadata("missing versioned Gargantua metadata envelope")
        }
        let permissions: [ExtensionPermission] = try permissionValues.map { value in
            guard case .string(let rawValue) = value, let permission = ExtensionPermission(rawValue: rawValue) else {
                throw ExtensionError.corruptedMetadata("unknown extension permission")
            }
            return permission
        }
        let permissionSet = Set(permissions)
        guard Set(permissionSet.map(\.scope)) == metadata.requestedPermissions else {
            throw ExtensionError.corruptedMetadata("requested permission envelope does not match canonical metadata")
        }
        let requestedScopes = metadata.requestedPermissions
        for binding in metadata.profileBindings where !binding.grantedPermissions.isSubset(of: requestedScopes) {
            throw ExtensionError.corruptedMetadata("profile grant was not requested")
        }
        let manifest = GargantuaExtensionManifest(
            id: metadata.id,
            name: metadata.name,
            version: metadata.version,
            format: metadata.format,
            entryPoint: entryPoint,
            supportedEngines: metadata.supportedEngines,
            requestedPermissions: permissionSet,
            minimumAPIVersion: Int(minimumAPIVersionValue),
            nativeManifest: object["nativeManifest"] ?? .object([:])
        )
        return ExtensionInstallation(
            manifest: manifest,
            root: root.standardizedFileURL,
            profileBindings: metadata.profileBindings,
            installedAt: metadata.installedAt,
            updatedAt: metadata.updatedAt
        )
    }
}

private extension JSONValue {
    var stringValue: String? {
        guard case .string(let value) = self else { return nil }
        return value
    }
}

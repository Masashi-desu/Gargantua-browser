import Foundation
import GargantuaCore

/// Gargantua authority categories. Engine-native manifest permissions are inputs to a consent
/// flow, never automatic grants. Every category maps to the same `PermissionScope` vocabulary
/// used by dashboards, users, CLI clients and agents.
public enum ExtensionPermission: String, Codable, Sendable, Hashable, CaseIterable {
    case profileRead
    case dataRead
    case dataWrite
    case pageRead
    case pageModify
    case localFilesRead
    case localFilesWrite
    case externalNetwork
    case agentOperate
    case devTools

    public var scope: PermissionScope {
        switch self {
        case .profileRead: .profilesRead
        case .dataRead: .structuredDataRead
        case .dataWrite: .structuredDataWrite
        case .pageRead: .pageRead
        case .pageModify: .pageControl
        case .localFilesRead: .workspaceRead
        case .localFilesWrite: .workspaceWrite
        case .externalNetwork: .externalNetwork
        case .agentOperate: .agentOperate
        case .devTools: .developerTools
        }
    }

    public init?(scope: PermissionScope) {
        guard let permission = Self.allCases.first(where: { $0.scope == scope }) else { return nil }
        self = permission
    }
}

/// Common package manifest for Chromium WebExtensions, WebKit WebExtensions and Gargantua's own
/// brokered extension format. `nativeManifest` preserves format-specific fields without pretending
/// they are portable across engines.
public struct GargantuaExtensionManifest: Codable, Sendable, Hashable {
    public var id: ExtensionID
    public var name: String
    public var version: String
    public var format: GargantuaCore.ExtensionFormat
    public var entryPoint: String
    public var supportedEngines: Set<RenderingEngineID>
    public var requestedPermissions: Set<ExtensionPermission>
    public var minimumAPIVersion: Int
    public var nativeManifest: JSONValue

    public init(
        id: ExtensionID,
        name: String,
        version: String,
        format: GargantuaCore.ExtensionFormat,
        entryPoint: String,
        supportedEngines: Set<RenderingEngineID>,
        requestedPermissions: Set<ExtensionPermission>,
        minimumAPIVersion: Int = 1,
        nativeManifest: JSONValue = .object([:])
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.format = format
        self.entryPoint = entryPoint
        self.supportedEngines = supportedEngines
        self.requestedPermissions = requestedPermissions
        self.minimumAPIVersion = minimumAPIVersion
        self.nativeManifest = nativeManifest
    }
}

/// Runtime-friendly view of the canonical `BrowserExtensionMetadata` persisted by GargantuaData.
public struct ExtensionInstallation: Codable, Sendable, Hashable {
    public var manifest: GargantuaExtensionManifest
    public var root: URL
    public var profileBindings: [ExtensionProfileBinding]
    public var installedAt: Date
    public var updatedAt: Date

    public init(
        manifest: GargantuaExtensionManifest,
        root: URL,
        profileBindings: [ExtensionProfileBinding] = [],
        installedAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.manifest = manifest
        self.root = root
        self.profileBindings = profileBindings
        self.installedAt = installedAt
        self.updatedAt = updatedAt
    }

    public var enabledProfiles: Set<ProfileID> {
        Set(profileBindings.lazy.filter(\.isEnabled).map(\.profileID))
    }

    public var grantsByProfile: [ProfileID: Set<ExtensionPermission>] {
        Dictionary(uniqueKeysWithValues: profileBindings.map { binding in
            (binding.profileID, Set(binding.grantedPermissions.compactMap(ExtensionPermission.init(scope:))))
        })
    }

    public func binding(profileID: ProfileID) -> ExtensionProfileBinding? {
        profileBindings.first { $0.profileID == profileID }
    }
}

public enum ExtensionCompatibilityStatus: String, Codable, Sendable, Hashable {
    case supported
    case engineUnavailable
    case formatNotSupportedByEngine
    case manifestExcludesEngine
    case missingEngineCapabilities
    case operatingSystemUnavailable
}

/// A displayable compatibility result. A management UI can show an unavailable format without
/// guessing from a failed enable attempt or silently falling back to another engine.
public struct ExtensionCompatibilityReport: Codable, Sendable, Hashable {
    public var extensionID: ExtensionID
    public var format: GargantuaCore.ExtensionFormat
    public var engineID: RenderingEngineID
    public var status: ExtensionCompatibilityStatus
    public var requiredCapabilities: Set<EngineCapability>
    public var missingCapabilities: Set<EngineCapability>
    public var message: String

    public init(
        extensionID: ExtensionID,
        format: GargantuaCore.ExtensionFormat,
        engineID: RenderingEngineID,
        status: ExtensionCompatibilityStatus,
        requiredCapabilities: Set<EngineCapability> = [],
        missingCapabilities: Set<EngineCapability> = [],
        message: String
    ) {
        self.extensionID = extensionID
        self.format = format
        self.engineID = engineID
        self.status = status
        self.requiredCapabilities = requiredCapabilities
        self.missingCapabilities = missingCapabilities
        self.message = message
    }

    public var canEnable: Bool { status == .supported }
}

public struct ManagedExtension: Codable, Sendable, Hashable {
    public var installation: ExtensionInstallation
    public var profileBinding: ExtensionProfileBinding?
    public var compatibility: [ExtensionCompatibilityReport]

    public init(
        installation: ExtensionInstallation,
        profileBinding: ExtensionProfileBinding?,
        compatibility: [ExtensionCompatibilityReport]
    ) {
        self.installation = installation
        self.profileBinding = profileBinding
        self.compatibility = compatibility
    }
}

public enum ExtensionAuthorizationDecision: Sendable, Hashable {
    case allowed
    case denied(ExtensionError)

    public var isAllowed: Bool {
        if case .allowed = self { return true }
        return false
    }
}

public enum ExtensionError: Error, LocalizedError, Hashable, Sendable {
    case invalidIdentifier
    case invalidManifest(String)
    case unsupportedAPIVersion
    case missingEntryPoint
    case alreadyInstalled
    case notInstalled
    case profileNotInstalled
    case profileUnavailable(ProfileID)
    case permissionNotRequested
    case permissionDenied
    case extensionsDisabled(RenderingEngineID)
    case engineNotSupported
    case engineUnavailable(RenderingEngineID)
    case missingEngineCapabilities([String])
    case operatingSystemUnavailable(String)
    case formatChangeNotAllowed
    case corruptedMetadata(String)
    case malformedMessage

    public var errorDescription: String? {
        switch self {
        case .invalidIdentifier: "Extension IDs must use reverse-DNS notation."
        case .invalidManifest(let reason): "The extension manifest is invalid: \(reason)"
        case .unsupportedAPIVersion: "The extension requires an unsupported Gargantua API version."
        case .missingEntryPoint: "The extension entry point is missing or leaves its package."
        case .alreadyInstalled: "The extension is already installed."
        case .notInstalled: "The extension is not installed."
        case .profileNotInstalled: "The extension is not installed for this profile."
        case .profileUnavailable(let profileID): "The profile does not exist: \(profileID.description)"
        case .permissionNotRequested: "The extension did not request this permission."
        case .permissionDenied: "The extension does not have this permission for the profile."
        case .extensionsDisabled(let engineID):
            "Extensions are disabled for this profile and browser: \(engineID.rawValue)"
        case .engineNotSupported: "The extension format does not support this rendering engine."
        case .engineUnavailable(let engineID): "The rendering engine is unavailable: \(engineID.rawValue)"
        case .missingEngineCapabilities(let capabilities):
            "The rendering engine is missing extension capabilities: \(capabilities.joined(separator: ", "))"
        case .operatingSystemUnavailable(let reason): reason
        case .formatChangeNotAllowed: "An installed extension cannot change package format in place."
        case .corruptedMetadata(let reason): "Stored extension metadata is invalid: \(reason)"
        case .malformedMessage: "The extension message is malformed."
        }
    }
}

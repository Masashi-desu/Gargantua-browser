import Foundation

@frozen
public struct EngineCapability: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }

    public static let developerTools = Self(rawValue: "developer-tools")
    public static let extensions = Self(rawValue: "extensions")
    /// Format-specific loading must be advertised only after the corresponding runtime adapter is
    /// wired; generic WebExtension API availability alone is insufficient.
    public static let chromiumExtensionLoading = Self(rawValue: "extensions.chromium.load")
    public static let webKitExtensionLoading = Self(rawValue: "extensions.webkit.load")
    public static let contentBlocking = Self(rawValue: "content-blocking")
    public static let pageAutomation = Self(rawValue: "page-automation")
    public static let screenshots = Self(rawValue: "screenshots")
    public static let processInspection = Self(rawValue: "process-inspection")
    public static let nativeSurface = Self(rawValue: "surface.native")
    public static let offscreenSurface = Self(rawValue: "surface.offscreen")
    public static let javaScriptEvaluation = Self(rawValue: "javascript.evaluate")
    public static let proxyConfiguration = Self(rawValue: "network.proxy")
    public static let requestInterception = Self(rawValue: "network.intercept")
    public static let downloads = Self(rawValue: "downloads")
    public static let persistentProfileStorage = Self(rawValue: "storage.profile-persistent")
    public static let ephemeralProfileStorage = Self(rawValue: "storage.ephemeral")
    public static let chromiumManifestV3 = Self(rawValue: "extensions.chromium.mv3")
    public static let webKitWebExtension = Self(rawValue: "extensions.webkit.web-extension")
    public static let mediaCapturePermissions = Self(rawValue: "permissions.media-capture")
    /// The adapter can render a profile dashboard from Gargantua's logical dashboard URL.
    public static let dashboardRendering = Self(rawValue: "dashboard.render")
    /// The adapter exposes the permission-checked Gargantua Dashboard API to that dashboard.
    public static let dashboardAPI = Self(rawValue: "dashboard.api")
}

public struct EngineDescriptor: Hashable, Codable, Sendable {
    public var id: RenderingEngineID
    public var displayName: String
    public var version: String
    /// Capabilities are intentionally opaque values instead of a forced lowest-common-denominator API.
    public var capabilities: Set<EngineCapability>
    public var pluginIdentifier: String?

    public init(
        id: RenderingEngineID,
        displayName: String,
        version: String,
        capabilities: Set<EngineCapability> = [],
        pluginIdentifier: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.version = version
        self.capabilities = capabilities
        self.pluginIdentifier = pluginIdentifier
    }
}

/// Settings owned by a single profile and applied only to WebKit sessions in that profile.
/// Keeping these separate from Chrome prevents a setting supported by one browser from being
/// silently approximated by the other.
public struct WebKitProfileSettings: Hashable, Codable, Sendable {
    public var javaScriptEnabled: Bool
    public var linkPreviewsEnabled: Bool
    public var mediaAutoplayEnabled: Bool
    public var developerToolsEnabled: Bool
    public var extensionsEnabled: Bool

    public init(
        javaScriptEnabled: Bool = true,
        linkPreviewsEnabled: Bool = true,
        mediaAutoplayEnabled: Bool = false,
        developerToolsEnabled: Bool = true,
        extensionsEnabled: Bool = true
    ) {
        self.javaScriptEnabled = javaScriptEnabled
        self.linkPreviewsEnabled = linkPreviewsEnabled
        self.mediaAutoplayEnabled = mediaAutoplayEnabled
        self.developerToolsEnabled = developerToolsEnabled
        self.extensionsEnabled = extensionsEnabled
    }
}

/// Settings owned by a single profile and applied only to Gargantua's Chrome sessions.
/// Extension packages and grants remain separate profile-scoped records; `extensionsEnabled`
/// is the profile-wide execution gate for those records.
public struct ChromeProfileSettings: Hashable, Codable, Sendable {
    public var javaScriptEnabled: Bool
    public var imagesEnabled: Bool
    public var localStorageEnabled: Bool
    public var developerToolsEnabled: Bool
    public var extensionsEnabled: Bool

    public init(
        javaScriptEnabled: Bool = true,
        imagesEnabled: Bool = true,
        localStorageEnabled: Bool = true,
        developerToolsEnabled: Bool = true,
        extensionsEnabled: Bool = true
    ) {
        self.javaScriptEnabled = javaScriptEnabled
        self.imagesEnabled = imagesEnabled
        self.localStorageEnabled = localStorageEnabled
        self.developerToolsEnabled = developerToolsEnabled
        self.extensionsEnabled = extensionsEnabled
    }
}

/// Browser-specific settings grouped under one Gargantua profile.
public struct ProfileBrowserSettings: Hashable, Codable, Sendable {
    public var webKit: WebKitProfileSettings
    public var chrome: ChromeProfileSettings

    public init(
        webKit: WebKitProfileSettings = WebKitProfileSettings(),
        chrome: ChromeProfileSettings = ChromeProfileSettings()
    ) {
        self.webKit = webKit
        self.chrome = chrome
    }

    public func extensionsEnabled(for engineID: RenderingEngineID) -> Bool {
        if engineID == .webkit { return webKit.extensionsEnabled }
        if engineID == .chromium { return chrome.extensionsEnabled }
        return true
    }
}

public struct ProfileAvatarAppearance: Hashable, Codable, Sendable {
    public enum Kind: String, Hashable, Codable, Sendable {
        case color
        case image
    }

    public var kind: Kind
    public var colorHex: String
    /// A bounded, square PNG prepared by the platform UI. Keeping the portable bytes with the
    /// profile makes avatar cleanup follow the existing profile deletion transaction.
    public var imageData: Data?

    public init(
        kind: Kind = .color,
        colorHex: String = "#3D8B63",
        imageData: Data? = nil
    ) {
        self.kind = kind
        self.colorHex = colorHex
        self.imageData = imageData
    }
}

public struct ProfileThemeAppearance: Hashable, Codable, Sendable {
    public var identifier: String
    /// Browser chrome colors in primary, secondary, and tertiary order.
    public var colors: [String]

    public init(
        identifier: String = "gargantua",
        colors: [String] = ["#8B441B", "#EFBF94", "#07080B"]
    ) {
        self.identifier = identifier
        self.colors = colors
    }
}

public struct ProfileAppearanceSettings: Hashable, Codable, Sendable {
    public var avatar: ProfileAvatarAppearance
    public var theme: ProfileThemeAppearance

    public init(
        avatar: ProfileAvatarAppearance = ProfileAvatarAppearance(),
        theme: ProfileThemeAppearance = ProfileThemeAppearance()
    ) {
        self.avatar = avatar
        self.theme = theme
    }
}

public struct BrowserProfile: Hashable, Codable, Sendable, Identifiable {
    public var id: ProfileID
    public var name: String
    public var preferredEngine: RenderingEngineID
    public var isEphemeral: Bool
    public var browserSettings: ProfileBrowserSettings
    public var appearance: ProfileAppearanceSettings
    public var settings: [String: JSONValue]
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: ProfileID = ProfileID(),
        name: String,
        preferredEngine: RenderingEngineID = .webkit,
        isEphemeral: Bool = false,
        browserSettings: ProfileBrowserSettings = ProfileBrowserSettings(),
        appearance: ProfileAppearanceSettings = ProfileAppearanceSettings(),
        settings: [String: JSONValue] = [:],
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.preferredEngine = preferredEngine
        self.isEphemeral = isEphemeral
        self.browserSettings = browserSettings
        self.appearance = appearance
        self.settings = settings
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case preferredEngine
        case isEphemeral
        case browserSettings
        case appearance
        case settings
        case createdAt
        case updatedAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(ProfileID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        preferredEngine = try container.decode(RenderingEngineID.self, forKey: .preferredEngine)
        isEphemeral = try container.decode(Bool.self, forKey: .isEphemeral)
        browserSettings = try container.decodeIfPresent(
            ProfileBrowserSettings.self,
            forKey: .browserSettings
        ) ?? ProfileBrowserSettings()
        appearance = try container.decode(
            ProfileAppearanceSettings.self,
            forKey: .appearance
        )
        settings = try container.decodeIfPresent(
            [String: JSONValue].self,
            forKey: .settings
        ) ?? [:]
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }
}

public extension BrowserProfile {
    /// Names are editable and not unique across installations. Keep the
    /// identifier out of stored names and only disambiguate in selection UI.
    func displayName(in profiles: [BrowserProfile]) -> String {
        guard profiles.contains(where: { $0.id != id && $0.isEphemeral == isEphemeral && $0.name == name })
        else { return name }
        return "\(name) · \(id.description.prefix(8).uppercased())"
    }
}

public struct WindowPlacement: Hashable, Codable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public var isFullScreen: Bool

    public init(x: Double, y: Double, width: Double, height: Double, isFullScreen: Bool = false) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.isFullScreen = isFullScreen
    }
}

public struct BrowserWindow: Hashable, Codable, Sendable, Identifiable {
    public var id: WindowID
    /// Windows are profile-scoped. Moving a tab across profiles requires a new browsing context.
    public var profileID: ProfileID
    public var tabIDs: [TabID]
    public var selectedTabID: TabID?
    public var placement: WindowPlacement?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: WindowID = WindowID(),
        profileID: ProfileID,
        tabIDs: [TabID] = [],
        selectedTabID: TabID? = nil,
        placement: WindowPlacement? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.profileID = profileID
        self.tabIDs = tabIDs
        self.selectedTabID = selectedTabID
        self.placement = placement
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public enum TabLoadingState: String, Hashable, Codable, Sendable {
    case idle
    case loading
    case interactive
    case complete
    case failed
    case crashed
}

/// Whether reconstructing the current page in another engine is safe without replaying user data.
public enum NavigationReplaySafety: String, Hashable, Codable, Sendable {
    case safeGET
    case requiresUserConfirmation
    case prohibited
}

/// A reference into the shared Network Service cache. It does not expose cache file paths.
public struct SharedResourceReference: Hashable, Codable, Sendable {
    public var cacheKey: String
    public var url: URL
    public var contentHash: String?
    public var validationTag: String?

    public init(cacheKey: String, url: URL, contentHash: String? = nil, validationTag: String? = nil) {
        self.cacheKey = cacheKey
        self.url = url
        self.contentHash = contentHash
        self.validationTag = validationTag
    }
}

public struct BrowserTab: Hashable, Codable, Sendable, Identifiable {
    public var id: TabID
    public var windowID: WindowID
    public var profileID: ProfileID
    public var engineID: RenderingEngineID
    public var url: URL?
    public var title: String
    public var loadingState: TabLoadingState
    public var isPinned: Bool
    public var isMuted: Bool
    public var sharedResources: [SharedResourceReference]
    /// Only Rust advances this counter. Writers can reject a stale UI snapshot.
    public private(set) var revision: UInt64
    /// A missing value requires confirmation and never authorizes replay.
    public var replaySafety: NavigationReplaySafety?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: TabID = TabID(),
        windowID: WindowID,
        profileID: ProfileID,
        engineID: RenderingEngineID,
        url: URL? = nil,
        title: String = "",
        loadingState: TabLoadingState = .idle,
        isPinned: Bool = false,
        isMuted: Bool = false,
        sharedResources: [SharedResourceReference] = [],
        replaySafety: NavigationReplaySafety? = .safeGET,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.windowID = windowID
        self.profileID = profileID
        self.engineID = engineID
        self.url = url
        self.title = title
        self.loadingState = loadingState
        self.isPinned = isPinned
        self.isMuted = isMuted
        self.sharedResources = sharedResources
        self.revision = 0
        self.replaySafety = replaySafety
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public enum HistoryTransition: String, Hashable, Codable, Sendable {
    case link
    case typed
    case reload
    case redirect
    case formSubmit
    case historyNavigation
    case external
}

public struct HistoryEntry: Hashable, Codable, Sendable, Identifiable {
    public var id: HistoryEntryID
    public var profileID: ProfileID
    public var tabID: TabID?
    public var url: URL
    public var title: String
    public var visitedAt: Date
    public var transition: HistoryTransition

    public init(
        id: HistoryEntryID = HistoryEntryID(),
        profileID: ProfileID,
        tabID: TabID? = nil,
        url: URL,
        title: String = "",
        visitedAt: Date = Date(),
        transition: HistoryTransition = .link
    ) {
        self.id = id
        self.profileID = profileID
        self.tabID = tabID
        self.url = url
        self.title = title
        self.visitedAt = visitedAt
        self.transition = transition
    }
}

public enum BookmarkRoot: String, Hashable, Codable, Sendable, CaseIterable {
    case bar
    case other
}

public struct Bookmark: Hashable, Codable, Sendable, Identifiable {
    public var id: BookmarkID
    public var profileID: ProfileID
    public var parentID: BookmarkID?
    /// Root collection used when this item is not inside another folder.
    public var root: BookmarkRoot
    public var title: String
    /// Nil represents a folder.
    public var url: URL?
    public var sortOrder: Int
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: BookmarkID = BookmarkID(),
        profileID: ProfileID,
        parentID: BookmarkID? = nil,
        root: BookmarkRoot = .bar,
        title: String,
        url: URL? = nil,
        sortOrder: Int = 0,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.profileID = profileID
        self.parentID = parentID
        self.root = root
        self.title = title
        self.url = url
        self.sortOrder = sortOrder
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case profileID
        case parentID
        case root
        case title
        case url
        case sortOrder
        case createdAt
        case updatedAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(BookmarkID.self, forKey: .id)
        profileID = try container.decode(ProfileID.self, forKey: .profileID)
        parentID = try container.decodeIfPresent(BookmarkID.self, forKey: .parentID)
        root = try container.decodeIfPresent(BookmarkRoot.self, forKey: .root) ?? .bar
        title = try container.decode(String.self, forKey: .title)
        url = try container.decodeIfPresent(URL.self, forKey: .url)
        sortOrder = try container.decode(Int.self, forKey: .sortOrder)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }
}

public enum DownloadState: String, Hashable, Codable, Sendable {
    case pending
    case downloading
    case paused
    case completed
    case failed
    case cancelled
}

public struct BrowserDownload: Hashable, Codable, Sendable, Identifiable {
    public var id: DownloadID
    public var profileID: ProfileID
    public var tabID: TabID?
    public var sourceURL: URL
    /// A security-scoped bookmark or broker token should be used at process boundaries.
    public var destinationToken: String?
    public var suggestedFilename: String?
    public var state: DownloadState
    public var receivedBytes: Int64
    public var totalBytes: Int64?
    public var contentHash: String?
    /// Opaque broker token for private resume data. Engine-provided bytes and filesystem paths are
    /// never stored in Browser Core metadata.
    public var resumeDataToken: String?
    public var failureDescription: String?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: DownloadID = DownloadID(),
        profileID: ProfileID,
        tabID: TabID? = nil,
        sourceURL: URL,
        destinationToken: String? = nil,
        suggestedFilename: String? = nil,
        state: DownloadState = .pending,
        receivedBytes: Int64 = 0,
        totalBytes: Int64? = nil,
        contentHash: String? = nil,
        resumeDataToken: String? = nil,
        failureDescription: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.profileID = profileID
        self.tabID = tabID
        self.sourceURL = sourceURL
        self.destinationToken = destinationToken
        self.suggestedFilename = suggestedFilename
        self.state = state
        self.receivedBytes = receivedBytes
        self.totalBytes = totalBytes
        self.contentHash = contentHash
        self.resumeDataToken = resumeDataToken
        self.failureDescription = failureDescription
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct DashboardDefinition: Hashable, Codable, Sendable, Identifiable {
    public var id: DashboardID
    public var profileID: ProfileID
    public var name: String
    /// Relative entry point within the dashboard's profile-isolated asset container.
    public var entryPoint: String
    public var assetRevision: String
    public var requestedPermissions: Set<PermissionScope>
    public var grantedPermissions: Set<PermissionScope>
    public var schemaVersion: UInt
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: DashboardID = DashboardID(),
        profileID: ProfileID,
        name: String,
        entryPoint: String = "index.html",
        assetRevision: String,
        requestedPermissions: Set<PermissionScope> = [],
        grantedPermissions: Set<PermissionScope> = [],
        schemaVersion: UInt = 1,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.profileID = profileID
        self.name = name
        self.entryPoint = entryPoint
        self.assetRevision = assetRevision
        self.requestedPermissions = requestedPermissions
        self.grantedPermissions = grantedPermissions
        self.schemaVersion = schemaVersion
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public enum ExtensionFormat: String, Hashable, Codable, Sendable {
    case chromium
    case webKit
    case gargantua
}

public struct ExtensionProfileBinding: Hashable, Codable, Sendable {
    public var profileID: ProfileID
    public var isEnabled: Bool
    public var grantedPermissions: Set<PermissionScope>
    /// Native extension formats are bound to a specific engine. Gargantua extensions leave this
    /// nil because their broker API is engine-independent and re-checks the active engine for each
    /// page operation.
    public var engineID: RenderingEngineID?
    /// Machine-readable reason surfaced by the common management UI (for example
    /// `requested-permissions-changed`). Nil means the binding is user-disabled or enabled.
    public var disabledReason: String?

    public init(
        profileID: ProfileID,
        isEnabled: Bool,
        grantedPermissions: Set<PermissionScope> = [],
        engineID: RenderingEngineID? = nil,
        disabledReason: String? = nil
    ) {
        self.profileID = profileID
        self.isEnabled = isEnabled
        self.grantedPermissions = grantedPermissions
        self.engineID = engineID
        self.disabledReason = disabledReason
    }
}

public struct BrowserExtensionMetadata: Hashable, Codable, Sendable, Identifiable {
    public var id: ExtensionID
    public var name: String
    public var version: String
    public var format: ExtensionFormat
    public var supportedEngines: Set<RenderingEngineID>
    public var requestedPermissions: Set<PermissionScope>
    public var profileBindings: [ExtensionProfileBinding]
    public var manifest: JSONValue
    public var installedAt: Date
    public var updatedAt: Date

    public init(
        id: ExtensionID,
        name: String,
        version: String,
        format: ExtensionFormat,
        supportedEngines: Set<RenderingEngineID>,
        requestedPermissions: Set<PermissionScope> = [],
        profileBindings: [ExtensionProfileBinding] = [],
        manifest: JSONValue = .object([:]),
        installedAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.format = format
        self.supportedEngines = supportedEngines
        self.requestedPermissions = requestedPermissions
        self.profileBindings = profileBindings
        self.manifest = manifest
        self.installedAt = installedAt
        self.updatedAt = updatedAt
    }
}

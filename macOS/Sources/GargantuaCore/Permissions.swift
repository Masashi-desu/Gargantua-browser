import Foundation

@frozen
public struct PermissionScope: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }

    public static let all = Self(rawValue: "*")
    public static let tabsRead = Self(rawValue: "tabs.read")
    public static let tabsControl = Self(rawValue: "tabs.control")
    public static let pageRead = Self(rawValue: "page.read")
    public static let pageControl = Self(rawValue: "page.control")
    public static let screenshots = Self(rawValue: "page.screenshot")
    public static let profilesRead = Self(rawValue: "profiles.read")
    public static let profilesControl = Self(rawValue: "profiles.control")
    public static let historyRead = Self(rawValue: "history.read")
    public static let historyWrite = Self(rawValue: "history.write")
    public static let bookmarksRead = Self(rawValue: "bookmarks.read")
    public static let bookmarksWrite = Self(rawValue: "bookmarks.write")
    public static let launcherRead = Self(rawValue: "launcher.read")
    public static let launcherWrite = Self(rawValue: "launcher.write")
    public static let downloadsControl = Self(rawValue: "downloads.control")
    public static let structuredDataRead = Self(rawValue: "data.read")
    public static let structuredDataWrite = Self(rawValue: "data.write")
    public static let workspaceRead = Self(rawValue: "workspace.read")
    public static let workspaceWrite = Self(rawValue: "workspace.write")
    public static let terminalExecute = Self(rawValue: "terminal.execute")
    public static let externalNetwork = Self(rawValue: "network.external")
    public static let developerTools = Self(rawValue: "developer-tools.control")
    public static let agentOperate = Self(rawValue: "agent.operate")
    public static let cameraCapture = Self(rawValue: "media.camera")
    public static let microphoneCapture = Self(rawValue: "media.microphone")
}

/// All callers use the same identity type, whether they originate in UI, an extension or an API.
public enum ActorIdentity: Hashable, Codable, Sendable {
    case user(String)
    case dashboard(DashboardID)
    case `extension`(ExtensionID)
    case cli(clientID: String)
    case mcp(agentID: String)
    case httpAPI(clientID: String)
    case system(component: String)

    public var kind: String {
        switch self {
        case .user: "user"
        case .dashboard: "dashboard"
        case .extension: "extension"
        case .cli: "cli"
        case .mcp: "mcp"
        case .httpAPI: "http-api"
        case .system: "system"
        }
    }

    public var identifier: String {
        switch self {
        case .user(let value), .system(let value): value
        case .dashboard(let value): value.description
        case .extension(let value): value.rawValue
        case .cli(let value), .mcp(let value), .httpAPI(let value): value
        }
    }

    public var stableKey: String { "\(kind):\(identifier)" }
}

public enum PermissionResource: Hashable, Codable, Sendable {
    case application
    case profile(ProfileID)
    case tab(TabID)
    case workspace(WorkspaceID)
    /// Broker-issued token, never an unrestricted raw filesystem path.
    case fileScope(token: String)
    case host(String)
    case data(namespace: DataNamespace)
}

public enum PermissionDecision: String, Hashable, Codable, Sendable {
    case allow
    case deny
}

public struct PermissionGrant: Hashable, Codable, Sendable, Identifiable {
    public var id: PermissionGrantID
    public var subject: ActorIdentity
    public var profileID: ProfileID?
    public var scope: PermissionScope
    public var resource: PermissionResource
    public var decision: PermissionDecision
    public var grantedBy: ActorIdentity
    public var createdAt: Date
    public var expiresAt: Date?

    public init(
        id: PermissionGrantID = PermissionGrantID(),
        subject: ActorIdentity,
        profileID: ProfileID? = nil,
        scope: PermissionScope,
        resource: PermissionResource,
        decision: PermissionDecision,
        grantedBy: ActorIdentity,
        createdAt: Date = Date(),
        expiresAt: Date? = nil
    ) {
        self.id = id
        self.subject = subject
        self.profileID = profileID
        self.scope = scope
        self.resource = resource
        self.decision = decision
        self.grantedBy = grantedBy
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }
}

public enum AuthorizationDenial: Hashable, Codable, Sendable {
    case noMatchingGrant
    case explicitlyDenied(PermissionGrantID)
}

public enum AuthorizationResult: Hashable, Codable, Sendable {
    case allowed(matchingGrantIDs: [PermissionGrantID])
    case denied(AuthorizationDenial)

    public var isAllowed: Bool {
        if case .allowed = self { return true }
        return false
    }
}

public enum PermissionEvaluator {
    /// Evaluates least privilege. An applicable deny always wins over allows.
    public static func evaluate(
        subject: ActorIdentity,
        profileID: ProfileID?,
        scope: PermissionScope,
        resource: PermissionResource,
        grants: some Sequence<PermissionGrant>,
        at date: Date = Date()
    ) -> AuthorizationResult {
        let applicable = grants.filter { grant in
            grant.subject == subject
                && (grant.profileID == nil || grant.profileID == profileID)
                && (grant.scope == .all || grant.scope == scope)
                && (grant.expiresAt == nil || grant.expiresAt! > date)
                && resourceMatches(grant.resource, request: resource, profileID: profileID)
        }

        if let denial = applicable.first(where: { $0.decision == .deny }) {
            return .denied(.explicitlyDenied(denial.id))
        }
        let allowed = applicable.filter { $0.decision == .allow }.map(\.id)
        return allowed.isEmpty ? .denied(.noMatchingGrant) : .allowed(matchingGrantIDs: allowed)
    }

    private static func resourceMatches(
        _ grant: PermissionResource,
        request: PermissionResource,
        profileID: ProfileID?
    ) -> Bool {
        switch grant {
        case .application:
            true
        case .profile(let grantedProfile):
            grantedProfile == profileID
        default:
            grant == request
        }
    }
}

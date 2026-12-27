import Foundation

public enum URLMatchPattern: Hashable, Codable, Sendable {
    case exact(URL)
    case origin(scheme: String, host: String, port: Int?)
    case host(String, includeSubdomains: Bool)
    case pathPrefix(host: String, path: String)
    case scheme(String)
}

public struct URLRoutingRule: Hashable, Codable, Sendable, Identifiable {
    public var id: URLRuleID
    public var pattern: URLMatchPattern
    public var profileID: ProfileID?
    public var engineID: RenderingEngineID?
    public var priority: Int
    public var isEnabled: Bool
    /// External opens only honor rules the user explicitly approved.
    public var wasExplicitlyApproved: Bool
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: URLRuleID = URLRuleID(),
        pattern: URLMatchPattern,
        profileID: ProfileID? = nil,
        engineID: RenderingEngineID? = nil,
        priority: Int = 0,
        isEnabled: Bool = true,
        wasExplicitlyApproved: Bool,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.pattern = pattern
        self.profileID = profileID
        self.engineID = engineID
        self.priority = priority
        self.isEnabled = isEnabled
        self.wasExplicitlyApproved = wasExplicitlyApproved
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public enum DefaultProfileRule: Hashable, Codable, Sendable {
    /// Safe default for AirDrop, external applications, CLI and API opens.
    case alwaysAsk
    /// This case can only be produced by an explicit user choice in settings.
    case explicitlySelected(ProfileID)
}

public enum URLRuleHandling: String, Hashable, Codable, Sendable {
    case disabled
    case explicitlyEnabled
}

public struct ExternalOpenPolicy: Hashable, Codable, Sendable {
    public var defaultProfile: DefaultProfileRule
    public var urlRuleHandling: URLRuleHandling

    public init(
        defaultProfile: DefaultProfileRule = .alwaysAsk,
        urlRuleHandling: URLRuleHandling = .disabled
    ) {
        self.defaultProfile = defaultProfile
        self.urlRuleHandling = urlRuleHandling
    }
}

public enum ExternalOpenSource: Hashable, Codable, Sendable {
    case airDrop
    case externalApplication(bundleIdentifier: String?)
    case cli(clientID: String?)
    case httpAPI(clientID: String)
    case mcp(agentID: String)
    case extensionProcess(ExtensionID)
    case other(String)
}

public struct ExternalOpenRequest: Hashable, Codable, Sendable {
    public var url: URL
    public var source: ExternalOpenSource

    public init(url: URL, source: ExternalOpenSource) {
        self.url = url
        self.source = source
    }
}

public enum ProfileResolutionReason: String, Hashable, Codable, Sendable {
    case explicitURLRule
    case explicitDefault
}

public enum ProfileSelectionDecision: Hashable, Codable, Sendable {
    case resolved(
        profileID: ProfileID,
        engineID: RenderingEngineID?,
        matchedRuleID: URLRuleID?,
        reason: ProfileResolutionReason
    )
    case requiresUserSelection(
        availableProfileIDs: [ProfileID],
        suggestedEngineID: RenderingEngineID?,
        matchedRuleID: URLRuleID?
    )
}

public enum AddressNavigationDecision: Hashable, Codable, Sendable {
    case resolved(profileID: ProfileID, engineID: RenderingEngineID?, matchedRuleID: URLRuleID?)
    case conflictingRules(availableProfileIDs: [ProfileID], suggestedEngineID: RenderingEngineID?)
}

import Foundation

public enum URLMatchPattern: Hashable, Codable, Sendable {
    case exact(URL)
    case origin(scheme: String, host: String, port: Int?)
    case host(String, includeSubdomains: Bool)
    case pathPrefix(host: String, path: String)
    case scheme(String)

    public func matches(_ url: URL) -> Bool {
        switch self {
        case .exact(let expected):
            return url.absoluteString == expected.absoluteString
        case .origin(let scheme, let host, let port):
            return url.scheme?.lowercased() == scheme.lowercased()
                && url.host?.lowercased() == host.lowercased()
                && url.port == port
        case .host(let expected, let includeSubdomains):
            guard let actual = url.host?.lowercased() else { return false }
            let normalized = expected.lowercased()
            return actual == normalized || (includeSubdomains && actual.hasSuffix("." + normalized))
        case .pathPrefix(let host, let path):
            return url.host?.lowercased() == host.lowercased() && url.path.hasPrefix(path)
        case .scheme(let expected):
            return url.scheme?.lowercased() == expected.lowercased()
        }
    }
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

public enum AddressNavigationResolver {
    /// Address-bar navigation never applies the external-open default profile. Only an explicitly
    /// enabled and approved URL rule may move it to another profile/engine.
    public static func resolve(
        url: URL,
        currentProfileID: ProfileID,
        profiles: some Sequence<BrowserProfile>,
        rules: some Sequence<URLRoutingRule>,
        ruleHandling: URLRuleHandling
    ) -> AddressNavigationDecision {
        let available = profiles.sorted { $0.createdAt < $1.createdAt }
        let availableIDs = Set(available.map(\.id))
        guard availableIDs.contains(currentProfileID), ruleHandling == .explicitlyEnabled else {
            return .resolved(profileID: currentProfileID, engineID: nil, matchedRuleID: nil)
        }
        let matches = rules.filter {
            $0.isEnabled && $0.wasExplicitlyApproved && $0.pattern.matches(url)
                && ($0.profileID == nil || availableIDs.contains($0.profileID!))
        }.sorted {
            if $0.priority == $1.priority { return $0.createdAt < $1.createdAt }
            return $0.priority > $1.priority
        }
        guard let highest = matches.first else {
            return .resolved(profileID: currentProfileID, engineID: nil, matchedRuleID: nil)
        }
        let peers = matches.filter { $0.priority == highest.priority }
        let outcomes = Set(peers.map {
            AddressRuleOutcome(profileID: $0.profileID ?? currentProfileID, engineID: $0.engineID)
        })
        guard outcomes.count == 1, let outcome = outcomes.first else {
            let engines = Set(peers.compactMap(\.engineID))
            return .conflictingRules(
                availableProfileIDs: available.map(\.id),
                suggestedEngineID: engines.count == 1 ? engines.first : nil
            )
        }
        return .resolved(
            profileID: outcome.profileID,
            engineID: outcome.engineID,
            matchedRuleID: highest.id
        )
    }

    private struct AddressRuleOutcome: Hashable {
        let profileID: ProfileID
        let engineID: RenderingEngineID?
    }
}

public enum ExternalOpenResolver {
    public static func resolve(
        request: ExternalOpenRequest,
        profiles: some Sequence<BrowserProfile>,
        rules: some Sequence<URLRoutingRule>,
        policy: ExternalOpenPolicy
    ) -> ProfileSelectionDecision {
        let available = profiles.sorted { lhs, rhs in
            if lhs.createdAt == rhs.createdAt { return lhs.id.description < rhs.id.description }
            return lhs.createdAt < rhs.createdAt
        }
        let availableIDs = Set(available.map(\.id))

        if policy.urlRuleHandling == .explicitlyEnabled {
            let matchingRules = rules
                .filter {
                    $0.isEnabled
                        && $0.wasExplicitlyApproved
                        && $0.pattern.matches(request.url)
                        && ($0.profileID == nil || availableIDs.contains($0.profileID!))
                }
                .sorted {
                    if $0.priority == $1.priority { return $0.createdAt < $1.createdAt }
                    return $0.priority > $1.priority
                }

            if let highest = matchingRules.first {
                let peers = matchingRules.filter { $0.priority == highest.priority }
                let outcomes = Set(peers.map { RuleOutcome(profileID: $0.profileID, engineID: $0.engineID) })
                if outcomes.count > 1 {
                    let suggestedEngines = Set(peers.compactMap(\.engineID))
                    return .requiresUserSelection(
                        availableProfileIDs: available.map(\.id),
                        suggestedEngineID: suggestedEngines.count == 1 ? suggestedEngines.first : nil,
                        matchedRuleID: nil
                    )
                }
                let rule = highest
                if let profileID = rule.profileID {
                    return .resolved(
                        profileID: profileID,
                        engineID: rule.engineID,
                        matchedRuleID: rule.id,
                        reason: .explicitURLRule
                    )
                }
                return .requiresUserSelection(
                    availableProfileIDs: available.map(\.id),
                    suggestedEngineID: rule.engineID,
                    matchedRuleID: rule.id
                )
            }
        }

        if case .explicitlySelected(let profileID) = policy.defaultProfile,
           availableIDs.contains(profileID) {
            return .resolved(
                profileID: profileID,
                engineID: nil,
                matchedRuleID: nil,
                reason: .explicitDefault
            )
        }

        return .requiresUserSelection(
            availableProfileIDs: available.map(\.id),
            suggestedEngineID: nil,
            matchedRuleID: nil
        )
    }

    private struct RuleOutcome: Hashable {
        var profileID: ProfileID?
        var engineID: RenderingEngineID?
    }
}

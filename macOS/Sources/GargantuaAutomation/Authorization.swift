import Foundation

public enum AutomationAuthorizationError: Error, Equatable, Sendable, LocalizedError {
    case malformedAuthorizationHeader
    case invalidToken
    case tokenTooShort
    case invalidTokenCharacters
    case unknownCommand(String)

    public var errorDescription: String? {
        switch self {
        case .malformedAuthorizationHeader:
            "Authorization must contain exactly one Bearer credential."
        case .invalidToken:
            "The bearer token is invalid or has been revoked."
        case .tokenTooShort:
            "Bearer tokens must contain at least 32 UTF-8 bytes."
        case .invalidTokenCharacters:
            "Bearer tokens must contain printable ASCII without whitespace."
        case let .unknownCommand(command):
            "No authorization policy is registered for \(command)."
        }
    }
}

public enum BearerAuthorization {
    /// Parses an RFC 6750-style Authorization header without accepting ambiguous extra values.
    public static func token(from header: String?) throws -> String {
        guard let header else { throw AutomationAuthorizationError.malformedAuthorizationHeader }
        let parts = header.split(whereSeparator: { $0.isWhitespace })
        guard parts.count == 2,
              parts[0].caseInsensitiveCompare("Bearer") == .orderedSame,
              !parts[1].isEmpty
        else {
            throw AutomationAuthorizationError.malformedAuthorizationHeader
        }
        return String(parts[1])
    }
}

public protocol BearerAuthenticating: Sendable {
    func authenticate(bearerToken: String) async throws -> AutomationPrincipal?
}

/// An actor-backed token store suitable for the local server. Tokens are compared in constant
/// time and are deliberately not exposed by any read API. Production code should generate at
/// least 256 bits of random token material and store it in Keychain before registering it here.
public actor InMemoryBearerTokenAuthenticator: BearerAuthenticating {
    private struct Entry: Sendable {
        let tokenBytes: [UInt8]
        let principal: AutomationPrincipal
    }

    private var entries: [Entry]

    public init(tokens: [(token: String, principal: AutomationPrincipal)] = []) throws {
        self.entries = []
        for item in tokens {
            try Self.validateToken(item.token)
            entries.append(Entry(tokenBytes: Array(item.token.utf8), principal: item.principal))
        }
    }

    public func register(token: String, principal: AutomationPrincipal) throws {
        try Self.validateToken(token)
        let bytes = Array(token.utf8)
        entries.removeAll { Self.constantTimeEqual($0.tokenBytes, bytes) }
        entries.append(Entry(tokenBytes: bytes, principal: principal))
    }

    public func revoke(token: String) {
        let bytes = Array(token.utf8)
        entries.removeAll { Self.constantTimeEqual($0.tokenBytes, bytes) }
    }

    public func revokeAll(forPrincipalID principalID: String) {
        entries.removeAll { $0.principal.id == principalID }
    }

    public func authenticate(bearerToken: String) async throws -> AutomationPrincipal? {
        let candidate = Array(bearerToken.utf8)
        var match: AutomationPrincipal?
        // Do not stop at the first match, so the number and position of entries do not reveal it.
        for entry in entries where Self.constantTimeEqual(entry.tokenBytes, candidate) {
            match = entry.principal
        }
        return match
    }

    private static func validateToken(_ token: String) throws {
        guard token.utf8.count >= 32 else { throw AutomationAuthorizationError.tokenTooShort }
        guard token.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else {
            throw AutomationAuthorizationError.invalidTokenCharacters
        }
    }

    private static func constantTimeEqual(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        let length = max(lhs.count, rhs.count)
        var difference = UInt(lhs.count ^ rhs.count)
        for index in 0..<length {
            let left = index < lhs.count ? lhs[index] : 0
            let right = index < rhs.count ? rhs[index] : 0
            difference |= UInt(left ^ right)
        }
        return difference == 0
    }
}

public enum AutomationAuthorizationRequirement: Equatable, Sendable {
    case scopes(Set<AutomationScope>)
    case denied
}

public protocol AutomationAuthorizationPolicy: Sendable {
    func requirement(for command: AutomationCommand) async -> AutomationAuthorizationRequirement
}

/// Secure-by-default policy for Gargantua's standard automation command vocabulary.
/// Unknown methods are denied until the embedding application explicitly registers them.
public struct StandardAutomationAuthorizationPolicy: AutomationAuthorizationPolicy, Sendable {
    private let customRequirements: [String: Set<AutomationScope>]

    public init(customRequirements: [String: Set<AutomationScope>] = [:]) {
        self.customRequirements = customRequirements
    }

    public func requirement(for command: AutomationCommand) async -> AutomationAuthorizationRequirement {
        if let custom = customRequirements[command.name] { return .scopes(custom) }

        return switch command.name {
        case AutomationCommandName.serverStatus:
            .scopes([.serverRead])
        case AutomationCommandName.serverStop:
            .scopes([.serverControl])
        case AutomationCommandName.auditList:
            .scopes([.auditRead])
        case AutomationCommandName.profileList, AutomationCommandName.profileGet:
            .scopes([.profileRead])
        case AutomationCommandName.profileCreate, AutomationCommandName.profileUpdate,
             AutomationCommandName.profileDelete, AutomationCommandName.profileSelect:
            .scopes([.profileWrite])
        case AutomationCommandName.tabList, AutomationCommandName.tabGet:
            .scopes([.tabRead])
        case AutomationCommandName.tabOpen, AutomationCommandName.tabClose,
             AutomationCommandName.tabActivate, AutomationCommandName.tabNavigate,
             AutomationCommandName.open:
            .scopes([.tabWrite])
        case AutomationCommandName.dataGet, AutomationCommandName.dataList,
             AutomationCommandName.dataQuery:
            .scopes([.dataRead])
        case AutomationCommandName.dataPut, AutomationCommandName.dataDelete:
            .scopes([.dataWrite])
        case AutomationCommandName.workspaceList, AutomationCommandName.workspaceTree,
             AutomationCommandName.workspaceRead,
             AutomationCommandName.workspaceSearch, AutomationCommandName.workspaceDiff:
            .scopes([.workspaceRead])
        case AutomationCommandName.workspaceWrite:
            .scopes([.workspaceWrite])
        case AutomationCommandName.workspaceTerminal:
            .scopes([.workspaceTerminal])
        case AutomationCommandName.workspaceGrantList, AutomationCommandName.workspaceEditorStatus:
            .scopes([.workspaceRead])
        case AutomationCommandName.workspaceRegister, AutomationCommandName.workspaceUpdate,
             AutomationCommandName.workspaceRevoke, AutomationCommandName.workspaceEditorStart,
             AutomationCommandName.workspaceEditorStop:
            .scopes([.workspaceManage])
        case AutomationCommandName.pageGet:
            .scopes([.pageRead])
        case AutomationCommandName.pageScreenshot:
            .scopes([.pageCapture])
        case AutomationCommandName.pageInteract:
            .scopes([.pageInteract])
        case AutomationCommandName.pageDevTools:
            .scopes([.pageDevTools])
        default:
            .denied
        }
    }
}

/// Useful when a host application wants a single registry to own policy decisions.
public struct ClosureAutomationAuthorizationPolicy: AutomationAuthorizationPolicy, Sendable {
    private let closure: @Sendable (AutomationCommand) async -> AutomationAuthorizationRequirement

    public init(
        _ closure: @escaping @Sendable (AutomationCommand) async -> AutomationAuthorizationRequirement
    ) {
        self.closure = closure
    }

    public func requirement(for command: AutomationCommand) async -> AutomationAuthorizationRequirement {
        await closure(command)
    }
}

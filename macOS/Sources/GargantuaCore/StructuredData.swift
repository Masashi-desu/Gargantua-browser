import Foundation

public enum StructuredDataOwner: Hashable, Codable, Sendable {
    case user(String)
    case dashboard(DashboardID)
    case `extension`(ExtensionID)
    case agent(String)
    case system(String)

    public var kind: String {
        switch self {
        case .user: "user"
        case .dashboard: "dashboard"
        case .extension: "extension"
        case .agent: "agent"
        case .system: "system"
        }
    }

    public var identifier: String {
        switch self {
        case .user(let value), .agent(let value), .system(let value): value
        case .dashboard(let value): value.description
        case .extension(let value): value.rawValue
        }
    }
}

/// Arbitrary structured values retain ownership and authorization metadata next to the value.
public struct ArbitraryDataRecord: Hashable, Codable, Sendable, Identifiable {
    public var id: ArbitraryDataRecordID
    public var namespace: DataNamespace
    public var key: String
    public var owner: StructuredDataOwner
    public var profileID: ProfileID
    public var permissions: Set<PermissionScope>
    public var schemaVersion: UInt
    public var value: JSONValue
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: ArbitraryDataRecordID = ArbitraryDataRecordID(),
        namespace: DataNamespace,
        key: String,
        owner: StructuredDataOwner,
        profileID: ProfileID,
        permissions: Set<PermissionScope>,
        schemaVersion: UInt,
        value: JSONValue,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.namespace = namespace
        self.key = key
        self.owner = owner
        self.profileID = profileID
        self.permissions = permissions
        self.schemaVersion = schemaVersion
        self.value = value
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct AuditResource: Hashable, Codable, Sendable {
    public var kind: String
    public var identifier: String

    public init(kind: String, identifier: String) {
        self.kind = kind
        self.identifier = identifier
    }
}

public enum AuditOutcome: String, Hashable, Codable, Sendable {
    case succeeded
    case denied
    case failed
}

public struct AuditEvent: Hashable, Codable, Sendable, Identifiable {
    public var id: AuditEventID
    public var timestamp: Date
    public var actor: ActorIdentity
    public var action: String
    public var resource: AuditResource
    public var profileID: ProfileID?
    public var outcome: AuditOutcome
    public var metadata: [String: JSONValue]

    public init(
        id: AuditEventID = AuditEventID(),
        timestamp: Date = Date(),
        actor: ActorIdentity,
        action: String,
        resource: AuditResource,
        profileID: ProfileID? = nil,
        outcome: AuditOutcome,
        metadata: [String: JSONValue] = [:]
    ) {
        self.id = id
        self.timestamp = timestamp
        self.actor = actor
        self.action = action
        self.resource = resource
        self.profileID = profileID
        self.outcome = outcome
        self.metadata = metadata
    }
}

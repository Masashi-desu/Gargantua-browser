import Foundation

/// A lossless, Sendable representation of a JSON value used at the automation boundary.
public indirect enum JSONValue: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .integer(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "The value is not valid JSON."
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case let .bool(value):
            try container.encode(value)
        case let .integer(value):
            try container.encode(value)
        case let .number(value):
            guard value.isFinite else {
                throw EncodingError.invalidValue(
                    value,
                    .init(codingPath: encoder.codingPath, debugDescription: "JSON numbers must be finite.")
                )
            }
            try container.encode(value)
        case let .string(value):
            try container.encode(value)
        case let .array(value):
            try container.encode(value)
        case let .object(value):
            try container.encode(value)
        }
    }

    public var objectValue: [String: JSONValue]? {
        guard case let .object(value) = self else { return nil }
        return value
    }

    public var arrayValue: [JSONValue]? {
        guard case let .array(value) = self else { return nil }
        return value
    }

    public var stringValue: String? {
        guard case let .string(value) = self else { return nil }
        return value
    }

    public var integerValue: Int64? {
        switch self {
        case let .integer(value): value
        case let .number(value) where value.rounded() == value: Int64(exactly: value)
        default: nil
        }
    }

    public var boolValue: Bool? {
        guard case let .bool(value) = self else { return nil }
        return value
    }

    public subscript(key: String) -> JSONValue? {
        objectValue?[key]
    }

    public static func from<T: Encodable & Sendable>(
        _ value: T,
        encoder: JSONEncoder = JSONEncoder(),
        decoder: JSONDecoder = JSONDecoder()
    ) throws -> JSONValue {
        try decoder.decode(JSONValue.self, from: encoder.encode(value))
    }

    public func decode<T: Decodable & Sendable>(
        _ type: T.Type,
        encoder: JSONEncoder = JSONEncoder(),
        decoder: JSONDecoder = JSONDecoder()
    ) throws -> T {
        try decoder.decode(type, from: encoder.encode(self))
    }
}

extension JSONValue: ExpressibleByNilLiteral {
    public init(nilLiteral: ()) { self = .null }
}

extension JSONValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension JSONValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int64) { self = .integer(value) }
}

extension JSONValue: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) { self = .number(value) }
}

extension JSONValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
}

extension JSONValue: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
}

extension JSONValue: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(uniqueKeysWithValues: elements))
    }
}

/// A permission scope. Wildcards are explicit: `tab.*` covers `tab.read`, while `tab` does not.
public struct AutomationScope: RawRepresentable, Codable, Hashable, Sendable, ExpressibleByStringLiteral {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue.lowercased()
    }

    public init(stringLiteral value: String) {
        self.init(rawValue: value)
    }

    public static let all: Self = "*"
    public static let profileRead: Self = "profile.read"
    public static let profileWrite: Self = "profile.write"
    public static let tabRead: Self = "tab.read"
    public static let tabWrite: Self = "tab.write"
    public static let pageRead: Self = "page.read"
    public static let pageInteract: Self = "page.interact"
    public static let pageCapture: Self = "page.capture"
    public static let pageDevTools: Self = "page.devtools"
    public static let dataRead: Self = "data.read"
    public static let dataWrite: Self = "data.write"
    public static let workspaceRead: Self = "workspace.read"
    public static let workspaceWrite: Self = "workspace.write"
    public static let workspaceTerminal: Self = "workspace.terminal"
    public static let workspaceManage: Self = "workspace.manage"
    public static let serverRead: Self = "server.read"
    public static let serverControl: Self = "server.control"
    public static let auditRead: Self = "audit.read"
}

public enum AutomationPrincipalKind: String, Codable, Sendable {
    case user
    case commandLine
    case mcpAgent
    case extensionProcess
    case dashboard
    case internalService
}

/// Optional resource-level limits carried alongside scopes. The Core must enforce these limits
/// when resolving a concrete profile, namespace, or workspace path.
public struct AutomationResourceBoundary: Codable, Equatable, Sendable {
    public var profileIDs: Set<String>?
    public var tabIDs: Set<String>?
    public var dataNamespaces: Set<String>?
    public var workspaceRootIDs: Set<String>?
    /// Component-aware relative prefixes keyed by workspace root ID.
    public var workspacePathPrefixes: [String: Set<String>]?
    public var origins: Set<String>?
    public var expiresAt: Date?

    public init(
        profileIDs: Set<String>? = nil,
        tabIDs: Set<String>? = nil,
        dataNamespaces: Set<String>? = nil,
        workspaceRootIDs: Set<String>? = nil,
        workspacePathPrefixes: [String: Set<String>]? = nil,
        origins: Set<String>? = nil,
        expiresAt: Date? = nil
    ) {
        self.profileIDs = profileIDs
        self.tabIDs = tabIDs
        self.dataNamespaces = dataNamespaces
        self.workspaceRootIDs = workspaceRootIDs
        self.workspacePathPrefixes = workspacePathPrefixes
        self.origins = origins
        self.expiresAt = expiresAt
    }

    public static let unrestricted = Self()
}

public struct AutomationPrincipal: Codable, Equatable, Sendable {
    public let id: String
    public let kind: AutomationPrincipalKind
    public let displayName: String
    public let scopes: Set<AutomationScope>
    public let boundary: AutomationResourceBoundary

    public init(
        id: String,
        kind: AutomationPrincipalKind,
        displayName: String,
        scopes: Set<AutomationScope>,
        boundary: AutomationResourceBoundary = .unrestricted
    ) {
        self.id = id
        self.kind = kind
        self.displayName = displayName
        self.scopes = scopes
        self.boundary = boundary
    }

    public func hasScope(_ required: AutomationScope) -> Bool {
        if let expiresAt = boundary.expiresAt, expiresAt <= Date() { return false }
        return scopes.contains { granted in
            if granted == .all || granted == required { return true }
            guard granted.rawValue.hasSuffix(".*") else { return false }
            return required.rawValue.hasPrefix(String(granted.rawValue.dropLast()) )
        }
    }

    public func hasAllScopes(_ required: Set<AutomationScope>) -> Bool {
        required.allSatisfy(hasScope)
    }
}

public enum AutomationTransport: String, Codable, Sendable {
    case http
    case webSocket
    case commandLine
    case mcp
    case internalCall
}

public struct AutomationRequestContext: Codable, Sendable {
    public let requestID: UUID
    public let principal: AutomationPrincipal
    public let transport: AutomationTransport
    public let remoteAddress: String
    public let origin: String?
    public let receivedAt: Date

    public init(
        requestID: UUID = UUID(),
        principal: AutomationPrincipal,
        transport: AutomationTransport,
        remoteAddress: String,
        origin: String? = nil,
        receivedAt: Date = Date()
    ) {
        self.requestID = requestID
        self.principal = principal
        self.transport = transport
        self.remoteAddress = remoteAddress
        self.origin = origin
        self.receivedAt = receivedAt
    }
}

public struct AutomationCommand: Codable, Equatable, Sendable {
    public let name: String
    public let arguments: JSONValue

    public init(name: String, arguments: JSONValue = .object([:])) {
        self.name = name
        self.arguments = arguments
    }
}

public enum AutomationCommandName {
    public static let serverStatus = "server.status"
    public static let serverStop = "server.stop"
    public static let auditList = "audit.list"
    public static let profileList = "profile.list"
    public static let profileGet = "profile.get"
    public static let profileCreate = "profile.create"
    public static let profileUpdate = "profile.update"
    public static let profileDelete = "profile.delete"
    public static let profileSelect = "profile.select"
    public static let tabList = "tab.list"
    public static let tabGet = "tab.get"
    public static let tabOpen = "tab.open"
    public static let tabClose = "tab.close"
    public static let tabActivate = "tab.activate"
    public static let tabNavigate = "tab.navigate"
    public static let open = "open"
    public static let dataGet = "data.get"
    public static let dataList = "data.list"
    public static let dataQuery = "data.query"
    public static let dataPut = "data.put"
    public static let dataDelete = "data.delete"
    public static let workspaceList = "workspace.list"
    public static let workspaceTree = "workspace.tree"
    public static let workspaceRead = "workspace.read"
    public static let workspaceSearch = "workspace.search"
    public static let workspaceDiff = "workspace.diff"
    public static let workspaceWrite = "workspace.write"
    public static let workspaceTerminal = "workspace.terminal"
    public static let workspaceGrantList = "workspace.grant.list"
    public static let workspaceRegister = "workspace.register"
    public static let workspaceUpdate = "workspace.update"
    public static let workspaceRevoke = "workspace.revoke"
    public static let workspaceEditorStart = "workspace.editor.start"
    public static let workspaceEditorStop = "workspace.editor.stop"
    public static let workspaceEditorStatus = "workspace.editor.status"
    public static let pageGet = "page.get"
    public static let pageScreenshot = "page.screenshot"
    public static let pageInteract = "page.interact"
    public static let pageDevTools = "page.devtools"
}

// MARK: - Common DTOs

public struct AutomationProfileDTO: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let isDefault: Bool
    public let dashboardURL: String?

    public init(id: String, name: String, isDefault: Bool, dashboardURL: String? = nil) {
        self.id = id
        self.name = name
        self.isDefault = isDefault
        self.dashboardURL = dashboardURL
    }
}

public struct AutomationTabDTO: Codable, Equatable, Sendable {
    public let id: String
    public let windowID: String
    public let profileID: String
    public let engineID: String
    public let url: String
    public let title: String?
    public let isActive: Bool

    public init(
        id: String,
        windowID: String,
        profileID: String,
        engineID: String,
        url: String,
        title: String? = nil,
        isActive: Bool
    ) {
        self.id = id
        self.windowID = windowID
        self.profileID = profileID
        self.engineID = engineID
        self.url = url
        self.title = title
        self.isActive = isActive
    }
}

public struct AutomationServerStatusDTO: Codable, Equatable, Sendable {
    public let service: String
    public let version: String
    public let startedAt: Date
    public let boundHost: String
    public let boundPort: UInt16

    public init(service: String, version: String, startedAt: Date, boundHost: String, boundPort: UInt16) {
        self.service = service
        self.version = version
        self.startedAt = startedAt
        self.boundHost = boundHost
        self.boundPort = boundPort
    }
}

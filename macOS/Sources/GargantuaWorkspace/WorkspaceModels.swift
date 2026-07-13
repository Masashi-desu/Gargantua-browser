import Foundation
import GargantuaCore

public struct WorkspacePermission: OptionSet, Codable, Sendable, Hashable {
    public let rawValue: Int

    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let list = Self(rawValue: 1 << 0)
    public static let read = Self(rawValue: 1 << 1)
    public static let search = Self(rawValue: 1 << 2)
    public static let write = Self(rawValue: 1 << 3)
    public static let terminal = Self(rawValue: 1 << 4)
    public static let editor = Self(rawValue: 1 << 5)
    public static let readOnly: Self = [.list, .read, .search]
}

public struct WorkspaceGrant: Codable, Sendable, Hashable {
    public let id: WorkspaceID
    public let profileID: ProfileID
    public let root: URL
    public let permissions: WorkspacePermission
    public let bookmarkData: Data?
    /// Persistent identity of the directory selected by the user. Older grant payloads omit these
    /// fields and are enriched after the first successful descriptor-backed restore.
    public let rootDeviceID: UInt64?
    public let rootInodeID: UInt64?
    /// Sticky fail-closed marker set after any restore cannot prove the persisted directory
    /// authority. Only an explicit re-selection creates a new grant with this cleared.
    public let requiresReselection: Bool
    public let displayName: String
    public let createdAt: Date

    public init(
        id: WorkspaceID,
        profileID: ProfileID,
        root: URL,
        permissions: WorkspacePermission,
        bookmarkData: Data? = nil,
        rootDeviceID: UInt64? = nil,
        rootInodeID: UInt64? = nil,
        requiresReselection: Bool = false,
        displayName: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.profileID = profileID
        self.root = root
        self.permissions = permissions
        self.bookmarkData = bookmarkData
        self.rootDeviceID = rootDeviceID
        self.rootInodeID = rootInodeID
        self.requiresReselection = requiresReselection
        self.displayName = displayName ?? root.lastPathComponent
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, profileID, root, permissions, bookmarkData, rootDeviceID, rootInodeID
        case requiresReselection, displayName, createdAt
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(WorkspaceID.self, forKey: .id)
        profileID = try values.decode(ProfileID.self, forKey: .profileID)
        root = try values.decode(URL.self, forKey: .root)
        permissions = try values.decode(WorkspacePermission.self, forKey: .permissions)
        bookmarkData = try values.decodeIfPresent(Data.self, forKey: .bookmarkData)
        rootDeviceID = try values.decodeIfPresent(UInt64.self, forKey: .rootDeviceID)
        rootInodeID = try values.decodeIfPresent(UInt64.self, forKey: .rootInodeID)
        requiresReselection = try values.decodeIfPresent(Bool.self, forKey: .requiresReselection) ?? false
        displayName = try values.decodeIfPresent(String.self, forKey: .displayName) ?? root.lastPathComponent
        createdAt = try values.decodeIfPresent(Date.self, forKey: .createdAt) ?? .distantPast
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(profileID, forKey: .profileID)
        try values.encode(root, forKey: .root)
        try values.encode(permissions, forKey: .permissions)
        try values.encodeIfPresent(bookmarkData, forKey: .bookmarkData)
        try values.encodeIfPresent(rootDeviceID, forKey: .rootDeviceID)
        try values.encodeIfPresent(rootInodeID, forKey: .rootInodeID)
        try values.encode(requiresReselection, forKey: .requiresReselection)
        try values.encode(displayName, forKey: .displayName)
        try values.encode(createdAt, forKey: .createdAt)
    }
}

public struct WorkspaceEntry: Codable, Sendable, Hashable {
    public var relativePath: String
    public var isDirectory: Bool
    public var isSymbolicLink: Bool
    public var byteCount: Int64?
    public var modifiedAt: Date?
}

public struct WorkspaceSearchMatch: Codable, Sendable, Hashable {
    public var relativePath: String
    public var line: Int
    public var column: Int
    public var preview: String
}

public enum WorkspaceError: Error, LocalizedError, Equatable {
    case unknownWorkspace
    case permissionDenied
    case pathEscapesRoot
    case notRegularFile
    case payloadTooLarge
    case executableDenied
    case invalidRelativePath
    case staleSecurityScopedBookmark
    case invalidWorkspaceIdentifier
    case workspaceAlreadyRegistered
    case editorNotConfigured
    case editorAlreadyRunning
    case processFailed(Int32, String)

    public var errorDescription: String? {
        switch self {
        case .unknownWorkspace: "The workspace grant does not exist."
        case .permissionDenied: "The workspace grant does not include this permission."
        case .pathEscapesRoot: "The path resolves outside the workspace root."
        case .notRegularFile: "The path is not a regular file."
        case .payloadTooLarge: "The workspace payload exceeds the configured limit."
        case .executableDenied: "The executable is not allowed by the terminal policy."
        case .invalidRelativePath: "The workspace path is not a valid relative path."
        case .staleSecurityScopedBookmark: "The workspace bookmark is stale and must be selected again."
        case .invalidWorkspaceIdentifier: "The workspace identifier is invalid."
        case .workspaceAlreadyRegistered: "The workspace identifier is already bound to a directory authority."
        case .editorNotConfigured: "OpenVSCode Server has not been explicitly configured."
        case .editorAlreadyRunning: "An editor session is already running for this workspace."
        case let .processFailed(code, message): "The process exited with code \(code): \(message)"
        }
    }
}

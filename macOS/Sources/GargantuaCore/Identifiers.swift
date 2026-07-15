import Foundation

/// A UUID-backed identifier whose phantom tag prevents mixing unrelated entities.
@frozen
public struct Identifier<Tag: Sendable>: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: UUID

    public init(rawValue: UUID) {
        self.rawValue = rawValue
    }

    public init() {
        self.init(rawValue: UUID())
    }

    public var description: String { rawValue.uuidString.lowercased() }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        guard let uuid = UUID(uuidString: value) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Expected a UUID string"
            )
        }
        self.init(rawValue: uuid)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

public enum ProfileIDTag: Sendable {}
public enum WindowIDTag: Sendable {}
public enum TabIDTag: Sendable {}
public enum HistoryEntryIDTag: Sendable {}
public enum BookmarkIDTag: Sendable {}
public enum DownloadIDTag: Sendable {}
public enum PermissionGrantIDTag: Sendable {}
public enum URLRuleIDTag: Sendable {}
public enum DashboardIDTag: Sendable {}
public enum LauncherItemIDTag: Sendable {}
public enum AuditEventIDTag: Sendable {}
public enum EngineSwitchIDTag: Sendable {}
public enum ArbitraryDataRecordIDTag: Sendable {}

public typealias ProfileID = Identifier<ProfileIDTag>
public typealias WindowID = Identifier<WindowIDTag>
public typealias TabID = Identifier<TabIDTag>
public typealias HistoryEntryID = Identifier<HistoryEntryIDTag>
public typealias BookmarkID = Identifier<BookmarkIDTag>
public typealias DownloadID = Identifier<DownloadIDTag>
public typealias PermissionGrantID = Identifier<PermissionGrantIDTag>
public typealias URLRuleID = Identifier<URLRuleIDTag>
public typealias DashboardID = Identifier<DashboardIDTag>
public typealias LauncherItemID = Identifier<LauncherItemIDTag>
public typealias AuditEventID = Identifier<AuditEventIDTag>
public typealias EngineSwitchID = Identifier<EngineSwitchIDTag>
public typealias ArbitraryDataRecordID = Identifier<ArbitraryDataRecordIDTag>

/// Stable, extensible engine identifier. Third-party engines should use a reverse-DNS value.
@frozen
public struct RenderingEngineID: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }

    public static let webkit = Self(rawValue: "org.gargantua.engine.webkit")
    public static let chromium = Self(rawValue: "org.gargantua.engine.chromium")
}

/// Extension IDs intentionally remain strings to support Chromium, WebKit and Gargantua formats.
@frozen
public struct ExtensionID: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

@frozen
public struct WorkspaceID: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

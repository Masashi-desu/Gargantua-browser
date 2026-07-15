import Foundation

/// A profile-owned shortcut shown by the bundled new-tab launcher.
public struct LauncherItem: Hashable, Codable, Sendable, Identifiable {
    public var id: LauncherItemID
    public var profileID: ProfileID
    public var title: String
    public var url: URL
    public var sortOrder: Int
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: LauncherItemID = LauncherItemID(),
        profileID: ProfileID,
        title: String,
        url: URL,
        sortOrder: Int = 0,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.profileID = profileID
        self.title = title
        self.url = url
        self.sortOrder = sortOrder
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

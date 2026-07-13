import Foundation
import GargantuaCore

extension GargantuaRuntime {
    @discardableResult
    public func addBookmark(
        profileID: ProfileID,
        url: URL,
        title: String,
        parentID: BookmarkID? = nil
    ) async throws -> Bookmark {
        try ensureProfileIsActive(profileID)
        guard await core.profile(id: profileID) != nil else { throw BrowserCoreError.missingProfile(profileID) }
        let bookmark = Bookmark(
            profileID: profileID,
            parentID: parentID,
            title: title.isEmpty ? (url.host ?? url.absoluteString) : title,
            url: url
        )
        try await repository.saveBookmark(bookmark)
        do {
            try await core.upsertBookmark(bookmark)
        } catch {
            try? await repository.deleteBookmark(id: bookmark.id)
            throw error
        }
        emit(.stateChanged(await core.snapshot()))
        return bookmark
    }

    public func deleteBookmark(_ id: BookmarkID) async throws {
        guard let bookmark = try await repository.bookmark(id: id) else {
            throw BrowserCoreError.missingEntity(kind: "bookmark", id: id.description)
        }
        try await repository.deleteBookmark(id: id)
        do {
            try await core.removeBookmark(id: id)
        } catch {
            try? await repository.saveBookmark(bookmark)
            throw error
        }
        emit(.stateChanged(await core.snapshot()))
    }

    public func clearHistory(profileID: ProfileID) async throws {
        try ensureProfileIsActive(profileID)
        guard await core.profile(id: profileID) != nil else { throw BrowserCoreError.missingProfile(profileID) }
        try await repository.deleteHistory(profileID: profileID)
        try await core.clearHistory(profileID: profileID)
        emit(.stateChanged(await core.snapshot()))
    }

    public func saveDownload(_ download: BrowserDownload) async throws {
        try ensureProfileIsActive(download.profileID)
        try await repository.saveDownload(download)
        try await core.upsertDownload(download)
        emit(.stateChanged(await core.snapshot()))
    }
}

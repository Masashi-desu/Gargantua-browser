import Foundation
import GargantuaCore

extension GargantuaRuntime {
    @discardableResult
    public func addBookmark(
        profileID: ProfileID,
        url: URL,
        title: String,
        parentID: BookmarkID? = nil,
        root: BookmarkRoot = .bar
    ) async throws -> Bookmark {
        try await createBookmark(
            profileID: profileID,
            title: title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? (url.host ?? url.absoluteString)
                : title,
            url: url,
            parentID: parentID,
            root: root
        )
    }

    @discardableResult
    public func createBookmark(
        profileID: ProfileID,
        title: String,
        url: URL?,
        parentID: BookmarkID? = nil,
        root: BookmarkRoot = .bar
    ) async throws -> Bookmark {
        try ensureProfileIsActive(profileID)
        guard await core.profile(id: profileID) != nil else { throw BrowserCoreError.missingProfile(profileID) }
        let normalizedTitle = try normalizedBookmarkTitle(title)
        let current = try await repository.bookmarks(profileID: profileID)
        if let parentID {
            guard let parent = current.first(where: { $0.id == parentID }),
                  parent.url == nil,
                  parent.root == root else {
                throw BrowserCoreError.invalidReference(
                    description: "bookmark parent must be a folder in the same root collection"
                )
            }
        }
        let siblingOrders = current.lazy.filter {
            $0.parentID == parentID && (parentID != nil || $0.root == root)
        }.map(\.sortOrder)
        let bookmark = Bookmark(
            profileID: profileID,
            parentID: parentID,
            root: root,
            title: normalizedTitle,
            url: url,
            sortOrder: (siblingOrders.max() ?? -1) + 1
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

    public func updateBookmark(
        _ id: BookmarkID,
        title: String,
        url: URL?,
        parentID: BookmarkID?,
        root: BookmarkRoot
    ) async throws {
        guard var bookmark = try await repository.bookmark(id: id) else {
            throw BrowserCoreError.missingEntity(kind: "bookmark", id: id.description)
        }
        try ensureProfileIsActive(bookmark.profileID)
        let current = try await repository.bookmarks(profileID: bookmark.profileID)
        let currentByID = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        if let parentID {
            guard let parent = currentByID[parentID], parent.url == nil, parent.root == root else {
                throw BrowserCoreError.invalidReference(
                    description: "bookmark parent must be a folder in the same root collection"
                )
            }
        }

        let previousValues = bookmarkSubtree(rootID: id, bookmarks: currentByID)
        let changedContainer = bookmark.parentID != parentID || bookmark.root != root
        bookmark.parentID = parentID
        bookmark.root = root
        bookmark.title = try normalizedBookmarkTitle(title)
        bookmark.url = url
        bookmark.updatedAt = Date()
        if changedContainer {
            let siblingOrders = current.lazy.filter {
                $0.id != id && $0.parentID == parentID && (parentID != nil || $0.root == root)
            }.map(\.sortOrder)
            bookmark.sortOrder = (siblingOrders.max() ?? -1) + 1
        }

        var updatedValues = previousValues.map { previous -> Bookmark in
            guard previous.id != id else { return bookmark }
            var descendant = previous
            descendant.root = root
            descendant.updatedAt = bookmark.updatedAt
            return descendant
        }
        if updatedValues.isEmpty { updatedValues = [bookmark] }
        try await repository.saveBookmarks(updatedValues)
        do {
            try await core.upsertBookmarks(updatedValues)
        } catch {
            try? await repository.saveBookmarks(previousValues)
            throw error
        }
        emit(.stateChanged(await core.snapshot()))
    }

    public func moveBookmark(_ id: BookmarkID, by offset: Int) async throws {
        guard offset != 0, let bookmark = try await repository.bookmark(id: id) else { return }
        try ensureProfileIsActive(bookmark.profileID)
        let current = try await repository.bookmarks(profileID: bookmark.profileID)
        var siblings = current.filter {
            $0.parentID == bookmark.parentID && (bookmark.parentID != nil || $0.root == bookmark.root)
        }.sorted(by: bookmarkOrder)
        guard let sourceIndex = siblings.firstIndex(where: { $0.id == id }) else { return }
        let destinationIndex = sourceIndex + offset
        guard siblings.indices.contains(destinationIndex) else { return }
        let previousValues = siblings
        siblings.swapAt(sourceIndex, destinationIndex)
        let now = Date()
        for index in siblings.indices {
            siblings[index].sortOrder = index
            siblings[index].updatedAt = now
        }
        try await repository.saveBookmarks(siblings)
        do {
            try await core.upsertBookmarks(siblings)
        } catch {
            try? await repository.saveBookmarks(previousValues)
            throw error
        }
        emit(.stateChanged(await core.snapshot()))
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

    private func normalizedBookmarkTitle(_ title: String) throws -> String {
        let normalized = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            throw GargantuaRuntimeError.missingArgument("bookmark title")
        }
        return normalized
    }

    private func bookmarkSubtree(
        rootID: BookmarkID,
        bookmarks: [BookmarkID: Bookmark]
    ) -> [Bookmark] {
        var subtreeIDs: Set<BookmarkID> = [rootID]
        var addedDescendant = true
        while addedDescendant {
            addedDescendant = false
            for bookmark in bookmarks.values
                where bookmark.parentID.map(subtreeIDs.contains) == true && !subtreeIDs.contains(bookmark.id) {
                subtreeIDs.insert(bookmark.id)
                addedDescendant = true
            }
        }
        return bookmarks.values.filter { subtreeIDs.contains($0.id) }.sorted(by: bookmarkOrder)
    }

    private func bookmarkOrder(_ lhs: Bookmark, _ rhs: Bookmark) -> Bool {
        if lhs.sortOrder == rhs.sortOrder { return lhs.createdAt < rhs.createdAt }
        return lhs.sortOrder < rhs.sortOrder
    }

    public func saveDownload(_ download: BrowserDownload) async throws {
        try ensureProfileIsActive(download.profileID)
        try await repository.saveDownload(download)
        try await core.upsertDownload(download)
        emit(.stateChanged(await core.snapshot()))
    }
}

import Foundation
import GargantuaCore
@testable import GargantuaRuntime
import Testing

@Suite("Site permission and browser library runtime")
struct SitePermissionRuntimeTests {
    @Test("media grants are profile and origin scoped and explicit deny wins")
    func mediaPermissionLifecycle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try await GargantuaRuntime.open(at: root)
        let first = try await runtime.createProfile(name: "First")
        let second = try await runtime.createProfile(name: "Second")
        let origin = "https://example.com"

        #expect(try await runtime.sitePermissionDecision(
            profileID: first.id,
            origin: origin,
            scope: .cameraCapture
        ) == .prompt)
        try await runtime.setSitePermission(
            profileID: first.id,
            origin: origin,
            scope: .cameraCapture,
            decision: .allow
        )
        #expect(try await runtime.sitePermissionDecision(
            profileID: first.id,
            origin: "https://EXAMPLE.com:443/ignored",
            scope: .cameraCapture
        ) == .allow)
        #expect(try await runtime.sitePermissionDecision(
            profileID: second.id,
            origin: origin,
            scope: .cameraCapture
        ) == .prompt)
        #expect(try await runtime.sitePermissionDecision(
            profileID: first.id,
            origin: "https://other.example",
            scope: .cameraCapture
        ) == .prompt)

        try await runtime.setSitePermission(
            profileID: first.id,
            origin: origin,
            scope: .cameraCapture,
            decision: .deny
        )
        #expect(try await runtime.sitePermissionDecision(
            profileID: first.id,
            origin: origin,
            scope: .cameraCapture
        ) == .deny)
    }

    @Test("combined camera and microphone choices are applied as one validated operation")
    func combinedMediaPermissionLifecycle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let origin = "https://media.example:8443"
        let mediaScopes: Set<PermissionScope> = [.cameraCapture, .microphoneCapture]
        let profileID: ProfileID
        do {
            let runtime = try await GargantuaRuntime.open(at: root)
            let profile = try await runtime.createProfile(name: "Combined media")
            profileID = profile.id
            try await runtime.setSitePermissions(
                profileID: profile.id,
                origin: origin,
                scopes: mediaScopes,
                decision: .allow
            )
            var decisions = try await runtime.sitePermissionDecisions(
                profileID: profile.id,
                origin: "https://MEDIA.example:8443/path",
                scopes: mediaScopes
            )
            #expect(decisions[.cameraCapture] == .allow)
            #expect(decisions[.microphoneCapture] == .allow)

            do {
                try await runtime.setSitePermissions(
                    profileID: profile.id,
                    origin: origin,
                    scopes: [.cameraCapture, .pageRead],
                    decision: .deny
                )
                Issue.record("A mixed supported/unsupported batch must be rejected before persistence")
            } catch {
                // Expected.
            }
            decisions = try await runtime.sitePermissionDecisions(
                profileID: profile.id,
                origin: origin,
                scopes: mediaScopes
            )
            #expect(decisions[.cameraCapture] == .allow)
            #expect(decisions[.microphoneCapture] == .allow)

            try await runtime.setSitePermissions(
                profileID: profile.id,
                origin: origin,
                scopes: mediaScopes,
                decision: .deny
            )
        }
        let reopened = try await GargantuaRuntime.open(at: root)
        let decisions = try await reopened.sitePermissionDecisions(
            profileID: profileID,
            origin: origin,
            scopes: mediaScopes
        )
        #expect(decisions[.cameraCapture] == .deny)
        #expect(decisions[.microphoneCapture] == .deny)
    }

    @Test("bookmark and download metadata survive restart")
    func libraryPersistence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try #require(URL(string: "https://example.com/file.zip"))
        let bookmarkID: BookmarkID
        let downloadID: DownloadID
        do {
            let runtime = try await GargantuaRuntime.open(at: root)
            let profile = try await runtime.createProfile(name: "Library")
            let bookmark = try await runtime.addBookmark(profileID: profile.id, url: url, title: "File")
            let download = BrowserDownload(
                profileID: profile.id,
                sourceURL: url,
                destinationToken: "user-selected:opaque",
                suggestedFilename: "file.zip",
                state: .completed,
                receivedBytes: 42,
                totalBytes: 42
            )
            try await runtime.saveDownload(download)
            bookmarkID = bookmark.id
            downloadID = download.id
        }

        let reopened = try await GargantuaRuntime.open(at: root)
        let snapshot = await reopened.snapshot()
        #expect(snapshot.bookmarks.contains(where: { $0.id == bookmarkID }))
        #expect(snapshot.downloads.contains(where: { $0.id == downloadID && $0.receivedBytes == 42 }))
    }

    @Test("bookmark manager edits roots, folders, and sibling order")
    func bookmarkManagerLifecycle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let firstURL = try #require(URL(string: "https://first.example"))
        let secondURL = try #require(URL(string: "https://second.example"))
        let firstID: BookmarkID
        let secondID: BookmarkID
        let folderID: BookmarkID
        let nestedFolderID: BookmarkID

        do {
            let runtime = try await GargantuaRuntime.open(at: root)
            let profile = try await runtime.createProfile(name: "Bookmark manager")
            let first = try await runtime.createBookmark(
                profileID: profile.id,
                title: "First",
                url: firstURL
            )
            let second = try await runtime.createBookmark(
                profileID: profile.id,
                title: "Second",
                url: secondURL
            )
            let folder = try await runtime.createBookmark(
                profileID: profile.id,
                title: "Other folder",
                url: nil,
                root: .other
            )
            let nestedFolder = try await runtime.createBookmark(
                profileID: profile.id,
                title: "Nested",
                url: nil,
                parentID: folder.id,
                root: .other
            )
            _ = try await runtime.createBookmark(
                profileID: profile.id,
                title: "Nested page",
                url: firstURL,
                parentID: nestedFolder.id,
                root: .other
            )

            try await runtime.moveBookmark(second.id, by: -1)
            try await runtime.updateBookmark(
                folder.id,
                title: "Moved folder",
                url: nil,
                parentID: nil,
                root: .bar
            )
            await #expect(throws: BrowserCoreError.self) {
                try await runtime.updateBookmark(
                    folder.id,
                    title: "Cycle",
                    url: nil,
                    parentID: nestedFolder.id,
                    root: .bar
                )
            }

            let snapshot = await runtime.snapshot()
            let topLevel = snapshot.bookmarks.filter { $0.parentID == nil && $0.root == .bar }
                .sorted { $0.sortOrder < $1.sortOrder }
            #expect(topLevel.prefix(2).map(\.id) == [second.id, first.id])
            #expect(snapshot.bookmarks.first(where: { $0.id == folder.id })?.title == "Moved folder")
            #expect(snapshot.bookmarks.filter { $0.id == nestedFolder.id || $0.parentID == nestedFolder.id }
                .allSatisfy { $0.root == .bar })

            firstID = first.id
            secondID = second.id
            folderID = folder.id
            nestedFolderID = nestedFolder.id
        }

        let reopened = try await GargantuaRuntime.open(at: root)
        let bookmarks = (await reopened.snapshot()).bookmarks
        #expect(bookmarks.first(where: { $0.id == firstID })?.root == .bar)
        #expect(bookmarks.first(where: { $0.id == secondID })?.sortOrder == 0)
        #expect(bookmarks.first(where: { $0.id == folderID })?.title == "Moved folder")
        #expect(bookmarks.first(where: { $0.id == nestedFolderID })?.root == .bar)
    }
}

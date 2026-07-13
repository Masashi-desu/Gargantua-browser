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
}

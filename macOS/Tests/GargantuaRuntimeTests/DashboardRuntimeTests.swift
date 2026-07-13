import Foundation
import GargantuaCore
@testable import GargantuaRuntime
import Testing

@Suite("Profile dashboard assets")
struct DashboardRuntimeTests {
    @Test("custom assets are copied into an isolated immutable revision and survive restart")
    func importAndPersist() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profileID: ProfileID
        let assetRevision: String
        do {
            let runtime = try await GargantuaRuntime.open(at: root)
            let profile = try await runtime.createProfile(name: "Dashboard")
            profileID = profile.id
            let source = root.appendingPathComponent("UserDashboard", isDirectory: true)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try Data("<html><body>custom</body></html>".utf8).write(
                to: source.appendingPathComponent("index.html")
            )
            try Data("body { color: rebeccapurple; }".utf8).write(
                to: source.appendingPathComponent("theme.css")
            )

            let dashboard = try await runtime.importDashboardAssets(profileID: profile.id, from: source)
            assetRevision = dashboard.assetRevision
            #expect(UUID(uuidString: dashboard.assetRevision) != nil)
            let importedRoot = root
                .appendingPathComponent("Profiles/\(profile.id.description)/Dashboards/Revisions", isDirectory: true)
                .appendingPathComponent(dashboard.assetRevision, isDirectory: true)
            #expect(FileManager.default.fileExists(atPath: importedRoot.appendingPathComponent("index.html").path))
            try FileManager.default.removeItem(at: source)
        }

        let reopened = try await GargantuaRuntime.open(at: root)
        let restored = try #require((await reopened.snapshot()).dashboards.first)
        #expect(restored.profileID == profileID)
        #expect(restored.assetRevision == assetRevision)
    }

    @Test("symbolic links are rejected before a dashboard package is imported")
    func rejectsSymbolicLinks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try await GargantuaRuntime.open(at: root)
        let profile = try await runtime.createProfile(name: "Dashboard")
        let source = root.appendingPathComponent("UnsafeDashboard", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("<html></html>".utf8).write(to: source.appendingPathComponent("index.html"))
        try FileManager.default.createSymbolicLink(
            at: source.appendingPathComponent("escape.txt"),
            withDestinationURL: URL(fileURLWithPath: "/etc/hosts")
        )

        await #expect(throws: GargantuaRuntimeError.self) {
            _ = try await runtime.importDashboardAssets(profileID: profile.id, from: source)
        }
        let revisions = root.appendingPathComponent(
            "Profiles/\(profile.id.description)/Dashboards/Revisions",
            isDirectory: true
        )
        let children = (try? FileManager.default.contentsOfDirectory(atPath: revisions.path)) ?? []
        #expect(children.isEmpty)
    }

    @Test("a new dashboard asset revision never inherits the previous revision's grants")
    func newRevisionRequiresPermissionReview() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try await GargantuaRuntime.open(at: root)
        let profile = try await runtime.createProfile(name: "Dashboard")

        _ = try await runtime.configureDashboard(
            profileID: profile.id,
            assetRevision: "revision-one",
            requestedPermissions: [.tabsRead, .historyRead]
        )
        try await runtime.setDashboardPermission(profileID: profile.id, permission: .tabsRead, granted: true)
        let sameRevision = try await runtime.configureDashboard(
            profileID: profile.id,
            assetRevision: "revision-one",
            requestedPermissions: [.tabsRead, .historyRead]
        )
        #expect(sameRevision.grantedPermissions == [.tabsRead])

        let replacement = try await runtime.configureDashboard(
            profileID: profile.id,
            assetRevision: "revision-two",
            requestedPermissions: [.tabsRead, .historyRead]
        )
        #expect(replacement.grantedPermissions.isEmpty)
    }
}

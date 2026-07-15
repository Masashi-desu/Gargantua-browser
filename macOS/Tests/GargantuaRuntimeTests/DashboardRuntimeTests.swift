import Foundation
import GargantuaCore
@testable import GargantuaRuntime
import Testing

@Suite("Profile dashboard assets")
struct DashboardRuntimeTests {
    @Test("custom assets become an editable profile-owned source and survive restart")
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
            try Data("<html><body>edited canonical source</body></html>".utf8).write(
                to: importedRoot.appendingPathComponent("index.html"),
                options: .atomic
            )
        }

        let reopened = try await GargantuaRuntime.open(at: root)
        let restored = try #require((await reopened.snapshot()).dashboards.first)
        #expect(restored.profileID == profileID)
        #expect(restored.assetRevision == assetRevision)
        let restoredEntryPoint = root
            .appendingPathComponent("Profiles/\(profileID.description)/Dashboards/Revisions", isDirectory: true)
            .appendingPathComponent(assetRevision, isDirectory: true)
            .appendingPathComponent("index.html")
        #expect(try String(contentsOf: restoredEntryPoint, encoding: .utf8).contains("edited canonical source"))
    }

    @Test("Default seeds named dashboard sources that can be selected and restored")
    func createListSelectAndRestoreDashboardSources() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profileID: ProfileID
        let createdRevision: String

        do {
            let runtime = try await GargantuaRuntime.open(at: root)
            let profile = try await runtime.createProfile(name: "Sources")
            profileID = profile.id
            let dashboardsRoot = root.appendingPathComponent(
                "Profiles/\(profile.id.description)/Dashboards",
                isDirectory: true
            )
            let defaultRoot = dashboardsRoot.appendingPathComponent("Default", isDirectory: true)
            try FileManager.default.createDirectory(at: defaultRoot, withIntermediateDirectories: true)
            try Data("<html><body>seed</body></html>".utf8).write(
                to: defaultRoot.appendingPathComponent("index.html")
            )
            _ = try await runtime.configureDashboard(
                profileID: profile.id,
                assetRevision: "starter-test",
                requestedPermissions: [.launcherRead, .launcherWrite],
                grantedPermissions: [.launcherRead, .launcherWrite]
            )

            let initial = try await runtime.dashboardSources(profileID: profile.id)
            #expect(initial.first?.displayName == "Default")
            #expect(initial.first?.isDefault == true)
            #expect(initial.first?.isSelected == true)

            let created = try await runtime.createDashboardSource(profileID: profile.id, name: "仕事用")
            createdRevision = created.assetRevision
            #expect(created.relativePath == "仕事用")
            #expect(FileManager.default.fileExists(
                atPath: dashboardsRoot.appendingPathComponent("仕事用/index.html").path
            ))
            let listed = try await runtime.dashboardSources(profileID: profile.id)
            #expect(listed.contains { $0.displayName == "仕事用" && !$0.isSelected && $0.isValid })

            let selected = try await runtime.selectDashboardSource(
                profileID: profile.id,
                assetRevision: created.assetRevision
            )
            #expect(selected.assetRevision == created.assetRevision)
            let afterSelection = try await runtime.dashboardSources(profileID: profile.id)
            #expect(afterSelection.first { $0.displayName == "仕事用" }?.isSelected == true)

            await #expect(throws: GargantuaRuntimeError.self) {
                _ = try await runtime.createDashboardSource(profileID: profile.id, name: "仕事用")
            }
        }

        let reopened = try await GargantuaRuntime.open(at: root)
        let restored = try await reopened.dashboardSources(profileID: profileID)
        #expect(restored.first { $0.assetRevision == createdRevision }?.isSelected == true)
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

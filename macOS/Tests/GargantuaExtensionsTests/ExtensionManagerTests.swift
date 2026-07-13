import Foundation
import Testing
import GargantuaCore
import GargantuaData
@testable import GargantuaExtensions

@Suite("Extension management and permissions")
struct ExtensionManagerTests {
    @Test("native Chromium, WebKit, and Gargantua manifests import into common metadata")
    func nativeManifestImport() throws {
        let webPackage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let gargantuaPackage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: webPackage)
            try? FileManager.default.removeItem(at: gargantuaPackage)
        }
        try FileManager.default.createDirectory(at: webPackage, withIntermediateDirectories: true)
        let webManifest: [String: Any] = [
            "manifest_version": 3,
            "name": "Native WebExtension",
            "version": "1.2.3",
            "permissions": ["storage", "tabs", "scripting", "debugger", "nativeMessaging"],
            "host_permissions": ["https://example.com/*", "file:///*"],
        ]
        try JSONSerialization.data(withJSONObject: webManifest).write(
            to: webPackage.appendingPathComponent("manifest.json")
        )
        let chromium = try ExtensionPackageManifestLoader.load(
            format: .chromium,
            id: ExtensionID(rawValue: String(repeating: "c", count: 32)),
            packageRoot: webPackage
        )
        #expect(chromium.format == .chromium)
        #expect(chromium.supportedEngines == [.chromium])
        #expect(chromium.requestedPermissions == [
            .dataRead, .dataWrite, .pageRead, .pageModify, .devTools,
            .agentOperate, .externalNetwork, .localFilesRead,
        ])
        let webKit = try ExtensionPackageManifestLoader.load(
            format: .webKit,
            id: ExtensionID(rawValue: "org.example.native-webkit"),
            packageRoot: webPackage
        )
        #expect(webKit.format == .webKit)
        #expect(webKit.supportedEngines == [.webkit])

        try FileManager.default.createDirectory(at: gargantuaPackage, withIntermediateDirectories: true)
        let gargantuaManifest: [String: Any] = [
            "id": "org.example.native-gargantua",
            "name": "Native Gargantua",
            "version": "4.0.0",
            "entryPoint": "main.js",
            "supportedEngines": [RenderingEngineID.webkit.rawValue, RenderingEngineID.chromium.rawValue],
            "requestedPermissions": ["dataRead", "agentOperate"],
            "minimumAPIVersion": 1,
        ]
        try JSONSerialization.data(withJSONObject: gargantuaManifest).write(
            to: gargantuaPackage.appendingPathComponent("gargantua-extension.json")
        )
        try Data().write(to: gargantuaPackage.appendingPathComponent("main.js"))
        let gargantua = try ExtensionPackageManifestLoader.load(
            format: .gargantua,
            id: ExtensionID(rawValue: "org.example.native-gargantua"),
            packageRoot: gargantuaPackage
        )
        #expect(gargantua.format == .gargantua)
        #expect(gargantua.entryPoint == "main.js")
        #expect(gargantua.requestedPermissions == [.dataRead, .agentOperate])
    }

    @Test("all Gargantua authority categories are requested, granted, and isolated per profile")
    func profilePermissionIsolation() async throws {
        let package = try makePackage(entryPoint: "main.js")
        defer { try? FileManager.default.removeItem(at: package) }
        let manager = ExtensionManager()
        await manager.registerEngines([
            engine(.webkit, capabilities: [.pageAutomation, .developerTools, .extensions]),
        ])
        let id = ExtensionID(rawValue: "org.example.extension")
        let first = ProfileID()
        let second = ProfileID()
        try await manager.install(
            manifest: manifest(id: id, requestedPermissions: Set(ExtensionPermission.allCases)),
            root: package,
            profileID: first
        )
        try await manager.install(id, for: second)
        try await manager.enable(id, profileID: first, engineID: .webkit)
        try await manager.enable(id, profileID: second, engineID: .webkit)
        try await manager.setGrantedPermissions(Set(ExtensionPermission.allCases), for: id, profileID: first)

        for permission in ExtensionPermission.allCases {
            try await manager.authorize(id, profileID: first, permission: permission, engineID: .webkit)
            await #expect(throws: ExtensionError.permissionDenied) {
                try await manager.authorize(id, profileID: second, permission: permission, engineID: .webkit)
            }
        }
        let installation = try #require(await manager.installation(id))
        #expect(installation.grantsByProfile[first] == Set(ExtensionPermission.allCases))
        #expect(installation.grantsByProfile[second]?.isEmpty == true)
    }

    @Test("Chromium and WebKit formats expose explicit capability failures and never cross-convert")
    func nativeFormatCapabilityReports() async throws {
        let package = try makePackage(entryPoint: "manifest.json")
        defer { try? FileManager.default.removeItem(at: package) }
        let manager = ExtensionManager()
        await manager.registerEngines([
            engine(.chromium, capabilities: [.pageAutomation, .extensions]),
            engine(.webkit, capabilities: [.extensions, .webKitExtensionLoading]),
        ])
        let chromiumID = ExtensionID(rawValue: String(repeating: "a", count: 32))
        let profileID = ProfileID()
        try await manager.install(
            manifest: manifest(
                id: chromiumID,
                format: .chromium,
                entryPoint: "manifest.json",
                supportedEngines: [.chromium]
            ),
            root: package,
            profileID: profileID
        )
        let missingCapability = try await manager.compatibility(for: chromiumID, engineID: .chromium)
        #expect(missingCapability.status == .missingEngineCapabilities)
        #expect(missingCapability.missingCapabilities == [.chromiumExtensionLoading])
        await #expect(throws: ExtensionError.missingEngineCapabilities(["extensions.chromium.load"])) {
            try await manager.enable(chromiumID, profileID: profileID, engineID: .chromium)
        }
        let wrongEngine = try await manager.compatibility(for: chromiumID, engineID: .webkit)
        #expect(wrongEngine.status == .manifestExcludesEngine || wrongEngine.status == .formatNotSupportedByEngine)

        await manager.registerEngines([
            engine(.chromium, capabilities: [.extensions, .chromiumExtensionLoading]),
            engine(.webkit, capabilities: [.extensions, .webKitExtensionLoading]),
        ])
        try await manager.enable(chromiumID, profileID: profileID, engineID: .chromium)
        let installation = try #require(await manager.installation(chromiumID))
        #expect(installation.binding(profileID: profileID)?.engineID == .chromium)
    }

    @Test("WebKit WebExtensions are reported unavailable before macOS 15.4")
    func webKitOperatingSystemGate() async throws {
        let package = try makePackage(entryPoint: "manifest.json")
        defer { try? FileManager.default.removeItem(at: package) }
        let manager = ExtensionManager(
            operatingSystemVersion: .init(majorVersion: 14, minorVersion: 6, patchVersion: 0)
        )
        await manager.registerEngines([
            engine(.webkit, capabilities: [.extensions, .webKitExtensionLoading]),
        ])
        let id = ExtensionID(rawValue: "org.example.webkit")
        let profileID = ProfileID()
        try await manager.install(
            manifest: manifest(
                id: id,
                format: .webKit,
                entryPoint: "manifest.json",
                supportedEngines: [.webkit]
            ),
            root: package,
            profileID: profileID
        )
        let report = try await manager.compatibility(for: id, engineID: .webkit)
        #expect(report.status == .operatingSystemUnavailable)
        await #expect(throws: ExtensionError.self) {
            try await manager.enable(id, profileID: profileID, engineID: .webkit)
        }
    }

    @Test("profile bindings and grants survive a SQLite-backed manager restart")
    func persistence() async throws {
        let package = try makePackage(entryPoint: "main.js")
        defer { try? FileManager.default.removeItem(at: package) }
        let repository = try SQLiteBrowserRepository(inMemory: ())
        let profile = BrowserProfile(name: "Extensions")
        try await repository.saveProfile(profile)
        let id = ExtensionID(rawValue: "org.example.persisted")
        let first = try ExtensionManager(repository: repository, restoring: [])
        await first.registerEngines([engine(.webkit, capabilities: [])])
        try await first.install(
            manifest: manifest(id: id, requestedPermissions: [.dataRead]),
            root: package,
            profileID: profile.id
        )
        try await first.enable(id, profileID: profile.id, engineID: .webkit)
        try await first.grant(.dataRead, to: id, profileID: profile.id)

        let rows = try await repository.extensions(profileID: nil)
        let reopened = try ExtensionManager(repository: repository, restoring: rows)
        await reopened.registerEngines([engine(.webkit, capabilities: [])])
        try await reopened.authorize(id, profileID: profile.id, permission: .dataRead, engineID: .webkit)
        let restored = try #require(await reopened.installation(id))
        #expect(restored.manifest == manifest(id: id, requestedPermissions: [.dataRead]))
        #expect(restored.binding(profileID: profile.id)?.isEnabled == true)
    }

    @Test("permission increases pause enabled bindings until explicit re-consent")
    func updatePausesForPermissionIncrease() async throws {
        let package = try makePackage(entryPoint: "main.js")
        defer { try? FileManager.default.removeItem(at: package) }
        let manager = ExtensionManager()
        await manager.registerEngines([engine(.webkit, capabilities: [])])
        let id = ExtensionID(rawValue: "org.example.updated")
        let profileID = ProfileID()
        try await manager.install(
            manifest: manifest(id: id, requestedPermissions: [.dataRead]),
            root: package,
            profileID: profileID
        )
        try await manager.enable(id, profileID: profileID, engineID: .webkit)
        try await manager.grant(.dataRead, to: id, profileID: profileID)

        let updated = try await manager.update(
            manifest: manifest(
                id: id,
                version: "2.0.0",
                requestedPermissions: [.dataRead, .externalNetwork]
            ),
            root: package
        )
        let binding = try #require(updated.binding(profileID: profileID))
        #expect(binding.isEnabled == false)
        #expect(binding.disabledReason == "requested-permissions-changed")
        #expect(binding.grantedPermissions == [.structuredDataRead])
        await #expect(throws: ExtensionError.permissionDenied) {
            try await manager.authorize(id, profileID: profileID, permission: .dataRead, engineID: .webkit)
        }
        await #expect(throws: ExtensionError.permissionDenied) {
            try await manager.authorize(id, profileID: profileID, permission: .externalNetwork, engineID: .webkit)
        }
    }

    @Test("profile uninstall removes only its binding; global uninstall removes metadata")
    func profileAndGlobalUninstall() async throws {
        let package = try makePackage(entryPoint: "main.js")
        defer { try? FileManager.default.removeItem(at: package) }
        let manager = ExtensionManager()
        let id = ExtensionID(rawValue: "org.example.lifecycle")
        let first = ProfileID()
        let second = ProfileID()
        try await manager.install(manifest: manifest(id: id), root: package, profileID: first)
        try await manager.install(id, for: second)
        #expect(await manager.allInstallations(profileID: first).count == 1)
        #expect(await manager.allInstallations(profileID: second).count == 1)

        try await manager.uninstall(id, from: first)
        #expect(await manager.allInstallations(profileID: first).isEmpty)
        #expect(await manager.allInstallations(profileID: second).count == 1)
        try await manager.uninstall(id)
        #expect(await manager.allInstallations().isEmpty)
    }

    private func makePackage(entryPoint: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: root.appendingPathComponent(entryPoint))
        return root
    }

    private func manifest(
        id: ExtensionID,
        version: String = "1.0.0",
        format: GargantuaCore.ExtensionFormat = .gargantua,
        entryPoint: String = "main.js",
        supportedEngines: Set<RenderingEngineID> = [.webkit, .chromium],
        requestedPermissions: Set<ExtensionPermission> = []
    ) -> GargantuaExtensionManifest {
        .init(
            id: id,
            name: "Example",
            version: version,
            format: format,
            entryPoint: entryPoint,
            supportedEngines: supportedEngines,
            requestedPermissions: requestedPermissions
        )
    }

    private func engine(
        _ id: RenderingEngineID,
        capabilities: Set<EngineCapability>
    ) -> EngineDescriptor {
        .init(id: id, displayName: id.rawValue, version: "test", capabilities: capabilities)
    }
}

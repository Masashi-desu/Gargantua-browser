import Foundation
import Testing
import GargantuaCore
import GargantuaExtensions
@testable import GargantuaRuntime

@Suite("Runtime extension integration")
struct RuntimeExtensionTests {
    @Test("lifecycle, grants, and extension-owned data persist and remain profile-isolated")
    func lifecycleDataAndRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = ExtensionID(rawValue: "org.example.runtime-extension")
        let manifest = GargantuaExtensionManifest(
            id: id,
            name: "Runtime Extension",
            version: "1.0.0",
            format: .gargantua,
            entryPoint: "main.js",
            supportedEngines: [.webkit, .chromium],
            requestedPermissions: [.dataRead, .dataWrite, .externalNetwork, .agentOperate]
        )
        let namespace = try DataNamespace(rawValue: "org.example.runtime-extension.preferences")
        let firstProfileID: ProfileID
        do {
            let runtime = try await GargantuaRuntime.open(at: root)
            let first = try await runtime.createProfile(name: "First")
            let second = try await runtime.createProfile(name: "Second")
            firstProfileID = first.id
            try await runtime.registerEngines([
                .init(
                    id: .webkit,
                    displayName: "WebKit",
                    version: "test",
                    capabilities: [.pageAutomation, .developerTools, .extensions]
                ),
            ])
            let package = root.appendingPathComponent("TestExtension", isDirectory: true)
            try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
            try Data("export {};".utf8).write(to: package.appendingPathComponent("main.js"))
            let installed = try await runtime.installExtension(manifest: manifest, from: package)
            #expect(installed.profileBindings.isEmpty)
            #expect(try await runtime.extensionInventory().count == 1)
            #expect(try await runtime.extensionInventory(profileID: first.id).isEmpty)
            let attached = try await runtime.installExtension(id, for: first.id)
            let binding = try #require(attached.binding(profileID: first.id))
            #expect(!binding.isEnabled && binding.grantedPermissions.isEmpty)
            #expect(try await runtime.extensionInventory(profileID: second.id).isEmpty)
            #expect(installed.root != package)
            #expect(installed.root.path.hasPrefix(root.appendingPathComponent("ExtensionPackages").path + "/"))
            let packageAttributes = try FileManager.default.attributesOfItem(atPath: installed.root.path)
            #expect((packageAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
            try FileManager.default.removeItem(at: package)
            try await runtime.installExtension(id, for: second.id)
            try await runtime.enableExtension(id, profileID: first.id, engineID: .webkit)
            try await runtime.enableExtension(id, profileID: second.id, engineID: .webkit)
            try await runtime.setExtensionPermissions(
                [.dataRead, .dataWrite, .externalNetwork, .agentOperate],
                for: id,
                profileID: first.id
            )
            let stored = try await runtime.putExtensionData(
                extensionID: id,
                profileID: first.id,
                engineID: .webkit,
                namespace: namespace,
                key: "theme",
                schemaVersion: 1,
                value: .string("dark")
            )
            #expect(stored.owner == .extension(id))
            #expect(stored.profileID == first.id)
            #expect(try await runtime.extensionData(
                extensionID: id,
                profileID: first.id,
                engineID: .webkit,
                namespace: namespace,
                key: "theme"
            )?.value == .string("dark"))
            try await runtime.authorizeExternalNetworkForExtension(
                extensionID: id,
                profileID: first.id,
                engineID: .webkit
            )
            try await runtime.authorizeAgentOperationForExtension(
                extensionID: id,
                profileID: first.id,
                engineID: .webkit
            )
            await #expect(throws: ExtensionError.permissionDenied) {
                try await runtime.extensionData(
                    extensionID: id,
                    profileID: second.id,
                    engineID: .webkit,
                    namespace: namespace,
                    key: "theme"
                )
            }
        }

        let reopened = try await GargantuaRuntime.open(at: root)
        try await reopened.registerEngines([
            .init(id: .webkit, displayName: "WebKit", version: "test", capabilities: [.extensions]),
        ])
        let inventory = try await reopened.extensionInventory(profileID: firstProfileID)
        #expect(inventory.count == 1)
        #expect(inventory.first?.profileBinding?.isEnabled == true)
        #expect(inventory.first?.installation.manifest == manifest)
        #expect(try await reopened.extensionData(
            extensionID: id,
            profileID: firstProfileID,
            engineID: .webkit,
            namespace: namespace,
            key: "theme"
        )?.value == .string("dark"))
        let snapshot = await reopened.snapshot()
        #expect(snapshot.extensions.first?.id == id)
        #expect(snapshot.extensions.first?.profileBindings.count == 2)
    }

    @Test("profile deletion removes only that profile's extension binding")
    func profileDeletionRemovesBinding() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try await GargantuaRuntime.open(at: root)
        let first = try await runtime.createProfile(name: "Delete")
        let second = try await runtime.createProfile(name: "Keep")
        let package = root.appendingPathComponent("DeleteExtension", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data().write(to: package.appendingPathComponent("main.js"))
        let id = ExtensionID(rawValue: "org.example.profile-delete")
        try await runtime.installExtension(
            manifest: .init(
                id: id,
                name: "Delete",
                version: "1",
                format: .gargantua,
                entryPoint: "main.js",
                supportedEngines: [],
                requestedPermissions: []
            ),
            from: package,
            for: first.id
        )
        try await runtime.installExtension(id, for: second.id)
        try await runtime.deleteProfile(first.id)

        let installation = try #require(await runtime.extensions.installation(id))
        #expect(installation.binding(profileID: first.id) == nil)
        #expect(installation.binding(profileID: second.id) != nil)
        let persisted = try #require(try await runtime.repository.extensions(profileID: nil).first)
        #expect(persisted.profileBindings.map(\.profileID) == [second.id])
    }

    @Test("runtime surfaces native-format engine capability denial")
    func runtimeCapabilityDenial() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try await GargantuaRuntime.open(at: root)
        let profile = try await runtime.createProfile(name: "Chromium")
        try await runtime.registerEngines([
            .init(id: .chromium, displayName: "Chromium test adapter", version: "test", capabilities: [.pageAutomation]),
        ])
        let package = root.appendingPathComponent("ChromiumExtension", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: package.appendingPathComponent("manifest.json"))
        let id = ExtensionID(rawValue: String(repeating: "b", count: 32))
        try await runtime.installExtension(
            manifest: .init(
                id: id,
                name: "Chromium",
                version: "1",
                format: .chromium,
                entryPoint: "manifest.json",
                supportedEngines: [.chromium],
                requestedPermissions: []
            ),
            from: package,
            for: profile.id
        )
        let report = try await runtime.extensionCompatibility(id, engineID: .chromium)
        #expect(report.status == .missingEngineCapabilities)
        await #expect(throws: ExtensionError.self) {
            try await runtime.enableExtension(id, profileID: profile.id, engineID: .chromium)
        }
    }

    @Test("profile browser settings gate extension execution per browser")
    func profileBrowserSettingsGateExtensions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try await GargantuaRuntime.open(at: root)
        var profile = try await runtime.createProfile(name: "Extension gate", preferredEngine: .chromium)
        profile.browserSettings.chrome.extensionsEnabled = false
        try await runtime.updateProfile(profile)
        try await runtime.registerEngines([
            .init(
                id: .chromium,
                displayName: "Chrome",
                version: "test",
                capabilities: [.pageAutomation]
            ),
        ])
        let package = root.appendingPathComponent("GatedExtension", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data("export {};".utf8).write(to: package.appendingPathComponent("main.js"))
        let id = ExtensionID(rawValue: "org.example.gated")
        try await runtime.installExtension(
            manifest: .init(
                id: id,
                name: "Gated",
                version: "1",
                format: .gargantua,
                entryPoint: "main.js",
                supportedEngines: [.chromium],
                requestedPermissions: []
            ),
            from: package,
            for: profile.id
        )

        await #expect(throws: ExtensionError.extensionsDisabled(.chromium)) {
            try await runtime.enableExtension(id, profileID: profile.id, engineID: .chromium)
        }
        profile.browserSettings.chrome.extensionsEnabled = true
        try await runtime.updateProfile(profile)
        let enabled = try await runtime.enableExtension(
            id,
            profileID: profile.id,
            engineID: .chromium
        )
        #expect(enabled.binding(profileID: profile.id)?.isEnabled == true)
    }
}

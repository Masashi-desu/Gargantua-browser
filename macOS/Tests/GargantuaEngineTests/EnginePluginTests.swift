import Foundation
import Testing
import GargantuaCore
@testable import GargantuaEngine

@Suite("Engine plugin ABI")
struct EnginePluginTests {
    @MainActor
    private final class LifecycleAdapter: RenderingEngineAdapter, RenderingEngineAdapterLifecycle {
        let descriptor = EngineDescriptor(
            id: .init(rawValue: "org.example.lifecycle"),
            displayName: "Lifecycle",
            version: "1"
        )
        let isAvailable = false
        let unavailabilityReason: String? = "test"
        var didShutdown = false

        func makeSession(configuration: EngineSessionConfiguration) async throws -> any RenderingEngineSession {
            throw RenderingEngineError.unavailable("test")
        }

        func shutdownAll() async { didShutdown = true }
    }

    @Test("length-prefixed messages survive partial input")
    func partialFrames() throws {
        let message = EngineHostMessage(id: UUID(), method: "engine.describe", payload: Data([0, 10, 255]))
        let encoded = try EngineMessageCodec.encode(message)
        var partial = Data(encoded.prefix(3))
        #expect(try EngineMessageCodec.decode(from: &partial) == nil)
        partial.append(encoded.dropFirst(3))
        let decodedValue = try EngineMessageCodec.decode(from: &partial)
        let decoded = try #require(decodedValue)
        #expect(decoded.id == message.id)
        #expect(decoded.method == message.method)
        #expect(decoded.payload == message.payload)
        #expect(partial.isEmpty)
    }

    @Test("plugin discovery rejects paths escaping the bundle")
    func traversalRejected() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appendingPathComponent("Bad.gargantuaengine")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let manifest = EnginePluginManifest(
            identifier: "org.example.bad",
            executable: "../outside",
            descriptor: EngineDescriptor(id: .init(rawValue: "org.example.bad"), displayName: "Bad", version: "1")
        )
        try JSONEncoder().encode(manifest).write(to: bundle.appendingPathComponent("manifest.json"))
        try Data().write(to: root.appendingPathComponent("outside"))
        #expect(EnginePluginDiscovery().discover(in: root).isEmpty)
    }

    @Test("registry invokes adapter lifecycle cleanup")
    @MainActor
    func registryShutdown() async {
        let registry = EngineRegistry()
        let adapter = LifecycleAdapter()
        registry.register(adapter)
        await registry.shutdownAll()
        #expect(adapter.didShutdown)
    }

    @Test("profile browser settings map to only the selected engine")
    func profileBrowserSettingsMapping() {
        let profile = BrowserProfile(
            name: "Settings",
            browserSettings: .init(
                webKit: .init(
                    javaScriptEnabled: false,
                    linkPreviewsEnabled: false,
                    mediaAutoplayEnabled: true,
                    extensionsEnabled: false
                ),
                chrome: .init(
                    javaScriptEnabled: true,
                    imagesEnabled: false,
                    localStorageEnabled: false,
                    extensionsEnabled: true
                )
            )
        )
        let webKit = EngineContentPreferences(profile: profile, engineID: .webkit)
        #expect(!webKit.javaScriptEnabled)
        #expect(!webKit.linkPreviewsEnabled)
        #expect(webKit.mediaAutoplayEnabled)
        #expect(!webKit.extensionsEnabled)

        let chrome = EngineContentPreferences(profile: profile, engineID: .chromium)
        #expect(chrome.javaScriptEnabled)
        #expect(!chrome.imagesEnabled)
        #expect(!chrome.localStorageEnabled)
        #expect(chrome.extensionsEnabled)
    }

    @Test("Chrome extension capability requires runtime conformance for the active architecture")
    func chromeExtensionCapabilityManifestGate() throws {
        let architecture = CEFArtifactManifest.currentArchitecture
        let checks: [String: Bool] = [
            "apiResolved": true,
            "extensionLoaded": true,
            "contentScriptExecuted": true,
            "profileIsolation": true,
            "disable": true,
            "disableAll": true,
        ]
        var manifest: [String: Any] = [
            "distribution": "gargantua-custom",
            "privateAPIs": ["profile-unpacked-extension-v1"],
            "platforms": [
                architecture: [
                    "conformance": [
                        "schemaVersion": 1,
                        "architecture": architecture,
                        "privateAPI": [
                            "name": "profile-unpacked-extension-v1",
                            "version": 1,
                        ],
                        "checks": checks,
                    ],
                ],
            ],
        ]
        var data = try JSONSerialization.data(withJSONObject: manifest)
        #expect(CEFArtifactManifest.supportsProfileExtensionLoading(data: data))

        var platforms = try #require(manifest["platforms"] as? [String: Any])
        var platform = try #require(platforms[architecture] as? [String: Any])
        var receipt = try #require(platform["conformance"] as? [String: Any])
        var failedChecks = checks
        failedChecks["profileIsolation"] = false
        receipt["checks"] = failedChecks
        platform["conformance"] = receipt
        platforms[architecture] = platform
        manifest["platforms"] = platforms
        data = try JSONSerialization.data(withJSONObject: manifest)
        #expect(!CEFArtifactManifest.supportsProfileExtensionLoading(data: data))

        receipt.removeValue(forKey: "checks")
        platform["conformance"] = receipt
        platforms[architecture] = platform
        manifest["platforms"] = platforms
        data = try JSONSerialization.data(withJSONObject: manifest)
        #expect(!CEFArtifactManifest.supportsProfileExtensionLoading(data: data))
    }

    @Test("ephemeral WebKit tabs share one profile store and discard it after the last close")
    @MainActor
    func ephemeralWebKitProfileStoreLifetime() async throws {
        let adapter = WebKitEngineAdapter()
        let profileID = ProfileID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = try #require(try await adapter.makeSession(configuration: .init(
            tabID: TabID(),
            profileID: profileID,
            isEphemeral: true,
            storageRoot: root
        )) as? WebKitEngineSession)
        let second = try #require(try await adapter.makeSession(configuration: .init(
            tabID: TabID(),
            profileID: profileID,
            isEphemeral: true,
            storageRoot: root
        )) as? WebKitEngineSession)
        let sharedStore = first.webView.configuration.websiteDataStore
        #expect(sharedStore === second.webView.configuration.websiteDataStore)
        await first.close()
        await second.close()

        let replacement = try #require(try await adapter.makeSession(configuration: .init(
            tabID: TabID(),
            profileID: profileID,
            isEphemeral: true,
            storageRoot: root
        )) as? WebKitEngineSession)
        #expect(sharedStore !== replacement.webView.configuration.websiteDataStore)
        await replacement.close()
    }
}

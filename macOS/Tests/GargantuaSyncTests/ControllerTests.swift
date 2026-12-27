import Foundation
import GargantuaBridge
import GargantuaCore
import XCTest
@testable import GargantuaSync

// Exercise the actual bridge and file coordinator without a network provider
// or any access to the login keychain.
private final class TestSecrets: CloudSecrets, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: String] = [:]
    func value(_ id: UUID) throws -> String? { lock.withLock { values[id] } }
    func create(_ id: UUID, value: String) throws { lock.withLock { values[id] = value } }
    func remove(_ id: UUID) throws { lock.withLock { values[id] = nil } }
    func sharedKey() -> String? { XCTFail("An explicit folder must never consult iCloud Keychain"); return nil }
    func offer(_ key: String) { XCTFail("An explicit folder must never publish an iCloud key") }
}

extension CloudTests {
    func testAccessGroupUsesOnlyResolvedSigningPrefixes() {
        let group = "AAAAA00001.org.gargantua.browser.sync"
        let fallback = "BBBBB00002"
        XCTAssertEqual(SystemCloudSecrets.sharedGroup(group: group, team: fallback), group)
        XCTAssertEqual(SystemCloudSecrets.sharedGroup(group: "org.gargantua.browser.sync", team: fallback),
                       fallback + ".org.gargantua.browser.sync")
        XCTAssertNil(SystemCloudSecrets.sharedGroup(group: "$(AppIdentifierPrefix)org.gargantua.browser.sync",
                                                     team: "$(DEVELOPMENT_TEAM)"))
        XCTAssertNil(SystemCloudSecrets.sharedGroup(group: nil, team: nil))
    }

    @MainActor
    private func waitForCycle(_ controller: CloudSyncController, expecting issue: SyncError? = nil) async throws {
        for _ in 0..<600 where controller.isSyncing { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(controller.isSyncing)
        XCTAssertEqual(controller.issue, issue?.localizedDescription)
        XCTAssertTrue(controller.failures.isEmpty)
    }

    @MainActor
    func testOptInPairResumeAndRemoveLastFolder() async throws {
        let (rootA, _) = try makeFolder()
        let (rootB, _) = try makeFolder()
        let (dir, _) = try makeFolder()
        let browserA = try RustCoreConnection()
        let browserB = try RustCoreConnection()
        let a = CloudSyncController(connection: browserA, root: rootA, secrets: TestSecrets())
        let secrets = TestSecrets()
        let b = CloudSyncController(connection: browserB, root: rootB, secrets: secrets)
        defer { a.suspend(); b.suspend() }
        XCTAssertFalse(a.enabled)
        XCTAssertTrue(a.configuration.usesICloud)
        XCTAssertFalse(a.configuration.sections.contains(.home))
        XCTAssertTrue(a.addFolder(dir, replacingICloud: true))
        XCTAssertFalse(a.addFolder(dir))
        XCTAssertEqual(a.configuration.destinations.count, 1)
        XCTAssertTrue(b.addFolder(dir, replacingICloud: true))
        a.resume()
        XCTAssertFalse(a.isSyncing)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        struct Profile: Decodable, Sendable { let id: UUID; let name: String }
        let profile: Profile = try await browserA.request("profile.create", [
            "name": .init("記事"), "engineId": .init("org.gargantua.engine.webkit")
        ])
        try await browserA.perform("tab.open", ["profileId": .init(profile.id), "url": .init("https://example.org/read")])
        a.setEnabled(true)
        try await waitForCycle(a)
        let key = try XCTUnwrap(a.reveal())
        let paired = await b.pair(key)
        XCTAssertTrue(paired)
        let settings = try String(contentsOf: rootB.appendingPathComponent("Sync/Settings.json"), encoding: .utf8)
        XCTAssertFalse(settings.contains(key))
        b.setEnabled(true)
        try await waitForCycle(b)
        XCTAssertEqual(b.library.groups.first?.tabs.first?.url.absoluteString, "https://example.org/read")
        let profiles: [Profile] = try await browserB.request("profile.list")
        XCTAssertEqual(profiles.map(\.name), ["記事"])
        b.select(.tabs, false)
        try await waitForCycle(b)
        XCTAssertTrue(b.library.groups.isEmpty)
        b.suspend()
        let reopened = CloudSyncController(connection: browserB, root: rootB, secrets: secrets)
        defer { reopened.suspend() }
        XCTAssertTrue(reopened.enabled)
        XCTAssertEqual(reopened.reveal(), key)
        XCTAssertFalse(reopened.configuration.sections.contains(.tabs))
        reopened.resume()
        try await waitForCycle(reopened)
        reopened.remove(try XCTUnwrap(reopened.configuration.destinations.first))
        XCTAssertFalse(reopened.enabled)
        XCTAssertFalse(reopened.isSyncing)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter(CloudFile.validName).count, 2)
    }

    @MainActor
    func testOneBadHomeDoesNotBlockAnotherAndFailedRefreshIsRetried() async throws {
        let (rootA, _) = try makeFolder()
        let (rootB, _) = try makeFolder()
        let (dir, _) = try makeFolder()
        let source = try RustCoreConnection()
        let receiver = try RustCoreConnection()
        let owner: BrowserProfile = try await source.request("profile.create", [
            "name": .init("Home"), "engineId": .init(RenderingEngineID.webkit)
        ])
        let a = CloudSyncController(connection: source, root: rootA, secrets: TestSecrets())
        let b = CloudSyncController(connection: receiver, root: rootB, secrets: TestSecrets())
        defer { a.suspend(); b.suspend() }
        for device in [a, b] {
            XCTAssertTrue(device.addFolder(dir, replacingICloud: true))
            device.select(.home, true)
        }
        let package = HomePackage(name: "Home", files: ["index.html": Data("hello".utf8)])
        a.localHomes = { [.unavailable, .captured(owner.id, package)] }
        a.setEnabled(true)
        try await waitForCycle(a, expecting: .home)

        var refreshes = 0
        b.didReceive = {
            refreshes += 1
            if refreshes == 1 { throw SyncError.configuration }
        }
        var applied: HomePackage?
        b.installHome = { home, approved in
            XCTAssertEqual(home.id, owner.id)
            applied = approved
        }
        let paired = await b.pair(try XCTUnwrap(a.reveal()))
        XCTAssertTrue(paired)
        b.setEnabled(true)
        try await waitForCycle(b, expecting: .configuration)
        XCTAssertEqual(refreshes, 1)
        b.synchronize()
        try await waitForCycle(b)
        XCTAssertEqual(refreshes, 2)
        XCTAssertNil(applied)
        let home = try XCTUnwrap(b.library.homes.first)
        XCTAssertFalse(home.local)
        await b.apply(home)
        XCTAssertEqual(applied, package)
        XCTAssertEqual(b.library.homes.first?.local, true)
        b.synchronize()
        try await waitForCycle(b)
        XCTAssertEqual(refreshes, 2)
    }

    @MainActor
    func testNoOverwriteOfUnreadableConfigurationOrFailedPairing() async throws {
        let (root, _) = try makeFolder()
        let connection = try RustCoreConnection()
        let secrets = TestSecrets()
        let sync = CloudSyncController(connection: connection, root: root, secrets: secrets)
        let key: CloudCore.Key = try await connection.request("sync.key")
        let paired = await sync.pair(key.key)
        XCTAssertTrue(paired)
        let bad = await sync.pair("not-a-sync-key")
        XCTAssertFalse(bad)
        XCTAssertEqual(sync.reveal(), key.key)
        let file = root.appendingPathComponent("Sync/Settings.json")
        let bytes = Data("broken".utf8)
        try bytes.write(to: file)
        let invalid = CloudSyncController(connection: connection, root: root, secrets: secrets)
        invalid.setEnabled(true)
        XCTAssertNotNil(invalid.issue)
        XCTAssertFalse(invalid.enabled)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testHomeOnlyPackagesAssetsAndRejectsLinksAndTraversal() throws {
        let (root, _) = try makeFolder()
        let index = root.appendingPathComponent("index.html")
        let content = Data("<h1>Home</h1>".utf8)
        try content.write(to: index)
        try Data("secret".utf8).write(to: root.appendingPathComponent(".hidden.json"))
        try Data("private".utf8).write(to: root.appendingPathComponent("secret.pem"))
        let package = try XCTUnwrap(HomePackage.capture(root: root, name: "My home"))
        XCTAssertEqual(package.files, ["index.html": content])
        let restored = try package.extract()
        defer { try? FileManager.default.removeItem(at: restored) }
        XCTAssertEqual(try HomePackage.capture(root: restored, name: "My home"), package)
        let link = root.appendingPathComponent("other.html")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: index)
        XCTAssertThrowsError(try HomePackage.capture(root: root, name: "Unsafe"))
        try FileManager.default.removeItem(at: link)
        try FileManager.default.linkItem(at: index, to: link)
        XCTAssertThrowsError(try HomePackage.capture(root: root, name: "Unsafe"))
        XCTAssertThrowsError(try HomePackage(name: "Bad", files: ["index.html": content, "../hidden": content]).extract())
    }
}

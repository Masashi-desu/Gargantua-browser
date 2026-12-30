import Foundation
import GargantuaBridge
import GargantuaCore
import XCTest
@testable import GargantuaSync

// Exercise the actual bridge and file coordinator without a network provider
// or any access to the login keychain.
final class TestSecrets: CloudSecrets, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: String] = [:]
    func value(_ id: UUID) throws -> String? { lock.withLock { values[id] } }
    func create(_ id: UUID, value: String) throws { lock.withLock { values[id] = value } }
    func remove(_ id: UUID) throws { lock.withLock { values[id] = nil } }
}

extension CloudTests {
    @MainActor
    func waitForCycle(_ controller: CloudSyncController, expecting issue: SyncError? = nil) async throws {
        for _ in 0..<600 where controller.isSyncing { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(controller.isSyncing)
        XCTAssertEqual(controller.issue, issue?.localizedDescription)
        XCTAssertTrue(controller.failures.isEmpty)
    }

    @MainActor
    func approve(_ host: CloudSyncController, _ phone: CloudSyncController,
                 hostIssue: SyncError? = nil, clientIssue: SyncError? = nil) async throws {
        host.synchronize()
        try await waitForCycle(host, expecting: hostIssue)
        let device = try XCTUnwrap(host.pairing?.pending)
        XCTAssertEqual(device.code, phone.pairing?.client?.code)
        await host.managePairing("approve", device: device)
        try await waitForCycle(host, expecting: hostIssue)
        phone.synchronize()
        try await waitForCycle(phone, expecting: clientIssue)
        XCTAssertEqual(phone.pairing?.client?.status, .approved)
    }

    @MainActor
    func testSharingRequiresConsentAndPairsThroughFirstSyncWithoutGrantingAccess() async throws {
        let (first, _) = try makeFolder()
        let (second, _) = try makeFolder()
        let (dir, _) = try makeFolder()
        let a = CloudSyncController(connection: try RustCoreConnection(), root: first, secrets: TestSecrets())
        let b = CloudSyncController(connection: try RustCoreConnection(), root: second, secrets: TestSecrets())
        defer { a.suspend(); b.suspend() }
        XCTAssertTrue(a.addFolder(dir, replacingICloud: true))
        await a.startFileSharing()
        XCTAssertFalse(a.enabled)
        XCTAssertFalse(a.devices.enabled)
        XCTAssertNil(a.configuration.keyID)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        await a.startFileSharing(enableSync: true)
        try await waitForCycle(a)
        XCTAssertTrue(a.enabled)
        XCTAssertTrue(a.devices.enabled)
        XCTAssertNil(a.deviceIssue)
        XCTAssertEqual(a.devices.code.count, 16)
        XCTAssertTrue(a.devices.peers.isEmpty)

        let paired = await b.pair(try await a.keyQR().code)
        XCTAssertTrue(paired)
        XCTAssertFalse(a.isSecondaryPC)
        XCTAssertTrue(b.isSecondaryPC)
        XCTAssertTrue(b.addFolder(dir, replacingICloud: true))
        b.setEnabled(true)
        XCTAssertTrue(b.isSyncing)
        await b.startFileSharing()
        try await waitForCycle(b)
        try await approve(a, b)
        a.synchronize()
        try await waitForCycle(a)
        XCTAssertTrue(b.devices.enabled)
        XCTAssertNotEqual(a.devices.code, b.devices.code)
        XCTAssertEqual(a.devices.peers.map(\.id), [b.devices.code])
        XCTAssertEqual(b.devices.peers.map(\.id), [a.devices.code])
        for sync in [a, b] {
            XCTAssertNil(sync.deviceIssue)
            XCTAssertFalse(sync.preparingFileSharing)
            XCTAssertTrue(sync.devices.grants.isEmpty)
            XCTAssertTrue(sync.devices.routes.isEmpty)
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter(CloudFile.validName)
        XCTAssertEqual(files.filter { $0.hasSuffix(".gcs") }.count, 2)
        XCTAssertEqual(files.filter { $0.hasSuffix(".gfd") }.count, 3)
        await a.changeDevices("configure", options: ["enabled": .init(false)])
        try await waitForCycle(a)
        XCTAssertFalse(a.devices.enabled)
        XCTAssertTrue(a.enabled)
    }

    @MainActor
    func testStartingSharingWhileTheCloudSwitchIsCreatingAKey() async throws {
        let (root, _) = try makeFolder()
        let (dir, _) = try makeFolder()
        let sync = CloudSyncController(connection: try RustCoreConnection(), root: root, secrets: TestSecrets())
        defer { sync.suspend() }
        XCTAssertTrue(sync.addFolder(dir, replacingICloud: true))
        sync.setEnabled(true)
        XCTAssertTrue(sync.isSyncing)
        XCTAssertNil(sync.configuration.keyID)
        await sync.startFileSharing()
        try await waitForCycle(sync)
        let key = try XCTUnwrap(sync.configuration.keyID)
        let code = sync.devices.code
        XCTAssertTrue(sync.devices.enabled)
        XCTAssertEqual(code.count, 16)
        await sync.startFileSharing()
        XCTAssertEqual(sync.configuration.keyID, key)
        XCTAssertEqual(sync.devices.code, code)
        XCTAssertFalse(sync.isSyncing)
        XCTAssertNil(sync.deviceIssue)
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter(CloudFile.validName)
        XCTAssertTrue(files.isEmpty)
    }

    @MainActor
    func testFileSharingDoesNotPublishWithAnUnrelatedKey() async throws {
        let (first, _) = try makeFolder()
        let (second, _) = try makeFolder()
        let (dir, _) = try makeFolder()
        let a = CloudSyncController(connection: try RustCoreConnection(), root: first, secrets: TestSecrets())
        let b = CloudSyncController(connection: try RustCoreConnection(), root: second, secrets: TestSecrets())
        defer { a.suspend(); b.suspend() }
        XCTAssertTrue(a.addFolder(dir, replacingICloud: true))
        a.setEnabled(true)
        try await waitForCycle(a)
        XCTAssertTrue(b.addFolder(dir, replacingICloud: true))
        await b.startFileSharing(enableSync: true)
        try await waitForCycle(b)
        XCTAssertTrue(b.devices.enabled)
        XCTAssertFalse(b.preparingFileSharing)
        XCTAssertTrue(b.devices.peers.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter(CloudFile.validName).isEmpty)
        b.setEnabled(false)
        let paired = await b.pair(try await a.keyQR().code)
        XCTAssertTrue(paired)
        await b.startFileSharing(enableSync: true)
        try await waitForCycle(b)
        XCTAssertTrue(b.devices.enabled)
        XCTAssertNil(b.deviceIssue)
    }

    @MainActor
    func testDisablingCloudDuringSetupCancelsFileSharing() async throws {
        let (root, _) = try makeFolder()
        let (dir, _) = try makeFolder()
        let sync = CloudSyncController(connection: try RustCoreConnection(), root: root, secrets: TestSecrets())
        defer { sync.suspend() }
        XCTAssertTrue(sync.addFolder(dir, replacingICloud: true))
        sync.select(.home, true)
        var interrupted = false
        sync.localHomes = { [weak sync] in
            interrupted = sync?.preparingFileSharing == true
            sync?.setEnabled(false)
            return []
        }
        await sync.startFileSharing(enableSync: true)
        XCTAssertTrue(interrupted)
        XCTAssertFalse(sync.enabled)
        XCTAssertFalse(sync.isSyncing)
        XCTAssertFalse(sync.devices.enabled)
        XCTAssertFalse(sync.preparingFileSharing)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter(CloudFile.validName).isEmpty)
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
        let paired = await b.pair(try await a.keyQR().code)
        XCTAssertTrue(paired)
        let key = try XCTUnwrap(b.reveal())
        let settings = try String(contentsOf: rootB.appendingPathComponent("Sync/Settings.json"), encoding: .utf8)
        XCTAssertFalse(settings.contains(key))
        b.setEnabled(true)
        try await waitForCycle(b)
        try await approve(a, b)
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
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter(CloudFile.validName).count, 3)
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
        let paired = await b.pair(try await a.keyQR().code)
        XCTAssertTrue(paired)
        b.setEnabled(true)
        try await waitForCycle(b)
        try await approve(a, b, hostIssue: .home, clientIssue: .configuration)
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
        let privateKey = await sync.pair(key.key)
        XCTAssertFalse(privateKey)
        let qr: SyncKeyQR = try await connection.request("sync.key.qr", ["key": .init(key.key)])
        let paired = await sync.pair(qr.code)
        XCTAssertTrue(paired)
        let stored = try XCTUnwrap(sync.reveal())
        let bad = await sync.pair("not-a-sync-key")
        XCTAssertFalse(bad)
        XCTAssertEqual(sync.reveal(), stored)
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

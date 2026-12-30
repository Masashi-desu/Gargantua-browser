import Foundation
import GargantuaBridge
import XCTest
@testable import GargantuaSync

extension CloudTests {
    // No Apple account, user folders, real keychain or network in these tests.
    private func mockContainer(_ root: URL) -> ICloudStorage {
        ICloudStorage(container: {
            XCTAssertFalse(Thread.isMainThread)
            return root
        }, identity: { "test account" as NSString })
    }

    private func mockDrive(_ root: URL) -> ICloudStorage {
        ICloudStorage(drive: root.resolvingSymlinksInPath(), identity: { "test account" as NSString },
                      isPersonalDrive: { _ in true })
    }

    @MainActor
    func testAutomaticICloudAppDataStillRequiresPCApprovalForEveryDevice() async throws {
        let (first, _) = try makeFolder()
        let (second, _) = try makeFolder()
        let (root, _) = try makeFolder()
        let (drive, _) = try makeFolder()
        var cloud = mockContainer(root)
        cloud.drive = drive
        let keys = TestSecrets()
        let a = CloudSyncController(connection: try RustCoreConnection(), root: first, secrets: keys, storage: cloud)
        let b = CloudSyncController(connection: try RustCoreConnection(), root: second, secrets: keys, storage: cloud)
        defer { a.suspend(); b.suspend() }
        XCTAssertEqual(a.iCloudArea, .appData)
        XCTAssertFalse(b.needsDestination)
        a.resume()
        a.select(.history, false)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        await a.startFileSharing(enableSync: true)
        try await waitForCycle(a)
        XCTAssertEqual(a.configuration.iCloudArea, .appData)
        XCTAssertNotNil(a.configuration.iCloudAccount)
        await b.refreshPairing()
        XCTAssertNil(b.configuration.keyID)
        XCTAssertFalse(b.enabled)
        let code = try await a.keyQR().code
        let paired = await b.pair(code)
        XCTAssertTrue(paired)
        await b.startFileSharing(enableSync: true)
        try await waitForCycle(b)
        XCTAssertTrue(b.devices.enabled)
        XCTAssertTrue(b.devices.peers.isEmpty)
        XCTAssertNotEqual(b.reveal(), a.reveal())
        a.synchronize()
        try await waitForCycle(a)
        let pending = try XCTUnwrap(a.pairing?.pending)
        XCTAssertEqual(pending.code, b.pairing?.client?.code)
        await a.managePairing("approve", device: pending)
        try await waitForCycle(a)
        b.synchronize()
        try await waitForCycle(b)
        XCTAssertEqual(b.devices.peers.map(\.id), [a.devices.code])
        XCTAssertTrue(b.devices.grants.isEmpty)
        let sync = root.appendingPathComponent("Sync")
        let files = try FileManager.default.contentsOfDirectory(atPath: sync.path)
        // Old host snapshot + the two paired snapshots, and one sealed decision.
        XCTAssertEqual(files.filter { $0.hasSuffix(".gcs") }.count, 2)
        XCTAssertEqual(files.filter { $0.hasSuffix(".gfd") }.count, 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Documents").path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: drive.path).isEmpty)
    }

    @MainActor
    func testPreviewUsesDriveAutomaticallyAndKeepsLocationAfterUpgrade() async throws {
        let (first, _) = try makeFolder()
        let (second, _) = try makeFolder()
        let (drive, _) = try makeFolder()
        let (privateRoot, _) = try makeFolder()
        let keys = TestSecrets()
        let connection = try RustCoreConnection()
        var storage = mockDrive(drive)
        let mac = CloudSyncController(connection: connection, root: first, secrets: keys, storage: storage)
        let phone = CloudSyncController(connection: try RustCoreConnection(), root: second, secrets: TestSecrets(),
                                        storage: mockContainer(privateRoot))
        defer { mac.suspend(); phone.suspend() }
        XCTAssertFalse(mac.needsDestination)
        mac.setEnabled(true)
        try await waitForCycle(mac)
        XCTAssertEqual(mac.configuration.iCloudArea, .drive)
        XCTAssertNotNil(mac.configuration.iCloudAccount)
        let path = drive.appendingPathComponent("Gargantua Sync")
        XCTAssertTrue(phone.addFolder(path))
        XCTAssertFalse(phone.configuration.usesICloud)
        let paired = await phone.pair(try await mac.keyQR().code)
        XCTAssertTrue(paired)
        phone.setEnabled(true)
        try await waitForCycle(phone)
        try await approve(mac, phone)
        mac.suspend()
        storage.container = { privateRoot }
        let reopened = CloudSyncController(connection: connection, root: first, secrets: keys, storage: storage)
        defer { reopened.suspend() }
        reopened.resume()
        try await waitForCycle(reopened)
        XCTAssertEqual(reopened.iCloudArea, .drive)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: path.path).filter(CloudFile.validName).count, 3)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: privateRoot.path).isEmpty)
        reopened.remove(try XCTUnwrap(reopened.configuration.destinations.first))
        XCTAssertFalse(reopened.enabled)
        XCTAssertNil(reopened.configuration.iCloudAccount)
        XCTAssertNil(reopened.configuration.iCloudArea)
        reopened.addICloud()
        XCTAssertEqual(reopened.iCloudArea, .appData)
    }

    @MainActor
    func testAutomaticICloudOnlyUsesPrivateAppData() async throws {
        let (root, _) = try makeFolder()
        let cloud = mockContainer(root)
        let documents = root.appendingPathComponent("Documents/Gargantua Sync", isDirectory: true)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        let file = documents.appendingPathComponent("gargantua-" + String(repeating: "a", count: 32) + "-" + UUID().uuidString + ".gcs")
        try Data("existing".utf8).write(to: file)
        let session = try await cloud.open(area: nil, account: nil)
        XCTAssertEqual(session.area, .appData)
        XCTAssertEqual(session.url, root.appendingPathComponent("Sync", isDirectory: true))
        XCTAssertEqual(try Data(contentsOf: file), Data("existing".utf8))
    }

    @MainActor
    func testTwoIndependentPCsSendNothingUntilRegistered() async throws {
        let (first, _) = try makeFolder()
        let (second, _) = try makeFolder()
        let (root, _) = try makeFolder()
        let cloud = mockContainer(root)
        let ownerKeys = TestSecrets()
        let remoteKeys = TestSecrets()
        let a = CloudSyncController(connection: try RustCoreConnection(), root: first, secrets: ownerKeys, storage: cloud)
        let b = CloudSyncController(connection: try RustCoreConnection(), root: second, secrets: remoteKeys, storage: cloud)
        defer { a.suspend(); b.suspend() }
        a.setEnabled(true)
        try await waitForCycle(a)
        b.setEnabled(true)
        try await waitForCycle(b)
        XCTAssertNotEqual(a.reveal(), b.reveal())
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Sync").path).isEmpty)
        b.setEnabled(false)
        let code = try await a.keyQR().code
        let paired = await b.pair(code)
        XCTAssertTrue(paired)
        await b.startFileSharing(enableSync: true)
        try await waitForCycle(b)
        XCTAssertTrue(b.devices.enabled)
        XCTAssertNotEqual(b.reveal(), a.reveal())
        XCTAssertEqual(b.pairing?.client?.status, .pending)
        XCTAssertTrue(b.configuration.completed.isEmpty)
    }

    @MainActor
    func testAccountChangeStopsAutomaticAccessBeforeOpeningAnotherContainer() async throws {
        let (home, _) = try makeFolder()
        let (first, _) = try makeFolder()
        let (second, _) = try makeFolder()
        let keys = TestSecrets()
        let a = CloudSyncController(connection: try RustCoreConnection(), root: home, secrets: keys, storage: mockContainer(first))
        a.setEnabled(true)
        try await waitForCycle(a)
        a.suspend()
        var other = mockContainer(second)
        other.identity = { "another account" as NSString }
        let b = CloudSyncController(connection: try RustCoreConnection(), root: home, secrets: keys, storage: other)
        defer { b.suspend() }
        b.resume()
        try await waitForCycle(b, expecting: .accountChanged)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: second.path).isEmpty)
        XCTAssertEqual(b.configuration.iCloudAccount, a.configuration.iCloudAccount)
    }

    @MainActor
    func testAnUnavailableAppContainerNeverSpillsIntoDriveOrStopsAnExplicitFolder() async throws {
        let (home, _) = try makeFolder()
        let (root, _) = try makeFolder()
        let (drive, _) = try makeFolder()
        let (explicit, _) = try makeFolder()
        let keys = TestSecrets()
        let engine = try RustCoreConnection()
        let first = CloudSyncController(connection: engine, root: home, secrets: keys,
                                        storage: mockContainer(root))
        let old = root.appendingPathComponent("Documents/Gargantua Sync")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        first.setEnabled(true)
        try await waitForCycle(first)
        XCTAssertEqual(first.iCloudArea, .appData, "No old replicas exist in an empty Documents folder")
        first.suspend()
        let reopened = CloudSyncController(connection: engine, root: home, secrets: keys,
                                           storage: mockDrive(drive))
        defer { reopened.suspend() }
        reopened.resume()
        try await waitForCycle(reopened, expecting: .requiresContainer)
        let original = try XCTUnwrap(reopened.configuration.destinations.first)
        XCTAssertTrue(reopened.addFolder(explicit))
        for _ in 0..<600 where reopened.isSyncing { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(reopened.isSyncing)
        XCTAssertEqual(reopened.failures[original.id], SyncError.requiresContainer.localizedDescription)
        XCTAssertEqual(reopened.configuration.destinations.count, 2)
        XCTAssertEqual(reopened.iCloudArea, .appData)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: drive.path).isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: explicit.path).filter(CloudFile.validName).count, 0)
    }

    @MainActor
    func testCustomProviderBeforeFirstSyncIsAnAlternativeNotAnAdditionalCopy() throws {
        let (home, _) = try makeFolder()
        let (root, _) = try makeFolder()
        let a = CloudSyncController(connection: try RustCoreConnection(), root: home, secrets: TestSecrets(),
                                    storage: mockContainer(root))
        defer { a.suspend() }
        XCTAssertTrue(a.addWebDAV("https://dav.example.org/data/", user: "user", password: "test"))
        XCTAssertFalse(a.enabled)
        XCTAssertFalse(a.configuration.usesICloud)
        XCTAssertEqual(a.configuration.destinations.count, 1)
        a.addICloud()
        XCTAssertTrue(a.configuration.usesICloud)
        XCTAssertEqual(a.configuration.destinations.count, 2)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @MainActor
    func testNoLocalOrSharedFallbackAndExplicitChoiceSurvives() async throws {
        let (home, _) = try makeFolder()
        let (drive, _) = try makeFolder()
        let (manual, _) = try makeFolder()
        var storage = mockDrive(drive)
        storage.isPersonalDrive = { _ in false }
        let a = CloudSyncController(connection: try RustCoreConnection(), root: home, secrets: TestSecrets(), storage: storage)
        defer { a.suspend() }
        await a.startFileSharing(enableSync: true)
        XCTAssertEqual(a.issue, SyncError.unavailable.localizedDescription)
        XCTAssertFalse(a.enabled)
        XCTAssertFalse(a.devices.enabled)
        XCTAssertNil(a.configuration.keyID)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: drive.path).isEmpty)
        let link = drive.appendingPathComponent("Gargantua Sync")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: manual)
        do {
            _ = try await mockDrive(drive).open(area: nil, account: nil)
            XCTFail("A symlink is not an automatic destination")
        } catch SyncError.unavailable {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: manual.path).isEmpty)
        XCTAssertTrue(a.addFolder(manual))
        a.setEnabled(true)
        try await waitForCycle(a)
        XCTAssertFalse(a.configuration.usesICloud)
        XCTAssertEqual(a.configuration.completed.count, 1)
        a.setEnabled(false)
        XCTAssertTrue(a.addWebDAV("https://dav.example.org/sync/", user: "user", password: "test"))
        XCTAssertEqual(a.configuration.destinations.count, 2)
        XCTAssertFalse(a.configuration.usesICloud)
    }
}

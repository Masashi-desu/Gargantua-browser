import CoreGraphics
import GargantuaBridge
import Vision
import XCTest
@testable import GargantuaSync

extension CloudTests {
    @MainActor
    func testSettingsWithoutDeviceRegistrationStartOffAndNeverReuseAnOldKey() async throws {
        let (root, _) = try makeFolder()
        let (provider, target) = try makeFolder()
        let secrets = TestSecrets()
        let oldID = UUID()
        try secrets.create(oldID, value: "G1-" + String(repeating: "A", count: 48))
        var settings = SyncConfiguration()
        settings.destinations = [target]
        settings.completed[target.id] = Date()
        settings.enabled = true
        let file = root.appendingPathComponent("Sync/Settings.json")
        try settings.write(to: file)
        var previous = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        previous["keyID"] = oldID.uuidString
        try JSONSerialization.data(withJSONObject: previous).write(to: file)

        let pc = CloudSyncController(connection: try RustCoreConnection(), root: root, secrets: secrets)
        defer { pc.suspend() }
        pc.resume()
        await pc.refreshPairing()
        XCTAssertFalse(pc.enabled)
        XCTAssertNil(pc.configuration.keyID)
        XCTAssertNil(pc.pairing)
        XCTAssertTrue(pc.configuration.completed.isEmpty)
        XCTAssertEqual(pc.configuration.destinations.first?.id, target.id)
        pc.setEnabled(true)
        try await waitForCycle(pc)
        XCTAssertTrue(try XCTUnwrap(pc.reveal()).hasPrefix("P2-"))
        XCTAssertNotEqual(pc.configuration.keyID, oldID)
        XCTAssertEqual(pc.pairing?.devices.count, 0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: provider.path).isEmpty)
    }

    @MainActor
    func testRejectingAnApplicationStopsTheClientBeforeAnyDataIsPublished() async throws {
        let (provider, _) = try makeFolder()
        let pc = CloudSyncController(connection: try RustCoreConnection(), root: try makeFolder().0, secrets: TestSecrets())
        let phone = CloudSyncController(connection: try RustCoreConnection(), root: try makeFolder().0, secrets: TestSecrets())
        defer { pc.suspend(); phone.suspend() }
        for controller in [pc, phone] { XCTAssertTrue(controller.addFolder(provider, replacingICloud: true)) }
        pc.setEnabled(true)
        try await waitForCycle(pc)
        let invitation = try await pc.keyQR()
        let paired = await phone.pair(invitation.code)
        XCTAssertTrue(paired)
        phone.setEnabled(true)
        try await waitForCycle(phone)
        pc.synchronize()
        try await waitForCycle(pc)
        await pc.managePairing("cancel", device: try XCTUnwrap(pc.pairing?.pending))
        try await waitForCycle(pc)
        phone.synchronize()
        try await waitForCycle(phone)
        XCTAssertEqual(phone.pairing?.client?.status, .rejected)
        XCTAssertFalse(phone.enabled)
        XCTAssertEqual(pc.pairing?.devices.count, 0)
        let files = try FileManager.default.contentsOfDirectory(atPath: provider.path)
        XCTAssertFalse(files.contains { $0.hasSuffix(".gcs") })
    }

    @MainActor
    func testQRContainsOnlyAnInvitationAndValidationDoesNotPair() async throws {
        let (root, _) = try makeFolder()
        let (mobile, _) = try makeFolder()
        let connection = try RustCoreConnection()
        let pc = CloudSyncController(connection: connection, root: root, secrets: TestSecrets())
        let phone = CloudSyncController(connection: try RustCoreConnection(), root: mobile, secrets: TestSecrets())
        let (dir, _) = try makeFolder()
        XCTAssertTrue(pc.addFolder(dir, replacingICloud: true))
        pc.setEnabled(true)
        defer { pc.suspend() }
        try await waitForCycle(pc)
        let key = try XCTUnwrap(pc.reveal())
        let qr = try await pc.keyQR()
        let image = try qr.image()
        let size = 270
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: size, height: size,
                                             bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                             bitmapInfo: CGImageAlphaInfo.none.rawValue))
        bitmap.interpolationQuality = .none
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.makeImage())).perform([request])
        let value = try XCTUnwrap(request.results?.first?.payloadStringValue)
        XCTAssertTrue(value == qr.code)
        XCTAssertTrue(value.hasPrefix("G2-"))
        XCTAssertNotEqual(value, key)
        XCTAssertGreaterThan(qr.expires, Date().timeIntervalSince1970)

        try await phone.validateScannedKey(value)
        XCTAssertNil(phone.configuration.keyID)
        XCTAssertFalse(phone.enabled)
        XCTAssertFalse(phone.devices.enabled)
        let paired = await phone.pair(value)
        XCTAssertTrue(paired)
        let savedKey = try XCTUnwrap(phone.reveal())
        XCTAssertTrue(savedKey.hasPrefix("M2-"))
        XCTAssertNotEqual(savedKey, key)
        XCTAssertEqual(phone.pairing?.client?.status, .pending)
        XCTAssertFalse(phone.enabled)
        XCTAssertFalse(phone.devices.enabled)

        let original = phone.configuration.keyID
        try await phone.validateScannedKey(value)
        for invalid in [key, "https://example.org/", value + " ", "G1-" + String(repeating: "A", count: 48)] {
            do {
                try await phone.validateScannedKey(invalid)
                XCTFail("The reader accepted an invalid key")
            } catch {}
        }
        XCTAssertEqual(phone.configuration.keyID, original)
        XCTAssertTrue(phone.reveal() == savedKey)
        let saved = try Data(contentsOf: mobile.appendingPathComponent("Sync/Settings.json"))
        for secret in [key, savedKey, value] { XCTAssertNil(saved.range(of: Data(secret.utf8))) }
        XCTAssertNil(saved.range(of: Data(qr.modules.utf8)))
        XCTAssertThrowsError(try SyncKeyQR(modules: "", code: "", expires: 0).image())
        XCTAssertThrowsError(try SyncKeyQR(modules: String(repeating: "x", count: 45 * 45), code: "", expires: 0).image())
    }

    @MainActor
    func testPCRevokesOnePhoneWhileOfflineWithoutStoppingTheOther() async throws {
        let (dir, _) = try makeFolder()
        func create(_ name: String) throws -> CloudSyncController {
            let (root, _) = try makeFolder()
            let controller = CloudSyncController(connection: try RustCoreConnection(), root: root, secrets: TestSecrets())
            controller.changeName(name)
            XCTAssertTrue(controller.addFolder(dir, replacingICloud: true))
            return controller
        }
        let pc = try create("PC")
        let first = try create("Phone")
        let second = try create("Tablet")
        defer { for device in [first, second, pc] { device.suspend() } }
        pc.setEnabled(true)
        try await waitForCycle(pc)
        for client in [first, second] {
            let qr = try await pc.keyQR()
            let paired = await client.pair(qr.code)
            XCTAssertTrue(paired)
            let before = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".gcs") }
            client.setEnabled(true)
            try await waitForCycle(client)
            XCTAssertTrue(client.configuration.completed.isEmpty)
            let after = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".gcs") }
            XCTAssertEqual(Set(before), Set(after))
            pc.synchronize()
            try await waitForCycle(pc)
            let pending = try XCTUnwrap(pc.pairing?.pending)
            XCTAssertEqual(pending.code, client.pairing?.client?.code)
            XCTAssertEqual(pending.name, client.configuration.deviceName)
            await pc.managePairing("approve", device: pending)
            try await waitForCycle(pc)
            client.synchronize()
            try await waitForCycle(client)
            XCTAssertEqual(client.pairing?.client?.status, .approved)
            XCTAssertFalse(client.configuration.completed.isEmpty)
        }
        XCTAssertNotEqual(first.reveal(), second.reveal())
        let device = try XCTUnwrap(pc.pairing?.devices.first { $0.name == "Phone" })
        XCTAssertEqual(pc.pairing?.devices.count, 2)
        pc.setEnabled(false)
        first.suspend()
        await pc.managePairing("revoke", device: device)
        XCTAssertEqual(pc.pairing?.devices.map(\.name), ["Tablet"])
        XCTAssertFalse(pc.enabled)
        pc.setEnabled(true)
        try await waitForCycle(pc)
        first.resume()
        try await waitForCycle(first)
        XCTAssertEqual(first.pairing?.client?.status, .revoked)
        XCTAssertFalse(first.enabled)
        second.synchronize()
        try await waitForCycle(second)
        XCTAssertTrue(second.enabled)
        XCTAssertEqual(second.pairing?.client?.status, .approved)
        let last = try XCTUnwrap(pc.pairing?.devices.first)
        await pc.managePairing("revoke", device: last)
        try await waitForCycle(pc)
        XCTAssertEqual(pc.pairing?.devices.count, 0)
    }
}

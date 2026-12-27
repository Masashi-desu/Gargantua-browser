import Darwin
import Foundation
@testable import GargantuaRuntime
import Testing

@Suite("Runtime root ownership")
struct RuntimeRootOwnershipTests {
    @Test("a Runtime root has one owner even inside the same process")
    func sameProcessReopenIsRejected() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GargantuaRuntimeLease-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var first: GargantuaRuntime? = try await GargantuaRuntime.open(at: root)
        #expect(first != nil)
        var metadata = stat()
        let lockPath = root.appendingPathComponent(".runtime.lock").path

        #expect(lstat(lockPath, &metadata) == 0)
        #expect((metadata.st_mode & S_IFMT) == S_IFREG)
        #expect(metadata.st_uid == geteuid())
        #expect(metadata.st_nlink == 1)
        #expect((metadata.st_mode & 0o077) == 0)
        do {
            _ = try await GargantuaRuntime.open(at: root)
            Issue.record("A second in-process Core snapshot must not own the same root")
        } catch is RuntimeRootOwnershipError {
            // Expected.
        }

        first = nil
        let reopened = try await GargantuaRuntime.open(at: root)
        #expect(await reopened.snapshot().profiles.isEmpty)
    }

    @Test("the first launch under the system temporary folder owns both /private/var and /var aliases")
    func temporaryDirectoryAlias() async throws {
        let path = FileManager.default.temporaryDirectory.path
        guard path.hasPrefix("/var/") else { return }
        let root = URL(fileURLWithPath: "/private" + path, isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try await GargantuaRuntime.open(at: root)
        await #expect(throws: RuntimeRootOwnershipError.self) {
            try await GargantuaRuntime.open(at: root.standardizedFileURL)
        }
        #expect(await runtime.snapshot().profiles.isEmpty)
    }

    @Test("a symlinked data root is rejected before repository recovery")
    func symlinkedRootRejected() async throws {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("GargantuaRuntimeLease-\(UUID().uuidString)", isDirectory: true)
        let realRoot = container.appendingPathComponent("real", isDirectory: true)
        let linkedRoot = container.appendingPathComponent("linked", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: container) }
        try FileManager.default.createDirectory(at: realRoot, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: realRoot.path)
        let permissionsBefore = try #require(
            (try FileManager.default.attributesOfItem(atPath: realRoot.path)[.posixPermissions] as? NSNumber)?.intValue
        )
        try FileManager.default.createSymbolicLink(at: linkedRoot, withDestinationURL: realRoot)

        do {
            _ = try await GargantuaRuntime.open(at: linkedRoot)
            Issue.record("A linked Runtime root must be rejected")
        } catch is RuntimeRootOwnershipError {
            // Expected.
        }
        #expect(!FileManager.default.fileExists(atPath: realRoot.appendingPathComponent("Gargantua.sqlite3").path))
        let permissionsAfter = try #require(
            (try FileManager.default.attributesOfItem(atPath: realRoot.path)[.posixPermissions] as? NSNumber)?.intValue
        )
        #expect(permissionsAfter == permissionsBefore)
        #expect(permissionsAfter == 0o755)
    }

    @Test("an insecure existing data root is rejected without chmod")
    func insecureExistingRootRejectedWithoutMutation() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GargantuaRuntimeLease-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)

        do {
            _ = try await GargantuaRuntime.open(at: root)
            Issue.record("An existing group/world-accessible Runtime root must be rejected")
        } catch is RuntimeRootOwnershipError {
            // Expected.
        }

        let permissions = try #require(
            (try FileManager.default.attributesOfItem(atPath: root.path)[.posixPermissions] as? NSNumber)?.intValue
        )
        #expect(permissions == 0o755)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".runtime.lock").path))
    }
}

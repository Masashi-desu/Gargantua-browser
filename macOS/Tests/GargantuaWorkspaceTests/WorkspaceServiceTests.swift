import Darwin
import Foundation
import Testing
import GargantuaCore
@testable import GargantuaWorkspace

@Suite("Workspace boundaries")
struct WorkspaceServiceTests {
    @Test("read/write remains inside the granted root")
    func scopedAccess() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let service = WorkspaceService()
        let id = WorkspaceID(rawValue: "test")
        try await service.register(.init(
            id: id,
            profileID: ProfileID(),
            root: root,
            permissions: [.list, .read, .write]
        ))
        try await service.write(id, relativePath: "src/readme.txt", data: Data("hello".utf8))
        #expect(String(decoding: try await service.read(id, relativePath: "src/readme.txt"), as: UTF8.self) == "hello")
        await #expect(throws: WorkspaceError.pathEscapesRoot) {
            try await service.read(id, relativePath: "../../etc/passwd")
        }
    }

    @Test("directory descriptor stays anchored across a concurrent pathname-to-symlink replacement")
    func descriptorAnchorsSymlinkReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        let slot = root.appendingPathComponent("slot", isDirectory: true)
        let parked = root.appendingPathComponent("slot-parked", isDirectory: true)
        try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("inside".utf8).write(to: slot.appendingPathComponent("value.txt"))
        try Data("outside".utf8).write(to: outside.appendingPathComponent("value.txt"))

        let service = WorkspaceService()
        let id = WorkspaceID(rawValue: "descriptor-race")
        try await service.register(.init(
            id: id,
            profileID: ProfileID(),
            root: root,
            permissions: [.read, .write]
        ))

        await service.setPathOperationHookForTesting {
            try FileManager.default.moveItem(at: slot, to: parked)
            try FileManager.default.createSymbolicLink(at: slot, withDestinationURL: outside)
        }
        let value = try await service.read(id, relativePath: "slot/value.txt")
        #expect(String(decoding: value, as: UTF8.self) == "inside")
        #expect(try String(contentsOf: outside.appendingPathComponent("value.txt"), encoding: .utf8) == "outside")

        try FileManager.default.removeItem(at: slot)
        try FileManager.default.moveItem(at: parked, to: slot)
        await service.setPathOperationHookForTesting {
            try FileManager.default.moveItem(at: slot, to: parked)
            try FileManager.default.createSymbolicLink(at: slot, withDestinationURL: outside)
        }
        try await service.write(id, relativePath: "slot/value.txt", data: Data("updated".utf8))
        await service.setPathOperationHookForTesting(nil)
        #expect(try String(contentsOf: parked.appendingPathComponent("value.txt"), encoding: .utf8) == "updated")
        #expect(try String(contentsOf: outside.appendingPathComponent("value.txt"), encoding: .utf8) == "outside")
    }

    @Test("duplicate registration cannot rebind an existing workspace authority")
    func duplicateRegistrationCannotRebind() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let original = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: original)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("original".utf8).write(to: root.appendingPathComponent("identity.txt"))
        let service = WorkspaceService()
        let id = WorkspaceID(rawValue: "duplicate-authority")
        try await service.register(.init(
            id: id,
            profileID: ProfileID(),
            root: root,
            permissions: [.read]
        ))

        try FileManager.default.moveItem(at: root, to: original)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("replacement".utf8).write(to: root.appendingPathComponent("identity.txt"))
        await #expect(throws: WorkspaceError.workspaceAlreadyRegistered) {
            try await service.register(.init(
                id: id,
                profileID: ProfileID(),
                root: root,
                permissions: [.read]
            ))
        }
        let data = try await service.read(id, relativePath: "identity.txt")
        #expect(String(decoding: data, as: UTF8.self) == "original")
    }

    @Test("hard-linked outside inodes are denied by every content path")
    func hardLinkOutsideDenied() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let outsideFile = outside.appendingPathComponent("secret.txt")
        let hardLink = root.appendingPathComponent("hard-secret.txt")
        try Data("secret needle".utf8).write(to: outsideFile)
        try FileManager.default.linkItem(at: outsideFile, to: hardLink)

        let service = WorkspaceService()
        let id = WorkspaceID(rawValue: "hard-link")
        try await service.register(.init(
            id: id,
            profileID: ProfileID(),
            root: root,
            permissions: [.list, .read, .search, .write]
        ))

        await #expect(throws: WorkspaceError.pathEscapesRoot) {
            try await service.read(id, relativePath: "hard-secret.txt")
        }
        await #expect(throws: WorkspaceError.pathEscapesRoot) {
            try await service.write(id, relativePath: "hard-secret.txt", data: Data("changed".utf8))
        }
        #expect(try await service.list(id).allSatisfy { $0.relativePath != "hard-secret.txt" })
        #expect(try await service.tree(id).allSatisfy { $0.relativePath != "hard-secret.txt" })
        #expect(try await service.search(id, query: "needle").isEmpty)
        #expect(try String(contentsOf: outsideFile, encoding: .utf8) == "secret needle")
    }

    @Test("root directory enumerations have independent offsets across repeated and mixed operations")
    func repeatedRootEnumerations() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("nested", isDirectory: true),
            withIntermediateDirectories: true
        )
        try Data("needle one".utf8).write(to: root.appendingPathComponent("first.txt"))
        try Data("needle two".utf8).write(to: root.appendingPathComponent("nested/second.txt"))

        let service = WorkspaceService()
        let id = WorkspaceID(rawValue: "repeat-enumeration")
        try await service.register(.init(
            id: id,
            profileID: ProfileID(),
            root: root,
            permissions: [.list, .search]
        ))

        let firstList = try await service.list(id)
        #expect(!firstList.isEmpty)
        #expect(try await service.list(id) == firstList)

        let firstTree = try await service.tree(id)
        #expect(firstTree.contains { $0.relativePath == "nested/second.txt" })
        #expect(try await service.tree(id) == firstTree)

        let firstSearch = try await service.search(id, query: "needle")
        #expect(firstSearch.count == 2)
        #expect(try await service.search(id, query: "needle") == firstSearch)

        #expect(try await service.list(id) == firstList)
        #expect(try await service.tree(id) == firstTree)
        #expect(try await service.search(id, query: "needle") == firstSearch)
    }

    @Test("atomic replacement preserves safe existing mode without set-id bits")
    func atomicWritePreservesMode() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("tool")
        try Data("old".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o4755], ofItemAtPath: file.path)

        let service = WorkspaceService()
        let id = WorkspaceID(rawValue: "mode")
        try await service.register(.init(
            id: id,
            profileID: ProfileID(),
            root: root,
            permissions: [.write]
        ))
        try await service.write(id, relativePath: "tool", data: Data("new".utf8))

        let mode = try #require(
            FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        )
        #expect(mode.intValue & 0o7777 == 0o755)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix(".gargantua-write-") }
        #expect(leftovers.isEmpty)
    }

    @Test("write permission is independently enforced")
    func writePermission() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let service = WorkspaceService()
        let id = WorkspaceID(rawValue: "readonly")
        try await service.register(.init(
            id: id,
            profileID: ProfileID(),
            root: root,
            permissions: .readOnly
        ))
        await #expect(throws: WorkspaceError.permissionDenied) {
            try await service.write(id, relativePath: "x", data: Data())
        }
    }

    @Test("grants are profile-scoped and recursive trees do not traverse escaping symlinks")
    func profileGrantsAndTree() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("src/nested"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("needle\n".utf8).write(to: root.appendingPathComponent("src/nested/file.txt"))
        try Data("secret".utf8).write(to: outside.appendingPathComponent("secret.txt"))
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("src/outside"),
            withDestinationURL: outside
        )
        let firstProfile = ProfileID()
        let secondProfile = ProfileID()
        let service = WorkspaceService()
        let firstID = WorkspaceID(rawValue: "first")
        let secondID = WorkspaceID(rawValue: "second")
        try await service.register(.init(
            id: firstID,
            profileID: firstProfile,
            root: root,
            permissions: [.list, .read, .search]
        ))
        try await service.register(.init(
            id: secondID,
            profileID: secondProfile,
            root: root,
            permissions: .readOnly
        ))

        #expect(await service.grants(profileID: firstProfile).map(\.id) == [firstID])
        let tree = try await service.tree(firstID, at: "src", maximumDepth: 8)
        #expect(tree.contains(where: { $0.relativePath == "src/nested/file.txt" }))
        #expect(!tree.contains(where: { $0.relativePath.hasSuffix("secret.txt") }))
        await #expect(throws: WorkspaceError.pathEscapesRoot) {
            try await service.read(firstID, relativePath: "src/outside/secret.txt")
        }

        let removed = await service.revoke(profileID: firstProfile)
        #expect(removed.map(\.id) == [firstID])
        #expect(await service.grant(secondID) != nil)
    }

    @Test("search and unified diff use the same scoped root")
    func searchAndDiff() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("alpha\nneedle here\nomega\n".utf8).write(to: root.appendingPathComponent("notes.txt"))
        let service = WorkspaceService()
        let id = WorkspaceID(rawValue: "search")
        try await service.register(.init(
            id: id,
            profileID: ProfileID(),
            root: root,
            permissions: [.read, .search]
        ))

        let matches = try await service.search(id, query: "NEEDLE")
        #expect(matches.count == 1)
        #expect(matches.first?.line == 2)
        let diff = try await service.unifiedDiff(id, relativePath: "notes.txt", replacement: "alpha\nchanged\nomega\n")
        #expect(diff.contains("-needle here"))
        #expect(diff.contains("+changed"))
    }

    @Test("workspace grants persist in an owner-only regular file")
    func grantStore() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = WorkspaceGrantStore(fileURL: root.appendingPathComponent("state/grants.json"))
        let grant = WorkspaceGrant(
            id: WorkspaceID(rawValue: "persisted"),
            profileID: ProfileID(),
            root: root,
            permissions: [.list, .read],
            displayName: "Project"
        )
        try store.save([grant])
        #expect(try store.load() == [grant])
        let attributes = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test("terminal execution requires its own grant and a contained working directory")
    func terminalBoundary() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
        let workspaces = WorkspaceService()
        let id = WorkspaceID(rawValue: "terminal")
        try await workspaces.register(.init(
            id: id,
            profileID: ProfileID(),
            root: root,
            permissions: [.terminal]
        ))
        let terminal = WorkspaceTerminalService(
            workspaces: workspaces,
            policy: .init(allowedExecutables: ["pwd"], maximumRuntime: .seconds(5))
        )
        let result = try await terminal.run(workspaceID: id, executable: "pwd", relativeDirectory: "src")
        #expect(result.exitCode == 0)
        let canonicalRoot = try #require(await workspaces.grant(id)?.root)
        let actualPath = String(decoding: result.standardOutput, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let actualIdentifier = try URL(fileURLWithPath: actualPath)
            .resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? AnyHashable
        let expectedIdentifier = try canonicalRoot.appendingPathComponent("src")
            .resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? AnyHashable
        #expect(actualIdentifier == expectedIdentifier)
        await #expect(throws: WorkspaceError.pathEscapesRoot) {
            try await terminal.run(workspaceID: id, executable: "pwd", relativeDirectory: "../")
        }
    }

    @Test("OpenVSCode starts only after explicit configuration and remains workspace-scoped")
    func openVSCodeConfiguration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let executable = root.appendingPathComponent("fake-openvscode")
        // The reader treats file existence as readiness. Publish only after printf closes the file.
        try Data("""
        #!/bin/sh -e
        printf '%s\\n' "$@" > editor-args.tmp
        /bin/mv editor-args.tmp editor-args
        exec /bin/sleep 5
        """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let grant = WorkspaceGrant(
            id: WorkspaceID(rawValue: "editor"),
            profileID: ProfileID(),
            root: root,
            permissions: [.editor]
        )
        let controller = OpenVSCodeServerController()
        await #expect(throws: WorkspaceError.editorNotConfigured) {
            try await controller.start(workspace: grant)
        }
        try await controller.configure(.init(
            executable: executable,
            stateRoot: root.appendingPathComponent("state")
        ))
        let session = try await controller.start(workspace: grant)
        #expect(session.endpoint.host == "127.0.0.1")
        #expect(session.token.count >= 40)
        #expect(await controller.statuses().first?.isRunning == true)
        let argumentFile = root.appendingPathComponent("editor-args")
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while !FileManager.default.fileExists(atPath: argumentFile.path), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard FileManager.default.fileExists(atPath: argumentFile.path) else {
            await controller.stop(workspaceID: grant.id)
            Issue.record("Timed out after 5 seconds waiting for the OpenVSCode test process to publish editor-args")
            return
        }
        let arguments = try String(contentsOf: argumentFile, encoding: .utf8)
        let argumentLines = arguments.split(separator: "\n").map(String.init)
        #expect(argumentLines.contains("--connection-token-file"))
        #expect(!argumentLines.contains("--connection-token"))
        #expect(!arguments.contains(session.token))
        let tokenFile = root.appendingPathComponent("state/editor/connection-token")
        let mode = try #require(
            FileManager.default.attributesOfItem(atPath: tokenFile.path)[.posixPermissions] as? NSNumber
        )
        #expect(mode.intValue & 0o777 == 0o600)
        await controller.stop(workspaceID: grant.id)
        #expect(await controller.statuses().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: tokenFile.path))
    }

    @Test("workspace editor shutdown owns a process even while startup is awaiting readiness")
    func openVSCodeStartupShutdownRace() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let executable = root.appendingPathComponent("fake-openvscode")
        try Data("""
        #!/bin/sh -e
        printf '%s' "$$" > editor-pid.tmp
        /bin/mv editor-pid.tmp editor-pid
        exec /bin/sleep 30
        """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let grant = WorkspaceGrant(
            id: WorkspaceID(rawValue: "race-editor"),
            profileID: ProfileID(),
            root: root,
            permissions: [.editor]
        )
        let controller = OpenVSCodeServerController(startupProbeDelay: .seconds(1))
        try await controller.configure(.init(executable: executable, stateRoot: root.appendingPathComponent("state")))
        let start = Task { try await controller.start(workspace: grant) }
        let pidFile = root.appendingPathComponent("editor-pid")
        let clock = ContinuousClock()
        let pidDeadline = clock.now.advanced(by: .seconds(5))
        while !FileManager.default.fileExists(atPath: pidFile.path), clock.now < pidDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard FileManager.default.fileExists(atPath: pidFile.path) else {
            start.cancel()
            await controller.stopAll()
            _ = try? await start.value
            Issue.record("Timed out after 5 seconds waiting for the OpenVSCode test process to publish editor-pid")
            return
        }
        let pid = pid_t(try #require(Int32(String(contentsOf: pidFile, encoding: .utf8))))
        await controller.stopAll()
        await #expect(throws: (any Error).self) { try await start.value }
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }

    @Test("workspace revocation blocks editor restart after terminating the owned process")
    func openVSCodeRevocationGate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let executable = root.appendingPathComponent("fake-openvscode")
        try Data("#!/bin/sh\nsleep 30\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let grant = WorkspaceGrant(
            id: WorkspaceID(rawValue: "revoked-editor"),
            profileID: ProfileID(),
            root: root,
            permissions: [.editor]
        )
        let controller = OpenVSCodeServerController()
        try await controller.configure(.init(executable: executable, stateRoot: root.appendingPathComponent("state")))
        _ = try await controller.start(workspace: grant)
        await controller.beginWorkspaceRevocation(grant.id)
        #expect(await controller.statuses().isEmpty)
        await #expect(throws: WorkspaceError.permissionDenied) {
            try await controller.start(workspace: grant)
        }
    }

    @Test("terminal shutdown terminates the tracked command tree")
    func terminalShutdownTerminatesTree() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let workspaces = WorkspaceService()
        let id = WorkspaceID(rawValue: "terminal-shutdown")
        try await workspaces.register(.init(
            id: id,
            profileID: ProfileID(),
            root: root,
            permissions: [.terminal]
        ))
        let terminal = WorkspaceTerminalService(
            workspaces: workspaces,
            policy: .init(allowedExecutables: ["sh"], maximumRuntime: .seconds(30))
        )
        let run = Task {
            try await terminal.run(
                workspaceID: id,
                executable: "sh",
                arguments: ["-c", "sleep 30 & child=$!; printf '%s' \"$child\" > child-pid; wait"]
            )
        }
        let pidFile = root.appendingPathComponent("child-pid")
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: pidFile.path) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let childPID = pid_t(try #require(Int32(String(contentsOf: pidFile, encoding: .utf8))))
        await terminal.shutdownAll()
        await #expect(throws: (any Error).self) { try await run.value }
        #expect(kill(childPID, 0) == -1 && errno == ESRCH)
    }

    @Test("workspace revocation terminates and permanently gates terminal commands")
    func terminalWorkspaceRevocation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let workspaces = WorkspaceService()
        let id = WorkspaceID(rawValue: "terminal-revoke")
        try await workspaces.register(.init(
            id: id,
            profileID: ProfileID(),
            root: root,
            permissions: [.terminal]
        ))
        let terminal = WorkspaceTerminalService(
            workspaces: workspaces,
            policy: .init(allowedExecutables: ["sh"], maximumRuntime: .seconds(30))
        )
        let run = Task {
            try await terminal.run(
                workspaceID: id,
                executable: "sh",
                arguments: ["-c", "sleep 30 & child=$!; printf '%s' \"$child\" > revoke-child-pid; wait"]
            )
        }
        let pidFile = root.appendingPathComponent("revoke-child-pid")
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: pidFile.path) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let childPID = pid_t(try #require(Int32(String(contentsOf: pidFile, encoding: .utf8))))
        await terminal.beginWorkspaceRevocation(id)
        await #expect(throws: (any Error).self) { try await run.value }
        #expect(kill(childPID, 0) == -1 && errno == ESRCH)
        await #expect(throws: (any Error).self) {
            try await terminal.run(workspaceID: id, executable: "sh", arguments: ["-c", "true"])
        }
    }
}

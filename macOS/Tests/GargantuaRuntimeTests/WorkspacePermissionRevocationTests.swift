import Darwin
import Foundation
import GargantuaCore
import GargantuaWorkspace
import Testing
@testable import GargantuaRuntime

@Suite("Workspace permission revocation")
struct WorkspacePermissionRevocationTests {
    private enum HarnessError: Error {
        case processDidNotStart(URL)
        case editorGateDidNotEngage
    }

    @Test("workspace registration and profile deletion never leave an orphaned grant")
    func registrationDeletionRace() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let roots = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: support)
            try? FileManager.default.removeItem(at: roots)
        }
        try FileManager.default.createDirectory(at: roots, withIntermediateDirectories: true)
        let runtime = try await GargantuaRuntime.open(at: support)

        for index in 0..<24 {
            let root = roots.appendingPathComponent("workspace-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let profile = try await runtime.createProfile(name: "Registration race \(index)")
            let registration = Task { () -> Bool in
                do {
                    _ = try await runtime.registerUserSelectedWorkspace(
                        profileID: profile.id,
                        root: root,
                        permissions: .readOnly
                    )
                    return true
                } catch {
                    return false
                }
            }
            let deletion = Task { () -> Bool in
                do {
                    try await runtime.deleteProfile(profile.id)
                    return true
                } catch {
                    return false
                }
            }
            let (registered, deleted) = await (registration.value, deletion.value)
            #expect(registered || deleted)
            let profileStillExists = await runtime.core.profile(id: profile.id) != nil
            let grants = await runtime.workspaceGrants(profileID: profile.id)
            let persistedGrants = try WorkspaceGrantStore(
                fileURL: support.appendingPathComponent("Workspaces/grants.json")
            ).load().filter { $0.profileID == profile.id }
            #expect(profileStillExists || grants.isEmpty)
            #expect(profileStillExists || persistedGrants.isEmpty)
            if deleted {
                #expect(!profileStillExists)
                #expect(grants.isEmpty)
                #expect(persistedGrants.isEmpty)
            } else if profileStillExists {
                try await runtime.deleteProfile(profile.id)
            }
        }
    }

    @Test("permission reduction gates racing starts, drains processes, and re-grant reopens the services")
    func reductionDrainsAndGatesProcesses() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: support)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let editorExecutable = root.appendingPathComponent("fake-openvscode")
        try writeEditorExecutable(editorExecutable, ignoringTermination: true)
        let runtime = try await GargantuaRuntime.open(at: support)
        let profile = try await runtime.createProfile(name: "Permission reduction")
        let grant = try await runtime.registerUserSelectedWorkspace(
            profileID: profile.id,
            root: root,
            permissions: [.terminal, .editor]
        )
        try await runtime.configureWorkspaceEditor(executable: editorExecutable)

        let terminalRun = Task {
            try await runtime.runWorkspaceTerminal(
                workspaceID: grant.id,
                executable: "python3",
                arguments: [
                    "-c",
                    "import os,signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); "
                        + "open('terminal-pid','w').write(str(os.getpid())); time.sleep(30)",
                ]
            )
        }
        let terminalPID = try await waitForPID(at: root.appendingPathComponent("terminal-pid"))
        _ = try await runtime.startWorkspaceEditor(workspaceID: grant.id)
        let editorPID = try await waitForPID(at: root.appendingPathComponent("editor-pid"))

        let reduction = Task {
            try await runtime.updateWorkspaceGrant(id: grant.id, permissions: .readOnly)
        }
        try await waitForEditorGate(runtime: runtime, profileID: profile.id)
        // The terminal and editor ignore SIGTERM, leaving the update in its drain phase while these
        // attempts exercise the service gates with the still-live, pre-update grant.
        try await Task.sleep(for: .milliseconds(25))
        await #expect(throws: (any Error).self) {
            try await runtime.runWorkspaceTerminal(
                workspaceID: grant.id,
                executable: "python3",
                arguments: ["-c", "raise SystemExit(0)"]
            )
        }
        await #expect(throws: GargantuaRuntimeError.self) {
            try await runtime.startWorkspaceEditor(workspaceID: grant.id)
        }
        // Service-level gates also reject a stale grant object held before the Runtime mutation.
        await #expect(throws: WorkspaceError.permissionDenied) {
            try await runtime.workspaceEditor.start(workspace: grant)
        }

        let reduced = try await reduction.value
        #expect(reduced.permissions == .readOnly)
        await #expect(throws: (any Error).self) { try await terminalRun.value }
        #expect(kill(terminalPID, 0) == -1 && errno == ESRCH)
        #expect(kill(editorPID, 0) == -1 && errno == ESRCH)
        #expect(await runtime.workspaceEditorStatuses(profileID: profile.id).isEmpty)

        // Successful revocation retains both gates. A durable re-grant is what releases them.
        try writeEditorExecutable(editorExecutable, ignoringTermination: false)
        let restored = try await runtime.updateWorkspaceGrant(
            id: grant.id,
            permissions: [.terminal, .editor]
        )
        #expect(restored.permissions.contains(.terminal))
        #expect(restored.permissions.contains(.editor))
        let quickTerminal = try await runtime.runWorkspaceTerminal(
            workspaceID: grant.id,
            executable: "python3",
            arguments: ["-c", "print('restored')"]
        )
        #expect(quickTerminal.exitCode == 0)
        #expect(String(decoding: quickTerminal.standardOutput, as: UTF8.self).contains("restored"))
        _ = try await runtime.startWorkspaceEditor(workspaceID: grant.id)
        await runtime.stopWorkspaceEditor(workspaceID: grant.id)
        await runtime.shutdownWorkspaceServices()
    }

    @Test("failed persistence restores the old grant and releases only transaction-owned gates")
    func persistenceFailureRollsBackGates() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: support)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let editorExecutable = root.appendingPathComponent("fake-openvscode")
        try writeEditorExecutable(editorExecutable, ignoringTermination: false)
        let runtime = try await GargantuaRuntime.open(at: support)
        let profile = try await runtime.createProfile(name: "Permission rollback")
        let grant = try await runtime.registerUserSelectedWorkspace(
            profileID: profile.id,
            root: root,
            permissions: [.terminal, .editor]
        )
        try await runtime.configureWorkspaceEditor(executable: editorExecutable)
        _ = try await runtime.startWorkspaceEditor(workspaceID: grant.id)

        // Replacing the owner-only grant file with a directory produces a deterministic atomic-save
        // failure after process drain, without introducing an injectable production-only store.
        let grantFile = support.appendingPathComponent("Workspaces/grants.json")
        try FileManager.default.removeItem(at: grantFile)
        try FileManager.default.createDirectory(at: grantFile, withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) {
            try await runtime.updateWorkspaceGrant(id: grant.id, permissions: .readOnly)
        }

        let restored = try #require(await runtime.workspaces.grant(grant.id))
        #expect(restored.permissions.contains(.terminal))
        #expect(restored.permissions.contains(.editor))
        let terminal = try await runtime.runWorkspaceTerminal(
            workspaceID: grant.id,
            executable: "python3",
            arguments: ["-c", "print('rollback-restored')"]
        )
        #expect(terminal.exitCode == 0)
        _ = try await runtime.startWorkspaceEditor(workspaceID: grant.id)
        await runtime.stopWorkspaceEditor(workspaceID: grant.id)
        await runtime.shutdownWorkspaceServices()
    }

    @Test("metadata updates retain the original directory identity after pathname replacement")
    func metadataUpdateRetainsAuthority() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let original = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: support)
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: original)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("original".utf8).write(to: root.appendingPathComponent("identity.txt"))
        let runtime = try await GargantuaRuntime.open(at: support)
        let profile = try await runtime.createProfile(name: "Metadata identity")
        let grant = try await runtime.registerUserSelectedWorkspace(
            profileID: profile.id,
            root: root,
            permissions: [.read]
        )
        #expect(grant.rootDeviceID != nil)
        #expect(grant.rootInodeID != nil)

        try replaceWorkspacePath(root, movingOriginalTo: original)
        let updated = try await runtime.updateWorkspaceGrant(
            id: grant.id,
            permissions: [.read, .write],
            displayName: "Still original"
        )
        #expect(updated.rootDeviceID == grant.rootDeviceID)
        #expect(updated.rootInodeID == grant.rootInodeID)
        let data = try await runtime.workspaces.read(grant.id, relativePath: "identity.txt")
        #expect(String(decoding: data, as: UTF8.self) == "original")
        await #expect(throws: (any Error).self) {
            try await runtime.workspaces.read(grant.id, relativePath: "replacement.txt")
        }
        try await runtime.workspaces.write(
            grant.id,
            relativePath: "written.txt",
            data: Data("anchored".utf8)
        )
        #expect(try String(contentsOf: original.appendingPathComponent("written.txt"), encoding: .utf8) == "anchored")
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("written.txt").path))
    }

    @Test("failed revoke persistence restores the exact original directory descriptor")
    func revokePersistenceFailureRetainsAuthority() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let original = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: support)
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: original)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("original".utf8).write(to: root.appendingPathComponent("identity.txt"))
        let runtime = try await GargantuaRuntime.open(at: support)
        let profile = try await runtime.createProfile(name: "Revoke identity")
        let grant = try await runtime.registerUserSelectedWorkspace(
            profileID: profile.id,
            root: root,
            permissions: [.read]
        )
        try replaceWorkspacePath(root, movingOriginalTo: original)

        let grantFile = support.appendingPathComponent("Workspaces/grants.json")
        try FileManager.default.removeItem(at: grantFile)
        try FileManager.default.createDirectory(at: grantFile, withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) {
            try await runtime.revokeWorkspace(grant.id)
        }

        let restored = try #require(await runtime.workspaces.grant(grant.id))
        #expect(restored.rootDeviceID == grant.rootDeviceID)
        #expect(restored.rootInodeID == grant.rootInodeID)
        #expect(await runtime.workspaces.isAvailable(grant.id))
        let data = try await runtime.workspaces.read(grant.id, relativePath: "identity.txt")
        #expect(String(decoding: data, as: UTF8.self) == "original")
        await #expect(throws: (any Error).self) {
            try await runtime.workspaces.read(grant.id, relativePath: "replacement.txt")
        }
    }

    @Test("legacy path-only grants are enriched once and reject replacement on a later restart")
    func persistentRootIdentityRejectsReplacement() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let original = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: support)
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: original)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("original".utf8).write(to: root.appendingPathComponent("identity.txt"))
        let profileID: ProfileID
        do {
            let first = try await GargantuaRuntime.open(at: support)
            profileID = try await first.createProfile(name: "Persistent identity").id
        }
        let grantID = WorkspaceID(rawValue: "legacy-path-only")
        let store = WorkspaceGrantStore(fileURL: support.appendingPathComponent("Workspaces/grants.json"))
        try store.save([WorkspaceGrant(
            id: grantID,
            profileID: profileID,
            root: root,
            permissions: [.read],
            bookmarkData: nil
        )])

        let persistentDeviceID: UInt64
        let persistentInodeID: UInt64
        do {
            let second = try await GargantuaRuntime.open(at: support)
            let enriched = try #require(await second.workspaces.grant(grantID))
            persistentDeviceID = try #require(enriched.rootDeviceID)
            persistentInodeID = try #require(enriched.rootInodeID)
            let persisted = try #require(try store.load().first { $0.id == grantID })
            #expect(persisted.rootDeviceID == persistentDeviceID)
            #expect(persisted.rootInodeID == persistentInodeID)
        }

        try replaceWorkspacePath(root, movingOriginalTo: original)
        let third = try await GargantuaRuntime.open(at: support)
        let stale = try #require(await third.workspaces.grant(grantID))
        #expect(stale.rootDeviceID == persistentDeviceID)
        #expect(stale.rootInodeID == persistentInodeID)
        #expect(await third.workspaces.isAvailable(grantID) == false)
        await #expect(throws: WorkspaceError.staleSecurityScopedBookmark) {
            try await third.workspaces.read(grantID, relativePath: "replacement.txt")
        }
    }

    @Test("failed legacy restore requires explicit reselection even if the pathname later reappears")
    func missingLegacyRootPersistsReselectionMarker() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: support)
            try? FileManager.default.removeItem(at: root)
        }
        let profileID: ProfileID
        do {
            let first = try await GargantuaRuntime.open(at: support)
            profileID = try await first.createProfile(name: "Missing legacy root").id
        }
        let grantID = WorkspaceID(rawValue: "missing-legacy-path")
        let store = WorkspaceGrantStore(fileURL: support.appendingPathComponent("Workspaces/grants.json"))
        try store.save([WorkspaceGrant(
            id: grantID,
            profileID: profileID,
            root: root,
            permissions: [.read],
            bookmarkData: nil
        )])
        // Simulate the pre-marker on-disk schema rather than merely encoding the new default false.
        let legacyData = try Data(contentsOf: store.fileURL)
        var legacyPayload = try #require(JSONSerialization.jsonObject(with: legacyData) as? [[String: Any]])
        legacyPayload[0].removeValue(forKey: "requiresReselection")
        try JSONSerialization.data(withJSONObject: legacyPayload, options: [.sortedKeys])
            .write(to: store.fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.fileURL.path)

        do {
            let second = try await GargantuaRuntime.open(at: support)
            let unavailable = try #require(await second.workspaces.grant(grantID))
            #expect(unavailable.requiresReselection)
            #expect(await second.workspaces.isAvailable(grantID) == false)
            let persisted = try #require(try store.load().first { $0.id == grantID })
            #expect(persisted.requiresReselection)
        }

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("replacement".utf8).write(to: root.appendingPathComponent("replacement.txt"))
        let third = try await GargantuaRuntime.open(at: support)
        let stillUnavailable = try #require(await third.workspaces.grant(grantID))
        #expect(stillUnavailable.requiresReselection)
        #expect(await third.workspaces.isAvailable(grantID) == false)
        await #expect(throws: WorkspaceError.staleSecurityScopedBookmark) {
            try await third.workspaces.read(grantID, relativePath: "replacement.txt")
        }

        try await third.revokeWorkspace(grantID)
        let reselected = try await third.registerUserSelectedWorkspace(
            profileID: profileID,
            root: root,
            permissions: [.read]
        )
        #expect(reselected.id != grantID)
        #expect(!reselected.requiresReselection)
        #expect(await third.workspaces.isAvailable(reselected.id))
        let data = try await third.workspaces.read(reselected.id, relativePath: "replacement.txt")
        #expect(String(decoding: data, as: UTF8.self) == "replacement")
    }

    private func replaceWorkspacePath(_ root: URL, movingOriginalTo original: URL) throws {
        try FileManager.default.moveItem(at: root, to: original)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("replacement".utf8).write(to: root.appendingPathComponent("replacement.txt"))
    }

    private func writeEditorExecutable(_ url: URL, ignoringTermination: Bool) throws {
        let signalSetup = ignoringTermination
            ? "signal.signal(signal.SIGTERM, signal.SIG_IGN)"
            : "# Use Python's default SIGTERM behavior."
        let source = """
        #!/usr/bin/env python3
        import os
        import signal
        import time
        \(signalSetup)
        with open("editor-pid", "w") as output:
            output.write(str(os.getpid()))
            output.flush()
            os.fsync(output.fileno())
        time.sleep(30)
        """
        try Data(source.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private func waitForPID(at url: URL) async throws -> pid_t {
        for _ in 0..<400 {
            if let text = try? String(contentsOf: url, encoding: .utf8),
               let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return pid
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw HarnessError.processDidNotStart(url)
    }

    private func waitForEditorGate(runtime: GargantuaRuntime, profileID: ProfileID) async throws {
        for _ in 0..<400 {
            if await runtime.workspaceEditorStatuses(profileID: profileID).isEmpty { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw HarnessError.editorGateDidNotEngage
    }
}

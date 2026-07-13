import Foundation
import GargantuaCore
import GargantuaWorkspace

extension GargantuaRuntime {
    /// Registers a root returned by an explicit user selection UI (for example NSOpenPanel).
    /// Remote pages never receive this API; automation has a separate principal-gated command.
    @discardableResult
    public func registerUserSelectedWorkspace(
        profileID: ProfileID,
        root: URL,
        permissions: WorkspacePermission,
        displayName: String? = nil,
        securityScopedBookmarkData: Data? = nil
    ) async throws -> WorkspaceGrant {
        try ensureProfileIsActive(profileID)
        let workspaceID = WorkspaceID(rawValue: "workspace-\(UUID().uuidString.lowercased())")
        guard workspaceGrantMutations.isEmpty else {
            throw GargantuaRuntimeError.unavailable("Another workspace grant mutation is in progress")
        }
        workspaceGrantMutations[workspaceID] = profileID
        defer { workspaceGrantMutations.removeValue(forKey: workspaceID) }
        guard await core.profile(id: profileID) != nil else { throw BrowserCoreError.missingProfile(profileID) }
        try ensureProfileIsActive(profileID)
        let bookmark: Data?
        if let securityScopedBookmarkData {
            bookmark = securityScopedBookmarkData
        } else {
            bookmark = try? root.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        }
        let proposedGrant = WorkspaceGrant(
            id: workspaceID,
            profileID: profileID,
            root: root,
            permissions: permissions,
            bookmarkData: bookmark,
            displayName: displayName
        )
        let grant = try await workspaces.register(proposedGrant)
        do {
            try ensureProfileIsActive(profileID)
            let grants = await workspaces.grants()
            try ensureProfileIsActive(profileID)
            try workspaceGrantStore.save(grants)
        } catch {
            _ = await workspaces.revoke(grant.id)
            throw error
        }
        return grant
    }

    public func workspaceGrants(profileID: ProfileID? = nil) async -> [WorkspaceGrant] {
        await workspaces.grants(profileID: profileID)
    }

    @discardableResult
    public func updateWorkspaceGrant(
        id: WorkspaceID,
        permissions: WorkspacePermission,
        displayName: String? = nil
    ) async throws -> WorkspaceGrant {
        guard workspaceGrantMutations.isEmpty else {
            throw GargantuaRuntimeError.unavailable("Another workspace grant mutation is in progress")
        }
        workspaceGrantMutations[id] = ProfileID()
        defer { workspaceGrantMutations.removeValue(forKey: id) }
        guard let existing = await workspaces.grant(id) else { throw WorkspaceError.unknownWorkspace }
        workspaceGrantMutations[id] = existing.profileID
        try ensureProfileIsActive(existing.profileID)

        let revokesTerminal = existing.permissions.contains(.terminal) && !permissions.contains(.terminal)
        let revokesEditor = existing.permissions.contains(.editor) && !permissions.contains(.editor)
        let grantsTerminal = !existing.permissions.contains(.terminal) && permissions.contains(.terminal)
        let grantsEditor = !existing.permissions.contains(.editor) && permissions.contains(.editor)

        // Install both service gates concurrently. Any launch that linearized just before a gate is
        // treated as an existing process and drained before the permission update is persisted.
        async let ownsTerminalGate: Bool = revokesTerminal
            ? workspaceTerminal.beginWorkspaceRevocation(id)
            : false
        async let ownsEditorGate: Bool = revokesEditor
            ? workspaceEditor.beginWorkspaceRevocation(id)
            : false
        let gateOwnership = await (terminal: ownsTerminalGate, editor: ownsEditorGate)

        let updated: WorkspaceGrant
        do {
            updated = try await workspaces.updateMetadata(
                id,
                permissions: permissions,
                displayName: displayName ?? existing.displayName
            )
            try workspaceGrantStore.save(await workspaces.grants())
        } catch {
            _ = try? await workspaces.updateMetadata(
                id,
                permissions: existing.permissions,
                displayName: existing.displayName
            )
            if gateOwnership.terminal { await workspaceTerminal.cancelWorkspaceRevocation(id) }
            if gateOwnership.editor { await workspaceEditor.cancelWorkspaceRevocation(id) }
            throw error
        }

        // A successful reduction retains its gate so callers holding an old WorkspaceGrant cannot
        // restart a host. Re-granting that capability removes the retained gate only after durable
        // persistence succeeds.
        if grantsTerminal { await workspaceTerminal.cancelWorkspaceRevocation(id) }
        if grantsEditor { await workspaceEditor.cancelWorkspaceRevocation(id) }
        return updated
    }

    public func revokeWorkspace(_ id: WorkspaceID) async throws {
        guard workspaceGrantMutations.isEmpty else {
            throw GargantuaRuntimeError.unavailable("Another workspace grant mutation is in progress")
        }
        workspaceGrantMutations[id] = ProfileID()
        defer { workspaceGrantMutations.removeValue(forKey: id) }
        guard let existing = await workspaces.grant(id) else { throw WorkspaceError.unknownWorkspace }
        workspaceGrantMutations[id] = existing.profileID
        try ensureProfileIsActive(existing.profileID)
        async let ownsTerminalGate = workspaceTerminal.beginWorkspaceRevocation(id)
        async let ownsEditorGate = workspaceEditor.beginWorkspaceRevocation(id)
        let gateOwnership = await (terminal: ownsTerminalGate, editor: ownsEditorGate)
        let revocation: WorkspaceService.RevocationToken
        do {
            revocation = try await workspaces.beginRevocation(id)
        } catch {
            if gateOwnership.terminal { await workspaceTerminal.cancelWorkspaceRevocation(id) }
            if gateOwnership.editor { await workspaceEditor.cancelWorkspaceRevocation(id) }
            throw error
        }
        do {
            try workspaceGrantStore.save(await workspaces.grants())
        } catch {
            let restored = await workspaces.rollbackRevocation(revocation)
            if gateOwnership.terminal { await workspaceTerminal.cancelWorkspaceRevocation(id) }
            if gateOwnership.editor { await workspaceEditor.cancelWorkspaceRevocation(id) }
            guard restored else {
                throw GargantuaRuntimeError.unavailable(
                    "Workspace revoke persistence failed and the original descriptor authority could not be restored"
                )
            }
            throw error
        }
        guard await workspaces.commitRevocation(revocation) else {
            throw GargantuaRuntimeError.unavailable("Workspace revocation transaction was lost after persistence")
        }
    }

    /// Explicit host configuration; Gargantua never downloads or locates an editor executable.
    public func configureWorkspaceEditor(
        executable: URL,
        expectedSHA256: String? = nil
    ) async throws {
        try await workspaceEditor.configure(.init(
            executable: executable,
            stateRoot: applicationSupportRoot.appendingPathComponent("WorkspaceEditor", isDirectory: true),
            expectedSHA256: expectedSHA256
        ))
    }

    /// Returns a sensitive endpoint only to the native UI/runtime caller. Automation uses the
    /// opaque status API below and cannot obtain the connection token.
    public func startWorkspaceEditor(workspaceID: WorkspaceID) async throws -> OpenVSCodeServerSession {
        try ensureWorkspaceGrantIsStable(workspaceID)
        guard let grant = await workspaces.grant(workspaceID) else { throw WorkspaceError.unknownWorkspace }
        try ensureWorkspaceGrantIsStable(workspaceID)
        try ensureProfileIsActive(grant.profileID)
        return try await workspaceEditor.start(workspace: grant)
    }

    public func runWorkspaceTerminal(
        workspaceID: WorkspaceID,
        executable: String,
        arguments: [String] = [],
        relativeDirectory: String = ""
    ) async throws -> TerminalResult {
        try ensureWorkspaceGrantIsStable(workspaceID)
        guard let grant = await workspaces.grant(workspaceID) else { throw WorkspaceError.unknownWorkspace }
        try ensureWorkspaceGrantIsStable(workspaceID)
        try ensureProfileIsActive(grant.profileID)
        return try await workspaceTerminal.run(
            workspaceID: workspaceID,
            executable: executable,
            arguments: arguments,
            relativeDirectory: relativeDirectory
        )
    }

    public func stopWorkspaceEditor(workspaceID: WorkspaceID) async {
        await workspaceEditor.stop(workspaceID: workspaceID)
    }

    public func workspaceEditorStatuses(profileID: ProfileID? = nil) async -> [OpenVSCodeServerStatus] {
        await workspaceEditor.statuses(profileID: profileID)
    }

    public func shutdownWorkspaceServices() async {
        await workspaceEditor.stopAll()
        await workspaceTerminal.shutdownAll()
    }
}

import Darwin
import Foundation
import GargantuaCore

public struct TerminalPolicy: Sendable {
    public var allowedExecutables: Set<String>
    public var maximumOutputBytes: Int
    public var maximumRuntime: Duration
    public var maximumArguments: Int

    public init(
        allowedExecutables: Set<String> = ["git", "rg", "swift", "npm", "node", "python3", "make"],
        maximumOutputBytes: Int = 4 * 1_024 * 1_024,
        maximumRuntime: Duration = .seconds(60),
        maximumArguments: Int = 256
    ) {
        self.allowedExecutables = allowedExecutables
        self.maximumOutputBytes = maximumOutputBytes
        self.maximumRuntime = maximumRuntime
        self.maximumArguments = maximumArguments
    }
}

public struct TerminalResult: Codable, Sendable {
    public var exitCode: Int32
    public var standardOutput: Data
    public var standardError: Data
}

public actor WorkspaceTerminalService {
    private struct ManagedProcess {
        let process: Process
        let workspaceID: WorkspaceID
        let profileID: ProfileID
        var knownDescendants: Set<OwnedProcessTerminator.Identity>
    }

    private let workspaces: WorkspaceService
    private let policy: TerminalPolicy
    private var activeProcesses: [UUID: ManagedProcess] = [:]
    private var isShuttingDown = false
    private var revokingWorkspaceIDs: Set<WorkspaceID> = []
    private var deletingProfileIDs: Set<ProfileID> = []

    public init(workspaces: WorkspaceService, policy: TerminalPolicy = .init()) {
        self.workspaces = workspaces
        self.policy = policy
    }

    public func run(
        workspaceID: WorkspaceID,
        executable: String,
        arguments: [String] = [],
        relativeDirectory: String = ""
    ) async throws -> TerminalResult {
        guard !isShuttingDown, !revokingWorkspaceIDs.contains(workspaceID) else {
            throw WorkspaceError.processFailed(SIGTERM, "terminal service is shutting down")
        }
        guard policy.allowedExecutables.contains(executable), !executable.contains("/"),
              arguments.count <= policy.maximumArguments,
              arguments.allSatisfy({ !$0.contains("\0") })
        else {
            throw WorkspaceError.executableDenied
        }
        guard let grant = await workspaces.grant(workspaceID) else { throw WorkspaceError.unknownWorkspace }
        guard grant.permissions.contains(.terminal) else { throw WorkspaceError.permissionDenied }
        guard !deletingProfileIDs.contains(grant.profileID) else { throw WorkspaceError.permissionDenied }
        let workingDirectory = try await workspaces.resolvedDirectory(
            workspaceID,
            relativePath: relativeDirectory,
            requires: .terminal
        )

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [executable] + arguments
        process.currentDirectoryURL = workingDirectory
        process.environment = [
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": grant.root.path,
            "LANG": "en_US.UTF-8",
        ]
        let temporaryRoot = FileManager.default.temporaryDirectory.appendingPathComponent("gargantua-terminal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: temporaryRoot.path)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }
        let outputURL = temporaryRoot.appendingPathComponent("stdout")
        let errorURL = temporaryRoot.appendingPathComponent("stderr")
        _ = FileManager.default.createFile(atPath: outputURL.path, contents: nil)
        _ = FileManager.default.createFile(atPath: errorURL.path, contents: nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: outputURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: errorURL.path)
        let outputHandle = try FileHandle(forWritingTo: outputURL)
        let errorHandle = try FileHandle(forWritingTo: errorURL)
        defer {
            try? outputHandle.close()
            try? errorHandle.close()
        }
        process.standardOutput = outputHandle
        process.standardError = errorHandle
        guard let currentGrant = await workspaces.grant(workspaceID),
              currentGrant.profileID == grant.profileID,
              currentGrant.permissions.contains(.terminal),
              !isShuttingDown,
              !revokingWorkspaceIDs.contains(workspaceID),
              !deletingProfileIDs.contains(grant.profileID),
              !Task.isCancelled else { throw CancellationError() }
        try process.run()
        let operationID = UUID()
        var knownDescendants = OwnedProcessTerminator.descendants(of: process.processIdentifier)
        activeProcesses[operationID] = ManagedProcess(
            process: process,
            workspaceID: workspaceID,
            profileID: grant.profileID,
            knownDescendants: knownDescendants
        )
        defer { activeProcesses.removeValue(forKey: operationID) }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: policy.maximumRuntime)
        while process.isRunning {
            if isShuttingDown || revokingWorkspaceIDs.contains(workspaceID)
                || deletingProfileIDs.contains(grant.profileID) || Task.isCancelled {
                await OwnedProcessTerminator.terminate(process, knownDescendants: knownDescendants)
                throw CancellationError()
            }
            knownDescendants.formUnion(OwnedProcessTerminator.descendants(of: process.processIdentifier))
            activeProcesses[operationID]?.knownDescendants = knownDescendants
            let outputSize = (try? FileManager.default.attributesOfItem(atPath: outputURL.path)[.size] as? NSNumber)?.intValue ?? 0
            let errorSize = (try? FileManager.default.attributesOfItem(atPath: errorURL.path)[.size] as? NSNumber)?.intValue ?? 0
            if outputSize + errorSize > policy.maximumOutputBytes {
                await OwnedProcessTerminator.terminate(process, knownDescendants: knownDescendants)
                throw WorkspaceError.payloadTooLarge
            }
            if clock.now >= deadline {
                await OwnedProcessTerminator.terminate(process, knownDescendants: knownDescendants)
                throw WorkspaceError.processFailed(SIGTERM, "command exceeded the configured runtime limit")
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        await OwnedProcessTerminator.terminate(knownDescendants)
        if isShuttingDown || revokingWorkspaceIDs.contains(workspaceID)
            || deletingProfileIDs.contains(grant.profileID) || Task.isCancelled {
            throw CancellationError()
        }
        try outputHandle.synchronize()
        try errorHandle.synchronize()
        let stdout = try Data(contentsOf: outputURL)
        let stderr = try Data(contentsOf: errorURL)
        guard stdout.count + stderr.count <= policy.maximumOutputBytes else { throw WorkspaceError.payloadTooLarge }
        return TerminalResult(exitCode: process.terminationStatus, standardOutput: stdout, standardError: stderr)
    }

    public func shutdownAll() async {
        isShuttingDown = true
        let processes = Array(activeProcesses.values)
        activeProcesses.removeAll()
        for managed in processes {
            await OwnedProcessTerminator.terminate(
                managed.process,
                knownDescendants: managed.knownDescendants
            )
        }
    }

    /// Returns whether this call installed the gate. Callers that roll back a larger transaction
    /// must only remove a gate they own; an earlier successful permission revocation may already
    /// be keeping stale grant objects from starting new commands.
    @discardableResult
    public func beginWorkspaceRevocation(_ workspaceID: WorkspaceID) async -> Bool {
        let ownsGate = revokingWorkspaceIDs.insert(workspaceID).inserted
        await terminateProcesses { $0.workspaceID == workspaceID }
        return ownsGate
    }

    public func cancelWorkspaceRevocation(_ workspaceID: WorkspaceID) {
        revokingWorkspaceIDs.remove(workspaceID)
    }

    public func beginProfileDeletion(_ profileID: ProfileID) async {
        deletingProfileIDs.insert(profileID)
        await terminateProcesses { $0.profileID == profileID }
    }

    public func finishProfileDeletion(_ profileID: ProfileID, succeeded: Bool) {
        if !succeeded { deletingProfileIDs.remove(profileID) }
    }

    private func terminateProcesses(where predicate: (ManagedProcess) -> Bool) async {
        let matches = activeProcesses.filter { predicate($0.value) }
        for (id, _) in matches { activeProcesses.removeValue(forKey: id) }
        for (_, managed) in matches {
            await OwnedProcessTerminator.terminate(
                managed.process,
                knownDescendants: managed.knownDescendants
            )
        }
    }
}

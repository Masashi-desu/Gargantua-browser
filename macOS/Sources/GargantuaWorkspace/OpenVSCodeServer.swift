import CryptoKit
import Darwin
import Foundation
import GargantuaCore

public struct OpenVSCodeServerConfiguration: Sendable, Equatable {
    public let executable: URL
    public let stateRoot: URL
    /// Lowercase SHA-256 hex. When present, execution is refused if the configured binary changes.
    public let expectedSHA256: String?

    public init(executable: URL, stateRoot: URL, expectedSHA256: String? = nil) {
        self.executable = executable
        self.stateRoot = stateRoot
        self.expectedSHA256 = expectedSHA256?.lowercased()
    }
}

/// UI-facing handle for an internal editor tab. Automation responses intentionally return only the
/// opaque session ID and never this endpoint or token.
public struct OpenVSCodeServerSession: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let endpoint: URL
    public let token: String
    public let workspaceID: WorkspaceID
    public let profileID: ProfileID
    public let processIdentifier: Int32
}

public struct OpenVSCodeServerStatus: Sendable, Equatable {
    public let sessionID: UUID
    public let workspaceID: WorkspaceID
    public let profileID: ProfileID
    public let isRunning: Bool
}

/// Owns one explicitly configured OpenVSCode Server child process per workspace. Nothing is
/// downloaded or discovered from PATH, and every instance binds to loopback with a random token.
public actor OpenVSCodeServerController {
    private struct ManagedSession {
        let process: Process
        let session: OpenVSCodeServerSession
        let tokenFile: URL
    }

    private var configuration: OpenVSCodeServerConfiguration?
    private var sessions: [WorkspaceID: ManagedSession] = [:]
    private var isShuttingDown = false
    private let startupProbeDelay: Duration
    private var stoppingWorkspaceIDs: Set<WorkspaceID> = []
    private var stoppingProfileIDs: Set<ProfileID> = []

    public init(
        configuration: OpenVSCodeServerConfiguration? = nil,
        startupProbeDelay: Duration = .milliseconds(75)
    ) {
        self.configuration = configuration
        self.startupProbeDelay = startupProbeDelay
    }

    public func configure(_ configuration: OpenVSCodeServerConfiguration) throws {
        guard !isShuttingDown else { throw WorkspaceError.editorNotConfigured }
        guard sessions.values.allSatisfy({ !$0.process.isRunning }) else {
            throw WorkspaceError.editorAlreadyRunning
        }
        self.configuration = configuration
    }

    public func configured() -> Bool { configuration != nil }

    public func start(workspace: WorkspaceGrant, preferredPort: UInt16? = nil) async throws -> OpenVSCodeServerSession {
        guard !isShuttingDown,
              !stoppingWorkspaceIDs.contains(workspace.id),
              !stoppingProfileIDs.contains(workspace.profileID) else {
            throw WorkspaceError.permissionDenied
        }
        guard workspace.permissions.contains(.editor) else { throw WorkspaceError.permissionDenied }
        guard let configuration else { throw WorkspaceError.editorNotConfigured }
        if let existing = sessions[workspace.id], existing.process.isRunning { return existing.session }
        sessions.removeValue(forKey: workspace.id)

        let executable = configuration.executable.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: executable.path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              FileManager.default.isExecutableFile(atPath: executable.path)
        else { throw WorkspaceError.editorNotConfigured }
        if let expected = configuration.expectedSHA256 {
            let digest = SHA256.hash(data: try Data(contentsOf: executable, options: .mappedIfSafe))
                .map { String(format: "%02x", $0) }
                .joined()
            guard digest == expected else { throw WorkspaceError.editorNotConfigured }
        }

        let stateDirectory = configuration.stateRoot.appendingPathComponent(workspace.id.rawValue, isDirectory: true)
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stateDirectory.path)
        let port = try preferredPort ?? Self.availableLoopbackPort()
        let token = Self.randomToken()
        let tokenFile = stateDirectory.appendingPathComponent("connection-token")
        try? FileManager.default.removeItem(at: tokenFile)
        try Data(token.utf8).write(to: tokenFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenFile.path)
        let process = Process()
        process.executableURL = executable
        process.arguments = [
            "--host", "127.0.0.1",
            "--port", String(port),
            "--connection-token-file", tokenFile.path,
            "--user-data-dir", stateDirectory.appendingPathComponent("user-data").path,
            "--extensions-dir", stateDirectory.appendingPathComponent("extensions").path,
            workspace.root.path,
        ]
        process.currentDirectoryURL = workspace.root
        process.environment = [
            "HOME": stateDirectory.path,
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG": "en_US.UTF-8",
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let sessionID = UUID()
        process.terminationHandler = { [weak self] _ in
            Task {
                await self?.processDidExit(
                    workspaceID: workspace.id,
                    sessionID: sessionID,
                    tokenFile: tokenFile
                )
            }
        }
        do { try process.run() }
        catch {
            try? FileManager.default.removeItem(at: tokenFile)
            throw error
        }
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = Int(port)
        components.path = "/"
        components.queryItems = [URLQueryItem(name: "tkn", value: token)]
        guard let endpoint = components.url else {
            await OwnedProcessTerminator.terminate(process)
            try? FileManager.default.removeItem(at: tokenFile)
            throw WorkspaceError.editorNotConfigured
        }
        let session = OpenVSCodeServerSession(
            id: sessionID,
            endpoint: endpoint,
            token: token,
            workspaceID: workspace.id,
            profileID: workspace.profileID,
            processIdentifier: process.processIdentifier
        )
        sessions[workspace.id] = ManagedSession(process: process, session: session, tokenFile: tokenFile)
        try await Task.sleep(for: startupProbeDelay)
        guard !isShuttingDown,
              !stoppingWorkspaceIDs.contains(workspace.id),
              !stoppingProfileIDs.contains(workspace.profileID),
              sessions[workspace.id]?.session.id == session.id,
              process.isRunning else {
            sessions.removeValue(forKey: workspace.id)
            await OwnedProcessTerminator.terminate(process)
            try? FileManager.default.removeItem(at: tokenFile)
            throw WorkspaceError.processFailed(process.terminationStatus, "OpenVSCode Server exited during startup")
        }
        return session
    }

    public func session(workspaceID: WorkspaceID) -> OpenVSCodeServerSession? {
        guard let managed = sessions[workspaceID], managed.process.isRunning else { return nil }
        return managed.session
    }

    public func statuses(profileID: ProfileID? = nil) -> [OpenVSCodeServerStatus] {
        sessions.values
            .filter { profileID == nil || $0.session.profileID == profileID }
            .map {
                OpenVSCodeServerStatus(
                    sessionID: $0.session.id,
                    workspaceID: $0.session.workspaceID,
                    profileID: $0.session.profileID,
                    isRunning: $0.process.isRunning
                )
            }
            .sorted { $0.workspaceID.rawValue < $1.workspaceID.rawValue }
    }

    public func stop(workspaceID: WorkspaceID) async {
        let ownsGate = stoppingWorkspaceIDs.insert(workspaceID).inserted
        defer { if ownsGate { stoppingWorkspaceIDs.remove(workspaceID) } }
        await removeAndTerminate(workspaceID: workspaceID)
    }

    public func stop(profileID: ProfileID) async {
        let ownsGate = stoppingProfileIDs.insert(profileID).inserted
        defer { if ownsGate { stoppingProfileIDs.remove(profileID) } }
        for workspaceID in sessions.values.filter({ $0.session.profileID == profileID }).map({ $0.session.workspaceID }) {
            await removeAndTerminate(workspaceID: workspaceID)
        }
    }

    /// Returns whether this call installed the gate. Transaction rollback must not clear a gate
    /// retained by an earlier successful permission revocation.
    @discardableResult
    public func beginWorkspaceRevocation(_ workspaceID: WorkspaceID) async -> Bool {
        let ownsGate = stoppingWorkspaceIDs.insert(workspaceID).inserted
        await removeAndTerminate(workspaceID: workspaceID)
        return ownsGate
    }

    public func cancelWorkspaceRevocation(_ workspaceID: WorkspaceID) {
        stoppingWorkspaceIDs.remove(workspaceID)
    }

    public func beginProfileDeletion(_ profileID: ProfileID) async {
        stoppingProfileIDs.insert(profileID)
        for workspaceID in sessions.values
            .filter({ $0.session.profileID == profileID })
            .map({ $0.session.workspaceID }) {
            await removeAndTerminate(workspaceID: workspaceID)
        }
    }

    public func finishProfileDeletion(_ profileID: ProfileID, succeeded: Bool) {
        if !succeeded { stoppingProfileIDs.remove(profileID) }
    }

    public func stopAll() async {
        isShuttingDown = true
        let managed = Array(sessions.values)
        sessions.removeAll()
        for item in managed {
            item.process.terminationHandler = nil
            await OwnedProcessTerminator.terminate(item.process)
            try? FileManager.default.removeItem(at: item.tokenFile)
        }
    }

    private nonisolated static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        var generator = SystemRandomNumberGenerator()
        for index in bytes.indices { bytes[index] = UInt8.random(in: .min ... .max, using: &generator) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func processDidExit(workspaceID: WorkspaceID, sessionID: UUID, tokenFile: URL) {
        guard sessions[workspaceID]?.session.id == sessionID else { return }
        sessions.removeValue(forKey: workspaceID)
        try? FileManager.default.removeItem(at: tokenFile)
    }

    private func removeAndTerminate(workspaceID: WorkspaceID) async {
        guard let managed = sessions.removeValue(forKey: workspaceID) else { return }
        managed.process.terminationHandler = nil
        await OwnedProcessTerminator.terminate(managed.process)
        try? FileManager.default.removeItem(at: managed.tokenFile)
    }

    private nonisolated static func availableLoopbackPort() throws -> UInt16 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EADDRNOTAVAIL) }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EADDRINUSE) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let queried = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(descriptor, $0, &length)
            }
        }
        guard queried == 0 else { throw POSIXError(.EADDRNOTAVAIL) }
        return UInt16(bigEndian: address.sin_port)
    }

}

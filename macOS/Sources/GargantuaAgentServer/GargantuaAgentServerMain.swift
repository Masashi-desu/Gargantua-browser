import Darwin
import Foundation
import GargantuaAutomation
import GargantuaRuntime

@main
enum GargantuaAgentServerMain {
    static func main() async {
        do {
            let options = Options(arguments: Array(CommandLine.arguments.dropFirst()))
            let root = try options.root ?? defaultRoot()
            let applicationRoot = try defaultApplicationRoot()
            guard canonical(root) != canonical(applicationRoot) else {
                throw AgentServerError.sharedApplicationRoot
            }
            let tokenURL = options.tokenFile ?? root.appendingPathComponent("automation-token")
            let mcpTokenURL = root.appendingPathComponent("automation-mcp-token")
            let discoveryURL = root.appendingPathComponent("automation.json")
            try ensureNoLiveGateway(at: discoveryURL)
            let runtime = try await GargantuaRuntime.open(at: root)
            let token = try SecureTokenFile.loadOrCreate(at: tokenURL)
            let mcpToken = try SecureTokenFile.loadOrCreate(at: mcpTokenURL)
            try await runtime.ensureLocalOwnerAutomationGrant()
            let principal = AutomationPrincipal(
                id: "local-owner",
                kind: .commandLine,
                displayName: "Gargantua isolated headless agent server",
                scopes: [.all]
            )
            let mcpPrincipal = AutomationPrincipal(
                id: "local-mcp-readonly",
                kind: .mcpAgent,
                displayName: "Gargantua standalone MCP (read only)",
                scopes: [
                    .serverRead, .profileRead, .tabRead, .pageRead, .pageCapture,
                    .dataRead, .workspaceRead,
                ]
            )
            let authenticator = try InMemoryBearerTokenAuthenticator(tokens: [
                (token, principal), (mcpToken, mcpPrincipal),
            ])
            let repository = await runtime.repository
            let audit = RuntimeAutomationAuditSink(repository: repository)
            let dispatcher = AutomationRPCDispatcher(handler: runtime, auditSink: audit)
            let instanceID = UUID()
            let server = LocalAutomationServer(
                configuration: .init(port: options.port, requiredInstanceID: instanceID),
                authenticator: authenticator,
                dispatcher: dispatcher,
                auditSink: audit
            )
            let endpoint = try await server.start()
            let discovery = LocalAutomationDiscoveryRecord(instanceID: instanceID, endpoint: endpoint.url)
            try LocalAutomationDiscovery.write(discovery, to: discoveryURL)
            let status: [String: String] = [
                "endpoint": endpoint.url.absoluteString,
                "instanceID": instanceID.uuidString.lowercased(),
                "mode": "isolated-headless",
                "tokenFile": tokenURL.path,
                "mcpTokenFile": mcpTokenURL.path,
                "pid": String(ProcessInfo.processInfo.processIdentifier),
            ]
            let data = try JSONSerialization.data(withJSONObject: status, options: [.sortedKeys])
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data([0x0a]))
            await withTaskGroup(of: Void.self) { group in
                group.addTask { try? await waitUntilCancelled() }
                group.addTask {
                    let events = await runtime.events()
                    for await event in events {
                        if case .serverStopRequested = event { return }
                    }
                }
                _ = await group.next()
                group.cancelAll()
            }
            await server.stop()
            LocalAutomationDiscovery.remove(ifOwnedBy: instanceID, from: discoveryURL)
        } catch {
            FileHandle.standardError.write(Data("gargantua-agent-server: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private struct Options {
        var port: UInt16 = 0
        var root: URL?
        var tokenFile: URL?

        init(arguments: [String]) {
            var index = 0
            while index < arguments.count {
                switch arguments[index] {
                case "--port" where index + 1 < arguments.count:
                    port = UInt16(arguments[index + 1]) ?? port
                    index += 2
                case "--root" where index + 1 < arguments.count:
                    root = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
                    index += 2
                case "--token-file" where index + 1 < arguments.count:
                    tokenFile = URL(fileURLWithPath: arguments[index + 1])
                    index += 2
                default:
                    index += 1
                }
            }
        }
    }

    private static func defaultApplicationRoot() throws -> URL {
        try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ).appendingPathComponent("Gargantua-v2", isDirectory: true)
    }

    private static func defaultRoot() throws -> URL {
        try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ).appendingPathComponent("Gargantua-StandaloneAgentServer-v2", isDirectory: true)
    }

    private static func canonical(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    private static func ensureNoLiveGateway(at discoveryURL: URL) throws {
        do {
            let record = try LocalAutomationDiscovery.load(from: discoveryURL)
            throw AgentServerError.alreadyRunning(processID: record.processID)
        } catch LocalAutomationDiscoveryError.missing {
            return
        } catch LocalAutomationDiscoveryError.stale {
            return
        }
    }

    private static func waitUntilCancelled() async throws {
        while !Task.isCancelled { try await Task.sleep(for: .seconds(3_600)) }
    }

    private enum AgentServerError: Error, LocalizedError {
        case sharedApplicationRoot
        case alreadyRunning(processID: Int32)

        var errorDescription: String? {
            switch self {
            case .sharedApplicationRoot:
                "The standalone server refuses Gargantua.app's live data root. Use the in-app gateway, or an isolated --root."
            case let .alreadyRunning(processID):
                "An automation gateway already owns this isolated root (pid \(processID))."
            }
        }
    }
}

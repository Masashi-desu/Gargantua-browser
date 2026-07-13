import Foundation
import GargantuaAutomation

@main
enum GargantuaMCPMain {
    static func main() async {
        do {
            let configuration = try MCPConfiguration(arguments: Array(CommandLine.arguments.dropFirst()))
            let client = LocalAutomationAPIClient(configuration: try .init(
                endpoint: configuration.endpoint,
                bearerToken: configuration.token,
                timeout: configuration.timeout,
                expectedInstanceID: configuration.instanceID
            ))
            let server = GargantuaMCPServer(client: client, allowMutations: configuration.allowMutations)

            while let line = readLine(strippingNewline: true) {
                guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                do {
                    let request = try JSONDecoder().decode(JSONRPCRequest.self, from: Data(line.utf8))
                    if let response = await server.handle(request) {
                        try writeResponse(response)
                    }
                } catch {
                    try writeResponse(JSONRPCResponse(id: .null, error: .parseError))
                }
            }
        } catch {
            FileHandle.standardError.write(Data("gargantua-mcp: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func writeResponse(_ response: JSONRPCResponse) throws {
        let data = try JSONEncoder().encode(response)
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([0x0A]))
    }
}

private struct MCPConfiguration {
    let endpoint: URL
    let token: String
    let timeout: TimeInterval
    let allowMutations: Bool
    let instanceID: UUID?

    init(arguments: [String]) throws {
        var options: [String: String] = [:]
        var index = 0
        while index < arguments.count {
            let item = arguments[index]
            guard item.hasPrefix("--"), index + 1 < arguments.count else {
                throw MCPConfigurationError.invalidArgument(item)
            }
            options[String(item.dropFirst(2))] = arguments[index + 1]
            index += 2
        }
        let environment = ProcessInfo.processInfo.environment
        let configuredEndpoint = options["endpoint"] ?? environment["GARGANTUA_API_URL"]
        let discovery = configuredEndpoint == nil ? try LocalAutomationDiscovery.resolve() : nil
        let endpointText = configuredEndpoint ?? discovery!.record.endpoint.absoluteString
        guard let endpoint = URL(string: endpointText) else { throw MCPConfigurationError.invalidEndpoint }
        self.endpoint = endpoint
        self.instanceID = options["instance-id"].flatMap(UUID.init(uuidString:))
            ?? environment["GARGANTUA_INSTANCE_ID"].flatMap(UUID.init(uuidString:))
            ?? discovery?.record.instanceID
        if let value = options["token"], !value.isEmpty {
            self.token = value
        } else if let path = options["token-file"] {
            let value = try String(contentsOfFile: path, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { throw AutomationAPIClientError.missingBearerToken }
            self.token = value
        } else if let value = environment["GARGANTUA_API_TOKEN"], !value.isEmpty {
            self.token = value
        } else if let discovery {
            let path = discovery.fileURL.deletingLastPathComponent().appendingPathComponent("automation-mcp-token")
            let value = try String(contentsOf: path, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { throw AutomationAPIClientError.missingBearerToken }
            self.token = value
        } else {
            throw AutomationAPIClientError.missingBearerToken
        }
        self.timeout = options["timeout"].flatMap(TimeInterval.init) ?? 30
        self.allowMutations = options["allow-mutations"] == "true"
            || environment["GARGANTUA_MCP_ALLOW_MUTATIONS"] == "1"
    }
}

private enum MCPConfigurationError: Error, LocalizedError {
    case invalidArgument(String)
    case invalidEndpoint

    var errorDescription: String? {
        switch self {
        case let .invalidArgument(value): "Invalid MCP option: \(value)"
        case .invalidEndpoint: "Invalid Gargantua endpoint URL."
        }
    }
}

private struct MCPTool: Sendable {
    let name: String
    let description: String
    let command: String
    let inputSchema: JSONValue

    var json: JSONValue {
        .object([
            "name": .string(name),
            "description": .string(description),
            "inputSchema": inputSchema
        ])
    }
}

private struct GargantuaMCPServer: Sendable {
    private let client: LocalAutomationAPIClient
    private let tools: [MCPTool]

    init(client: LocalAutomationAPIClient, allowMutations: Bool) {
        self.client = client
        self.tools = Self.allTools.filter { allowMutations || Self.readOnlyCommands.contains($0.command) }
    }

    func handle(_ request: JSONRPCRequest) async -> JSONRPCResponse? {
        let id = request.id ?? .null
        switch request.method {
        case "initialize":
            guard request.id != nil else { return nil }
            let requestedVersion = request.params?["protocolVersion"]?.stringValue ?? "2025-06-18"
            return JSONRPCResponse(id: id, result: .object([
                "protocolVersion": .string(requestedVersion),
                "capabilities": .object([
                    "tools": .object(["listChanged": .bool(false)])
                ]),
                "serverInfo": .object([
                    "name": .string("gargantua-local"),
                    "version": .string("0.1.0")
                ]),
                "instructions": .string(
                    "Operate the local Gargantua browser. Every call is constrained by the configured bearer token scopes."
                )
            ]))

        case "notifications/initialized", "notifications/cancelled":
            return nil

        case "ping":
            return request.id == nil ? nil : JSONRPCResponse(id: id, result: .object([:]))

        case "tools/list":
            return request.id == nil ? nil : JSONRPCResponse(
                id: id,
                result: .object(["tools": .array(tools.map(\.json))])
            )

        case "tools/call":
            guard request.id != nil,
                  let object = request.params?.objectValue,
                  let name = object["name"]?.stringValue,
                  let tool = tools.first(where: { $0.name == name })
            else {
                return request.id == nil ? nil : JSONRPCResponse(id: id, error: .invalidParams)
            }
            let arguments = object["arguments"] ?? .object([:])
            guard arguments.objectValue != nil else {
                return JSONRPCResponse(id: id, error: .invalidParams)
            }
            do {
                let result = try await client.call(method: tool.command, arguments: arguments)
                return JSONRPCResponse(id: id, result: Self.toolResult(result))
            } catch {
                return JSONRPCResponse(id: id, result: Self.toolError(error.localizedDescription))
            }

        default:
            return request.id == nil ? nil : JSONRPCResponse(id: id, error: .methodNotFound)
        }
    }

    private static func toolResult(_ value: JSONValue) -> JSONValue {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let text = (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "null"
        return .object([
            "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
            "structuredContent": .object(["result": value]),
            "isError": .bool(false)
        ])
    }

    private static func toolError(_ message: String) -> JSONValue {
        .object([
            "content": .array([.object(["type": .string("text"), "text": .string(message)])]),
            "isError": .bool(true)
        ])
    }

    private static func objectSchema(
        properties: [String: JSONValue] = [:],
        required: [String] = []
    ) -> JSONValue {
        var schema: [String: JSONValue] = [
            "type": .string("object"),
            "properties": .object(properties),
            "additionalProperties": .bool(false)
        ]
        if !required.isEmpty { schema["required"] = .array(required.map { .string($0) }) }
        return .object(schema)
    }

    private static let stringProperty: JSONValue = .object(["type": .string("string")])

    private static let readOnlyCommands: Set<String> = [
        AutomationCommandName.serverStatus,
        AutomationCommandName.profileList, AutomationCommandName.profileGet,
        AutomationCommandName.tabList, AutomationCommandName.tabGet,
        AutomationCommandName.dataGet, AutomationCommandName.dataList, AutomationCommandName.dataQuery,
        AutomationCommandName.workspaceGrantList, AutomationCommandName.workspaceList,
        AutomationCommandName.workspaceTree, AutomationCommandName.workspaceRead,
        AutomationCommandName.workspaceSearch, AutomationCommandName.workspaceDiff,
        AutomationCommandName.workspaceEditorStatus,
        AutomationCommandName.pageGet, AutomationCommandName.pageScreenshot,
    ]

    private static let allTools: [MCPTool] = [
        .init(
            name: "gargantua_server_status",
            description: "Return status for the local Gargantua automation service.",
            command: AutomationCommandName.serverStatus,
            inputSchema: objectSchema()
        ),
        .init(
            name: "gargantua_profile_list",
            description: "List browser profiles visible to this agent.",
            command: AutomationCommandName.profileList,
            inputSchema: objectSchema()
        ),
        .init(
            name: "gargantua_profile_create",
            description: "Create an isolated Gargantua profile.",
            command: AutomationCommandName.profileCreate,
            inputSchema: objectSchema(
                properties: ["name": stringProperty, "dashboardURL": stringProperty],
                required: ["name"]
            )
        ),
        .init(
            name: "gargantua_tab_list",
            description: "List tabs, optionally within one profile.",
            command: AutomationCommandName.tabList,
            inputSchema: objectSchema(properties: ["profileID": stringProperty])
        ),
        .init(
            name: "gargantua_tab_open",
            description: "Open a URL in a new tab with an explicit profile and optional engine.",
            command: AutomationCommandName.tabOpen,
            inputSchema: objectSchema(
                properties: ["url": stringProperty, "profileID": stringProperty, "engineID": stringProperty],
                required: ["url", "profileID"]
            )
        ),
        .init(
            name: "gargantua_open",
            description: "Open an external URL. Without profileID, Gargantua must ask the user to choose a profile.",
            command: AutomationCommandName.open,
            inputSchema: objectSchema(
                properties: ["url": stringProperty, "profileID": stringProperty, "engineID": stringProperty],
                required: ["url"]
            )
        ),
        .init(
            name: "gargantua_tab_close",
            description: "Close a browser tab.",
            command: AutomationCommandName.tabClose,
            inputSchema: objectSchema(properties: ["tabID": stringProperty], required: ["tabID"])
        ),
        .init(
            name: "gargantua_tab_navigate",
            description: "Navigate an existing tab to a URL.",
            command: AutomationCommandName.tabNavigate,
            inputSchema: objectSchema(
                properties: ["tabID": stringProperty, "url": stringProperty],
                required: ["tabID", "url"]
            )
        ),
        .init(
            name: "gargantua_data_get",
            description: "Read a namespaced structured value.",
            command: AutomationCommandName.dataGet,
            inputSchema: objectSchema(
                properties: ["namespace": stringProperty, "key": stringProperty, "profileID": stringProperty],
                required: ["namespace", "key", "profileID"]
            )
        ),
        .init(
            name: "gargantua_data_put",
            description: "Persist a namespaced structured value.",
            command: AutomationCommandName.dataPut,
            inputSchema: objectSchema(
                properties: [
                    "namespace": stringProperty,
                    "key": stringProperty,
                    "value": .object([:]),
                    "profileID": stringProperty,
                    "schemaVersion": .object(["type": .string("integer")])
                ],
                required: ["namespace", "key", "value", "profileID"]
            )
        ),
        .init(
            name: "gargantua_data_query",
            description: "Query structured data within an authorized namespace and profile.",
            command: AutomationCommandName.dataQuery,
            inputSchema: objectSchema(
                properties: ["namespace": stringProperty, "query": stringProperty, "profileID": stringProperty],
                required: ["namespace", "query", "profileID"]
            )
        ),
        .init(
            name: "gargantua_workspace_roots",
            description: "List user-selected workspace grants visible to this agent. Filesystem paths and bookmark data are not exposed.",
            command: AutomationCommandName.workspaceGrantList,
            inputSchema: objectSchema(properties: ["profileID": stringProperty])
        ),
        .init(
            name: "gargantua_workspace_list",
            description: "List files within an authorized workspace root.",
            command: AutomationCommandName.workspaceList,
            inputSchema: objectSchema(
                properties: ["workspaceRootID": stringProperty, "path": stringProperty],
                required: ["workspaceRootID"]
            )
        ),
        .init(
            name: "gargantua_workspace_tree",
            description: "Return a bounded recursive file tree within an authorized workspace root.",
            command: AutomationCommandName.workspaceTree,
            inputSchema: objectSchema(
                properties: [
                    "workspaceRootID": stringProperty,
                    "path": stringProperty,
                    "depth": .object(["type": .string("integer"), "minimum": .integer(0), "maximum": .integer(64)]),
                    "limit": .object(["type": .string("integer"), "minimum": .integer(0), "maximum": .integer(10_000)]),
                ],
                required: ["workspaceRootID"]
            )
        ),
        .init(
            name: "gargantua_workspace_read",
            description: "Read a file within an authorized workspace root.",
            command: AutomationCommandName.workspaceRead,
            inputSchema: objectSchema(
                properties: ["workspaceRootID": stringProperty, "path": stringProperty],
                required: ["workspaceRootID", "path"]
            )
        ),
        .init(
            name: "gargantua_workspace_search",
            description: "Search within an authorized workspace root.",
            command: AutomationCommandName.workspaceSearch,
            inputSchema: objectSchema(
                properties: ["workspaceRootID": stringProperty, "path": stringProperty, "query": stringProperty],
                required: ["workspaceRootID", "query"]
            )
        ),
        .init(
            name: "gargantua_workspace_write",
            description: "Write a file within an authorized workspace root.",
            command: AutomationCommandName.workspaceWrite,
            inputSchema: objectSchema(
                properties: ["workspaceRootID": stringProperty, "path": stringProperty, "content": stringProperty],
                required: ["workspaceRootID", "path", "content"]
            )
        ),
        .init(
            name: "gargantua_workspace_diff",
            description: "Build a unified diff between an authorized file and proposed replacement content.",
            command: AutomationCommandName.workspaceDiff,
            inputSchema: objectSchema(
                properties: ["workspaceRootID": stringProperty, "path": stringProperty, "content": stringProperty],
                required: ["workspaceRootID", "path", "content"]
            )
        ),
        .init(
            name: "gargantua_workspace_terminal",
            description: "Run an allowlisted command in an authorized workspace directory. Requires an explicit terminal grant.",
            command: AutomationCommandName.workspaceTerminal,
            inputSchema: objectSchema(
                properties: [
                    "workspaceRootID": stringProperty,
                    "path": stringProperty,
                    "command": .object(["type": .string("array"), "items": stringProperty, "minItems": .integer(1)]),
                ],
                required: ["workspaceRootID", "command"]
            )
        ),
        .init(
            name: "gargantua_workspace_update",
            description: "Update permissions on an existing user-selected workspace grant; cannot change its root.",
            command: AutomationCommandName.workspaceUpdate,
            inputSchema: objectSchema(
                properties: [
                    "workspaceRootID": stringProperty,
                    "displayName": stringProperty,
                    "permissions": .object(["type": .string("array"), "items": stringProperty, "minItems": .integer(1)]),
                ],
                required: ["workspaceRootID", "permissions"]
            )
        ),
        .init(
            name: "gargantua_workspace_revoke",
            description: "Revoke an existing workspace grant and stop its editor host.",
            command: AutomationCommandName.workspaceRevoke,
            inputSchema: objectSchema(
                properties: ["workspaceRootID": stringProperty],
                required: ["workspaceRootID"]
            )
        ),
        .init(
            name: "gargantua_workspace_editor_status",
            description: "List opaque OpenVSCode session status without exposing its endpoint or token.",
            command: AutomationCommandName.workspaceEditorStatus,
            inputSchema: objectSchema(properties: ["profileID": stringProperty])
        ),
        .init(
            name: "gargantua_workspace_editor_start",
            description: "Start the explicitly configured editor host for a granted workspace; returns only an opaque session ID.",
            command: AutomationCommandName.workspaceEditorStart,
            inputSchema: objectSchema(
                properties: ["workspaceRootID": stringProperty],
                required: ["workspaceRootID"]
            )
        ),
        .init(
            name: "gargantua_workspace_editor_stop",
            description: "Stop the editor host for a granted workspace.",
            command: AutomationCommandName.workspaceEditorStop,
            inputSchema: objectSchema(
                properties: ["workspaceRootID": stringProperty],
                required: ["workspaceRootID"]
            )
        ),
        .init(
            name: "gargantua_page_get",
            description: "Fetch the current page URL, title, and agent-readable representation.",
            command: AutomationCommandName.pageGet,
            inputSchema: objectSchema(properties: ["tabID": stringProperty], required: ["tabID"])
        ),
        .init(
            name: "gargantua_page_screenshot",
            description: "Capture a screenshot from a browser tab.",
            command: AutomationCommandName.pageScreenshot,
            inputSchema: objectSchema(properties: ["tabID": stringProperty], required: ["tabID"])
        ),
        .init(
            name: "gargantua_page_interact",
            description: "Perform a scoped page interaction: click, type, or scroll.",
            command: AutomationCommandName.pageInteract,
            inputSchema: objectSchema(
                properties: [
                    "tabID": stringProperty,
                    "operation": .object([
                        "type": .string("string"),
                        "enum": .array(["click", "type", "scroll"].map { .string($0) })
                    ]),
                    "selector": stringProperty,
                    "value": stringProperty
                ],
                required: ["tabID", "operation"]
            )
        ),
        .init(
            name: "gargantua_page_devtools",
            description: "Request a scoped developer-tools operation for a browser tab.",
            command: AutomationCommandName.pageDevTools,
            inputSchema: objectSchema(
                properties: ["tabID": stringProperty, "operation": stringProperty],
                required: ["tabID", "operation"]
            )
        )
    ]
}

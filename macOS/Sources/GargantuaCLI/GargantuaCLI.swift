import Foundation
import GargantuaAutomation

@main
enum GargantuaCLI {
    static func main() async {
        do {
            let parsed = CLIArguments(Array(CommandLine.arguments.dropFirst()))
            if parsed.flags.contains("help") || parsed.positionals.isEmpty {
                print(help)
                return
            }
            if parsed.flags.contains("version") {
                print("gargantua-cli 0.1.0")
                return
            }

            let configuredEndpoint = parsed.options["endpoint"]
                ?? ProcessInfo.processInfo.environment["GARGANTUA_API_URL"]
            let discovery = configuredEndpoint == nil ? try LocalAutomationDiscovery.resolve() : nil
            let endpointText = configuredEndpoint ?? discovery!.record.endpoint.absoluteString
            guard let endpoint = URL(string: endpointText) else { throw CLIError.invalidEndpoint(endpointText) }
            let token = try loadToken(
                from: parsed,
                discoveredFile: discovery?.fileURL.deletingLastPathComponent().appendingPathComponent("automation-token")
            )
            let client = LocalAutomationAPIClient(configuration: try .init(
                endpoint: endpoint,
                bearerToken: token,
                timeout: parsed.options["timeout"].flatMap(TimeInterval.init) ?? 15,
                expectedInstanceID: parsed.options["instance-id"].flatMap(UUID.init(uuidString:))
                    ?? ProcessInfo.processInfo.environment["GARGANTUA_INSTANCE_ID"].flatMap(UUID.init(uuidString:))
                    ?? discovery?.record.instanceID
            ))
            let invocation = try makeInvocation(parsed)
            let result = try await client.call(method: invocation.method, arguments: .object(invocation.arguments))
            if invocation.method == AutomationCommandName.pageScreenshot,
               let output = parsed.options["output"] {
                try writeScreenshot(result, to: output)
                print(URL(fileURLWithPath: output).standardizedFileURL.path)
                return
            }
            try write(result, rawStrings: !parsed.flags.contains("json"))
        } catch {
            writeError("gargantua: \(error.localizedDescription)\n")
            exit(EXIT_FAILURE)
        }
    }

    private struct Invocation {
        let method: String
        let arguments: [String: JSONValue]
    }

    private static func makeInvocation(_ input: CLIArguments) throws -> Invocation {
        let words = input.positionals
        let group = words[0].lowercased()
        var arguments = commonArguments(input)

        switch group {
        case "open":
            arguments["url"] = .string(try required(words, 1, "URL"))
            // Omitting profileID intentionally asks the app to show its profile chooser.
            return Invocation(method: AutomationCommandName.open, arguments: arguments)

        case "server":
            let action = words[safe: 1]?.lowercased() ?? "status"
            switch action {
            case "status": return Invocation(method: AutomationCommandName.serverStatus, arguments: arguments)
            case "stop": return Invocation(method: AutomationCommandName.serverStop, arguments: arguments)
            default: throw CLIError.unknownCommand(words.joined(separator: " "))
            }

        case "audit":
            let action = words[safe: 1]?.lowercased() ?? "list"
            guard action == "list" else { throw CLIError.unknownCommand(words.joined(separator: " ")) }
            if let value = input.options["limit"].flatMap(Int64.init) { arguments["limit"] = .integer(value) }
            if let value = input.options["action"] { arguments["action"] = .string(value) }
            if let value = input.options["resource-kind"] { arguments["resourceKind"] = .string(value) }
            return Invocation(method: AutomationCommandName.auditList, arguments: arguments)

        case "profile":
            let action = words[safe: 1]?.lowercased() ?? "list"
            switch action {
            case "list":
                return Invocation(method: AutomationCommandName.profileList, arguments: arguments)
            case "get":
                arguments["profileID"] = .string(try required(words, 2, "profile id"))
                return Invocation(method: AutomationCommandName.profileGet, arguments: arguments)
            case "create":
                arguments["name"] = .string(try required(words, 2, "profile name"))
                if let dashboard = input.options["dashboard"] { arguments["dashboardURL"] = .string(dashboard) }
                return Invocation(method: AutomationCommandName.profileCreate, arguments: arguments)
            case "update":
                arguments["profileID"] = .string(try required(words, 2, "profile id"))
                guard let name = input.options["name"] else { throw CLIError.missingArgument("--name") }
                arguments["name"] = .string(name)
                return Invocation(method: AutomationCommandName.profileUpdate, arguments: arguments)
            case "delete":
                arguments["profileID"] = .string(try required(words, 2, "profile id"))
                return Invocation(method: AutomationCommandName.profileDelete, arguments: arguments)
            case "select":
                arguments["profileID"] = .string(try required(words, 2, "profile id"))
                return Invocation(method: AutomationCommandName.profileSelect, arguments: arguments)
            default:
                throw CLIError.unknownCommand(words.joined(separator: " "))
            }

        case "tab":
            let action = words[safe: 1]?.lowercased() ?? "list"
            switch action {
            case "list":
                return Invocation(method: AutomationCommandName.tabList, arguments: arguments)
            case "get":
                arguments["tabID"] = .string(try required(words, 2, "tab id"))
                return Invocation(method: AutomationCommandName.tabGet, arguments: arguments)
            case "open":
                arguments["url"] = .string(try required(words, 2, "URL"))
                return Invocation(method: AutomationCommandName.tabOpen, arguments: arguments)
            case "close":
                arguments["tabID"] = .string(try required(words, 2, "tab id"))
                return Invocation(method: AutomationCommandName.tabClose, arguments: arguments)
            case "activate":
                arguments["tabID"] = .string(try required(words, 2, "tab id"))
                return Invocation(method: AutomationCommandName.tabActivate, arguments: arguments)
            case "navigate":
                arguments["tabID"] = .string(try required(words, 2, "tab id"))
                arguments["url"] = .string(try required(words, 3, "URL"))
                return Invocation(method: AutomationCommandName.tabNavigate, arguments: arguments)
            default:
                throw CLIError.unknownCommand(words.joined(separator: " "))
            }

        case "data":
            let action = words[safe: 1]?.lowercased() ?? "list"
            switch action {
            case "list":
                return Invocation(method: AutomationCommandName.dataList, arguments: arguments)
            case "get":
                arguments["key"] = .string(try required(words, 2, "key"))
                return Invocation(method: AutomationCommandName.dataGet, arguments: arguments)
            case "put":
                arguments["key"] = .string(try required(words, 2, "key"))
                arguments["value"] = parseJSONOrString(try required(words, 3, "value"))
                if let version = input.options["schema-version"].flatMap(Int64.init) {
                    arguments["schemaVersion"] = .integer(version)
                }
                return Invocation(method: AutomationCommandName.dataPut, arguments: arguments)
            case "delete":
                arguments["key"] = .string(try required(words, 2, "key"))
                return Invocation(method: AutomationCommandName.dataDelete, arguments: arguments)
            case "query":
                arguments["query"] = .string(try required(words, 2, "query"))
                return Invocation(method: AutomationCommandName.dataQuery, arguments: arguments)
            default:
                throw CLIError.unknownCommand(words.joined(separator: " "))
            }

        case "workspace":
            let action = words[safe: 1]?.lowercased() ?? "list"
            switch action {
            case "roots", "grants":
                return Invocation(method: AutomationCommandName.workspaceGrantList, arguments: arguments)
            case "register":
                arguments["rootPath"] = .string(try required(words, 2, "root path"))
                arguments["userSelected"] = .bool(true)
                arguments["permissions"] = permissionList(input.options["permissions"] ?? "list,read,search")
                if let name = input.options["name"] { arguments["displayName"] = .string(name) }
                return Invocation(method: AutomationCommandName.workspaceRegister, arguments: arguments)
            case "update":
                arguments["workspaceRootID"] = .string(try required(words, 2, "workspace id"))
                guard let permissions = input.options["permissions"] else {
                    throw CLIError.missingArgument("--permissions")
                }
                arguments["permissions"] = permissionList(permissions)
                if let name = input.options["name"] { arguments["displayName"] = .string(name) }
                return Invocation(method: AutomationCommandName.workspaceUpdate, arguments: arguments)
            case "revoke":
                arguments["workspaceRootID"] = .string(try required(words, 2, "workspace id"))
                return Invocation(method: AutomationCommandName.workspaceRevoke, arguments: arguments)
            case "list":
                if let path = words[safe: 2] { arguments["path"] = .string(path) }
                return Invocation(method: AutomationCommandName.workspaceList, arguments: arguments)
            case "tree":
                if let path = words[safe: 2] { arguments["path"] = .string(path) }
                if let depth = input.options["depth"].flatMap(Int64.init) { arguments["depth"] = .integer(depth) }
                if let limit = input.options["limit"].flatMap(Int64.init) { arguments["limit"] = .integer(limit) }
                return Invocation(method: AutomationCommandName.workspaceTree, arguments: arguments)
            case "read":
                arguments["path"] = .string(try required(words, 2, "path"))
                return Invocation(method: AutomationCommandName.workspaceRead, arguments: arguments)
            case "write":
                arguments["path"] = .string(try required(words, 2, "path"))
                arguments["content"] = .string(try required(words, 3, "content"))
                return Invocation(method: AutomationCommandName.workspaceWrite, arguments: arguments)
            case "search":
                arguments["query"] = .string(try required(words, 2, "query"))
                if let path = words[safe: 3] { arguments["path"] = .string(path) }
                return Invocation(method: AutomationCommandName.workspaceSearch, arguments: arguments)
            case "diff":
                arguments["path"] = .string(try required(words, 2, "path"))
                arguments["content"] = .string(try required(words, 3, "replacement content"))
                return Invocation(method: AutomationCommandName.workspaceDiff, arguments: arguments)
            case "terminal":
                guard words.count > 2 else { throw CLIError.missingArgument("command") }
                arguments["command"] = .array(words.dropFirst(2).map { .string($0) })
                if let path = input.options["path"] { arguments["path"] = .string(path) }
                return Invocation(method: AutomationCommandName.workspaceTerminal, arguments: arguments)
            case "editor-start":
                return Invocation(method: AutomationCommandName.workspaceEditorStart, arguments: arguments)
            case "editor-stop":
                return Invocation(method: AutomationCommandName.workspaceEditorStop, arguments: arguments)
            case "editor-status":
                return Invocation(method: AutomationCommandName.workspaceEditorStatus, arguments: arguments)
            default:
                throw CLIError.unknownCommand(words.joined(separator: " "))
            }

        case "page":
            let action = words[safe: 1]?.lowercased() ?? "get"
            arguments["tabID"] = .string(try required(words, 2, "tab id"))
            switch action {
            case "get": return Invocation(method: AutomationCommandName.pageGet, arguments: arguments)
            case "screenshot":
                return Invocation(method: AutomationCommandName.pageScreenshot, arguments: arguments)
            case "devtools": return Invocation(method: AutomationCommandName.pageDevTools, arguments: arguments)
            default: throw CLIError.unknownCommand(words.joined(separator: " "))
            }

        default:
            throw CLIError.unknownCommand(group)
        }
    }

    private static func commonArguments(_ input: CLIArguments) -> [String: JSONValue] {
        var result: [String: JSONValue] = [:]
        if let value = input.options["profile"] { result["profileID"] = .string(value) }
        if let value = input.options["engine"] { result["engineID"] = .string(value) }
        if let value = input.options["namespace"] { result["namespace"] = .string(value) }
        if let value = input.options["workspace"] { result["workspaceRootID"] = .string(value) }
        return result
    }

    private static func loadToken(from input: CLIArguments, discoveredFile: URL?) throws -> String {
        if let token = input.options["token"], !token.isEmpty { return token }
        if let path = input.options["token-file"] {
            let token = try String(contentsOfFile: path, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { throw CLIError.emptyTokenFile(path) }
            return token
        }
        if let token = ProcessInfo.processInfo.environment["GARGANTUA_API_TOKEN"], !token.isEmpty {
            return token
        }
        if let discoveredFile {
            let token = try String(contentsOf: discoveredFile, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { throw CLIError.emptyTokenFile(discoveredFile.path) }
            return token
        }
        throw AutomationAPIClientError.missingBearerToken
    }

    private static func required(_ values: [String], _ index: Int, _ name: String) throws -> String {
        guard let value = values[safe: index], !value.isEmpty else { throw CLIError.missingArgument(name) }
        return value
    }

    private static func parseJSONOrString(_ text: String) -> JSONValue {
        guard let data = text.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return .string(text) }
        return value
    }

    private static func permissionList(_ text: String) -> JSONValue {
        .array(text.split(separator: ",").map {
            .string($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        })
    }

    private static func write(_ value: JSONValue, rawStrings: Bool) throws {
        if rawStrings, case let .string(text) = value {
            print(text)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([0x0A]))
    }

    private static func writeScreenshot(_ value: JSONValue, to path: String) throws {
        guard let encoded = value.objectValue?["base64"]?.stringValue,
              let data = Data(base64Encoded: encoded) else {
            throw CLIError.invalidScreenshotResponse
        }
        let destination = URL(fileURLWithPath: path).standardizedFileURL
        try data.write(to: destination, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }

    private static func writeError(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }

    private static let help = """
    Gargantua local automation CLI

    USAGE
      gargantua [global options] <command>

    COMMANDS
      server status|stop
      audit list [--profile ID] [--limit N] [--action NAME] [--resource-kind KIND]
      profile list|get|create|update|delete|select
      tab list|get|open|close|activate|navigate
      open <url> [--profile ID] [--engine ID]
      data list|query --namespace NAME; data get|put|delete [--namespace NAME]
      workspace roots|register|update|revoke [--profile ID] [--permissions list,read,...]
      workspace list|tree|read|write|search|diff|terminal [--workspace ID]
      workspace editor-start|editor-stop|editor-status [--workspace ID]
      page get|screenshot|devtools <tab-id>

    GLOBAL OPTIONS
      --endpoint URL       Default: GARGANTUA_API_URL or owner-only discovery file
      --token TOKEN        Prefer GARGANTUA_API_TOKEN or --token-file for secrecy
      --token-file PATH    Read token from a file (auto-discovered when endpoint is discovered)
      --instance-id UUID   Required with an explicitly supplied protected endpoint
      --profile ID         Restrict the command to a profile
      --engine ID          Select a rendering engine where supported
      --json               Always print a JSON value
      --help
    """
}

private struct CLIArguments {
    var positionals: [String] = []
    var options: [String: String] = [:]
    var flags: Set<String> = []

    init(_ arguments: [String]) {
        let booleanFlags: Set<String> = ["help", "version", "json"]
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            guard argument.hasPrefix("--") else {
                positionals.append(argument)
                index += 1
                continue
            }
            let option = String(argument.dropFirst(2))
            if let equals = option.firstIndex(of: "=") {
                options[String(option[..<equals])] = String(option[option.index(after: equals)...])
                index += 1
            } else if booleanFlags.contains(option) {
                flags.insert(option)
                index += 1
            } else if index + 1 < arguments.count, !arguments[index + 1].hasPrefix("--") {
                options[option] = arguments[index + 1]
                index += 2
            } else {
                flags.insert(option)
                index += 1
            }
        }
    }
}

private enum CLIError: Error, LocalizedError {
    case unknownCommand(String)
    case missingArgument(String)
    case invalidEndpoint(String)
    case emptyTokenFile(String)
    case invalidScreenshotResponse

    var errorDescription: String? {
        switch self {
        case let .unknownCommand(command): "Unknown command: \(command). Run with --help."
        case let .missingArgument(argument): "Missing required argument: \(argument)."
        case let .invalidEndpoint(endpoint): "Invalid endpoint URL: \(endpoint)."
        case let .emptyTokenFile(path): "Token file is empty: \(path)."
        case .invalidScreenshotResponse: "The server returned an invalid screenshot payload."
        }
    }
}

private extension Array {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

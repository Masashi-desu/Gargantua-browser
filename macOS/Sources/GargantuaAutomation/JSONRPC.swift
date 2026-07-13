import Foundation

public enum JSONRPCID: Equatable, Sendable, Codable {
    case string(String)
    case integer(Int64)
    case null

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Int64.self) {
            self = .integer(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "A JSON-RPC id must be a string, integer, or null."
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value): try container.encode(value)
        case let .integer(value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

public struct JSONRPCRequest: Equatable, Sendable, Codable {
    public let jsonrpc: String
    public let id: JSONRPCID?
    public let method: String
    public let params: JSONValue?

    public init(
        jsonrpc: String = "2.0",
        id: JSONRPCID?,
        method: String,
        params: JSONValue? = nil
    ) {
        self.jsonrpc = jsonrpc
        self.id = id
        self.method = method
        self.params = params
    }

    private enum CodingKeys: String, CodingKey { case jsonrpc, id, method, params }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        jsonrpc = try container.decode(String.self, forKey: .jsonrpc)
        method = try container.decode(String.self, forKey: .method)
        params = try container.decodeIfPresent(JSONValue.self, forKey: .params)
        if container.contains(.id) {
            id = try container.decode(JSONRPCID.self, forKey: .id)
        } else {
            id = nil
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(jsonrpc, forKey: .jsonrpc)
        try container.encode(method, forKey: .method)
        try container.encodeIfPresent(params, forKey: .params)
        if let id {
            try container.encode(id, forKey: .id)
        }
    }
}

public struct JSONRPCErrorObject: Error, Equatable, Sendable, Codable {
    public let code: Int
    public let message: String
    public let data: JSONValue?

    public init(code: Int, message: String, data: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }

    public static let parseError = Self(code: -32700, message: "Parse error")
    public static let invalidRequest = Self(code: -32600, message: "Invalid Request")
    public static let methodNotFound = Self(code: -32601, message: "Method not found")
    public static let invalidParams = Self(code: -32602, message: "Invalid params")
    public static let internalError = Self(code: -32603, message: "Internal error")
    public static let unauthenticated = Self(code: -32001, message: "Unauthenticated")
    public static let forbidden = Self(code: -32003, message: "Forbidden")
    public static let resourceNotFound = Self(code: -32004, message: "Resource not found")
    public static let conflict = Self(code: -32009, message: "Conflict")
}

public struct JSONRPCResponse: Equatable, Sendable, Codable {
    public let jsonrpc: String
    public let id: JSONRPCID
    public let result: JSONValue?
    public let error: JSONRPCErrorObject?

    public init(id: JSONRPCID, result: JSONValue) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = result
        self.error = nil
    }

    public init(id: JSONRPCID, error: JSONRPCErrorObject) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = nil
        self.error = error
    }
}

public enum AutomationCommandError: Error, Equatable, Sendable, LocalizedError {
    case methodNotFound(String)
    case invalidArguments(String)
    case resourceNotFound(String)
    case conflict(String)
    case forbidden(String)
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case let .methodNotFound(message), let .invalidArguments(message),
             let .resourceNotFound(message), let .conflict(message),
             let .forbidden(message), let .failed(message):
            message
        }
    }
}

/// The only Core-facing automation protocol. Implementations can be actors and can translate the
/// generic DTO into engine-independent Browser Core commands.
public protocol AutomationCommandHandling: Sendable {
    func handle(_ command: AutomationCommand, context: AutomationRequestContext) async throws -> JSONValue
}

public struct ClosureAutomationCommandHandler: AutomationCommandHandling, Sendable {
    private let closure: @Sendable (AutomationCommand, AutomationRequestContext) async throws -> JSONValue

    public init(
        _ closure: @escaping @Sendable (
            AutomationCommand,
            AutomationRequestContext
        ) async throws -> JSONValue
    ) {
        self.closure = closure
    }

    public func handle(_ command: AutomationCommand, context: AutomationRequestContext) async throws -> JSONValue {
        try await closure(command, context)
    }
}

/// Performs policy authorization, invokes the Core handler, maps errors to JSON-RPC, and emits
/// request-scoped audit events. Transport authentication happens before constructing the context.
public struct AutomationRPCDispatcher: Sendable {
    private let handler: any AutomationCommandHandling
    private let policy: any AutomationAuthorizationPolicy
    private let auditSink: any AutomationAuditSink

    public init(
        handler: any AutomationCommandHandling,
        policy: any AutomationAuthorizationPolicy = StandardAutomationAuthorizationPolicy(),
        auditSink: any AutomationAuditSink = NoopAutomationAuditSink()
    ) {
        self.handler = handler
        self.policy = policy
        self.auditSink = auditSink
    }

    /// Returns nil for a JSON-RPC notification, including when that notification fails.
    public func dispatch(
        _ request: JSONRPCRequest,
        context: AutomationRequestContext
    ) async -> JSONRPCResponse? {
        let responseID = request.id ?? .null
        guard request.jsonrpc == "2.0", !request.method.isEmpty else {
            return request.id == nil ? nil : JSONRPCResponse(id: responseID, error: .invalidRequest)
        }
        guard Self.isValidMethod(request.method) else {
            await auditSink.record(.init(
                kind: .authorizationDenied,
                requestID: context.requestID,
                principalID: context.principal.id,
                remoteAddress: context.remoteAddress,
                outcome: "invalid-method",
                metadata: ["methodBytes": String(request.method.utf8.count)]
            ))
            return request.id == nil ? nil : JSONRPCResponse(id: responseID, error: .invalidRequest)
        }

        let command = AutomationCommand(
            name: request.method,
            arguments: request.params ?? .object([:])
        )
        let requirement = await policy.requirement(for: command)
        switch requirement {
        case .denied:
            await auditSink.record(.init(
                kind: .authorizationDenied,
                requestID: context.requestID,
                principalID: context.principal.id,
                command: command.name,
                remoteAddress: context.remoteAddress,
                outcome: "unregistered-command"
            ))
            let error = JSONRPCErrorObject(
                code: JSONRPCErrorObject.methodNotFound.code,
                message: JSONRPCErrorObject.methodNotFound.message
            )
            return request.id == nil ? nil : JSONRPCResponse(id: responseID, error: error)

        case let .scopes(required) where !context.principal.hasAllScopes(required):
            await auditSink.record(.init(
                kind: .authorizationDenied,
                requestID: context.requestID,
                principalID: context.principal.id,
                command: command.name,
                remoteAddress: context.remoteAddress,
                outcome: "missing-scope",
                metadata: ["requiredScopes": required.map(\.rawValue).sorted().joined(separator: " ")]
            ))
            return request.id == nil ? nil : JSONRPCResponse(id: responseID, error: .forbidden)

        case .scopes:
            break
        }

        await auditSink.record(.init(
            kind: .commandStarted,
            requestID: context.requestID,
            principalID: context.principal.id,
            command: command.name,
            remoteAddress: context.remoteAddress
        ))

        do {
            let result = try await handler.handle(command, context: context)
            await auditSink.record(.init(
                kind: .commandCompleted,
                requestID: context.requestID,
                principalID: context.principal.id,
                command: command.name,
                remoteAddress: context.remoteAddress,
                outcome: "success"
            ))
            return request.id == nil ? nil : JSONRPCResponse(id: responseID, result: result)
        } catch {
            let rpcError = Self.mapError(error)
            await auditSink.record(.init(
                kind: .commandFailed,
                requestID: context.requestID,
                principalID: context.principal.id,
                command: command.name,
                remoteAddress: context.remoteAddress,
                outcome: String(describing: type(of: error))
            ))
            return request.id == nil ? nil : JSONRPCResponse(id: responseID, error: rpcError)
        }
    }

    private static func isValidMethod(_ method: String) -> Bool {
        let bytes = method.utf8
        guard bytes.count <= 128 else { return false }
        return bytes.allSatisfy { byte in
            (0x61...0x7a).contains(byte)
                || (0x30...0x39).contains(byte)
                || byte == 0x2e || byte == 0x5f || byte == 0x2d
        }
    }

    private static func mapError(_ error: any Error) -> JSONRPCErrorObject {
        guard let error = error as? AutomationCommandError else {
            return .internalError
        }
        return switch error {
        case let .methodNotFound(message):
            .init(code: -32601, message: message)
        case let .invalidArguments(message):
            .init(code: -32602, message: message)
        case let .resourceNotFound(message):
            .init(code: -32004, message: message)
        case let .conflict(message):
            .init(code: -32009, message: message)
        case let .forbidden(message):
            .init(code: -32003, message: message)
        case let .failed(message):
            .init(code: -32603, message: message)
        }
    }
}

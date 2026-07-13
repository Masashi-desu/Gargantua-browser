import Foundation
import GargantuaCore

public struct ExtensionCall: Codable, Sendable {
    public var id: UUID
    public var method: String
    public var arguments: JSONValue

    public init(id: UUID = UUID(), method: String, arguments: JSONValue = .object([:])) {
        self.id = id
        self.method = method
        self.arguments = arguments
    }
}

public struct ExtensionReply: Codable, Sendable {
    public var id: UUID
    public var result: JSONValue?
    public var error: String?
}

public struct ExtensionMethod: Sendable {
    public var permission: ExtensionPermission
    public var handler: @Sendable (ExtensionCall) async throws -> JSONValue

    public init(
        permission: ExtensionPermission,
        handler: @escaping @Sendable (ExtensionCall) async throws -> JSONValue
    ) {
        self.permission = permission
        self.handler = handler
    }
}

/// The same bridge is injected into Gargantua extensions and profile dashboards. Callers never
/// receive a filesystem or database handle; every operation passes through the profile grant.
public actor GargantuaExtensionBridge {
    private let manager: ExtensionManager
    private var methods: [String: ExtensionMethod] = [:]

    public init(manager: ExtensionManager) {
        self.manager = manager
    }

    public func register(_ name: String, method: ExtensionMethod) {
        methods[name] = method
    }

    public func call(
        extensionID: ExtensionID,
        profileID: ProfileID,
        engineID: RenderingEngineID,
        call: ExtensionCall
    ) async -> ExtensionReply {
        guard call.method.count <= 128, let method = methods[call.method] else {
            return ExtensionReply(id: call.id, result: nil, error: ExtensionError.malformedMessage.localizedDescription)
        }
        do {
            try await manager.authorize(
                extensionID,
                profileID: profileID,
                permission: method.permission,
                engineID: engineID
            )
            return ExtensionReply(id: call.id, result: try await method.handler(call), error: nil)
        } catch {
            return ExtensionReply(id: call.id, result: nil, error: error.localizedDescription)
        }
    }
}

import Foundation
import GargantuaBridge

/// The native view is deliberately absent from this value. Only the core can
/// issue a session, a document generation or a new surface generation.
struct BrowserSessionBinding: Decodable, Sendable {
    let sessionId: UUID
    let generation: UInt64
    let surfaceGeneration: UInt64
    let eventSequence: UInt64
    let tabId: TabID
    let profileId: ProfileID
    let engineId: RenderingEngineID
    let navigationId: UUID?
}

public struct MediaCapturePrompt: Sendable {
    public let origin: String
    fileprivate let parameters: CoreParameters
    fileprivate let document: UUID
    fileprivate let session: UUID
}

/// One ordered producer per engine session. Keep a replacement separate until
/// its first page commits. The core discards events from obsolete producers.
public actor BrowserSessionBridge {
    private let connection: RustCoreConnection
    private var binding: BrowserSessionBinding
    private var sequence: UInt64
    private var navigationID: UUID?
    private var replay: NavigationReplaySafety = .requiresUserConfirmation
    private var closed = false
    public nonisolated let tabID: TabID

    init(connection: RustCoreConnection, binding: BrowserSessionBinding) {
        self.connection = connection
        self.binding = binding
        tabID = binding.tabId
        sequence = binding.eventSequence
        navigationID = binding.navigationId
    }

    public static func attach(tab: BrowserTab, connection: RustCoreConnection) async throws -> BrowserSessionBridge {
        let binding: BrowserSessionBinding = try await connection.request("session.bind", [
            "tabId": .init(tab.id), "profileId": .init(tab.profileID), "engineId": .init(tab.engineID)
        ])
        guard binding.tabId == tab.id, binding.profileId == tab.profileID, binding.engineId == tab.engineID else {
            throw CoreTransportError.invalidResponse
        }
        return .init(connection: connection, binding: binding)
    }

    private var context: CoreParameters {
        ["tabId": .init(tabID), "profileId": .init(binding.profileId), "engineId": .init(binding.engineId),
         "sessionId": .init(binding.sessionId.uuidString.lowercased()), "generation": .init(binding.generation),
         "surfaceGeneration": .init(binding.surfaceGeneration), "eventSequence": .init(sequence),
         "navigationId": .init(navigationID?.uuidString.lowercased())]
    }

    public func begin(_ document: UUID, replaySafety: NavigationReplaySafety) async throws {
        guard !closed else { throw CoreTransportError.disconnected }
        sequence += 1
        var params = context
        params["navigationId"] = .init(document.uuidString.lowercased())
        try await connection.perform("session.begin", params)
        navigationID = document
        replay = replaySafety
    }

    public func publish(
        document: UUID?, url: URL, title: String, state: TabLoadingState,
        transition: HistoryTransition?, replaySafety: NavigationReplaySafety?
    ) async throws {
        guard !closed, let current = navigationID, document == nil || document == current else { return }
        if let replaySafety { replay = replaySafety }
        sequence += 1
        var params = context
        params["url"] = .init(url)
        params["title"] = .init(title)
        params["loadingState"] = .init(state)
        params["transition"] = .init(transition)
        params["historyPolicy"] = .init(transition == nil ? "suppress" : "record")
        params["replaySafety"] = .init(replay)
        try await connection.perform("session.event", params)
    }

    public func surfaceChanged(attached: Bool) async throws {
        guard !closed else { throw CoreTransportError.disconnected }
        binding = try await connection.request(attached ? "surface.acquire" : "surface.detach", context)
    }

    public func close() async {
        guard !closed else { return }
        closed = true
        // Closing the tab, replacing the engine or deleting the profile has
        // already revoked this token if the session is no longer registered.
        try? await connection.perform("session.close", context)
    }

    public func requestMedia(origin: String, scopes: Set<PermissionScope>) async throws -> MediaCapturePrompt? {
        guard !closed, let navigationID, !scopes.isEmpty else { return nil }
        struct Reply: Decodable { let promptId: UUID?; let origin: String? }
        var params = context
        params["origin"] = .init(origin)
        params["scopes"] = .init(scopes.map(\.rawValue).sorted())
        let result: Reply = try await connection.request("session.media.request", params)
        guard !closed, self.navigationID == navigationID,
              let id = result.promptId, let origin = result.origin else { return nil }
        params["promptId"] = .init(id.uuidString.lowercased())
        return .init(origin: origin, parameters: params, document: navigationID, session: binding.sessionId)
    }

    public func answerMedia(_ prompt: MediaCapturePrompt, approved: Bool) async throws -> Bool {
        guard !closed, prompt.session == binding.sessionId, navigationID == prompt.document else { return false }
        struct Decision: Decodable { let grantRef: UUID? }
        struct Use: Decodable { let allowed: Bool? }
        var params = prompt.parameters
        params["approved"] = .init(approved)
        let decision: Decision = try await connection.request("session.media.resolve", params)
        guard approved, let ref = decision.grantRef, !closed, navigationID == prompt.document else { return false }
        params["grantRef"] = .init(ref.uuidString.lowercased())
        let result: Use = try await connection.request("session.media.consume", params)
        return result.allowed == true && !closed && navigationID == prompt.document
    }
}

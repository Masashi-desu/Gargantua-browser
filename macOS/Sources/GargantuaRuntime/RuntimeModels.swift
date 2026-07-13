import Foundation
import GargantuaCore
import GargantuaEngine

public enum RuntimeEvent: Sendable {
    case stateChanged(BrowserStateSnapshot)
    case profileSelectionRequired(id: UUID, request: ExternalOpenRequest, decision: ProfileSelectionDecision)
    case serverStopRequested
}

@MainActor
public protocol RuntimePageAutomation: AnyObject, Sendable {
    func snapshot(tabID: TabID) async throws -> EnginePageSnapshot
    func evaluate(tabID: TabID, source: String) async throws -> GargantuaCore.JSONValue
    func interact(tabID: TabID, action: GargantuaCore.JSONValue) async throws -> GargantuaCore.JSONValue
    func openDeveloperTools(tabID: TabID) async throws
}

@MainActor
public protocol RuntimeProfileLifecycle: AnyObject, Sendable {
    func prepareForProfileDeletion(_ profileID: ProfileID) async throws
    func profileDeletionDidFinish(_ profileID: ProfileID, succeeded: Bool) async
}

public extension RuntimeProfileLifecycle {
    func profileDeletionDidFinish(_ profileID: ProfileID, succeeded: Bool) async {}
}

public enum GargantuaRuntimeError: Error, LocalizedError {
    case invalidIdentifier(String)
    case missingArgument(String)
    case profileSelectionRequired(UUID)
    case unavailable(String)
    case boundaryViolation(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidIdentifier(value): "Invalid identifier: \(value)"
        case let .missingArgument(value): "Missing argument: \(value)"
        case let .profileSelectionRequired(id): "Profile selection is required (request \(id))."
        case let .unavailable(value): value
        case let .boundaryViolation(value): "The caller is outside its resource boundary: \(value)"
        }
    }
}

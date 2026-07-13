import Foundation
import GargantuaAutomation
import GargantuaCore
import GargantuaData
import OSLog

public actor RuntimeAutomationAuditSink: AutomationAuditSink {
    private static let logger = Logger(subsystem: "org.gargantua.browser", category: "automation-audit")
    private let repository: any BrowserRepository
    private var lastFailure: String?

    public init(repository: any BrowserRepository) {
        self.repository = repository
    }

    public func record(_ event: AutomationAuditEvent) async {
        let actor: ActorIdentity = event.principalID.map { .httpAPI(clientID: $0) }
            ?? .system(component: "automation-server")
        let outcome: AuditOutcome
        switch event.kind {
        case .authenticationFailed, .authorizationDenied, .connectionRejected: outcome = .denied
        case .commandFailed: outcome = .failed
        default: outcome = .succeeded
        }
        let resource = AuditResource(
            kind: event.command == nil ? "automation-server" : "automation-command",
            identifier: event.command ?? event.remoteAddress ?? "local"
        )
        var metadata = event.metadata.mapValues(GargantuaCore.JSONValue.string)
        if let remote = event.remoteAddress { metadata["remote"] = .string(remote) }
        if let requestID = event.requestID { metadata["requestID"] = .string(requestID.uuidString.lowercased()) }
        do {
            try await repository.appendAuditEvent(.init(
                timestamp: event.timestamp,
                actor: actor,
                action: event.kind.rawValue,
                resource: resource,
                outcome: outcome,
                metadata: metadata
            ))
            lastFailure = nil
        } catch {
            lastFailure = error.localizedDescription
            Self.logger.fault("Failed to persist automation audit event: \(error.localizedDescription, privacy: .public)")
        }
    }

    public func healthFailure() -> String? { lastFailure }
}

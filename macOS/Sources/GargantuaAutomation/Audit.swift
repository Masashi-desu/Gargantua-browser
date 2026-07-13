import Foundation

public enum AutomationAuditEventKind: String, Codable, Sendable {
    case serverStarted
    case serverStopped
    case connectionRejected
    case authenticationFailed
    case authorizationDenied
    case commandStarted
    case commandCompleted
    case commandFailed
}

/// Audit records intentionally contain identifiers and metadata, never credentials or request
/// bodies. The command handler may add non-sensitive resource identifiers to `metadata`.
public struct AutomationAuditEvent: Codable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let kind: AutomationAuditEventKind
    public let requestID: UUID?
    public let principalID: String?
    public let command: String?
    public let remoteAddress: String?
    public let outcome: String?
    public let metadata: [String: String]

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        kind: AutomationAuditEventKind,
        requestID: UUID? = nil,
        principalID: String? = nil,
        command: String? = nil,
        remoteAddress: String? = nil,
        outcome: String? = nil,
        metadata: [String: String] = [:]
    ) {
        self.id = id
        self.timestamp = timestamp
        self.kind = kind
        self.requestID = requestID
        self.principalID = principalID.map { Self.bounded($0, maximumUTF8Bytes: 256) }
        self.command = command.map { Self.bounded($0, maximumUTF8Bytes: 128) }
        self.remoteAddress = remoteAddress.map { Self.bounded($0, maximumUTF8Bytes: 256) }
        self.outcome = outcome.map { Self.bounded($0, maximumUTF8Bytes: 256) }
        self.metadata = metadata.sorted(by: { $0.key < $1.key }).prefix(32).reduce(into: [:]) { result, item in
            result[Self.bounded(item.key, maximumUTF8Bytes: 128)] =
                Self.bounded(item.value, maximumUTF8Bytes: 1_024)
        }
    }

    private static func bounded(_ value: String, maximumUTF8Bytes: Int) -> String {
        guard value.utf8.count > maximumUTF8Bytes else { return value }
        var result = ""
        result.reserveCapacity(maximumUTF8Bytes)
        for scalar in value.unicodeScalars {
            let candidate = String(scalar)
            guard result.utf8.count + candidate.utf8.count <= maximumUTF8Bytes else { break }
            result.unicodeScalars.append(scalar)
        }
        return result
    }
}

public protocol AutomationAuditSink: Sendable {
    func record(_ event: AutomationAuditEvent) async
}

public struct NoopAutomationAuditSink: AutomationAuditSink, Sendable {
    public init() {}
    public func record(_ event: AutomationAuditEvent) async {}
}

public actor MemoryAutomationAuditSink: AutomationAuditSink {
    private let capacity: Int
    private var storage: [AutomationAuditEvent] = []

    public init(capacity: Int = 1_000) {
        self.capacity = max(capacity, 1)
    }

    public func record(_ event: AutomationAuditEvent) async {
        storage.append(event)
        if storage.count > capacity {
            storage.removeFirst(storage.count - capacity)
        }
    }

    public func events() -> [AutomationAuditEvent] {
        storage
    }

    public func removeAll() {
        storage.removeAll(keepingCapacity: true)
    }
}

public struct CompositeAutomationAuditSink: AutomationAuditSink, Sendable {
    private let sinks: [any AutomationAuditSink]

    public init(_ sinks: [any AutomationAuditSink]) {
        self.sinks = sinks
    }

    public func record(_ event: AutomationAuditEvent) async {
        for sink in sinks {
            await sink.record(event)
        }
    }
}

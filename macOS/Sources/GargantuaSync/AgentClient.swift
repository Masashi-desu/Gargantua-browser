import Foundation
import GargantuaBridge
import GargantuaCore

public enum AgentProvider: String, CaseIterable, Codable, Sendable {
    case codex, grok, opencode

    var usesOpenCode: Bool { self == .opencode }
    var title: String {
        switch self {
        case .codex: "Codex"
        case .grok: "Grok Build"
        case .opencode: "OpenCode"
        }
    }
}

/// Model connections are subordinate to OpenCode. They never create a
/// workspace, affect project visibility, or identify a peer request.
enum OpenCodeService: String, CaseIterable, Sendable {
    case groq, openrouter, google

    var title: String {
        switch self {
        case .groq: "Groq"
        case .openrouter: "OpenRouter"
        case .google: "Google"
        }
    }
}

struct AgentAction: Encodable, Sendable {
    enum Kind: String, Encodable { case list, read, send, interrupt, decide }
    let kind: Kind
    var project: String?
    var session: String?
    var text: String?
    var model: String?
    var turn: String?
    var approval: UUID?
    var accept: Bool?
    var cursor: UUID?
    var before: UUID?
}

struct AgentProject: Identifiable, Decodable, Sendable, Equatable {
    let id: String
    let name: String
    let location: String
    var sessions: [AgentSession]
}

struct AgentSession: Identifiable, Decodable, Sendable, Equatable {
    let id: String
    var title: String
    let updatedAt: Int64
    var running: Bool
    var visibilityKey: String { "s-" + id }
}

struct AgentMessage: Decodable, Sendable, Equatable {
    enum Role: String, Decodable { case user, assistant, activity, error }
    let role: Role
    let text: String
}

struct AgentApproval: Decodable, Sendable, Identifiable, Equatable {
    let id: UUID
    let description: String
}

struct AgentLLMProvider: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let name: String
}

struct AgentModelChoice: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    var llmProvider: AgentLLMProvider?
    var namespace: String?

    func matches(_ query: String) -> Bool {
        query.split(whereSeparator: { $0.isWhitespace }).allSatisfy { token in
            let word = String(token)
            let size = word.first?.isNumber == true && word.lowercased().hasSuffix("b")
            func contains(_ text: String) -> Bool {
                guard size else { return text.localizedCaseInsensitiveContains(word) }
                // A size like 20B should not match 120B.
                var search = text.startIndex..<text.endIndex
                while let hit = text.range(of: word, options: .caseInsensitive, range: search) {
                    if hit.lowerBound == text.startIndex || !text[text.index(before: hit.lowerBound)].isNumber { return true }
                    search = hit.upperBound..<text.endIndex
                }
                return false
            }
            return contains(id) || contains(name) || contains(llmProvider?.name ?? "")
        }
    }

    /// Existing sessions can use a model that the PC has since hidden.
    /// Such a route is display-only and never becomes a new menu option.
    static func hiddenRoute(_ id: String) -> Self {
        guard let slash = id.firstIndex(of: "/") else { return .init(id: id, name: id) }
        let service = String(id[..<slash])
        let title = OpenCodeService(rawValue: service)?.title ?? (service == "opencode" ? "OpenCode" : service)
        let path = id[id.index(after: slash)...]
        let namespace = path.lastIndex(of: "/").map { String(path[..<$0]) }
        return .init(id: id, name: String(path.split(separator: "/").last ?? path),
                     llmProvider: .init(id: service, name: title), namespace: namespace)
    }
}

/// Stable first-appearance order, including CLI catalogs that interleave routes.
struct AgentModelGroup<Item>: Identifiable {
    let provider: AgentLLMProvider?
    var id: String { provider?.id ?? "" }
    var items: [Item] = []

    static func sections(_ items: [Item], by key: KeyPath<Item, AgentLLMProvider?>) -> [Self] {
        var indices: [String: Int] = [:]
        var groups: [Self] = []
        for item in items {
            let provider = item[keyPath: key]
            let id = provider?.id ?? ""
            if let index = indices[id] {
                groups[index].items.append(item)
            } else {
                indices[id] = groups.count
                groups.append(.init(provider: provider, items: [item]))
            }
        }
        return groups
    }
}

struct AgentReply: Decodable, Sendable, Equatable {
    var error: String?
    var projects: [AgentProject] = []
    var cursor: UUID?
    var session: String?
    var messages: [AgentMessage] = []
    var before: UUID?
    var turn: String?
    var observing: Bool?
    var approval: AgentApproval?
    var model: String?
    var models: [AgentModelChoice]?
    var defaultModel: String?
}

struct AgentVisibility: Decodable, Equatable, Sendable {
    var shared = true
    var hidden: Set<String> = []

    func projects(_ catalog: [AgentProject], managing: Bool, filter: String) -> [AgentProject] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        return catalog.compactMap { entry in
            guard managing || !hidden.contains(entry.id) else { return nil }
            var copy = entry
            let matches = query.isEmpty || entry.name.localizedCaseInsensitiveContains(query)
            copy.sessions = entry.sessions.filter {
                (managing || !hidden.contains($0.visibilityKey)) && (matches || $0.title.localizedCaseInsensitiveContains(query))
            }
            return matches || !copy.sessions.isEmpty ? copy : nil
        }
    }
}

struct AgentScope: Equatable, Sendable {
    let profile: ProfileID
    let peer: String?
    let provider: AgentProvider

    var params: CoreParameters {
        var values: CoreParameters = ["profileId": .init(profile)]
        if let peer { values["peer"] = .init(peer) }
        return values
    }
}

@MainActor
protocol AgentServing: AnyObject {
    func agent(_ action: AgentAction, in scope: AgentScope) async throws -> AgentReply
    func visibility(in scope: AgentScope, shared: Bool?, item: String?, hidden: Bool?) async throws -> AgentVisibility
    func addAgentProject(_ path: String, in scope: AgentScope) async throws -> String
}

extension CloudSyncController: AgentServing {
    func visibility(in scope: AgentScope, shared: Bool?, item: String?, hidden: Bool?) async throws -> AgentVisibility {
        var p = scope.params
        p["provider"] = .init(scope.provider)
        if let shared { p["shared"] = .init(shared) }
        if let item, let hidden {
            p["item"] = .init(item)
            p["hidden"] = .init(hidden)
        }
        return try await connection.request("harness.visibility", p)
    }

    func addAgentProject(_ path: String, in scope: AgentScope) async throws -> String {
        struct Result: Decodable { let project: String }
        var p = scope.params
        p["path"] = .init(path)
        let result: Result = try await connection.request("harness.project", p)
        return result.project
    }

    func agent(_ action: AgentAction, in scope: AgentScope) async throws -> AgentReply {
        if let peer = scope.peer {
            guard devices.peers.contains(where: { $0.id == peer && $0.desktop }) else {
                throw DeviceIssue("PC の登録状態を確認してください。")
            }
            return try await withDevice { core in
                try await Self.job(core.connection, scope, action, key: core.params["key"])
            }
        }
        #if os(macOS)
        return try await Self.job(connection, scope, action, key: nil)
        #else
        throw DeviceIssue("接続する PC を選んでください。")
        #endif
    }

    private static func job(_ connection: RustCoreConnection, _ scope: AgentScope, _ action: AgentAction,
                            key: CoreParameter?) async throws -> AgentReply {
        struct Request: Encodable { let provider: AgentProvider; let action: AgentAction }
        struct Job: Decodable { let ticket: UUID }
        struct Poll: Decodable { let result: AgentReply? }
        var params = scope.params
        params["key"] = key
        params["request"] = .init(Request(provider: scope.provider, action: action))
        do {
            let job: Job = try await connection.request("harness.start", params)
            let ticket: CoreParameters = ["ticket": .init(job.ticket), "profileId": .init(scope.profile)]
            do {
                while true {
                    try await Task.sleep(for: .milliseconds(45))
                    let poll: Poll = try await connection.request("harness.poll", ticket)
                    if let reply = poll.result { return reply }
                }
            } catch {
                Task { try? await connection.perform("harness.cancel", ticket) }
                throw error
            }
        } catch let error as CoreFault {
            switch error.kind {
            case "PeerUnconfirmed": return AgentReply(error: "unconfirmed")
            case "Denied": return AgentReply(error: "denied")
            case "Busy": return AgentReply(error: "busy")
            case "PeerOffline": return AgentReply(error: "offline")
            default: throw error
            }
        }
    }
}

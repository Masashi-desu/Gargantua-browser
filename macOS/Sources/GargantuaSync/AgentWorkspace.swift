import Foundation
import GargantuaCore
import SwiftUI

/// A tab retains its selection and unsent drafts while another tab is visible.
/// Only display preferences and locally selected project paths enter the store.
@MainActor
public final class AgentWorkspace: ObservableObject {
    let profile: ProfileID
    @Published public private(set) var provider = AgentProvider.codex
    private var savedDrafts: [AgentProvider: [String: String]] = [:]
    private let client: any AgentServing
    private var version = UUID()
    private var drafts: [String: String] = [:]

    @Published private(set) var peer: String?
    @Published private(set) var projects: [AgentProject] = []
    @Published private(set) var visibility = AgentVisibility()
    @Published private(set) var projectID: String?
    @Published private(set) var sessionID: String?
    @Published private(set) var current = AgentReply()
    @Published private(set) var previous: [AgentMessage] = []
    @Published private(set) var cursor: UUID?
    @Published private(set) var busy = false
    @Published private(set) var issue: String?
    @Published private(set) var connected = false
    @Published private(set) var models: [AgentModelChoice] = []
    @Published private(set) var defaultModel: String?
    @Published var selectedModel: String?
    @Published var draft = ""
    @Published var filter = ""
    @Published var managing = false
    @Published var collapsed: Set<String> = []
    @Published var showingDetail = false

    public convenience init(profile: ProfileID, sync: CloudSyncController) {
        self.init(profile: profile, client: sync)
    }

    init(profile: ProfileID, client: any AgentServing) {
        self.profile = profile
        self.client = client
    }

    var scope: AgentScope { AgentScope(profile: profile, peer: peer, provider: provider) }
    var project: AgentProject? { projects.first { $0.id == projectID } }
    var session: AgentSession? { project?.sessions.first { $0.id == sessionID } }
    var catalog: [AgentProject] { visibility.projects(projects, managing: managing, filter: filter) }
    var currentModel: String? { sessionID == nil ? defaultModel : current.model }
    private var activeModel: String? { selectedModel ?? currentModel }
    var modelName: String {
        guard let id = activeModel else { return provider.usesOpenCode ? "モデルを選択" : provider.title }
        return models.first { $0.id == id }?.name ?? (provider.usesOpenCode ? AgentModelChoice.hiddenRoute(id).name : id)
    }

    private var readyToSend: Bool {
        (!provider.usesOpenCode || activeModel != nil)
            && connected && !busy && issue == nil && project != nil && current.session == sessionID && current.turn == nil
    }

    var canSend: Bool {
        readyToSend && draft.utf8.count <= 65_536 && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // Keep the picker on a writable key path. Older Swift compilers crash
    // when reabstracting selectProvider as an actor-isolated Binding setter.
    var providerSelection: AgentProvider {
        get { provider }
        set { selectProvider(newValue) }
    }

    public func selectProvider(_ value: AgentProvider) {
        guard value != provider else { return }
        if let key = sessionID ?? projectID { drafts[key] = draft.isEmpty ? nil : draft }
        savedDrafts[provider] = drafts
        provider = value
        resetScope()
        drafts = savedDrafts.removeValue(forKey: value) ?? [:]
    }

    func selectPeer(_ id: String?) {
        guard id != peer else { return }
        peer = id
        savedDrafts.removeAll()
        resetScope()
    }

    private func resetScope() {
        version = UUID()
        busy = false
        clearRemoteData()
        filter = ""
        managing = false
        issue = nil
        visibility = AgentVisibility()
    }

    private func clearRemoteData() {
        connected = false
        cursor = nil
        drafts = [:]
        draft = ""
        projects = []
        models = []
        defaultModel = nil
        collapsed = []
        select(nil, session: nil)
    }

    private func select(_ project: String?, session: String?) {
        if let key = sessionID ?? projectID { drafts[key] = draft.isEmpty ? nil : draft }
        projectID = project
        selectedModel = nil
        sessionID = session
        current = AgentReply()
        previous = []
        draft = (session ?? project).flatMap { drafts.removeValue(forKey: $0) } ?? ""
        showingDetail = project != nil
        if let project { collapsed.remove(project) }
    }

    private func check(_ token: UUID) throws {
        try Task.checkCancellation()
        guard token == version else { throw CancellationError() }
    }

    private func report(_ error: Error, token: UUID) {
        guard token == version, !(error is CancellationError) else { return }
        if let problem = error as? AgentProblem {
            if ["denied", "offline", "notInstalled", "disabled", "signIn"].contains(problem.code) { clearRemoteData() }
            issue = problem.localizedDescription
        } else if let message = error as? DeviceIssue {
            issue = message.message
        } else {
            issue = "操作を完了できませんでした。接続先とプロジェクトを確認してください。"
        }
    }

    private func run(_ block: (UUID) async throws -> Void) async {
        guard !busy else { return }
        let token = UUID()
        version = token
        busy = true
        issue = nil
        defer { if token == version { busy = false } }
        do { try await block(token) } catch { report(error, token: token) }
    }

    private func request(_ action: AgentAction, token: UUID) async throws -> AgentReply {
        let reply = try await client.agent(action, in: scope)
        try check(token)
        if let error = reply.error { throw AgentProblem(code: error, provider: provider) }
        return reply
    }

    func load(more: Bool = false) async {
        await run { token in
            let choices = try await client.visibility(in: scope, shared: nil, item: nil, hidden: nil)
            try check(token)
            visibility = choices
            if !isVisible { select(nil, session: nil) }
            let list = try await request(AgentAction(kind: .list, cursor: more ? cursor : nil), token: token)
            merge(list, replacing: !more)
            guard !more, let projectID else { return }
            if project == nil || !isVisible || (sessionID != nil && session == nil) {
                select(nil, session: nil)
            } else if let sessionID {
                try await read(sessionID, token: token)
            } else {
                collapsed.remove(projectID)
            }
        }
    }

    private func merge(_ list: AgentReply, replacing: Bool) {
        if replacing {
            models = list.models ?? []
            defaultModel = list.defaultModel
            if let selectedModel, !models.contains(where: { $0.id == selectedModel }) { self.selectedModel = nil }
        }
        var items = replacing ? [] : projects
        for project in list.projects {
            if let index = items.firstIndex(where: { $0.id == project.id }) {
                let existing = Set(items[index].sessions.map(\.id))
                items[index].sessions += project.sessions.filter { !existing.contains($0.id) }
            } else {
                items.append(project)
            }
        }
        // A refresh starts at the most recent page. Keep the selected row if
        // it came from an older page, then re-read its session from the host.
        if replacing, list.cursor != nil, let project, isVisible {
            let selected = session
            if let index = items.firstIndex(where: { $0.id == project.id }) {
                if let selected, !items[index].sessions.contains(where: { $0.id == selected.id }) {
                    items[index].sessions.append(selected)
                }
            } else {
                var retained = project
                retained.sessions = selected.map { [$0] } ?? []
                items.append(retained)
            }
        }
        projects = items
        cursor = list.cursor
        connected = true
    }

    private var isVisible: Bool {
        if let projectID, visibility.hidden.contains(projectID) { return false }
        if let sessionID, visibility.hidden.contains("s-" + sessionID) { return false }
        return true
    }

    func display(shared: Bool? = nil, item: String? = nil, hidden: Bool? = nil) async {
        await run { token in
            let choices = try await client.visibility(in: scope, shared: shared, item: item, hidden: hidden)
            try check(token)
            visibility = choices
            if !isVisible { select(nil, session: nil) }
        }
    }

    func add(_ path: String) async {
        await run { token in
            let id = try await client.addAgentProject(path, in: scope)
            try check(token)
            if visibility.hidden.contains(id) {
                let choices = try await client.visibility(in: scope, shared: nil, item: id, hidden: false)
                try check(token)
                visibility = choices
            }
            let list = try await request(AgentAction(kind: .list), token: token)
            merge(list, replacing: true)
            filter = ""
            managing = false
            select(id, session: nil)
        }
    }

    func newSession(_ id: String) {
        guard !busy, !visibility.hidden.contains(id), projects.contains(where: { $0.id == id }) else { return }
        version = UUID()
        issue = nil
        managing = false
        select(id, session: nil)
    }

    func open(_ project: String, session id: String) async {
        guard !visibility.hidden.contains(project), !visibility.hidden.contains("s-" + id) else { return }
        await run { token in
            select(project, session: id)
            try await read(id, token: token)
        }
    }

    private func read(_ id: String, token: UUID) async throws {
        let reply = try await request(AgentAction(kind: .read, session: id), token: token)
        previous = []
        update(reply)
    }

    func older() async {
        guard let sessionID, let before = current.before else { return }
        await run { token in
            let reply = try await request(AgentAction(kind: .read, session: sessionID, before: before), token: token)
            previous = reply.messages + previous
            current.before = reply.before
        }
    }

    func send() async {
        guard canSend, let projectID else { return }
        let text = draft
        // Pin the displayed route even if another device changes the PC default.
        let requested = provider.usesOpenCode ? activeModel : selectedModel
        await run { token in
            let reply = try await request(AgentAction(kind: .send, project: projectID, session: sessionID, text: text, model: requested), token: token)
            selectedModel = nil
            if draft == text { draft = "" }
            if let id = reply.session, let index = projects.firstIndex(where: { $0.id == projectID }),
               !projects[index].sessions.contains(where: { $0.id == id }) {
                let title = String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(80))
                projects[index].sessions.insert(AgentSession(id: id, title: title, updatedAt: Int64(Date().timeIntervalSince1970),
                                                              running: reply.turn != nil), at: 0)
            }
            previous = []
            update(reply)
        }
    }

    func stop() async {
        guard let sessionID, let turn = current.turn, current.observing != true else { return }
        await run { token in
            update(try await request(AgentAction(kind: .interrupt, session: sessionID, turn: turn), token: token))
        }
    }

    func decide(_ id: UUID, accept: Bool) async {
        guard let sessionID, current.approval?.id == id else { return }
        await run { token in
            update(try await request(AgentAction(kind: .decide, session: sessionID, approval: id, accept: accept), token: token))
        }
    }

    private func update(_ reply: AgentReply) {
        var next = reply
        if !previous.isEmpty { next.before = current.before }
        if current != next { current = next }
        if sessionID != reply.session { sessionID = reply.session }
        if let p = projects.firstIndex(where: { $0.id == projectID }),
           let s = projects[p].sessions.firstIndex(where: { $0.id == sessionID }),
           projects[p].sessions[s].running != (reply.turn != nil) {
            projects[p].sessions[s].running = reply.turn != nil
        }
    }

    /// Poll only while an active turn is on screen. Dropping a tab does not
    /// send interrupt, and a late reply cannot replace a different selection.
    func follow() async {
        while !Task.isCancelled, let sessionID, current.turn != nil {
            do { try await Task.sleep(for: .milliseconds(550)) } catch { break }
            guard !busy, sessionID == self.sessionID, current.turn != nil else { continue }
            let token = version
            do {
                update(try await request(AgentAction(kind: .read, session: sessionID), token: token))
            } catch is CancellationError {
                continue
            } catch {
                report(error, token: token)
                break
            }
        }
    }
}

struct AgentProblem: LocalizedError {
    let code: String
    let provider: AgentProvider
    var errorDescription: String? {
        switch code {
        case "notInstalled": "PC の「設定 → グローバル → エージェントハーネス」で \(provider.title) をインストールしてください。"
        case "disabled": "PC のエージェントハーネス設定で \(provider.title) をオンにしてください。"
        case "signIn": provider.usesOpenCode
            ? "PC の「エージェントハーネス」設定で OpenCode の接続先を確認してください。"
            : "PC のエージェントハーネス設定で \(provider.title) にログインしてください。"
        case "unsupported": "PC のエージェントハーネス設定で \(provider.title) を更新してください。"
        case "offline": "PC で Gargantua を起動し、同じ LAN または VPN で接続して同期してください。"
        case "denied": "この操作は許可されていません。PC で「自分の端末」として登録してください。一時共有ではエージェントを使えません。"
        case "invalidModel": "指定したモデルや設定は使えません。PC のエージェントハーネス設定を確認し、一覧を更新してください。"
        case "invalidProject": "PC でプロジェクトのフォルダを確認してください。"
        case "unconfirmed": "送信結果を確認できません。再送する前に一覧を更新し、履歴を確認してください。"
        case "busy": "処理中です。しばらく待ってからもう一度お試しください。"
        case "stale": "セッションの状態が変わりました。一覧を更新してください。"
        default: "PC の \(provider.title) に接続できません。インストールとログインの状態を確認してください。"
        }
    }
}

#if os(macOS)
/// The customizable transcript never receives a provider credential, project
/// path, permission request, or an operation to answer a permission request.
extension AgentWorkspace {
    private var visibleProjects: [AgentProject] {
        visibility.projects(projects, managing: false, filter: "")
    }

    private func conversationKey(_ id: String) -> String {
        "\(provider.rawValue).\(peer ?? "local").\(id)"
    }

    public var desktopTurn: String? { issue == nil ? current.turn : nil }
    public var desktopApproval: UUID? { current.approval?.id }

    public var desktopSession: String {
        conversationKey(sessionID ?? "new.\(projectID ?? "")")
    }

    public var desktopDisplay: [String: Any] {
        let entries = visibleProjects.flatMap { project in
            [["id": conversationKey("new.\(project.id)"), "title": project.name, "kind": "project"]] +
                project.sessions.map { ["id": conversationKey($0.id), "title": $0.title, "kind": "conversation"] }
        }
        let currentName = currentModel.map { id in
            models.first { $0.id == id }?.name ?? AgentModelChoice.hiddenRoute(id).name
        }
        let initial = currentName.map { "変更しない（\($0)）" } ?? (provider.usesOpenCode ? "モデルを選択" : "既定のモデル")
        let choices: [[String: String]] = models.isEmpty ? [] : [["id": "", "title": initial]] + models.map {
            ["id": $0.id, "title": $0.name, "provider": $0.llmProvider?.name ?? ""]
        }
        let messages = (previous + current.messages).suffix(600).map {
            ["role": $0.role.rawValue, "text": $0.text]
        }
        let status = issue ?? (busy ? "更新中…" : current.turn == nil ? modelName : "実行中…")
        return [
            "title": session?.title ?? project?.name ?? provider.title, "session": desktopSession,
            "provider": provider.rawValue, "providers": AgentProvider.allCases.map { ["id": $0.rawValue, "title": $0.title] },
            "canChooseProvider": desktopIdle, "canLoadMore": canLoadMore, "canLoadEarlier": canLoadEarlier,
            "draftSession": conversationKey("new.\(projectID ?? "")"),
            "items": entries, "messages": messages, "status": status, "canSend": readyToSend,
            "models": choices, "model": selectedModel ?? "", "canChooseModel": canChooseDesktopModel,
            "canStop": !busy && current.turn != nil && current.observing != true
        ]
    }

    public func loadDesktop() async { await load() }
    public func followDesktop() async { await follow() }

    private var desktopIdle: Bool {
        !busy && current.turn == nil && current.approval == nil && current.observing != true
    }

    private var canChooseDesktopModel: Bool { !models.isEmpty && desktopIdle }
    private var canLoadMore: Bool { desktopIdle && cursor != nil }
    private var canLoadEarlier: Bool {
        desktopIdle && sessionID != nil && current.before != nil && previous.count + current.messages.count < 600
    }

    public func chooseDesktopProvider(_ id: String, session: String) async {
        guard session == desktopSession, desktopIdle,
              let choice = AgentProvider(rawValue: id), provider != choice else { return }
        selectProvider(choice)
        await load()
    }

    public func loadMoreDesktop(session: String) async {
        guard session == desktopSession, canLoadMore else { return }
        await load(more: true)
    }

    public func loadEarlierDesktop(session: String) async {
        guard session == desktopSession, canLoadEarlier else { return }
        await older()
    }

    public func chooseDesktopModel(_ id: String, session: String) {
        guard session == desktopSession, canChooseDesktopModel,
              id.isEmpty || models.contains(where: { $0.id == id }) else { return }
        selectedModel = id.isEmpty ? nil : id
    }

    public func chooseDesktopConversation(_ key: String) async {
        for project in visibleProjects {
            if key == conversationKey("new.\(project.id)") {
                newSession(project.id)
                return
            }
            if let chat = project.sessions.first(where: { conversationKey($0.id) == key }) {
                await open(project.id, session: chat.id)
                return
            }
        }
    }

    public func beginDesktopConversation() -> Bool {
        guard let id = projectID ?? visibleProjects.first?.id else { return false }
        newSession(id)
        return true
    }

    public func submitDesktop(_ text: String, session: String) async {
        guard session == desktopSession, readyToSend, text.utf8.count <= 65_536,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        draft = text
        await send()
    }

    public func stopDesktop(session: String) async {
        guard session == desktopSession else { return }
        await stop()
    }
}
#endif

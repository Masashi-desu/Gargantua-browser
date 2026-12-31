import Foundation
import GargantuaCore
import XCTest
@testable import GargantuaSync

@MainActor
private final class AgentFixture: AgentServing {
    let project = AgentProject(id: "p-repo", name: "Repository", location: "/Work/Repository", sessions: [
        AgentSession(id: "first", title: "Build settings", updatedAt: 501, running: false),
        AgentSession(id: "second", title: "Docs", updatedAt: 500, running: false)
    ])
    var prefs = AgentVisibility()
    var actions: [AgentAction] = []
    var nextError: String?
    var stagedList: AgentReply?
    var stagedRead: AgentReply?
    let approval = AgentApproval(id: UUID(), description: "pwd")
    var pending: CheckedContinuation<Void, Never>?
    var delay = false

    func addAgentProject(_ path: String, in scope: AgentScope) async throws -> String { project.id }

    func visibility(in scope: AgentScope, shared: Bool?, item: String?, hidden: Bool?) async throws -> AgentVisibility {
        if let shared { prefs.shared = shared }
        if let item, let hidden {
            if hidden { prefs.hidden.insert(item) } else { prefs.hidden.remove(item) }
        }
        return prefs
    }

    func agent(_ action: AgentAction, in scope: AgentScope) async throws -> AgentReply {
        actions.append(action)
        if let error = nextError { nextError = nil; return AgentReply(error: error) }
        if delay { await withCheckedContinuation { pending = $0 } }
        switch action.kind {
        case .list: return stagedList ?? AgentReply(projects: [project])
        case .read: return stagedRead ?? AgentReply(session: action.session, messages: [AgentMessage(role: .assistant, text: "Previous")])
        case .send:
            return AgentReply(session: action.session ?? "new", messages: [AgentMessage(role: .user, text: action.text ?? "")],
                              turn: "running", approval: approval)
        case .interrupt, .decide: return AgentReply(session: action.session)
        }
    }
}

@MainActor
final class AgentTests: XCTestCase {
    func testOpenCodeModelsShareOneWorkspaceAndSearchByService() async throws {
        XCTAssertEqual(AgentProvider.allCases.map(\.rawValue), ["codex", "grok", "opencode"])
        let model = AgentWorkspace(profile: ProfileID(), client: AgentFixture())
        model.selectPeer("paired-pc")
        model.selectProvider(.opencode)
        await model.load()
        model.newSession("p-repo")
        model.draft = "同じプロジェクト"
        let first = AgentModelChoice(id: "groq/openai/gpt-oss-20b", name: "GPT-OSS 20B",
                                     llmProvider: .init(id: "groq", name: "Groq"), namespace: "openai")
        let second = AgentModelChoice(id: "openrouter/google/gemma-4-31b-it:free", name: "Gemma 4 31B:free",
                                      llmProvider: .init(id: "openrouter", name: "OpenRouter"), namespace: "google")
        XCTAssertTrue(first.matches("groQ 20b"))
        XCTAssertTrue(second.matches("gemma :free"))
        XCTAssertFalse(first.matches("openrouter"))
        XCTAssertEqual(first.llmProvider?.id, OpenCodeService.groq.rawValue)
        XCTAssertEqual(second.llmProvider?.id, OpenCodeService.openrouter.rawValue)
        XCTAssertFalse(AgentModelChoice(id: "groq/openai/gpt-oss-120b", name: "GPT-OSS 120B").matches("20B"))
        for id in [first.id, second.id] {
            model.selectedModel = id
            XCTAssertEqual(model.scope.provider, .opencode)
            XCTAssertEqual(model.scope.peer, "paired-pc")
            XCTAssertEqual(model.projectID, "p-repo")
            XCTAssertEqual(model.draft, "同じプロジェクト")
        }
        model.selectProvider(.grok)
        model.selectProvider(.opencode)
        await model.load()
        model.newSession("p-repo")
        XCTAssertEqual(model.draft, "同じプロジェクト")
        model.selectPeer("other-pc")
        XCTAssertTrue(model.draft.isEmpty)
    }

    func testModelSectionsKeepRoutesDistinctAndDoNotParseDisplayLabels() throws {
        let data = Data(#"""
        [
          {"id":"groq/openai/gpt-oss-20b","name":"GPT-OSS 20B","llmProvider":{"id":"groq","name":"Groq"},"namespace":"openai"},
          {"id":"openrouter/openai/gpt-oss-20b","name":"GPT-OSS 20B","llmProvider":{"id":"openrouter","name":"OpenRouter"},"namespace":"openai"},
          {"id":"groq/new","name":"New","llmProvider":{"id":"groq","name":"Groq"}},
          {"id":"company/a","name":"A","llmProvider":{"id":"company","name":"社内"}}
        ]
        """#.utf8)
        let models = try JSONDecoder().decode([AgentModelChoice].self, from: data)
        let groups = AgentModelGroup.sections(models, by: \.llmProvider)
        XCTAssertEqual(groups.map(\.id), ["groq", "openrouter", "company"])
        XCTAssertEqual(groups[0].items.map(\.name), ["GPT-OSS 20B", "New"])
        XCTAssertNotEqual(groups[0].items[0].id, groups[1].items[0].id)
        XCTAssertEqual(models.filter { $0.matches("openrouter 20b") }, [models[1]])
        XCTAssertTrue(models[3].matches("社内"))
        let hidden = AgentModelChoice.hiddenRoute("openrouter/~deepseek/deepseek-latest")
        XCTAssertEqual(hidden.llmProvider?.name, "OpenRouter")
        XCTAssertEqual(hidden.namespace, "~deepseek")
        XCTAssertEqual(hidden.name, "deepseek-latest")
        let gemini = AgentModelChoice.hiddenRoute("google/gemini-demo")
        XCTAssertEqual(gemini.llmProvider?.name, "Google")
        XCTAssertEqual(gemini.name, "gemini-demo")
    }

    func testOpenCodeSendsDisplayedProviderForDefaultAndResumedChats() async {
        let fixture = AgentFixture()
        let workspace = AgentWorkspace(profile: ProfileID(), client: fixture)
        workspace.selectPeer("paired-pc")
        workspace.selectProvider(.opencode)
        let groq = AgentModelChoice(id: "groq/openai/gpt-oss-20b", name: "GPT-OSS 20B",
                                    llmProvider: .init(id: "groq", name: "Groq"))
        let router = AgentModelChoice(id: "openrouter/openai/gpt-oss-20b", name: "GPT-OSS 20B",
                                      llmProvider: .init(id: "openrouter", name: "OpenRouter"))
        fixture.stagedList = AgentReply(projects: [fixture.project], models: [groq, router], defaultModel: groq.id)
        await workspace.load()
        workspace.newSession("p-repo")
        XCTAssertEqual(workspace.currentModel, groq.id)
        workspace.draft = "new"
        await workspace.send()
        XCTAssertEqual(fixture.actions.last?.model, groq.id)
        await workspace.stop()
        fixture.stagedRead = AgentReply(session: "first", model: router.id)
        await workspace.open("p-repo", session: "first")
        XCTAssertEqual(workspace.currentModel, router.id)
        XCTAssertEqual(workspace.modelName, groq.name)
        workspace.draft = "resume"
        await workspace.send()
        XCTAssertEqual(fixture.actions.last?.model, router.id)
    }

    func testPCModelMenuSelectionDoesNotFollowOtherSessionsOrHosts() async {
        let fixture = AgentFixture()
        let model = AgentWorkspace(profile: ProfileID(), client: fixture)
        let primary = AgentModelChoice(id: "p", name: "Primary")
        let other = AgentModelChoice(id: "s", name: "Secondary")
        fixture.stagedList = AgentReply(projects: [fixture.project], models: [primary, other], defaultModel: "p")
        await model.load()
        model.newSession("p-repo")
        XCTAssertEqual(model.modelName, "Primary")
        model.selectedModel = "s"
        XCTAssertEqual(model.modelName, "Secondary")
        model.draft = "new chat"
        await model.send()
        XCTAssertEqual(fixture.actions.last?.model, "s")
        XCTAssertNil(model.selectedModel)
        await model.stop()
        fixture.stagedRead = AgentReply(session: "first", model: "s")
        await model.open("p-repo", session: "first")
        XCTAssertEqual(model.modelName, "Secondary")
        model.draft = "continue"
        await model.send()
        XCTAssertNil(fixture.actions.last?.model)
        await model.stop()
        model.selectedModel = "s"
        model.newSession("p-repo")
        XCTAssertNil(model.selectedModel)
        model.selectedModel = "s"
        fixture.stagedList = AgentReply(projects: [fixture.project], models: [primary])
        await model.load()
        XCTAssertNil(model.selectedModel)
        XCTAssertNil(model.defaultModel)
        XCTAssertEqual(model.models, [primary])
        model.selectedModel = "p"
        model.selectProvider(.grok)
        XCTAssertTrue(model.models.isEmpty)
        XCTAssertNil(model.selectedModel)
        await model.load()
        model.selectedModel = "p"
        model.selectPeer("different-pc")
        XCTAssertTrue(model.models.isEmpty)
        XCTAssertNil(model.selectedModel)
    }

    #if os(macOS)
    func testProviderIconsAreBundledForBothAppearances() {
        for provider in AgentProvider.allCases {
            XCTAssertNotNil(ProviderArtwork.image(provider, scheme: .light))
            XCTAssertNotNil(ProviderArtwork.image(provider, scheme: .dark))
        }
    }

    func testKeyRegistrationIsSpecificToTheSelectedService() throws {
        let groq = "gsk_offline_test_placeholder"
        let router = "sk-or-v1-offline_test_placeholder"
        let google = "AQ.offline_test_placeholder"
        for (provider, valid, wrong) in [(OpenCodeService.groq, groq, router), (.openrouter, router, groq),
                                          (.google, google, router)] {
            XCTAssertNotNil(ProviderArtwork.image(id: provider.rawValue, scheme: .light))
            XCTAssertNotNil(ProviderArtwork.image(id: provider.rawValue, scheme: .dark))
            XCTAssertTrue(provider.acceptsKey(valid))
            for invalid in [wrong, valid + "\n", valid + " ", valid + "?", valid + String(repeating: "x", count: provider == .google ? 4097 : 257)] {
                XCTAssertFalse(provider.acceptsKey(invalid))
            }
            XCTAssertEqual(provider.keysPage.scheme, "https")
            XCTAssertEqual(provider.guide.host(), provider.termsPage.host())
        }
        var prefs = ProviderPreferences()
        XCTAssertEqual(prefs.workMode, "build")
        prefs.workMode = "build"
        XCTAssertEqual(prefs.mode, "build")
        prefs.workMode = "plan"
        XCTAssertEqual(prefs.mode, "plan")
        prefs.select("groq/openai/gpt-oss-20b")
        prefs.effort = "low"
        XCTAssertEqual(try JSONDecoder().decode(ProviderPreferences.self, from: JSONEncoder().encode(prefs)), prefs)
    }

    func testOpenCodeRegistrationRequiresConsentAndKeySupportForEachConnection() throws {
        let status = try JSONDecoder().decode(ProviderStatus.self, from: Data("""
        {"provider":"opencode","enabled":true,"canInstall":false,"preferences":{"visibility":{},"custom":[]},
         "connections":{"discontinued":"managed","external":"external"},
         "integrations":[
            {"id":"google","name":"Google","acceptsKey":true,"cliLogin":false},
            {"id":"oauth","name":"Another","acceptsKey":false,"cliLogin":true},
            {"id":"deepseek","name":"DeepSeek","acceptsKey":true,"cliLogin":false}
         ]}
        """.utf8))
        let items = status.openCodeIntegrations
        XCTAssertEqual(items.map(\.id), ["oauth", "deepseek", "discontinued", "external", "google"])
        XCTAssertEqual(items.filter { $0.matches("google gemini api") }.map(\.id), ["google"])
        XCTAssertEqual(items.filter { $0.matches("AI Studio") }.map(\.id), ["google"])
        XCTAssertEqual(items.filter { $0.matches("oauth") }.map(\.id), ["oauth"])
        let choices = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let google = try XCTUnwrap(choices["google"])
        XCTAssertEqual(google.title, "Google AI Studio")
        XCTAssertEqual(google.service?.keysPage.host(), "aistudio.google.com")
        XCTAssertTrue(google.valid("AIza_offline_test_placeholder"))
        XCTAssertTrue(google.valid("AQ." + String(repeating: "k", count: 300)))
        XCTAssertFalse(google.valid("AQ.short"))
        XCTAssertFalse(try XCTUnwrap(choices["discontinued"]).acceptsKey)
        XCTAssertNotNil(choices["external"])
        XCTAssertFalse(try XCTUnwrap(choices["oauth"]).valid("local_test_placeholder"))
        let other = try XCTUnwrap(choices["deepseek"])
        XCTAssertFalse(other.valid("AQ.offline_test_placeholder"))
        for (item, secret) in [(google, "AQ.offline_test_placeholder"), (other, "sk-test-placeholder")] {
            XCTAssertNil(ProviderRegistration(service: item, path: "/opt/bin/opencode", key: secret, accepted: false))
            let entry = try XCTUnwrap(ProviderRegistration(service: item, path: "/opt/bin/opencode",
                                                           key: secret, accepted: true))
            XCTAssertEqual(entry.service.id, item.id)
        }
    }

    func testOpenCodeVariantsAreIndependentChoicesInTheSameGroup() throws {
        let provider = AgentLLMProvider(id: "openrouter", name: "OpenRouter")
        let standard = ProviderModel(id: "openrouter/example/sample", name: "Sample", llmProvider: provider)
        let tagged = ProviderModel(id: "openrouter/example/sample:free", name: "Sample:free", llmProvider: provider)
        for (selected, other) in [(standard, tagged), (tagged, standard)] {
            var prefs = ProviderPreferences()
            let items = prefs.catalog([selected, other])
            let groups = AgentModelGroup.sections(items.map(\.choice), by: \.llmProvider)
            XCTAssertEqual(groups.count, 1)
            XCTAssertEqual(groups.first?.items.map(\.id), [selected.id, other.id])
            XCTAssertEqual(items.filter { $0.choice.matches(":free") }.map(\.id), [tagged.id])
            XCTAssertNil(prefs.model)
            XCTAssertTrue(items.allSatisfy(prefs.visible))
            prefs.select(selected.id)
            prefs.setVisible(false, for: other)
            XCTAssertEqual(prefs.model, selected.id)
            XCTAssertEqual(items.filter(prefs.visible).map(\.id), [selected.id])
        }
    }

    func testModelDefaultsFollowVisibilityAndClearDependentOptions() throws {
        var prefs = ProviderPreferences()
        let model = ProviderModel(id: "hidden", name: "An optional model", hidden: true)
        XCTAssertFalse(prefs.visible(model))
        prefs.setVisible(true, for: model)
        XCTAssertTrue(prefs.visible(model))
        prefs.select(model.id)
        prefs.effort = "high"
        prefs.contextWindow = 32_000
        prefs.rules = "reply in Japanese"
        let data = try JSONEncoder().encode(prefs)
        XCTAssertEqual(try JSONDecoder().decode(ProviderPreferences.self, from: data), prefs)
        prefs.setVisible(false, for: model)
        XCTAssertFalse(prefs.visible(model))
        XCTAssertTrue(prefs.visibility.isEmpty)
        XCTAssertNil(prefs.model)
        XCTAssertNil(prefs.effort)
        XCTAssertNil(prefs.contextWindow)
        XCTAssertEqual(prefs.rules, "reply in Japanese")
        for id in ["", "--flags", "a..b", "file://path", "a b", "a\nb", String(repeating: "a", count: 193)] {
            XCTAssertFalse(prefs.canAdd(id))
        }
        XCTAssertTrue(prefs.canAdd("local/test-1:2"))
        prefs.custom = ["local/test-1:2", model.id]
        XCTAssertEqual(prefs.catalog([model]).map(\.id), [model.id, "local/test-1:2"])
        let filtered = [ProviderModel(id: "local/test-1:2", name: "Custom")]
        prefs.toggleAll(filtered)
        XCTAssertFalse(prefs.visible(filtered[0]))
        prefs.toggleAll(filtered)
        XCTAssertTrue(prefs.visible(filtered[0]))
        XCTAssertFalse(prefs.visible(model))
        prefs.select("local/test-1:2")
        prefs.serviceTier = "priority"
        prefs.remove("local/test-1:2")
        XCTAssertNil(prefs.model)
        XCTAssertNil(prefs.serviceTier)
    }
    #endif

    func testHiddenItemsCanBeRecoveredAndSearchDoesNotExposeThem() async {
        let fixture = AgentFixture()
        let model = AgentWorkspace(profile: ProfileID(), client: fixture)
        await model.load()
        await model.open("p-repo", session: "first")
        await model.display(shared: false)
        await model.display(item: "s-first", hidden: true)
        XCTAssertNil(model.sessionID)
        XCTAssertTrue(model.current.messages.isEmpty)
        model.filter = "Build"
        XCTAssertTrue(model.catalog.isEmpty)
        model.managing = true
        XCTAssertEqual(model.catalog.first?.sessions.first?.id, "first")
        model.filter = ""
        await model.display(item: "p-repo", hidden: true)
        model.managing = false
        XCTAssertTrue(model.catalog.isEmpty)
        await model.display(item: "p-repo", hidden: false)
        XCTAssertEqual(model.catalog.first?.sessions.map(\.id), ["second"])
        XCTAssertEqual(fixture.actions.map(\.kind), [.list, .read])
    }

    func testDraftsAreScopedAndApprovalUsesCurrentTurnOnly() async {
        let fixture = AgentFixture()
        let model = AgentWorkspace(profile: ProfileID(), client: fixture)
        await model.load()
        await model.open("p-repo", session: "first")
        model.draft = "message one"
        await model.open("p-repo", session: "second")
        XCTAssertEqual(model.draft, "")
        await model.open("p-repo", session: "first")
        XCTAssertEqual(model.draft, "message one")
        await model.send()
        XCTAssertEqual(fixture.actions.last?.session, "first")
        XCTAssertEqual(model.draft, "")
        XCTAssertFalse(model.canSend)
        await model.decide(UUID(), accept: true)
        XCTAssertEqual(fixture.actions.last?.kind, .send)
        await model.decide(fixture.approval.id, accept: false)
        XCTAssertEqual(fixture.actions.last?.accept, false)
        model.newSession("p-repo")
        XCTAssertNil(model.session)
        model.draft = "second request"
        await model.send()
        XCTAssertNil(fixture.actions.last?.session)
        XCTAssertEqual(model.session?.id, "new")
        await model.stop()
        XCTAssertEqual(fixture.actions.last?.turn, "running")
        XCTAssertNil(model.current.turn)
        fixture.nextError = "denied"
        await model.load()
        XCTAssertTrue(model.projects.isEmpty)
        XCTAssertNil(model.sessionID)
        XCTAssertFalse(model.connected)
    }

    func testPaginatedRefreshKeepsTheOpenConversationAndDraft() async {
        let fixture = AgentFixture()
        let model = AgentWorkspace(profile: ProfileID(), client: fixture)
        await model.load()
        await model.open("p-repo", session: "second")
        model.draft = "continue"
        fixture.stagedList = AgentReply(projects: [], cursor: UUID())
        await model.load()
        XCTAssertEqual(model.session?.id, "second")
        XCTAssertEqual(model.project?.sessions.count, 1)
        XCTAssertEqual(model.draft, "continue")
        XCTAssertTrue(model.canSend)
        fixture.stagedList = nil
        await model.load(more: true)
        XCTAssertEqual(model.project?.sessions.count, 2)
        XCTAssertNil(model.cursor)
    }

    func testUnconfirmedReadAndOtherDevicesTurnAreNotActionable() async {
        let fixture = AgentFixture()
        let model = AgentWorkspace(profile: ProfileID(), client: fixture)
        await model.load()
        fixture.nextError = "stale"
        await model.open("p-repo", session: "first")
        model.draft = "do not send"
        await model.send()
        XCTAssertFalse(model.canSend)
        XCTAssertNotNil(model.issue)
        XCTAssertEqual(fixture.actions.last?.kind, .read)
        fixture.stagedRead = AgentReply(session: "first", turn: "other-device", observing: true)
        await model.load()
        XCTAssertTrue(model.current.observing == true)
        await model.stop()
        XCTAssertEqual(fixture.actions.last?.kind, .read)
        XCTAssertFalse(model.canSend)
        fixture.stagedRead = nil
        await model.load()
        XCTAssertTrue(model.canSend)
    }

    func testProviderSwitchIsolatesDraftsAndDropsOldResults() async {
        let fixture = AgentFixture()
        let model = AgentWorkspace(profile: ProfileID(), client: fixture)
        await model.load()
        await model.open("p-repo", session: "first")
        model.draft = "Codex draft"
        model.providerSelection = .grok
        XCTAssertEqual(model.provider, .grok)
        XCTAssertTrue(model.current.messages.isEmpty)
        XCTAssertTrue(model.catalog.isEmpty)
        await model.load()
        await model.open("p-repo", session: "first")
        XCTAssertEqual(model.draft, "")
        model.draft = "Grok draft"
        fixture.delay = true
        let loading = Task { await model.load() }
        while fixture.pending == nil { await Task.yield() }
        model.selectProvider(.codex)
        XCTAssertEqual(model.providerSelection, .codex)
        fixture.pending?.resume()
        await loading.value
        XCTAssertFalse(model.busy)
        XCTAssertTrue(model.projects.isEmpty)
        fixture.delay = false
        await model.load()
        await model.open("p-repo", session: "first")
        XCTAssertEqual(model.draft, "Codex draft")
        model.selectProvider(.grok)
        fixture.nextError = "notInstalled"
        await model.load()
        XCTAssertTrue(model.issue?.contains("Grok Build") == true)
    }

    func testLateResultsAreDiscardedWhenSwitchingHosts() async {
        let fixture = AgentFixture()
        let model = AgentWorkspace(profile: ProfileID(), client: fixture)
        model.selectPeer("1234567890abcdef")
        fixture.delay = true
        let loading = Task { await model.load() }
        while fixture.pending == nil { await Task.yield() }
        model.selectPeer("1234567890fedcba")
        fixture.pending?.resume()
        await loading.value
        XCTAssertFalse(model.busy)
        XCTAssertFalse(model.connected)
        XCTAssertTrue(model.projects.isEmpty)
    }
}

#if os(macOS)
import AppKit
import Combine
import GargantuaCore

extension DesktopServiceSettings {
    public func providerSettings(_ doc: DesktopSettingsDocument, workspace: AgentWorkspace?,
                                 open: @escaping @MainActor (AgentProvider) -> Void) {
        guard let selected = provider else { return }
        if self.workspace !== workspace {
            self.workspace = workspace
            workspaceObservation = workspace?.objectWillChange.sink { [notify] in notify() }
        }
        doc.summary = "この Mac のハーネスはすべてのプロフィールで利用できます。"
        doc.group("harness", "ハーネス", icon: "agent")
        let choices = AgentProvider.allCases.map { ($0.rawValue, $0.title) }
        let checked = manager.checked[selected].map { "確認日時 \($0.formatted())" } ?? ""
        doc.row("使用するハーネス", checked, controls: [
            doc.select("ハーネス", selected.rawValue, choices) {
                self.provider = AgentProvider(rawValue: $0)
                self.addingConnection = false
                self.modelFilter = ""
                self.connectionFilter = ""
            },
            doc.button("再確認", enabled: manager.running.isEmpty) { self.manager.refresh(self.profile) }
        ])
        let operation = manager.running[selected]
        if let operation {
            let cancel = doc.button("キャンセル") { self.manager.cancel(selected) }
            doc.row(operation.progress, controls: operation == .login ? [cancel] : [])
        }
        if let notice = manager.failures[selected] ?? manager.notices[selected] { doc.row(notice) }
        guard let status = manager.statuses[selected] else {
            if operation == nil && manager.failures[selected] == nil { doc.row("ハーネスを確認しています…") }
            return
        }
        let ready = operation == nil
        let info = [status.summary, status.signedIn == true ? status.accountLabel : nil, status.version.map { "v\($0)" }]
            .compactMap { $0 }.joined(separator: " · ")
        let enable = ProviderAction.enable(!status.enabled)
        doc.row(selected.title, info, controls: [
            doc.toggle("使用する", status.enabled, enabled: ready, confirm: enable.explanation(selected, path: status.path)) { [manager, profile] _ in
                manager.start(enable, provider: selected, profile: profile)
            }
        ])
        guard status.enabled else { return }
        func action(_ command: ProviderAction) -> DesktopSettingsDocument.Control {
            let explanation = command.explanation(selected, path: status.path)
            return doc.button(command.label, enabled: ready, confirm: explanation.isEmpty ? nil : explanation) { [manager, profile] in
                manager.start(command, provider: selected, profile: profile)
            }
        }
        var setup: [DesktopSettingsDocument.Control] = []
        if status.canInstall { setup.append(action(.install)) }
        if status.path != nil, !status.canInstall {
            let canOpen = selected.usesOpenCode ? status.models?.isEmpty == false : status.signedIn != false && status.error == nil
            if canOpen { setup.append(doc.button("チャットを開く", kind: "link", enabled: ready) { open(selected) }) }
            if !selected.usesOpenCode { setup.append(action(.login)) }
            if let path = status.bundlePath {
                setup.append(doc.button("付属元のアプリを開く", enabled: ready) { NSWorkspace.shared.open(URL(fileURLWithPath: path)) })
            } else { setup.append(action(.update)) }
        }
        setup.append(doc.button("公式のセットアップ手順", kind: "link") { NSWorkspace.shared.open(selected.guide) })
        doc.row("セットアップ", controls: setup)
        var pathActions = [doc.button("選択…", kind: "secure", enabled: ready) { [manager, profile] in
            let panel = NSOpenPanel()
            panel.message = "\(selected.title) の実行ファイルを選んでください。"
            guard panel.runModal() == .OK, let path = panel.url?.path else { return }
            let action = ProviderAction.executable(path)
            let prompt = NSAlert()
            prompt.messageText = "\(selected.title) の実行ファイルを変更しますか？"
            prompt.informativeText = action.explanation(selected, path: status.path)
            prompt.addButton(withTitle: "変更")
            prompt.addButton(withTitle: "キャンセル")
            if prompt.runModal() == .alertFirstButtonReturn { manager.start(action, provider: selected, profile: profile) }
        }]
        if status.executable != nil { pathActions.append(action(.executable(nil))) }
        doc.row("実行ファイル", status.executable ?? status.path ?? "自動検出", controls: pathActions)
        if let config = status.config {
            doc.row("設定ファイル", config, controls: [
                doc.button("フォルダを開く") { NSWorkspace.shared.open(URL(fileURLWithPath: config).deletingLastPathComponent()) }
            ])
        }
        if let workspace, workspace.provider == selected {
            projectSettings(doc, workspace, open: open)
        }
        if selected.usesOpenCode && status.path != nil {
            doc.group("connections", "OpenCode の接続先", "CLIで接続する場合は /connect で接続先を選択し、完了後に再確認してください。", icon: "agent")
            doc.row("提供元", controls: [
                doc.button(addingConnection ? "設定済みのみ表示" : "接続先を追加", kind: "link") {
                    self.addingConnection.toggle()
                    self.connectionFilter = ""
                }
            ])
            if addingConnection {
                doc.row("接続先の検索", controls: [
                    doc.search("絞り込む", connectionFilter) { self.connectionFilter = $0 },
                    doc.button("クリア", kind: "link", enabled: !connectionFilter.isEmpty) { self.connectionFilter = "" }
                ])
            }
            let connections = status.openCodeIntegrations.filter {
                addingConnection ? $0.matches(connectionFilter) : status.connections?[$0.id] != nil
            }
            if connections.isEmpty { doc.row(addingConnection ? "一致する接続先がありません" : "設定済みの接続先はありません") }
            for item in connections {
                let state = status.connections?[item.id]
                var controls: [DesktopSettingsDocument.Control] = []
                if let service = item.service {
                    controls.append(doc.button(state == nil ? "キーを発行" : "キーを管理", kind: "link") {
                        NSWorkspace.shared.open(service.keysPage)
                    })
                }
                if state == "managed" {
                    controls.append(action(.disconnect(item)))
                } else if state == nil, item.acceptsKey, let path = status.path,
                          status.error == nil || status.error == "noModels" {
                    controls.append(doc.button("キーを登録…", kind: "secure", enabled: ready) { [prompts, manager, profile] in
                        prompts.present(ProviderKeyView(provider: item, path: path) { registration in
                            manager.start(.register, provider: .opencode, profile: profile, registration: registration)
                        })
                    })
                }
                doc.row(item.title, state == nil ? item.id : "接続済み · \(item.id)", key: item.id, controls: controls)
            }
        }
        if status.path != nil && (!selected.usesOpenCode || status.models?.isEmpty == false) {
            modelSettings(doc, selected, status, ready)
        }
    }

    private func modelSettings(_ doc: DesktopSettingsDocument, _ selected: AgentProvider,
                               _ status: ProviderStatus, _ ready: Bool) {
        let prefs = manager.drafts[selected] ?? status.preferences
        let models = prefs.catalog(status.models ?? [])
        let model = models.first { $0.id == prefs.model }
        @MainActor func edit(_ modify: (inout ProviderPreferences) -> Void) {
            var next = prefs
            modify(&next)
            manager.drafts[selected] = next == status.preferences ? nil : next
        }
        doc.group("preferences", "モデルの設定", "保存すると新しい会話に反映されます。", icon: "agent")
        if prefs != status.preferences {
            doc.row("未保存の変更", controls: [
                doc.button("保存", kind: "primary", enabled: ready) { [manager, profile] in
                    manager.start(.save(prefs), provider: selected, profile: profile)
                },
                doc.button("変更を破棄", enabled: ready) { [manager] in manager.drafts[selected] = nil }
            ])
        }
        func choice(_ title: String, _ value: String?, _ options: [DesktopSettingsDocument.Option],
                    _ apply: @escaping @MainActor (inout ProviderPreferences, String?) -> Void) {
            var options = options
            if let value, !options.contains(where: { $0.0 == value }) {
                options.insert((value, "利用できません（\(value)）"), at: 0)
            }
            options.insert(("", "CLI の設定を使用"), at: 0)
            doc.row(title, controls: [doc.select(title, value ?? "", options, enabled: ready) { id in
                edit { apply(&$0, id.isEmpty ? nil : id) }
            }])
        }
        let visible = models.filter(prefs.visible).map { item in
            (item.id, (item.llmProvider.map { $0.name + " · " } ?? "") + item.name)
        }
        choice("既定のモデル", prefs.model, visible) { $0.select($1) }
        doc.row("設定の初期化", controls: [
            doc.button("初期設定に戻す", enabled: ready) {
                edit { $0 = ProviderPreferences() }
                self.modelFilter = ""
            }
        ])
        if let model, !model.efforts.isEmpty || prefs.effort != nil {
            choice("推論の強度", prefs.effort, model.efforts.map { ($0.id, $0.name) }) { $0.effort = $1 }
        }
        switch selected {
        case .codex:
            if let model, !model.tiers.isEmpty || prefs.serviceTier != nil {
                choice("サービス階層", prefs.serviceTier, model.tiers.map { ($0.id, $0.name) }) { $0.serviceTier = $1 }
            }
            choice("推論の要約", prefs.summary, [("auto", "自動"), ("concise", "簡潔"), ("detailed", "詳細"), ("none", "なし")]) {
                $0.summary = $1
            }
            choice("ウェブ検索", prefs.webSearch, [("cached", "キャッシュのみ"), ("live", "ライブ検索"), ("disabled", "オフ")]) {
                $0.webSearch = $1
            }
        case .opencode:
            doc.row("作業モード", controls: [
                doc.select("作業モード", prefs.workMode, [("build", "Build（実装）"), ("plan", "Plan（計画）")], enabled: ready) { id in
                    edit { $0.workMode = id }
                }
            ])
        case .grok:
            if let model, model.windows.count > 1 || prefs.contextWindow != nil {
                choice("コンテキスト容量", prefs.contextWindow.map(String.init), model.windows.map { (String($0), $0.formatted()) }) {
                    $0.contextWindow = $1.flatMap { Int($0) }
                }
            } else if let size = model?.context { doc.row("コンテキスト容量", "\(size.formatted()) トークン") }
            doc.row("追加指示", "新しい会話でモデルに送信します。秘密情報を含めないでください。", controls: [
                doc.text("変更に追加", prefs.rules ?? "", placeholder: "8,192バイト以内", multiline: true, enabled: ready) { text in
                    edit { $0.rules = text.isEmpty ? nil : text }
                }
            ])
        }
        doc.group("models", "モデルの表示", "この PC と登録端末のモデル選択メニューに反映します。")
        if !selected.usesOpenCode {
            doc.row("カスタムモデル", controls: [
                doc.text("モデルを追加", placeholder: "モデルID", enabled: ready) { value in
                    guard prefs.canAdd(value), !models.contains(where: { $0.id == value }) else {
                        throw NSError(domain: "Gargantua", code: 1, userInfo: [NSLocalizedDescriptionKey: "追加できないモデルIDです。"])
                    }
                    edit { $0.custom.append(value) }
                }
            ])
        }
        doc.row("モデルの検索", controls: [
            doc.search("絞り込む", modelFilter) { self.modelFilter = $0 },
            doc.button("クリア", kind: "link", enabled: !modelFilter.isEmpty) { self.modelFilter = "" }
        ])
        let matches = models.filter { $0.choice.matches(modelFilter) }
        if matches.isEmpty { doc.row("一致するモデルがありません") }
        else {
            doc.row("\(matches.count) / \(models.count) 件", controls: [
                doc.button(matches.contains(where: prefs.visible) ? "該当するモデルを非表示" : "該当するモデルを表示", enabled: ready) {
                    edit { $0.toggleAll(matches) }
                }
            ])
        }
        for item in matches {
            var controls = [doc.toggle("表示", prefs.visible(item), enabled: ready) { visible in
                edit { $0.setVisible(visible, for: item) }
            }]
            if prefs.visible(item) {
                controls.append(doc.button(prefs.model == item.id ? "既定" : "既定にする", enabled: ready && prefs.model != item.id) {
                    edit { $0.select(item.id) }
                })
            }
            if prefs.custom.contains(item.id) {
                controls.append(doc.button("削除", kind: "danger", enabled: ready, confirm: "「\(item.name)」を一覧から削除しますか？") {
                    edit { $0.remove(item.id) }
                })
            }
            let name = (item.llmProvider.map { $0.name + " · " } ?? "") + item.name
            doc.row(name, "\(item.id) · \(item.detail)", key: item.id, controls: controls)
        }
    }
}

extension DesktopServiceSettings {
    private func projectSettings(_ doc: DesktopSettingsDocument, _ workspace: AgentWorkspace,
                                 open: @escaping @MainActor (AgentProvider) -> Void) {
        let ready = !workspace.busy && workspace.current.approval == nil
        doc.group("projects", "プロジェクトと会話", workspace.issue ?? "非表示にしてもアクセス権は変わりません。", icon: "conversation")
        var controls = [doc.button("更新", kind: "link", enabled: ready) { await workspace.load() }]
        if workspace.peer == nil {
            controls.append(doc.button("フォルダを追加…", kind: "secure", enabled: ready) {
                let panel = NSOpenPanel()
                panel.message = "\(workspace.provider.title) で使用するプロジェクトを選択してください。"
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                if panel.runModal() == .OK, let url = panel.url {
                    await workspace.add(url.path)
                    if workspace.issue == nil { open(workspace.provider) }
                }
            })
        }
        doc.row("プロジェクト", controls: controls)
        doc.row("表示設定の範囲", controls: [
            doc.toggle("全プロフィールで共通", workspace.visibility.shared, enabled: ready) { await workspace.display(shared: $0) }
        ])
        if !workspace.models.isEmpty {
            let choices = [("", "既定のモデル")] + workspace.models.map { item in
                (item.id, (item.llmProvider.map { $0.name + " · " } ?? "") + item.name)
            }
            doc.row("現在の会話", workspace.modelName, controls: [
                doc.select("使用するモデル", workspace.selectedModel ?? "", choices,
                           enabled: ready && workspace.current.turn == nil) { workspace.selectedModel = $0.isEmpty ? nil : $0 }
            ])
        }
        func visibility(_ id: String) -> DesktopSettingsDocument.Control {
            doc.toggle("表示", !workspace.visibility.hidden.contains(id), enabled: ready) {
                await workspace.display(item: id, hidden: !$0)
            }
        }
        for project in workspace.projects {
            let visible = !workspace.visibility.hidden.contains(project.id)
            doc.row(project.name, project.location, key: project.id, controls: [
                visibility(project.id),
                doc.button("新しい会話", kind: "link", enabled: ready && visible) {
                    workspace.newSession(project.id)
                    open(workspace.provider)
                }
            ])
            for chat in project.sessions {
                let key = "s-" + chat.id
                doc.row(chat.title, project.name, key: key, controls: [visibility(key)])
            }
        }
        if workspace.cursor != nil {
            doc.row("過去の会話", controls: [
                doc.button("さらに読み込む", kind: "link", enabled: ready) { await workspace.load(more: true) }
            ])
        }
    }
}
#endif

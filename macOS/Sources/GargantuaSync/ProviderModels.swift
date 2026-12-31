#if os(macOS)
import SwiftUI

struct ProviderModel: Identifiable, Decodable, Equatable, Sendable {
    let id: String
    let name: String
    var llmProvider: AgentLLMProvider?
    var namespace: String?
    var choice: AgentModelChoice {
        .init(id: id, name: name, llmProvider: llmProvider, namespace: namespace)
    }
    var hidden = false
    var isDefault = false
    var efforts: [AgentModelChoice] = []
    var tiers: [AgentModelChoice] = []
    var context: Int?
    var windows: [Int] = []

    var detail: String {
        var details: [String] = []
        if isDefault { details.append("CLI 既定") }
        if let context { details.append("\(context.formatted()) トークン") }
        if !tiers.isEmpty { details.append(tiers.map(\.name).joined(separator: " / ")) }
        if efforts.isEmpty { details.append("推論設定なし") }
        return details.joined(separator: " · ")
    }
}

/// Only the display metadata of visible choices crosses the peer connection.
struct ProviderPreferences: Codable, Equatable, Sendable {
    var model: String?
    var effort: String?
    var serviceTier: String?
    var summary: String?
    var webSearch: String?
    var contextWindow: Int?
    var rules: String?
    var mode: String?
    var visibility: [String: Bool] = [:]
    var custom: [String] = []

    var workMode: String {
        get { mode ?? "build" }
        set { mode = newValue }
    }

    func catalog(_ available: [ProviderModel]) -> [ProviderModel] {
        let known = Set(available.map(\.id))
        return available + custom.filter { !known.contains($0) }.map { ProviderModel(id: $0, name: $0) }
    }

    func visible(_ item: ProviderModel) -> Bool { visibility[item.id] ?? !item.hidden }

    mutating func select(_ id: String?) {
        if model != id {
            model = id
            effort = nil
            serviceTier = nil
            contextWindow = nil
        }
    }

    mutating func setVisible(_ value: Bool, for item: ProviderModel) {
        visibility[item.id] = value == !item.hidden ? nil : value
        if !value, model == item.id { select(nil) }
    }

    mutating func toggleAll(_ matches: [ProviderModel]) {
        let show = !matches.contains(where: visible)
        for model in matches { setVisible(show, for: model) }
    }

    mutating func remove(_ id: String) {
        if model == id { select(nil) }
        custom.removeAll { $0 == id }
        visibility[id] = nil
    }

    func canAdd(_ id: String) -> Bool {
        let letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
        return !id.isEmpty && id.utf8.count <= 192 && custom.count < 64
            && id.first.map { letters.contains($0) } == true
            && id.allSatisfy { (letters + "-_./:@+").contains($0) }
            && !id.contains("..") && !id.contains("//")
    }
}

private func effortName(_ item: AgentModelChoice) -> String {
    let names = ["none": "なし", "minimal": "最小", "low": "低", "medium": "中", "high": "高",
                 "xhigh": "非常に高い", "max": "最大", "ultra": "Ultra", "persistent": "Persistent"]
    return names[item.id].map { "\($0)（\(item.id)）" } ?? item.name
}

struct ProviderModelSettings: View {
    let provider: AgentProvider
    let status: ProviderStatus
    @Binding var settings: ProviderPreferences
    @State private var filter = ""
    @State private var adding = false
    @State private var customID = ""

    private var allModels: [ProviderModel] { settings.catalog(status.models ?? []) }
    private var selected: ProviderModel? { allModels.first { $0.id == settings.model } }
    private var suggested: String {
        if provider.usesOpenCode {
            return "会話ごとに選択"
        }
        if let name = status.models?.first(where: \.isDefault)?.name { return "自動（\(name)）" }
        return "CLI の設定を使用"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("新しい会話の設定").font(.headline)
            if provider.usesOpenCode {
                note("選んだ提供元に会話履歴と作業に必要なコードを送信します。料金と利用条件を確認し、秘密情報は含めないでください。")
            }
            option("既定のモデル") {
                Group {
                    let selection = Binding(get: { settings.model }, set: { settings.select($0) })
                    if provider.usesOpenCode {
                        OpenCodeModelPicker(models: allModels.filter(settings.visible).map(\.choice),
                                            selection: selection, current: nil, settings: true)
                    } else {
                        Picker("既定のモデル", selection: selection) {
                            Text(verbatim: suggested).tag(nil as String?)
                            if let missing = settings.model, selected == nil {
                                Text("利用できません（\(missing)）").tag(Optional(missing))
                            }
                            ForEach(allModels.filter(settings.visible)) { model in
                                Text(verbatim: model.name).tag(Optional(model.id))
                            }
                        }
                    }
                }
                .accessibilityIdentifier("providers.model")
            }
            if let selected {
                if !selected.efforts.isEmpty || settings.effort != nil {
                    let effortTitle = selected.efforts.contains { $0.id == "thinking" } ? "思考モード" : "推論の強さ"
                    option(effortTitle) {
                        choices(effortTitle, values: selected.efforts, selected: $settings.effort,
                                name: { provider.usesOpenCode ? $0.name : effortName($0) })
                            .accessibilityIdentifier("providers.effort")
                    }
                }
            } else if settings.model == nil {
                note("モデルを指定すると、そのモデルが対応する項目を設定できます。")
            } else {
                note("既定のモデルが見つかりません。利用できるモデルを選び直してください。")
            }
            switch provider {
            case .codex: codex
            case .grok: grok
            case .opencode:
                option("作業モード") {
                    Picker("作業モード", selection: $settings.workMode) {
                        Text("Build（実装）").tag("build")
                        Text("Plan（計画）").tag("plan")
                    }.accessibilityIdentifier("providers.mode")
                }
                note("新しい会話に適用します。ツールの実行時に承認を求めることがあります。")
            }
            Divider().padding(.vertical, 3)
            modelList
        }
    }

    @ViewBuilder private var codex: some View {
        if let selected, !selected.tiers.isEmpty || settings.serviceTier != nil {
            option("サービス階層") {
                choices("サービス階層", values: selected.tiers, selected: $settings.serviceTier, name: { $0.name })
                    .accessibilityIdentifier("providers.tier")
            }
            if settings.serviceTier != nil { note("高速処理を選ぶと、使用量が増える場合があります。") }
        }
        option("推論の要約") {
            Picker("推論の要約", selection: $settings.summary) {
                Text("CLI の設定を使用").tag(nil as String?)
                Text("自動").tag(Optional("auto"))
                Text("簡潔").tag(Optional("concise"))
                Text("詳細").tag(Optional("detailed"))
                Text("なし").tag(Optional("none"))
            }
            .accessibilityIdentifier("providers.summary")
        }
        option("ウェブ検索") {
            Picker("ウェブ検索", selection: $settings.webSearch) {
                Text("CLI の設定を使用").tag(nil as String?)
                Text("キャッシュのみ").tag(Optional("cached"))
                Text("ライブ検索").tag(Optional("live"))
                Text("オフ").tag(Optional("disabled"))
            }.accessibilityIdentifier("providers.webSearch")
        }
        note("要約と検索はモデルや組織の設定に従います。ライブ検索は最新の情報を取得します。")
    }

    @ViewBuilder private var grok: some View {
        if let selected {
            if selected.windows.count > 1 || settings.contextWindow != nil {
                option("コンテキスト容量") {
                    Picker("コンテキスト容量", selection: $settings.contextWindow) {
                        Text("モデルの既定値").tag(nil as Int?)
                        if let missing = settings.contextWindow, !selected.windows.contains(missing) {
                            Text("利用できません（\(missing.formatted())）").tag(Optional(missing))
                        }
                        ForEach(selected.windows, id: \.self) { size in
                            Text("\(size.formatted()) トークン").tag(Optional(size))
                        }
                    }.accessibilityIdentifier("providers.contextWindow")
                }
            } else if let size = selected.context {
                HStack {
                    Text("コンテキスト容量")
                    Spacer()
                    Text("\(size.formatted()) トークン").foregroundStyle(.secondary)
                }
            }
        }
        VStack(alignment: .leading, spacing: 6) {
            Text("追加指示")
            TextField("例　回答は日本語で、テスト結果も含める", text: Binding(
                get: { settings.rules ?? "" }, set: { settings.rules = $0.isEmpty ? nil : $0 }
            ), axis: .vertical)
            .lineLimit(3...7).textFieldStyle(.roundedBorder).accessibilityIdentifier("providers.rules")
            note("Grok Build の新しい会話に追加します。モデルに送信するため、秘密情報は含めないでください。")
            if let count = settings.rules?.utf8.count, count > 8192 {
                Text("8,192 バイト以内にしてください（現在 \(count) バイト）。")
                    .font(.caption).foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder private var modelList: some View {
        let models = allModels
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = query.isEmpty ? models : models.filter { $0.choice.matches(query) }
        HStack {
            Text("モデル").font(.headline)
            Spacer()
            if !provider.usesOpenCode {
                Button { adding.toggle() } label: { Label("カスタムモデルを追加", systemImage: "plus") }
                    .disabled(adding).accessibilityIdentifier("providers.addModel")
            }
        }
        if adding { customEditor }
        note("オフにすると、この PC と登録端末のモデル選択メニューから隠れます。既存の会話はそのまま使えます。")
        if status.models?.isEmpty != false {
            note("モデル一覧を取得できませんでした。ログインとバージョンを確認し、「再確認」を押してください。")
        }
        if !models.isEmpty {
            let hidden = matches.filter { !settings.visible($0) }.count
            let scope = query.isEmpty ? "すべて" : "検索結果を"
            HStack {
                TextField("モデルを絞り込む", text: $filter)
                    .textFieldStyle(.roundedBorder).accessibilityIdentifier("providers.search")
                if !filter.isEmpty {
                    Button { filter = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("検索をクリア")
                }
                Text("\(matches.count) 件 · \(hidden) 件非表示")
                    .foregroundStyle(.secondary).font(.caption).fixedSize()
                Button(scope + (hidden == matches.count ? "表示" : "非表示")) {
                    var updated = settings
                    updated.toggleAll(matches)
                    settings = updated
                }.disabled(matches.isEmpty).accessibilityIdentifier("providers.visibility.all")
            }
            if matches.isEmpty { note("一致するモデルがありません。") }
            if provider.usesOpenCode {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    ForEach(AgentModelGroup.sections(matches, by: \.llmProvider)) { group in
                        Section {
                            ForEach(group.items) { item in modelRow(item, visible: settings.visible(item)) }
                        } header: {
                            if let source = group.provider {
                                ModelProviderHeading(provider: source, count: group.items.count)
                            }
                        }
                    }
                }
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach([true, false], id: \.self) { visible in
                        let rows = matches.filter { settings.visible($0) == visible }
                        if !visible && !rows.isEmpty {
                            Text("選択メニューに非表示").foregroundStyle(.secondary).font(.caption)
                                .padding(.top, 16).padding(.bottom, 4)
                        }
                        ForEach(rows) { item in modelRow(item, visible: visible) }
                    }
                }
            }
        }
        HStack {
            Button("初期設定に戻す") {
                settings = ProviderPreferences()
                filter = ""
                adding = false
                customID = ""
            }
                .disabled(settings == ProviderPreferences())
            Spacer()
            if provider.usesOpenCode {
                Link("モデルの設定方法 ↗", destination: URL(string: "https://opencode.ai/docs/models/")!)
            } else if let url = URL(string: provider == .grok
                ? "https://github.com/xai-org/grok-build/blob/main/crates/codegen/xai-grok-pager/docs/user-guide/11-custom-models.md"
                : "https://developers.openai.com/codex/config-reference/") {
                Link("モデルの設定方法 ↗", destination: url)
            }
        }
    }

    private var customEditor: some View {
        let id = customID.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 8) {
            note("CLI 側で利用できるモデル ID を入力します。接続先や API キーは \(provider.title) 側で設定してください。")
            HStack {
                TextField("モデル ID", text: $customID).textFieldStyle(.roundedBorder)
                Button("キャンセル") { customID = ""; adding = false }
                Button("追加") {
                    settings.custom.append(id)
                    settings.visibility[id] = nil
                    filter = ""
                    customID = ""
                    adding = false
                }.disabled(!settings.canAdd(id) || allModels.contains { $0.id == id })
            }
            if !id.isEmpty {
                if allModels.contains(where: { $0.id == id }) { note("このモデルはすでに一覧にあります。") }
                else if !settings.canAdd(id) { note("モデル ID を確認してください。登録できるのは最大 64 件です。") }
            }
        }
    }

    private func modelRow(_ item: ProviderModel, visible: Bool) -> some View {
        HStack(spacing: 10) {
            if item.llmProvider != nil {
                ModelTitle(model: item.choice)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.name).lineLimit(1).help(item.id)
                    let subtitle = settings.custom.contains(item.id) ? "カスタム" : item.detail
                    if !subtitle.isEmpty { Text(verbatim: subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
            }
            if item.id == settings.model { Text("既定").font(.caption).foregroundStyle(Color.accentColor) }
            Spacer()
            if settings.custom.contains(item.id) {
                Button { settings.remove(item.id) } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.plain).help("カスタムの登録を外す").accessibilityLabel("カスタムの登録を外す")
            }
            Toggle("\(item.name) を表示", isOn: Binding(get: { visible }, set: { settings.setVisible($0, for: item) }))
                .labelsHidden().toggleStyle(.switch).controlSize(.small)
                .accessibilityHint(item.llmProvider?.name ?? "")
                .accessibilityIdentifier("providers.visibility.\(item.id)")
        }
        .foregroundStyle(visible ? Color.primary : Color.secondary)
        .padding(.vertical, 8)
        .contextMenu {
            Button("既定のモデルにする") {
                settings.setVisible(true, for: item)
                settings.select(item.id)
            }
        }
    }

    private func option<Content: View>(_ label: String, @ViewBuilder picker: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(label).fixedSize()
            Spacer(minLength: 0)
            picker().labelsHidden().frame(maxWidth: 240, alignment: .trailing).layoutPriority(-1)
        }
    }

    private func choices(_ title: String, values: [AgentModelChoice], selected: Binding<String?>,
                         name: @escaping (AgentModelChoice) -> String) -> some View {
        Picker(title, selection: selected) {
            Text("モデルの既定値").tag(nil as String?)
            if let missing = selected.wrappedValue, !values.contains(where: { $0.id == missing }) {
                Text("利用できません（\(missing)）").tag(Optional(missing))
            }
            ForEach(values) { item in
                Text(verbatim: name(item)).tag(Optional(item.id))
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
#endif

import SwiftUI

/// One searchable list. Provider headings do not add a navigation step.
struct OpenCodeModelPicker: View {
    let models: [AgentModelChoice]
    @Binding var selection: String?
    let current: String?
    var settings = false
    var readOnly = false
    @State private var presenting = false

    private var selected: String? { selection ?? current }

    @ViewBuilder private var label: some View {
        if let selected {
            let model = models.first { $0.id == selected } ?? .hiddenRoute(selected)
            if let source = model.llmProvider {
                ModelSourceIcon(id: source.id)
            }
            VStack(alignment: .leading, spacing: 1) {
                if let source = model.llmProvider {
                    Text(verbatim: source.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                ModelTitle(model: model, compact: true)
            }
        } else if models.isEmpty && !settings {
            Text("PC の設定でモデルを表示してください").foregroundStyle(.secondary)
        } else {
            Text(settings ? "会話ごとに選択" : "モデルを選択")
        }
    }

    var body: some View {
        if readOnly {
            HStack(spacing: 8) { label }
        } else {
            Button { presenting = true } label: {
                HStack(spacing: 8) {
                    label
                    Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).accessibilityHidden(true)
                }
                .frame(minHeight: 30)
                .padding(.vertical, 3).padding(.horizontal, 8)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(settings ? "既定のモデルを選択" : "モデルを選択")
            .popover(isPresented: $presenting) {
                OpenCodeModelList(models: models, selected: selected, settings: settings) { value in
                    selection = settings || value != current ? value : nil
                    presenting = false
                }
            }
        }
    }
}

struct ModelSourceIcon: View {
    let id: String

    var body: some View {
        if let service = OpenCodeService(rawValue: id) {
            ProviderIcon(service: service)
        } else if id == "opencode" {
            ProviderIcon(provider: .opencode)
        } else if id == "openai" {
            ProviderIcon(provider: .codex)
        } else {
            Image(systemName: "cpu").foregroundStyle(.secondary).accessibilityHidden(true)
        }
    }
}

struct ModelProviderHeading: View {
    let provider: AgentLLMProvider
    let count: Int

    var body: some View {
        HStack(spacing: 8) {
            ModelSourceIcon(id: provider.id)
            Text(verbatim: provider.name).fontWeight(.semibold).lineLimit(2)
            Spacer(minLength: 0)
            Text("\(count) 件").font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

struct ModelTitle: View {
    let model: AgentModelChoice
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: model.name)
                .lineLimit(compact ? 1 : 2).truncationMode(.middle).multilineTextAlignment(.leading)
            if let namespace = model.namespace {
                Text(verbatim: namespace).font(.caption.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
        }
    }
}

struct OpenCodeModelList: View {
    let models: [AgentModelChoice]
    let selected: String?
    let settings: Bool
    let choose: (String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        let filtered = query.isEmpty ? models : models.filter { $0.matches(query) }
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    ProviderIcon(provider: .opencode)
                    Text(settings ? "OpenCode の既定のモデル" : "OpenCode のモデル").font(.headline)
                    Spacer()
                    Text("\(filtered.count) 件").font(.callout).foregroundStyle(.secondary)
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill").font(.title3)
                    }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("閉じる")
                }
                TextField("モデル名、提供元、ID で検索", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("agents.model.search")
                Text("選んだ提供元に会話履歴を送信します。料金はモデルと契約によって異なります。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(16)
            Divider()
            ScrollView {
                LazyVStack(spacing: 2, pinnedViews: [.sectionHeaders]) {
                    if settings && query.isEmpty { row(nil) }
                    ForEach(AgentModelGroup.sections(filtered, by: \.llmProvider)) { group in
                        Section {
                            ForEach(group.items) { model in row(model) }
                        } header: {
                            if let provider = group.provider {
                                ModelProviderHeading(provider: provider, count: group.items.count)
                            }
                        }
                    }
                    if filtered.isEmpty {
                        Text(models.isEmpty ? "設定でモデルを表示してください。" : "一致するモデルがありません。")
                            .foregroundStyle(.secondary).padding()
                    }
                }.padding(8)
            }
        }
        #if os(macOS)
        .frame(width: 440, height: 480)
        #else
        .presentationDetents([.medium, .large])
        #endif
    }

    private func row(_ model: AgentModelChoice?) -> some View {
        let active = selected == model?.id
        return Button { choose(model?.id) } label: {
            HStack(spacing: 10) {
                if let model { ModelTitle(model: model) } else { Text("会話ごとに選択") }
                Spacer(minLength: 0)
                if active {
                    Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            #if os(macOS)
            .frame(maxWidth: .infinity, minHeight: 33, alignment: .leading)
            #else
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            #endif
            .background(active ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(model?.llmProvider?.name ?? "")
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

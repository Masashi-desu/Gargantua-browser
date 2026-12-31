#if os(macOS)
import SwiftUI

extension ProviderStatus {
    var openCodeIntegrations: [OpenCodeIntegration] {
        var items = integrations ?? []
        // Only fall back to built-in registration forms on ID-only CLIs.
        if items.isEmpty {
            items = OpenCodeService.allCases.map {
                OpenCodeIntegration(id: $0.rawValue, name: $0.title, acceptsKey: true, cliLogin: false)
            }
        }
        // Preserve revocation if a connected integration leaves the catalog.
        let known = Set(items.map(\.id))
        for id in (connections ?? [:]).keys where !known.contains(id) {
            items.append(OpenCodeIntegration(id: id, name: id, acceptsKey: false, cliLogin: true))
        }
        return items.sorted {
            let order = $0.title.localizedCaseInsensitiveCompare($1.title)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}

extension OpenCodeIntegration {
    var detail: String? { service == .google ? "Gemini API" : service == nil ? id : nil }

    func matches(_ query: String) -> Bool {
        let text = [title, name, id, detail].compactMap { $0 }.joined(separator: " ")
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { text.localizedCaseInsensitiveContains(String($0)) }
    }
}

struct OpenCodeConnections: View {
    let status: ProviderStatus
    let chat: () -> Void
    let register: (OpenCodeIntegration, String) -> Void
    let disconnect: (OpenCodeIntegration) -> Void
    @State private var query = ""
    @State private var expanded: Bool?
    @State private var help: OpenCodeIntegration?
    @State private var limit = 12

    var body: some View {
        let integrations = status.openCodeIntegrations
        let connected = integrations.filter { status.connections?[$0.id] != nil }
        let available = integrations.filter { status.connections?[$0.id] == nil }
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("接続先").font(.headline)
                Spacer()
                if status.models?.isEmpty == false {
                    Button("チャットを開く", action: chat).buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("providers.chat")
                }
            }
            Text("この Mac で設定済みの接続先はそのまま使えます。接続後に「モデル」で既定値と表示する候補を選びます。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(connected) { item in
                connection(item)
            }
            if !available.isEmpty {
                DisclosureGroup(isExpanded: Binding(get: { expanded ?? connected.isEmpty }, set: { expanded = $0 })) {
                    let matches = available.filter { $0.matches(query) }
                    VStack(alignment: .leading, spacing: 12) {
                        TextField("接続先の名前または ID を検索", text: $query)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityIdentifier("providers.searchConnections")
                            .onChange(of: query) { _, _ in limit = 12 }
                        if matches.isEmpty {
                            Text("一致する接続先がありません。").foregroundStyle(.secondary)
                        }
                        ForEach(matches.prefix(limit)) { connection($0) }
                        if matches.count > limit {
                            Button("さらに表示（残り \(matches.count - limit) 件）") { limit += 24 }
                        }
                    }.padding(.top, 10)
                } label: {
                    Label("接続先を追加（\(available.count)）", systemImage: "plus.circle")
                }
                .accessibilityIdentifier("providers.moreConnections")
            }
            if status.integrations == nil {
                Text("接続先の一覧を取得できませんでした。一覧にない接続先は OpenCode で設定し、「再確認」を押してください。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Link("OpenCode での認証と接続手順 ↗", destination: URL(string: "https://opencode.ai/docs/cli/providers/")!)
                .font(.callout)
            Link("OpenCode の利用規約 ↗", destination: URL(string: "https://opencode.ai/legal/terms-of-service")!)
                .font(.callout)
        }
        .sheet(item: $help) { item in
            VStack(alignment: .leading, spacing: 12) {
                Text("\(item.title) に接続").font(.title3.bold())
                Text("この Mac の OpenCode を開き、次のコマンドを入力して「\(item.name)」を選びます。認証が完了したら、この画面に戻って「再確認」を押します。")
                    .fixedSize(horizontal: false, vertical: true)
                Text("/connect").font(.body.monospaced()).textSelection(.enabled)
                Text("接続先 ID　\(item.id)").font(.callout).foregroundStyle(.secondary)
                Link("認証方法を確認 ↗", destination: URL(string: "https://opencode.ai/docs/cli/providers/")!)
                HStack { Spacer(); Button("閉じる") { help = nil }.keyboardShortcut(.defaultAction) }
            }.frame(width: 360).padding(24)
        }
    }

    private func connection(_ item: OpenCodeIntegration) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            connectionRow(item)
            if let service = item.service {
                DisclosureGroup("利用条件と料金") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(service.limitsDescription).fixedSize(horizontal: false, vertical: true)
                        service.links
                        if service == .groq {
                            Text("Groq は Groq LLC またはその関連会社の商標です。掲載は同社との提携や推奨を意味しません。")
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }.padding(.top, 5)
                }.font(.callout).padding(.leading, 29)
            }
        }
    }

    private func connectionRow(_ item: OpenCodeIntegration) -> some View {
        let state = status.connections?[item.id]
        let subtitle = state == "managed" ? "キー登録済み" : state == "external" ? "OpenCode で設定済み" : "未接続"
        return HStack(spacing: 10) {
            ModelSourceIcon(id: item.id).frame(width: 19)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: item.title).fontWeight(.medium)
                let description = [item.detail, subtitle].compactMap { $0 }.joined(separator: " · ")
                Text(verbatim: description)
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { actions(item, state) }.fixedSize()
                VStack(alignment: .trailing, spacing: 6) { actions(item, state) }.fixedSize()
            }
        }
    }

    @ViewBuilder private func actions(_ item: OpenCodeIntegration, _ state: String?) -> some View {
        if let service = item.service {
            Link(state == nil ? "キーを発行 ↗" : "キーを管理 ↗", destination: service.keysPage)
                .font(.callout)
        }
        if state == "managed" {
            Button("キーを削除…", role: .destructive) { disconnect(item) }
                .accessibilityIdentifier("providers.disconnect.\(item.id)")
        } else if state == nil {
            if item.acceptsKey, let path = status.path, status.error == nil || status.error == "noModels" {
                Button("キーを登録…") { register(item, path) }
                    .accessibilityIdentifier("providers.register.\(item.id)")
            }
            if item.cliLogin || !item.acceptsKey {
                Button("接続手順…") { help = item }
                    .accessibilityIdentifier("providers.connect.\(item.id)")
            }
        }
    }
}
#endif

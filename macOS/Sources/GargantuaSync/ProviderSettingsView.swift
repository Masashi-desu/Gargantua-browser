#if os(macOS)
import AppKit
import GargantuaCore
import SwiftUI

public struct ProviderSettingsView: View {
    private struct Confirmation: Identifiable {
        let id = UUID()
        let provider: AgentProvider
        let action: ProviderAction
    }

    @ObservedObject private var manager: ProviderManager
    @Binding private var selection: AgentProvider
    @State private var confirmation: Confirmation?
    private struct KeyRequest: Identifiable {
        let id = UUID()
        let service: OpenCodeIntegration
        let path: String
    }

    @State private var registering: KeyRequest?
    private let profile: ProfileID
    private let open: (AgentProvider) -> Void

    public init(sync: CloudSyncController, profile: ProfileID, selection: Binding<AgentProvider>,
                open: @escaping (AgentProvider) -> Void) {
        self.manager = sync.providerManager
        self.profile = profile
        self._selection = selection
        self.open = open
    }

    private var status: ProviderStatus? { manager.statuses[selection] }
    private var working: Bool { manager.running[selection] != nil }

    public var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 700
            VStack(alignment: .leading, spacing: compact ? 12 : 18) {
                header
                Group {
                    if compact {
                        VStack(spacing: 0) {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 168), spacing: 4)], spacing: 2) {
                                providers
                            }.padding(6)
                            Divider()
                            content
                        }
                    } else {
                        HStack(alignment: .top, spacing: 0) {
                            ScrollView { VStack(spacing: 4) { providers }.padding(8) }.frame(width: 206)
                            Divider()
                            content
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.background.opacity(0.54), in: RoundedRectangle(cornerRadius: 14))
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.separator.opacity(0.45)) }
                Label("有効なハーネスは「自分の端末」からも操作できます。一時共有ではファイルだけを扱えます。", systemImage: "lock.shield")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: 960, alignment: .leading)
            .padding(.horizontal, compact ? 16 : 32).padding(.vertical, compact ? 14 : 24)
            .frame(maxWidth: .infinity)
        }
        .accessibilityIdentifier("settings.providers")
        .onAppear { manager.refresh(profile) }
        .sheet(item: $registering) { request in
            ProviderKeyView(provider: request.service, path: request.path) { key in
                manager.start(.register, provider: .opencode, profile: profile, registration: key)
            }
        }
        .alert(item: $confirmation) { request in
            Alert(title: Text("\(request.provider.title) の設定を変更しますか？"),
                  message: Text(request.action.explanation(request.provider, path: manager.statuses[request.provider]?.path)),
                  primaryButton: .default(Text(request.action.label)) {
                      manager.start(request.action, provider: request.provider, profile: profile)
                  },
                  secondaryButton: .cancel(Text("キャンセル")))
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            ScrollView { detail }.id(selection)
            if let draft = manager.drafts[selection], draft != status?.preferences {
                Divider()
                HStack {
                    Text(manager.failures[selection] ?? "未保存の変更")
                        .font(.callout).foregroundStyle(.secondary).lineLimit(2)
                    Spacer()
                    Button("変更を破棄") { manager.drafts[selection] = nil }
                    Button("保存") { manager.start(.save(draft), provider: selection, profile: profile) }
                        .buttonStyle(.borderedProminent)
                        .disabled((draft.rules?.utf8.count ?? 0) > 8192)
                        .accessibilityIdentifier("providers.save")
                }
                .padding(14).disabled(working)
            }
        }
    }

    private func preferences(_ status: ProviderStatus) -> Binding<ProviderPreferences> {
        let key = status.provider
        return Binding(get: { manager.drafts[key] ?? status.preferences }, set: { value in
            manager.drafts[key] = value == status.preferences ? nil : value
        })
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("エージェントハーネス").font(.title2.bold())
                Spacer()
                if let time = manager.checked[selection] {
                    Text(time, style: .time).font(.caption).foregroundStyle(.secondary)
                        .help("前回の確認")
                }
                Button { manager.refresh(profile) } label: {
                    Label("再確認", systemImage: "arrow.clockwise")
                }
                .disabled(!manager.running.isEmpty)
                .accessibilityIdentifier("providers.refresh")
            }
            Text("この Mac で使うハーネスとモデルを設定します。設定はすべてのプロフィールで共通です。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var providers: some View {
        ForEach(AgentProvider.allCases, id: \.self) { provider in
            let selected = provider == selection
            let item = manager.statuses[provider]
            Button { selection = provider } label: {
                HStack(spacing: 10) {
                    ProviderIcon(provider: provider, size: 20)
                        .frame(width: 22, height: 24)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Text(provider.title).font(.headline).layoutPriority(1)
                            if manager.drafts[provider] != nil {
                                Image(systemName: "pencil").font(.caption).help("未保存の変更")
                            }
                            if let version = item?.version {
                                Text("v\(version)").font(.caption).foregroundStyle(.secondary).minimumScaleFactor(0.85)
                            }
                        }
                        HStack(spacing: 6) {
                            Circle().fill(dot(provider)).frame(width: 7, height: 7)
                            Text(manager.running[provider] != nil ? "確認中…" : item?.accountLabel ?? item?.summary ?? "未確認")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }.lineLimit(1)
                }
                .padding(.horizontal, 12).padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(selected ? Color.accentColor.opacity(0.14) : .clear,
                            in: RoundedRectangle(cornerRadius: 9))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("providers.\(provider.rawValue)")
        }
    }

    private func dot(_ provider: AgentProvider) -> Color {
        guard let item = manager.statuses[provider], item.enabled else { return .secondary }
        if manager.running[provider] != nil { return .accentColor }
        return (provider.usesOpenCode ? item.models?.isEmpty == false : item.signedIn == true) && item.error == nil ? .green : .orange
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 12) {
                ProviderIcon(provider: selection, size: 26)
                    .frame(width: 44, height: 44)
                    .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 4) {
                    Text(selection.title).font(.title3.weight(.semibold))
                    if let status {
                        Text([status.summary, status.signedIn == true ? status.accountLabel : nil, status.version.map { "v\($0)" }].compactMap { $0 }.joined(separator: " · "))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if let status {
                    Toggle("\(selection.title) を使用", isOn: Binding(
                        get: { status.enabled },
                        set: { confirm(.enable($0)) }
                    ))
                    .toggleStyle(.switch).labelsHidden().disabled(working)
                    .help("この Mac と「自分の端末」での利用を切り替えます。")
                    .accessibilityIdentifier("providers.enabled")
                }
            }

            if let operation = manager.running[selection] {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(operation.progress).font(.callout)
                    Spacer()
                    if operation == .login { Button("キャンセル") { manager.cancel(selection) } }
                }
            }
            if let message = manager.failures[selection] {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else if let message = manager.notices[selection] {
                Label(message, systemImage: "checkmark.circle").foregroundStyle(.secondary)
            }
            if let status {
                Divider()
                if status.enabled {
                    setup(status)
                    if status.path != nil && (!selection.usesOpenCode || status.models?.isEmpty == false) {
                        Divider()
                        ProviderModelSettings(provider: selection, status: status, settings: preferences(status))
                            .disabled(working)
                    }
                } else {
                    enableIntro
                }
                Divider()
                launchSettings(status)
            }
            Divider()
            Link(destination: selection.guide) {
                Label("公式のセットアップ手順", systemImage: "arrow.up.right.square")
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.025))
        .id(selection)
    }

    private var enableIntro: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("有効にすると、この Mac の \(selection.title) を検出し、設定済みのモデルやセッションを利用できます。未導入の場合はインストール手順を表示します。")
                .fixedSize(horizontal: false, vertical: true)
            Button("\(selection.title) を有効にする…") { confirm(.enable(true)) }
                .buttonStyle(.borderedProminent).disabled(working)
        }
    }

    private func connections(_ status: ProviderStatus) -> some View {
        OpenCodeConnections(status: status, chat: { open(.opencode) },
                            register: { service, path in registering = KeyRequest(service: service, path: path) },
                            disconnect: { confirm(.disconnect($0)) })
    }

    private func setup(_ status: ProviderStatus) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if status.canInstall {
                Text("セットアップ").font(.headline)
                Text("\(selection.title) が見つかりません。公式 CLI をインストールするか、下の「実行ファイル」で既存の CLI を選んでください。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button(selection.usesOpenCode ? "OpenCode をインストール…" : "インストール…") { confirm(.install) }
                    .buttonStyle(.borderedProminent).accessibilityIdentifier("providers.install")
            } else if status.path != nil {
                if selection.usesOpenCode {
                    connections(status)
                } else {
                    Text("アカウント").font(.headline)
                    Text(accountDescription(status))
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    ViewThatFits(in: .horizontal) {
                        HStack { accountActions(status) }
                        VStack(alignment: .leading) { accountActions(status) }
                    }
                }
                Divider().padding(.vertical, 4)
                HStack {
                    Text("バージョン").font(.headline)
                    if let version = status.version { Text("v\(version)").foregroundStyle(.secondary) }
                    Spacer()
                    if let path = status.bundlePath {
                        let app = URL(fileURLWithPath: path, isDirectory: true)
                        Button("\(app.deletingPathExtension().lastPathComponent) を開く") {
                            NSWorkspace.shared.open(app)
                        }
                        .help(path)
                        .accessibilityIdentifier("providers.openBundle")
                    } else {
                        Button("アップデート…") { confirm(.update) }
                            .accessibilityIdentifier("providers.update")
                    }
                }
                if status.bundlePath != nil {
                    Text("アプリに付属する CLI です。付属元のアプリをアップデートしてください。")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .disabled(working)
    }

    private func accountDescription(_ status: ProviderStatus) -> String {
        if status.signedIn == true { return "この Mac の \(selection.title) のログインを使用します。" }
        if status.signedIn == false { return "ログインはブラウザで完了します。" }
        if status.error != nil { return "ログイン状態を確認できませんでした。" }
        return "この Mac の \(selection.title) の設定を使用します。"
    }

    @ViewBuilder private func accountActions(_ status: ProviderStatus) -> some View {
        if status.signedIn != false && status.error == nil {
            Button("チャットを開く") { open(selection) }
                .buttonStyle(.borderedProminent).accessibilityIdentifier("providers.chat")
        }
        Button(status.signedIn == true ? "再ログイン…" : "ログイン…") {
            if status.signedIn == true { confirm(.login) }
            else { manager.start(.login, provider: selection, profile: profile) }
        }.accessibilityIdentifier("providers.login")
    }

    private func launchSettings(_ status: ProviderStatus) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("起動設定").font(.headline)
            HStack {
                Text("実行ファイル")
                Spacer()
                if status.executable != nil {
                    Button("自動検出に戻す") { confirm(.executable(nil)) }
                }
                Button("選択…") { choose() }.accessibilityIdentifier("providers.choose")
            }
            path(status.executable ?? status.path ?? "自動検出（\(selection.rawValue)）")
            if let config = status.config {
                HStack {
                    Text("設定フォルダ")
                    Spacer()
                    let folder = URL(fileURLWithPath: config, isDirectory: true)
                    if (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                        Button("開く") { NSWorkspace.shared.open(folder) }
                    }
                }
                path(config)
            }
        }
        .disabled(working)
    }

    private func path(_ value: String) -> some View {
        Text(verbatim: (value as NSString).abbreviatingWithTildeInPath)
            .font(.system(.callout, design: .monospaced))
            .textSelection(.enabled).lineLimit(2).truncationMode(.middle)
            .padding(.horizontal, 9).padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
            .help(value)
    }

    private func confirm(_ action: ProviderAction) {
        confirmation = Confirmation(provider: selection, action: action)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = true
        panel.message = "\(selection.title) の実行ファイルを選んでください。"
        panel.prompt = "選択"
        guard panel.runModal() == .OK, let path = panel.url?.path else { return }
        confirm(.executable(path))
    }
}
#endif

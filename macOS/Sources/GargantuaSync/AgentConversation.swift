import SwiftUI

struct AgentFailure: View {
    let text: String
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(text, systemImage: "exclamationmark.triangle")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            Button("再読み込み", action: retry)
                .buttonStyle(.plain).foregroundStyle(Color.accentColor)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct AgentConversation: View {
    @ObservedObject var workspace: AgentWorkspace
    let compact: Bool
    @FocusState private var composing: Bool
    @State private var following = true

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if compact {
                    Button {
                        composing = false
                        workspace.showingDetail = false
                    } label: {
                        Image(systemName: "chevron.left").frame(width: 32, height: 36)
                    }
                    .accessibilityLabel("プロジェクトに戻る")
                }
                if let project = workspace.project {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: workspace.session?.title ?? "新しいセッション")
                            .font(.headline).lineLimit(1)
                        Text(verbatim: project.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .help(project.location)
                }
                Spacer(minLength: 0)
                if workspace.busy { ProgressView().controlSize(.small) }
                if let id = workspace.projectID {
                    Button { workspace.newSession(id) } label: {
                        Image(systemName: "square.and.pencil").frame(width: 32, height: 36)
                    }
                    .help("新しいセッション").accessibilityLabel("新しいセッション")
                    .disabled(workspace.busy)
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, compact ? 10 : 24).padding(.vertical, 10)

            if workspace.projectID == nil {
                Spacer()
                VStack(spacing: 12) {
                    ProviderName(provider: workspace.provider, size: 26).font(.title2.weight(.semibold))
                    Text("プロジェクトの作成ボタンから会話を始めるか、\nセッションを選んで続きを開けます。")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    if let project = workspace.catalog.first, !workspace.managing {
                        Button {
                            workspace.newSession(project.id)
                        } label: {
                            Label("\(project.name) で新しいセッション", systemImage: "square.and.pencil")
                                .lineLimit(1)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large).padding(.top, 6)
                        .disabled(workspace.busy)
                    }
                }
                .padding()
                Spacer()
            } else {
                transcript
                VStack(spacing: 10) {
                    if let issue = workspace.issue {
                        AgentFailure(text: issue) { Task { await workspace.load() } }
                    }
                    if let approval = workspace.current.approval { confirmation(approval) }
                    composer
                }
                .frame(maxWidth: 860)
                .padding(.horizontal, compact ? 12 : 24)
                .padding(.bottom, compact ? 8 : 20)
            }
        }
        .onChange(of: workspace.projectID) { _, _ in composing = false }
    }

    private var transcript: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if workspace.current.before != nil {
                        Button("以前のメッセージを読み込む") {
                            following = false
                            Task { await workspace.older() }
                        }
                        .frame(maxWidth: .infinity)
                        .disabled(workspace.busy)
                    }
                    ForEach(Array(workspace.previous.enumerated()), id: \.offset) { _, message in
                        AgentMessageView(message: message, provider: workspace.provider)
                    }
                    ForEach(Array(workspace.current.messages.enumerated()), id: \.offset) { _, message in
                        AgentMessageView(message: message, provider: workspace.provider)
                    }
                    if workspace.current.turn != nil {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(workspace.current.approval == nil ? "実行中" : "承認待ち")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Color.clear.frame(height: 1).id("agent-end")
                        .onAppear { following = true }
                        .onDisappear { following = false }
                }
                .frame(maxWidth: 860)
                .padding(.horizontal, compact ? 16 : 24).padding(.vertical, 16)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .overlay {
                if workspace.sessionID == nil && !workspace.busy {
                    VStack(spacing: 10) {
                        ProviderIcon(provider: workspace.provider, size: 32)
                        Text("何を進めますか？").font(.title2.weight(.semibold))
                        Text(verbatim: workspace.project?.location ?? "")
                            .font(.callout).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                    }.padding()
                }
            }
            .onChange(of: workspace.current.messages, initial: true) { old, next in
                if following || old.isEmpty || next.last?.role == .user {
                    reader.scrollTo("agent-end", anchor: .bottom)
                }
            }
            .onChange(of: workspace.sessionID) { _, _ in
                following = true
                reader.scrollTo("agent-end", anchor: .bottom)
            }
        }
    }

    private func confirmation(_ approval: AgentApproval) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ProviderName(provider: workspace.provider, suffix: " からの確認").font(.headline)
            ScrollView {
                Text(verbatim: approval.description)
                    .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 120)
            HStack {
                Spacer()
                Button("拒否", role: .destructive) { Task { await workspace.decide(approval.id, accept: false) } }
                Button("今回のみ許可") { Task { await workspace.decide(approval.id, accept: true) } }
                    .buttonStyle(.borderedProminent)
            }.disabled(workspace.busy)
        }
        .padding(12)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        .id(approval.id)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("\(workspace.provider.title) にメッセージを送る", text: $workspace.draft, axis: .vertical)
                .font(.body).textFieldStyle(.plain).lineLimit(2...7)
                .focused($composing)
                .accessibilityIdentifier("agents.prompt")
            HStack(spacing: 6) {
                let readOnly = workspace.models.isEmpty || workspace.current.turn != nil
                if workspace.provider.usesOpenCode {
                    OpenCodeModelPicker(models: workspace.models, selection: $workspace.selectedModel,
                                        current: workspace.currentModel, readOnly: readOnly)
                        .disabled(workspace.busy)
                        .accessibilityIdentifier("agents.model")
                } else if readOnly {
                    ProviderIcon(provider: workspace.provider, size: 14)
                    Text(verbatim: workspace.modelName).lineLimit(1)
                } else {
                    Menu {
                        Picker("モデル", selection: $workspace.selectedModel) {
                            Text(workspace.sessionID == nil ? "新しい会話の既定値" : "現在のセッションの設定")
                                .tag(nil as String?)
                            ForEach(workspace.models) { model in
                                Text(verbatim: model.name).tag(Optional(model.id))
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            ProviderIcon(provider: workspace.provider, size: 14)
                            Text(verbatim: workspace.modelName).lineLimit(1)
                            #if os(iOS)
                            Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                                .accessibilityHidden(true)
                            #endif
                        }
                        #if os(iOS)
                        .frame(minHeight: 36).contentShape(Rectangle())
                        #endif
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .disabled(workspace.busy)
                    .accessibilityLabel("モデルを選択")
                    .accessibilityValue(workspace.modelName)
                    .accessibilityIdentifier("agents.model")
                }
                Spacer(minLength: 0)
                if workspace.draft.utf8.count > 65_536 {
                    Text("メッセージが長すぎます").foregroundStyle(.red)
                }
                if workspace.current.observing == true {
                    Text("別の端末で実行中").font(.caption)
                } else if workspace.current.turn != nil {
                    Button { Task { await workspace.stop() } } label: {
                        Image(systemName: "stop.fill").foregroundStyle(Color.primary)
                            .frame(width: 34, height: 34).background(Color.primary.opacity(0.1), in: Circle())
                    }
                    .accessibilityLabel("実行を停止").help("実行を停止")
                    .accessibilityIdentifier("agents.stop")
                    .disabled(workspace.busy)
                } else {
                    Button {
                        composing = false
                        Task { await workspace.send() }
                    } label: {
                        Image(systemName: "arrow.up").font(.body.weight(.semibold))
                            #if os(iOS)
                            .foregroundStyle(Color(uiColor: .systemBackground))
                            #else
                            .foregroundStyle(.white)
                            #endif
                            .frame(width: 34, height: 34)
                            .background(workspace.canSend ? Color.accentColor : Color.secondary.opacity(0.4), in: Circle())
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                    .accessibilityLabel("送信").help("送信（⌘↩）")
                    .accessibilityIdentifier("agents.send")
                    .disabled(!workspace.canSend)
                }
            }
            .buttonStyle(.plain).font(.callout).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 10)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16).stroke(composing ? Color.accentColor.opacity(0.65) : Color.secondary.opacity(0.3))
                .allowsHitTesting(false)
        }
    }
}

private struct AgentMessageView: View {
    let message: AgentMessage
    let provider: AgentProvider

    var body: some View {
        switch message.role {
        case .user:
            Text(verbatim: message.text).textSelection(.enabled)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(Color.accentColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 14))
                .padding(.leading, 30).frame(maxWidth: .infinity, alignment: .trailing)
        case .assistant:
            VStack(alignment: .leading, spacing: 6) {
                ProviderName(provider: provider, size: 14).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text(verbatim: message.text).textSelection(.enabled).lineSpacing(4)
            }
        case .activity, .error:
            Label {
                Text(verbatim: message.text).textSelection(.enabled)
            } icon: {
                Image(systemName: message.role == .error ? "exclamationmark.triangle" : "chevron.left.forwardslash.chevron.right")
            }
            .foregroundStyle(message.role == .error ? Color.red : Color.secondary).font(.callout)
        }
    }
}

#if os(macOS)
/// The command and the decision must remain outside the editable document.
public struct DesktopAgentApproval: View {
    @ObservedObject var workspace: AgentWorkspace
    @Environment(\.dismiss) private var dismiss

    public init(workspace: AgentWorkspace) { self.workspace = workspace }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let approval = workspace.current.approval {
                Text("\(workspace.provider.title) からの確認").font(.headline)
                ScrollView {
                    Text(verbatim: approval.description)
                        .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let issue = workspace.issue { Text(issue).foregroundStyle(.red) }
                HStack {
                    Spacer()
                    Button("拒否", role: .destructive) { decide(approval.id, false) }.keyboardShortcut(.cancelAction)
                    Button("今回のみ許可") { decide(approval.id, true) }
                }.disabled(workspace.busy)
            } else { Button("閉じる") { dismiss() } }
        }
        .padding(24)
        .frame(width: 540, height: 320)
        .interactiveDismissDisabled()
    }

    private func decide(_ id: UUID, _ accept: Bool) {
        Task {
            await workspace.decide(id, accept: accept)
            if workspace.desktopApproval != id { dismiss() }
        }
    }
}
#endif

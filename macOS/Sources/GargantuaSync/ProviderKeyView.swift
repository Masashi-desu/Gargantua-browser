#if os(macOS)
import SwiftUI

extension OpenCodeService {
    var guide: URL {
        switch self {
        case .groq: URL(string: "https://console.groq.com/docs/coding-with-groq/opencode")!
        case .openrouter: URL(string: "https://openrouter.ai/docs/cookbook/coding-agents/opencode-integration")!
        case .google: URL(string: "https://ai.google.dev/gemini-api/docs/api-key")!
        }
    }

    var keysPage: URL {
        switch self {
        case .groq: URL(string: "https://console.groq.com/keys")!
        case .openrouter: URL(string: "https://openrouter.ai/settings/keys")!
        case .google: URL(string: "https://aistudio.google.com/apikey")!
        }
    }

    var termsPage: URL {
        switch self {
        case .groq: URL(string: "https://console.groq.com/docs/legal/services-agreement")!
        case .openrouter: URL(string: "https://openrouter.ai/terms")!
        case .google: URL(string: "https://ai.google.dev/gemini-api/terms")!
        }
    }

    var policyTitle: String {
        switch self {
        case .groq: "GPT-OSS の条件 ↗"
        case .openrouter: "データの扱い ↗"
        case .google: "Google API 規約 ↗"
        }
    }

    var policyPage: URL {
        switch self {
        case .groq: URL(string: "https://huggingface.co/openai/gpt-oss-120b/blob/main/USAGE_POLICY")!
        case .openrouter: URL(string: "https://openrouter.ai/docs/guides/privacy/data-collection")!
        case .google: URL(string: "https://developers.google.com/terms")!
        }
    }

    var pricingPage: URL {
        switch self {
        case .groq: URL(string: "https://console.groq.com/docs/models")!
        case .openrouter: URL(string: "https://openrouter.ai/pricing")!
        case .google: URL(string: "https://ai.google.dev/gemini-api/docs/pricing")!
        }
    }

    var limitsDescription: String {
        switch self {
        case .groq:
            "開発者・事業者向けです。一般消費者としては利用できません。料金や利用上限はモデルとプランによって異なります。"
        case .openrouter:
            "料金やデータの取り扱いはモデルと転送先によって異なります。"
        case .google:
            "Gemini API は 18 歳以上の開発者の業務・専門用途向けです。18 歳未満が利用する可能性のあるアプリには使えません。EEA・英国・スイスの利用者に提供する場合は有料サービスに限られます。無料枠ではコード、会話や回答がサービス改善や人による確認に使われる場合があります。機密情報や個人情報を送信しないでください。"
        }
    }

    @ViewBuilder var links: some View {
        HStack(spacing: 12) {
            Link(self == .google ? "Gemini API 追加規約 ↗" : "利用規約 ↗", destination: termsPage)
            Link(policyTitle, destination: policyPage)
            Link("料金 ↗", destination: pricingPage)
            if self == .groq {
                Link("利用上限 ↗", destination: URL(string: "https://console.groq.com/docs/rate-limits")!)
            }
            if self == .google {
                Link("提供地域 ↗", destination: URL(string: "https://ai.google.dev/gemini-api/docs/available-regions")!)
            }
        }.font(.callout)
    }

    var placeholder: String {
        switch self {
        case .groq: "gsk_…"
        case .openrouter: "sk-or-v1-…"
        case .google: "Google AI Studio で発行した Gemini API キー"
        }
    }

    func acceptsKey(_ key: String) -> Bool {
        guard key.utf8.count >= 20 else { return false }
        if self == .google {
            guard key.utf8.count <= 4096 && (key.hasPrefix("AIza") || key.hasPrefix("AQ.")) else { return false }
        } else {
            guard key.utf8.count <= 256 && key.hasPrefix(self == .groq ? "gsk_" : "sk-or-v1-") else { return false }
        }
        return key.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                || byte == 45 || byte == 95 || (self == .google && (byte == 46 || byte == 61))
        }
    }
}

struct OpenCodeIntegration: Identifiable, Decodable, Sendable, Equatable {
    let id: String
    let name: String
    let acceptsKey: Bool
    let cliLogin: Bool

    var service: OpenCodeService? { OpenCodeService(rawValue: id) }
    var title: String { service == .google ? "Google AI Studio" : service?.title ?? name }

    var consent: String {
        switch service {
        case .google:
            "18 歳以上で、提供地域内で業務・専門用途のために本人のキーを使います。Google API 規約と Gemini API 追加規約に同意します。"
        case .groq:
            "18 歳以上で、開発・業務のために本人のキーを使い、サービスとモデルの利用条件に同意します。"
        case .openrouter:
            "18 歳以上で、本人のキーを使い、サービスとモデルの利用条件に同意します。"
        case nil:
            "本人のキーを使い、\(name) と利用するモデルの規約、料金、データの取り扱いに同意します。"
        }
    }

    func valid(_ key: String) -> Bool {
        guard acceptsKey else { return false }
        if let service { return service.acceptsKey(key) }
        return (1...4096).contains(key.utf8.count)
            && key.utf8.allSatisfy { (33...126).contains($0) }
            && !["gsk_", "sk-or-v1-", "AIza", "AQ."].contains(where: key.hasPrefix)
    }
}

// A registration can only be created from a fresh, confirmed sheet. Do not
// put its key in ProviderAction, ProviderStatus or a saved settings draft.
struct ProviderRegistration {
    let service: OpenCodeIntegration
    let path: String
    let key: String

    init?(service: OpenCodeIntegration, path: String, key: String, accepted: Bool) {
        guard accepted, service.valid(key) else { return nil }
        self.service = service
        self.path = path
        self.key = key
    }
}

struct ProviderKeyView: View {
    let provider: OpenCodeIntegration
    let path: String
    let submit: (ProviderRegistration) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var secret = ""
    @State private var checked = false
    @FocusState private var focused: Bool

    private var trimmed: String { secret.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                ModelSourceIcon(id: provider.id)
                Text("\(provider.title) の API キーを登録").font(.title3.bold())
            }
            Text("この Mac の OpenCode に保存します。ほかの OpenCode クライアントでも使えます。クラウド同期やモバイルにはキーを送りません。")
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: path).font(.caption.monospaced()).foregroundStyle(.secondary)
                .lineLimit(2).truncationMode(.middle).help(path)
            if let service = provider.service {
                HStack {
                    Link("キーの発行 ↗", destination: service.keysPage)
                    Link("接続手順 ↗", destination: service.guide)
                }
            } else {
                Text("接続先 ID　\(provider.id)").font(.callout.monospaced())
            }
            SecureField(provider.service?.placeholder ?? "API キー", text: $secret)
                .textFieldStyle(.roundedBorder).focused($focused).accessibilityIdentifier("providers.apiKey")
            if !trimmed.isEmpty && !provider.valid(trimmed) {
                Text("\(provider.title) の API キーを確認してください。").foregroundStyle(.orange)
            }
            if let service = provider.service {
                Text(service.limitsDescription).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                service.links
            } else {
                Text("提供元でキーを発行し、利用条件を確認してください。会話履歴やコードが送られ、モデルによって料金が発生します。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Link("OpenCode の接続手順 ↗", destination: URL(string: "https://opencode.ai/docs/cli/providers/")!)
            }
            Toggle(provider.consent, isOn: $checked)
                .toggleStyle(.checkbox)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("providers.acceptTerms")
            HStack {
                Spacer()
                Button("キャンセル") { secret = ""; dismiss() }.keyboardShortcut(.cancelAction)
                Button("登録") {
                    guard let entry = ProviderRegistration(service: provider, path: path, key: trimmed, accepted: checked) else { return }
                    submit(entry)
                    secret = ""
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(!checked || !provider.valid(trimmed))
                    .accessibilityIdentifier("providers.confirmRegistration")
            }
        }
        .frame(width: 436).padding(24)
        .onAppear { focused = true }
        .onDisappear { secret = ""; checked = false }
    }
}
#endif

#if os(macOS)
import Foundation
import GargantuaBridge
import GargantuaCore
import SwiftUI

extension AgentProvider {
    var guide: URL {
        switch self {
        case .codex: URL(string: "https://developers.openai.com/codex/cli/")!
        case .grok: URL(string: "https://x.ai/build")!
        case .opencode: URL(string: "https://opencode.ai/docs/")!
        }
    }

    var installer: String {
        switch self {
        case .codex: "https://chatgpt.com/codex/install.sh"
        case .grok: "https://x.ai/cli/install.sh"
        case .opencode: "https://opencode.ai/v2/install"
        }
    }
}

struct ProviderStatus: Decodable, Sendable {
    let provider: AgentProvider
    let enabled: Bool
    let executable: String?
    let path: String?
    let config: String?
    let version: String?
    let signedIn: Bool?
    let accountLabel: String?
    let bundlePath: String?
    let models: [ProviderModel]?
    var preferences: ProviderPreferences
    let canInstall: Bool
    let error: String?
    var connections: [String: String]?
    var integrations: [OpenCodeIntegration]?

    var summary: String {
        if !enabled { return "オフ" }
        if canInstall { return "未インストール" }
        if error == "missing" { return "実行ファイルが見つかりません" }
        if error != nil { return "要確認" }
        if provider.usesOpenCode, let models { return "\(models.count) 件のモデル" }
        if signedIn == true { return "サインイン済み" }
        if let accountLabel { return accountLabel }
        if signedIn == false { return "未ログイン" }
        return version == nil ? "確認できません" : "インストール済み"
    }
}

enum ProviderAction: Equatable {
    case check, install, login, register, disconnect(OpenCodeIntegration), update, enable(Bool), executable(String?), save(ProviderPreferences)

    var operation: String {
        switch self {
        case .check, .enable, .executable, .save: "check"
        case .install: "install"
        case .login, .register: "login"
        case .disconnect: "disconnect"
        case .update: "update"
        }
    }

    var progress: String {
        switch self {
        case .check: "確認中…"
        case .install: "インストール中…"
        case .update: "アップデート中…"
        case .login: "ブラウザでログインを完了してください。"
        case .register: "API キーを登録中…"
        case .disconnect: "API キーを削除中…"
        case .enable, .executable, .save: "設定を反映中…"
        }
    }

    var label: String {
        switch self {
        case .save: "保存"
        case .check: "再確認"
        case .install: "インストール"
        case .login: "ログイン"
        case .register: "キーを登録"
        case .disconnect: "キーを削除"
        case .update: "アップデート"
        case let .enable(state): state ? "オンにする" : "オフにする"
        case .executable(nil): "自動検出に戻す"
        case .executable: "実行ファイルを変更"
        }
    }

    func explanation(_ provider: AgentProvider, path: String?) -> String {
        switch self {
        case .install where provider.usesOpenCode:
            "OpenCode CLI を公式の配布元からインストールします。\n\n\(provider.installer)"
        case .install:
            "配布元の公式インストーラーを検証し、この Mac のユーザー環境にインストールします。シェルの設定が変更される場合があります。\n\n\(provider.installer)"
        case .update:
            "この Mac で \(provider.rawValue) update を実行します。ほかのアプリで進行中の処理にも影響する場合があります。\n\n\(path ?? "")"
        case let .enable(state):
            state ? "この Mac の \(provider.title) にあるモデルと会話を、すべてのプロフィールと外部操作を許可した「自分の端末」から利用できます。モデルによって料金が発生します。"
                  : "この Mac と「自分の端末」からの利用を停止します。実行中の会話は中断されます。CLI と履歴は残ります。"
        case let .executable(path):
            "この Mac のすべてのプロフィールで使用します。信頼できる実行ファイルだけを指定してください。実行中の会話は中断されます。\n\n\(path ?? "自動検出")"
        case .login: "\(provider.title) のログイン画面をブラウザで開きます。"
        case .register: ""
        case let .disconnect(service):
            "この Mac の OpenCode から Gargantua で登録した \(service.title) のキーを削除します。同じキーを使っているほかのアプリにも影響します。履歴は残ります。キー自体の失効は発行元で行ってください。"
        case .check, .save: ""
        }
    }
}

/// Owned by the local core connection so switching tabs during browser login
/// does not start a second job or discard the completion result.
@MainActor
final class ProviderManager: ObservableObject {
    @Published var drafts: [AgentProvider: ProviderPreferences] = [:]
    @Published private(set) var statuses: [AgentProvider: ProviderStatus] = [:]
    @Published private(set) var running: [AgentProvider: ProviderAction] = [:]
    @Published private(set) var notices: [AgentProvider: String] = [:]
    @Published private(set) var failures: [AgentProvider: String] = [:]
    @Published private(set) var checked: [AgentProvider: Date] = [:]

    private let connection: RustCoreConnection
    private var tasks: [AgentProvider: Task<Void, Never>] = [:]

    init(connection: RustCoreConnection) { self.connection = connection }

    func refresh(_ profile: ProfileID) {
        for provider in AgentProvider.allCases { start(.check, provider: provider, profile: profile) }
    }

    func cancel(_ provider: AgentProvider) {
        tasks[provider]?.cancel()
    }

    func start(_ action: ProviderAction, provider: AgentProvider, profile: ProfileID,
               registration: ProviderRegistration? = nil) {
        guard running[provider] == nil else { return }
        running[provider] = action
        notices[provider] = nil
        failures[provider] = nil
        tasks[provider] = Task {
            defer { running[provider] = nil; tasks[provider] = nil }
            do {
                let previous = statuses[provider]
                if case .save(let preferences) = action {
                    let params: CoreParameters = [
                        "profileId": .init(profile), "provider": .init(provider),
                        "confirmed": .init(true), "preferences": .init(preferences)
                    ]
                    try await connection.perform("harness.configure", params)
                    statuses[provider]?.preferences = preferences
                    drafts[provider] = nil
                    notices[provider] = "モデルと会話の設定を保存しました。"
                    return
                }
                let status = try await perform(action, provider: provider, profile: profile, registration: registration)
                let keepAccount = status.error == "busy" || status.error == "cancelled" || status.error == "invalidKey"
                if !keepAccount || previous == nil { statuses[provider] = status }
                checked[provider] = Date()
                if let error = status.error {
                    failures[provider] = problem(error, action: action)
                } else {
                    switch action {
                    case .login: notices[provider] = "ログインを完了しました。"
                    case .register: notices[provider] = "API キーを登録しました。最初の送信時に接続を確認します。"
                    case let .disconnect(service): notices[provider] = "\(service.title) のキーを OpenCode から削除しました。"
                    case .install: notices[provider] = "インストールしました。"
                    case .update:
                        notices[provider] = status.version == previous?.version
                            ? "アップデートを確認しました。バージョンに変更はありません。"
                            : "アップデートしました。"
                    default: break
                    }
                }
            } catch is CancellationError {
                notices[provider] = "操作をキャンセルしました。"
            } catch let fault as CoreFault where fault.kind == "Busy" {
                failures[provider] = problem("busy", action: action)
            } catch {
                failures[provider] = "設定を完了できませんでした。実行ファイルと接続を確認してから再確認してください。"
            }
        }
    }

    private func perform(_ action: ProviderAction, provider: AgentProvider, profile: ProfileID,
                         registration: ProviderRegistration?) async throws -> ProviderStatus {
        struct Options: Encodable { let enabled: Bool; let executable: String? }
        struct Job: Decodable { let ticket: UUID }
        struct Poll: Decodable { let result: ProviderStatus? }
        var params: CoreParameters = ["profileId": .init(profile), "provider": .init(provider), "confirmed": .init(action != .check)]
        let options: Options?
        switch action {
        case let .enable(enabled): options = Options(enabled: enabled, executable: statuses[provider]?.executable)
        case let .executable(path): options = Options(enabled: statuses[provider]?.enabled ?? false, executable: path)
        default: options = nil
        }
        if let options {
            params["options"] = .init(options)
            try await connection.perform("harness.configure", params)
            params["options"] = nil
        }
        params["operation"] = .init(action.operation)
        if action == .register, let registration {
            params["connection"] = .init(registration.service.id)
            params["termsAccepted"] = .init(true)
            params["apiKey"] = .init(registration.key)
            params["expectedPath"] = .init(registration.path)
        } else if case .disconnect(let service) = action, let path = statuses[provider]?.path {
            params["connection"] = .init(service.id)
            params["expectedPath"] = .init(path)
        }
        let job: Job = try await connection.request("harness.setup", params)
        params["apiKey"] = nil
        let ticket: CoreParameters = ["ticket": .init(job.ticket), "profileId": .init(profile)]
        do {
            while true {
                try await Task.sleep(for: .milliseconds(action == .check ? 90 : 300))
                let poll: Poll = try await connection.request("harness.poll", ticket)
                if let result = poll.result { return result }
            }
        } catch {
            Task { try? await connection.perform("harness.cancel", ticket) }
            throw error
        }
    }

    private func problem(_ code: String, action: ProviderAction) -> String {
        switch code {
        case "busy": "処理が進行中です。完了または停止してから再度お試しください。"
        case "timeout": "時間内に完了できませんでした。ネットワークを確認して再確認してください。"
        case "verification": "公式インストーラーの内容が変わったため実行を中止しました。公式手順をご利用ください。"
        case "noModels": "モデルを取得できません。OpenCode の接続先とバージョンを確認してください。"
        case "unsupported": "このバージョンの動作を確認できません。実行ファイルか公式の更新手順を確認してください。"
        case "missing": "指定した実行ファイルが見つかりません。場所を変更するか、自動検出に戻してください。"
        case "cancelled": "操作をキャンセルしました。"
        default: "\(action.label)に失敗しました。公式手順とネットワーク接続を確認してください。"
        }
    }
}
#endif

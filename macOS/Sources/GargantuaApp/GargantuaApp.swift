import AppKit
import SwiftUI

@main
enum GargantuaMain {
    @MainActor static func main() {
        if let status = DesktopUI.runIfAvailable() { exit(status) }
        GargantuaApplication.main()
    }
}

struct GargantuaApplication: App {
    @NSApplicationDelegateAdaptor(GargantuaApplicationDelegate.self) private var appDelegate
    @StateObject private var model = BrowserAppModel()

    var body: some Scene {
        WindowGroup("Gargantua") {
            BrowserShellView()
                .environmentObject(model)
                .frame(minWidth: 920, minHeight: 620)
                .task {
                    appDelegate.model = model
                    await model.bootstrap()
                }
                .onOpenURL { url in Task { await model.handleExternalInput(url) } }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("設定…") {
                    Task { await model.openSettingsTab() }
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(after: .newItem) {
                Button("新しいタブ") { Task { await model.newTab() } }
                    .keyboardShortcut("t", modifiers: .command)
                Button("エージェントタブを開く") { Task { await model.openAgentTab() } }
                    .keyboardShortcut("j", modifiers: [.command, .shift])
                    .disabled(model.activeProfile?.isEphemeral != false || model.cloud == nil)
                Button("新しいプライベートタブ") { Task { await model.newPrivateTab() } }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(model.isBootstrapping)
                Button("アドレスを開く") {
                    NotificationCenter.default.post(name: .focusGargantuaAddress, object: nil)
                }
                .keyboardShortcut("l", modifiers: .command)
            }
            CommandMenu("開発") {
                Button("開発者ツール") {
                    Task {
                        guard let tabID = model.selectedTabID else { return }
                        do {
                            try await model.openDeveloperTools(tabID: tabID)
                        } catch {
                            model.alertMessage = error.localizedDescription
                        }
                    }
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(model.selectedTabID == nil || model.showingTool || model.selectedLocalURL != nil)
            }
        }
    }
}

@MainActor
final class GargantuaApplicationDelegate: NSObject, NSApplicationDelegate {
    weak var model: BrowserAppModel?
    private var terminationInProgress = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        guard !terminationInProgress else { return .terminateLater }
        terminationInProgress = true
        Task {
            await model.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

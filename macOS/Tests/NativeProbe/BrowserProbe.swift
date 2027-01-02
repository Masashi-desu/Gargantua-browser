import AppKit
import Darwin
import Foundation
import GargantuaCore
import GargantuaEngine
import GargantuaFiles
import GargantuaRuntime
import GargantuaSync
import SwiftUI
import WebKit

/// Exercises the actual app coordinator without the user's window, profile or credentials.
@MainActor
@main
struct BrowserProbe {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ text: String) { description = text }
    }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        var status: Int32 = 1
        Task { @MainActor in
            let model = BrowserAppModel()
            let window = NSWindow(
                contentRect: .init(x: -10000, y: -10000, width: 840, height: 640),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            do {
                try await verify(model, window: window)
                status = 0
            } catch {
                FileHandle.standardError.write(Data("Browser verification failed: \(error)\n".utf8))
            }
            window.contentView?.subviews.forEach { $0.removeFromSuperview() }
            await model.shutdown()
            app.stop(nil)
            if let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero,
                modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                subtype: 0, data1: 0, data2: 0) {
                app.postEvent(wake, atStart: true)
            }
        }
        app.run()
        exit(status)
    }

    static func verify(_ model: BrowserAppModel, window: NSWindow) async throws {
        let env = ProcessInfo.processInfo.environment
        guard let home = env["GARGANTUA_HOME"], !FileManager.default.fileExists(atPath: home),
              let address = env["GARGANTUA_PROBE_URL"], let url = URL(string: address),
              url.scheme == "http", url.host == "127.0.0.1", url.port != nil,
              Bundle.main.executableURL?.lastPathComponent == "Gargantua CEF Conformance"
        else { throw Failure("Requires a disposable home, a loopback origin and a test bundle") }
        await model.bootstrap()
        try check(model)
        guard let runtime = model.runtime, model.snapshot.profiles.isEmpty else { throw Failure("Unexpected home") }
        guard let cloud = model.cloud, !cloud.enabled,
              !FileManager.default.fileExists(atPath: home + "/Sync/Settings.json") else {
            throw Failure("Cloud sync started without an explicit opt-in")
        }
        await model.newPrivateTab()
        try check(model)
        guard let initial = model.selectedTabID, model.activeProfile?.isEphemeral == true else {
            throw Failure("First launch requires a regular profile")
        }
        await model.openAgentTab()
        guard model.agentTab == nil, !model.isAgentTabSelected, model.alertMessage != nil else {
            throw Failure("Private browsing accepted the agent tab")
        }
        model.alertMessage = nil
        guard let localHomes = cloud.localHomes, try await localHomes().isEmpty else {
            throw Failure("Private profile was included in cloud homes")
        }
        try mount(model, in: window)
        model.addressText = url.appending(path: "first-private").absoluteString
        await model.navigateAddress()
        try await wait("private first launch", model) { model.selectedTab?.loadingState == .complete }
        model.addressText = URL(fileURLWithPath: home).deletingLastPathComponent().path
        await model.navigateAddress()
        guard model.selectedLocalURL != nil else { throw Failure("Private local view did not open") }
        await model.openSettingsTab()
        guard model.showsPrivateFileSettings, !model.isSettingsTabSelected, !model.showProfileChooser else {
            throw Failure("Private files should only expose the local display preference")
        }
        await model.closeTab(initial)
        try check(model)
        guard model.localFiles.isEmpty, !model.showsPrivateFileSettings else {
            throw Failure("Private file state retained after close")
        }
        let clean = try await runtime.core.checkedSnapshot()
        guard model.showProfileChooser, model.activeProfileID == nil, clean.profiles.isEmpty,
              clean.history.isEmpty, clean.tabs.isEmpty, clean.windows.isEmpty else {
            throw Failure("Private first launch left browser state")
        }
        await model.createProfile(name: "Probe", engineID: .webkit)
        try check(model)
        guard let profile = model.activeProfileID else { throw Failure("No active profile") }
        do {
            let homes = try await localHomes()
            guard homes.count == 1, case let .captured(id, nil) = homes.first, id == profile else {
                throw Failure("Unchanged starter home must stay local")
            }
            try await exercise(model, window: window, address: url, profile: profile)
        } catch {
            window.contentView?.subviews.forEach { $0.removeFromSuperview() }
            try? await runtime.deleteProfile(profile)
            throw error
        }
        window.contentView?.subviews.forEach { $0.removeFromSuperview() }
        do { try await runtime.deleteProfile(profile) }
        catch { throw Failure("Profile cleanup after restart: \(error)") }
        let state = await runtime.snapshot()
        guard state.profiles.isEmpty && state.tabs.isEmpty && state.history.isEmpty,
              model.activeProfileID == nil, model.showProfileChooser else {
            throw Failure("Profile cleanup left browser records")
        }
        print("PASS: Native browser coordinator, local file browsing, cloud opt-in and home exclusions, WebKit, CEF renderer recovery, cancellation, timeout, title changes, source navigation, one-time engine choice, redirect rollback, POST protection, private cleanup and Rust service crash recovery")
    }

    static func check(_ model: BrowserAppModel) throws {
        if let error = model.alertMessage { throw Failure(error) }
    }

    static func wait(_ label: String, _ model: BrowserAppModel, _ condition: () -> Bool) async throws {
        let limit = ContinuousClock.now.advanced(by: .seconds(15))
        repeat {
            if let error = model.alertMessage { throw Failure("\(label): \(error)") }
            if condition() { return }
            try await Task.sleep(for: .milliseconds(30))
        } while ContinuousClock.now < limit
        throw Failure("Timed out during \(label), state \(String(describing: model.selectedTab?.loadingState))")
    }

    static func mount(_ model: BrowserAppModel, in window: NSWindow) throws {
        guard let surface = model.selectedSession as? any MacEngineSurfaceProviding,
              let view = surface.nativeView, let parent = window.contentView else {
            throw Failure("Missing engine surface")
        }
        parent.subviews.forEach { $0.removeFromSuperview() }
        view.frame = parent.bounds
        parent.addSubview(view)
        window.orderFront(nil)
        surface.surfaceDidAttach()
    }

    enum TestChild: String {
        case core = "Contents/Helpers/gargantua-core"
        case renderer = "Contents/Frameworks/Gargantua Helper (Renderer).app/Contents/MacOS/Gargantua Helper (Renderer)"
    }

    static func interruptTestChildren(_ role: TestChild) throws {
        let helper = Bundle.main.bundleURL.appending(path: role.rawValue)
        var interrupted = false
        var children = [pid_t](repeating: 0, count: 64)
        let listed = children.withUnsafeMutableBytes { proc_listchildpids(getpid(), $0.baseAddress, Int32($0.count)) }
        guard listed > 0 else { throw Failure("No service child") }
        for pid in children where pid > 0 {
            var path = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
            let size = path.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
            guard size > 0 else { continue }
            let file = URL(fileURLWithPath: String(decoding: path.prefix { $0 != 0 }, as: UTF8.self))
            guard file.resolvingSymlinksInPath() == helper.resolvingSymlinksInPath() else { continue }
            if kill(pid, SIGKILL) == 0 { interrupted = true }
        }
        guard interrupted else { throw Failure("No matching test child in this disposable bundle") }
    }

    static func exercise(
        _ model: BrowserAppModel, window: NSWindow, address: URL, profile: ProfileID
    ) async throws {
        try mount(model, in: window)
        try await wait("dashboard", model) { model.selectedTab?.loadingState == .complete }
        model.addressText = address.absoluteString
        await model.navigateAddress()
        try check(model)
        try mount(model, in: window)
        try await wait("initial visit", model) { model.snapshot.history.count == 1 }
        guard let tabID = model.selectedTabID else { throw Failure("Missing tab") }
        let visit = model.snapshot.history[0].id
        await model.handleExternalInput(GargantuaInternalURL.agents)
        guard model.agentTab == nil else { throw Failure("A deep link opened an agent tab") }
        await model.openAgentTab()
        guard let first = model.selectedTabID, first != tabID, let workspace = model.agentTab,
              model.addressText == "gargantua://agents" else { throw Failure("Agent tab did not open") }
        workspace.selectProvider(.opencode)
        await model.openAgentTab()
        guard let second = model.selectedTabID, second != first, let other = model.agentTab,
              other !== workspace, other.provider != workspace.provider else { throw Failure("Agent tab was reused") }
        await model.navigateAddress("gargantua://settings/providers")
        guard model.selectedTabID == second, model.isSettingsTabSelected, model.settingsPage == .providers,
              model.addressText == "gargantua://settings/providers" else {
            throw Failure("Typed settings URL escaped the current tab")
        }
        await model.navigateAddress("gargantua://agents")
        guard model.selectedTabID == second, model.agentTab != nil, model.activeTabs.count == 3 else {
            throw Failure("Typed agent URL escaped the current tab")
        }
        await model.closeTab(second)
        guard model.agentTab === workspace, workspace.provider == .opencode else {
            throw Failure("Switching tabs lost the selected provider")
        }
        await model.closeTab(first)
        guard !model.showingTool, model.agentTab == nil, model.selectedTabID == tabID,
              model.snapshot.history.map(\.id) == [visit] else {
            throw Failure("Agent tab leaked into browser navigation")
        }
        for engine in [RenderingEngineID.webkit, .chromium, .webkit] {
            if model.selectedTab?.engineID != engine {
                await model.switchEngine(to: engine)
                try await wait("switch to \(engine)", model) {
                    model.selectedSession?.engineID == engine && model.selectedTab?.engineID == engine
                        && model.selectedTab?.loadingState == .complete
                }
                try mount(model, in: window)
            }
            if engine == .chromium {
                try await verifyRendererLoss(model, window: window, chromium: tabID)
            }
            // Engines can report the document title after completing navigation,
            // especially after renderer recovery. Snapshot the finished web page.
            try await wait("page before local files (\(engine))", model) {
                model.selectedTab?.url == address && model.selectedTab?.loadingState == .complete
                    && model.selectedTab?.title == "Native Probe"
            }
            try await verifyLocalFiles(model, tabID: tabID, window: window)
            let page = try await model.selectedSession?.evaluateJavaScript("document.title")
            guard page == .string("Native Probe"), model.selectedTabID == tabID,
                  model.snapshot.history.map(\.id) == [visit], model.selectedTab?.url == address,
                  model.selectedTab?.profileID == profile else { throw Failure("Engine switch lost tab identity") }
        }
        await model.newPrivateTab()
        try check(model)
        guard let privateID = model.activeProfileID, model.activeProfile?.isEphemeral == true,
              let privateTab = model.selectedTabID else { throw Failure("Missing private tab") }
        try mount(model, in: window)
        model.addressText = address.appending(path: "private").absoluteString
        await model.navigateAddress()
        try await wait("private load", model) { model.selectedTab?.loadingState == .complete }
        await model.closeTab(privateTab)
        try await wait("return from private browsing", model) { model.selectedTabID == tabID }
        guard model.snapshot.history.map(\.id) == [visit],
              !model.snapshot.profiles.contains(where: { $0.id == privateID }) else {
            throw Failure("Private state leaked after close")
        }

        await model.newPrivateTab()
        try check(model)
        try mount(model, in: window)
        model.addressText = address.appending(path: "abandoned").absoluteString
        await model.navigateAddress()
        try await wait("private document", model) { model.selectedTab?.loadingState == .complete }
        let original = model.selectedSession?.sessionID
        try interruptTestChildren(.core)
        try await wait("service recovery", model) {
            model.activeProfileID == profile && model.selectedTabID == tabID &&
            model.selectedSession != nil && model.selectedSession?.sessionID != original && !model.isBootstrapping
        }
        try mount(model, in: window)
        // The stored tab may still describe the last successful document
        // before WebKit starts its new navigation. Check the new surface itself.
        let limit = ContinuousClock.now.advanced(by: .seconds(15))
        repeat {
            try check(model)
            let title = try? await model.selectedSession?.evaluateJavaScript("document.title")
            if title == .string("Native Probe") && model.selectedTab?.loadingState == .complete { break }
            guard ContinuousClock.now < limit else { throw Failure("Recovery did not render the regular tab") }
            try await Task.sleep(for: .milliseconds(30))
        } while true
        guard let runtime = model.runtime else { throw Failure("Runtime lost during recovery") }
        let state = try await runtime.core.checkedSnapshot()
        guard state.history.map(\.id) == [visit] else { throw Failure("Recovery changed the regular history") }
        guard state.profiles.map(\.id) == [profile], state.tabs.map(\.id) == [tabID] else {
            throw Failure("Recovery changed tab identity or retained private state")
        }
        try await verifySwitchCancellation(model, address: address)
        for source in [RenderingEngineID.webkit, .chromium] {
            if model.selectedTab?.engineID != source {
                try await verifyLateTitle(model, address: address, target: source)
                try mount(model, in: window)
            }
            try await verifySwitchRefusals(model, address: address, source: source)
        }
        try await verifyUnavailableEngine(model, window: window, runtime: runtime)
    }

    private struct FileMenuProbe: View {
        let folder: URL
        let browser: LocalFileBrowser
        @FocusState private var addressFocused: Bool

        var body: some View {
            LocalFileBrowserView(url: folder, browser: browser, addressFocused: $addressFocused,
                                 open: { _ in }, reload: {})
        }
    }

    /// Ask the actual table and its background for their menus without
    /// displaying a menu, launching Finder or modifying the clipboard.
    private static func verifyFileMenus(_ model: BrowserAppModel, tabID: TabID, window: NSWindow) async throws {
        guard let parent = window.contentView, let browser = model.localFiles[tabID],
              let folder = browser.url else { throw Failure("No folder to inspect") }
        let host = NSHostingView(rootView: FileMenuProbe(folder: folder, browser: browser))
        host.frame = parent.bounds
        parent.addSubview(host)
        defer { host.removeFromSuperview() }
        func table(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            for child in view.subviews {
                if let found = table(in: child) { return found }
            }
            return nil
        }
        try await wait("file list", model) {
            host.layoutSubtreeIfNeeded()
            return table(in: host)?.numberOfRows == 1
        }
        guard let list = table(in: host) else { throw Failure("Missing file list") }
        let row = list.rect(ofRow: 0)
        for (file, y) in [(true, row.midY), (false, row.maxY + 40)] {
            let point = list.convert(NSPoint(x: row.midX, y: y), to: nil)
            guard let event = NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
                  let menu = list.menu(for: event) ?? host.menu(for: event) else {
                throw Failure("Missing file or background context menu")
            }
            menu.update()
            let titles = menu.items.map(\.title)
            guard titles.contains("Finder で表示"), titles.contains("パスをコピー"),
                  titles.contains("開く") == file, titles.contains("既定のアプリで開く") == file else {
                throw Failure("Incorrect actions in the file or background context menu")
            }
        }
    }

    static func verifyLocalFiles(_ model: BrowserAppModel, tabID: TabID, window: NSWindow) async throws {
        guard let home = ProcessInfo.processInfo.environment["GARGANTUA_HOME"],
              let sessionID = model.selectedSession?.sessionID, let runtime = model.runtime else {
            throw Failure("Missing disposable home or engine")
        }
        let manager = FileManager.default
        let folder = URL(fileURLWithPath: home).deletingLastPathComponent()
            .appendingPathComponent("資料 #\(UUID())", isDirectory: true)
        let child = folder.appendingPathComponent("Folder", isDirectory: true)
        let file = child.appendingPathComponent("日本語 # %20 ?.txt")
        try manager.createDirectory(at: child, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: folder) }
        let empty = LocalFileBrowser()
        guard empty.resolve("~", home: folder).path == folder.path,
              empty.resolve("~/Folder", home: folder).path == child.path,
              empty.resolve("./Folder", home: folder).path == child.path else {
            throw Failure("Home-relative paths did not resolve from a web page")
        }
        try Data("local".utf8).write(to: file)
        try Data().write(to: folder.appendingPathComponent(".hidden"))
        let before = try await runtime.core.checkedSnapshot()
        model.addressText = folder.path
        await model.navigateAddress()
        try check(model)
        guard case let .directory(entries) = model.localFiles[tabID]?.content,
              entries.map(\.name) == ["Folder", ".hidden"], entries[1].isHidden,
              model.localFiles[tabID]?.entries(showHidden: false)?.map(\.name) == ["Folder"],
              model.localFiles[tabID]?.entries(showHidden: true)?.count == 2,
              model.selectedSession == nil, model.addressText == folder.path else {
            throw Failure("Local listing or visible address is incorrect")
        }
        await model.openSettingsTab()
        guard model.isSettingsTabSelected, model.settingsPage == .files,
              model.addressText == GargantuaInternalURL.settings(.files).absoluteString else {
            throw Failure("Missing file preferences in Settings")
        }
        if let id = model.selectedTabID { await model.closeTab(id) }
        guard model.addressText == folder.path else { throw Failure("Lost local path when closing Settings") }
        await model.openLocalItem(entries[0].url, in: tabID)
        guard case let .directory(children) = model.localFiles[tabID]?.content,
              children.first?.name == file.lastPathComponent else { throw Failure("Child folder did not open") }
        try await verifyFileMenus(model, tabID: tabID, window: window)
        model.addressText = "./" + file.lastPathComponent
        await model.navigateAddress()
        guard case .file(.text("local")) = model.localFiles[tabID]?.content, model.addressText == file.path else {
            throw Failure("Relative file address did not open")
        }
        await model.goBack()
        guard model.selectedLocalURL?.path == child.path else { throw Failure("Back to child failed") }
        await model.goForward()
        guard model.selectedLocalURL?.path == file.path else { throw Failure("Forward to file failed") }
        await model.goToParentFolder()
        guard model.selectedLocalURL?.path == child.path else { throw Failure("Parent folder failed") }
        await model.goBack()
        guard model.selectedLocalURL?.path == file.path else { throw Failure("Back after Up failed") }
        try manager.removeItem(at: file)
        await model.reload()
        guard case .unavailable = model.localFiles[tabID]?.content else { throw Failure("Missing file not reported") }
        try Data("again".utf8).write(to: file)
        model.addressText = file.absoluteString
        await model.navigateAddress()
        guard case .file(.text("again")) = model.localFiles[tabID]?.content, model.addressText == file.path else {
            throw Failure("Encoded file URL did not open")
        }
        let html = child.appendingPathComponent("test.html")
        let markup = "<img src='/not-a-request'><script>window.close()</script>"
        try Data(markup.utf8).write(to: html)
        model.addressText = "./test.html"
        await model.navigateAddress()
        guard case let .file(.text(source)) = model.localFiles[tabID]?.content, source == markup else {
            throw Failure("Active markup was not presented as plain text")
        }
        let binary = child.appendingPathComponent("data.bin")
        try Data([0, 1, 2]).write(to: binary)
        let link = child.appendingPathComponent("link")
        try manager.createSymbolicLink(at: link, withDestinationURL: file)
        let escape = child.appendingPathComponent("outside")
        try manager.createSymbolicLink(at: escape, withDestinationURL: folder)
        guard case .file(.unsupported) = await LocalFileBrowser.load(binary),
              case .file(.text("again")) = await LocalFileBrowser.load(link),
              case .unavailable = await LocalFileBrowser.load(escape, within: child),
              case .unavailable = await LocalFileBrowser.load(URL(fileURLWithPath: "/dev/null")) else {
            throw Failure("Unexpected binary file, symlink or device preview")
        }
        await model.goBack()
        let after = try await runtime.core.checkedSnapshot()
        guard before.tabs == after.tabs, before.history == after.history, before.bookmarks == after.bookmarks else {
            throw Failure("Local view changed web state")
        }
        for _ in 0..<3 { await model.goBack() }
        guard model.selectedSession?.sessionID == sessionID, model.selectedLocalURL == nil,
              model.addressText == model.selectedTab?.url?.absoluteString else {
            throw Failure("Back from a local directory did not restore the original page")
        }
    }

    static func verifyLateTitle(
        _ model: BrowserAppModel, address: URL, target: RenderingEngineID
    ) async throws {
        let page = address.appending(path: "title")
        model.addressText = page.absoluteString
        await model.navigateAddress()
        try await wait("safe navigation after POST", model) {
            model.selectedTab?.url == page && model.selectedTab?.loadingState == .complete
        }
        guard let home = ProcessInfo.processInfo.environment["GARGANTUA_HOME"],
              let session = model.selectedSession, session.engineID == .webkit else {
            throw Failure("No original document for the late title test")
        }
        let signals = URL(fileURLWithPath: home).deletingLastPathComponent()
        let history = model.snapshot.history.map(\.id)
        await model.switchEngine(to: target)
        try await wait("delayed candidate before title update", model) {
            FileManager.default.fileExists(atPath: signals.appending(path: "title").path)
        }
        // The old engine is still live and may change its title (e.g. unread
        // count) while the replacement is loading the same GET document.
        _ = try await session.evaluateJavaScript("document.title = 'Original updated'")
        let title = try await session.evaluateJavaScript("document.title")
        guard title == .string("Original updated") else { throw Failure("Source title did not change") }
        try Data().write(to: signals.appending(path: "release-title"))
        try await wait("safe switch after POST and title update", model) {
            model.selectedSession?.engineID == target && model.selectedTab?.engineID == target
                && model.selectedTab?.title == "Native Probe"
        }
        guard model.snapshot.history.map(\.id) == history else { throw Failure("Late title duplicated the visit") }
    }

    static func verifyUnavailableEngine(
        _ model: BrowserAppModel, window: NSWindow, runtime: GargantuaRuntime
    ) async throws {
        // Simulate a previously installed provider being removed in this build.
        let missing = RenderingEngineID(rawValue: "org.gargantua.engine.missing")
        guard var profile = model.activeProfile, let original = model.selectedTabID else {
            throw Failure("No original profile")
        }
        let before = try await runtime.core.checkedSnapshot()
        profile.preferredEngine = missing
        try await runtime.updateProfile(profile)
        await model.newTab()
        try check(model)
        guard let first = model.newTabEngineChoice, first.preferred == missing else {
            throw Failure("Missing engine was silently replaced")
        }
        model.newTabEngineChoice = nil
        await model.newTab()
        try check(model)
        guard let current = model.newTabEngineChoice, first.id != current.id else { throw Failure("Missing retry") }
        await model.chooseNewTabEngine(.webkit, for: first)
        guard model.newTabEngineChoice?.id == current.id, model.selectedTabID == original else {
            throw Failure("Stale engine selection was accepted")
        }
        await model.chooseNewTabEngine(.webkit, for: current)
        try check(model)
        try mount(model, in: window)
        try await wait("one-time WebKit choice", model) {
            model.selectedTabID != original && model.selectedTab?.engineID == .webkit &&
                model.selectedTab?.loadingState == .complete
        }
        let after = try await runtime.core.checkedSnapshot()
        guard model.newTabEngineChoice == nil, after.profiles.first?.preferredEngine == missing,
              after.tabs.count == before.tabs.count + 1, model.selectedTab?.url?.scheme == "gargantua-dashboard",
              after.tabs.first(where: { $0.id == original }) == before.tabs.first(where: { $0.id == original }),
              after.history.map(\.id) == before.history.map(\.id) else {
            throw Failure("Temporary engine choice altered a previous tab, preference or history")
        }
    }

    static func verifyRendererLoss(
        _ model: BrowserAppModel, window: NSWindow, chromium: TabID
    ) async throws {
        await model.newTab()
        try check(model)
        try mount(model, in: window)
        try await wait("second WebKit tab", model) {
            model.selectedTab?.engineID == .webkit && model.selectedTab?.loadingState == .complete
        }
        guard let other = model.selectedTabID, other != chromium, let webkit = model.selectedSession else {
            throw Failure("No independent WebKit tab")
        }
        _ = try await webkit.evaluateJavaScript("window.survivor = true")
        try interruptTestChildren(.renderer)
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while model.alertMessage == nil {
            guard ContinuousClock.now < deadline else { throw Failure("No renderer exit notification") }
            try await Task.sleep(for: .milliseconds(30))
        }
        model.alertMessage = nil
        try await wait("renderer crash", model) {
            model.snapshot.tabs.first(where: { $0.id == chromium })?.loadingState == .crashed
        }
        let marker = try await webkit.evaluateJavaScript("window.survivor === true ? 'alive' : 'lost'")
        guard marker == .string("alive"), model.selectedTabID == other,
              model.selectedSession?.sessionID == webkit.sessionID else { throw Failure("WebKit tab lost") }
        await model.closeTab(other)
        try await wait("return to crashed tab", model) { model.selectedTabID == chromium }
        try mount(model, in: window)
        await model.reload()
        try await wait("renderer restart", model) {
            model.selectedTab?.engineID == .chromium && model.selectedTab?.loadingState == .complete
        }
    }

    static func verifySwitchCancellation(_ model: BrowserAppModel, address: URL) async throws {
        guard let home = ProcessInfo.processInfo.environment["GARGANTUA_HOME"],
              let session = model.selectedSession, session.engineID == .webkit else {
            throw Failure("Missing test workspace or WebKit session")
        }
        let signals = URL(fileURLWithPath: home).deletingLastPathComponent()
        var cancelled: EngineSwitchPlan?
        for action in ["cancel", "timeout", "move"] {
            let source = address.appending(path: action)
            model.addressText = source.absoluteString
            await model.navigateAddress()
            try await wait("source before \(action)", model) {
                model.selectedTab?.url == source && model.selectedTab?.loadingState == .complete
            }
            let history = model.snapshot.history.map(\.id)
            _ = try await session.evaluateJavaScript("window.stillHere = 'original'")
            await model.switchEngine(to: .chromium, timeout: .seconds(action == "timeout" ? 4 : 15))
            try await wait("delayed candidate \(action)", model) {
                FileManager.default.fileExists(atPath: signals.appending(path: action).path)
            }
            guard let plan = model.cancellableEngineSwitch else { throw Failure("No cancellable switch") }
            if action == "move" {
                _ = try await session.evaluateJavaScript("""
                    (() => {
                        const link = document.createElement('a');
                        link.href = '/probe/after';
                        document.body.appendChild(link);
                        setTimeout(() => link.click(), 50);
                        return true;
                    })()
                    """)
                try await wait("source changed while replacement was loading", model) {
                    model.selectedTab?.url == address.appending(path: "after")
                        && model.selectedTab?.loadingState == .complete && model.cancellableEngineSwitch == nil
                }
                guard model.selectedSession?.sessionID == session.sessionID,
                      model.snapshot.history.count == history.count + 1 else {
                    throw Failure("Original engine no longer owns the navigation")
                }
                continue
            }
            if let cancelled {
                await model.cancelEngineSwitch(cancelled)
                guard model.cancellableEngineSwitch?.id == plan.id else { throw Failure("Stale cancel won") }
                let limit = ContinuousClock.now.advanced(by: .seconds(8))
                while model.alertMessage == nil {
                    guard ContinuousClock.now < limit else { throw Failure("Missing timeout") }
                    try await Task.sleep(for: .milliseconds(30))
                }
                guard model.alertMessage?.contains("時間内") == true else { throw Failure("Unexpected timeout result") }
                model.alertMessage = nil
            } else {
                _ = try await session.evaluateJavaScript("document.title = 'Original retained'")
                await model.cancelEngineSwitch(plan)
                try await wait("updated title after cancellation", model) {
                    model.selectedTab?.title == "Original retained"
                }
                cancelled = plan
            }
            try check(model)
            let marker = try await session.evaluateJavaScript("window.stillHere")
            guard model.cancellableEngineSwitch == nil, model.selectedSession?.sessionID == session.sessionID,
                  model.selectedTab?.url == source, model.snapshot.history.map(\.id) == history,
                  marker == .string("original") else { throw Failure("Lost original page after \(action)") }
        }
    }

    static func verifySwitchRefusals(
        _ model: BrowserAppModel, address: URL, source: RenderingEngineID
    ) async throws {
        let page = address.appending(path: "check-\(source.rawValue)")
        let target: RenderingEngineID = source == .webkit ? .chromium : .webkit
        model.addressText = page.absoluteString
        await model.navigateAddress()
        try await wait("source page", model) {
            model.selectedTab?.url == page && model.selectedTab?.loadingState == .complete
        }
        guard let session = model.selectedSession, session.engineID == source,
              let tab = model.selectedTabID else { throw Failure("Missing source session") }
        let history = model.snapshot.history.map(\.id)
        _ = try await session.evaluateJavaScript("window.originalDocument = 'preserved'")
        await model.switchEngine(to: target)
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while model.alertMessage == nil {
            guard ContinuousClock.now < deadline, model.selectedSession?.sessionID == session.sessionID else {
                throw Failure("Redirected candidate did not roll back to \(source)")
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        model.alertMessage = nil
        let marker = try await session.evaluateJavaScript("window.originalDocument")
        guard marker == .string("preserved"), model.selectedTabID == tab,
              model.selectedSession?.sessionID == session.sessionID, model.selectedTab?.engineID == source,
              model.selectedTab?.url == page, model.snapshot.history.map(\.id) == history else {
            throw Failure("Rejected candidate affected the source or its history")
        }
        _ = try await session.evaluateJavaScript("""
            (() => {
                const form = document.createElement('form');
                form.method = 'POST';
                form.action = location.pathname + '/submitted';
                document.body.appendChild(form);
                setTimeout(() => form.submit(), 50);
                return true;
            })()
            """)
        try await wait("POST in \(source)", model) {
            model.selectedTab?.url == page.appending(path: "submitted") && model.selectedTab?.loadingState == .complete
        }
        guard model.selectedTab?.replaySafety == .prohibited else { throw Failure("Unsafe replay in \(source)") }
        let afterPost = model.snapshot.history.map(\.id)
        await model.switchEngine(to: target)
        let title = try await session.evaluateJavaScript("document.title")
        guard model.alertMessage?.contains("再送") == true, title == .string("Submitted"), model.selectedTabID == tab,
              model.selectedTab?.engineID == source, model.selectedSession?.sessionID == session.sessionID,
              model.snapshot.history.map(\.id) == afterPost else { throw Failure("POST was replayed or lost") }
        model.alertMessage = nil
    }
}

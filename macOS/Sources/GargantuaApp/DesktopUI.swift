import AppKit
import Combine
import GargantuaCore
import GargantuaFiles
import GargantuaSync
import Security
import SwiftUI

private typealias DesktopCallback = @convention(c) (UnsafePointer<CChar>, UInt) -> Void
private typealias DesktopPump = @convention(c) () -> Void
private typealias DesktopRun = @convention(c) (UnsafePointer<CChar>, DesktopCallback, DesktopPump?, Bool) -> Int32
private typealias DesktopPublish = @convention(c) (UnsafePointer<CChar>) -> Bool
private typealias DesktopFinish = @convention(c) (Bool) -> Void

/// Tauri owns the app event loop. The original SwiftUI entry point is still
/// available for recovery, and there is never a nested NSApplication.run().
@MainActor
final class DesktopUI: NSObject, NSTextFieldDelegate {
    private(set) static var instance: DesktopUI?
    private let publish: DesktopPublish
    private let finish: DesktopFinish
    private(set) lazy var model = BrowserAppModel(usesDesktopUI: true)
    private(set) weak var window: NSWindow?
    private var content: NSHostingView<AnyView>?
    private lazy var address = NSTextField()
    private lazy var addressGroup = NSStackView()
    private lazy var bookmark = NSButton()
    private lazy var identity = NSImageView()
    private var observeModel: AnyCancellable?
    private var observeAgent: AnyCancellable?
    private let prompts = DesktopProtectedSheets()
    private lazy var avatars = DesktopSettings(model: model, prompts: prompts) {}
    private var settingsViews: [TabID: DesktopSettings] = [:]
    private var settingsID: TabID?
    var settings: DesktopSettings? { settingsID.flatMap { settingsViews[$0] } }
    private var activeDocument: DesktopSettingsDocument?
    private var rasterTask: Task<Void, Never>?
    private var rasterRevision: String?
    private var rasterBytes: String?
    private weak var workspace: AgentWorkspace?
    private var watchTurn: Task<Void, Never>?
    private var turn: String?
    private var approval: UUID?
    private var updateScheduled = false
    private var shuttingDown = false
    private var lastState: Data?
    private var publishedControls: [String: CGFloat]?

    private init(publish: DesktopPublish, finish: DesktopFinish) {
        self.publish = publish
        self.finish = finish
    }

    private static func libraryURL() -> URL? {
        let app = Bundle.main.bundleURL.resolvingSymlinksInPath()
        if app.pathExtension == "app" {
            let file = app.appendingPathComponent("Contents/Frameworks/libgargantua_ui.dylib")
            var bundle: SecStaticCode?
            var binary: SecStaticCode?
            var requirement: SecRequirement?
            guard file.resolvingSymlinksInPath() == file.standardizedFileURL,
                  SecStaticCodeCreateWithPath(app as CFURL, [], &bundle) == errSecSuccess, let bundle,
                  SecStaticCodeCheckValidity(bundle, [], nil) == errSecSuccess,
                  SecStaticCodeCreateWithPath(file as CFURL, [], &binary) == errSecSuccess, let binary,
                  SecRequirementCreateWithString("identifier \"org.gargantua.browser.ui\"" as CFString,
                                                 [], &requirement) == errSecSuccess, let requirement,
                  SecStaticCodeCheckValidity(binary, [], requirement) == errSecSuccess else { return nil }
            return file
        }
        #if SWIFT_PACKAGE
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/rust/libgargantua_ui.dylib")
        #else
        return nil
        #endif
    }

    static func runIfAvailable(hidden: Bool = false) -> Int32? {
        let process = ProcessInfo.processInfo
        guard !process.arguments.contains("--native-ui"), process.environment["GARGANTUA_UI"] != "native" else {
            return nil
        }
        guard let url = libraryURL(), let root = try? BrowserAppModel.applicationSupportRoot(),
              let library = dlopen(url.path, RTLD_NOW | RTLD_LOCAL),
              let entry = dlsym(library, "gargantua_ui_run"),
              let update = dlsym(library, "gargantua_ui_publish"),
              let end = dlsym(library, "gargantua_ui_finish") else {
            NSLog("Gargantua: the common UI is unavailable, starting the native shell.")
            return nil
        }
        let run = unsafeBitCast(entry, to: DesktopRun.self)
        instance = DesktopUI(publish: unsafeBitCast(update, to: DesktopPublish.self),
                             finish: unsafeBitCast(end, to: DesktopFinish.self))
        let callback: DesktopCallback = { data, handle in
            let bytes = Data(bytes: data, count: strlen(data))
            MainActor.assumeIsolated { DesktopUI.instance?.receive(bytes, handle: handle) }
        }
        let result = root.path.withCString { run($0, callback, nil, hidden) }
        instance?.model.finishDesktopShutdown()
        instance = nil
        return result
    }

    private func receive(_ bytes: Data, handle: UInt) {
        guard let event = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let kind = event["kind"] as? String else { return }
        switch kind {
        case "ready":
            guard let pointer = UnsafeRawPointer(bitPattern: handle) else { return }
            install(in: Unmanaged<NSWindow>.fromOpaque(pointer).takeUnretainedValue())
        case "geometry": arrange(event)
        case "shutdown":
            guard !shuttingDown else { return }
            shuttingDown = true
            watchTurn?.cancel()
            observeModel = nil
            observeAgent = nil
            // Detach the hosting tree before Chromium starts closing its
            // native children. The window outlives CEF in the Tauri loop.
            content?.removeFromSuperview()
            content = nil
            addressGroup.removeFromSuperview()
            Task {
                await model.shutdown()
                finish(true)
            }
        case "url":
            if let text = event["value"] as? String, let url = URL(string: text) {
                Task { await model.handleExternalInput(url) }
            }
        default:
            Task { await perform(kind, event) }
        }
    }

    private func install(in window: NSWindow) {
        guard let parent = window.contentView else { finish(true); return }
        self.window = window
        let host = NSHostingView(rootView: AnyView(
            BrowserShellView(embedded: true).environmentObject(model).modifier(DesktopProtectedPresenter(prompts))
        ))
        host.sizingOptions = []
        host.frame = parent.bounds
        host.autoresizingMask = [.height, .width]
        parent.addSubview(host)
        content = host
        installAddress(in: parent)
        for notification in [NSWindow.didResizeNotification, NSWindow.didEnterFullScreenNotification,
                             NSWindow.didExitFullScreenNotification, NSWindow.didChangeScreenNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowChanged),
                                                   name: notification, object: window)
        }
        observeModel = model.objectWillChange.sink { [weak self] in self?.scheduleUpdate() }
        update()
        Task {
            await model.bootstrap()
            scheduleUpdate()
        }
    }

    private func installAddress(in parent: NSView) {
        address.isBezeled = false
        address.drawsBackground = false
        address.usesSingleLineMode = true
        address.lineBreakMode = .byTruncatingTail
        address.font = .systemFont(ofSize: 13)
        address.placeholderString = "検索語、URL、ローカルパスを入力"
        address.setAccessibilityLabel("アドレス")
        address.target = self
        address.action = #selector(submitAddress)
        address.delegate = self
        address.setContentHuggingPriority(.defaultLow, for: .horizontal)
        address.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bookmark.isBordered = false
        bookmark.target = self
        bookmark.action = #selector(toggleBookmark)
        bookmark.toolTip = "ブックマークを切り替え"
        bookmark.setAccessibilityLabel("ブックマークを切り替え")
        identity.contentTintColor = .secondaryLabelColor
        addressGroup.orientation = .horizontal
        addressGroup.alignment = .centerY
        addressGroup.spacing = 7
        addressGroup.edgeInsets = NSEdgeInsets(top: 1, left: 10, bottom: 1, right: 9)
        addressGroup.wantsLayer = true
        addressGroup.layer?.cornerRadius = 8
        addressGroup.addArrangedSubview(identity)
        addressGroup.addArrangedSubview(address)
        addressGroup.addArrangedSubview(bookmark)
        addressGroup.isHidden = true
        parent.addSubview(addressGroup)
    }

    func controlTextDidBeginEditing(_ obj: Notification) { model.isEditingAddress = true }
    func controlTextDidEndEditing(_ obj: Notification) {
        model.isEditingAddress = false
        scheduleUpdate()
    }

    @objc private func submitAddress() {
        let text = address.stringValue
        window?.makeFirstResponder(nil)
        Task { await model.navigateAddress(text) }
    }

    @objc private func toggleBookmark() {
        Task { await model.toggleBookmark() }
    }

    private static let captionHeight: CGFloat = 48

    // Tauri reserves title-bar space. The button centers inside that space
    // vary with AppKit's metrics and can reset during a resize.
    private func alignWindowButtons() {
        guard let window, window.titleVisibility == .hidden, !window.styleMask.contains(.fullScreen),
              let parent = window.contentView else { return }
        let inset = Self.captionHeight / 2
        let y = parent.isFlipped ? parent.bounds.minY + inset : parent.bounds.maxY - inset
        let center = parent.convert(NSPoint(x: parent.bounds.midX, y: y), to: nil)
        WindowButtonLayout.center(in: window, at: center)
    }

    @objc private func windowChanged() {
        alignWindowButtons()
        // Ordinary resizing is local to Tauri. Avoid rebuilding a large
        // conversation or directory snapshot on every frame of a drag.
        if publishedControls != windowControls { scheduleUpdate() }
    }

    // Measure AppKit's buttons in the same top-origin points as the webview.
    // Never let a profile specify where the native controls may be covered.
    private var windowControls: [String: CGFloat] {
        guard let window, let parent = window.contentView, !window.styleMask.contains(.fullScreen) else {
            return ["left": 0, "right": 0, "height": 0]
        }
        let bounds = WindowButtonLayout.types.compactMap { window.standardWindowButton($0) }.reduce(CGRect.null) {
            $0.union($1.convert($1.bounds, to: parent))
        }
        guard !bounds.isNull else { return ["left": 84, "right": 0, "height": Self.captionHeight] }
        let bottom = parent.isFlipped ? bounds.maxY : parent.bounds.height - bounds.minY
        return ["left": ceil(bounds.maxX + 4), "right": 0, "height": max(Self.captionHeight, ceil(bottom + 4))]
    }

    // The theme supplies only an opaque background. AppKit still owns the
    // URL, security indicator, focus, editing and high-contrast foreground.
    private func setAddressBackground(_ rgb: [NSNumber]?, dark: Bool) {
        guard let rgb, rgb.count == 3 else {
            addressGroup.appearance = nil
            addressGroup.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
            return
        }
        let values = rgb.map { CGFloat($0.uint8Value) / 255 }
        let color = NSColor(srgbRed: values[0], green: values[1], blue: values[2], alpha: 1)
        addressGroup.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        addressGroup.layer?.backgroundColor = color.cgColor
    }

    private func arrange(_ event: [String: Any]) {
        guard !shuttingDown else { return }
        guard let parent = window?.contentView, let content else { return }
        func rect(_ name: String) -> CGRect? {
            guard let value = event[name] as? [String: NSNumber],
                  let x = value["x"]?.doubleValue, let y = value["y"]?.doubleValue,
                  let width = value["width"]?.doubleValue, let height = value["height"]?.doubleValue else { return nil }
            let position = parent.isFlipped ? y : parent.bounds.height - y - height
            let frame = CGRect(x: x, y: position, width: width, height: height)
            guard !frame.isEmpty, parent.bounds.insetBy(dx: -1, dy: -1).contains(frame) else { return nil }
            return frame
        }
        let mode = event["mode"] as? String
        let native = mode == "native"
        let separate = native || event["separate"] as? Bool == true
        window?.titleVisibility = separate ? .visible : .hidden
        alignWindowButtons()
        content.autoresizingMask = native ? [.width, .height] : []
        if native {
            var frame = parent.bounds
            let title = windowControls["height"] ?? 0
            frame.size.height = max(1, frame.height - title)
            if parent.isFlipped { frame.origin.y += title }
            content.frame = frame
            parent.addSubview(content, positioned: .above, relativeTo: nil)
        } else if mode == "browser", let frame = rect("content") {
            content.frame = frame
        } else {
            // Keep the hosting view attached for protected sheets and alerts.
            content.frame = CGRect(x: -2, y: -2, width: 1, height: 1)
        }
        if let profile = model.activeProfileID, event["profile"] as? String == profile.description,
           let values = event["launcher"] as? [String: Any],
           let colors = BrowserAppModel.LauncherColors(values) {
            model.updateLauncherColors(colors, profileID: profile)
        }
        if !native, let frame = rect("address") {
            setAddressBackground(event["addressColor"] as? [NSNumber], dark: event["darkAddress"] as? Bool == true)
            addressGroup.frame = frame
            addressGroup.isHidden = false
        } else {
            addressGroup.isHidden = true
        }
    }

    private func scheduleUpdate() {
        guard !updateScheduled, !shuttingDown else { return }
        updateScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.updateScheduled = false
            self?.update()
        }
    }

    private func settingsView(for id: TabID) -> DesktopSettings {
        if let existing = settingsViews[id] { return existing }
        let view = DesktopSettings(model: model, prompts: prompts) { [weak self] in
            self?.scheduleUpdate()
        }
        settingsViews[id] = view
        return view
    }

    private func update() {
        guard !shuttingDown else { return }
        let current = model.isAgentTabSelected && !model.showsAgentApproval ? model.agentTab : nil
        if workspace !== current {
            watchTurn?.cancel()
            turn = nil
            workspace = current
            observeAgent = current?.objectWillChange.sink { [weak self] in self?.scheduleUpdate() }
            if let current { Task { await current.loadDesktop() } }
        }
        if workspace?.desktopTurn != turn {
            watchTurn?.cancel()
            turn = workspace?.desktopTurn
            if let workspace, turn != nil { watchTurn = Task { await workspace.followDesktop() } }
        }
        if let request = workspace?.desktopApproval, approval != request {
            approval = request
            model.showsAgentApproval = true
        }
        if address.currentEditor() == nil { address.stringValue = model.addressText }
        let browsing = !model.showingTool && model.selectedLocalURL == nil
        let scheme = model.selectedTab?.url?.scheme?.lowercased()
        let symbol = model.activeProfile?.isEphemeral == true ? "lock.shield" :
            model.selectedLocalURL != nil ? "folder" : (browsing && scheme == "https" ? "lock" : "globe")
        identity.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        bookmark.isHidden = !browsing || !["http", "https"].contains(scheme)
        bookmark.image = NSImage(systemSymbolName: model.selectedBookmark == nil ? "star" : "star.fill",
                                 accessibilityDescription: "ブックマーク")
        var snapshot = model.desktopSnapshot()
        if snapshot["mode"] as? String == "directory", case .file(.quickLook) = model.desktopDirectory?.content,
           let directory = DesktopDirectory(model.desktopDirectory), let target = directory.quickLook {
            if rasterRevision != directory.revision {
                rasterTask?.cancel()
                rasterRevision = directory.revision
                rasterBytes = nil
                rasterTask = Task { [weak self, revision = directory.revision] in
                    guard let bytes = await DesktopDirectory.raster(target), !Task.isCancelled,
                          self?.rasterRevision == revision else { return }
                    self?.rasterBytes = bytes
                    self?.scheduleUpdate()
                }
            }
            if let rasterBytes, var data = snapshot["directory"] as? [String: Any] {
                data["raster"] = rasterBytes
                snapshot["directory"] = data
            }
        } else {
            rasterTask?.cancel()
            rasterTask = nil
            rasterRevision = nil
            rasterBytes = nil
        }
        let page = snapshot["mode"] as? String == "settings" ? model.settingsNavigation.page : nil
        let id = model.isSettingsTabSelected ? model.selectedTabID : nil
        if settingsID != id {
            prompts.close()
            settings?.discardAvatarSelection()
            activeDocument = nil
            settingsID = id
        }
        for key in settingsViews.keys where model.settingsTabs[key] == nil {
            settingsViews.removeValue(forKey: key)?.stop()
        }
        if let id { settingsView(for: id).activate(page) }
        if let profile = model.activeProfile, !profile.isEphemeral {
            snapshot["profileAvatar"] = avatars.avatar(for: profile)
        }
        if let page, let profile = model.activeProfile, !profile.isEphemeral {
            guard let settings else { return }
            let document = settings.document(page, profile: profile)
            var preferences = snapshot["settings"] as? [String: Any] ?? [:]
            preferences["title"] = page.title
            if document.summary.isEmpty { preferences["profileLabel"] = profile.displayName(in: model.profiles) }
            preferences.merge(document.display(previous: activeDocument)) { _, updated in updated }
            snapshot["settings"] = preferences
            activeDocument = document
        } else {
            activeDocument = nil
        }
        let controls = windowControls
        snapshot["windowControls"] = controls
        guard let bytes = try? JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys]),
              bytes != lastState else { return }
        if String(decoding: bytes, as: UTF8.self).withCString({ publish($0) }) {
            lastState = bytes
            publishedControls = controls
        }
    }

    private func perform(_ kind: String, _ event: [String: Any]) async {
        guard !shuttingDown, model.activeProfileID?.description == event["profile"] as? String,
              model.desktopSelection == event["selected"] as? String else { return }
        if ["setting", "section", "overview", "toggleHidden"].contains(kind) {
            guard model.isSettingsTabSelected, model.activeProfile?.isEphemeral == false || kind == "toggleHidden",
                  model.settingsNavigation.page?.rawValue == event["page"] as? String else { return }
        }
        let id = event["id"] as? String ?? ""
        let tab = model.activeTabs.first { $0.id.description == id }
        let session = event["session"] as? String ?? ""
        if event["session"] != nil, session != workspace?.desktopSession { return }
        switch kind {
        case "newTab": await model.newTab()
        case "private": await model.newPrivateTab()
        case "profile":
            if model.activeProfile?.isEphemeral == false { await model.openSettingsTab(page: .profiles) }
            else { model.showProfileChooser = true }
        case "bookmark":
            if !model.showingTool { await model.toggleBookmark() }
        case "activity", "downloads":
            if model.activeProfile?.isEphemeral == false {
                await model.openSettingsTab(page: .activity)
                guard let id = model.selectedTabID, model.settingsNavigation.page == .activity else { return }
                let view = settingsView(for: id)
                view.activate(.activity)
                view.showDownloads = kind == "downloads"
            }
        case "developerTools":
            guard !model.showingTool, model.selectedLocalURL == nil, let tab = model.selectedTabID else { return }
            do { try await model.openDeveloperTools(tabID: tab) }
            catch { model.alertMessage = error.localizedDescription }
        case "address": window?.makeFirstResponder(address); address.selectText(nil)
        case "agent": await model.openAgentTab()
        case "settings": await model.openSettingsTab()
        case "select":
            if let tab { await model.selectTab(tab.id) }
        case "close":
            if let tab { await model.closeTab(tab.id) }
        case "reorder":
            guard let tab, let ids = event["order"] as? [String] else { return }
            let owner = model.activeTabs.filter { $0.windowID == tab.windowID }
            guard owner.map({ $0.id.description }) == ids else { return }
            let before = event["before"] as? String ?? ""
            let target = owner.first { $0.id.description == before }
            guard before.isEmpty || target != nil else { return }
            await model.reorderTab(tab.id, before: target?.id, expectedOrder: owner.map(\.id))
        case "back": await model.goBack()
        case "forward": await model.goForward()
        case "reload":
            if model.isSettingsTabSelected { settings?.reload() }
            else if model.isAgentTabSelected { await workspace?.loadDesktop() }
            else if !model.showingTool {
                if model.selectedLocalURL == nil, model.selectedTab?.loadingState == .loading {
                    await model.selectedSession?.stop()
                } else { await model.reload() }
            }
        case "cancelSwitch":
            if let plan = model.cancellableEngineSwitch, plan.id.description == id {
                await model.cancelEngineSwitch(plan)
            }
        case "engine":
            if !model.showingTool, model.selectedLocalURL == nil, model.cancellableEngineSwitch == nil,
               let engine = model.availableEngines.first(where: { $0.id.rawValue == id }) {
                await model.switchEngine(to: engine.id)
            }
        case "directory":
            guard let target = model.selectedTabID else { return }
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            if let window, await panel.beginSheetModal(for: window) == .OK, let url = panel.url,
               model.selectedTabID == target, model.desktopSelection == event["selected"] as? String,
               model.activeProfileID?.description == event["profile"] as? String {
                await model.openDirectoryTab(url)
            }
        case "detail":
            guard let listing = DesktopDirectory(model.desktopDirectory),
                  listing.revision == event["revision"] as? String,
                  let target = listing.quickLook else { return }
            prompts.present(DesktopQuickLook(target: target, url: listing.folder))
        case "entry", "crumb":
            guard let target = model.selectedTabID, let revision = event["revision"] as? String,
                  let destination = DesktopDirectory(model.desktopDirectory)?.resolve(id, revision: revision, crumb: kind == "crumb")
            else { return }
            switch event["operation"] as? String {
            case nil, "visit": await model.openLocalItem(destination, in: target)
            case "launch" where kind == "entry":
                if !FileAction.launch.perform(destination) { model.alertMessage = "このファイルを開けませんでした。" }
            case "reveal": _ = FileAction.reveal.perform(destination)
            case "copy": _ = FileAction.copyPath.perform(destination)
            default: break
            }
        case "parent": await model.goToParentFolder()
        case "toggleHidden":
            let key = LocalFileBrowser.hiddenFilesKey
            UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: key), forKey: key)
        case "section":
            guard let page = InternalSettingsPage(rawValue: id) else { return }
            model.selectSettingsPage(page)
        case "overview": model.selectSettingsPage(nil)
        case "setting":
            do { try await activeDocument?.perform(event) }
            catch { model.alertMessage = error.localizedDescription }
        case "manageAgent":
            await model.openSettingsTab(page: .providers)
        case "refreshAgent": await workspace?.loadDesktop()
        case "conversation": await workspace?.chooseDesktopConversation(id)
        case "chooseProvider": await workspace?.chooseDesktopProvider(id, session: session)
        case "loadMore": await workspace?.loadMoreDesktop(session: session)
        case "loadEarlier": await workspace?.loadEarlierDesktop(session: session)
        case "chooseModel": workspace?.chooseDesktopModel(id, session: session)
        case "newConversation":
            if workspace?.beginDesktopConversation() != true { await model.openSettingsTab(page: .providers) }
        case "send":
            if let text = event["value"] as? String { await workspace?.submitDesktop(text, session: session) }
        case "stop": await workspace?.stopDesktop(session: session)
        default: break
        }
        scheduleUpdate()
    }
}

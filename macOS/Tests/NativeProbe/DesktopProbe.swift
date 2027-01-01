import AppKit
import Foundation
import GargantuaCore
import GargantuaEngine
import SwiftUI
import WebKit

/// Compiled in place of the production entry point by test-apple-engines.py.
@main @MainActor
struct DesktopProbe {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ text: String) { description = text }
    }

    static func main() {
        guard Bundle.main.bundleURL.lastPathComponent == "Gargantua CEF Conformance.app",
              let root = ProcessInfo.processInfo.environment["GARGANTUA_HOME"],
              !FileManager.default.fileExists(atPath: root),
              let address = ProcessInfo.processInfo.environment["GARGANTUA_PROBE_URL"],
              address.hasPrefix("http://127.0.0.1:") else {
            FileHandle.standardError.write(Data("Unsafe desktop probe environment\n".utf8))
            exit(2)
        }
        var result: Int32 = 1
        Task { @MainActor in
            do {
                try await wait("Tauri startup") { DesktopUI.instance?.window != nil }
                guard let ui = DesktopUI.instance, let window = ui.window else { throw Failure("No window") }
                try await verify(ui.model, window, root, address)
                result = 0
            } catch {
                FileHandle.standardError.write(Data("Desktop probe failed: \(error)\n".utf8))
            }
            DesktopUI.instance?.window?.performClose(nil)
        }
        guard let code = DesktopUI.runIfAvailable(hidden: true), code == 0, result == 0 else { exit(1) }
        print("PASS: Tauri, AppKit buttons, default and custom HTML/CSS, WebKit, CEF, role isolation, system/light/dark, launcher, dual palettes, folder tab, agent, inline settings navigation and tab order")
    }

    static func wait(_ label: String, _ condition: () async throws -> Bool) async throws {
        FileHandle.standardError.write(Data("Desktop probe · \(label)\n".utf8))
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        repeat {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(80))
        } while ContinuousClock.now < deadline
        throw Failure("Timeout in \(label), \(DesktopUI.instance?.model.alertMessage ?? "no alert")")
    }

    static func view(_ role: String, _ window: NSWindow, sample: Bool = false) async throws -> WKWebView {
        var result: WKWebView?
        try await wait(role) {
            for case let view as WKWebView in window.contentView?.subviews ?? [] where !view.isHidden {
                let documentRole = try await view.evaluateJavaScript("""
                    (document.documentElement.hasAttribute('data-sample') ? 'sample/' : '') +
                      (document.documentElement.dataset.role || '')
                    """) as? String
                if documentRole == (sample ? "sample/" + role : role) {
                    result = view
                    return true
                }
            }
            return false
        }
        guard let result else { throw Failure("No WebView") }
        return result
    }

    static func invoke(_ web: WKWebView, _ method: String, _ action: [String: Any]) async throws -> String {
        let value = try await web.callAsyncJavaScript("""
            const invoke = window.__TAURI__.core.invoke;
            const {epoch} = await invoke('present');
            try { await invoke(method, {action:{epoch,...action}}); return 'ok'; }
            catch (error) { return String(error); }
            """, arguments: ["method": method, "action": action], in: nil, contentWorld: .page)
        return value as? String ?? ""
    }

    static func verifyFrame(_ shell: WKWebView, page: NSView, window: NSWindow) async throws {
        guard let parent = window.contentView, window.styleMask.contains(.fullSizeContentView),
              window.titleVisibility == .hidden,
              let field = parent.subviews.compactMap({ $0 as? NSStackView }).first(where: { !$0.isHidden }) else {
            throw Failure("Missing unified title bar or native address field")
        }
        let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        let address = field.convert(field.bounds, to: parent)
        let content = page.convert(page.bounds, to: parent)
        let top = parent.isFlipped ? address.midY : parent.bounds.height - address.midY
        guard abs(top - 24) < 2, abs(content.minX - 216) < 2,
              abs(content.width + content.minX - parent.bounds.width) < 2,
              parent.bounds.height - content.height == 48,
              try await shell.evaluateJavaScript("""
                  document.querySelector('[role=tablist]').getAttribute('aria-orientation') === 'vertical' &&
                  document.querySelector('[data-ui=tabCollection]').getBoundingClientRect().top >= 48 &&
                  document.querySelector('[data-ui=address]').getBoundingClientRect().x > 100 &&
                  Array.from(document.querySelectorAll('.tabActions > [data-ui]'), n => n.dataset.ui).join() ===
                    'newTab,agent,directory,settings' &&
                  !document.querySelector('.navigation [data-ui=settings],.navigation [data-ui=agent],.navigation [data-ui=directory]')
                  """) as? Bool == true else {
            throw Failure("Expected left tabs, one row above the page. Field \(address), content \(content)")
        }
        for kind in buttons {
            guard let button = window.standardWindowButton(kind), !button.isHidden else {
                throw Failure("Missing standard button")
            }
            let rect = button.convert(button.bounds, to: parent)
            guard rect.maxX < address.minX, abs(rect.midY - address.midY) < 2 else {
                throw Failure("Standard button misaligned. Button \(rect), field \(address), parent \(String(describing: button.superview?.frame))")
            }
            guard let frame = parent.superview,
                  let hit = frame.hitTest(button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY),
                                                         to: frame.superview)),
                  hit === button || hit.isDescendant(of: button) else {
                throw Failure("Standard button covered. Button \(rect), field \(address)")
            }
        }
    }

    static func verifyCustomDesigns(_ settings: WKWebView, in window: NSWindow, root: String) async throws {
        let profile = try await settings.callAsyncJavaScript("""
            const {data} = await window.__TAURI__.core.invoke('present');
            const design = document.querySelector('[data-ui=designs]');
            const buttons = Array.from(design.querySelectorAll('button'), b => b.title);
            if ('arrangement' in data || design.querySelector('[aria-pressed]') ||
                buttons.join() !== '編集用フォルダ,プレビュー,読み込む,書き出す') return null;
            return data.profile;
            """, arguments: [:], in: nil, contentWorld: .page)
        guard let id = profile as? String, UUID(uuidString: id) != nil,
              try await invoke(settings, "settings_action", ["kind": "layout", "id": "compact"]) != "ok" else {
            throw Failure("Unexpected layout selector or command")
        }

        // The first preview creates the normal editable copy in this isolated profile.
        // Later previews exercise the same files a user can edit, with no preset API.
        let draft = URL(fileURLWithPath: root).appendingPathComponent("Profiles/\(id.lowercased())/Designs/draft")
        let stylesheet = draft.appendingPathComponent("shell/style.css")
        let examples = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../desktop/ui/examples").standardizedFileURL
        let agentLayout = draft.appendingPathComponent("agent/layout.html")
        let settingsLayout = draft.appendingPathComponent("settings/layout.html")
        let settingsStyle = draft.appendingPathComponent("settings/style.css")
        var standard = ""
        for (name, left, top, addressTop, width) in [
            ("standard", 216, 48, 7, 984), ("custom", 0, 48, 7, 990),
            ("horizontal", 0, 96, 55, 1200), ("compact", 0, 48, 7, 1200), ("classic", 0, 144, 103, 1200)
        ] {
            if name != "standard" {
                let css = name == "custom" ? """
                    .workspace {
                      grid-template-areas: "navigation navigation" "content tabs";
                      grid-template-columns: minmax(0, 1fr) 210px;
                    }
                    """ : try String(contentsOf: examples.appendingPathComponent("\(name).css"), encoding: .utf8)
                try (standard + "\n" + css).write(to: stylesheet, atomically: true, encoding: .utf8)
            }
            if name == "custom" {
                let layout = try String(contentsOf: settingsLayout, encoding: .utf8)
                let style = try String(contentsOf: settingsStyle, encoding: .utf8)
                try layout.replacingOccurrences(of: "<div data-ui=\"pageContent\"></div>",
                    with: "<article class=\"customized\" data-ui=\"pageContent\"></article>")
                    .write(to: settingsLayout, atomically: true, encoding: .utf8)
                try (style + "\n[data-page=\"bookmarks\"] .customized [data-group=\"bookmarks\"] { border-radius: 29px; }")
                    .write(to: settingsStyle, atomically: true, encoding: .utf8)
            } else if name == "horizontal" {
                // Exercise the previous agent HTML without the two optional pickers.
                let legacy = """
                    <main class="workspace"><aside data-ui="conversations"></aside>
                    <section class="conversation"><header data-ui="agentTools"></header>
                    <article data-ui="thread"></article><footer class="interaction">
                    <div data-ui="activity"></div><div data-ui="composer"></div></footer></section></main>
                    """
                try legacy.write(to: agentLayout, atomically: true, encoding: .utf8)
                // Designs exported before subpage slots existed must remain navigable.
                let layout = try String(contentsOf: settingsLayout, encoding: .utf8)
                let old = layout.split(separator: "\n").filter { !$0.contains("data-ui=\"page") }
                try old.joined(separator: "\n").write(to: settingsLayout, atomically: true, encoding: .utf8)
            }
            guard try await invoke(settings, "settings_action", ["kind": "preview"]) == "ok" else {
                throw Failure("Cannot preview \(name)")
            }
            let toolbar = try await view("review", window)
            let sample = try await view("shell", window, sample: true)
            try await wait("layout \(name)") {
                let valid = try await toolbar.callAsyncJavaScript("""
                    return (await window.__TAURI__.core.invoke('present')).valid === true
                    """, arguments: [:], in: nil, contentWorld: .page)
                guard valid as? Bool == true else { return false }
                let result = try await sample.evaluateJavaScript("""
                    (() => {
                      const box = key => document.querySelector('[data-ui=' + key + ']').getBoundingClientRect();
                      const page = box('content'), address = box('address');
                      return [Math.round(page.x), Math.round(page.y), Math.round(address.y), Math.round(page.width)];
                    })()
                    """)
                return result as? [Int] == [left, top, addressTop, width]
            }
            if name == "standard" {
                standard = try String(contentsOf: stylesheet, encoding: .utf8)
                // A CSS-only design from before shared title bars can put
                // the first tab under the traffic lights. Auto must adapt,
                // and forcing the overlap must disable Apply in Rust.
                for (mode, expected) in [("", true), ("unified", false), ("", true)] {
                    _ = try await sample.callAsyncJavaScript("""
                        document.querySelector('.workspace').style.gridTemplateAreas = '"tabs navigation" "tabs content"';
                        document.documentElement.style.setProperty('--window-titlebar', mode);
                        window.dispatchEvent(new Event('resize'));
                        """, arguments: ["mode": mode], in: nil, contentWorld: .page)
                    try await wait("title controls protected in \(mode.isEmpty ? "auto" : mode)") {
                        let valid = try await toolbar.callAsyncJavaScript("""
                            return (await window.__TAURI__.core.invoke('present')).valid
                            """, arguments: [:], in: nil, contentWorld: .page)
                        let clear = try await sample.evaluateJavaScript("""
                            document.querySelector('[data-ui=tabCollection]').getBoundingClientRect().top >= 48
                            """)
                        return valid as? Bool == expected && clear as? Bool == expected
                    }
                }
                _ = try await sample.evaluateJavaScript("""
                    document.querySelector('.workspace').style.removeProperty('grid-template-areas')
                    """)
            }
            if name == "compact" {
                let original = window.contentView?.bounds.size ?? NSSize(width: 1200, height: 800)
                window.setContentSize(NSSize(width: 722, height: 490))
                try await wait("compact layout reflows under 1100px") {
                    return try await sample.evaluateJavaScript("""
                        innerWidth === 722 &&
                        document.querySelector('[data-ui=content]').getBoundingClientRect().y === 96 &&
                        document.querySelector('[data-ui=settings]').getBoundingClientRect().right <= innerWidth
                        """) as? Bool == true
                }
                window.setContentSize(original)
                try await wait("compact layout restored") {
                    try await sample.evaluateJavaScript("""
                        innerWidth >= 1100 &&
                        document.querySelector('[data-ui=content]').getBoundingClientRect().y === 48
                        """) as? Bool == true
                }
            }
            guard try await sample.callAsyncJavaScript("""
                const invoke = window.__TAURI__.core.invoke;
                const {epoch} = await invoke('present');
                try { await invoke('window_action', {kind:'drag',epoch}); return false; }
                catch { return true; }
                """, arguments: [:], in: nil, contentWorld: .page) as? Bool == true else {
                throw Failure("Sample acquired window capability")
            }
            if name == "custom" || name == "horizontal" {
                _ = try await toolbar.callAsyncJavaScript("""
                    const invoke = window.__TAURI__.core.invoke;
                    const {token} = await invoke('present');
                    await invoke('review_action', {kind:'agent',token});
                    """, arguments: [:], in: nil, contentWorld: .page)
                let agent = try await view("agent", window, sample: true)
                try await wait("harness and model in the agent preview") {
                    try await agent.callAsyncJavaScript("""
                        const picker = document.querySelector('[data-part=providerPicker]');
                        const selector = legacy ? '[data-ui=agentTools]' : '[data-ui=provider]';
                        return picker?.closest(selector) != null && picker.clientWidth > 0 &&
                               document.querySelector('[data-part=modelPicker]')?.clientWidth > 0 &&
                               document.querySelector('[data-part=project]')?.clientWidth > 0 &&
                               document.querySelector('[data-part=earlierMessages]')?.clientWidth > 0;
                        """, arguments: ["legacy": name == "horizontal"], in: nil, contentWorld: .page) as? Bool == true
                }
                if name == "horizontal" {
                    let source = try String(contentsOf: agentLayout, encoding: .utf8)
                    guard !source.contains("provider"), !source.contains("model") else {
                        throw Failure("Preview rewrote the user's legacy agent layout")
                    }
                }
                _ = try await toolbar.callAsyncJavaScript("""
                    const invoke = window.__TAURI__.core.invoke;
                    const {token} = await invoke('present');
                    await invoke('review_action', {kind:'settingsPage',token});
                    """, arguments: [:], in: nil, contentWorld: .page)
                let page = try await view("settings", window, sample: true)
                try await wait("custom management markup or old layout fallback in \(name)") {
                    try await page.callAsyncJavaScript("""
                        const content = document.querySelector('[data-ui=pageContent]');
                        const group = content?.querySelector('[data-group=bookmarks]');
                        return group?.clientWidth > 0 && document.querySelector('[data-ui=pageNavigation] button').clientWidth > 0
                            && (!custom || (content.matches('article.customized') && getComputedStyle(group).borderRadius === '29px'));
                        """, arguments: ["custom": name == "custom"], in: nil, contentWorld: .page) as? Bool == true
                }
            }
            _ = try await toolbar.callAsyncJavaScript("""
                const invoke = window.__TAURI__.core.invoke;
                const {token} = await invoke('present');
                await invoke('review_action', {kind:'cancel',token});
                """, arguments: [:], in: nil, contentWorld: .page)
            try await wait("restore after \(name)") { !settings.isHidden && toolbar.isHidden }
        }
    }

    static func verifyAppearance(
        _ settings: WKWebView, shell: WKWebView, in window: NSWindow, launcher: (any RenderingEngineSession)? = nil
    ) async throws {
        _ = try await launcher?.evaluateJavaScript("document.querySelector('#search-input').value = 'unsubmitted'")

        let initial = try await settings.evaluateJavaScript("""
            document.documentElement.dataset.appearance === 'system' &&
            document.querySelectorAll('input[type=color]').length === 6 &&
            document.querySelector('[data-appearance=system][aria-pressed=true]') !== null
            """)
        guard initial as? Bool == true else { throw Failure("System default or color controls missing") }
        let oldAppearance = NSApp.appearance
        defer { NSApp.appearance = oldAppearance }
        for (mode, systemDark, expected) in [
            ("system", true, "dark"), ("system", false, "light"),
            ("dark", false, "dark"), ("light", true, "light"), ("system", true, "dark")
        ] {
            NSApp.appearance = NSAppearance(named: systemDark ? .darkAqua : .aqua)
            guard try await invoke(settings, "settings_action", ["kind": "appearance", "id": mode]) == "ok" else {
                throw Failure("Could not choose \(mode)")
            }
            try await wait("appearance \(mode) while system dark is \(systemDark)") {
                for view in [settings, shell] {
                    guard try await view.callAsyncJavaScript("""
                        const html = document.documentElement;
                        return html.dataset.appearance === mode && html.dataset.theme === expected &&
                          getComputedStyle(html).colorScheme === expected &&
                          getComputedStyle(html).getPropertyValue('--accent').trim() ===
                            (expected === 'dark' ? '#77d4c1' : '#17665e');
                        """, arguments: ["mode": mode, "expected": expected], in: nil, contentWorld: .page) as? Bool == true
                    else { return false }
                }
                let group = window.contentView?.subviews.compactMap { $0 as? NSStackView }.first { !$0.isHidden }
                guard group?.appearance?.name == (expected == "dark" ? .darkAqua : .aqua) else { return false }
                guard let launcher else { return true }
                let color = try await launcher.evaluateJavaScript("getComputedStyle(document.body).backgroundColor")
                let query = try await launcher.evaluateJavaScript("document.querySelector('#search-input').value")
                return color == .string(expected == "dark" ? "rgb(23, 27, 32)" : "rgb(242, 244, 244)")
                    && query == .string("unsubmitted")
            }
        }
    }

    static func verifyPreview(_ settings: WKWebView, in window: NSWindow) async throws {
        let palette = ["kind": "palette", "id": "light", "value": "#553388 #efeff2 #13122e #99eedd #1e1e24 #e6e6e6"]
        guard try await invoke(settings, "settings_action", palette) == "ok" else {
            throw Failure("Unable to open design preview")
        }
        let toolbar = try await view("review", window)
        try await wait("sample geometry") {
            try await toolbar.callAsyncJavaScript("""
                return (await window.__TAURI__.core.invoke('present')).valid === true
                """, arguments: [:], in: nil, contentWorld: .page) as? Bool == true
        }
        func choose(_ kind: String) async throws {
            _ = try await toolbar.callAsyncJavaScript("""
                const invoke = window.__TAURI__.core.invoke;
                const {token} = await invoke('present');
                await invoke('review_action', {kind, token});
                """, arguments: ["kind": kind], in: nil, contentWorld: .page)
        }
        for role in ["shell", "agent", "directory", "settings"] {
            if role != "shell" { try await choose(role) }
            let sample = try await view(role, window, sample: true)
            if role == "agent" {
                try await wait("agent model preview") {
                    try await sample.evaluateJavaScript("""
                        document.querySelector('[data-ui=model] [data-part=modelPicker]')?.options.length === 2
                        """) as? Bool == true
                }
            }
            guard try await sample.evaluateJavaScript("""
                    document.querySelector('#app').inert &&
                    getComputedStyle(document.documentElement).getPropertyValue('--accent').trim() === '#553388'
                    """) as? Bool == true,
                  try await invoke(sample, "shell_action", ["kind": "newTab"]) != "ok" else {
                throw Failure("Preview style or capability leaked for \(role)")
            }
        }
        try await choose("dark")
        let dark = try await view("settings", window, sample: true)
        try await wait("second palette in preview") {
            try await dark.evaluateJavaScript("""
                getComputedStyle(document.documentElement).getPropertyValue('--accent').trim() === '#99eedd' &&
                document.querySelector('[data-palette=light] input')?.value === '#553388' &&
                document.querySelector('[data-palette=dark] input')?.value === '#99eedd'
                """) as? Bool == true
        }
        try await choose("settingsPage")
        try await wait("settings detail preview") {
            try await dark.evaluateJavaScript("""
                document.querySelector('#app').inert && document.documentElement.dataset.page === 'bookmarks' &&
                document.querySelector('[data-group=bookmarks] [data-part=title]')?.textContent === 'Gargantua' &&
                document.querySelector('[data-group=bookmarks]').clientWidth > 0
                """) as? Bool == true
        }
        try await choose("cancel")
        try await wait("cancel design preview") {
            guard !settings.isHidden, toolbar.isHidden else { return false }
            return try await settings.evaluateJavaScript("""
                document.documentElement.dataset.appearance === 'system' &&
                getComputedStyle(document.documentElement).getPropertyValue('--accent').trim() ===
                  (matchMedia('(prefers-color-scheme: dark)').matches ? '#77d4c1' : '#17665e')
                """) as? Bool == true
        }
    }

    static func verifyManagement(_ settings: WKWebView, shell: WKWebView,
                                 in window: NSWindow, model: BrowserAppModel) async throws {
        guard let parent = window.contentView,
              let host = parent.subviews.first(where: { $0 is NSHostingView<AnyView> }),
              let field = parent.subviews.compactMap({ $0 as? NSStackView }).first(where: { !$0.isHidden })?
                .arrangedSubviews.compactMap({ $0 as? NSTextField }).first,
              let tab = model.selectedTabID, let session = model.selectedSession?.sessionID else {
            throw Failure("Missing native host for management")
        }
        let visits = model.snapshot.history.map(\.id)
        let pages: [InternalSettingsPage] = [
            .browser, .bookmarks, .activity, .permissions, .sync, .providers, .extensions, .workspace, .routing
        ]
        let labels = try await settings.evaluateJavaScript("""
            Array.from(document.querySelectorAll('[data-ui=sections] button'), b => b.title)
            """)
        guard labels as? [String] == pages.map(\.title),
              try await invoke(settings, "settings_action", ["kind": "section", "id": "unknown-section"]) != "ok" else {
            throw Failure("Management section allowlist")
        }
        let overview = "gargantua://settings"
        func pressOverview() async throws {
            guard try await invoke(settings, "settings_action", ["kind": "overview"]) == "ok" else {
                throw Failure("Missing settings overview action")
            }
        }
        func atPage(_ page: InternalSettingsPage) async throws {
            try await wait("inline settings/\(page.rawValue)") {
                guard !settings.isHidden, !shell.isHidden, host.frame.width == 1, window.attachedSheet == nil,
                      model.isSettingsTabSelected, model.settingsNavigation.page == page,
                      field.stringValue == overview + "/" + page.rawValue else { return false }
                guard try await settings.callAsyncJavaScript("""
                    const {data} = await window.__TAURI__.core.invoke('present');
                    const prefs = data.preferences;
                    const back = document.querySelector('[data-ui=pageNavigation] button');
                    return document.documentElement.dataset.page === page && prefs.page === page &&
                      document.querySelector('[data-ui=pageTitle] h1')?.textContent === title &&
                      document.querySelector('[data-ui=sections]').hidden && back?.clientWidth > 0 &&
                      document.querySelector('[data-ui=pageContent] [data-part=group]')?.clientWidth > 0 &&
                      prefs.groups.some(g => g.items?.length) && !!prefs.revision;
                    """, arguments: ["page": page.rawValue, "title": page.title], in: nil, contentWorld: .page) as? Bool == true
                else { return false }
                return try await shell.evaluateJavaScript("""
                    document.documentElement.dataset.mode === 'settings' &&
                    document.querySelector('[data-ui=back] button:enabled') !== null &&
                    document.querySelectorAll('[role=tab]').length === 2
                    """) as? Bool == true
            }
            try await verifyFrame(shell, page: settings, window: window)
        }
        func editBookmark() async throws {
            let name = "管理 <b> & テスト"
            let result = try await settings.callAsyncJavaScript("""
                const invoke = window.__TAURI__.core.invoke;
                const action = async (name,fields) => {
                    const {epoch,data:{preferences:p}} = await invoke('present');
                    const control = p.groups.flatMap(g => g.items || []).flatMap(x => x.controls || [])
                      .find(c => c.title === name);
                    if (!control) return null;
                    const action = {epoch,kind:'setting',id:control.id,revision:p.revision};
                    if (fields) action.fields = fields;
                    await invoke('settings_action',{action});
                    return action.revision;
                };
                return await action('ブックマークを追加');
                """, arguments: [:], in: nil, contentWorld: .page)
            guard let old = result as? String else { throw Failure("Missing bookmark editor") }
            try await wait("bookmark form") {
                try await settings.evaluateJavaScript("""
                    document.querySelectorAll('[data-group=editor] form input').length === 2
                    """) as? Bool == true
            }
            guard try await invoke(settings, "settings_action", ["kind": "setting", "id": "0", "revision": old]) != "ok",
                  try await settings.callAsyncJavaScript("""
                    const invoke = window.__TAURI__.core.invoke;
                    const {epoch,data:{preferences:p}} = await invoke('present');
                    const save = p.groups.find(g => g.id === 'editor').items[0].controls.find(c => c.kind === 'form');
                    const fields = [name,'https://example.org/safe',save.inputs[2].value];
                    const action = {epoch,kind:'setting',id:save.id,revision:p.revision,fields};
                    await invoke('settings_action',{action});
                    return true;
                    """, arguments: ["name": name], in: nil, contentWorld: .page) as? Bool == true
            else { throw Failure("Stale settings control or invalid bookmark form") }
            try await wait("saved bookmark as plain text") {
                guard model.snapshot.bookmarks.contains(where: { $0.title == name }) else { return false }
                return try await settings.callAsyncJavaScript("""
                    const list = document.querySelector('[data-group=bookmarks]');
                    return list.textContent.includes(name) && !list.querySelector('b') && !document.querySelector('[data-group=editor]');
                    """, arguments: ["name": name], in: nil, contentWorld: .page) as? Bool == true
            }
        }
        func atHome() async throws {
            try await wait("settings overview") {
                guard !settings.isHidden, !shell.isHidden, model.isSettingsTabSelected,
                      model.settingsNavigation.page == nil, field.stringValue == overview,
                      host.frame.width == 1, window.attachedSheet == nil else { return false }
                return try await shell.evaluateJavaScript("""
                    document.documentElement.dataset.mode === 'settings' &&
                    document.querySelector('[data-ui=back] button:disabled') !== null
                    """) as? Bool == true
            }
        }
        try await atHome()
        guard try await invoke(shell, "shell_action", ["kind": "profile"]) == "ok" else {
            throw Failure("Cannot open profile settings from controls")
        }
        try await atPage(.profile)
        try await wait("profile controls in the settings tab") {
            try await settings.evaluateJavaScript("""
                document.querySelector('[data-group=profiles] form select')?.options.length > 0
                """) as? Bool == true
        }
        try await pressOverview()
        try await atHome()
        for page in InternalSettingsPage.allCases.filter({ !pages.contains($0) }) + pages {
            guard try await invoke(settings, "settings_action", ["kind": "section", "id": page.rawValue]) == "ok" else {
                throw Failure("Cannot open \(page)")
            }
            try await atPage(page)
            guard !model.settingsNavigation.canGoForward else { throw Failure("Stale settings forward history") }
            if page == .database {
                guard try await settings.callAsyncJavaScript("""
                    const invoke = window.__TAURI__.core.invoke;
                    const {epoch, data:{preferences:p}} = await invoke('present');
                    const entities = document.querySelectorAll('[data-part=entity]');
                    const links = document.querySelectorAll('[data-part=relation]');
                    const model = p.groups.flatMap(g => g.items || []).find(row => row.diagram);
                    if (!model || !entities[0]?.clientHeight || model.controls.length !== entities.length ||
                        !links.length || model.diagram.edges.length !== links.length) return false;
                    await invoke('settings_action',{action:{kind:'setting',epoch,id:model.controls[0].id,revision:p.revision}});
                    return true;
                    """, arguments: [:], in: nil, contentWorld: .page) as? Bool == true else {
                    throw Failure("Missing schema diagram or table references")
                }
                try await wait("selected database table") {
                    try await settings.evaluateJavaScript("""
                        document.querySelector('[data-part=entity]').getAttribute('aria-pressed') === 'true'
                        """) as? Bool == true
                }
            }
            if page == .bookmarks { try await editBookmark() }
            if page == .bookmarks || page == .permissions || page == .database {
                let size = parent.bounds.size
                window.setContentSize(NSSize(width: 722, height: 490))
                try await wait("narrow management view") {
                    guard abs(settings.frame.width - 546) < 2 else { return false }
                    return try await settings.evaluateJavaScript("""
                        document.querySelector('#app').scrollWidth <= innerWidth + 1 &&
                        document.querySelector('[data-ui=pageNavigation] button').offsetWidth > 0
                        """) as? Bool == true
                }
                try await pressOverview()
                try await atHome()
                // Model a different AppKit title-bar inset before the next layout.
                // The shared toolbar must still center and expose all three buttons.
                for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                    if let button = window.standardWindowButton(kind) {
                        button.setFrameOrigin(NSPoint(x: button.frame.minX, y: button.frame.minY - 4))
                    }
                }
                window.setContentSize(size)
                try await wait("restore settings size") { settings.frame.width > 900 }
                try await verifyFrame(shell, page: settings, window: window)
            } else {
                _ = try await invoke(shell, "shell_action", ["kind": "back"])
                try await atHome()
            }
        }
        _ = try await invoke(shell, "shell_action", ["kind": "forward"])
        try await atPage(.routing)
        _ = try await invoke(shell, "shell_action", ["kind": "select", "id": tab.description])
        try await wait("switch out of management") { !model.showingTool && model.selectedSession?.sessionID == session }
        _ = try await invoke(shell, "shell_action", ["kind": "select", "id": "settings"])
        try await atPage(.routing)
        await model.navigateAddress(overview + "/bookmarks")
        try await atPage(.bookmarks)
        _ = try await invoke(shell, "shell_action", ["kind": "back"])
        try await atPage(.routing)
        try await pressOverview()
        try await atHome()
        _ = try await invoke(settings, "settings_action", ["kind": "advanced"])
        try await atPage(.browser)
        await model.navigateAddress(overview)
        try await atHome()
        model.closeSettingsTab()
        model.openSettingsTab()
        try await atHome()
        guard !model.settingsNavigation.canGoForward,
              model.selectedTabID == tab, model.selectedSession?.sessionID == session,
              model.snapshot.history.map(\.id) == visits, model.agentTab == nil else {
            throw Failure("Settings navigation escaped its tab")
        }
    }

    static func verify(_ model: BrowserAppModel, _ window: NSWindow, _ root: String, _ address: String) async throws {
        try await wait("bootstrap") { !model.isBootstrapping }
        window.setContentSize(NSSize(width: 1200, height: 800))
        guard model.profiles.isEmpty, !window.isVisible else { throw Failure("Expected a fresh hidden host") }
        try await wait("profile picker has its own title and no shell controls") {
            window.titleVisibility == .visible &&
                window.contentView?.subviews.compactMap { $0 as? WKWebView }.allSatisfy { $0.isHidden } == true
        }
        await model.createProfile(name: "Desktop", engineID: .webkit)
        try await wait("dashboard") { model.selectedTab?.loadingState == .complete }
        let shell = try await view("shell", window)
        guard let launcher = model.selectedSession, let initialID = model.selectedTabID else {
            throw Failure("Missing launcher")
        }
        model.openSettingsTab()
        let initialSettings = try await view("settings", window)
        try await verifyAppearance(initialSettings, shell: shell, in: window, launcher: launcher)
        model.closeSettingsTab()
        try await wait("return to launcher") { !model.showingTool && model.selectedTabID == initialID }
        await model.navigateAddress(address)
        try await wait("WebKit") { model.selectedTab?.url?.absoluteString == address && model.selectedTab?.loadingState == .complete }
        guard let id = model.selectedTabID, let session = model.selectedSession else { throw Failure("Missing session") }
        let sid = session.sessionID
        guard let surface = (session as? any MacEngineSurfaceProviding)?.nativeView else { throw Failure("No page") }
        try await wait("surface frame") {
            guard surface.window === window else { return false }
            let page = surface.convert(surface.bounds, to: window.contentView)
            let height = try await shell.evaluateJavaScript("document.querySelector('[data-ui=content]').clientHeight") as? Double
            return height.map { abs($0 - page.height) < 2 } == true
        }
        try await verifyFrame(shell, page: surface, window: window)
        if let web = surface as? WKWebView,
           try await web.evaluateJavaScript("typeof window.__TAURI__") as? String != "undefined" {
            throw Failure("Browser page has access to UI commands")
        }
        guard try await invoke(shell, "shell_action", ["kind": "settings"]) == "ok" else { throw Failure("Settings action") }
        let settings = try await view("settings", window)
        guard try await invoke(settings, "shell_action", ["kind": "newTab"]) != "ok" else {
            throw Failure("Settings acquired shell capability")
        }
        try await verifyManagement(settings, shell: shell, in: window, model: model)
        try await verifyPreview(settings, in: window)
        try await verifyCustomDesigns(settings, in: window, root: root)
        guard model.activeTabs.count == 1 else { throw Failure("Preview changed tabs") }
        _ = try await invoke(shell, "shell_action", ["kind": "agent"])
        let agent = try await view("agent", window)
        try await wait("available harnesses") {
            try await agent.evaluateJavaScript("""
                (() => {
                  const choice = document.querySelector('[data-part=providerPicker]');
                  return choice && !choice.disabled && choice.options.length === 3;
                })()
                """) as? Bool == true
        }
        let initial = try await agent.evaluateJavaScript("document.querySelector('[data-part=providerPicker]').value") as? String
        let other = initial == "codex" ? "grok" : "codex"
        guard try await invoke(agent, "agent_action", ["kind": "chooseProvider", "id": "unknown"]) != "ok",
              try await invoke(agent, "agent_action", ["kind": "chooseProvider", "id": other]) == "ok" else {
            throw Failure("Harness identity checks failed")
        }
        try await wait("harness selection") {
            try await agent.evaluateJavaScript("document.querySelector('[data-part=providerPicker]').value") as? String == other
        }
        let selectionResult = try await invoke(shell, "shell_action", ["kind": "select", "id": id.description])
        guard selectionResult == "ok" else { throw Failure("Tab selection failed: \(selectionResult)") }
        try await wait("restored web tab") { !model.showingTool }
        guard model.selectedSession?.sessionID == sid else { throw Failure("Agent replaced the browser session") }
        let folder = URL(fileURLWithPath: root).appendingPathComponent("TestDirectory")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("<b>plain text</b>".utf8).write(to: folder.appendingPathComponent("<b>title.txt"))
        await model.openDirectoryTab(folder)
        guard let directoryID = model.selectedTabID, directoryID != id, model.activeTabs.count == 2,
              model.selectedTab?.url == nil, model.activeTabs.first(where: { $0.id == id })?.url?.absoluteString == address
        else { throw Failure("Picking a folder must preserve the source tab and create a URL-free tab") }
        let directory = try await view("directory", window)
        try await wait("literal file name") {
            try await directory.evaluateJavaScript("document.querySelector('.entry')?.title") as? String == "<b>title.txt"
        }
        guard try await invoke(directory, "directory_action", ["kind": "entry", "id": "0"]) == "ok" else {
            throw Failure("Cannot open a local file")
        }
        try await wait("inert text preview") {
            try await directory.evaluateJavaScript("""
                document.querySelector('[data-ui=filePreview] pre')?.textContent === '<b>plain text</b>' &&
                !document.querySelector('[data-ui=filePreview] b') && document.querySelector('[data-ui=entries]').hidden
                """) as? Bool == true
        }
        let image = folder.appendingPathComponent("test.png")
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        try Data(base64Encoded: png)?.write(to: image)
        await model.openLocalItem(image, in: directoryID)
        try await wait("isolated raster preview") {
            try await directory.evaluateJavaScript("""
                document.querySelector('[data-ui=filePreview] canvas')?.width === 1 &&
                document.querySelector('[data-ui=filePreview] button')?.title === 'クイックルック'
                """) as? Bool == true
        }
        await model.closeTab(directoryID)
        try await wait("folder tab closed") { model.selectedTabID == id && model.activeTabs.count == 1 }
        guard model.selectedSession?.sessionID == sid else { throw Failure("Switch replaced the browser session") }
        await model.newTab()
        try await wait("second tab") { model.activeTabs.count == 2 && model.selectedTabID != id }
        guard let second = model.selectedTabID else { throw Failure("No second tab") }
        // Wait until the published UI snapshot agrees with Swift's model.
        try await wait("second tab in shell") {
            let value = try await shell.callAsyncJavaScript("""
                const { data } = await window.__TAURI__.core.invoke('present');
                return [data.selected, ...data.tabs.filter(tab => tab.window).map(tab => tab.id)];
                """, arguments: [:], in: nil, contentWorld: .page)
            return value as? [String] == [second.description, id.description, second.description]
        }
        let reordered = try await invoke(shell, "shell_action", [
            "kind": "reorder", "id": second.description, "before": id.description,
            "order": [id.description, second.description]
        ])
        guard reordered == "ok" else { throw Failure("Reorder failed: \(reordered)") }
        try await wait("tab order") { model.activeTabs.first?.id == second && model.selectedTabID == second }
        await model.selectTab(id)
        guard let engine = model.availableEngines.first(where: { $0.id == .chromium }) else {
            throw Failure("Missing Chromium")
        }
        try await wait("engine options in common controls") {
            let result = try await shell.callAsyncJavaScript("""
                const {data} = await window.__TAURI__.core.invoke('present');
                const options = Array.from(document.querySelectorAll('[data-ui=engine] option'));
                return data.selected === tab && options.some(o => o.value === id && o.textContent === title);
                """, arguments: ["tab": id.description, "id": engine.id.rawValue, "title": engine.displayName],
                in: nil, contentWorld: .page)
            return result as? Bool == true
        }
        guard try await invoke(shell, "shell_action", ["kind": "engine", "id": engine.displayName]) != "ok",
              try await invoke(shell, "shell_action", ["kind": "engine", "id": engine.id.rawValue]) == "ok" else {
            throw Failure("Switch must be bound to the engine ID")
        }
        try await wait("CEF") { model.selectedTab?.engineID == .chromium && model.selectedTab?.loadingState == .complete }
        let chromium = model.selectedSession?.sessionID
        guard try await model.selectedSession?.evaluateJavaScript("document.title") == .string("Native Probe"),
              try await model.selectedSession?.evaluateJavaScript("typeof window.__TAURI__") == .string("undefined") else {
            throw Failure("Chromium content or UI isolation")
        }
        model.openSettingsTab()
        let overChromium = try await view("settings", window)
        _ = try await invoke(overChromium, "settings_action", ["kind": "section", "id": "activity"])
        try await wait("management over Chromium") {
            model.settingsNavigation.page == .activity && !overChromium.isHidden && window.attachedSheet == nil
        }
        await model.selectTab(id)
        try await wait("restored CEF tab") { model.selectedSession?.sessionID == chromium && !model.showingTool }
        guard let chromium, chromium != sid else { throw Failure("Engine switch") }
        try await wait("CEF view restored to the content region") {
            guard let page = (model.selectedSession as? any MacEngineSurfaceProviding)?.nativeView,
                  page.window === window else { return false }
            let height = try await shell.evaluateJavaScript("document.querySelector('[data-ui=content]').clientHeight") as? Double
            return height.map { abs($0 - page.bounds.height) < 2 } == true
        }
        await model.selectTab(second)
        try await wait("second launcher") {
            model.selectedTab?.url?.scheme == "gargantua-dashboard" && model.selectedTab?.loadingState == .complete
        }
        await model.switchEngine(to: .chromium)
        try await wait("Chromium launcher") {
            model.selectedTab?.engineID == .chromium && model.selectedTab?.loadingState == .complete
        }
        guard let cefLauncher = model.selectedSession else { throw Failure("No Chromium launcher") }
        model.openSettingsTab()
        let finalSettings = try await view("settings", window)
        // Chromium enforces the launcher's script policy, which excludes
        // general-purpose evaluation. Keep the live session across modes.
        try await verifyAppearance(finalSettings, shell: shell, in: window)
        model.closeSettingsTab()
        try await wait("retained Chromium launcher") {
            model.selectedSession?.sessionID == cefLauncher.sessionID && model.selectedTab?.loadingState == .complete
        }
        guard try await sessionIsUnstyled(model, id: id) else {
            throw Failure("Launcher colors leaked to the web")
        }
        await model.newPrivateTab()
        try await wait("private profile") { model.activeProfile?.isEphemeral == true }
        model.openSettingsTab()
        let local = try await view("settings", window)
        try await wait("private local settings") {
            try await local.callAsyncJavaScript("""
                const {data} = await window.__TAURI__.core.invoke('present');
                return data.private === true && !data.profile && !data.preferences.sections &&
                       document.querySelector('[data-ui=pageContent] input[type=checkbox]')?.clientWidth > 0 &&
                       document.querySelector('[data-ui=designs]').hidden;
                """, arguments: [:], in: nil, contentWorld: .page) as? Bool == true
        }
        guard try await invoke(local, "settings_action", ["kind": "section", "id": "bookmarks"]) != "ok",
              try await invoke(local, "settings_action", ["kind": "close", "id": "settings"]) == "ok" else {
            throw Failure("Private settings scope")
        }
        try await wait("private settings closed") { !model.isSettingsTabOpen }
    }

    static func sessionIsUnstyled(_ model: BrowserAppModel, id: TabID) async throws -> Bool {
        try await model.evaluate(tabID: id, source:
            "getComputedStyle(document.documentElement).getPropertyValue('--surface')") == .string("")
    }
}

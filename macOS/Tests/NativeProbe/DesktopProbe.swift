import AppKit
import Foundation
import GargantuaCore
import GargantuaEngine
import GargantuaExtensions
import GargantuaSync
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
        print("PASS: Tauri, AppKit buttons, default and custom HTML/CSS, WebKit, CEF, tab favicons and fallback, role isolation, system/light/dark, launcher, dual palettes, folder tab, agent, inline settings navigation, tab order, inline profile creation and renaming, engine choices, profile deletion and selection")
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
        let buttonsEnd = buttons.compactMap { window.standardWindowButton($0) }
            .map { $0.convert($0.bounds, to: parent).maxX }.max() ?? 0
        guard abs(top - 24) < 2, abs(content.minX - 216) < 2,
              abs(content.width + content.minX - parent.bounds.width) < 2,
              parent.bounds.height - content.height == 48,
              try await shell.callAsyncJavaScript("""
                  const panel = document.querySelector('.collection').getBoundingClientRect();
                  const button = document.querySelector('[data-ui=toggleTabs] button[aria-expanded=true]');
                  const toggle = button.getBoundingClientRect();
                  const page = document.querySelector('[data-ui=content]').getBoundingClientRect();
                  return panel.top === 0 && panel.bottom === innerHeight && panel.right === page.left &&
                  toggle.left >= buttonsEnd && toggle.left - buttonsEnd <= 16 && toggle.bottom < page.top &&
                  button.contains(document.elementFromPoint(toggle.left + toggle.width / 2, toggle.top + toggle.height / 2)) &&
                  document.querySelector('[role=tablist]').getAttribute('aria-orientation') === 'vertical' &&
                  document.querySelector('[data-ui=tabCollection]').getBoundingClientRect().top >= 48 &&
                  panel.right <= document.querySelector('[data-ui=back]').getBoundingClientRect().left &&
                  document.querySelector('[data-ui=address]').clientWidth < innerWidth * 0.6 &&
                  document.querySelector('[data-ui=openTab] button')?.textContent === '開く' &&
                  document.querySelector('[data-ui=newTab] button[aria-pressed=true]')?.title === 'ブラウザ' &&
                  Array.from(document.querySelectorAll('.targets > [data-ui]'), n => n.dataset.ui).join() ===
                    'newTab,agent,directory,settings' &&
                  !document.querySelector('.navigation [data-ui=settings],.navigation [data-ui=agent],.navigation [data-ui=directory]')
                  """, arguments: ["buttonsEnd": buttonsEnd], in: nil, contentWorld: .page) as? Bool == true else {
            throw Failure("Expected full-height tabs and toggle next to window buttons. Field \(address), content \(content)")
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

    static func verifyTabVisibility(_ shell: WKWebView, page: NSView, window: NSWindow) async throws {
        guard let toggleX = try await shell.evaluateJavaScript("""
            document.querySelector('[data-ui=toggleTabs] button').getBoundingClientRect().left
            """) as? Double else { throw Failure("Missing tab toggle position") }
        for hidden in [true, false] {
            guard try await invoke(shell, "shell_action", ["kind": "toggleTabs"]) == "ok" else {
                throw Failure("Missing tab collection toggle")
            }
            try await wait("tab collection visibility") {
                guard let parent = window.contentView else { return false }
                let frame = page.convert(page.bounds, to: parent)
                let inset: CGFloat = hidden ? 0 : 216
                guard abs(frame.minX - inset) < 2, abs(frame.maxX - parent.bounds.width) < 2 else { return false }
                return try await shell.callAsyncJavaScript("""
                    const toggle = document.querySelector('[data-ui=toggleTabs] button');
                    return toggle.clientWidth > 0 && toggle.getAttribute('aria-expanded') === String(!hidden) &&
                      toggle.getBoundingClientRect().left === toggleX &&
                      (document.querySelector('[role=tablist]').clientWidth === 0) === hidden &&
                      (document.querySelector('[data-ui=openTab]').clientWidth === 0) === hidden;
                    """, arguments: ["hidden": hidden, "toggleX": toggleX], in: nil, contentWorld: .page) as? Bool == true
            }
        }
    }

    static func verifyFavicon(_ shell: WKWebView, _ tab: TabID, present: Bool) async throws {
        try await wait(present ? "page favicon in tab" : "fallback after navigating without favicon") {
            try await shell.callAsyncJavaScript("""
                const row = Array.from(document.querySelectorAll('[role=tablist] [data-part=item]'))
                  .find(item => item.dataset.id === id);
                const button = row?.querySelector('[role=tab]');
                const title = button?.querySelector('[data-part=title]');
                if (!title || title.textContent !== 'Native Probe' || button.getAttribute('aria-label') !== title.textContent) return false;
                const icon = title.previousElementSibling;
                if (!present) return icon?.localName === 'svg' && !button.querySelector('canvas');
                if (icon?.dataset.part !== 'favicon' || icon.getAttribute('aria-hidden') !== 'true' ||
                    icon.clientWidth < 12 || icon.clientHeight < 12 || button.querySelector('svg')) return false;
                const pixels = icon.getContext('2d').getImageData(0,0,icon.width,icon.height).data;
                return pixels.some((value,i) => i%4 === 3 && value > 0);
                """, arguments: ["id": tab.description, "present": present], in: nil, contentWorld: .page) as? Bool == true
        }
    }

    static func verifyTabMove(_ shell: WKWebView, order: [String], id: String, before: String) async throws {
        func matches(_ ids: [String]) async throws -> Bool {
            let result = try await shell.evaluateJavaScript("""
                Array.from(document.querySelectorAll('[role=tablist] [data-part=item]'), row => row.dataset.id)
                """)
            return result as? [String] == ids
        }
        try await wait("tabs before moving \(id)") { try await matches(order) }
        let move: [String: Any] = ["kind": "reorder", "id": id, "before": before, "order": order]
        guard try await invoke(shell, "shell_action", move) == "ok" else { throw Failure("Move \(id)") }
        var expected = order.filter { $0 != id }
        expected.insert(id, at: expected.firstIndex(of: before) ?? expected.count)
        try await wait("tabs after moving \(id)") { try await matches(expected) }
        guard try await invoke(shell, "shell_action", move) != "ok" else { throw Failure("Accepted stale tab order") }
    }

    static func verifyCustomDesigns(_ settings: WKWebView, in window: NSWindow, root: String) async throws {
        let profile = try await settings.callAsyncJavaScript("""
            const {data} = await window.__TAURI__.core.invoke('present');
            const design = document.querySelector('[data-ui=designs]').closest('section');
            const buttons = Array.from(design.querySelectorAll('button'), b => b.title);
            if ('arrangement' in data || design.querySelector('[aria-pressed]') ||
                design.querySelector('h2')?.textContent !== 'デザインの変更' ||
                document.querySelectorAll('button[title*="プレビュー"], button[title="色を確認"]').length !== 1 ||
                buttons.join() !== 'プレビュー,編集用フォルダ,デザインを読み込む,書き出す,直前のデザインを確認,標準に戻す') return null;
            return data.profile;
            """, arguments: [:], in: nil, contentWorld: .page)
        guard let id = profile as? String, UUID(uuidString: id) != nil,
              try await invoke(settings, "settings_action", ["kind": "layout", "id": "compact"]) != "ok" else {
            throw Failure("Unexpected layout selector or command")
        }

        // Only the explicit menu import reads the working copy in this isolated profile.
        guard let menu = NSApp.mainMenu?.item(withTitle: "デザイン")?.submenu,
              menu.indexOfItem(withTitle: "編集用フォルダから読み込む") >= 0,
              try await invoke(settings, "settings_action", ["kind": "importDraft"]) != "ok" else {
            throw Failure("Missing or improperly exposed draft import")
        }
        let importDraft = menu.indexOfItem(withTitle: "編集用フォルダから読み込む")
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
                    .collection { grid-row-start: tabs-start; --header-height: 0px; }
                    .tabTools { min-width: max-content; }
                    """ : try String(contentsOf: examples.appendingPathComponent("\(name).css"), encoding: .utf8)
                try (standard + "\n" + css).write(to: stylesheet, atomically: true, encoding: .utf8)
            }
            if name == "custom" {
                let layout = try String(contentsOf: settingsLayout, encoding: .utf8)
                let style = try String(contentsOf: settingsStyle, encoding: .utf8)
                try layout.replacingOccurrences(of: "<div data-ui=\"pageContent\"></div>",
                    with: "<article class=\"customized\" data-ui=\"pageContent\"></article>")
                    .write(to: settingsLayout, atomically: true, encoding: .utf8)
                try (style + """

                    [data-page="bookmarks"] .customized [data-group="bookmarks"] { border-radius: 29px; }
                    [data-ui="pageSummary"] .profileName { display: flex; }
                    """)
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
                let old = layout.split(separator: "\n").filter { !$0.contains("data-ui=\"page") && !$0.contains("data-ui=\"profile\"") }
                try old.joined(separator: "\n").write(to: settingsLayout, atomically: true, encoding: .utf8)
            }
            menu.performActionForItem(at: importDraft)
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
                        document.querySelector('.collection').style.setProperty('--header-height', '0px');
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
                    document.querySelector('.collection').style.removeProperty('--header-height')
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
                    await invoke('review_action', {kind:'settings',token});
                    """, arguments: [:], in: nil, contentWorld: .page)
                let page = try await view("settings", window, sample: true)
                try await wait("scope selection in \(name)") {
                    try await page.evaluateJavaScript("""
                        document.querySelector('[data-part=scopePicker] input:checked')?.value === 'profile' &&
                        document.querySelector('[data-part=scopePicker] [data-part=avatar]')?.clientWidth > 0 &&
                        !document.querySelector('[data-part=destination][value=files]')
                        """) as? Bool == true
                }
                _ = try await toolbar.callAsyncJavaScript("""
                    const invoke = window.__TAURI__.core.invoke;
                    const {token} = await invoke('present');
                    await invoke('review_action', {kind:'settingsPage',token});
                    """, arguments: [:], in: nil, contentWorld: .page)
                try await wait("custom management markup or old layout fallback in \(name)") {
                    try await page.callAsyncJavaScript("""
                        const content = document.querySelector('[data-ui=pageContent]');
                        const group = content?.querySelector('[data-group=bookmarks]');
                        return group?.clientWidth > 0 && document.querySelector('[data-ui=pageNavigation] button').clientWidth > 0
                            && (!custom || (content.matches('article.customized') && getComputedStyle(group).borderRadius === '29px'
                                && document.querySelector('[data-ui=pageSummary] [data-part=avatar]')?.clientWidth > 0));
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

        // The draft now has a separate title bar and a legacy settings layout.
        // Opening the active design must neither stage it nor change these files.
        let edited = try String(contentsOf: stylesheet, encoding: .utf8)
        guard edited != standard,
              try await invoke(settings, "settings_action", ["kind": "preview"]) == "ok" else {
            throw Failure("Cannot preview the active design")
        }
        let toolbar = try await view("review", window)
        let sample = try await view("shell", window, sample: true)
        try await wait("active design instead of edited copy") {
            let controls = try await toolbar.evaluateJavaScript("""
                !!document.querySelector('button[title="閉じる"]') &&
                !document.querySelector('button[title="適用…"]')
                """)
            guard controls as? Bool == true else { return false }
            return try await sample.evaluateJavaScript("""
                document.getElementById('app').inert &&
                document.querySelector('[data-ui=content]').getBoundingClientRect().y === 48
                """) as? Bool == true
        }
        _ = try await toolbar.callAsyncJavaScript("""
            const invoke = window.__TAURI__.core.invoke;
            const {token} = await invoke('present');
            await invoke('review_action', {kind:'cancel',token});
            """, arguments: [:], in: nil, contentWorld: .page)
        try await wait("close active design") { !settings.isHidden && toolbar.isHidden }
        guard try String(contentsOf: stylesheet, encoding: .utf8) == edited,
              !FileManager.default.fileExists(atPath: draft.deletingLastPathComponent().appendingPathComponent("pending").path)
        else { throw Failure("Opening the active design modified a draft or staged a candidate") }
    }

    static let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="

    static func verifyAvatars(_ model: BrowserAppModel, shell: WKWebView, window: NSWindow, root: String) async throws {
        let initialSettings = try await view("settings", window)
        let file = URL(fileURLWithPath: root).appendingPathComponent("avatar.png")
        try Data(base64Encoded: png)?.write(to: file)
        try await importAvatar(model, settings: initialSettings, file: file, width: 1)
        try await wait("profile photo in header and settings") {
            for screen in [shell, initialSettings] {
                guard try await screen.evaluateJavaScript("""
                    document.querySelector('[data-ui=profile] [data-part=avatar] canvas')?.width === 1 &&
                    document.querySelector('[data-ui=profile] [data-part=avatar]')?.clientWidth > 0
                    """) as? Bool == true else { return false }
            }
            return true
        }
        try await switchWithAvatar(model, settings: initialSettings, file: file)
        // Changing profiles destroys the old settings WebView.
        let settings = try await view("settings", window)
        try await verifyAvatarEditor(model, settings: settings)
        try await wait("photo replaced by the selected color and initial") {
            for screen in [shell, settings] {
                guard try await screen.evaluateJavaScript("""
                    (() => {
                      const badge = document.querySelector('[data-ui=profile] [data-part=avatar]');
                      return badge?.textContent === 'D' && !badge.querySelector('canvas') &&
                        getComputedStyle(badge).backgroundColor === 'rgb(25, 83, 132)' &&
                        badge.getAttribute('aria-hidden') === 'true';
                    })()
                    """) as? Bool == true else { return false }
            }
            return true
        }
    }

    // Enter at the file picker's success callback. Never automate the system file dialog.
    static func importAvatar(_ model: BrowserAppModel, settings: WKWebView, file: URL, width: Int) async throws {
        guard let previous = model.activeProfile?.appearance.avatar,
              try await invoke(settings, "settings_action", ["kind": "section", "id": "profile"]) == "ok" else {
            throw Failure("Cannot open the avatar picker")
        }
        try await wait("avatar settings before file selection") {
            try await settings.evaluateJavaScript("!!document.querySelector('[data-profile-row=avatar]')") as? Bool == true
        }
        guard let host = DesktopUI.instance?.settings else { throw Failure("Missing profile settings") }
        for cancel in [true, false] {
            host.selectAvatarImage(from: file)
            try await wait("picked image automatically opens in the editor") {
                try await settings.evaluateJavaScript("""
                    document.querySelector('dialog[open] [data-part=avatarSource] canvas')?.width === \(width) &&
                    document.querySelector('dialog[open] [data-part=avatarCrop] input')?.value === '100'
                    """) as? Bool == true
            }
            guard model.activeProfile?.appearance.avatar == previous else { throw Failure("File selection applied early") }
            if cancel {
                guard try await settings.callAsyncJavaScript("""
                    const {data:{preferences:p}} = await window.__TAURI__.core.invoke('present');
                    const row = p.groups.flatMap(g => g.items).find(item => item.role === 'avatarEditor');
                    return row.controls.some(c => c.role === 'avatarCancel' && c.kind === 'link' && !c.confirm);
                    """, arguments: [:], in: nil, contentWorld: .page) as? Bool == true else {
                    throw Failure("Discarding a pending avatar must not request confirmation")
                }
                _ = try await settings.evaluateJavaScript("document.querySelector('dialog[open]').close()")
                try await wait("cancel discards the selected source") {
                    try await settings.callAsyncJavaScript("""
                        const {data:{preferences:p}} = await window.__TAURI__.core.invoke('present');
                        const row = p.groups.flatMap(g => g.items).find(item => item.role === 'avatarEditor');
                        return !row.controls.some(c => c.selection) && !document.querySelector('dialog[open]');
                        """, arguments: [:], in: nil, contentWorld: .page) as? Bool == true
                }
                guard model.activeProfile?.appearance.avatar == previous else { throw Failure("Cancel changed avatar") }
            }
        }
        // Untrusted synthetic clicks cannot save. Submit the unchanged crop via the validated host action.
        _ = try await settings.callAsyncJavaScript("""
            const invoke = window.__TAURI__.core.invoke;
            const {epoch, data:{preferences:p}} = await invoke('present');
            const row = p.groups.flatMap(g => g.items).find(item => item.role === 'avatarEditor');
            const crop = row.controls.find(c => c.role === 'avatarCrop' && c.selection);
            await invoke('settings_action',{action:{kind:'setting',epoch,id:crop.id,revision:p.revision,
              fields:crop.inputs.map(input => input.value)}});
            """, arguments: [:], in: nil, contentWorld: .page)
        try await wait("done saves an unchanged initial crop") {
            guard model.activeProfile?.appearance.avatar != previous else { return false }
            return try await settings.evaluateJavaScript("""
                !document.querySelector('dialog[open]') &&
                document.querySelector('button[data-part=avatarSource] canvas')?.width === \(width)
                """) as? Bool == true
        }
        guard try await invoke(settings, "settings_action", ["kind": "overview"]) == "ok" else {
            throw Failure("Cannot leave profile settings")
        }
        try await wait("avatar settings closed") {
            try await settings.evaluateJavaScript("document.documentElement.dataset.page === 'overview'") as? Bool == true
        }
    }

    static func switchWithAvatar(_ model: BrowserAppModel, settings: WKWebView, file: URL) async throws {
        guard let context = CGContext(data: nil, width: 120, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Failure("Avatar fixture") }
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 120, height: 60))
        context.setFillColor(red: 1, green: 0.5, blue: 0, alpha: 1)
        context.fill(CGRect(x: 30, y: 0, width: 60, height: 60))
        guard let image = context.makeImage(),
              let bytes = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]),
              let profileID = model.activeProfileID, let tab = model.selectedTabID else {
            throw Failure("Missing avatar test state")
        }
        try bytes.write(to: file, options: .atomic)
        try await importAvatar(model, settings: settings, file: file, width: 120)
        try FileManager.default.removeItem(at: file)
        let other = try await model.addProfile(name: "Avatar probe", engineID: .webkit)
        try await model.activateProfile(other.id)
        try await wait("second profile dashboard") { model.selectedTab?.loadingState == .complete }
        guard let original = model.profiles.first(where: { $0.id == profileID }),
              model.avatarSourcePreview(for: original) == nil else { throw Failure("Avatar leaked across profiles") }
        try await model.activateProfile(profileID)
        await model.selectTab(tab)
        await model.deleteProfile(other.id)
    }

    static func checkAdjustedAvatar(_ model: BrowserAppModel, settings: WKWebView) async throws {
        try await wait("saved crop, zoom and original image in the editor") {
            guard let profile = model.activeProfile, let source = model.avatarSourcePreview(for: profile),
                  source.crop == .init(x: 0.125, y: 0.25, zoom: 2) else { return false }
            return try await settings.callAsyncJavaScript("""
                const row = document.querySelector('[data-profile-row=avatar]');
                const photo = row?.querySelector('[data-part=avatarSource] canvas');
                const badge = row?.querySelector('[data-part=avatarPreview] canvas');
                return photo?.width === 120 && photo.height === 60 && photo.style.transform.includes('scale(2)') &&
                  badge?.width === 30 && badge.height === 30 && badge.getContext('2d').getImageData(10,10,1,1).data[2] > 200;
                """, arguments: [:], in: nil, contentWorld: .page) as? Bool == true
        }
        guard try await settings.callAsyncJavaScript("""
            const row = document.querySelector('[data-profile-row=avatar]');
            row.querySelector('[data-part=avatarPreview] button').click();
            const editor = row.querySelector('dialog[open]');
            const preview = editor?.querySelector('[data-part=avatarPreview] canvas');
            const restored = editor?.querySelector('[data-part=avatarCrop] input')?.value === '200' &&
              preview.getContext('2d').getImageData(80,80,1,1).data[2] > 200;
            editor?.close();
            return restored;
            """, arguments: [:], in: nil, contentWorld: .page) as? Bool == true else {
            throw Failure("Avatar editor did not reopen with saved crop")
        }
        try await wait("closed avatar editor") {
            try await settings.evaluateJavaScript("!document.querySelector('[data-part=avatarEditor]')") as? Bool == true
        }
    }

    static func verifyAvatarEditor(_ model: BrowserAppModel, settings: WKWebView) async throws {
        try await wait("restore settings after switching profiles") {
            try await settings.evaluateJavaScript("""
                document.documentElement.dataset.page === 'overview' && document.querySelector('[data-ui=profile] canvas')?.width === 60
                """) as? Bool == true
        }
        guard try await invoke(settings, "settings_action", ["kind": "section", "id": "profile"]) == "ok" else {
            throw Failure("Cannot open profile settings")
        }
        try await wait("restored uncropped image and centered mask without the selected file") {
            try await settings.callAsyncJavaScript("""
                const row = document.querySelector('[data-profile-row=avatar]');
                const source = row?.querySelector('[data-part=avatarSource]');
                const photo = source?.querySelector('canvas');
                const preview = row?.querySelector('[data-part=avatarPreview] canvas');
                const title = row?.querySelector('h3');
                const picker = row?.querySelector('[role=radiogroup]');
                const choose = row?.querySelector('[data-control=secure]');
                const pixel = (canvas,x) => canvas.getContext('2d').getImageData(x,30,1,1).data;
                return photo?.width === 120 && photo.height === 60 && preview?.width === 60 && preview.height === 60 &&
                  pixel(photo,5)[2] > 200 && pixel(photo,60)[0] > 200 && pixel(preview,5)[0] > 200 &&
                  source.clientWidth > 0 && source.clientWidth === source.clientHeight &&
                  Math.abs(parseFloat(getComputedStyle(source,'::after').width) - source.clientWidth / 2) < 1 &&
                  title.getBoundingClientRect().bottom < preview.getBoundingClientRect().top &&
                  preview.getBoundingClientRect().right < picker.getBoundingClientRect().left &&
                  picker.getBoundingClientRect().bottom <= source.getBoundingClientRect().top &&
                  source.getBoundingClientRect().bottom <= choose.getBoundingClientRect().top &&
                  picker.querySelector('input:checked')?.value === 'image' && !row.querySelector('input[type=color]');
                """, arguments: [:], in: nil, contentWorld: .page) as? Bool == true
        }
        guard try await settings.callAsyncJavaScript("""
            const row = document.querySelector('[data-profile-row=avatar]');
            if (row.querySelector('[data-part=avatarCrop]')) return false;
            row.querySelector('button[data-part=avatarSource]').click();
            const editor = row.querySelector('dialog[open]');
            const zoom = editor?.querySelector('[data-part=avatarCrop] input');
            if (zoom?.value !== '100') return false;
            zoom.value = '200';
            zoom.dispatchEvent(new Event('input'));
            const changed = row.querySelector('[data-part=avatarPreview] canvas')?.width === 160 &&
              editor.querySelector('[data-part=avatarSource] canvas').style.transform.includes('scale(2)');
            editor.close();
            return changed;
            """, arguments: [:], in: nil, contentWorld: .page) as? Bool == true else {
            throw Failure("Avatar zoom did not update both previews")
        }
        try await wait("cancelled avatar edit restores previous preview") {
            try await settings.evaluateJavaScript("""
                !document.querySelector('[data-part=avatarEditor]') &&
                document.querySelector('[data-part=avatarPreview] canvas')?.width === 60
                """) as? Bool == true
        }
        // Save the top-left blue square through the same action as a completed drag.
        _ = try await settings.callAsyncJavaScript("""
            const invoke = window.__TAURI__.core.invoke;
            const {epoch, data:{preferences:p}} = await invoke('present');
            const row = p.groups.flatMap(g => g.items).find(item => item.role === 'avatarEditor');
            const id = row.controls.find(c => c.role === 'avatarCrop').id;
            await invoke('settings_action',{action:{kind:'setting',epoch,id,revision:p.revision,fields:['0.125','0.25','2']}});
            """, arguments: [:], in: nil, contentWorld: .page)
        try await checkAdjustedAvatar(model, settings: settings)
        guard try await settings.callAsyncJavaScript("""
            const row = document.querySelector('[data-profile-row=avatar]');
            row.querySelector('input[value=color]').click();
            const color = row.querySelector('input[type=color]');
            if (!color || row.querySelector('button,[data-part=avatarSource]')) return false;
            color.value = '#195384';
            color.dispatchEvent(new Event('input'));
            const badge = row.querySelector('[data-part=avatarPreview] [data-part=avatar]');
            return badge.textContent === 'D' && getComputedStyle(badge).backgroundColor === 'rgb(25, 83, 132)';
            """, arguments: [:], in: nil, contentWorld: .page) as? Bool == true,
              model.activeProfile?.appearance.avatar.kind == .image else { throw Failure("Avatar color preview") }
        // Synthetic change events are untrusted. Exercise the same validated host action directly.
        _ = try await settings.callAsyncJavaScript("""
            const invoke = window.__TAURI__.core.invoke;
            const {epoch, data:{preferences:p}} = await invoke('present');
            const row = p.groups.flatMap(g => g.items).find(item => item.role === 'avatarEditor');
            const id = row.controls.find(c => c.kind === 'form' && !c.role).id;
            const color = document.querySelector('[data-profile-row=avatar] input[type=color]');
            await invoke('settings_action',{action:{kind:'setting',epoch,id,revision:p.revision,fields:[color.value]}});
            """, arguments: [:], in: nil, contentWorld: .page)
        try await wait("avatar color saved without an apply button") {
            guard let profile = model.activeProfile, profile.appearance.avatar.kind == .color,
                  profile.appearance.avatar.colorHex == "#195384", profile.appearance.avatar.imageData == nil,
                  model.avatarSourcePreview(for: profile) == nil else { return false }
            return try await settings.evaluateJavaScript("""
                document.querySelector('[data-profile-row=avatar] input[type=color]')?.value === '#195384' &&
                !document.querySelector('[data-profile-row=avatar] button')
                """) as? Bool == true
        }
        guard try await invoke(settings, "settings_action", ["kind": "overview"]) == "ok" else {
            throw Failure("Cannot leave profile settings")
        }
    }

    static func openDesign(_ settings: WKWebView) async throws {
        guard try await invoke(settings, "settings_action", ["kind": "section", "id": "design"]) == "ok" else {
            throw Failure("Cannot open design settings")
        }
        try await wait("design settings") {
            try await settings.evaluateJavaScript("""
                document.documentElement.dataset.page === 'design' &&
                ['palette','designs','recovery'].every(id => document.querySelector('[data-ui=' + id + ']')?.clientWidth > 0) &&
                document.querySelector('[data-ui=palette] [data-part=themePicker]')?.clientWidth > 0 &&
                !document.querySelector('[data-group=theme]') &&
                document.querySelector('[data-ui=pageContent]').hidden &&
                document.querySelector('[data-ui=sections]').hidden
                """) as? Bool == true
        }
    }

    static func verifyAppearance(
        _ settings: WKWebView, shell: WKWebView, in window: NSWindow, launcher: (any RenderingEngineSession)? = nil
    ) async throws {
        _ = try await launcher?.evaluateJavaScript("document.querySelector('#search-input').value = 'unsubmitted'")
        try await openDesign(settings)

        let presets = BrowserThemePalette.presets.map { [$0.id, $0.name, $0.colors[0], $0.colors[1]] }
        let initial = try await settings.callAsyncJavaScript("""
            const panel = document.querySelector('[data-ui=palette]');
            const title = document.querySelector('[data-ui=pageTitle]');
            const gap = parseFloat(getComputedStyle(title.parentElement).rowGap);
            if (panel.getBoundingClientRect().top - title.getBoundingClientRect().bottom !== gap) return false;
            const picker = panel.querySelector('[data-part=themePicker]');
            const pagePicker = document.querySelector('[data-part=pagePicker]');
            for (const select of [picker, pagePicker]) {
                const style = getComputedStyle(select);
                if (select.offsetHeight < 34 || style.borderRadius !== '8px' ||
                    style.backgroundImage === 'none' || parseFloat(style.paddingRight) < 24) return false;
            }
            const modes = panel.querySelector('[role=group]');
            const inputs = Array.from(panel.querySelectorAll('input[type=color]'));
            if (Array.from(panel.querySelectorAll('h2,h3'), h => h.textContent).join() !== 'テーマ,表示モード,配色' ||
                picker.getBoundingClientRect().bottom > modes.getBoundingClientRect().top ||
                modes.getBoundingClientRect().bottom > inputs[0].getBoundingClientRect().top ||
                panel.querySelector('[data-part=currentTheme]') || panel.textContent.includes('現在は')) return false;
            const values = () => inputs.map(input => input.value).join(' ');
            const select = id => {
                picker.value = id;
                picker.dispatchEvent(new Event('change'));
            };
            const original = values();
            if (document.documentElement.dataset.appearance !== 'system' ||
                !document.querySelector('[data-appearance=system][aria-pressed=true]') ||
                picker.value !== 'gargantua' || picker.selectedOptions[0].text !== 'ガルガンチュア' ||
                picker.options.length !== presets.length + 1 ||
                original !== '#8b441b #faf9f7 #33302f #efbf94 #07080b #dcdbdd') return false;
            for (const [id, name, light, dark] of presets) {
                select(id);
                if (picker.selectedOptions[0]?.text !== name ||
                    inputs[0].value !== light.toLowerCase() || inputs[3].value !== dark.toLowerCase()) return false;
            }
            inputs[2].value = '#123456';
            inputs[2].dispatchEvent(new Event('input', {bubbles:true}));
            if (picker.value !== 'custom') return false;
            select('blue');
            select('custom');
            if (inputs[2].value !== '#123456') return false;
            select('gargantua');
            return values() === original;
            """, arguments: ["presets": presets], in: nil, contentWorld: .page)
        guard initial as? Bool == true else { throw Failure("System default, palette presets or custom colors") }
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
                        const style = getComputedStyle(html);
                        const dark = expected === 'dark';
                        return html.dataset.appearance === mode && html.dataset.theme === expected &&
                          style.colorScheme === expected &&
                          style.getPropertyValue('--accent').trim() === (dark ? '#efbf94' : '#8b441b') &&
                          style.backgroundColor === (dark ? 'rgb(7, 8, 11)' : 'rgb(250, 249, 247)') &&
                          style.color === (dark ? 'rgb(220, 219, 221)' : 'rgb(51, 48, 47)');
                        """, arguments: ["mode": mode, "expected": expected], in: nil, contentWorld: .page) as? Bool == true
                    else { return false }
                }
                let group = window.contentView?.subviews.compactMap { $0 as? NSStackView }.first { !$0.isHidden }
                guard group?.appearance?.name == (expected == "dark" ? .darkAqua : .aqua) else { return false }
                guard let launcher else { return true }
                let color = try await launcher.evaluateJavaScript("getComputedStyle(document.body).backgroundColor")
                let text = try await launcher.evaluateJavaScript("getComputedStyle(document.body).color")
                let accent = try await launcher.evaluateJavaScript("getComputedStyle(document.querySelector('.search-mark')).color")
                let query = try await launcher.evaluateJavaScript("document.querySelector('#search-input').value")
                return color == .string(expected == "dark" ? "rgb(7, 8, 11)" : "rgb(250, 249, 247)")
                    && text == .string(expected == "dark" ? "rgb(220, 219, 221)" : "rgb(51, 48, 47)")
                    && accent == .string(expected == "dark" ? "rgb(239, 191, 148)" : "rgb(139, 68, 27)")
                    && query == .string("unsubmitted")
            }
        }
    }

    static func verifyPreview(_ settings: WKWebView, in window: NSWindow) async throws {
        let palette = ["kind": "preview", "value": "#553388 #efeff2 #13122e #99eedd #1e1e24 #e6e6e6"]
        guard try await invoke(settings, "settings_action", palette) == "ok" else {
            throw Failure("Unable to open design preview")
        }
        let toolbar = try await view("review", window)
        try await wait("sample geometry and current display mode") {
            try await toolbar.callAsyncJavaScript("""
                const state = await window.__TAURI__.core.invoke('present');
                return state.valid === true && !state.current && state.appearance === 'system' &&
                  !!document.querySelector('button[title="適用…"]:enabled');
                """, arguments: [:], in: nil, contentWorld: .page) as? Bool == true
        }
        func choose(_ kind: String) async throws {
            _ = try await toolbar.callAsyncJavaScript("""
                const invoke = window.__TAURI__.core.invoke;
                const {token} = await invoke('present');
                await invoke('review_action', {kind, token});
                """, arguments: ["kind": kind], in: nil, contentWorld: .page)
        }
        try await choose("light")
        let light = try await view("shell", window, sample: true)
        try await wait("light colors in preview") {
            try await light.evaluateJavaScript("document.documentElement.dataset.appearance === 'light'") as? Bool == true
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
        try await choose("settingsDesign")
        try await choose("dark")
        let dark = try await view("settings", window, sample: true)
        try await wait("second palette in preview") {
            try await dark.evaluateJavaScript("""
                document.documentElement.dataset.page === 'design' &&
                document.querySelector('[data-ui=palette]')?.clientWidth > 0 &&
                document.querySelector('[data-part=themePicker]')?.value === 'custom' &&
                getComputedStyle(document.documentElement).getPropertyValue('--accent').trim() === '#99eedd' &&
                document.querySelector('[data-palette=light] input')?.value === '#553388' &&
                document.querySelector('[data-palette=dark] input')?.value === '#99eedd'
                """) as? Bool == true
        }
        try await choose("settingsPage")
        try await wait("settings detail preview") {
            try await dark.evaluateJavaScript("""
                document.querySelector('#app').inert && document.documentElement.dataset.page === 'bookmarks' &&
                document.querySelector('[data-part=viewControls] input:checked')?.value === 'list' &&
                document.querySelectorAll('[data-part=viewControls] button').length === 2 &&
                document.querySelector('[data-group=bookmarks] [data-part=title]')?.textContent === 'Gargantua' &&
                document.querySelector('[data-group=bookmarks]').clientWidth > 0
                """) as? Bool == true
        }
        try await choose("components")
        try await wait("interactive component list with the candidate palette") {
            try await dark.evaluateJavaScript("""
                (() => {
                  const samples = Array.from(document.querySelectorAll('[data-component-surface]'), node => node.shadowRoot);
                  const list = [document, ...samples].flatMap(scope => Array.from(scope.querySelectorAll('[data-ui]')));
                  const picker = document.querySelector('[data-group=controls] select');
                  const field = document.querySelector('[data-group=controls] [data-control=text] input');
                  if (!picker || !field) return false;
                  const style = getComputedStyle(picker), input = getComputedStyle(field);
                  return !document.getElementById('app').inert && document.body.scrollHeight > innerHeight &&
                    document.documentElement.dataset.page === 'components' && list.length === 41 &&
                    picker.offsetHeight === field.offsetHeight && style.borderRadius === input.borderRadius &&
                    style.paddingLeft === input.paddingLeft && style.backgroundImage !== 'none' &&
                    list.every(slot => slot.getBoundingClientRect().width > 0 || slot.hidden) &&
                    document.querySelectorAll('button[role=switch]').length === 3 &&
                    samples.every(scope => getComputedStyle(scope.querySelector('html')).getPropertyValue('--accent').trim() === '#99eedd');
                })()
                """) as? Bool == true
        }
        guard try await dark.evaluateJavaScript("""
            (() => {
              const group = document.querySelector('[data-group=controls]');
              const [on, off, disabled] = group.querySelectorAll('button[role=switch]');
              const picker = group.querySelector('select');
              const radio = group.querySelector('input[value=settings]');
              const field = group.querySelector('[data-control=text] input');
              document.querySelector('button[data-appearance=system]').click();
              on.click();
              off.click();
              disabled.click();
              radio.click();
              picker.selectedIndex = 1;
              picker.dispatchEvent(new Event('change', {bubbles:true}));
              field.value = '見本だけ';
              field.form.requestSubmit();
              return on.getAttribute('aria-checked') === 'false' && off.getAttribute('aria-checked') === 'true' &&
                disabled.disabled && disabled.getAttribute('aria-checked') === 'false' && radio.checked &&
                picker.selectedIndex === 1 && field.value === '見本だけ';
            })()
            """) as? Bool == true,
            try await invoke(dark, "settings_action", ["kind": "preview"]) != "ok"
        else { throw Failure("Gallery controls or preview isolation") }
        try await choose("light")
        try await wait("gallery selections survive the appearance toggle") {
            try await dark.evaluateJavaScript("""
                document.documentElement.dataset.theme === 'light' &&
                document.querySelector('button[data-appearance=system]')?.getAttribute('aria-pressed') === 'true' &&
                document.querySelector('[data-group=controls] [data-control=text] input')?.value === '見本だけ' &&
                document.querySelector('[data-group=controls] select')?.selectedIndex === 1 &&
                document.querySelector('[data-group=controls] [role=switch]')?.getAttribute('aria-checked') === 'false'
                """) as? Bool == true
        }
        _ = try await dark.evaluateJavaScript("""
            document.querySelector('[data-group=controls] [data-control=text] input')
              .dispatchEvent(new CompositionEvent('compositionstart', {bubbles:true, data:'み'}))
            """)
        try await choose("settingsPage")
        try await wait("leaving the gallery during composition opens a read-only sample") {
            try await dark.evaluateJavaScript("""
                document.documentElement.dataset.page === 'bookmarks' && document.getElementById('app').inert
                """) as? Bool == true
        }
        try await choose("components")
        try await wait("gallery edits are discarded on exit") {
            try await dark.evaluateJavaScript("""
                document.querySelector('button[data-appearance=light]')?.getAttribute('aria-pressed') === 'true' &&
                document.querySelector('[data-group=controls] select')?.selectedIndex === 0 &&
                document.querySelector('[data-group=controls] [role=switch]')?.getAttribute('aria-checked') === 'true' &&
                document.querySelector('[data-group=controls] [data-control=text] input')?.value === 'サンプル'
                """) as? Bool == true
        }
        try await choose("cancel")
        try await wait("cancel design preview") {
            guard !settings.isHidden, toolbar.isHidden else { return false }
            return try await settings.evaluateJavaScript("""
                document.documentElement.dataset.appearance === 'system' &&
                getComputedStyle(document.documentElement).getPropertyValue('--accent').trim() ===
                  (matchMedia('(prefers-color-scheme: dark)').matches ? '#efbf94' : '#8b441b')
                """) as? Bool == true
        }
    }

    static func verifyDatabaseViews(_ settings: WKWebView) async throws {
        func perform(_ title: String, value: String = "") async throws {
            guard try await settings.callAsyncJavaScript("""
                const invoke = window.__TAURI__.core.invoke;
                const {epoch, data:{preferences:p}} = await invoke('present');
                const control = p.groups.flatMap(g => g.items || []).flatMap(i => i.controls).find(c => c.title === title);
                if (!control) return false;
                await invoke('settings_action',{action:{kind:'setting',epoch,id:control.id,value,revision:p.revision}});
                return true;
                """, arguments: ["title": title, "value": value], in: nil, contentWorld: .page) as? Bool == true else {
                throw Failure("Missing database control: \(title)")
            }
        }
        let table = try await settings.callAsyncJavaScript("""
            const {data:{preferences:p}} = await window.__TAURI__.core.invoke('present');
            const picker = document.querySelector('[data-group=database] [role=radiogroup]');
            const cards = document.querySelectorAll('[data-ui=pageContent] [data-part=group]');
            const diagram = cards[0];
            const entities = document.querySelectorAll('[data-part=entity]');
            const links = document.querySelectorAll('[data-part=relation]');
            const model = p.groups.flatMap(g => g.items || []).find(row => row.diagram);
            if (picker?.getAttribute('aria-label') !== '表示形式' ||
                picker.closest('section') || !picker.closest('[data-part=viewControls]')?.querySelector('button[aria-label="再読み込み"]') ||
                cards.length !== 1 || diagram.dataset.group !== 'diagram' || diagram.querySelector('h2')?.textContent !== 'ER図' ||
                picker.getBoundingClientRect().bottom >= diagram.getBoundingClientRect().top ||
                !diagram.querySelector('[data-part=diagram]') || !diagram.querySelector('select[aria-label="拡大率"]') ||
                Array.from(picker.querySelectorAll('input[type=radio]'), input => input.value).join() !== 'diagram,text' ||
                picker.querySelector('input:checked')?.value !== 'diagram' ||
                !model || !entities[1]?.clientHeight || model.controls.length !== entities.length ||
                !links.length || model.diagram.edges.length !== links.length) return null;
            return entities[1].title;
            """, arguments: [:], in: nil, contentWorld: .page)
        guard let table = table as? String else { throw Failure("Expected only the database diagram") }
        func checkTextView(selected: String = "") async throws {
            try await wait("table definitions and relations only") {
                try await settings.callAsyncJavaScript("""
                    const picker = document.querySelector('[data-group=database] [role=radiogroup]');
                    const cards = Array.from(document.querySelectorAll('[data-ui=pageContent] [data-part=group]'));
                    const tables = document.querySelector('[data-group=tables]');
                    const table = tables?.querySelector('select');
                    const relations = document.querySelector('[data-group=relations]');
                    return picker?.querySelector('input:checked')?.value === 'text' &&
                        cards.map(card => card.dataset.group).join() === 'tables,relations' &&
                        !picker.closest('section') && picker.getBoundingClientRect().bottom < tables.getBoundingClientRect().top &&
                        !document.querySelector('[data-part=diagram],select[aria-label="拡大率"]') &&
                        table?.clientWidth > 0 && table.value === (selected || table.options[0].value) &&
                        !table.closest('[data-part=row]').querySelector('[data-part=detail]') &&
                        tables.innerText.includes('CREATE TABLE') &&
                        relations?.clientHeight > 0 && relations.innerText.includes('→');
                    """, arguments: ["selected": selected], in: nil, contentWorld: .page) as? Bool == true
            }
        }
        // Enter text mode directly before selecting any entity in the diagram.
        _ = try await settings.evaluateJavaScript("""
            document.querySelector('[data-group=database] input[value=text]').click()
            """)
        try await checkTextView()
        try await perform("表示形式", value: "diagram")
        try await wait("diagram before table selection") {
            try await settings.evaluateJavaScript("""
                document.querySelector('[data-part=diagram]')?.clientHeight > 0
                """) as? Bool == true
        }
        try await perform(table)
        try await wait("selected database table") {
            try await settings.evaluateJavaScript("""
                document.querySelectorAll('[data-part=entity]')[1]?.getAttribute('aria-pressed') === 'true'
                """) as? Bool == true
        }
        try await perform("定義を表示")
        try await checkTextView(selected: table)
        try await perform("表示形式", value: "diagram")
        try await wait("diagram restored without text groups") {
            try await settings.callAsyncJavaScript("""
                return document.querySelector('[data-group=database] input:checked')?.value === 'diagram' &&
                    document.querySelector('[data-part=entity][aria-pressed=true]')?.title === table &&
                    !document.querySelector('[data-group=schemas],[data-group=tables],[data-group=relations]');
                """, arguments: ["table": table], in: nil, contentWorld: .page) as? Bool == true
        }
    }

    static func verifyManagement(_ settings: WKWebView, shell: WKWebView,
                                 in window: NSWindow, model: BrowserAppModel) async throws {
        guard let parent = window.contentView,
              let host = parent.subviews.first(where: { $0 is NSHostingView<AnyView> }),
              let field = parent.subviews.compactMap({ $0 as? NSStackView }).first(where: { !$0.isHidden })?
                .arrangedSubviews.compactMap({ $0 as? NSTextField }).first,
              let settingsID = model.selectedTabID, let tab = model.activeTabs.first?.id,
              let session = model.session(for: tab)?.sessionID else {
            throw Failure("Missing native host for management")
        }
        let visits = model.snapshot.history.map(\.id)
        let profile: [[InternalSettingsPage]] = [
            [.profile, .design, .launcher], [.browser, .permissions, .extensions],
            [.bookmarks, .activity, .database], [.workspace]
        ]
        let global: [[InternalSettingsPage]] = [
            [.profiles], [.packages, .routing], [.files], [.sync, .providers, .editor, .automation]
        ]
        func isGlobal(_ page: InternalSettingsPage) -> Bool { global.joined().contains(page) }
        guard Set((profile + global).joined()) == Set(InternalSettingsPage.allCases),
              try await invoke(settings, "settings_action", ["kind": "preview"]) != "ok",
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
            let shared = isGlobal(page)
            let options = (shared ? global : profile).flatMap { $0 }.filter { $0 != page }.map(\.rawValue)
            try await wait("inline settings/\(page.rawValue)") {
                guard !settings.isHidden, !shell.isHidden, host.frame.width == 1, window.attachedSheet == nil,
                      model.isSettingsTabSelected, model.settingsNavigation.page == page,
                      field.stringValue == overview + "/" + page.rawValue else { return false }
                guard try await settings.callAsyncJavaScript("""
                    const {data} = await window.__TAURI__.core.invoke('present');
                    const prefs = data.preferences;
                    const back = document.querySelector('[data-ui=pageNavigation] button');
                    const summary = document.querySelector('[data-ui=pageSummary]');
                    if (summary.querySelector('.profileName')?.getClientRects().length) return false;
                    if (page === 'profile') {
                        const id = summary.querySelector('.copyable');
                        if (!id?.getClientRects().length || id.textContent !== data.profile) return false;
                    }
                    if (scope === 'global' && !summary.querySelector('p')?.clientHeight) return false;
                    const groups = prefs.groups.map(g => g.id).filter(id => id !== 'status');
                    const controls = prefs.groups.flatMap(g => g.items || []).flatMap(i => i.controls || []);
                    if (page === 'profile' && (groups.join() !== 'identity' ||
                        controls.some(c => c.kind === 'danger' || c.title === 'プライベートで開く'))) return false;
                    if (page === 'profiles') {
                        const list = prefs.groups.find(g => g.id === 'profiles');
                        const privateCard = prefs.groups.find(g => g.id === 'privateBrowsing');
                        if (groups.join() !== 'profiles,privateBrowsing' ||
                            list.title !== 'プロフィール一覧' || privateCard.title !== 'プライベート閲覧' ||
                            privateCard.items[0].controls[0].title !== 'プライベートで開く' ||
                            list.items.filter(row => row.controls.some(c => c.title === '開く' && c.disabled)).length !== 1 ||
                            list.items.at(-1).controls[0].title !== 'プロフィールを追加' ||
                            list.items.slice(0,-1).some(row => row.controls.map(c => c.title).join() !== 'プロフィール名を変更,閲覧エンジン,開く,削除' ||
                                row.controls[0].kind !== 'text' || row.controls[1].kind !== 'select' || row.detail ||
                                row.controls[3].kind !== 'secure' || row.controls[3].disabled)) return false;
                    }
                    if (page === 'workspace' && controls.some(c => c.title === '実行ファイルを選択…')) return false;
                    if (page === 'editor' && (groups.join() !== 'workspaceEditor' ||
                        !controls.some(c => c.title === '実行ファイルを選択…' && c.kind === 'secure'))) return false;
                    if (page === 'extensions' && (groups.includes('installation') ||
                        !controls.some(c => c.title === 'プロフィールに追加') ||
                        controls.some(c => c.title === 'アンインストール'))) return false;
                    if (page === 'packages' && (groups.join() !== 'installation,packages' ||
                        !controls.some(c => c.title === 'アンインストール' && c.confirm) ||
                        controls.some(c => c.title === 'プロフィールに追加') ||
                        !controls.some(c => c.kind === 'form'))) return false;
                    return document.documentElement.dataset.page === page && prefs.page === page &&
                      document.querySelector('[data-ui=pageTitle] h1')?.textContent === title &&
                      document.querySelector('[data-ui=sections]').hidden && back?.clientWidth > 0 &&
                      document.querySelector('[data-ui=preferences]').hidden &&
                      document.documentElement.dataset.scope === scope &&
                      document.querySelector('[data-ui=palette]').hidden === (page !== 'design') &&
                      Array.from(document.querySelectorAll('[data-part=pagePicker] optgroup option'), o => o.value).join() === options.join() &&
                      !!prefs.revision && (page === 'design'
                        ? !prefs.groups.length && document.querySelector('[data-part=themePicker]')?.clientWidth > 0
                        : document.querySelector('[data-ui=pageContent] [data-part=group]')?.clientWidth > 0 &&
                          prefs.groups.some(g => g.items?.length));
                    """, arguments: ["page": page.rawValue, "title": page.title, "options": options,
                                     "scope": shared ? "global" : "profile"], in: nil, contentWorld: .page) as? Bool == true
                else { return false }
                return try await shell.evaluateJavaScript("""
                    document.documentElement.dataset.mode === 'settings' &&
                    document.querySelector('[data-ui=back] button:enabled') !== null &&
                    document.querySelectorAll('[role=tab]').length === 2
                    """) as? Bool == true
            }
            try await verifyFrame(shell, page: settings, window: window)
        }
        func checkLibraryView(_ value: String, card: String, select: Bool = false) async throws {
            if select {
                _ = try await settings.callAsyncJavaScript("""
                    const inputs = document.querySelectorAll('[data-part=viewControls] input[type=radio]');
                    Array.from(inputs).find(input => input.value === value).click();
                    """, arguments: ["value": value], in: nil, contentWorld: .page)
            }
            try await wait("only the \(card) card below the library picker") {
                try await settings.callAsyncJavaScript("""
                    const picker = document.querySelector('[data-part=viewControls] [role=radiogroup]');
                    const cards = document.querySelectorAll('[data-ui=pageContent] [data-part=group]');
                    const labels = ['history','downloads'].includes(value) ? '履歴,ダウンロード' : '一覧,設定';
                    return picker?.querySelector('input:checked')?.value === value && !picker.closest('section') &&
                        Array.from(picker.querySelectorAll('label'), label => label.title).join() === labels &&
                        cards.length === 1 && cards[0].dataset.group === card && cards[0].clientHeight > 0 &&
                        picker.getBoundingClientRect().bottom < cards[0].getBoundingClientRect().top &&
                        !!document.querySelector('button[title="履歴を消去"]') === (value === 'history') &&
                        ['ブックマークを追加','フォルダを作成'].every(title =>
                            !!document.querySelector('button[title="' + title + '"]') === (value === 'list'));
                    """, arguments: ["value": value, "card": card], in: nil, contentWorld: .page) as? Bool == true
            }
        }
        func editBookmark() async throws {
            func press(_ title: String) async throws -> String {
                let result = try await settings.callAsyncJavaScript("""
                    const invoke = window.__TAURI__.core.invoke;
                    const {epoch,data:{preferences:p}} = await invoke('present');
                    const control = p.groups.flatMap(g => g.items || []).flatMap(x => x.controls || [])
                        .find(c => c.title === title);
                    if (!control) return null;
                    await invoke('settings_action',{action:{epoch,kind:'setting',id:control.id,revision:p.revision}});
                    return p.revision;
                    """, arguments: ["title": title], in: nil, contentWorld: .page)
                guard let revision = result as? String else { throw Failure("Missing bookmark action: \(title)") }
                return revision
            }
            func save(_ values: [String]) async throws {
                _ = try await settings.callAsyncJavaScript("""
                    const invoke = window.__TAURI__.core.invoke;
                    const {epoch,data:{preferences:p}} = await invoke('present');
                    const save = p.groups.find(g => g.id === 'editor').items[0].controls.find(c => c.kind === 'form');
                    const fields = [...values,save.inputs.at(-1).value];
                    await invoke('settings_action',{action:{epoch,kind:'setting',id:save.id,revision:p.revision,fields}});
                    """, arguments: ["values": values], in: nil, contentWorld: .page)
            }
            try await checkLibraryView("list", card: "bookmarks")
            let name = "管理 <b> & テスト"
            let old = try await press("ブックマークを追加")
            try await wait("bookmark form") {
                try await settings.evaluateJavaScript("""
                    document.querySelector('[data-part=viewControls] input:checked')?.value === 'list' &&
                    document.querySelectorAll('[data-group=editor] form input').length === 2 &&
                    !!document.querySelector('[data-group=bookmarks]') && !document.querySelector('[data-group=folders]')
                    """) as? Bool == true
            }
            _ = try await settings.callAsyncJavaScript("""
                const field = document.querySelector('[data-group=editor] input');
                field.value = name;
                field.dispatchEvent(new Event('input'));
                """, arguments: ["name": name], in: nil, contentWorld: .page)
            try await checkLibraryView("settings", card: "folders", select: true)
            _ = try await settings.evaluateJavaScript("document.querySelector('[data-part=viewControls] input[value=list]').click()")
            try await wait("bookmark draft restored after switching") {
                try await settings.callAsyncJavaScript("""
                    return document.querySelector('[data-group=editor] input')?.value === name &&
                        !!document.querySelector('[data-group=bookmarks]') && !document.querySelector('[data-group=folders]');
                    """, arguments: ["name": name], in: nil, contentWorld: .page) as? Bool == true
            }
            guard try await invoke(settings, "settings_action", ["kind": "setting", "id": "0", "revision": old]) != "ok"
            else { throw Failure("Stale settings control") }
            try await save([name, "https://example.org/safe"])
            try await wait("saved bookmark as plain text") {
                guard model.snapshot.bookmarks.contains(where: { $0.title == name }) else { return false }
                return try await settings.callAsyncJavaScript("""
                    const list = document.querySelector('[data-group=bookmarks]');
                    return list?.textContent.includes(name) && !list.querySelector('b') && !document.querySelector('[data-group=editor]');
                    """, arguments: ["name": name], in: nil, contentWorld: .page) as? Bool == true
            }
            try await checkLibraryView("list", card: "bookmarks")
            _ = try await press("ブックマークを追加")
            try await wait("fresh bookmark draft") {
                try await settings.evaluateJavaScript("document.querySelector('[data-group=editor] input')?.value === ''") as? Bool == true
            }
            _ = try await press("キャンセル")
            try await checkLibraryView("list", card: "bookmarks")
            _ = try await press("フォルダを作成")
            try await wait("create a folder above the bookmark list") {
                try await settings.evaluateJavaScript("""
                    document.querySelector('[data-part=viewControls] input:checked')?.value === 'list' &&
                    document.querySelectorAll('[data-group=editor] form input').length === 1 &&
                    !!document.querySelector('[data-group=bookmarks]') && !document.querySelector('[data-group=folders]')
                    """) as? Bool == true
            }
            try await save(["整理用フォルダ"])
            try await wait("saved folder in the list") {
                try await settings.evaluateJavaScript("""
                    document.querySelector('[data-group=bookmarks]')?.innerText.includes('整理用フォルダ') &&
                    !document.querySelector('[data-group=editor]')
                    """) as? Bool == true
            }
            try await checkLibraryView("list", card: "bookmarks")
            _ = try await press("編集")
            try await wait("edit bookmark in settings") {
                try await settings.evaluateJavaScript("""
                    document.querySelector('[data-part=viewControls] input:checked')?.value === 'settings' &&
                    !!document.querySelector('[data-group=editor] form') && !document.querySelector('[data-group=bookmarks]')
                    """) as? Bool == true
            }
            _ = try await press("キャンセル")
            try await checkLibraryView("list", card: "bookmarks")
        }
        func atHome(after page: InternalSettingsPage = .profile) async throws {
            let shared = isGlobal(page)
            let labels = (shared ? global : profile).map { $0.map(\.title) }
            try await wait("settings overview") {
                guard !settings.isHidden, !shell.isHidden, model.isSettingsTabSelected,
                      model.settingsNavigation.page == nil, field.stringValue == overview,
                      host.frame.width == 1, window.attachedSheet == nil else { return false }
                guard try await settings.callAsyncJavaScript("""
                    const picker = document.querySelector('[data-part=scopePicker]');
                    const groups = Array.from(document.querySelectorAll('[data-part=category]'));
                    return document.documentElement.dataset.page === 'overview' &&
                    document.documentElement.dataset.scope === scope &&
                    picker?.querySelectorAll('input[type=radio]').length === 2 &&
                    picker.querySelector('input:checked')?.value === scope &&
                    picker.querySelector('[data-part=avatar]')?.clientWidth > 0 &&
                    ['palette','designs','recovery','pageContent'].every(id => document.querySelector('[data-ui=' + id + ']').hidden) &&
                    JSON.stringify(groups.map(g => Array.from(g.querySelectorAll('button'), b => b.title))) === JSON.stringify(labels) &&
                    groups.map(el => el.getBoundingClientRect())
                      .every((rect,i,all) => !i || rect.top >= all[i-1].bottom) &&
                    document.querySelector('#app').scrollWidth <= innerWidth + 1
                    """, arguments: ["scope": shared ? "global" : "profile", "labels": labels],
                    in: nil, contentWorld: .page) as? Bool == true else { return false }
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
        try await atPage(.profiles)
        try await wait("profile controls in the settings tab") {
            try await settings.evaluateJavaScript("""
                document.querySelector('[data-profile-row=entry] select')?.options.length > 0 &&
                document.querySelector('[data-profile-row=entry] [data-part=title] button')?.title === 'プロフィール名を変更' &&
                !document.querySelector('[data-profile-row=entry] [data-part=detail]') &&
                document.querySelector('[data-profile-row=add] button')?.innerText === 'プロフィールを追加' &&
                !document.querySelector('[data-profile-row=editor]') &&
                document.querySelector('[data-group=profiles] [data-part=avatar]')?.textContent === 'D'
                """) as? Bool == true
        }
        try await pressOverview()
        try await atHome(after: .profiles)
        for page in InternalSettingsPage.allCases.filter({ $0 != .routing }) + [.routing] {
            guard try await invoke(settings, "settings_action", ["kind": "section", "id": page.rawValue]) == "ok" else {
                throw Failure("Cannot open \(page)")
            }
            try await atPage(page)
            guard !model.settingsNavigation.canGoForward else { throw Failure("Stale settings forward history") }
            if page == .database { try await verifyDatabaseViews(settings) }
            if page == .bookmarks { try await editBookmark() }
            if page == .activity {
                try await checkLibraryView("history", card: "history")
                try await checkLibraryView("downloads", card: "downloads", select: true)
                try await checkLibraryView("history", card: "history", select: true)
                guard let menu = NSApp.mainMenu?.item(withTitle: "ブラウザ")?.submenu else {
                    throw Failure("Missing browser menu")
                }
                for (key, title, card) in [("j", "ダウンロード", "downloads"), ("y", "履歴", "history")] {
                    let index = menu.indexOfItem(withTitle: title)
                    guard index >= 0, let item = menu.item(at: index), item.keyEquivalent.lowercased() == key,
                          item.keyEquivalentModifierMask == .command else { throw Failure("Missing shortcut for \(title)") }
                    menu.performActionForItem(at: index)
                    try await checkLibraryView(card, card: card)
                }
            }
            if [.bookmarks, .activity, .permissions, .database, .design, .profiles, .packages].contains(page) {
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
                try await atHome(after: page)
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
                try await atHome(after: page)
            }
        }
        _ = try await invoke(shell, "shell_action", ["kind": "forward"])
        try await atPage(.routing)
        _ = try await invoke(shell, "shell_action", ["kind": "select", "id": tab.description])
        try await wait("switch out of management") { !model.showingTool && model.selectedSession?.sessionID == session }
        _ = try await invoke(shell, "shell_action", ["kind": "select", "id": settingsID.description])
        try await atPage(.routing)
        await model.navigateAddress(overview + "/bookmarks")
        try await atPage(.bookmarks)
        _ = try await invoke(shell, "shell_action", ["kind": "back"])
        try await atPage(.routing)
        try await pressOverview()
        try await atHome(after: .routing)
        await model.navigateAddress(overview + "/browser")
        try await atPage(.browser)
        await model.navigateAddress(overview)
        try await atHome()
        await model.navigateAddress(overview + "/files")
        try await atPage(.files)
        await model.openSettingsTab()
        try await atHome()
        guard let second = model.selectedTabID, second != settingsID, model.activeTabs.count == 3,
              !model.settingsNavigation.canGoForward else { throw Failure("Settings tab was reused") }
        await model.navigateAddress(overview + "/design")
        await model.selectTab(settingsID)
        guard model.settingsTabs[second]?.page == .design, model.settingsNavigation.page == .files else {
            throw Failure("Settings pages shared navigation")
        }
        await model.closeTab(second)
        try await atPage(.files)
        await model.closeTab(settingsID)
        try await wait("settings tab closed") { settings.isHidden }
        await model.openSettingsTab()
        try await atHome()
        guard !model.settingsNavigation.canGoForward,
              model.selectedTabID != tab, model.session(for: tab)?.sessionID == session,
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
        await model.openSettingsTab()
        try await verifyAvatars(model, shell: shell, window: window, root: root)
        let initialSettings = try await view("settings", window)
        try await verifyAppearance(initialSettings, shell: shell, in: window, launcher: launcher)
        if let current = model.selectedTabID { await model.closeTab(current) }
        try await wait("return to launcher") { !model.showingTool && model.selectedTabID == initialID }
        await model.navigateAddress(address)
        try await wait("WebKit") { model.selectedTab?.url?.absoluteString == address && model.selectedTab?.loadingState == .complete }
        guard let id = model.selectedTabID, let session = model.selectedSession else { throw Failure("Missing session") }
        guard id == initialID else { throw Failure("Leaving the launcher changed tab identity") }
        try await verifyFavicon(shell, id, present: true)
        let sid = session.sessionID
        guard let surface = (session as? any MacEngineSurfaceProviding)?.nativeView else { throw Failure("No page") }
        try await wait("surface frame") {
            guard surface.window === window else { return false }
            let page = surface.convert(surface.bounds, to: window.contentView)
            let height = try await shell.evaluateJavaScript("document.querySelector('[data-ui=content]').clientHeight") as? Double
            return height.map { abs($0 - page.height) < 2 } == true
        }
        try await verifyFrame(shell, page: surface, window: window)
        try await verifyTabVisibility(shell, page: surface, window: window)
        if let web = surface as? WKWebView,
           try await web.evaluateJavaScript("typeof window.__TAURI__") as? String != "undefined" {
            throw Failure("Browser page has access to UI commands")
        }
        guard try await invoke(shell, "shell_action", ["kind": "settings"]) == "ok" else { throw Failure("Settings action") }
        let settings = try await view("settings", window)
        try await verifyTabVisibility(shell, page: settings, window: window)
        guard try await invoke(settings, "shell_action", ["kind": "newTab"]) != "ok" else {
            throw Failure("Settings acquired shell capability")
        }
        // Exercise package and profile actions with one unassigned package in the probe's isolated home.
        guard let runtime = model.runtime else { throw Failure("Missing settings runtime") }
        let package = URL(fileURLWithPath: root).appendingPathComponent("ProbeExtension", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
        try Data("export {};".utf8).write(to: package.appendingPathComponent("main.js"))
        try await runtime.installExtension(manifest: GargantuaExtensionManifest(
            id: ExtensionID(rawValue: "org.example.probe"), name: "Probe", version: "1.0.0",
            format: .gargantua, entryPoint: "main.js", supportedEngines: [.webkit], requestedPermissions: []
        ), from: package)
        try await verifyManagement(settings, shell: shell, in: window, model: model)
        try await openDesign(settings)
        try await verifyPreview(settings, in: window)
        try await verifyCustomDesigns(settings, in: window, root: root)
        guard model.activeTabs.count == 2, let settingsID = model.selectedTabID else { throw Failure("Preview changed tabs") }
        _ = try await invoke(shell, "shell_action", ["kind": "agent"])
        let agent = try await view("agent", window)
        guard let agentID = model.selectedTabID else { throw Failure("Missing agent") }
        try await verifyTabMove(shell, order: [id, settingsID, agentID].map(\.description),
                                id: agentID.description, before: id.description)
        try await verifyTabMove(shell, order: [agentID, id, settingsID].map(\.description),
                                id: settingsID.description, before: id.description)
        guard model.selectedTabID == agentID, model.activeTabs.map(\.id) == [agentID, settingsID, id] else {
            throw Failure("Moving a tool changed the active tab or its backing session")
        }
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
        _ = try await agent.evaluateJavaScript("""
            const field = document.querySelector('textarea');
            field.value = 'first draft';
            field.dispatchEvent(new Event('input'));
            """)
        await model.openAgentTab()
        guard let otherAgent = model.selectedTabID, otherAgent != agentID else { throw Failure("Reused agent") }
        try await wait("independent composer") {
            try await agent.evaluateJavaScript("document.querySelector('textarea')?.value") as? String == ""
        }
        _ = try await agent.evaluateJavaScript("""
            (() => {
                const input = document.querySelector('textarea');
                input.value = 'second draft';
                input.dispatchEvent(new Event('input'));
            })()
            """)
        await model.selectTab(agentID)
        try await wait("retained agent state") {
            try await agent.evaluateJavaScript("""
                document.querySelector('textarea')?.value === 'first draft' &&
                document.querySelector('[data-part=providerPicker]')?.value
                """) as? String == other
        }
        await model.selectTab(otherAgent)
        await model.navigateAddress(address)
        try await wait("typed URL in agent tab") {
            model.selectedTabID == otherAgent && !model.showingTool && model.selectedTab?.url?.absoluteString == address
                && model.selectedTab?.loadingState == .complete && model.selectedSession?.sessionID != sid
        }
        try await verifyFavicon(shell, otherAgent, present: true)
        await model.navigateAddress("gargantua://settings/files")
        guard model.selectedTabID == otherAgent, model.settingsPage == .files else {
            throw Failure("Typed settings address opened a different tab")
        }
        await model.navigateAddress(address + "?settings")
        try await wait("typed URL in settings tab") {
            model.selectedTabID == otherAgent && !model.showingTool && model.selectedTab?.url?.query == "settings"
                && model.selectedTab?.loadingState == .complete && model.session(for: id)?.sessionID == sid
        }
        try await verifyFavicon(shell, otherAgent, present: false)
        try await verifyFavicon(shell, id, present: true)
        await model.navigateAddress("gargantua://agents")
        try await wait("fresh agent after leaving the previous agent page") {
            guard !agent.isHidden, model.selectedTabID == otherAgent else { return false }
            return try await agent.evaluateJavaScript("document.querySelector('textarea')?.value") as? String == ""
        }
        await model.navigateAddress("gargantua://dashboard")
        try await wait("launcher in former settings tab") {
            model.selectedTabID == otherAgent && model.selectedTab?.url?.scheme == "gargantua-dashboard"
                && model.selectedTab?.loadingState == .complete && !model.showingTool
        }
        await model.closeTab(otherAgent)
        await model.closeTab(settingsID)
        let selectionResult = try await invoke(shell, "shell_action", ["kind": "select", "id": id.description])
        guard selectionResult == "ok" else { throw Failure("Tab selection failed: \(selectionResult)") }
        try await wait("restored web tab") { !model.showingTool }
        guard model.selectedSession?.sessionID == sid else { throw Failure("Agent replaced the browser session") }
        await model.closeTab(agentID)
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
        try await verifyTabMove(shell, order: [id.description, second.description],
                                id: second.description, before: id.description)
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
        try await verifyFavicon(shell, id, present: true)
        let chromium = model.selectedSession?.sessionID
        guard try await model.selectedSession?.evaluateJavaScript("document.title") == .string("Native Probe"),
              try await model.selectedSession?.evaluateJavaScript("typeof window.__TAURI__") == .string("undefined") else {
            throw Failure("Chromium content or UI isolation")
        }
        await model.openSettingsTab()
        let overChromium = try await view("settings", window)
        _ = try await invoke(overChromium, "settings_action", ["kind": "section", "id": "activity"])
        try await wait("management over Chromium") {
            model.settingsNavigation.page == .activity && !overChromium.isHidden && window.attachedSheet == nil
        }
        guard let background = model.session(for: id), let noIcon = URL(string: address + "?background") else {
            throw Failure("Missing background browser")
        }
        try await background.navigate(.init(url: noIcon, historyPolicy: .suppress))
        try await wait("background Chromium navigation") {
            model.activeTabs.contains { $0.id == id && $0.url == noIcon && $0.loadingState == .complete }
        }
        try await verifyFavicon(shell, id, present: false)
        guard model.settingsNavigation.page == .activity, !overChromium.isHidden else {
            throw Failure("Background navigation replaced the selected settings page")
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
        await model.openSettingsTab()
        let finalSettings = try await view("settings", window)
        // Chromium enforces the launcher's script policy, which excludes
        // general-purpose evaluation. Keep the live session across modes.
        try await verifyAppearance(finalSettings, shell: shell, in: window)
        if let current = model.selectedTabID { await model.closeTab(current) }
        try await wait("retained Chromium launcher") {
            model.selectedSession?.sessionID == cefLauncher.sessionID && model.selectedTab?.loadingState == .complete
        }
        guard try await sessionIsUnstyled(model, id: id) else {
            throw Failure("Launcher colors leaked to the web")
        }
        await model.newPrivateTab()
        try await wait("private profile") { model.activeProfile?.isEphemeral == true }
        await model.openSettingsTab()
        let local = try await view("settings", window)
        try await wait("private local settings") {
            try await local.callAsyncJavaScript("""
                const {data} = await window.__TAURI__.core.invoke('present');
                return data.private === true && !data.profile && !data.profileAvatar && !data.preferences.sections &&
                       !document.querySelector('[data-part=scopePicker]') &&
                       document.querySelector('[data-ui=pageContent] input[type=checkbox]')?.clientWidth > 0 &&
                       document.querySelector('[data-ui=designs]').hidden;
                """, arguments: [:], in: nil, contentWorld: .page) as? Bool == true
        }
        guard try await invoke(local, "settings_action", ["kind": "section", "id": "bookmarks"]) != "ok",
              try await invoke(local, "settings_action", ["kind": "close", "id": model.desktopSelection]) == "ok" else {
            throw Failure("Private settings scope")
        }
        try await wait("private settings closed") { !model.isSettingsTabSelected }
        try await verifyProfileDeletion(model, window: window)
    }

    static func verifyProfileEditor(_ model: BrowserAppModel, window: NSWindow, owner: BrowserProfile) async throws {
        guard let dashboard = model.selectedTabID, let session = model.selectedSession?.sessionID else {
            throw Failure("Missing profile dashboard session")
        }
        await model.openSettingsTab(page: .profiles)
        let settings = try await view("settings", window)
        let tab = model.selectedTabID
        let before = Set(model.profiles.map(\.id))
        func action(_ title: String, row: String = "", value: String = "", fields: [String] = []) async throws {
            try await wait("profile list " + title) {
                try await settings.callAsyncJavaScript("""
                    const invoke = window.__TAURI__.core.invoke;
                    const {epoch,data} = await invoke('present');
                    const prefs = data.preferences;
                    const item = prefs.groups.find(g => g.id === 'profiles')?.items.find(i => i.title === row);
                    const c = item?.controls.find(c => c.title === title);
                    if (!c || c.disabled) return false;
                    await invoke('settings_action',{action:{kind:'setting',epoch,revision:prefs.revision,id:c.id,value,fields}});
                    return true;
                    """, arguments: ["title":title,"row":row,"value":value,"fields":fields],
                    in: nil, contentWorld: .page) as? Bool == true
            }
        }
        let shell = try await view("shell", window)
        try await action("プロフィール名を変更", row: owner.name, value: "  作業用  ")
        try await wait("active profile renamed in header") {
            try await shell.evaluateJavaScript("document.querySelector('[data-ui=profile] button')?.title === '作業用'") as? Bool == true &&
                model.activeProfile?.name == "作業用" && model.selectedTabID == tab
        }
        try await action("プロフィール名を変更", row: "作業用", value: owner.name)
        try await action("閲覧エンジン", row: owner.name, value: RenderingEngineID.chromium.rawValue)
        try await wait("active profile engine updated") { model.activeProfile?.preferredEngine == .chromium }
        guard model.session(for: dashboard)?.sessionID == session, model.selectedTabID == tab else {
            throw Failure("Default engine change replaced an existing tab")
        }
        for cancel in [true, false] {
            try await action("プロフィールを追加")
            try await wait("blank aligned profile editor") {
                try await settings.evaluateJavaScript("""
                    (() => {
                      const form = document.querySelector('[data-profile-row=editor]');
                      const saved = document.querySelector('[data-profile-row=entry] button:disabled')?.closest('[data-profile-row]');
                      if (!form || !saved || form.querySelector('input').value || !form.querySelector('[type=submit]').disabled) return false;
                      const columns = row => [...row.querySelectorAll('[data-part=controls] > *')].map(c => c.getBoundingClientRect().left);
                      return form.querySelector('select').value === saved.querySelector('select').value &&
                        columns(form).every((left,i) => Math.abs(left - columns(saved)[i]) < 1);
                    })()
                    """) as? Bool == true
            }
            if cancel {
                try await action("取消")
                try await wait("profile draft canceled") {
                    try await settings.evaluateJavaScript("!!document.querySelector('[data-profile-row=add]')") as? Bool == true
                }
                guard Set(model.profiles.map(\.id)) == before else { throw Failure("Cancellation created a profile") }
            }
        }
        try await action("確定", fields: [owner.name, RenderingEngineID.chromium.rawValue])
        try await wait("new profile appended in place") {
            try await settings.evaluateJavaScript("!!document.querySelector('[data-profile-row=add]')") as? Bool == true &&
                model.profiles.count == before.count + 1
        }
        guard let added = model.profiles.last, !before.contains(added.id), added.preferredEngine == .chromium,
              model.activeProfileID == owner.id, model.selectedTabID == tab, model.settingsPage == .profiles,
              !model.snapshot.tabs.contains(where: { $0.profileID == added.id }) else {
            throw Failure("Profile creation switched the active tab or ignored the engine")
        }
        let label = added.displayName(in: model.profiles)
        try await action("プロフィール名を変更", row: label, value: "読書")
        try await wait("only the selected duplicate renamed") {
            model.profiles.contains { $0.id == added.id && $0.name == "読書" && $0.preferredEngine == .chromium } &&
                model.activeProfile?.name == owner.name && model.selectedTabID == tab
        }
        try await action("プロフィール名を変更", row: "読書", value: added.name)
        try await action("閲覧エンジン", row: label, value: RenderingEngineID.webkit.rawValue)
        try await wait("inactive profile engine updated") {
            model.profiles.first(where: { $0.id == added.id })?.preferredEngine == .webkit
        }
        guard model.activeProfileID == owner.id, model.selectedTabID == tab else { throw Failure("Engine change activated a profile") }
        try await action("開く", row: label)
        try await wait("saved engine used on first open") {
            model.activeProfileID == added.id && model.selectedTab?.engineID == .webkit && model.selectedTab?.loadingState == .complete
        }
    }

    static func verifyProfileDeletion(_ model: BrowserAppModel, window: NSWindow) async throws {
        // Keep the original profile and its tabs to detect accidental automatic switching.
        guard let survivor = model.profiles.first(where: { !$0.isEphemeral }) else {
            throw Failure("Missing original profile")
        }
        await model.createProfile(name: "Duplicate", engineID: .webkit)
        try await wait("background profile dashboard") {
            model.activeProfile?.name == "Duplicate" && model.selectedTab?.loadingState == .complete
        }
        guard let other = model.activeProfile else { throw Failure("Missing second profile") }
        try await verifyProfileEditor(model, window: window, owner: other)
        await model.openSettingsTab(page: .profiles)
        let settings = try await view("settings", window)
        guard let active = model.activeProfile, active.name == other.name, active.id != other.id,
              let selected = model.selectedTabID else { throw Failure("Missing deletion test profiles") }
        func descendants(_ root: NSView) -> [NSView] {
            [root] + root.subviews.flatMap { descendants($0) }
        }
        func remove(_ candidate: BrowserProfile, cancel: Bool = false) async throws {
            let label = candidate.displayName(in: model.profiles.filter { !$0.isEphemeral })
            try await wait("profile row with open and delete buttons") {
                try await settings.callAsyncJavaScript("""
                    const invoke = window.__TAURI__.core.invoke;
                    const {epoch, data} = await invoke('present');
                    const prefs = data.preferences;
                    const group = prefs.groups.find(g => g.id === 'profiles');
                    const rows = document.querySelectorAll('[data-group=profiles] [data-part=row]');
                    if (!group || rows.length !== group.items.length) return false;
                    const index = group.items.findIndex(r => r.title === label);
                    const buttons = rows[index]?.querySelectorAll('[data-part=controls] button');
                    if (buttons?.length !== 2 || buttons[0].innerText !== '開く' || buttons[1].innerText !== '削除' ||
                        buttons[1].getAttribute('aria-haspopup') !== 'dialog' ||
                        buttons[0].getBoundingClientRect().right > buttons[1].getBoundingClientRect().left) return false;
                    const action = {kind:'setting', epoch, revision:prefs.revision, id:group.items[index].controls.find(c => c.kind === 'secure').id};
                    await invoke('settings_action',{action});
                    return true;
                    """, arguments: ["label": label], in: nil, contentWorld: .page) as? Bool == true
            }
            try await wait("profile deletion sheet") { window.attachedSheet != nil }
            defer {
                if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
            }
            guard let content = window.attachedSheet?.contentView else { throw Failure("Missing deletion sheet") }
            let elements = descendants(content)
            let buttons = elements.compactMap { $0 as? NSButton }
            let text = elements.compactMap { ($0 as? NSTextField)?.stringValue }.joined()
            guard text.contains(label), text.contains("閲覧データ"),
                  text.contains("プロフィール選択画面") == (candidate.id == active.id),
                  let remove = buttons.first(where: { $0.title == "削除" && $0.hasDestructiveAction }),
                  let dismiss = buttons.first(where: { $0.title == "キャンセル" }),
                  model.profiles.contains(where: { $0.id == candidate.id }) else {
                throw Failure("Missing target or warning on the deletion sheet")
            }
            (cancel ? dismiss : remove).performClick(nil)
            try await wait("profile deletion sheet dismissed") {
                window.attachedSheet == nil && model.profiles.contains(where: { $0.id == candidate.id }) == cancel
            }
        }
        try await remove(other, cancel: true)
        try await remove(other)
        guard model.activeProfileID == active.id, model.selectedTabID == selected,
              model.settingsNavigation.page == .profiles, !model.showProfileChooser else {
            throw Failure("Removing another profile changed the active window")
        }
        try await remove(active)
        try await wait("profile chooser after deleting the active profile") {
            guard let parent = window.contentView,
                  let host = parent.subviews.first(where: { $0 is NSHostingView<AnyView> }) else { return false }
            return model.showProfileChooser && model.activeProfileID == nil && model.selectedTabID == nil &&
                model.settingsTabs[selected] == nil && model.profiles.contains(where: { $0.id == survivor.id }) &&
                window.attachedSheet == nil && !host.isHidden && host.frame.width == parent.bounds.width &&
                parent.subviews.compactMap { $0 as? WKWebView }.allSatisfy { $0.isHidden }
        }
        try await model.activateProfile(survivor.id, offerIfUnavailable: true)
        try await wait("selected profile opens from the chooser") {
            model.activeProfileID == survivor.id && !model.showProfileChooser &&
                model.selectedTab?.profileID == survivor.id && model.selectedTab?.loadingState == .complete &&
                window.attachedSheet == nil
        }
    }

    static func sessionIsUnstyled(_ model: BrowserAppModel, id: TabID) async throws -> Bool {
        try await model.evaluate(tabID: id, source:
            "getComputedStyle(document.documentElement).getPropertyValue('--surface')") == .string("")
    }
}

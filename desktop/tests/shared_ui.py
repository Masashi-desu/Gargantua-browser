"""Exercise Tauri, native X11 children and the design CLI in linux-session.sh."""
from __future__ import annotations

import http.server
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import threading
import time

from smoke import (Site, children, enter, key, navigate, rows, run_another,
                   sandboxed_renderer, wait_for, windows, xdo)


class FullscreenSite(Site):
    def do_GET(self):
        if self.path != "/fullscreen":
            return super().do_GET()
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.end_headers()
        self.wfile.write(b"""<!doctype html><title>test-site</title>
          <button style="width:100%;height:70vh">Enter fullscreen</button>
          <script>
          document.querySelector("button").onclick = () => document.documentElement.requestFullscreen();
          document.addEventListener("fullscreenchange", () => {
            document.title = document.fullscreenElement ? "test-site-fullscreen" : "test-site-restored";
          });
          </script>""")


def exercise(executable: Path, home: Path, url: str):
    env = dict(os.environ, GARGANTUA_HOME=str(home))
    env.pop("GARGANTUA_UI", None)
    app = subprocess.Popen([executable], env=env)
    try:
        profile = wait_for("profile", lambda: rows(home, "profiles"), 40)[0]["id"]
        wait_for("UI storage", lambda: (home / "Designs" / profile / ".gargantua-profile").is_file(), 40)
        wait_for("initial tab", lambda: rows(home, "tabs"))
        run_another(str(executable), home, "--profile", profile, url)
        window = wait_for("Tauri window", lambda: next((w for w, t in windows().items() if "test-site" in t), None))
        xdo("windowactivate", "--sync", window)
        host, = children(app.pid)
        wait_for("sandboxed Chromium renderer", lambda: sandboxed_renderer(host))
        geometry = dict(line.split("=") for line in xdo("getwindowgeometry", "--shell", window).splitlines())
        width = int(geometry["WIDTH"])
        height = int(geometry["HEIGHT"])

        def order():
            return rows(home, "windows")[0]["tabIDs"]

        def design(*args):
            return json.loads(subprocess.check_output(
                [executable.with_name("gargantua-design"), "--profile", profile, *args], env=env, timeout=10))

        def native_rect(left, width=width, height=height):
            # The CEF parent and the embedded browser must have equal bounds.
            tree = subprocess.check_output(["xwininfo", "-id", window, "-tree"], text=True)
            matches = re.finditer(rf"({width - left}x(\d+))\+{left}\+(\d+)\s", tree)
            return max((int(m[3]) for m in matches if int(m[2]) + int(m[3]) == height
                        and m[1] + "+0+0 " in tree), default=None)

        def confirm(title):
            dialog = wait_for(title, lambda: xdo("search", "--onlyvisible", "--name", title, check=False))
            xdo("windowfocus", "--sync", dialog)
            # Cancel is the safe initial choice.
            key("Tab")
            key("Return")

        # A 48px shared toolbar above a responsive 18vw collection, without
        # any separate GTK menu or title row. Check native bounds, not CSS.
        sidebar = round(max(176, min(width * .18, 248)))
        wait_for("default vertical layout", lambda: native_rect(sidebar) == 48)
        def dimensions():
            return dict(line.split("=") for line in xdo("getwindowgeometry", "--shell", window).splitlines())

        def drag(x, y, dx, dy):
            xdo("mousemove", "--window", window, str(x), str(y), "mousedown", "1", "sleep", "0.2",
                "mousemove_relative", "--", str(dx), str(dy), "sleep", "0.16", "mouseup", "1")

        # The WM must receive resize events even over the X11/CEF child.
        drag(width - 2, height - 2, 28, 16)
        wait_for("resize over Chromium", lambda: int(dimensions()["WIDTH"]) > width
                 and int(dimensions()["HEIGHT"]) > height)
        xdo("windowsize", window, str(width), str(height))
        wait_for("size after resize", lambda: native_rect(sidebar) == 48)
        drag(width - 190, 24, -28, -18)
        wait_for("move from blank toolbar", lambda: dimensions()["X"] != geometry["X"])
        xdo("windowmove", window, geometry["X"], geometry["Y"])
        original = order()
        assert len(original) == 2
        # Arrow keys move focus within the shared tab list. Enter selects
        # the focused tab without reordering it or losing keyboard focus.
        xdo("mousemove", "--window", window, "62", "115", "click", "1")
        for arrow, target, title in (("Up", original[0], "新しいタブ"), ("Down", original[1], "test-site")):
            key(arrow)
            key("Return")
            wait_for("keyboard tab selection " + arrow, lambda:
                     rows(home, "windows")[0]["selectedTabID"] == target and title in windows().get(window, ""))
        assert order() == original
        # Check the native child and the top-level window, not just the
        # page's fullscreen flag. Escape must restore the original layout.
        display = tuple(map(int, xdo("getdisplaygeometry").split()))
        xdo("mousemove", "--window", window, str(width - 65), "24", "click", "1")
        wait_for("maximize", lambda: native_rect(round(display[0] * .18), *display) == 48)
        xdo("mousemove", "--window", window, str(display[0] - 65), "24", "click", "1")
        wait_for("restore", lambda: native_rect(sidebar) == 48)
        xdo("mousemove", "--window", window, "420", "320", "click", "1")
        wait_for("page fullscreen", lambda: "test-site-fullscreen" in windows().get(window, ""))
        wait_for("fullscreen child", lambda: native_rect(0, *display) == 0)
        key("Escape")
        wait_for("leave page fullscreen", lambda: "test-site-restored" in windows().get(window, ""))
        wait_for("restored child", lambda: native_rect(sidebar) == 48)
        xdo("windowsize", window, "722", "490")
        wait_for("narrow window", lambda: native_rect(176, 722, 490) == 48)
        xdo("windowsize", window, str(width), str(height))
        wait_for("initial size", lambda: native_rect(sidebar) == 48)

        def click_control(x, y):
            xdo("mousemove", "--window", window, str(x), str(y), "click", "1",
                "mousemove", "--window", window, "85", "490")

        # A collapsed collection returns the space to the live CEF child.
        click_control(26, 24)
        wait_for("hide collection", lambda: native_rect(0) == 48)
        click_control(26, 24)
        wait_for("restore collection", lambda: native_rect(sidebar) == 48)
        assert order() == original

        # Selecting a target alone must not open a dialog or create a tab.
        click_control(sidebar - 58, 156)
        time.sleep(0.3)
        assert not xdo("search", "--onlyvisible", "--name", "フォルダを開く", check=False)
        def picker():
            click_control(40, 156)
            dialog = wait_for("folder chooser", lambda: xdo(
                "search", "--onlyvisible", "--name", "フォルダを開く", check=False))
            xdo("windowfocus", "--sync", dialog)

        time.sleep(0.3)
        picker()
        key("Escape")
        wait_for("cancel folder chooser", lambda: not xdo(
            "search", "--onlyvisible", "--name", "フォルダを開く", check=False))
        assert order() == original
        folder = home / "DirectoryProbe"
        folder.mkdir()
        (folder / "<b>file.txt").write_text("text")
        picker()
        time.sleep(0.3)
        key("ctrl+l")
        xdo("type", "--delay", "10", str(folder))
        time.sleep(0.4)
        key("Return")
        wait_for("new folder tab", lambda: folder.name in windows().get(window, ""))
        assert len(order()) == 3 and order()[:2] == original
        assert str(folder) not in json.dumps(rows(home, "tabs"))
        key("ctrl+w")
        wait_for("close only folder tab", lambda: order() == original and "test-site" in windows().get(window, ""))
        time.sleep(0.25)
        click_control(sidebar - 26, 156)
        time.sleep(0.25)
        assert "test-site" in windows().get(window, "")
        click_control(40, 156)
        wait_for("settings tab", lambda: "設定" in windows().get(window, ""))
        mode = home / "Designs" / profile / "appearance"
        assert not mode.exists()
        time.sleep(0.6)
        # Reading the native editor on the isolated X server verifies both
        # the unsubmitted draft and the trusted location when editing ends.
        clipboard = ["xclip", "-selection", "clipboard"]

        def check_address(expected):
            key("ctrl+l")
            key("ctrl+c")
            wait_for("native address", lambda: subprocess.run(
                [*clipboard, "-out"], capture_output=True, text=True, timeout=2).stdout == expected)

        key("ctrl+l")
        xdo("type", "--delay", "5", "gargantua://settings/profile")
        check_address("gargantua://settings/profile")
        click_control(sidebar + 12, 90)
        check_address("gargantua://settings")
        overview = windows()[window]
        click_control(707, 263)
        wait_for("design settings", lambda: windows().get(window) == overview + " · デザイン")
        time.sleep(0.35)
        for x, name in [(690, "dark"), (946, "light"), (441, "system"), (690, "dark")]:
            click_control(x, 344)
            wait_for("save " + name, lambda: mode.exists() and mode.read_text().strip() == name)
        assert design("get")["revision"]["current"] == "default"
        click_control(378, 105)
        wait_for("return from design", lambda: windows().get(window) == overview)

        # Stay in one settings tab, including the provider editor.
        # A new embedded CEF child must not be created for any detail.
        def child_windows():
            tree = subprocess.check_output(["xwininfo", "-id", window, "-tree"], text=True)
            return re.findall(r"^\s+(0x[0-9a-f]+) \(has no name\):", tree, re.M)

        visits = rows(home, "history")
        with_settings = order()
        assert with_settings[:-1] == original
        time.sleep(0.35)
        children_at_overview = child_windows()
        assert children_at_overview
        # Selecting a scope filters the single column without changing the URL.
        click_control(1031, 105)  # Global
        check_address("gargantua://settings")
        click_control(707, 434)
        wait_for("file settings", lambda: windows().get(window) == overview + " · ローカルファイル")
        time.sleep(0.4)
        hidden = home / "ShowHiddenFiles"
        click_control(1045, 334)
        wait_for("enable hidden files", lambda: hidden.exists() and hidden.read_bytes() == b"1")
        time.sleep(0.3)
        click_control(1045, 334)
        wait_for("disable hidden files", lambda: hidden.read_bytes() == b"0")
        click_control(378, 105)
        wait_for("return from file settings", lambda: windows().get(window) == overview)
        time.sleep(0.25)
        # Returning from files keeps Global selected. Exercise both segments
        # and finish on routing to test forward navigation below.
        for y, title in [
            (206, "プロフィールの管理"), (548, "クラウド同期"), (609, "エージェントハーネス"),
            (206, "プロフィール"), (381, "閲覧エンジン"),
            (495, "ブックマーク"), (556, "お気に入り"), (617, "履歴"),
            (678, "ダウンロード"), (320, "URL の振り分け")
        ]:
            if title == "プロフィール":
                click_control(918, 105)
            if title == "URL の振り分け":
                click_control(1031, 105)
            click_control(707, y)
            wait_for(title, lambda: windows().get(window) == overview + " · " + title)
            time.sleep(0.7 if title == "エージェントハーネス" else 0.35)
            assert list(windows()) == [window] and order() == with_settings
            assert child_windows() == children_at_overview
            if title == "クラウド同期":
                click_control(400, 456)
                wait_for("sync categories", lambda: "同期する項目" in windows().get(window, ""))
                key("alt+Left")
                wait_for("back to sync", lambda: windows().get(window) == overview + " · " + title)
                time.sleep(0.35)
            click_control(378, 105)
            wait_for("back to settings overview", lambda: windows().get(window) == overview)
            time.sleep(0.2)
        key("alt+Right")
        wait_for("settings forward", lambda: "URL の振り分け" in windows().get(window, ""))
        key("ctrl+2")
        wait_for("original page", lambda: "test-site" in windows().get(window, ""))
        key("ctrl+3")
        wait_for("resume settings page", lambda: "URL の振り分け" in windows().get(window, ""))
        navigate("gargantua://settings/bookmarks")
        wait_for("direct settings URL", lambda: "ブックマーク" in windows().get(window, ""))
        key("alt+Left")
        wait_for("back within settings", lambda: "URL の振り分け" in windows().get(window, ""))
        key("ctrl+w")
        wait_for("close settings", lambda: "test-site" in windows().get(window, ""))
        # Reopen directly into another section after closing the settings tab.
        key("ctrl+h")
        wait_for("fresh activity", lambda: windows().get(window) == overview + " · 履歴")
        assert order()[:-1] == original
        key("ctrl+j")
        wait_for("downloads shortcut", lambda: windows().get(window) == overview + " · ダウンロード")
        key("alt+Left")
        wait_for("back to history", lambda: windows().get(window) == overview + " · 履歴")
        key("ctrl+w")
        wait_for("close fresh activity", lambda: "test-site" in windows().get(window, ""))
        key("ctrl+comma")
        wait_for("fresh settings", lambda: windows().get(window) == overview)
        key("alt+Right")
        time.sleep(0.3)
        with_settings = order()
        assert windows() == {window: overview} and with_settings[:-1] == original and rows(home, "history") == visits
        draft = design("draft")
        files = Path(draft["directory"])
        with (files / "shell/style.css").open("a") as f:
            f.write("""
.workspace {
  grid-template-areas: "tabs navigation" "tabs content";
  grid-template-columns: 210px minmax(0, 1fr);
  grid-template-rows: 48px minmax(0, 1fr);
}
.collection, [data-ui="tabCollection"] { flex-direction: column; align-items: stretch; }
[data-ui="tabCollection"] { flex-direction: column-reverse; }
.collection { --header-height: 0px; padding: 10px; }
.tabTools { min-width: max-content; }
""")
        for view in ("agent", "directory", "settings"):
            with (files / view / "style.css").open("a") as f:
                f.write("\nmain.workspace { border: 4px solid #ee6375; }\n")
        layout = files / "settings/layout.html"
        layout.write_text(layout.read_text().replace(
            '<nav data-ui="pageNavigation"></nav>',
            '<nav class="customized" data-ui="pageNavigation"></nav>'))
        with (files / "settings/style.css").open("a") as f:
            f.write('\n[data-page="bookmarks"] .customized { flex-direction: row-reverse; }\n')
        preview = design("preview", draft["revision"]["id"])
        assert design("apply", preview["token"])["status"] == "awaitingUserConfirmation"
        wait_for("pending design", lambda: "適用待ち" in windows().get(window, ""))
        assert design("get")["revision"]["current"] == "default"
        key("ctrl+alt+p")
        wait_for("preview", lambda: "デザインの確認" in windows().get(window, ""))
        # Wait for the sample WebKitGTK process to measure the preview.
        def click_apply():
            xdo("mousemove", "--window", window, str(width - 214), "30", "click", "1")
            time.sleep(0.45)
            return xdo("search", "--onlyvisible", "--name", "デザインを適用", check=False)

        wait_for("review ready", click_apply)
        confirm("デザインを適用")
        wait_for("activated", lambda: design("get")["revision"]["current"] == preview["hash"])
        def select_web():
            xdo("mousemove", "--window", window, "69", "72", "click", "1")
            time.sleep(0.25)
            return "test-site" in windows().get(window, "")
        wait_for("select web tab in moved collection", select_web)
        wait_for("vertical layout", lambda: native_rect(210) == 48)
        # Settings is visually first. Drag the second row past the lower
        # edge of the first browser tab in this reversed collection.
        xdo("mousemove", "--window", window, "62", "72", "mousedown", "1",
            "mousemove", "--window", window, "61", "84", "sleep", "0.12",
            "mousemove", "--window", window, "63", "116", "sleep", "0.12", "mouseup", "1")
        wait_for("reversed drag reorder", lambda: order() == original[::-1] + with_settings[-1:])
        assert rows(home, "windows")[0]["selectedTabID"] == original[1]
        # Click into the embedded browser first. Its native key events do
        # not necessarily pass through the GTK menu's accelerator group.
        xdo("mousemove", "--window", window, "550", str(height - 70), "click", "1")
        key("ctrl+comma")
        wait_for("settings tab", lambda: "設定" in windows().get(window, ""))
        # The revised HTML and CSS put the back button on the other side.
        navigate("gargantua://settings/bookmarks")
        wait_for("custom settings", lambda: "ブックマーク" in windows().get(window, ""))
        time.sleep(0.4)
        click_control(1034, 105)
        wait_for("custom back button", lambda: windows().get(window) == overview)
        navigate("gargantua://settings/files")
        wait_for("custom file settings", lambda: "ローカルファイル" in windows().get(window, ""))
        time.sleep(0.4)
        click_control(1037, 338)
        prompt = "この操作を実行しますか？"
        wait_for("protected setting", lambda: xdo("search", "--onlyvisible", "--name", prompt, check=False))
        key("Escape")
        time.sleep(0.3)
        assert hidden.read_bytes() == b"0"
        for expected in (b"1", b"0"):
            click_control(1037, 338)
            confirm(prompt)
            wait_for("confirmed setting", lambda: hidden.read_bytes() == expected)
            time.sleep(0.3)
        # The two settings tabs navigate independently. Close only the new one.
        assert len(order()) == 4
        key("ctrl+3")
        wait_for("retained settings overview", lambda: windows().get(window) == overview)
        key("ctrl+4")
        wait_for("retained file settings", lambda: "ローカルファイル" in windows().get(window, ""))
        key("ctrl+w")
        wait_for("close one settings tab", lambda: len(order()) == 3)
        # This layout spans both rows, with three tabs above the actions.
        time.sleep(0.3)
        click_control(124, 147)
        click_control(35, 147)
        wait_for("agent button", lambda: "エージェント" in windows().get(window, ""))
        agent_tabs = order()
        key("ctrl+comma")
        wait_for("another settings tab", lambda: "設定" in windows().get(window, ""))
        key("ctrl+shift+j")
        wait_for("another agent tab", lambda: "エージェント" in windows().get(window, ""))
        both = order()
        assert len(both) == len(agent_tabs) + 2 and both[:-2] == agent_tabs
        navigate(url)
        wait_for("agent to web", lambda: "test-site" in windows().get(window, ""))
        assert order() == both and rows(home, "windows")[0]["selectedTabID"] == both[-1]
        key("ctrl+4")
        wait_for("first agent still open", lambda: "エージェント" in windows().get(window, ""))
        key("ctrl+6")
        wait_for("return to web", lambda: "test-site" in windows().get(window, ""))
        navigate(str(folder))
        wait_for("directory tab", lambda: folder.name in windows().get(window, ""))
        # The application owns the context menu. Its Copy action resolves
        # a host-provided ID and writes only to this isolated Xvfb clipboard.
        subprocess.run([*clipboard, "-in"], input=b"", check=True)
        time.sleep(0.7)
        xdo("mousemove", "--window", window, "320", str(48 + 163), "click", "3")
        time.sleep(0.35)
        key("End")
        key("Return")

        def copied():
            result = subprocess.run([*clipboard, "-out"], capture_output=True, text=True, timeout=2)
            return result.stdout == str(folder / "<b>file.txt")

        wait_for("literal file path from native menu", copied)
        key("ctrl+alt+r")
        confirm("標準のデザイン")
        wait_for("factory reset", lambda: design("get")["revision"]["current"] == "default")
        assert mode.read_text().strip() == "dark"
        assert (files / "directory/style.css").is_file()

        # A profile action is a settings route. It never opens the legacy host.
        key("ctrl+shift+p")
        wait_for("profile management", lambda: "プロフィールの管理" in windows().get(window, ""))
        check_address("gargantua://settings/profiles")
        assert list(windows()) == [window]
        key("ctrl+w")
        time.sleep(0.4)
        before_link = order()
        external = url.rsplit("/", 1)[0] + "/external"
        run_another(str(executable), home, external)
        # GTK also maps short-lived windows named "gargantua-host" for
        # native menus. A legacy browser window would have a page title.
        def routing_menu():
            return any(name == "gargantua-host" for name in windows().values())

        wait_for("profile menu", routing_menu)
        assert order() == before_link
        # Dismiss the automatic native menu, then reopen the same pending
        # one-use request from the Tauri browser menu.
        key("Escape")
        wait_for("dismissed profile menu", lambda: list(windows()) == [window])
        key("ctrl+shift+o")
        wait_for("reopened profile menu", routing_menu)
        xdo("key", "--delay", "120", "Down", "Return")
        wait_for("one approved external tab", lambda: len(order()) == len(before_link) + 1 and
                 any(row.get("url") == external for row in rows(home, "tabs")))
        assert list(windows()) == [window]
        key("ctrl+w")
        wait_for("close external tab", lambda: order() == before_link)

        # Private browsing gets only the local file preference in Tauri.
        persistent = list((home / "Designs").iterdir())
        key("ctrl+shift+n")
        private = wait_for("private window", lambda: next((w for w, title in windows().items()
                           if w != window and "プライベート" in title), None))
        xdo("windowactivate", "--sync", private)
        time.sleep(0.5)
        key("ctrl+comma")
        time.sleep(0.8)
        # The window title is intentionally constant throughout private browsing.
        xdo("mousemove", "--window", private, "357", "285", "click", "1")
        wait_for("private local preference", lambda: hidden.read_bytes() == b"1")
        time.sleep(0.25)
        xdo("mousemove", "--window", private, "357", "285", "click", "1")
        wait_for("restore local preference", lambda: hidden.read_bytes() == b"0")
        xdo("mousemove", "--window", private, "390", "104", "click", "1")
        time.sleep(0.3)
        key("ctrl+w")
        wait_for("close private", lambda: private not in windows() and len(children(app.pid)) == 1)
        assert list((home / "Designs").iterdir()) == persistent
        xdo("windowactivate", "--sync", window)

        # The shortcut must focus the inline editor and save without switching.
        key("ctrl+l")
        key("ctrl+n")
        wait_for("profile editor", lambda: "プロフィールの管理" in windows().get(window, ""))
        time.sleep(0.5)
        profile_name = url.removeprefix("http://")
        enter(profile_name)
        wait_for("added profile", lambda: any(p["name"] == profile_name for p in rows(home, "profiles")))
        check_address("gargantua://settings/profiles")
        assert list(windows()) == [window] and children(app.pid) == {host}

        xdo("mousemove", "--window", window, str(width - 110), "24", "click", "1")
        wait_for("minimize", lambda: window not in windows())
        xdo("windowmap", window, "windowactivate", "--sync", window)
        wait_for("restored window", lambda: window in windows())
        xdo("mousemove", "--window", window, str(width - 22), "24", "click", "1")
        assert app.wait(timeout=22) == 0
    finally:
        if app.poll() is None:
            app.terminate()
            app.wait(timeout=10)


def exercise_models(executable: Path, user: Path):
    # The fixture fails a "switch" turn unless it receives exactly the
    # selected model, and emits the approval request only after that check.
    fixture = Path(__file__).resolve().with_name("harness_fixture.py")
    assert os.access(fixture, os.X_OK)
    (user / ".test-harness").touch()
    (user / ".test-ui-pages").touch()
    (user / "Projects").mkdir()
    events = user / ".test-events"
    home = user / "Gargantua"
    env = dict(os.environ, HOME=str(user), GARGANTUA_HOME=str(home), GARGANTUA_CODEX=str(fixture))
    env.pop("GARGANTUA_UI", None)
    env.pop("CODEX_HOME", None)
    app = subprocess.Popen([executable], env=env)
    try:
        window = wait_for("isolated harness", lambda: next((w for w, title in windows().items()
                          if "新しいタブ" in title), None), 40)
        xdo("windowactivate", "--sync", window)

        def click(x, y):
            xdo("mousemove", "--window", window, str(x), str(y), "click", "1")

        def saw_event(method):
            return events.is_file() and method in events.read_text().splitlines()

        navigate("gargantua://settings/providers")
        wait_for("provider settings", lambda: "エージェントハーネス" in windows().get(window, ""))
        time.sleep(0.75)
        click(1045, 410)
        dialog = wait_for("enable fixture", lambda: xdo(
            "search", "--onlyvisible", "--name", "^Gargantua$", check=False))
        assert not events.exists()
        xdo("windowfocus", "--sync", dialog)
        key("Tab")
        key("Return")
        wait_for("model catalog", lambda: saw_event("model/list"))
        time.sleep(0.6)
        assert len(rows(home, "tabs")) == 1 and not saw_event("thread/list")
        click(400, 515)
        time.sleep(0.4)
        xdo("mousemove", "--window", window, "704", "509",
            "click", "--repeat", "20", "--delay", "45", "5")
        time.sleep(0.45)
        click(808, 462)
        xdo("type", "--delay", "18", "other")
        key("Return")
        time.sleep(0.45)
        # The filtered form is now closer to the bottom of the list.
        click(826, 596)
        key("ctrl+a")
        key("ctrl+c")
        wait_for("filtered model", lambda: subprocess.run(
            ["xclip", "-selection", "clipboard", "-out"], capture_output=True, text=True,
            timeout=2).stdout == "other")
        key("ctrl+shift+j")
        wait_for("load fixture project", lambda: saw_event("thread/list"))
        time.sleep(0.7)
        click(284, 293)
        wait_for("earlier conversations", lambda: saw_event("older-conversations"))
        # Leave an unsent draft with the same text as a past user message.
        # Reading history must not look like a successful send.
        time.sleep(0.4)
        click(293, 171)
        time.sleep(0.35)
        click(607, 723)
        xdo("type", "--delay", "17", "prior")
        click(293, 211)
        wait_for("selected conversation", lambda: saw_event("thread/turns/list"))
        time.sleep(0.35)
        click(545, 152)
        wait_for("earlier messages", lambda: saw_event("older-messages"))
        time.sleep(0.35)
        click(293, 171)
        time.sleep(0.35)
        click(927, 667)
        key("End")
        key("Return")
        time.sleep(0.3)
        click(607, 723)
        key("ctrl+a")
        key("ctrl+c")
        wait_for("unsent draft", lambda: subprocess.run(
            ["xclip", "-selection", "clipboard", "-out"], capture_output=True, text=True,
            timeout=2).stdout == "prior")
        xdo("type", "--delay", "17", "switch")
        key("ctrl+Return")
        wait_for("test turn", lambda: saw_event("turn/start"))
        time.sleep(0.75)
        # Opening settings and asking to see a pending approval are distinct actions.
        click(1010, 78)
        wait_for("protected approval", lambda: xdo(
            "search", "--onlyvisible", "--name", "^Gargantua$", check=False))
        key("Escape")
        wait_for("declined fixture", lambda: saw_event("decline"))
        assert not saw_event("accept")
        xdo("windowactivate", "--sync", window)
        click(1178, 24)
        assert app.wait(timeout=22) == 0
    finally:
        if app.poll() is None:
            app.terminate()
            app.wait(timeout=10)


def run(executable: Path):
    if not os.environ.get("GARGANTUA_TEST_DISPLAY") or windows():
        raise RuntimeError("Use the isolated linux-session.sh wrapper.")
    manager = subprocess.Popen(["openbox"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        with tempfile.TemporaryDirectory() as path, http.server.ThreadingHTTPServer(("127.0.0.1", 0), FullscreenSite) as site:
            threading.Thread(target=site.serve_forever, daemon=True).start()
            try:
                exercise(executable, Path(path), f"http://127.0.0.1:{site.server_port}/fullscreen")
            finally:
                site.shutdown()
        with tempfile.TemporaryDirectory() as user:
            exercise_models(executable, Path(user))
    finally:
        manager.terminate()
        manager.wait(timeout=5)
    print("PASS Tauri, frame controls, native resize over CEF, folder picker, color modes, "
          "editable settings pages, private files, scoped models, approvals, external links, design review, reversed tab order and reset")


if __name__ == "__main__":
    run(Path(sys.argv[1]).resolve())

"""Launch the packaged browser against a disposable loopback-only test origin."""
from __future__ import annotations

import contextlib
import http.server
import json
import os
from pathlib import Path
import signal
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time

IS_WINDOWS = sys.platform == "win32"


class Site(http.server.BaseHTTPRequestHandler):
    posted = 0
    replayed = 0
    local_requests = 0

    def do_POST(self) -> None:
        if self.path != "/posted":
            self.send_error(400)
            return
        Site.posted += 1
        self.rfile.read(int(self.headers["Content-Length"]))
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.end_headers()
        self.wfile.write(b"<!doctype html><title>post-result</title><p>Recorded</p>")

    def do_GET(self) -> None:
        if self.path == "/from-local-file":
            Site.local_requests += 1
        if self.path == "/favicon.ico":
            self.send_error(404)
            return
        title = "cookie-present" if "separate=yes" in self.headers.get("Cookie", "") else "cookie-empty"
        if self.path == "/write":
            title = "test-site"
        body = f'<!doctype html><title>{title}</title><h1>{title}</h1><a href="/read">read</a>'.encode()
        if self.path == "/form":
            body = (b'<!doctype html><form method="post" action="/posted">'
                    b'<input type="hidden" name="token" value="form-test"></form>'
                    b'<script>document.forms[0].submit()</script>')
        if self.path == "/posted":
            Site.replayed += 1
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        if self.path == "/write":
            self.send_header("Set-Cookie", "separate=yes; Path=/; Max-Age=3600; SameSite=Lax")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_args) -> None:
        pass


def wait_for(name, condition, timeout=20):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        value = condition()
        if value:
            return value
        time.sleep(0.08)
    if not IS_WINDOWS and os.environ.get("GARGANTUA_TEST_DISPLAY"):
        print("Browser windows:", windows(), file=sys.stderr)
    raise AssertionError("timed out: " + name)


def rows(home: Path, table: str):
    path = home / "Browser.sqlite3"
    if not path.is_file():
        return []
    with contextlib.closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=2)) as db:
        if not db.execute("SELECT 1 FROM sqlite_schema WHERE name=?", (table,)).fetchone():
            return []
        return [json.loads(record[0]) for record in db.execute("SELECT payload FROM " + table)]


def xdo(*args, check=True):
    return subprocess.run(["xdotool", *args], check=check, capture_output=True, text=True).stdout.strip()


def windows():
    ids = xdo("search", "--onlyvisible", "--name", "Gargantua", check=False).splitlines()
    return {window: xdo("getwindowname", window, check=False) for window in ids}


def focus(title):
    window = wait_for(title, lambda: next((w for w, name in windows().items() if title in name), None))
    xdo("windowfocus", "--sync", window)
    return window


def key(shortcut):
    xdo("key", "--clearmodifiers", shortcut)


def enter(text):
    xdo("type", "--delay", "5", text)
    key("Return")


def navigate(url):
    key("ctrl+l")
    enter(url)


def children(parent: int):
    path = Path(f"/proc/{parent}/task/{parent}/children")
    return {int(pid) for pid in path.read_text().split()}


def sandboxed_renderer(host: int) -> bool:
    """Verify the kernel view of a live descendant, not just requested CEF flags."""
    pending, seen = [host], set()
    while pending:
        pid = pending.pop()
        if pid in seen:
            continue
        seen.add(pid)
        proc = Path(f"/proc/{pid}")
        try:
            # A Chromium zygote can rewrite argv into a single process title.
            args = (proc / "cmdline").read_bytes().replace(b"\0", b" ").split()
            if b"--type=renderer" in args:
                if b"--no-sandbox" in args or b"--disable-seccomp-filter-sandbox" in args:
                    raise AssertionError("Renderer sandbox disabled")
                values = {key: value.strip() for key, _, value in (
                    line.partition(":") for line in (proc / "status").read_text().splitlines()
                )}
                if values.get("NoNewPrivs") == "1" and values.get("Seccomp") == "2":
                    return True
                continue
            for thread in (proc / "task").iterdir():
                try:
                    pending.extend(map(int, (thread / "children").read_text().split()))
                except (FileNotFoundError, ProcessLookupError):
                    continue
        except (FileNotFoundError, ProcessLookupError, PermissionError):
            continue
    return False


def windows_check_own_window(pid: int, home: Path, observed: dict) -> bool:
    # Only used on a dedicated Windows CI runner. No global keys or mouse events.
    import ctypes
    from ctypes import wintypes

    user32 = ctypes.WinDLL("user32", use_last_error=True)
    callback = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
    user32.GetWindowThreadProcessId.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.DWORD)]
    user32.PostMessageW.argtypes = [wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM]
    user32.SendMessageTimeoutW.argtypes = [wintypes.HWND, wintypes.UINT, wintypes.WPARAM,
                                            wintypes.LPARAM, wintypes.UINT, wintypes.UINT,
                                            ctypes.POINTER(ctypes.c_size_t)]
    user32.SendMessageTimeoutW.restype = ctypes.c_ssize_t
    user32.IsWindowVisible.argtypes = [wintypes.HWND]
    user32.GetWindowTextW.argtypes = [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]
    user32.GetParent.argtypes = [wintypes.HWND]
    user32.GetParent.restype = wintypes.HWND
    user32.GetMenu.argtypes = [wintypes.HWND]
    user32.GetMenu.restype = wintypes.HMENU
    user32.GetClassNameW.argtypes = [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]
    user32.GetWindowRect.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.RECT)]
    user32.GetClientRect.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.RECT)]
    user32.ClientToScreen.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.POINT)]
    user32.EnumWindows.argtypes = [callback, wintypes.LPARAM]
    user32.EnumChildWindows.argtypes = [wintypes.HWND, callback, wintypes.LPARAM]
    user32.GetDpiForWindow.argtypes = [wintypes.HWND]
    user32.SetThreadDpiAwarenessContext.argtypes = [wintypes.HANDLE]
    user32.SetThreadDpiAwarenessContext.restype = wintypes.HANDLE

    observed.clear()

    def unified(handle, info):
        # Only direct children of the test window. Browser and settings
        # must occupy the same slot, in the shell's logical coordinates.
        client, origin = wintypes.RECT(), wintypes.POINT()
        info["menu"] = bool(user32.GetMenu(handle))
        if not user32.GetClientRect(handle, ctypes.byref(client)):
            return False
        if not user32.ClientToScreen(handle, ctypes.byref(origin)):
            return False
        scale = user32.GetDpiForWindow(handle) / 96
        if not scale:
            return False
        width, height = client.right / scale, client.bottom / scale
        info.update(size=[width, height], scale=scale, children=[])
        seen = {}

        @callback
        def child(widget, _):
            if user32.GetParent(widget) != handle:
                return True
            name, rect = ctypes.create_unicode_buffer(64), wintypes.RECT()
            user32.GetClassNameW(widget, name, len(name))
            if not user32.GetWindowRect(widget, ctypes.byref(rect)):
                return True
            left, top = (rect.left - origin.x) / scale, (rect.top - origin.y) / scale
            right, bottom = (rect.right - origin.x) / scale, (rect.bottom - origin.y) / scale
            visible = bool(user32.IsWindowVisible(widget))
            info["children"].append([name.value, visible, left, top, right, bottom])
            if not visible:
                return True
            if name.value.upper() == "EDIT" and abs((top + bottom) / 2 - 24) <= 2 and right < width - 172:
                seen["address"] = widget
            role = {"STATIC": "page", "WRY_WEBVIEW": "settings"}.get(name.value.upper())
            if (role and abs(top - 48) <= 2 and abs(right - width) <= 2 and abs(bottom - height) <= 2
                    and abs(left - max(176, min(248, width * .18))) <= 2):
                seen[role] = widget
            return True

        user32.EnumChildWindows(handle, child, 0)
        return seen if not info["menu"] else {}

    children_json = subprocess.check_output(
        ["powershell.exe", "-NoProfile", "-Command",
         f"@(Get-CimInstance Win32_Process -Filter 'ParentProcessId={pid}' | "
         "Where-Object Name -EQ 'gargantua-host.exe' | Select-Object -ExpandProperty ProcessId) "
         "| ConvertTo-Json -Compress"], text=True).strip()
    if not children_json:
        return False
    own = json.loads(children_json)
    own = own if isinstance(own, list) else [own]
    observed.update(hosts=own, windows=[])
    candidates = []

    @callback
    def find_window(handle, _data):
        process_id = wintypes.DWORD()
        user32.GetWindowThreadProcessId(handle, ctypes.byref(process_id))
        label = ctypes.create_unicode_buffer(512)
        if process_id.value in own and user32.IsWindowVisible(handle):
            user32.GetWindowTextW(handle, label, len(label))
            # Keep the last geometry for diagnostics, never the native input's contents.
            info = {"app": "Gargantua" in label.value, "site": "test-site" in label.value}
            observed["windows"].append(info)
            controls = unified(handle, info)
            if controls and controls.keys() == {"address", "page"} and info["site"] and info["app"]:
                candidates.append((handle, controls))
        return True

    previous = user32.SetThreadDpiAwarenessContext(-4)  # Per-monitor v2, as in the host
    try:
        user32.EnumWindows(find_window, 0)
        if not candidates:
            return False
        (window, controls), = candidates
        address = controls["address"]
        saved_tabs = rows(home, "windows")[0]["tabIDs"]
        visits = {row["id"] for row in rows(home, "history")}

        def title():
            label = ctypes.create_unicode_buffer(512)
            user32.GetWindowTextW(window, label, len(label))
            return label.value

        def send_to_address(message, wparam, lparam):
            result = ctypes.c_size_t()
            if not user32.SendMessageTimeoutW(address, message, wparam, lparam, 2, 5000, ctypes.byref(result)):
                raise ctypes.WinError(ctypes.get_last_error())
            return result.value

        def address_matches(value):
            # WM_GETTEXT is marshalled by Windows. Never log the editor's contents.
            buf = ctypes.create_unicode_buffer(512)
            send_to_address(0x000D, len(buf), ctypes.addressof(buf))
            return buf.value == value

        # These messages target only our test's EDIT, even on noninteractive
        # runners. A background refresh must not replace the next input.
        routes = [("", "設定"), ("/bookmarks", "設定 · ブックマーク"),
                  ("/providers", "設定 · エージェントハーネス"),
                  ("/profile", "設定 · プロフィール"), ("/profiles", "設定 · プロフィールの管理"),
                  ("/browser", "設定 · 閲覧エンジン"),
                  ("/design", "設定 · デザイン"), ("/files", "設定 · ローカルファイル")]
        settings = None

        def settings_ready():
            info = observed["current"] = {}
            current = unified(window, info)
            label = title()
            info["title_matches"] = label.endswith(" — " + expected)
            info["address_matches"] = address_matches(value.value)
            return (info["title_matches"] and info["address_matches"] and current
                    and current.keys() == {"address", "settings"} and current["address"] == address
                    and not user32.IsWindowVisible(controls["page"]) and current["settings"])

        for route, expected in routes:
            observed["route"] = route
            value = ctypes.create_unicode_buffer("gargantua://settings" + route)
            assert send_to_address(0x000C, 0, ctypes.addressof(value))  # WM_SETTEXT
            assert address_matches(value.value), "settings input replaced before submit"
            send_to_address(0x0102, 13, 1)  # WM_CHAR, VK_RETURN
            view = wait_for("Windows settings" + route, settings_ready)
            if settings is None:
                settings = view
            assert view == settings, "settings WebView was replaced"
        assert rows(home, "windows")[0]["tabIDs"] == saved_tabs
        assert {row["id"] for row in rows(home, "history")} == visits
        assert user32.PostMessageW(window, 0x0010, 0, 0)  # WM_CLOSE
        return True
    finally:
        if previous:
            user32.SetThreadDpiAwarenessContext(previous)


def wait_local_text(expected, *, absent=None):
    # The native window title changes before the isolated CEF view has loaded.
    # Read the actual selection on the disposable Xvfb display, discarding any
    # previous copy even when navigating back to the same directory.
    clipboard = ["xclip", "-selection", "clipboard"]
    subprocess.run([*clipboard, "-in"], input=b"", check=True)

    def rendered():
        xdo("key", "--clearmodifiers", "--delay", "30", "ctrl+a", "ctrl+c")
        result = subprocess.run([*clipboard, "-out"], capture_output=True, text=True, timeout=2)
        return expected in result.stdout and (absent is None or absent not in result.stdout)

    wait_for("local view containing " + expected, rendered)
    key("ctrl+Home")


def local_files(root, base):
    with tempfile.TemporaryDirectory(prefix="local docs-") as folder:
        directory = Path(folder)
        child = directory / "Child folder"
        child.mkdir()
        hidden = directory / ".Hidden"
        hidden.mkdir()
        document = child / "display #1.html"
        source = f'<img src="{base}/from-local-file"><script>location="{base}/from-local-file"</script>'
        document.write_text(source)
        original = rows(root, "tabs")
        history = rows(root, "history")
        navigate(folder)
        focus(directory.name)
        # The listing begins immediately below the navigation bar. Its first
        # focusable item is the first visible folder, before the footer links.
        wait_local_text(child.name, absent=hidden.name)
        xdo("key", "--delay", "90", "Tab", "Return")
        focus(child.name)
        key("alt+Up")
        focus(directory.name)
        # In local tabs Settings follows the address field, where the star
        # normally sits. The setting must refresh this directory in place.
        for enabled in ("1", "0"):
            wait_local_text(child.name)
            key("ctrl+l")
            xdo("key", "--delay", "120", "Tab", "Return", "Home", "Return")
            pref = root / "ShowHiddenFiles"
            wait_for("local file preference", lambda: pref.is_file() and pref.read_text() == enabled)
            if enabled == "1":
                wait_local_text(hidden.name)
            else:
                wait_local_text(child.name, absent=hidden.name)
            xdo("key", "--delay", "90", "Tab", "Return")
            focus(hidden.name if enabled == "1" else child.name)
            key("alt+Left")
            focus(directory.name)
        key("alt+Left")
        focus(child.name)
        navigate("./display #1.html")
        focus(document.name)
        wait_local_text(source)
        navigate(document.as_uri())
        focus(document.name)
        key("ctrl+d")
        key("ctrl+r")
        key("alt+Left")
        focus(child.name)
        key("alt+Right")
        focus(document.name)
        navigate(str(child / "missing-item"))
        focus("missing-item")
        for name in (document.name, child.name, directory.name, "test-site"):
            key("alt+Left")
            focus(name)
        assert not Site.local_requests, "local preview made a request"
        assert rows(root, "tabs") == original and rows(root, "history") == history
        assert not rows(root, "bookmarks")
        assert directory.name.encode() not in (root / "Browser.sqlite3").read_bytes()


def linux_flow(app, root, base):
    focus("test-site")
    first, = children(app.pid)
    wait_for("sandboxed renderer", lambda: sandboxed_renderer(first))
    # Close the initial empty tab and keep the explicitly opened page.
    key("ctrl+Tab")
    focus("新しいタブ")
    key("ctrl+w")
    wait_for("only the external tab remains", lambda: len(rows(root, "tabs")) == 1)
    focus("test-site")
    local_files(root, base)
    key("ctrl+d")
    wait_for("bookmark", lambda: len(rows(root, "bookmarks")) == 1)
    # External URLs with no approved default must stay uncommitted until
    # the selected profile sends the corresponding one-use choice ID back.
    run_another(app.args[0], root, base + "/external")
    assert not any((row.get("url") or "").endswith("/external") for row in rows(root, "tabs"))
    focus("test-site")
    key("ctrl+shift+o")
    # Opening the chooser fetches the one-use choice ID from the supervisor.
    # The delay between Down and Return alone does not wait for that reply.
    time.sleep(0.4)
    xdo("key", "--delay", "120", "Down", "Return")
    focus("cookie-present")
    assert len(children(app.pid)) == 1
    key("ctrl+w")
    wait_for("closed the external URL", lambda: len(rows(root, "tabs")) == 1)
    focus("test-site")
    key("ctrl+t")
    wait_for("second tab", lambda: len(rows(root, "tabs")) == 2)
    focus("新しいタブ")
    navigate(base + "/read")
    focus("cookie-present")
    key("ctrl+w")
    wait_for("only the original tab remains", lambda: len(rows(root, "tabs")) == 1)
    focus("test-site")
    key("ctrl+shift+n")
    focus("プライベート")
    navigate(base + "/not-persistent-947")
    focus("cookie-empty")
    assert len(rows(root, "profiles")) == 1
    assert len(rows(root, "tabs")) == 1
    assert len(children(app.pid)) == 2
    with tempfile.TemporaryDirectory(prefix="private-local-") as private:
        item = Path(private) / "private-file.txt"
        item.write_text("private preview")
        navigate(item.as_uri())
        focus(item.name)
        wait_for("isolated file view", lambda: list(root.glob("Transient/*/GargantuaFiles-*")))
        key("ctrl+w")
        wait_for("private engine data erased", lambda: not list((root / "Transient").iterdir()))
        assert item.name.encode() not in (root / "Browser.sqlite3").read_bytes()
    wait_for("original host unchanged", lambda: children(app.pid) == {first})
    assert b"not-persistent-947" not in (root / "Browser.sqlite3").read_bytes()
    focus("test-site")
    key("ctrl+n")
    # A focus regression must never turn a test profile name into a search query.
    profile_name = base.removeprefix("http://")
    enter(profile_name)
    focus(profile_name)
    navigate(base + "/other")
    focus("cookie-empty")
    wait_for("committed second profile", lambda: any(t["title"] == "cookie-empty"
             and t["replaySafety"] == "safeGET" for t in rows(root, "tabs")))
    other, = children(app.pid) - {first}
    assert Path(f"/proc/{other}/exe").resolve().name == "gargantua-host"
    history = {v["id"] for v in rows(root, "history")}
    revision = next(t["revision"] for t in rows(root, "tabs") if t["title"] == "cookie-empty")
    os.kill(other, signal.SIGKILL)
    wait_for("isolated host restarted", lambda: len(children(app.pid)) == 2
             and other not in children(app.pid) and first in children(app.pid))
    focus("cookie-empty")
    wait_for("document restored", lambda: any(t["title"] == "cookie-empty" and
             t["revision"] > revision and t["loadingState"] == "complete" for t in rows(root, "tabs")))
    restored, = children(app.pid) - {first}
    wait_for("sandbox after crash", lambda: sandboxed_renderer(restored))
    assert {v["id"] for v in rows(root, "history")} == history
    navigate(base + "/form")
    focus("post-result")
    wait_for("POST must not be replayed", lambda: any(t["title"] == "post-result" and
             t["replaySafety"] == "requiresUserConfirmation" for t in rows(root, "tabs")))
    key("ctrl+q")
    wait_for("one window left", lambda: children(app.pid) == {first})
    lab = next(p for p in rows(root, "profiles") if p["name"] == profile_name)
    run_another(app.args[0], root, "--profile", lab["id"])
    focus("/posted")
    assert Site.posted == 1 and Site.replayed == 0
    key("ctrl+q")
    wait_for("second profile window closed", lambda: children(app.pid) == {first})
    focus("test-site")
    xdo("key", "ctrl+q", check=False)


def run_another(exe: str, home: Path, *args: str):
    # Explicitly pass handles so the Windows GUI executable can report errors.
    subprocess.run([exe, *args], env=dict(os.environ, GARGANTUA_HOME=str(home)),
                   stdout=sys.stdout, stderr=sys.stderr, check=True, timeout=10)


def run(exe: Path):
    if not IS_WINDOWS:
        if not os.environ.get("GARGANTUA_TEST_DISPLAY") or windows():
            raise RuntimeError("Use the dedicated Xvfb wrapper.")
    elif os.environ.get("CI") != "true":
        raise RuntimeError("Windows smoke runs on dedicated CI only.")
    with tempfile.TemporaryDirectory(prefix="gargantua-smoke-") as folder, \
            http.server.ThreadingHTTPServer(("127.0.0.1", 0), Site) as site:
        home = Path(folder)
        base = "http://127.0.0.1:" + str(site.server_port)
        threading.Thread(target=site.serve_forever, daemon=True).start()
        try:
            revision = 0
            history = set()
            # On Windows a fresh WebView2 shell must finish its first navigation
            # even when restoring an existing profile immediately on startup.
            for launch in range(3 if IS_WINDOWS else 2):
                start = launch == 0
                command = [str(exe)]
                process = subprocess.Popen(command, env=dict(os.environ, GARGANTUA_HOME=folder),
                                           stdout=sys.stdout, stderr=sys.stderr)
                try:
                    if start:
                        profile = wait_for("profile", lambda: rows(home, "profiles"), 40)[0]
                        wait_for("initial tab", lambda: rows(home, "tabs"))
                        run_another(str(exe), home, "--profile", profile["id"], base + "/write")

                    def loaded():
                        if process.poll() is not None:
                            raise RuntimeError(f"Browser exited with {process.returncode}")
                        return any(t["revision"] > revision and t["title"] == "test-site" and t["loadingState"] == "complete"
                                   for t in rows(home, "tabs"))

                    wait_for("committed test page", loaded, 40)
                    if not start:
                        assert history == {v["id"] for v in rows(home, "history")}
                    if IS_WINDOWS:
                        marker = home / "Designs" / profile["id"] / ".gargantua-profile"
                        wait_for("Windows common UI", lambda: marker.is_file(), 40)
                        assert marker.read_text(encoding="utf-8") == profile["id"]
                        observed = {}
                        try:
                            wait_for("Windows unified toolbar and settings routes",
                                     lambda: windows_check_own_window(process.pid, home, observed))
                        except AssertionError:
                            print(f"Test window on launch {launch + 1}:", json.dumps(observed), file=sys.stderr)
                            raise
                    elif start:
                        linux_flow(process, home, base)
                    else:
                        focus("test-site")
                        assert len(rows(home, "bookmarks")) == 1
                        assert len(rows(home, "profiles")) == 2
                        xdo("key", "ctrl+q", check=False)
                    if process.wait(timeout=20) != 0:
                        raise RuntimeError(f"Browser exited with {process.returncode}")
                    if start:
                        revision = next(t["revision"] for t in rows(home, "tabs") if t["title"] == "test-site")
                        history = {v["id"] for v in rows(home, "history")}
                        assert history
                finally:
                    if process.poll() is None:
                        if IS_WINDOWS:
                            # On failure, stop only our test tree before removing its open CEF files.
                            subprocess.run(["taskkill.exe", "/PID", str(process.pid), "/T", "/F"],
                                           check=False, timeout=10)
                        else:
                            process.terminate()
                        process.wait(timeout=10)
            if not IS_WINDOWS:
                assert Site.posted == 1 and Site.replayed == 0
                assert not Site.local_requests
                assert not list(home.glob("Chromium/*/GargantuaFiles-*"))
            print("PASS: real CEF page, activation, persistence, shutdown and restart")
        finally:
            site.shutdown()


if __name__ == "__main__":
    run(Path(sys.argv[1]).resolve(strict=True))

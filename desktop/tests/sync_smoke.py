"""Two real Rust replicas, native secret storage and a sandboxed, offline home."""
import base64
import contextlib
import http.server
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
import uuid

from smoke import focus, key, rows, wait_for, windows, xdo


def uid():
    return str(uuid.uuid4())


@contextlib.contextmanager
def core(exe, *args):
    with subprocess.Popen([exe, *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
        def call(method, expected_error=None, **params):
            tag = uid()
            body = json.dumps(dict(jsonrpc="2.0", id=tag, method=method, params=params, meta=dict(
                requestId=tag, traceId=uid(), protocolVersion=1, deadlineUnixMs=int(time.time()*1000)+30000
            ))).encode()
            child.stdin.write(len(body).to_bytes(4, "big") + body)
            child.stdin.flush()
            length = int.from_bytes(child.stdout.read(4), "big")
            reply = json.loads(child.stdout.read(length))
            if expected_error and "error" in reply:
                kind = reply["error"]["data"]["kind"]
                assert reply.get("id") == tag and expected_error == kind, (method, kind)
                return {"error": kind}
            assert reply.get("id") == tag and "result" in reply, (method, reply.get("error"))
            return reply["result"]

        call("system.hello", minVersion=1, maxVersion=1, nonce=uid(), requiredFeatures=["sync.v1", "sync.pair.v2"])
        yield call
        child.stdin.close()
        assert child.wait(timeout=10) == 0


class LocalSite(http.server.BaseHTTPRequestHandler):
    requests = []

    def do_GET(self):
        self.requests.append(self.path)
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.end_headers()
        self.wfile.write(b"<title>user-navigation</title>")

    def log_message(self, *_):
        pass


def register(pc, secret, client, name):
    invite = pc("sync.key.qr", key=secret)
    joined = client("sync.key.join", code=invite["code"], deviceName=name)
    request = client("sync.pair.status", key=joined["key"])["client"]["request"]
    pending = pc("sync.pair.receive", key=secret, **request)["pending"]
    assert pending["code"] == joined["code"]
    permit = pc("sync.pair.approve", key=secret, device=pending["id"],
                replacing=pending["replacing"], code=joined["code"])
    decision = next(q for q in permit["posts"] if q["fileName"] == request["fileName"])
    assert client("sync.pair.check", key=joined["key"], **decision)["client"]["status"] == "approved"
    return pending, joined["key"]


def exercise(app, engine, root, base):
    profile = root / "data"
    profile.mkdir(mode=0o700)
    folder = root / "shared"
    folder.mkdir()
    sections = ["home", "bookmarks", "favorites"]
    with core(engine, "--database", profile / "Browser.sqlite3") as local, core(engine, "--memory") as remote:
        owner = local("profile.create", name="Sync test", engineId="org.gargantua.engine.chromium")
        secret = local("sync.key")["key"]
        _, client_key = register(local, secret, remote, "Other")
        remote("profile.add", value=owner)
        remote("bookmark.add", profileId=owner["id"], title="test", url="https://example.org/")
        html = f"""<style>a {{position:fixed;inset:0;background:#155aca}}</style>
            <a href="{base}/opened">Open</a><img src="{base}/forbidden">
            <script>location.href='{base}/script'</script>"""
        params = dict(key=client_key, deviceName="Other", sections=sections)
        remote("sync.home.stage", **params, profileId=owner["id"], value=dict(
            name="Test page", files={"index.html": base64.b64encode(html.encode()).decode()}))
        data = remote("sync.export", **params)
        version = remote("sync.library", **params)["homes"][0]["version"]
        (folder / data["fileName"]).write_text(data["payload"])

    account = uid()
    helper = app.with_name("gargantua-sync")
    subprocess.run([helper, "store"], input=f"{account}\n{secret}\n", text=True, check=True)
    config = dict(registrationID=account, device=uid(), enabled=True, sections=sections,
                  folders=[dict(id=uid(), path=str(folder))], approved={owner["id"]: version})
    (profile / "CloudSync.json").write_text(json.dumps(config))
    env = dict(os.environ, GARGANTUA_HOME=str(profile))
    with subprocess.Popen([app], env=env) as child:
        try:
            wait_for("import", lambda: rows(profile, "bookmarks"))
            wait_for("encrypted mirror", lambda: len(list(folder.glob("*.gcs"))) == 2)
            window = focus("Sync test")
            time.sleep(1)
            assert LocalSite.requests == [], "unexpected network access"
            assert all(f.read_text().startswith("GCS1.") for f in folder.glob("*.gcs"))
            # One explicit user gesture in the approved home creates a new
            # ordinary tab. Neither scripts nor images can trigger a request.
            xdo("mousemove", "--window", window, "450", "380")
            xdo("click", "1")
            wait_for("link", lambda: any(t["title"] == "user-navigation" for t in rows(profile, "tabs")))
            assert LocalSite.requests[0] == "/opened"
            assert set(LocalSite.requests) <= {"/opened", "/favicon.ico"}
            focus("user-navigation")
            key("ctrl+shift+d")
            wait_for("favorite", lambda: rows(profile, "launcher_items"))
            assert len(rows(profile, "bookmarks")) == 1
            key("ctrl+shift+s")
            key("Escape")
            xdo("key", "ctrl+q", check=False)
            assert child.wait(timeout=20) == 0
            assert not list(profile.glob("Chromium/*/GargantuaHome-*"))
        finally:
            if child.poll() is None:
                child.terminate()
    subprocess.run([helper, "forget"], input=account + "\n", text=True, check=True)
    print("PASS: isolated sync, approved static home, link, favorites and clean shutdown")


if __name__ == "__main__":
    if not os.environ.get("GARGANTUA_TEST_DISPLAY") or windows():
        raise RuntimeError("Use linux-sync.sh")
    with tempfile.TemporaryDirectory() as temp, \
            http.server.ThreadingHTTPServer(("127.0.0.1", 0), LocalSite) as site:
        threading.Thread(target=site.serve_forever, daemon=True).start()
        try:
            exercise(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), Path(temp),
                     "http://127.0.0.1:" + str(site.server_port))
        finally:
            site.shutdown()

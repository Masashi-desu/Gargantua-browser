#!/usr/bin/env python3
"""Run the distribution's native CEF app in a disposable, non-activating window."""
import http.server
import json
import threading
import os
import pathlib
import platform
import tempfile

from cef_conformance_bundle import assemble_app, run
from custom_cef_tools import ROOT


class Site(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith("/probe"):
            body = b"<!doctype html><title>Native Probe</title>"
        elif self.path.startswith("/?phase=preflight&"):
            body = (b"<!doctype html><title>A</title><script>"
                    b"document.cookie='owner=A; SameSite=Strict';"
                    b"localStorage.owner='A'</script>")
        elif self.path.startswith("/?phase=isolation&"):
            body = b"<!doctype html><title>B</title>"
        elif self.path.startswith("/?phase=transfer&"):
            body = b"CEF download"
        else:
            self.send_error(404)
            return
        self.send_response(200)
        if self.path.startswith("/?phase=transfer&"):
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Disposition", 'attachment; filename="fixture.txt"')
        else:
            self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


def output(command, **kwargs):
    result = run(command, text=True, capture_output=True, **kwargs)
    return pathlib.Path(result.stdout.strip().splitlines()[-1]).resolve(strict=True)


def main():
    architecture = os.environ.get("GARGANTUA_ARCH", platform.machine())
    distribution = output((ROOT / "scripts/fetch-cef.sh", architecture))
    artifacts = output(
        (ROOT / "scripts/build-cef-bridge.sh", architecture, "Release"),
        env=dict(os.environ, GARGANTUA_CEF_ROOT=str(distribution)),
    )
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Site) as site:
        thread = threading.Thread(target=site.serve_forever, daemon=True)
        thread.start()
        try:
            verify(artifacts, distribution, f"http://127.0.0.1:{site.server_port}/")
        finally:
            site.shutdown()
            thread.join()


def verify(artifacts, distribution, url):
    with tempfile.TemporaryDirectory(prefix="gargantua-lifecycle-") as work:
        temporary = pathlib.Path(work).resolve(strict=True)
        app = assemble_app(artifacts, distribution, temporary)
        contents = app / "Contents"
        frameworks = contents / "Frameworks"
        result = run(
            (
                contents / "MacOS/Gargantua CEF Conformance",
                "--gargantua-cef-conformance", "1",
                "--mode", "lifecycle", "--url", url,
                "--framework", frameworks / "Chromium Embedded Framework.framework",
                "--helper", frameworks / "Gargantua Helper.app/Contents/MacOS/Gargantua Helper",
                "--root-cache", temporary / "cache",
            ),
            cwd=temporary,
            env=dict(os.environ, MallocNanoZone="0"),
            text=True, capture_output=True, timeout=90,
        )
        checks = json.loads(result.stdout)
        if checks.get("download") is not True:
            raise SystemExit("CEF download failed")
        if checks.get("profileIsolation") is not True:
            raise SystemExit("CEF profile isolation failed")
        if checks.get("embeddedClosePreservedParentWindow") is not True:
            raise SystemExit("CEF did not return the native window to its owner")
        print("PASS: CEF isolated cookies and localStorage, downloaded a file, then closed the tab without altering its window.")


if __name__ == "__main__":
    main()

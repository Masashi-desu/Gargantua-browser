#!/usr/bin/env python3
"""Link the shipping app model with an isolated test entry point."""
import argparse
import http.server
import os
import pathlib
import platform
import tempfile
import threading
import time

import cef_lifecycle as lifecycle
from cef_conformance_bundle import ROOT, SIGNING_IDENTITY, assemble_app, ditto, fail, run, sign

MODULES = ("Automation", "Bridge", "Core", "Dashboard", "Data", "Engine", "Extensions",
           "Files", "NetworkService", "Runtime", "Sync", "WebKit", "Workspace")


class ProbeSite(lifecycle.Site):
    """Hold or redirect a replacement while the first engine stays usable."""

    def handle(self):
        try:
            super().handle()
        except (ConnectionResetError, BrokenPipeError):
            # Cancelling a speculative connection or a delayed load closes its socket.
            pass

    def do_GET(self):
        if self.path in ("/probe", "/site.png"):
            png = self.path == "/site.png"
            body = ((ROOT.parent / "desktop/assets/titlebar.png").read_bytes() if png else
                    b'<!doctype html><title>Native Probe</title><link rel="shortcut icon" href="site.png">')
            self.send_response(200)
            self.send_header("Content-Type", "image/png" if png else "text/html")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path in ("/probe/cancel", "/probe/timeout", "/probe/move"):
            if self.path in self.server.started:
                (self.server.root / self.path.rsplit("/", 1)[1]).touch()
                self.server.finish.wait(timeout=30)
                return
            self.server.started.add(self.path)
        if self.path == "/probe/title":
            if self.path in self.server.started:
                (self.server.root / "title").touch()
                limit = time.monotonic() + 15
                while not (self.server.root / "release-title").exists():
                    if self.server.finish.wait(timeout=0.01) or time.monotonic() >= limit:
                        return
            self.server.started.add(self.path)
        if self.path.startswith("/probe/check-"):
            if self.path.endswith("/submitted"):
                self.server.replays.append(self.path)
            elif self.path in self.server.visits:
                self.server.redirects.append(self.path)
                self.send_response(302)
                self.send_header("Location", "/probe/other")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            else:
                self.server.visits.add(self.path)
        super().do_GET()

    def do_POST(self):
        if not self.path.endswith("/submitted"):
            self.send_error(404)
            return
        self.rfile.read(int(self.headers.get("Content-Length", "0")))
        self.server.submissions.append(self.path)
        body = b"<!doctype html><title>Submitted</title>"
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def compile_probe(directory, architecture, desktop=False):
    binary = directory / "BrowserProbe"
    build = ("swift", "build")
    if architecture != platform.machine():
        build += ("--arch", architecture)
    run((*build, "--product", "GargantuaBrowser", "-Xswiftc", "-warnings-as-errors"),
        cwd=ROOT, text=True, capture_output=True)
    products = lifecycle.output((*build, "--show-bin-path"), cwd=ROOT)
    # SwiftPM ships one object per module with the Swift Build backend and
    # individual .swift.o objects with the legacy backend.
    objects = []
    for name in MODULES:
        module = "Gargantua" + name
        merged = products / (module + ".o")
        files = [merged] if merged.is_file() else sorted((products / (module + ".build")).glob("*.swift.o"))
        if not files:
            fail("missing SwiftPM objects for " + module)
        objects.extend(files)
    includes = products / "Modules"
    sources = ROOT / "Sources/GargantuaApp"
    if desktop:
        files = sorted(p for p in sources.glob("*.swift") if p.name != "GargantuaApp.swift")
        files.append(ROOT / "Tests/NativeProbe/DesktopProbe.swift")
    else:
        files = [sources / "BrowserAppModel.swift", sources / "LocalFileBrowserView.swift",
                 ROOT / "Tests/NativeProbe/BrowserProbe.swift"]
    # Compile all app sources in one invocation instead of reparsing the
    # entire SwiftUI module separately for each primary file.
    run(("xcrun", "swiftc", "-swift-version", "6", "-parse-as-library", "-warnings-as-errors",
         "-whole-module-optimization",
         "-target", architecture + "-apple-macosx14.0", "-I", products,
         "-I", includes if includes.exists() else products,
         *files,
         *objects, "-o", binary), cwd=ROOT, text=True, capture_output=True)
    return binary


def packaged_probe(source, root, browser):
    """Keep the production archive intact. Only its nested runtime is used."""
    if SIGNING_IDENTITY != "-":
        fail("the packaged probe only accepts local previews")
    run((ROOT / "scripts/verify-xcode-app.sh", source, "preview"), capture_output=True, text=True)
    app = root / "Gargantua CEF Conformance.app"
    contents = app / "Contents"
    (contents / "MacOS").mkdir(parents=True)
    (contents / "Helpers").mkdir()
    resources = ROOT / "CEFBridge/Resources"
    ditto(resources / "Conformance-Info.plist.in", contents / "Info.plist")
    ditto(browser, contents / "MacOS/Gargantua CEF Conformance")
    for item in ("Frameworks", "Helpers/gargantua-core", "Resources"):
        ditto(source / "Contents" / item, contents / item)
    sign(app, resources / "Conformance.entitlements")
    run(("codesign", "--verify", "--deep", "--strict", app))
    return app


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=pathlib.Path, help="use runtime files from a trusted local preview")
    parser.add_argument("--desktop", action="store_true", help="exercise the shared desktop UI in a hidden Tauri window")
    args = parser.parse_args()
    source = args.app
    architecture = os.environ.get("GARGANTUA_ARCH", platform.machine())
    with tempfile.TemporaryDirectory(prefix="gargantua-native-") as work:
        root = pathlib.Path(work).resolve(strict=True)
        browser = compile_probe(root, architecture, args.desktop)
        if source:
            app = packaged_probe(source.resolve(strict=True), root, browser)
        else:
            distribution = lifecycle.output((ROOT / "scripts/fetch-cef.sh", architecture))
            artifacts = lifecycle.output((ROOT / "scripts/build-cef-bridge.sh", architecture, "Release"),
                                         env=dict(os.environ, GARGANTUA_CEF_ROOT=str(distribution)))
            app = assemble_app(artifacts, distribution, root, browser_probe=browser, architecture=architecture)
        with http.server.ThreadingHTTPServer(("127.0.0.1", 0), ProbeSite) as site:
            site.root, site.started, site.finish = root, set(), threading.Event()
            site.visits, site.redirects, site.submissions, site.replays = set(), [], [], []
            thread = threading.Thread(target=site.serve_forever, daemon=True)
            thread.start()
            try:
                env = {k: v for k, v in os.environ.items() if not k.startswith("GARGANTUA_")}
                env.update(GARGANTUA_HOME=str(root / "Browser"),
                           GARGANTUA_PROBE_URL=f"http://127.0.0.1:{site.server_port}/probe",
                           MallocNanoZone="0")
                result = run((app / "Contents/MacOS/Gargantua CEF Conformance",
                              "--gargantua-cef-conformance=1"),
                             cwd=root, env=env, text=True, capture_output=True, timeout=155)
                if "PASS:" not in result.stdout:
                    fail("the native application did not reach the last check")
                if args.desktop:
                    print(result.stdout.strip())
                    return
                if len(site.visits) != 2 or sorted(site.redirects) != sorted(site.visits):
                    fail("expected one cross-engine redirect per candidate")
                if site.replays or sorted(site.submissions) != sorted(url + "/submitted" for url in site.visits):
                    fail("expected exactly one POST and no GET to each submission URL")
                print(result.stdout.strip())
            finally:
                site.finish.set()
                site.shutdown()
                thread.join()


if __name__ == "__main__":
    main()

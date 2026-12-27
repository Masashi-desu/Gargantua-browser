#!/usr/bin/env python3
import argparse
import functools
import http.server
import json
import os
import pathlib
import subprocess
import tempfile
import threading

from custom_cef_tools import (
    PRIVATE_API,
    PRIVATE_API_VERSION,
    ROOT,
    RUNTIME_CHECKS,
    SOURCE_PATH,
    ValidationError,
    digest,
    source_provenance,
    validate_static_distribution,
)

from cef_conformance_bundle import assemble_app, fail, run


class QuietHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, format, *args):
        pass


parser = argparse.ArgumentParser(
    description="Run Gargantua's profile extension conformance suite against a custom CEF build."
)
parser.add_argument("distribution_root", type=pathlib.Path)
parser.add_argument("--architecture", required=True, choices=("arm64", "x86_64"))
parser.add_argument("--receipt", required=True, type=pathlib.Path)
parser.add_argument(
    "--verbose", action="store_true", help="stream native host diagnostics to stderr"
)
arguments = parser.parse_args()

try:
    distribution, binary = validate_static_distribution(
        arguments.distribution_root, arguments.architecture
    )
    source, series_path = source_provenance()
except (OSError, KeyError, ValidationError) as error:
    fail(str(error))

binary_digest = digest(binary)
build_root = (
    ROOT
    / ".build"
    / "cef-conformance"
    / arguments.architecture
    / binary_digest[:16]
    / "bridge"
)
environment = os.environ.copy()
environment["GARGANTUA_CEF_ROOT"] = str(distribution)
environment["GARGANTUA_CEF_BRIDGE_BUILD_ROOT"] = str(build_root)
build = run(
    (str(ROOT / "scripts" / "build-cef-bridge.sh"), arguments.architecture, "Release"),
    env=environment,
    capture_output=True,
    text=True,
)
artifacts = pathlib.Path(build.stdout.strip().splitlines()[-1]).resolve(strict=True)

with tempfile.TemporaryDirectory(prefix="gargantua-cef-conformance-") as temporary_value:
    # CEF resolves macOS paths with realpath. Use that spelling for every
    # signed bundle, sandbox parameter and profile path from the outset.
    temporary = pathlib.Path(temporary_value).resolve(strict=True)
    extension = temporary / "extension"
    page = temporary / "page"
    extension.mkdir()
    page.mkdir()
    (extension / "manifest.json").write_text(
        json.dumps(
            {
                "manifest_version": 3,
                "name": "Gargantua CEF Conformance",
                "version": "1.0.0",
                "content_scripts": [
                    {
                        "matches": ["http://127.0.0.1/*"],
                        "js": ["content.js"],
                        "run_at": "document_end",
                    }
                ],
            },
            separators=(",", ":"),
        )
        + "\n",
        encoding="utf-8",
    )
    (extension / "content.js").write_text(
        "document.documentElement.dataset.gargantuaExtension = chrome.runtime.id;\n",
        encoding="utf-8",
    )
    (page / "index.html").write_text(
        "<!doctype html><meta charset=utf-8><title>Gargantua CEF Conformance</title>\n",
        encoding="utf-8",
    )

    handler = functools.partial(QuietHandler, directory=str(page))
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    server_thread = threading.Thread(target=server.serve_forever, daemon=True)
    server_thread.start()
    try:
        app = assemble_app(artifacts, distribution, temporary / "app")
        framework = app / "Contents" / "Frameworks" / "Chromium Embedded Framework.framework"
        helper = (
            app
            / "Contents"
            / "Frameworks"
            / "Gargantua Helper.app"
            / "Contents"
            / "MacOS"
            / "Gargantua Helper"
        )
        executable = (
            app
            / "Contents"
            / "MacOS"
            / "Gargantua CEF Conformance"
        )
        cache = temporary / "cache"
        result = run(
            (
                str(executable),
                # Chromium validates Mach rendezvous peers against the outer
                # app's on-disk signature. A temporary conformance bundle is
                # reassembled after the CEF build and can fail that dynamic
                # validation even after strict deep codesign verification.
                # Chromium 150 can also prompt when this off-screen host
                # navigates to its loopback test server. Disable both checks
                # only in this isolated host; production Gargantua keeps
                # Chromium's normal policy.
                "--disable-features="
                "MachPortRendezvousValidatePeerRequirements,"
                "MachPortRendezvousEnforcePeerRequirements,"
                "LocalNetworkAccessForNavigations",
                # Marker consumed by the bridge before CEF initialization. It
                # enables a mock Keychain only for this disposable host.
                "--gargantua-cef-conformance",
                "1",
                "--framework",
                str(framework),
                "--helper",
                str(helper),
                "--extension",
                str(extension),
                "--url",
                f"http://127.0.0.1:{server.server_port}/index.html",
                "--root-cache",
                str(cache),
            ),
            env={
                **environment,
                "MallocNanoZone": "0",
                # Mach rendezvous runs in child processes before FeatureList
                # initialization, so pass the matching no-validation policy.
                "MACH_PORT_RENDEZVOUS_PEER_VALDATION": "0",
            },
            stdout=subprocess.PIPE,
            stderr=None if arguments.verbose else subprocess.PIPE,
            text=True,
            errors="replace",
            timeout=90,
        )
    finally:
        server.shutdown()
        server.server_close()
        server_thread.join(timeout=5)

try:
    runtime = json.loads(result.stdout.strip().splitlines()[-1])
except (IndexError, json.JSONDecodeError) as error:
    fail(f"conformance app returned invalid JSON: {error}")
if not isinstance(runtime, dict) or runtime.get("privateAPIVersion") != PRIVATE_API_VERSION:
    fail("conformance app reported the wrong private API version")
checks = runtime.get("checks")
if not isinstance(checks, dict) or set(checks) != set(RUNTIME_CHECKS):
    fail("conformance app reported an unexpected runtime check set")
if any(checks.get(name) is not True for name in RUNTIME_CHECKS):
    fail("one or more custom CEF runtime checks failed")

receipt = {
    "schemaVersion": 1,
    "architecture": arguments.architecture,
    "distributionName": distribution.name,
    "frameworkBinarySHA256": binary_digest,
    "sourceManifestSHA256": digest(SOURCE_PATH),
    "patchSeriesSHA256": digest(series_path),
    "cefCommit": source["cef"]["commit"],
    "chromiumCheckout": source["chromium"]["checkout"],
    "chromiumCommit": source["chromium"]["commit"],
    "privateAPI": {"name": PRIVATE_API, "version": PRIVATE_API_VERSION},
    "extensionId": runtime.get("extensionId"),
    "checks": {name: True for name in RUNTIME_CHECKS},
}
arguments.receipt.parent.mkdir(parents=True, exist_ok=True)
with tempfile.NamedTemporaryFile(
    mode="w",
    encoding="utf-8",
    prefix=".custom-cef-conformance.",
    suffix=".tmp",
    dir=arguments.receipt.parent,
    delete=False,
) as handle:
    handle.write(json.dumps(receipt, indent=2, sort_keys=True) + "\n")
    temporary_receipt = pathlib.Path(handle.name)
try:
    temporary_receipt.replace(arguments.receipt)
finally:
    temporary_receipt.unlink(missing_ok=True)

print(arguments.receipt)

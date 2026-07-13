#!/usr/bin/env python3
"""Promote a remotely available two-architecture custom CEF manifest."""

import argparse
import hashlib
import json
import pathlib
import subprocess
import tempfile
import urllib.parse
import urllib.request


ROOT = pathlib.Path(__file__).resolve().parent.parent
DEFAULT_TARGET = ROOT / "cef.version.json"


def fail(message: str) -> None:
    raise SystemExit(f"custom CEF promotion failed: {message}")


parser = argparse.ArgumentParser(
    description=(
        "Verify both declared HTTPS archives byte-for-byte, then atomically replace the "
        "checked-in CEF manifest with a conformance-approved custom candidate."
    )
)
parser.add_argument("candidate", type=pathlib.Path)
parser.add_argument("--target", type=pathlib.Path, default=DEFAULT_TARGET)
arguments = parser.parse_args()

try:
    candidate = arguments.candidate.resolve(strict=True)
    manifest = json.loads(candidate.read_text(encoding="utf-8"))
except (OSError, json.JSONDecodeError) as error:
    fail(f"cannot read candidate manifest: {error}")
if manifest.get("distribution") != "gargantua-custom":
    fail("candidate distribution must be gargantua-custom")

verification = subprocess.run(
    (
        str(ROOT / "scripts" / "verify-cef-artifact-manifest.py"),
        "--manifest",
        str(candidate),
    ),
    text=True,
)
if verification.returncode != 0:
    fail("candidate manifest validation failed")

for architecture in ("arm64", "x86_64"):
    platform = manifest["platforms"][architecture]
    url = platform["url"]
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme != "https":
        fail(f"{architecture} artifact URL is not HTTPS")
    request = urllib.request.Request(
        url,
        headers={"User-Agent": "Gargantua-custom-CEF-promotion/1"},
    )
    value = hashlib.sha256()
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            if urllib.parse.urlparse(response.geturl()).scheme != "https":
                fail(f"{architecture} artifact redirected away from HTTPS")
            for chunk in iter(lambda: response.read(1024 * 1024), b""):
                value.update(chunk)
    except OSError as error:
        fail(f"cannot download {architecture} artifact: {error}")
    if value.hexdigest() != platform["sha256"]:
        fail(f"{architecture} remote artifact digest does not match the candidate")
    print(f"verified remote custom CEF archive: {architecture}")

target = arguments.target.expanduser().resolve()
target.parent.mkdir(parents=True, exist_ok=True)
candidate_text = candidate.read_text(encoding="utf-8")
with tempfile.NamedTemporaryFile(
    mode="w",
    encoding="utf-8",
    prefix=".cef.version.",
    suffix=".tmp",
    dir=target.parent,
    delete=False,
) as handle:
    handle.write(candidate_text)
    temporary = pathlib.Path(handle.name)
try:
    temporary.replace(target)
finally:
    temporary.unlink(missing_ok=True)
print(target)

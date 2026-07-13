#!/usr/bin/env python3
"""Build, exercise and package both macOS custom CEF architectures."""

import argparse
import json
import os
import pathlib
import subprocess
import urllib.parse


ROOT = pathlib.Path(__file__).resolve().parent.parent
ARCHITECTURES = ("arm64", "x86_64")


def fail(message: str) -> None:
    raise SystemExit(f"custom CEF release preparation failed: {message}")


def run(command, *, environment, capture_output=False) -> subprocess.CompletedProcess:
    print("+ " + " ".join(map(str, command)), flush=True)
    try:
        return subprocess.run(
            tuple(map(str, command)),
            check=True,
            env=environment,
            text=True,
            stdout=subprocess.PIPE if capture_output else None,
        )
    except subprocess.CalledProcessError as error:
        fail(f"{command[0]} exited with status {error.returncode}")


parser = argparse.ArgumentParser(
    description=(
        "Build arm64 and x86_64 custom CEF from one pinned checkout, run the native "
        "profile-extension conformance suite, and create a two-architecture candidate manifest."
    )
)
parser.add_argument("--work-root", required=True, type=pathlib.Path)
parser.add_argument("--output", required=True, type=pathlib.Path)
parser.add_argument(
    "--base-url",
    required=True,
    help="HTTPS directory where the generated archives will be published",
)
parser.add_argument(
    "--minimum-free-gib",
    type=int,
    help="Explicitly override each build invocation's free-space preflight",
)
arguments = parser.parse_args()

parsed_url = urllib.parse.urlparse(arguments.base_url)
if (
    parsed_url.scheme != "https"
    or not parsed_url.netloc
    or parsed_url.query
    or parsed_url.fragment
):
    fail("--base-url must be an absolute HTTPS directory URL without query or fragment")
if arguments.minimum_free_gib is not None and arguments.minimum_free_gib < 0:
    fail("--minimum-free-gib must be non-negative")

work_root = arguments.work_root.expanduser().resolve()
output = arguments.output.expanduser().resolve()
output.mkdir(parents=True, exist_ok=True)
manifest = output / "cef.version.json"
if manifest.exists():
    try:
        existing = json.loads(manifest.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        fail(f"cannot resume invalid output manifest: {error}")
    if existing.get("distribution") != "gargantua-custom":
        fail("an existing output manifest must already be gargantua-custom")

environment = os.environ.copy()
environment["GARGANTUA_CUSTOM_CEF_WORK_ROOT"] = str(work_root)
if arguments.minimum_free_gib is not None:
    environment["GARGANTUA_CUSTOM_CEF_MIN_FREE_GIB"] = str(arguments.minimum_free_gib)

run((ROOT / "scripts" / "verify-custom-cef-source.py",), environment=environment)
for architecture in ARCHITECTURES:
    built = run(
        (ROOT / "scripts" / "build-custom-cef.sh", architecture),
        environment=environment,
        capture_output=True,
    )
    lines = [line.strip() for line in built.stdout.splitlines() if line.strip()]
    if len(lines) != 1:
        fail(f"{architecture} build did not return one distribution path")
    distribution = pathlib.Path(lines[0]).resolve(strict=True)
    receipt = output / f"{architecture}.conformance.json"
    run(
        (
            ROOT / "scripts" / "run-custom-cef-conformance.py",
            distribution,
            "--architecture",
            architecture,
            "--receipt",
            receipt,
        ),
        environment=environment,
    )
    archive_name = f"{distribution.name}.tar.bz2"
    artifact_url = arguments.base_url.rstrip("/") + "/" + archive_name
    run(
        (
            ROOT / "scripts" / "package-custom-cef.py",
            distribution,
            "--architecture",
            architecture,
            "--url",
            artifact_url,
            "--conformance-receipt",
            receipt,
            "--output",
            manifest,
        ),
        environment=environment,
    )

run(
    (ROOT / "scripts" / "verify-cef-artifact-manifest.py", "--manifest", manifest),
    environment=environment,
)
print(manifest)

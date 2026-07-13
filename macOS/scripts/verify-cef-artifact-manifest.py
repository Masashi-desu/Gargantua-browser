#!/usr/bin/env python3
import argparse
import hashlib
import json
import pathlib
import re
import urllib.parse


ROOT = pathlib.Path(__file__).resolve().parent.parent
MANIFEST_PATH = ROOT / "cef.version.json"
SOURCE_PATH = ROOT / "Chromium" / "source.json"


def fail(message: str) -> None:
    raise SystemExit(f"CEF artifact manifest is invalid: {message}")


def load(path: pathlib.Path) -> dict:
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        fail(f"cannot read {path.name}: {error}")
    if not isinstance(value, dict):
        fail(f"{path.name} must contain an object")
    return value


def digest(path: pathlib.Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def sha256(value: object, name: str) -> str:
    if not isinstance(value, str) or not re.fullmatch(r"[0-9a-f]{64}", value):
        fail(f"{name} must be a lowercase SHA-256")
    return value


parser = argparse.ArgumentParser(description="Verify a pinned CEF artifact manifest.")
parser.add_argument("architecture", nargs="?", choices=("arm64", "x86_64"))
parser.add_argument("--manifest", type=pathlib.Path, default=MANIFEST_PATH)
arguments = parser.parse_args()
architecture = arguments.architecture
if architecture not in (None, "arm64", "x86_64"):
    fail("architecture must be arm64 or x86_64")

manifest = load(arguments.manifest)
distribution = manifest.get("distribution")
if distribution not in ("upstream-binary", "gargantua-custom"):
    fail("distribution must be upstream-binary or gargantua-custom")
cef_version = manifest.get("cefVersion")
chromium_version = manifest.get("chromiumVersion")
if not isinstance(cef_version, str) or not cef_version.endswith(f"chromium-{chromium_version}"):
    fail("cefVersion and chromiumVersion disagree")
sha256(manifest.get("licenseSHA256"), "licenseSHA256")

platforms = manifest.get("platforms")
if not isinstance(platforms, dict) or not platforms:
    fail("platforms must be a non-empty object")
selected = [architecture] if architecture else sorted(platforms)
for name in selected:
    platform = platforms.get(name)
    if name not in ("arm64", "x86_64") or not isinstance(platform, dict):
        fail(f"missing or unsupported platform: {name}")
    archive = platform.get("archive")
    url = platform.get("url")
    if not isinstance(archive, str) or pathlib.PurePosixPath(archive).name != archive:
        fail(f"platforms.{name}.archive must be a basename")
    if not isinstance(url, str):
        fail(f"platforms.{name}.url must be a string")
    parsed = urllib.parse.urlparse(url)
    url_archive = urllib.parse.unquote(pathlib.PurePosixPath(parsed.path).name)
    if parsed.scheme != "https" or not parsed.netloc or url_archive != archive:
        fail(f"platforms.{name}.url must be HTTPS and end with its archive name")
    sha256(platform.get("sha256"), f"platforms.{name}.sha256")
    if distribution == "upstream-binary" and parsed.netloc != "cef-builds.spotifycdn.com":
        fail("upstream binaries must use the canonical CEF distribution host")

if distribution == "gargantua-custom":
    if set(platforms) != {"arm64", "x86_64"}:
        fail("custom artifacts require both arm64 and x86_64 platforms")
    if manifest.get("privateAPIs") != ["profile-unpacked-extension-v1"]:
        fail("custom artifacts must declare the reviewed private extension API")
    source = load(SOURCE_PATH)
    series_path = (ROOT / source.get("patchSeries", "")).resolve()
    provenance = manifest.get("source")
    if not isinstance(provenance, dict):
        fail("custom artifacts require source provenance")
    if provenance.get("manifestSHA256") != digest(SOURCE_PATH):
        fail("source manifest digest does not match Chromium/source.json")
    if not series_path.is_file() or provenance.get("patchSeriesSHA256") != digest(series_path):
        fail("patch series digest does not match the pinned series")
    if provenance.get("cefCommit") != source.get("cef", {}).get("commit"):
        fail("custom CEF commit does not match source.json")
    if provenance.get("chromiumCheckout") != source.get("chromium", {}).get("checkout"):
        fail("custom Chromium checkout does not match source.json")
    if provenance.get("chromiumCommit") != source.get("chromium", {}).get("commit"):
        fail("custom Chromium commit does not match source.json")
    if cef_version != source.get("cef", {}).get("version"):
        fail("custom CEF version does not match source.json")
    expected_checks = {
        "apiResolved",
        "extensionLoaded",
        "contentScriptExecuted",
        "profileIsolation",
        "disable",
        "disableAll",
    }
    for name, platform in platforms.items():
        receipt = platform.get("conformance")
        if not isinstance(receipt, dict) or receipt.get("schemaVersion") != 1:
            fail(f"platforms.{name}.conformance must be a schema 1 receipt")
        if receipt.get("architecture") != name:
            fail(f"platforms.{name}.conformance architecture does not match")
        if receipt.get("distributionName") != platform.get("archive", "")[:-8]:
            fail(f"platforms.{name}.conformance distribution name does not match")
        sha256(
            receipt.get("frameworkBinarySHA256"),
            f"platforms.{name}.conformance.frameworkBinarySHA256",
        )
        if receipt.get("sourceManifestSHA256") != digest(SOURCE_PATH):
            fail(f"platforms.{name}.conformance source manifest does not match")
        if receipt.get("patchSeriesSHA256") != digest(series_path):
            fail(f"platforms.{name}.conformance patch series does not match")
        if receipt.get("cefCommit") != source.get("cef", {}).get("commit"):
            fail(f"platforms.{name}.conformance CEF commit does not match")
        if receipt.get("chromiumCheckout") != source.get("chromium", {}).get("checkout"):
            fail(f"platforms.{name}.conformance Chromium checkout does not match")
        if receipt.get("chromiumCommit") != source.get("chromium", {}).get("commit"):
            fail(f"platforms.{name}.conformance Chromium commit does not match")
        if receipt.get("privateAPI") != {
            "name": "profile-unpacked-extension-v1",
            "version": 1,
        }:
            fail(f"platforms.{name}.conformance private API does not match")
        if not re.fullmatch(r"[a-p]{32}", receipt.get("extensionId", "")):
            fail(f"platforms.{name}.conformance extensionId is invalid")
        checks = receipt.get("checks")
        if not isinstance(checks, dict) or set(checks) != expected_checks:
            fail(f"platforms.{name}.conformance runtime checks are incomplete")
        if any(value is not True for value in checks.values()):
            fail(f"platforms.{name}.conformance contains a failed check")

print(f"CEF artifact manifest is valid: {distribution}, {cef_version}")

#!/usr/bin/env python3
import hashlib
import json
import pathlib
import re
import sys


ROOT = pathlib.Path(__file__).resolve().parent.parent
SOURCE = ROOT / "Chromium" / "source.json"


def fail(message: str) -> None:
    raise SystemExit(f"custom CEF source manifest is invalid: {message}")


def load_object(path: pathlib.Path) -> dict:
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        fail(f"cannot read {path.relative_to(ROOT)}: {error}")
    if not isinstance(value, dict):
        fail(f"{path.relative_to(ROOT)} must contain a JSON object")
    return value


def require_string(container: dict, key: str) -> str:
    value = container.get(key)
    if not isinstance(value, str) or not value:
        fail(f"{key} must be a non-empty string")
    return value


source = load_object(SOURCE)
if source.get("schemaVersion") != 1:
    fail("unsupported source schemaVersion")

cef = source.get("cef")
chromium = source.get("chromium")
automation = source.get("automation")
if not all(isinstance(value, dict) for value in (cef, chromium, automation)):
    fail("cef, chromium and automation must be objects")

if require_string(cef, "repository") != "https://github.com/chromiumembedded/cef.git":
    fail("cef.repository must use the canonical HTTPS upstream")
if not re.fullmatch(r"[0-9]+", require_string(cef, "branch")):
    fail("cef.branch must be a numeric release branch")
if not re.fullmatch(r"[0-9a-f]{40}", require_string(cef, "commit")):
    fail("cef.commit must be a full lowercase Git commit")
if not re.fullmatch(
    r"[0-9]+\.[0-9]+\.[0-9]+\+g[0-9a-f]+\+chromium-[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+",
    require_string(cef, "version"),
):
    fail("cef.version must be a full CEF/Chromium binary version")

chromium_checkout = require_string(chromium, "checkout")
chromium_commit = require_string(chromium, "commit")
chromium_version = require_string(chromium, "version")
if chromium_checkout != f"refs/tags/{chromium_version}":
    fail("chromium.checkout and chromium.version disagree")
if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+", chromium_version):
    fail("chromium.version must contain four numeric components")
if not re.fullmatch(r"[0-9a-f]{40}", chromium_commit):
    fail("chromium.commit must be a full lowercase Git commit")
if not require_string(cef, "version").endswith(f"chromium-{chromium_version}"):
    fail("cef.version and chromium.version disagree")

automation_url = require_string(automation, "url")
automation_sha = require_string(automation, "sha256")
if require_string(cef, "commit") not in automation_url:
    fail("automation.url must be pinned to cef.commit")
if not re.fullmatch(r"[0-9a-f]{64}", automation_sha):
    fail("automation.sha256 must be a lowercase SHA-256")

series_value = require_string(source, "patchSeries")
series_path = (ROOT / series_value).resolve()
try:
    series_path.relative_to((ROOT / "Chromium" / "patches").resolve())
except ValueError:
    fail("patchSeries must remain under Chromium/patches")
if series_path.is_symlink():
    fail("patchSeries cannot be a symbolic link")
series = load_object(series_path)
if series.get("schemaVersion") != 1 or not isinstance(series.get("patches"), list):
    fail("patch series must use schemaVersion 1 and contain a patches array")

seen_ids: set[str] = set()
for index, entry in enumerate(series["patches"]):
    if not isinstance(entry, dict):
        fail(f"patch entry {index} must be an object")
    patch_id = require_string(entry, "id")
    if patch_id in seen_ids:
        fail(f"duplicate patch id: {patch_id}")
    seen_ids.add(patch_id)
    if entry.get("target") not in ("cef", "chromium"):
        fail(f"patch {patch_id} target must be cef or chromium")
    filename = require_string(entry, "file")
    if pathlib.PurePosixPath(filename).name != filename or not filename.endswith(".patch"):
        fail(f"patch {patch_id} file must be a basename ending in .patch")
    expected = require_string(entry, "sha256")
    if not re.fullmatch(r"[0-9a-f]{64}", expected):
        fail(f"patch {patch_id} sha256 must be lowercase hexadecimal")
    patch_path = series_path.parent / filename
    if not patch_path.is_file() or patch_path.is_symlink():
        fail(f"patch {patch_id} is missing or is not a regular file")
    actual = hashlib.sha256(patch_path.read_bytes()).hexdigest()
    if actual != expected:
        fail(f"patch {patch_id} checksum mismatch")

print(
    f"custom CEF source manifest is valid: CEF {cef['branch']} at {cef['commit'][:12]}, "
    f"Chromium {chromium_version} at {chromium_commit[:12]}, "
    f"{len(series['patches'])} Gargantua patches"
)

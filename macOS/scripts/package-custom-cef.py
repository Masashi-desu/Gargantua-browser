#!/usr/bin/env python3
import argparse
import hashlib
import json
import pathlib
import tarfile
import tempfile
import urllib.parse

from custom_cef_tools import ValidationError, validate_conformance_receipt


ROOT = pathlib.Path(__file__).resolve().parent.parent
SOURCE_PATH = ROOT / "Chromium" / "source.json"


def fail(message: str) -> None:
    raise SystemExit(f"custom CEF packaging failed: {message}")


def digest(path: pathlib.Path) -> str:
    value = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            value.update(chunk)
    return value.hexdigest()


parser = argparse.ArgumentParser(
    description="Archive a verified Gargantua custom CEF distribution and write its provenance manifest."
)
parser.add_argument("distribution_root", type=pathlib.Path)
parser.add_argument("--architecture", required=True, choices=("arm64", "x86_64"))
parser.add_argument("--url", required=True, help="Final HTTPS URL for the produced archive")
parser.add_argument("--output", required=True, type=pathlib.Path, help="Output cef.version.json")
parser.add_argument(
    "--conformance-receipt",
    required=True,
    type=pathlib.Path,
    help="Receipt produced by run-custom-cef-conformance.py for this exact binary",
)
arguments = parser.parse_args()

parsed_url = urllib.parse.urlparse(arguments.url)
if parsed_url.scheme != "https" or not parsed_url.netloc:
    fail("artifact URL must be an absolute HTTPS URL")

try:
    source = json.loads(SOURCE_PATH.read_text(encoding="utf-8"))
    series_path = (ROOT / source["patchSeries"]).resolve(strict=True)
    series = json.loads(series_path.read_text(encoding="utf-8"))
except (OSError, KeyError, json.JSONDecodeError) as error:
    fail(f"cannot read source provenance: {error}")
if not series.get("patches"):
    fail("a custom artifact requires at least one verified patch")

try:
    distribution, _, receipt = validate_conformance_receipt(
        arguments.distribution_root,
        arguments.architecture,
        arguments.conformance_receipt,
    )
except (OSError, KeyError, ValidationError) as error:
    fail(f"custom CEF conformance is invalid: {error}")
archive_name = f"{distribution.name}.tar.bz2"
if pathlib.PurePosixPath(parsed_url.path).name != archive_name:
    fail(f"artifact URL must end with {archive_name}")

arguments.output.parent.mkdir(parents=True, exist_ok=True)
archive_path = arguments.output.parent / archive_name
with tempfile.NamedTemporaryFile(
    prefix=f".{archive_name}.", suffix=".tmp", dir=archive_path.parent, delete=False
) as temporary:
    temporary_path = pathlib.Path(temporary.name)
try:
    with tarfile.open(temporary_path, mode="w:bz2", dereference=False) as archive:
        archive.add(distribution, arcname=distribution.name, recursive=True)
    temporary_path.replace(archive_path)
finally:
    temporary_path.unlink(missing_ok=True)

manifest = {}
if arguments.output.exists():
    try:
        manifest = json.loads(arguments.output.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        fail(f"cannot update output manifest: {error}")
    if manifest.get("distribution") != "gargantua-custom":
        fail("an existing output manifest must already be gargantua-custom")

license_digest = digest(distribution / "LICENSE.txt")
if manifest.get("licenseSHA256") not in (None, license_digest):
    fail("license digest differs from the other architecture")

manifest.update({
    "distribution": "gargantua-custom",
    "cefVersion": source["cef"]["version"],
    "chromiumVersion": source["chromium"]["version"],
    "licenseSHA256": license_digest,
    "privateAPIs": ["profile-unpacked-extension-v1"],
    "source": {
        "manifestSHA256": digest(SOURCE_PATH),
        "patchSeriesSHA256": digest(series_path),
        "cefCommit": source["cef"]["commit"],
        "chromiumCheckout": source["chromium"]["checkout"],
        "chromiumCommit": source["chromium"]["commit"],
    },
})
platforms = manifest.setdefault("platforms", {})
platforms[arguments.architecture] = {
    "archive": archive_name,
    "conformance": receipt,
    "sha256": digest(archive_path),
    "url": arguments.url,
}

manifest_text = json.dumps(manifest, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
with tempfile.NamedTemporaryFile(
    mode="w", encoding="utf-8", prefix=".cef.version.", suffix=".tmp",
    dir=arguments.output.parent, delete=False
) as temporary:
    temporary.write(manifest_text)
    manifest_temporary = pathlib.Path(temporary.name)
try:
    manifest_temporary.replace(arguments.output)
finally:
    manifest_temporary.unlink(missing_ok=True)

print(archive_path)
print(arguments.output)

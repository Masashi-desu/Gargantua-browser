#!/usr/bin/env python3
"""Shared validation helpers for Gargantua-owned CEF build artifacts."""

import hashlib
import json
import pathlib
import re
import subprocess
from typing import Any, Dict, Iterable, Tuple


ROOT = pathlib.Path(__file__).resolve().parent.parent
SOURCE_PATH = ROOT / "Chromium" / "source.json"
PRIVATE_API = "profile-unpacked-extension-v1"
PRIVATE_API_VERSION = 1
PRIVATE_SYMBOLS = (
    "gargantua_cef_extension_api_version",
    "gargantua_cef_load_unpacked_extension",
    "gargantua_cef_set_unpacked_extension_enabled",
    "gargantua_cef_disable_all_unpacked_extensions",
)
RUNTIME_CHECKS = (
    "apiResolved",
    "extensionLoaded",
    "contentScriptExecuted",
    "profileIsolation",
    "disable",
    "disableAll",
)


class ValidationError(ValueError):
    pass


def digest(path: pathlib.Path) -> str:
    value = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            value.update(chunk)
    return value.hexdigest()


def load_object(path: pathlib.Path) -> Dict[str, Any]:
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise ValidationError(f"cannot read {path}: {error}") from error
    if not isinstance(value, dict):
        raise ValidationError(f"{path} must contain an object")
    return value


def source_provenance() -> Tuple[Dict[str, Any], pathlib.Path]:
    source = load_object(SOURCE_PATH)
    try:
        series_path = (ROOT / source["patchSeries"]).resolve(strict=True)
    except (KeyError, OSError) as error:
        raise ValidationError(f"cannot resolve the patch series: {error}") from error
    return source, series_path


def locate_distribution(root: pathlib.Path) -> pathlib.Path:
    try:
        root = root.resolve(strict=True)
    except OSError as error:
        raise ValidationError(f"distribution root does not exist: {error}") from error
    if (
        (root / "LICENSE.txt").is_file()
        and (root / "Release" / "Chromium Embedded Framework.framework").is_dir()
    ):
        return root
    candidates = sorted(
        value
        for value in root.glob("cef_binary_*")
        if value.is_dir()
        and (value / "LICENSE.txt").is_file()
        and (value / "Release" / "Chromium Embedded Framework.framework").is_dir()
    )
    if len(candidates) != 1:
        raise ValidationError(
            f"expected one minimal binary distribution, found {len(candidates)}"
        )
    return candidates[0]


def framework_binary(distribution: pathlib.Path) -> pathlib.Path:
    binary = (
        distribution
        / "Release"
        / "Chromium Embedded Framework.framework"
        / "Chromium Embedded Framework"
    )
    if not binary.is_file():
        raise ValidationError("CEF framework binary is missing")
    return binary


def _run(command: Iterable[str]) -> str:
    try:
        result = subprocess.run(
            list(command), check=True, capture_output=True, text=True
        )
    except (OSError, subprocess.CalledProcessError) as error:
        detail = getattr(error, "stderr", "") or str(error)
        raise ValidationError(detail.strip()) from error
    return result.stdout.strip()


def validate_static_distribution(
    root: pathlib.Path, architecture: str
) -> Tuple[pathlib.Path, pathlib.Path]:
    if architecture not in ("arm64", "x86_64"):
        raise ValidationError("architecture must be arm64 or x86_64")
    source, _ = source_provenance()
    distribution = locate_distribution(root)
    binary = framework_binary(distribution)

    expected_fragment = (
        f"cef_binary_{source['cef']['version']}_"
        f"macos{'arm64' if architecture == 'arm64' else 'x64'}"
    )
    if not distribution.name.startswith(expected_fragment):
        raise ValidationError(
            "distribution name does not match the pinned CEF version and architecture"
        )
    architectures = set(_run(("lipo", "-archs", str(binary))).split())
    if architectures != {architecture}:
        raise ValidationError(
            f"framework architectures are {sorted(architectures)}, expected only {architecture}"
        )

    exported = set(_run(("nm", "-gjU", str(binary))).splitlines())
    missing = [
        symbol
        for symbol in PRIVATE_SYMBOLS
        if symbol not in exported and f"_{symbol}" not in exported
    ]
    if missing:
        raise ValidationError(
            "framework is missing Gargantua private ABI symbols: " + ", ".join(missing)
        )
    return distribution, binary


def validate_conformance_receipt(
    root: pathlib.Path, architecture: str, receipt_path: pathlib.Path
) -> Tuple[pathlib.Path, pathlib.Path, Dict[str, Any]]:
    receipt = load_object(receipt_path.resolve(strict=True))
    return validate_conformance_receipt_data(root, architecture, receipt)


def validate_conformance_receipt_data(
    root: pathlib.Path, architecture: str, receipt: Dict[str, Any]
) -> Tuple[pathlib.Path, pathlib.Path, Dict[str, Any]]:
    distribution, binary = validate_static_distribution(root, architecture)
    source, series_path = source_provenance()

    if receipt.get("schemaVersion") != 1:
        raise ValidationError("conformance receipt schemaVersion must be 1")
    if receipt.get("architecture") != architecture:
        raise ValidationError("conformance receipt architecture does not match")
    if receipt.get("distributionName") != distribution.name:
        raise ValidationError("conformance receipt distribution name does not match")
    if receipt.get("frameworkBinarySHA256") != digest(binary):
        raise ValidationError("conformance receipt framework digest does not match")
    if receipt.get("sourceManifestSHA256") != digest(SOURCE_PATH):
        raise ValidationError("conformance receipt source manifest digest does not match")
    if receipt.get("patchSeriesSHA256") != digest(series_path):
        raise ValidationError("conformance receipt patch series digest does not match")
    if receipt.get("privateAPI") != {
        "name": PRIVATE_API,
        "version": PRIVATE_API_VERSION,
    }:
        raise ValidationError("conformance receipt private API identity does not match")
    if receipt.get("cefCommit") != source["cef"]["commit"]:
        raise ValidationError("conformance receipt CEF commit does not match")
    if receipt.get("chromiumCheckout") != source["chromium"]["checkout"]:
        raise ValidationError("conformance receipt Chromium checkout does not match")
    if receipt.get("chromiumCommit") != source["chromium"]["commit"]:
        raise ValidationError("conformance receipt Chromium commit does not match")
    extension_id = receipt.get("extensionId")
    if not isinstance(extension_id, str) or not re.fullmatch(r"[a-p]{32}", extension_id):
        raise ValidationError("conformance receipt extensionId is invalid")
    checks = receipt.get("checks")
    if not isinstance(checks, dict) or set(checks) != set(RUNTIME_CHECKS):
        raise ValidationError("conformance receipt has an unexpected runtime check set")
    failed = [name for name in RUNTIME_CHECKS if checks.get(name) is not True]
    if failed:
        raise ValidationError("conformance checks failed: " + ", ".join(failed))
    return distribution, binary, receipt

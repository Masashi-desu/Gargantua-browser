#!/usr/bin/env python3
import copy
import hashlib
import json
import pathlib
import subprocess
import tempfile

import custom_cef_tools
from custom_cef_tools import PRIVATE_SYMBOLS, ValidationError


ROOT = pathlib.Path(__file__).resolve().parent.parent
SOURCE_PATH = ROOT / "Chromium" / "source.json"


def digest(path: pathlib.Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def verify(manifest: dict, expected_status: int) -> None:
    with tempfile.NamedTemporaryFile(
        mode="w", encoding="utf-8", suffix=".json", delete=False
    ) as handle:
        json.dump(manifest, handle)
        path = pathlib.Path(handle.name)
    try:
        result = subprocess.run(
            (
                str(ROOT / "scripts" / "verify-cef-artifact-manifest.py"),
                "--manifest",
                str(path),
            ),
            capture_output=True,
            text=True,
        )
        if result.returncode != expected_status:
            raise SystemExit(
                f"unexpected verifier status {result.returncode}: {result.stderr or result.stdout}"
            )
    finally:
        path.unlink(missing_ok=True)


source = json.loads(SOURCE_PATH.read_text(encoding="utf-8"))
series_path = ROOT / source["patchSeries"]
checks = {
    "apiResolved": True,
    "extensionLoaded": True,
    "contentScriptExecuted": True,
    "profileIsolation": True,
    "disable": True,
    "disableAll": True,
}


def platform(architecture: str, suffix: str, marker: str) -> dict:
    distribution_name = f"cef_binary_{source['cef']['version']}_macos{suffix}_minimal"
    receipt = {
        "schemaVersion": 1,
        "architecture": architecture,
        "distributionName": distribution_name,
        "frameworkBinarySHA256": marker * 64,
        "sourceManifestSHA256": digest(SOURCE_PATH),
        "patchSeriesSHA256": digest(series_path),
        "cefCommit": source["cef"]["commit"],
        "chromiumCheckout": source["chromium"]["checkout"],
        "chromiumCommit": source["chromium"]["commit"],
        "privateAPI": {"name": "profile-unpacked-extension-v1", "version": 1},
        "extensionId": marker * 32,
        "checks": checks,
    }
    archive = f"{distribution_name}.tar.bz2"
    return {
        "archive": archive,
        "conformance": receipt,
        "sha256": marker * 64,
        "url": f"https://artifacts.example/{archive}",
    }


manifest = {
    "distribution": "gargantua-custom",
    "cefVersion": source["cef"]["version"],
    "chromiumVersion": source["chromium"]["version"],
    "licenseSHA256": "c" * 64,
    "privateAPIs": ["profile-unpacked-extension-v1"],
    "source": {
        "manifestSHA256": digest(SOURCE_PATH),
        "patchSeriesSHA256": digest(series_path),
        "cefCommit": source["cef"]["commit"],
        "chromiumCheckout": source["chromium"]["checkout"],
        "chromiumCommit": source["chromium"]["commit"],
    },
    "platforms": {
        "arm64": platform("arm64", "arm64", "a"),
        "x86_64": platform("x86_64", "x64", "b"),
    },
}

verify(manifest, 0)

missing_architecture = copy.deepcopy(manifest)
del missing_architecture["platforms"]["x86_64"]
verify(missing_architecture, 1)

incomplete_receipt = copy.deepcopy(manifest)
del incomplete_receipt["platforms"]["arm64"]["conformance"]["checks"][
    "profileIsolation"
]
verify(incomplete_receipt, 1)

wrong_source = copy.deepcopy(manifest)
wrong_source["platforms"]["x86_64"]["conformance"]["sourceManifestSHA256"] = "0" * 64
verify(wrong_source, 1)


def verify_receipt_data_binding() -> None:
    with tempfile.TemporaryDirectory() as temporary_value:
        temporary = pathlib.Path(temporary_value)
        distribution = temporary / (
            f"cef_binary_{source['cef']['version']}_macosarm64_minimal"
        )
        framework = distribution / "Release" / "Chromium Embedded Framework.framework"
        framework.mkdir(parents=True)
        (distribution / "LICENSE.txt").write_text("test license\n", encoding="utf-8")
        binary = framework / "Chromium Embedded Framework"
        binary.write_bytes(b"test custom framework")
        receipt = copy.deepcopy(manifest["platforms"]["arm64"]["conformance"])
        receipt["frameworkBinarySHA256"] = digest(binary)

        original_run = custom_cef_tools._run
        custom_cef_tools._run = lambda command: (
            "arm64" if command[0] == "lipo" else "\n".join(PRIVATE_SYMBOLS)
        )
        try:
            validated, validated_binary, _ = (
                custom_cef_tools.validate_conformance_receipt_data(
                    distribution, "arm64", receipt
                )
            )
            if (
                validated != distribution.resolve()
                or validated_binary != binary.resolve()
            ):
                raise SystemExit("receipt data validator returned the wrong distribution")
            receipt["frameworkBinarySHA256"] = "0" * 64
            try:
                custom_cef_tools.validate_conformance_receipt_data(
                    distribution, "arm64", receipt
                )
            except ValidationError:
                pass
            else:
                raise SystemExit("receipt data validator accepted the wrong framework digest")
        finally:
            custom_cef_tools._run = original_run


verify_receipt_data_binding()

print("custom CEF tooling tests passed")

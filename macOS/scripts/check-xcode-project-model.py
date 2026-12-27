#!/usr/bin/env python3
"""Keep the native App target dependency model aligned with the SwiftPM executable target."""

from __future__ import annotations

import json
import os
import plistlib
import subprocess
import sys
from pathlib import Path
from typing import Optional


ROOT = Path(__file__).resolve().parent.parent


def run_json(command: list[str]) -> dict:
    environment = os.environ.copy()
    environment.update({"LC_ALL": "C", "LANG": "C", "TZ": "UTC"})
    result = subprocess.run(
        command,
        cwd=ROOT,
        env=environment,
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    return json.loads(result.stdout)


def package_dependency_name(dependency: dict) -> Optional[str]:
    by_name = dependency.get("byName")
    if isinstance(by_name, list) and by_name:
        return str(by_name[0])
    return None


def fail(message: str) -> None:
    print(f"Xcode project model mismatch: {message}", file=sys.stderr)
    raise SystemExit(1)


package = run_json(["swift", "package", "dump-package"])
try:
    swiftpm_target = next(target for target in package["targets"] if target["name"] == "GargantuaApp")
except (KeyError, StopIteration):
    fail("Package.swift has no GargantuaApp target")

swiftpm_dependencies = {
    name
    for dependency in swiftpm_target.get("dependencies", [])
    if (name := package_dependency_name(dependency)) is not None
}

swiftpm_resource_files = set()
for resource in swiftpm_target.get("resources", []):
    relative_root = resource.get("path")
    if not relative_root:
        continue
    resource_root = ROOT / "Sources" / "GargantuaApp" / relative_root
    if resource_root.is_dir():
        swiftpm_resource_files.update(
            path.relative_to(ROOT).as_posix()
            for path in resource_root.rglob("*")
            if path.is_file()
        )
    elif resource_root.is_file():
        swiftpm_resource_files.add(resource_root.relative_to(ROOT).as_posix())

try:
    swiftpm_macos = next(
        platform["version"]
        for platform in package["platforms"]
        if platform["platformName"] == "macos"
    )
    swiftpm_tools_version = package["toolsVersion"]["_version"]
except (KeyError, StopIteration):
    fail("Package.swift must declare macOS and Swift tools versions")

xcodegen = str(ROOT / "scripts" / "xcodegen-tool.sh")
spec = run_json(
    [
        xcodegen,
        "dump",
        "--no-env",
        "--type",
        "json",
        "--spec",
        str(ROOT / "project.yml"),
        "--project-root",
        str(ROOT),
    ]
)

try:
    app_target = spec["targets"]["Gargantua"]
except KeyError:
    fail("project.yml has no Gargantua Application target")

pinned_xcodegen = (ROOT / ".xcodegen-version").read_text(encoding="utf-8").strip()
if spec.get("options", {}).get("minimumXcodeGenVersion") != pinned_xcodegen:
    fail("project.yml minimumXcodeGenVersion differs from .xcodegen-version")

if spec.get("packages", {}).get("GargantuaPackage", {}).get("path") != ".":
    fail("GargantuaPackage must remain the local package at '.'")

xcode_dependencies = {
    dependency["product"]
    for dependency in app_target.get("dependencies", [])
    if dependency.get("package") == "GargantuaPackage" and dependency.get("product")
}

if xcode_dependencies != swiftpm_dependencies:
    missing = sorted(swiftpm_dependencies - xcode_dependencies)
    extra = sorted(xcode_dependencies - swiftpm_dependencies)
    fail(f"package product dependencies differ (missing={missing}, extra={extra})")

if app_target.get("type") != "application" or app_target.get("platform") != "macOS":
    fail("Gargantua must remain a macOS application target")

if str(app_target.get("deploymentTarget")) != str(swiftpm_macos):
    fail("Gargantua deployment target differs from Package.swift")

settings = app_target.get("settings", {}).get("base", {})
swiftpm_language_version = f"{str(swiftpm_tools_version).split('.')[0]}.0"
if str(settings.get("SWIFT_VERSION")) != swiftpm_language_version:
    fail("Gargantua SWIFT_VERSION differs from Package.swift tools version")

expected_preview_settings = {
    "CODE_SIGN_ENTITLEMENTS": "Packaging/Gargantua.preview.entitlements",
    "CODE_SIGN_STYLE": "Manual",
    "CODE_SIGN_IDENTITY": "-",
    "ENABLE_HARDENED_RUNTIME": True,
    "ENABLE_DEBUG_DYLIB": False,
    "ENABLE_APP_SANDBOX": False,
}
for setting_name, expected_value in expected_preview_settings.items():
    if settings.get(setting_name) != expected_value:
        fail(f"{setting_name} must preserve the signed non-sandbox preview boundary")
if "--options=runtime" not in str(settings.get("OTHER_CODE_SIGN_FLAGS", "")).split():
    fail("OTHER_CODE_SIGN_FLAGS must force Hardened Runtime for ad-hoc preview signing")

if spec.get("configs", {}).get("SignedDebug") != "debug":
    fail("SignedDebug must remain a debug configuration")
signed_debug_settings = (
    app_target.get("settings", {}).get("configs", {}).get("SignedDebug", {})
)
expected_signed_debug_settings = {
    "CODE_SIGN_ENTITLEMENTS": "Packaging/Gargantua.development.entitlements",
    "CODE_SIGN_STYLE": "Manual",
    "CODE_SIGN_IDENTITY": "$(MAC_APP_DEVELOPMENT_IDENTITY)",
    "DEVELOPMENT_TEAM": "$(MAC_APP_DEVELOPMENT_TEAM_ID)",
}
for setting_name, expected_value in expected_signed_debug_settings.items():
    if signed_debug_settings.get(setting_name) != expected_value:
        fail(f"SignedDebug {setting_name} does not use the repository signing boundary")
if app_target.get("configFiles", {}).get("SignedDebug") != "Config/Signing.xcconfig":
    fail("SignedDebug must use the repository-safe Signing.xcconfig")

signed_development_scheme = spec.get("schemes", {}).get(
    "Gargantua Signed Development", {}
)
if signed_development_scheme.get("run", {}).get("config") != "SignedDebug":
    fail("Gargantua Signed Development run action must use SignedDebug")
if signed_development_scheme.get("build", {}).get("targets", {}).get("Gargantua") != "all":
    fail("Gargantua Signed Development scheme must build the app target")

resources = {
    (source.get("path"), source.get("type"), source.get("buildPhase"))
    for source in app_target.get("sources", [])
    if isinstance(source, dict)
}
dashboard_resource = (
    "Sources/GargantuaApp/Resources/DefaultDashboard",
    "folder",
    "resources",
)
if dashboard_resource not in resources:
    fail("DefaultDashboard must be a folder resource in the Application target")

xcode_resource_files = set()
for source in app_target.get("sources", []):
    if not isinstance(source, dict) or source.get("buildPhase") != "resources":
        continue
    source_path = ROOT / source["path"]
    if source_path.is_dir():
        xcode_resource_files.update(
            path.relative_to(ROOT).as_posix()
            for path in source_path.rglob("*")
            if path.is_file()
        )
    elif source_path.is_file():
        xcode_resource_files.add(source_path.relative_to(ROOT).as_posix())

if xcode_resource_files != swiftpm_resource_files:
    missing = sorted(swiftpm_resource_files - xcode_resource_files)
    extra = sorted(xcode_resource_files - swiftpm_resource_files)
    fail(f"App resource files differ from Package.swift (missing={missing}, extra={extra})")

with (ROOT / "Packaging" / "Gargantua-Info.plist").open("rb") as plist_file:
    app_info = plistlib.load(plist_file)
with (ROOT / "Packaging" / "Gargantua.preview.entitlements").open("rb") as entitlements_file:
    preview_entitlements = plistlib.load(entitlements_file)
if preview_entitlements.get("com.apple.security.cs.disable-library-validation") is not True:
    fail("ad-hoc preview entitlements must allow the separately signed CEF runtime")
with (ROOT / "Packaging" / "Gargantua.development.entitlements").open(
    "rb"
) as entitlements_file:
    development_entitlements = plistlib.load(entitlements_file)
if development_entitlements:
    fail("Apple Development main app entitlements must remain minimal")

signing_configuration = (ROOT / "Config" / "Signing.xcconfig").read_text(
    encoding="utf-8"
)
if "MAC_APP_DEVELOPMENT_IDENTITY = Apple Development" not in signing_configuration:
    fail("Signing.xcconfig must keep the repository-safe Apple Development default")
if "#include? \"Signing.local.xcconfig\"" not in signing_configuration:
    fail("Signing.xcconfig must optionally include the ignored local override")
team_setting_lines = [
    line.strip()
    for line in signing_configuration.splitlines()
    if line.strip().startswith("MAC_APP_DEVELOPMENT_TEAM_ID =")
]
if team_setting_lines != ["MAC_APP_DEVELOPMENT_TEAM_ID ="]:
    fail("Signing.xcconfig must not commit a concrete Team ID")
if app_info.get("CFBundleExecutable") != "Gargantua":
    fail("CFBundleExecutable must match the Gargantua product name")
if settings.get("PRODUCT_BUNDLE_IDENTIFIER") != app_info.get("CFBundleIdentifier"):
    fail("PRODUCT_BUNDLE_IDENTIFIER must match Gargantua-Info.plist")
if str(app_info.get("LSMinimumSystemVersion")) != str(swiftpm_macos):
    fail("LSMinimumSystemVersion must match Package.swift")
if app_info.get("GargantuaBuildFlavor") != "cef":
    fail("Xcode Application target must be marked as an embedded CEF build")
if app_info.get("GargantuaEmbeddedCEF") is not True:
    fail("Xcode Application target must declare the embedded CEF runtime")

if (app_info.get("CFBundleIconFile") != "Gargantua.icns"
        or "Sources/GargantuaApp/Resources/Gargantua.icns" not in xcode_resource_files):
    fail("The application icon must be shared by both builds")

if settings.get("ARCHS") != "$(NATIVE_ARCH_ACTUAL)":
    fail("Choose one macOS architecture by default to match the CEF distribution")

post_build_scripts = app_target.get("postBuildScripts", [])
if not any(
    isinstance(script, dict)
    and script.get("name") == "Embed isolated Rust core"
    and "scripts/build-rust.sh" in script.get("script", "")
    and "${ARCHS}" in script.get("script", "")
    for script in post_build_scripts
):
    fail("Xcode Application target must embed the isolated Rust core")

if not any(
    isinstance(script, dict)
    and script.get("name") == "Embed pinned CEF runtime"
    and "scripts/embed-cef.sh" in script.get("script", "")
    and "${ARCHS}" in script.get("script", "")
    for script in post_build_scripts
):
    fail("Xcode Application target must embed the pinned CEF runtime")

print("Xcode App target dependency model matches Package.swift")

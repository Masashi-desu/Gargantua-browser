"""Isolated macOS app assembly shared by the CEF integration tests."""
import os
import pathlib
import shutil
import subprocess

from custom_cef_tools import ROOT

SIGNING_IDENTITY = os.environ.get("GARGANTUA_CEF_CONFORMANCE_SIGNING_IDENTITY", "-")


def fail(message: str) -> None:
    raise SystemExit(f"custom CEF conformance failed: {message}")


def run(command, **kwargs):
    try:
        return subprocess.run(command, check=True, **kwargs)
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        details = []
        for value in (error.stderr, getattr(error, "stdout", None)):
            if isinstance(value, bytes):
                value = value.decode("utf-8", errors="replace")
            if isinstance(value, str) and value.strip():
                details.append(value.strip())
        detail = "\n".join(details)
        status = getattr(error, "returncode", "timeout")
        fail(f"{command[0]} exited with status {status}\n{detail.strip()}")


def ditto(source: pathlib.Path, destination: pathlib.Path) -> None:
    run(("ditto", str(source), str(destination)))


def normalize_framework(framework: pathlib.Path) -> pathlib.Path:
    versions = framework / "Versions"
    binary = framework / "Chromium Embedded Framework"
    if versions.is_dir():
        return binary.resolve(strict=True)
    version_a = versions / "A"
    version_a.mkdir(parents=True)
    for name in ("Chromium Embedded Framework", "Libraries", "Resources"):
        value = framework / name
        if not value.exists():
            fail(f"copied CEF framework is missing {name}")
        shutil.move(str(value), str(version_a / name))
    (versions / "Current").symlink_to("A")
    binary.symlink_to("Versions/Current/Chromium Embedded Framework")
    (framework / "Libraries").symlink_to("Versions/Current/Libraries")
    (framework / "Resources").symlink_to("Versions/Current/Resources")
    return binary.resolve(strict=True)


def sign(path: pathlib.Path, entitlements: pathlib.Path = None) -> None:
    command = [
        "codesign",
        "--force",
        "--sign",
        SIGNING_IDENTITY,
        "--options",
        "runtime",
    ]
    if path.name == "gargantua-core":
        command.extend(("--identifier", "org.gargantua.browser.core"))
    elif path.name == "libgargantua_ui.dylib":
        command.extend(("--identifier", "org.gargantua.browser.ui"))
    if entitlements is not None:
        command.extend(("--entitlements", str(entitlements)))
    command.append(str(path))
    run(command, capture_output=True, text=True)


def assemble_app(
    artifacts: pathlib.Path, distribution: pathlib.Path, destination: pathlib.Path,
    browser_probe: pathlib.Path = None, architecture: str = None,
) -> pathlib.Path:
    source_app = artifacts / "Gargantua CEF Conformance.app"
    if not source_app.is_dir():
        fail("conformance app was not produced by the CEF bridge build")
    destination.mkdir(parents=True, exist_ok=True)
    app = destination / source_app.name
    ditto(source_app, app)
    if browser_probe is not None:
        contents = app / "Contents"
        shutil.copyfile(browser_probe, contents / "MacOS" / "Gargantua CEF Conformance")
        core = contents / "Helpers" / "gargantua-core"
        run((ROOT / "scripts/build-rust.sh", app, "debug", architecture),
            env=dict(os.environ, SKIP_CODESIGN="1"), text=True, capture_output=True)
        sign(core)
        sign(contents / "Frameworks/libgargantua_ui.dylib")
        sign(contents / "SharedSupport/bin/gargantua-design")
        ditto(ROOT / "Sources/GargantuaApp/Resources/Gargantua.icns",
              contents / "Resources/Gargantua.icns")
        ditto(ROOT / "Sources/GargantuaApp/Resources/DefaultDashboard",
              contents / "Resources/DefaultDashboard")
    frameworks = app / "Contents" / "Frameworks"
    frameworks.mkdir(parents=True, exist_ok=True)

    cef_framework = frameworks / "Chromium Embedded Framework.framework"
    ditto(
        distribution / "Release" / "Chromium Embedded Framework.framework",
        cef_framework,
    )
    normalize_framework(cef_framework)
    run(
        (
            str(ROOT / "scripts" / "brand-cef-keychain.sh"),
            str(cef_framework / "Versions" / "A" / "Chromium Embedded Framework"),
        )
    )

    bridge = artifacts / "libGargantuaCEFBridge.dylib"
    if not bridge.is_file():
        fail("conformance bridge dylib is missing")
    ditto(bridge, frameworks / bridge.name)
    helpers = sorted(artifacts.glob("Gargantua Helper*.app"))
    if len(helpers) != 5:
        fail(f"expected five CEF helper apps, found {len(helpers)}")
    for helper in helpers:
        ditto(helper, frameworks / helper.name)

    libraries = cef_framework / "Libraries"
    if not (libraries / "libcef_sandbox.dylib").is_file():
        fail("missing CEF sandbox library")
    for library in sorted(libraries.glob("*.dylib")):
        if library.is_symlink() or not library.is_file():
            fail("invalid CEF library")
        sign(library)
    sign(cef_framework)
    if SIGNING_IDENTITY == "-":
        helper_entitlements = (
            ROOT / "CEFBridge" / "Resources" / "Conformance-Helper.entitlements"
        )
        renderer_entitlements = (
            ROOT / "CEFBridge" / "Resources" / "Conformance-Renderer.entitlements"
        )
        app_entitlements = ROOT / "CEFBridge" / "Resources" / "Conformance.entitlements"
    else:
        helper_entitlements = None
        renderer_entitlements = ROOT / "Packaging" / "Gargantua.cef-renderer.entitlements"
        app_entitlements = None
    for helper in sorted(frameworks.glob("Gargantua Helper*.app")):
        sign(
            helper,
            renderer_entitlements
            if helper.name == "Gargantua Helper (Renderer).app"
            else helper_entitlements,
        )
    sign(frameworks / bridge.name)
    sign(app, app_entitlements)
    run(("codesign", "--verify", "--deep", "--strict", str(app)))
    return app

#!/usr/bin/env python3
"""Produce a self-contained, ad-hoc macOS preview from two local release builds."""
import argparse
import filecmp
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
VERIFY = ROOT / "scripts/verify-xcode-app.sh"
PREVIEW = ROOT / "Packaging/Gargantua.preview.entitlements"
FRAMEWORK = Path("Contents/Frameworks/Chromium Embedded Framework.framework")
RESOURCES = FRAMEWORK / "Versions/A/Resources"
CPUS = ("arm64", "x86_64")


def run(*command, **options):
    subprocess.run(command, cwd=ROOT, check=True, **options)


def build(parent, cpu):
    env = dict(os.environ, CODE_SIGN_IDENTITY="-", ENTITLEMENTS=str(PREVIEW), SKIP_CODESIGN="0",
               GARGANTUA_ARCH=cpu, CONFIGURATION="release", OUTPUT=str(parent))
    run(ROOT / "scripts/build-app.sh", env=env)
    app = parent / "Gargantua.app"
    run(VERIFY, app, "preview")
    return app


def inventory(app):
    files, links = set(), {}
    for path in app.rglob("*"):
        relative = path.relative_to(app)
        if "_CodeSignature" in relative.parts:
            continue
        if path.is_symlink():
            target = os.readlink(path)
            if os.path.isabs(target) or app not in path.resolve(strict=True).parents:
                raise ValueError(f"external link in application: {relative}")
            links[relative] = target
        elif path.is_file():
            files.add(relative)
        elif not path.is_dir():
            raise ValueError(f"unexpected item: {relative}")
    return files, links


def per_cpu(cpu):
    return {RESOURCES / f"v8_context_snapshot.{cpu}.bin",
            RESOURCES / f"webui_code_cache.{cpu}.pak"}


def merge(arm, intel, target):
    arm_files, arm_links = inventory(arm)
    intel_files, intel_links = inventory(intel)
    if arm_links != intel_links:
        raise ValueError("different framework link layouts")
    for cpu, unique in zip(CPUS, (arm_files - intel_files, intel_files - arm_files)):
        if unique != per_cpu(cpu):
            raise ValueError(f"unexpected {cpu} assets: {unique ^ per_cpu(cpu)}")
    shutil.copytree(arm, target, symlinks=True)
    for relative in per_cpu("x86_64"):
        shutil.copy2(intel / relative, target / relative)
    binaries = []
    for relative in sorted(arm_files & intel_files):
        sources = [arm / relative, intel / relative]
        with sources[0].open("rb") as stream:
            macho64 = stream.read(4) == b"\xcf\xfa\xed\xfe"
        if not macho64:
            if not filecmp.cmp(*sources, shallow=False):
                raise ValueError(f"resource mismatch: {relative}")
            continue
        for source, cpu in zip(sources, CPUS):
            if subprocess.check_output(["lipo", "-archs", source], text=True).strip() != cpu:
                raise ValueError(f"expected {cpu}: {source}")
        path = target / relative
        path.unlink()
        run("lipo", "-create", *sources, "-output", path)
        path.chmod(0o755)
        binaries.append(path)
    # lipo keeps the signatures of each Mach-O slice. Seal the two bundles
    # whose resources changed, from the inside out, with preview settings.
    run("codesign", "--force", "--sign", "-", "--options", "runtime", target / FRAMEWORK)
    run("codesign", "--force", "--sign", "-", "--options", "runtime",
        "--entitlements", PREVIEW, target)
    for binary in binaries:
        if sorted(subprocess.check_output(["lipo", "-archs", binary], text=True).split()) != list(CPUS):
            raise ValueError(f"missing architecture: {binary}")
        run("codesign", "--verify", "--strict", "--all-architectures", binary)
    print(f"Verified {len(binaries)} universal binaries and both sets of CEF resources.", flush=True)


def package(output):
    if output.suffix != ".zip" or output.is_symlink():
        raise ValueError("output must be a local ZIP file")
    if any(os.environ.get(name) for name in ("GARGANTUA_CEF_ROOT", "GARGANTUA_CEF_BRIDGE_BUILD_ROOT")):
        raise ValueError("universal previews require architecture-specific build and SDK directories")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent, prefix=".universal-") as directory:
        work = Path(directory).resolve(strict=True)
        arm, intel = (build(work / cpu, cpu) for cpu in CPUS)
        app = work / "Gargantua.app"
        merge(arm, intel, app)
        archive = work / "Gargantua.zip"
        run("ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app, archive)
        unpacked = work / "unpacked"
        run("ditto", "-x", "-k", archive, unpacked)
        run(VERIFY, unpacked / app.name, "preview")
        run("python3", "-B", ROOT / "scripts/test-packaged-services.py", unpacked / app.name)
        os.replace(archive, output)
    print(output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    package(parser.parse_args().output.absolute())

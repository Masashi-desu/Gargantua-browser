#!/usr/bin/env python3
"""Check engine pins offline. Explicit --upstream stages metadata, never binaries."""
import argparse
import json
from pathlib import Path
import re
from urllib.parse import quote
from urllib.request import urlopen
from xml.etree import ElementTree as XML

ROOT = Path(__file__).resolve().parents[2]
CEF = "https://cef-builds.spotifycdn.com/"
GECKO = "https://maven.mozilla.org/maven2/org/mozilla/geckoview/geckoview/"
TARGETS = {
    "macOS": {"arm64": "macosarm64", "x86_64": "macosx64"},
    "desktop": {key: key for key in ("windows64", "windowsarm64", "linux64", "linuxarm64")},
}
VERSION = re.compile(r"([0-9]+\.[0-9]+\.[0-9]+)\+g[a-f0-9]+\+chromium-([0-9]+(?:\.[0-9]+){3})")
GECKO_VERSION = re.compile(r"[0-9]+\.[0-9]+(?:\.[0-9]+)?\.[0-9]{14}")


def require(condition, detail):
    if not condition:
        raise ValueError(detail)


def read(url, limit):
    with urlopen(url, timeout=30) as response:
        require(response.geturl() == url, "Unexpected metadata redirect")
        result = response.read(limit + 1)
    require(0 < len(result) <= limit, "Invalid metadata length")
    return result.decode("utf-8")


def digest(text):
    require(re.fullmatch("[a-f0-9]{64}", text), "Invalid SHA-256")
    return text


def numbers(version):
    return tuple(map(int, version.split(".")))


def order(version):
    parsed = VERSION.fullmatch(version)
    require(parsed, f"Invalid CEF version {version}")
    return numbers(parsed[2]), numbers(parsed[1])


def archive(version, platform):
    flavor = "" if platform.startswith("macos") else "_minimal"
    name = f"cef_binary_{version}_{platform}{flavor}.tar.bz2"
    return name, CEF + quote(name)


def local_cef(family):
    manifest = json.loads((ROOT / family / "cef.version.json").read_text(encoding="utf-8"))
    if family == "macOS" and manifest["distribution"] == "gargantua-custom":
        print("macOS: custom provider, use make cef-manifest-verify and the custom CEF workflow")
        return None
    if family == "macOS":
        require(manifest["distribution"] == "upstream-binary", "Unknown macOS provider")
        digest(manifest["licenseSHA256"])
    version = manifest["cefVersion"]
    require(order(version)[0] == numbers(manifest["chromiumVersion"]), "Wrong Chromium version")
    require(manifest["platforms"].keys() == TARGETS[family].keys(), f"Wrong platform set for {family}")
    for key, platform in TARGETS[family].items():
        item = manifest["platforms"][key]
        require((item["archive"], item["url"]) == archive(version, platform), f"Wrong package for {key}")
        digest(item["sha256"])
    if family == "desktop":
        cmake = (ROOT / "desktop/CMakeLists.txt").read_text(encoding="utf-8")
        host = (ROOT / "desktop/supervisor/src/process.rs").read_text(encoding="utf-8")
        api = re.search(r"set\(api_version ([0-9]{5})\)", cmake)
        require(api and f'params["apiVersion"] != {api[1]}' in host, "Different CEF API versions in host and supervisor")
    return manifest


def stable(index, platform):
    versions = set()
    flavor = "standard" if platform.startswith("macos") else "minimal"
    for entry in index[platform]["versions"]:
        version = entry["cef_version"]
        match = VERSION.fullmatch(version)
        if entry["channel"] != "stable" or not match or entry["chromium_version"] != match[2]:
            continue
        name, _ = archive(version, platform)
        if any(item["type"] == flavor and item["name"] == name for item in entry["files"]):
            versions.add(version)
    return versions


def candidate(family, index, current):
    available = {key: stable(index, platform) for key, platform in TARGETS[family].items()}
    common = set.intersection(*available.values())
    require(common, f"No complete stable distribution for {family}")
    version = max(common, key=lambda v: (order(v), v))
    require(order(version) >= order(current["cefVersion"]), f"Refusing to downgrade {family}")
    for key, versions in available.items():
        newest = max(versions, key=lambda v: (order(v), v))
        if newest != version:
            print(f"{family}/{key}: {newest} available on only some targets")
    platforms = {}
    for key, platform in TARGETS[family].items():
        name, url = archive(version, platform)
        checksum = digest(read(url + ".sha256", 512).strip())
        platforms[key] = {"archive": name, "sha256": checksum, "url": url}
    return {**current, "cefVersion": version, "chromiumVersion": VERSION.fullmatch(version)[2],
            "platforms": platforms}


def local_gecko():
    build = (ROOT / "android/app/build.gradle.kts").read_text(encoding="utf-8")
    version = re.search(r'^val geckoVersion = "([^"]+)"$', build, re.M)
    checksum = re.search(r'^val geckoSha256 = "([^"]+)"$', build, re.M)
    require(version and GECKO_VERSION.fullmatch(version[1]) and checksum, "Invalid Android engine pin")
    return {"version": version[1], "sha256": digest(checksum[1])}


def gecko_candidate(current):
    text = read(GECKO + "maven-metadata.xml", 2 << 20)
    require("<!" not in text, "Unexpected XML declaration")
    root = XML.fromstring(text)
    group, artifact = "org.mozilla.geckoview", "geckoview"
    require(root.findtext("groupId") == group and root.findtext("artifactId") == artifact,
            "Unexpected GeckoView metadata")
    version = root.findtext("versioning/release", "")
    require(GECKO_VERSION.fullmatch(version), "Missing GeckoView release")
    require(numbers(version) >= numbers(current["version"]), "Refusing to downgrade GeckoView")
    module = json.loads(read(f"{GECKO}{version}/geckoview-{version}.module", 2 << 20))
    component = module["component"]
    require((component["group"], component["module"], component["version"]) == (group, artifact, version),
            "GeckoView module mismatch")
    name = f"geckoview-{version}.aar"
    hashes = {digest(f["sha256"]) for v in module["variants"] for f in v.get("files", [])
              if f["name"] == f["url"] == name}
    require(len(hashes) == 1, "Missing or inconsistent GeckoView AAR hash")
    return {"version": version, "sha256": hashes.pop()}


def compare(family, current, proposed, field):
    old, new = current[field], proposed[field]
    require(new != old or proposed == current, f"Upstream digest changed for pinned {family} {old}")
    print(f"{family}: {old} -> {new}" if old != new else f"{family}: {old} matches upstream")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--upstream", action="store_true", help="compare official release metadata over HTTPS")
    parser.add_argument("--stage", type=Path, help="write review copies into a new directory with --upstream")
    parser.add_argument("--component", choices=[*TARGETS, "android"], help="check just one build family")
    args = parser.parse_args()
    if args.stage and not args.upstream:
        parser.error("--stage requires --upstream")
    result, index = {}, None
    for family in [args.component] if args.component else [*TARGETS, "android"]:
        android = family == "android"
        current = local_gecko() if android else local_cef(family)
        if current is None:
            continue
        field = "version" if android else "cefVersion"
        if not args.upstream:
            print(f"{family}: {current[field]} OK")
            continue
        if android:
            proposed = gecko_candidate(current)
        else:
            if index is None:
                index = json.loads(read(CEF + "index.json", 32 << 20))
            proposed = candidate(family, index, current)
        compare(family, current, proposed, field)
        result["android.gecko.json" if android else f"{family}.cef.version.json"] = proposed
    if args.stage and result:
        args.stage.mkdir(parents=True, exist_ok=False)
        for name, data in result.items():
            (args.stage / name).write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
        print(f"Review candidates in {args.stage}. No build settings changed.")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, TypeError, KeyError, OSError, XML.ParseError) as error:
        raise SystemExit(f"Engine check failed: {error}") from error

"""Check the installed CEF bundle, including cross-builds, without running it."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import stat
import struct
import subprocess

MACHINES = {"linux64": 62, "linuxarm64": 183, "windows64": 0x8664, "windowsarm64": 0xAA64}


def require(value, message):
    if not value:
        raise ValueError(message)


def validate_binary(path: Path, platform: str):
    with path.open("rb") as binary:
        header = binary.read(64)
        if platform.startswith("windows"):
            require(header[:2] == b"MZ", path)
            binary.seek(struct.unpack_from("<I", header, 60)[0])
            signature, machine = struct.unpack("<4sH", binary.read(6))
            require(signature == b"PE\0\0", path)
        else:
            require(header[:6] == b"\x7fELF\x02\x01", path)
            machine = struct.unpack_from("<H", header, 18)[0]
            mode = path.stat().st_mode
            require(mode & stat.S_IXUSR and not mode & (stat.S_ISUID | stat.S_ISGID), path)
    require(machine == MACHINES[platform], f"Wrong architecture in {path}")


def verify(root: Path, platform: str):
    manifest = (Path(__file__).resolve().parents[1] / "cef.version.json").read_bytes()
    require((root / "cef.version.json").read_bytes() == manifest, "Wrong engine manifest")
    require(platform in json.loads(manifest)["platforms"], platform)
    binaries = ["gargantua", "gargantua-sync", "gargantua-host", "libcef.so",
                "gargantua-design", "libgargantua_ui.so"]
    files = ["licenses/cef/LICENSE.txt", "licenses/cef/CREDITS.html", "locales/ja.pak",
             "locales/en-US.pak", "icudtl.dat", "resources.pak", "v8_context_snapshot.bin"]
    if platform.startswith("windows"):
        binaries = ["gargantua.exe", "gargantua-sync.exe", "gargantua-host.exe", "gargantua-host.dll",
                    "libcef.dll", "chrome_elf.dll", "gargantua-design.exe", "gargantua_ui.dll"]
        require(b"RunWinMain\0" in (root / "gargantua-host.dll").read_bytes(), "Missing CEF entry")
    else:
        files.extend(["share/applications/gargantua.desktop", "share/apparmor/gargantua.apparmor",
                      "share/icons/hicolor/scalable/apps/gargantua.svg"])
        dynamic = subprocess.check_output(["readelf", "-d", root / "gargantua-host"], text=True)
        paths = [line for line in dynamic.splitlines() if "(RPATH)" in line or "(RUNPATH)" in line]
        require(len(paths) == 1 and paths[0].rstrip().endswith("[$ORIGIN]"), paths)
    for name in files + binaries:
        item = root / name
        require(item.is_file() and not item.is_symlink() and item.stat().st_size > 0, item)
    for name in binaries:
        validate_binary(root / name, platform)
    print(f"PASS {platform}  {json.loads(manifest)['cefVersion']}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("root", type=Path)
    parser.add_argument("platform", choices=sorted(MACHINES))
    options = parser.parse_args()
    verify(options.root, options.platform)

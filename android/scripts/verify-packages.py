#!/usr/bin/env python3
"""Validate the assembled Android packages, including Gecko's native dependencies."""
import argparse
import os
from pathlib import Path
import struct
import subprocess
from zipfile import ZipFile

OUTPUTS = Path(__file__).resolve().parents[1] / "app/build/outputs"
MACHINES = {"arm64-v8a": 183, "x86_64": 62}
PAGE = 16 * 1024


def check_elf(archive, name, abi):
    # The NDK produces little-endian ELF64 shared objects. Read the program
    # headers in place, without extracting hundreds of megabytes per package.
    with archive.open(name) as binary:
        header = binary.read(64)
        if (len(header) != 64 or header[:6] != b"\x7fELF\x02\x01"
                or struct.unpack_from("<HH", header, 16) != (3, MACHINES[abi])):
            raise ValueError(f"Wrong ELF type or architecture in {name}")
        offset = struct.unpack_from("<Q", header, 32)[0]
        size, count = struct.unpack_from("<HH", header, 54)
        if size != 56 or offset + size * count > archive.getinfo(name).file_size:
            raise ValueError(f"Invalid program header table in {name}")
        binary.seek(offset)
        loads = 0
        for _ in range(count):
            kind, _, position, address, _, _, _, alignment = struct.unpack("<II6Q", binary.read(size))
            if kind == 1:  # PT_LOAD
                loads += 1
                if alignment < PAGE or alignment & (alignment - 1) or (address - position) % alignment:
                    raise ValueError(f"Invalid load segment alignment in {name}")
        if not loads:
            raise ValueError(f"Missing load segments in {name}")


def check_archive(path, prefix):
    with ZipFile(path) as archive:
        names = archive.namelist()
        if len(set(names)) != len(names) or archive.testzip() is not None:
            raise ValueError(f"Duplicate or corrupt entries in {path}")
        if prefix is None:  # Android instrumentation package
            return
        libraries = {abi: set() for abi in MACHINES}
        for name in names:
            if name.startswith(prefix) and name.endswith(".so"):
                abi, library = name[len(prefix):].split("/")
                if abi not in libraries:
                    raise ValueError(f"Unexpected ABI in {name}")
                check_elf(archive, name, abi)
                libraries[abi].add(library)
        for abi, files in libraries.items():
            if not {"libgargantua_android.so", "libxul.so"} <= files:
                raise ValueError(f"Missing JNI or GeckoView libraries for {abi} in {path}")
            print(f"PASS {path.name} {abi}  {len(files)} native libraries, 16 KB pages")
        return libraries


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apk", type=Path, default=OUTPUTS / "apk/debug/app-debug.apk")
    parser.add_argument("--test-apk", type=Path, default=OUTPUTS / "apk/androidTest/debug/app-debug-androidTest.apk")
    parser.add_argument("--bundle", type=Path, default=OUTPUTS / "bundle/release/app-release.aab")
    args = parser.parse_args()
    if not os.getenv("ANDROID_HOME"):
        parser.error("Set ANDROID_HOME to the SDK directory")
    tools = Path(os.environ["ANDROID_HOME"]) / "build-tools/37.0.0"
    for apk in (args.apk, args.test_apk):
        subprocess.run([tools / "apksigner", "verify", apk], check=True)
        subprocess.run([tools / "zipalign", "-c", "-P", "16", "4", apk], check=True)
    check_archive(args.test_apk, None)
    debug = check_archive(args.apk, "lib/")
    release = check_archive(args.bundle, "base/lib/")
    if debug != release:
        raise ValueError("Different native libraries in the APK and the release bundle")
    print("PASS APK signatures, ZIP alignment, integrity and native library sets")


if __name__ == "__main__":
    main()

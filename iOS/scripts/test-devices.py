#!/usr/bin/env python3
"""Exercise the same application on disposable iPhone and iPad simulators."""
from __future__ import annotations

import argparse
from contextlib import closing
import json
from pathlib import Path
import platform
import sqlite3
import subprocess
import tempfile
import time
from uuid import UUID, uuid4

ROOT = Path(__file__).resolve().parents[1]
SIM = ["xcrun", "simctl"]


def output(*args):
    return subprocess.check_output([*SIM, *args], text=True).strip()


def select(family: str):
    candidates = json.loads(output("list", "runtimes", "-j"))["runtimes"]
    systems = [r for r in candidates if r["isAvailable"] and r["platform"] == "iOS"
               and platform.machine() in r["supportedArchitectures"]]
    for runtime in sorted(systems, key=lambda r: tuple(map(int, r["version"].split("."))), reverse=True):
        for device in runtime["supportedDeviceTypes"]:
            if device["name"].startswith(family):
                return device, runtime["identifier"]
    raise SystemExit(f"Install the iOS Simulator runtime for {family} in Xcode.")


def first_tab(database: Path):
    if database.is_file():
        with closing(sqlite3.connect(database.as_uri() + "?mode=ro", uri=True, timeout=1)) as db:
            if db.execute("PRAGMA user_version").fetchone()[0] == 0:
                return None
            rows = db.execute("SELECT profiles.id, tabs.id FROM profiles JOIN tabs "
                              "ON tabs.profile_id=profiles.id").fetchall()
            if len(rows) == 1 and db.execute("SELECT COUNT(*) FROM history").fetchone()[0] == 0:
                return rows[0]
    return None


def test_archive(uid: str, archive: Path):
    app_id = "org.gargantua.browser.mobile"
    with tempfile.TemporaryDirectory(prefix="gargantua-ios-preview-") as work:
        app = Path(work) / "GargantuaMobile.app"
        subprocess.run(["ditto", "-x", "-k", archive, work], check=True)
        subprocess.run(["codesign", "--verify", "--strict", app], check=True)
        if (app / "PlugIns").exists() or (app / "GargantuaMobile.debug.dylib").exists():
            raise RuntimeError("Expected a Release build without XCTest")
        output("install", uid, app)
    data = Path(output("get_app_container", uid, app_id, "data"))
    db = data / "Library/Application Support/Gargantua/Browser.sqlite3"
    previous = None
    for _ in range(2):
        pid = int(output("launch", uid, app_id).split(":")[-1])
        limit = time.monotonic() + 40
        while time.monotonic() < limit:
            current = first_tab(db)
            if current:
                break
            time.sleep(0.2)
        else:
            raise RuntimeError("The packaged app did not create its first profile and tab")
        time.sleep(1)
        if (int(output("launch", uid, app_id).split(":")[-1]) != pid or first_tab(db) != current or
                (previous is not None and previous != current)):
            raise RuntimeError("App exited or changed the initial profile or tab during relaunch")
        previous = current
        output("terminate", uid, app_id)
    print("PASS: packaged simulator app created and reopened a single profile and tab", flush=True)


def exercise(family: str, archive):
    device, version = select(family)
    name = f"Gargantua-{family}-{uuid4()}"
    uid = str(UUID(output("create", name, device["identifier"], version))).upper()
    print("Testing", device["name"], version, uid, flush=True)
    try:
        subprocess.run([*SIM, "bootstatus", uid, "-b"], check=True, timeout=300)
        if archive:
            test_archive(uid, archive)
        else:
            subprocess.run(["make", "test", f"UDID={uid}"], cwd=ROOT, check=True)
    finally:
        subprocess.run([*SIM, "shutdown", uid], check=False)
        subprocess.run([*SIM, "delete", uid], check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("families", nargs="*", metavar="iPhone|iPad")
    parser.add_argument("--archive", type=Path, help="Verify a packaged Simulator app instead of XCTest")
    args = parser.parse_args()
    if not set(args.families) <= {"iPhone", "iPad"}:
        parser.error("Expected iPhone or iPad")
    if args.archive and not args.archive.is_file():
        parser.error("Missing simulator archive")
    for family in args.families or ["iPhone", "iPad"]:
        exercise(family, args.archive)

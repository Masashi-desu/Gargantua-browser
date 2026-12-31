"""Exercise real Noise sockets in a disposable Linux network namespace only."""
import base64
import contextlib
import json
import hashlib
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
import uuid

import open_providers
from sync_smoke import core, register

LAN = "192.168.56.17"
VPN = "100.108.22.35"


def free(address):
    with socket.socket() as probe:
        probe.settimeout(0.5)
        return probe.connect_ex((address, 54182)) != 0


def exercise(binary, directory):
    home = Path(directory)
    os.environ["HOME"] = directory
    os.environ["GARGANTUA_CODEX"] = str(Path(__file__).resolve().with_name("harness_fixture.py"))
    os.environ["GARGANTUA_GROK"] = str(Path(__file__).resolve().with_name("grok_fixture.py"))
    os.environ["GARGANTUA_OPENCODE"] = str(Path(__file__).resolve().with_name("opencode_fixture.py"))
    (home / ".test-harness").touch()
    # Never use a developer's real desktop Trash, even with XDG overrides.
    trash = home / ".local" / "share" / "Trash"
    os.environ["XDG_DATA_HOME"] = str(trash.parent)
    folder = home / "Projects"
    folder.mkdir()
    (home / ".ssh").mkdir()
    (home / ".ssh" / "config").write_text("do not share")
    (home / "Library").mkdir()
    (home / "credential.pem").write_text("do not share")
    (home / "linked").symlink_to(folder)
    (home / "public.txt").write_text("home only")
    with contextlib.ExitStack() as stack:
        hosts = stack.enter_context(contextlib.ExitStack())
        db = home / ".profile"
        db.mkdir(mode=0o700)

        def start_pc():
            return hosts.enter_context(core(binary, "--database", db / "Browser.sqlite3"))

        pc = start_pc()
        phone, other = [stack.enter_context(core(binary, "--memory")) for _ in range(2)]
        secret = pc("sync.key")["key"]
        cards = {phone: {}, other: {}}
        peers = {}
        keys = {}
        links = {}

        def exchange(device):
            for client in ([phone, other] if device == pc else [device]):
                files = cards[client]
                connection = dict(key=secret, link=links[client]["id"]) if device == pc else dict(key=keys[client])
                update = device("sync.files.exchange", **connection, files=list(files.values()),
                                deviceName=peers[device][0])
                if update["payload"]:
                    files[update["fileName"]] = update

        profiles = {
            client: client("profile.create", name="Agent", engineId="org.gargantua.engine.chromium")["id"]
            for client in (phone, other)
        }

        def agent(device, kind="list", denied=False, provider="codex", **params):
            profile = profiles[device]
            started = device("harness.start", key=keys[device], peer=peers[pc][1], profileId=profile,
                             request=dict(provider=provider, action=dict(kind=kind, **params)))
            deadline = time.monotonic() + 40
            while time.monotonic() < deadline:
                response = device("harness.poll", ticket=started["ticket"], profileId=profile,
                                  expected_error="Denied" if denied else None)
                if denied and response.get("error") == "Denied":
                    return
                if response.get("result") is not None:
                    assert not denied, "Unexpected agent access"
                    return response["result"]
                time.sleep(0.01)
            raise TimeoutError("Agent request did not finish")

        def fetch(peer, query, error=None):
            started = peer("sync.files.start", key=keys[peer], peer=peers[pc][1], query=query, expected_error=error)
            if error and started.get("error") == error:
                return
            ticket = started["ticket"]
            deadline = time.monotonic() + 40
            while time.monotonic() < deadline:
                response = peer("sync.files.poll", ticket=ticket, expected_error=error)
                if error and response.get("error") == error:
                    return
                if response.get("result") is not None:
                    assert not error, "Unexpectedly read data without permission"
                    return response["result"]
                time.sleep(0.01)
            raise TimeoutError("Device transfer did not finish")

        for device, name in [(pc, "PC"), (phone, "Phone"), (other, "Not authorized")]:
            if device != pc:
                links[device], keys[device] = register(pc, secret, device, name)
            state = device("sync.files.configure", key=secret if device == pc else keys[device],
                           enabled=True, deviceName=name)
            peers[device] = name, state["code"]
            if device != pc:
                exchange(device)
        exchange(pc)
        assert pc("sync.files.grant", key=secret, peer=peers[phone][1],
                  path=str(home), expected_error="ConfirmHome") == {"error": "ConfirmHome"}
        for params in ({}, {"home": True}, {"writable": True}, {"home": True, "writable": True},
                       {"home": True, "writable": True, "path": str(folder)}):
            pc("sync.files.trust", key=secret, peer=peers[phone][1], expected_error="Denied", **params)
        pc("sync.files.grant", key=secret, peer=peers[phone][1], path=str(folder),
           writable="false", expected_error="InvalidSyncData")
        assert free(LAN) and free(VPN), "A listener was opened before consent"
        grant = pc("sync.files.grant", key=secret, peer=peers[phone][1], path=str(folder))
        assert {r["network"] for r in grant["routes"]} == {"lan", "vpn"}
        assert not grant["grants"][0]["home"]
        for peer in (pc, phone, other):
            exchange(peer)
        agent(phone, denied=True)
        agent(other, denied=True)
        agent(phone, provider="grok", denied=True)
        assert not (home / ".test-events").exists()
        assert not (home / ".test-grok-events").exists()
        roots = fetch(phone, {})
        assert roots["network"] == "lan"
        items = roots["page"]["entries"]
        assert [e["name"] for e in items] == ["Projects"]
        shared = items[0]["share"]
        assert not items[0].get("writable")
        fetch(phone, {"share": shared, "parts": ["new"], "write": {"kind": "createFolder"}}, "PeerReadOnly")
        assert not (folder / "new").exists()
        fetch(other, {}, "Denied")
        fetch(other, {"share": shared}, "Denied")
        fetch(phone, {"share": shared, "parts": ["..", "public.txt"]}, "Denied")
        pages = folder / "pages"
        pages.mkdir()
        for i in range(271):
            (pages / f"row-{i:03}").touch()
        query = {"share": shared, "parts": ["pages"]}
        listing = fetch(phone, query)["page"]
        assert listing["more"]
        continuation = dict(query, offset=len(listing["entries"]), version=listing["version"])
        following = fetch(phone, continuation)["page"]
        assert not following["more"]
        assert [e["name"] for e in listing["entries"] + following["entries"]] == sorted(os.listdir(pages))
        (pages / "another").touch()
        fetch(phone, continuation, "PeerChanged")
        data = bytes(range(256)) * 4700
        (folder / "新しい資料.bin").write_bytes(data)
        entry = {"share": shared, "parts": ["新しい資料.bin"]}
        first = fetch(phone, entry)["page"]
        rest = dict(entry, offset=1024*1024, version=first["version"])
        second = fetch(phone, rest)["page"]
        assert base64.b64decode(first["data"]) + base64.b64decode(second["data"]) == data
        # Exercise real file offsets above 32 bits without filling the test disk.
        after_4g = (1 << 32) + 13
        with (folder / "large-sparse.bin").open("xb") as stream:
            stream.seek(after_4g)
            stream.write(b"end")
        sparse = {"share": shared, "parts": ["large-sparse.bin"]}
        start = fetch(phone, sparse)["page"]
        assert start["size"] == after_4g + 3
        end = fetch(phone, dict(sparse, offset=after_4g, version=start["version"]))["page"]
        assert base64.b64decode(end["data"]) == b"end"
        print("PASS: read a sparse file across the 4 GiB offset")
        wide = pc("sync.files.grant", key=secret, peer=peers[other][1], home=True)
        agent(other, denied=True)
        agent(other, provider="grok", denied=True)
        agent(other, provider="opencode", denied=True)
        other_grant = next(g for g in wide["grants"] if g["home"])
        home_query = {"share": other_grant["id"]}
        visible = fetch(other, home_query)["page"]["entries"]
        assert {e["name"] for e in visible} == {"Projects", "public.txt"}
        fetch(phone, home_query, "Denied")
        # An overlapping permission is independent. The old share ID stops
        # working even when the same file is reachable through the home grant.
        both = pc("sync.files.grant", key=secret, peer=peers[phone][1], home=True)
        personal = next(g for g in both["grants"] if g["home"] and g["peer"] == peers[phone][1])
        assert len(fetch(phone, {})["page"]["entries"]) == 2
        pc("sync.files.revoke", key=secret, id=shared)
        fetch(phone, rest, "Denied")
        nested = {"share": personal["id"], "parts": ["Projects", "新しい資料.bin"]}
        assert fetch(phone, nested)["page"]["size"] == len(data)
        pc("sync.files.revoke", key=secret, id=personal["id"])
        fetch(phone, nested, "Denied")
        fetch(phone, {}, "Denied")
        assert fetch(other, home_query)["page"]["kind"] == "directory"
        pc("sync.files.reset")
        assert free(LAN) and free(VPN)

        def upload(peer, query, offset, chunk, last, transfer=None, error=None):
            action = {"kind": "upload", "data": base64.b64encode(chunk).decode(),
                      "last": last, "transfer": transfer or str(uuid.uuid4())}
            result = fetch(peer, dict(query, write=action, offset=offset), error)
            if not error:
                assert result["page"] == {"kind": "written", "offset": offset + len(chunk)}
                return result["network"]

        def restart_pc():
            nonlocal pc
            previous = peers.pop(pc)
            hosts.close()
            assert free(LAN) and free(VPN)
            pc = start_pc()
            peers[pc] = previous
            state = pc("sync.files.state", key=secret)
            assert state["code"] == previous[1]
            return state

        token = peers[phone][1]

        def register_phone():
            return pc("sync.files.trust", key=secret, peer=token, home=True, writable=True, external=True)["grants"][0]["id"]

        first_id = register_phone()
        assert first_id == register_phone()
        pc("sync.files.pause")
        assert free(LAN) and free(VPN)
        assert pc("sync.files.state", key=secret)["grants"][0]["id"] == first_id
        pc("sync.files.grant", key=secret, peer=peers[other][1], path=str(folder), writable=True)
        assert len(pc("sync.files.state", key=secret)["grants"]) == 2
        exchange(pc)
        restored = restart_pc()["grants"]
        assert len(restored) == 1 and restored[0]["trusted"] and restored[0]["writable"]
        root = restored[0]["id"]
        assert root == first_id
        assert fetch(phone, {})["page"]["entries"][0]["writable"]
        fetch(other, {}, "Denied")
        manager = pc("profile.create", name="Host", engineId="org.gargantua.engine.chromium")["id"]
        pc("harness.configure", profileId=manager, provider="codex", confirmed=True,
           preferences=dict(visibility={"other.1": False}, model="test-model"))
        assert agent(phone)["error"] == "disabled"
        pc("harness.configure", profileId=manager, provider="codex", confirmed=True, options=dict(enabled=True))
        menu = agent(phone)
        assert menu["models"] == [dict(id="test-model", name="Codex Default")]
        assert menu["defaultModel"] == "test-model" and "preferences" not in menu
        project = menu["projects"][0]
        stale = dict(session="chat", project=project["id"], model="other.1", text="switch")
        assert agent(phone, "send", **stale)["error"] == "invalidModel"
        pc("harness.configure", profileId=manager, provider="codex", confirmed=True, preferences={})
        assert [m["id"] for m in agent(phone)["models"]] == ["test-model", "other.1"]
        assert project["name"] == "Projects" and project["sessions"][0]["id"] == "chat"
        assert agent(phone, "read", session="chat")["messages"][0]["text"] == "prior"
        live = agent(phone, "read", session="active")
        assert live["observing"] and live["turn"] == "last" and not live["approval"]
        assert agent(phone, "send", session="active", project=project["id"], text="overlap")["error"] == "busy"
        assert "thread/resume" not in (home / ".test-events").read_text()
        agent(other, denied=True)
        prompt = dict(session="chat", project=project["id"], text="fixture")
        approval = agent(phone, "send", **prompt)["approval"]
        assert "pwd" in approval["description"]
        agent(phone, "decide", session="chat", approval=approval["id"], accept=True)
        for _ in range(90):
            result = agent(phone, "read", session="chat")
            if not result["turn"]:
                break
            time.sleep(.02)
        assert [m["text"] for m in result["messages"]] == ["prior", "fixture", "received"]
        assert agent(phone, "decide", session="chat", approval=approval["id"], accept=True)["error"] == "denied"
        print("PASS: a temporary file grant cannot access Codex, personal trust allows chat and one-shot approval")
        def grok_prompt():
            menu = agent(phone, provider="grok")
            assert menu["models"] == [dict(id="test-model", name="Grok Default"), dict(id="other.1", name="Second")]
            assert "private provider output" not in str(menu) and "rules" not in menu
            project = menu["projects"][0]
            assert project["sessions"][0]["title"] == "Build"
            current = agent(phone, "read", provider="grok", session="chat")
            assert current["messages"][0]["text"] == "grok prior"
            waiting = agent(phone, "send", provider="grok", project=project["id"], session="chat",
                            text="fixture", model="other.1")
            for _ in range(90):
                if waiting["approval"]:
                    break
                time.sleep(.02)
                waiting = agent(phone, "read", provider="grok", session="chat")
            assert waiting["turn"] and "pwd" in waiting["approval"]["description"]
            return waiting

        assert agent(phone, provider="grok")["error"] == "disabled"
        pc("harness.configure", profileId=manager, provider="grok", confirmed=True, options=dict(enabled=True))
        pending = grok_prompt()
        assert "session/set_config_option" in (home / ".test-grok-events").read_text()
        print("PASS: peer model menus, stale model rejection and Grok selection without disclosing local settings")
        agent(phone, "decide", provider="grok", session="chat", approval=pending["approval"]["id"], accept=True)
        for _ in range(90):
            result = agent(phone, "read", provider="grok", session="chat")
            if not result["turn"]:
                break
            time.sleep(.02)
        assert [m["text"] for m in result["messages"]] == ["grok prior", "fixture", "received"]
        assert agent(phone, "decide", provider="grok", session="chat",
                     approval=pending["approval"]["id"], accept=True)["error"] == "denied"
        print("PASS: Grok Build shares personal trust, isolates sessions and exposes one-shot approval only")
        assert agent(phone, provider="opencode")["error"] == "disabled"
        open_providers.enable(pc, manager)
        for key, models in open_providers.CATALOGS.items():
            remote = agent(phone, provider="opencode")
            options = {item["id"]: item for item in remote["models"]}
            assert all(options[m]["llmProvider"]["id"] == key for m in models)
            assert all(key not in options[m]["name"].lower() for m in models)
            assert open_providers.test_key(key) not in str(remote) and "connections" not in remote and "integrations" not in remote
            project_id = remote["projects"][0]["id"]
            args = dict(provider="opencode", project=project_id, session="saved")
            assert agent(phone, "send", **args, model="unknown/fake", text="must not send")["error"] == "invalidModel"
            waiting = agent(phone, "send", **args, model=models[1], text="from phone")
            assert waiting["model"] == models[1]
            for _ in range(90):
                waiting = agent(phone, "read", provider="opencode", session="saved")
                if not waiting["turn"]:
                    break
                time.sleep(.02)
            assert waiting["messages"][-1] == dict(role="assistant", text=key + " reply")
        print("PASS: trusted peers switch models within one OpenCode session without copying credentials")
        events = home / ".test-events"
        sent = events.read_text().splitlines().count("turn/start")
        lost = agent(phone, "send", **dict(prompt, text="drop-reply"))
        assert lost["error"] == "unconfirmed"
        assert agent(phone)["projects"][0]["id"] == project["id"]
        assert events.read_text().splitlines().count("turn/start") == sent + 1
        print("PASS: losing the app-server reply does not replay a prompt or prevent reconnect")
        note = {"share": root, "parts": ["public.txt"]}
        original = fetch(phone, note)["page"]
        upload(other, note, 0, b"outside", True, error="Denied")
        upload(phone, note, 0, b"clobber", True, error="PeerExists")
        edit = dict(note, version=original["version"])
        upload(phone, edit, 0, b"edited", True)
        upload(phone, edit, 0, b"stale", True, error="PeerChanged")
        assert (home / "public.txt").read_bytes() == b"edited"

        def change(parts, kind, error=None, **fields):
            query = {"share": root, "parts": parts}
            listing = fetch(phone, dict(query, parts=parts[:-1]))["page"]
            query["version"] = next(e["version"] for e in listing["entries"] if e["name"] == parts[-1])
            query["write"] = dict(kind=kind, transfer=str(uuid.uuid4()), **fields)
            while True:
                result = fetch(phone, query, error)
                if error:
                    return
                page = result["page"]
                if page["kind"] == "written":
                    return
                assert page["kind"] == "working"
                query["offset"] = page["offset"]

        change(["public.txt"], "copy", destination={"share": root, "parts": ["Projects", "控え.txt"]})
        change(["Projects", "控え.txt"], "rename", name="別名.txt")
        change(["Projects", "別名.txt"], "move", destination={"share": root, "parts": ["別名.txt"]})
        assert (home / "別名.txt").read_bytes() == (home / "public.txt").read_bytes()
        assert not (folder / "控え.txt").exists() and not (folder / "別名.txt").exists()
        # A failed system trash request must leave the item in place.
        trash.parent.mkdir(parents=True, exist_ok=True)
        trash.write_text("not a directory")
        change(["別名.txt"], "trash", "PeerTrashUnavailable")
        assert (home / "別名.txt").read_bytes() == b"edited"
        second_disk = Path("/dev/shm")
        cross_volume = (second_disk.is_dir() and second_disk.stat().st_dev != home.stat().st_dev
                        and os.access(second_disk, os.W_OK))
        if cross_volume:
            with tempfile.TemporaryDirectory(prefix="GargantuaVolume", dir=second_disk) as volume:
                output = Path(volume)
                grants = pc("sync.files.grant", key=secret, peer=token, path=volume, writable=True)["grants"]
                mount = next(g["id"] for g in grants if g["name"] == output.name)
                target = {"share": mount, "parts": ["retained.txt"]}
                change(["別名.txt"], "move", "PeerCopiedOnly", destination=target)
                assert (home / "別名.txt").read_bytes() == (output / "retained.txt").read_bytes() == b"edited"
                trash.unlink()
                source = home / "cross"
                (source / "sub").mkdir(parents=True)
                child = source / "sub" / "child"
                child.write_text("old")
                target["parts"] = ["moved"]
                stamp = fetch(phone, {"share": root, "parts": ["cross"]})["page"]["version"]
                transfer = str(uuid.uuid4())
                move = dict(share=root, parts=["cross"], version=stamp,
                            write=dict(kind="move", transfer=transfer, destination=target))
                first = fetch(phone, move)["page"]
                assert first["kind"] == "working"
                child.write_text("another version")
                fetch(phone, dict(move, offset=first["offset"]), "PeerChanged")
                assert child.is_file() and not (output / "moved").exists()
                assert not list(output.glob(".gargantua-*.part"))
                (source / ".private").touch()
                change(["cross"], "move", "PeerProtectedContents", destination=target)
                (source / ".private").unlink()
                change(["cross"], "move", destination=target)
                assert not source.exists() and (output / "moved/sub/child").read_text() == "another version"
                assert (trash / "files/cross/sub/child").read_text() == "another version"
                pc("sync.files.revoke", key=secret, id=mount)
                print("PASS: cross-volume move, concurrent child edits, protected entries and failed recycling")
        else:
            trash.unlink()
        change(["別名.txt"], "trash")
        assert not (home / "別名.txt").exists()
        assert (trash / "files" / "別名.txt").read_bytes() == b"edited"
        info = (trash / "info" / "別名.txt.trashinfo").read_text()
        assert "[Trash Info]" in info and "Path=" in info and "DeletionDate=" in info
        change(["Projects", "pages"], "copy", destination={"share": root, "parts": ["pages"]})
        assert sorted(os.listdir(home / "pages")) == sorted(os.listdir(pages))
        change(["pages"], "trash")
        assert not (home / "pages").exists()
        assert sorted(os.listdir(trash / "files" / "pages")) == sorted(os.listdir(pages))
        print("PASS: PC copy, rename, move, unavailable trash, recoverable file and folder in isolated Trash")
        transfer = str(uuid.uuid4())
        pending = {"share": root, "parts": ["Projects", "partial"]}
        upload(phone, pending, 0, b"pending", False, transfer)
        assert not (folder / "partial").exists()
        pc("sync.files.forget", key=secret, peer=token)
        assert not list(folder.glob(".gargantua-*.part"))
        assert not restart_pc()["grants"] and free(LAN) and free(VPN)
        second_id = register_phone()
        assert second_id != root
        fetch(phone, note, "Denied")
        pc("sync.files.revoke", key=secret, id=second_id)
        assert not restart_pc()["grants"] and free(LAN) and free(VPN)
        register_phone()
        pc("sync.files.reset")
        assert not restart_pc()["grants"] and free(LAN) and free(VPN)
        register_phone()
        pc("sync.files.pause")
        pc("sync.files.configure", key=secret, enabled=False)
        assert free(LAN) and free(VPN)
        pc("sync.files.configure", key=secret, enabled=True, deviceName="PC")
        exchange(pc)
        assert not restart_pc()["grants"] and free(LAN) and free(VPN)
        print("PASS: explicit trust, temporary expiry, create-only, stale edit, forget, reset and disable")

        # Occupy the LAN port only. The same host must still be accessible from
        # the cached card over its VPN address, without a new cloud cycle.
        with socket.socket() as reserved:
            reserved.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            reserved.bind((LAN, 54182))
            reserved.listen()
            refreshed = pc("sync.files.grant", key=secret, peer=peers[phone][1], path=str(folder), writable=True)
            assert [r["network"] for r in refreshed["routes"]] == ["vpn"]
            roots = fetch(phone, {})
            assert roots["network"] == "vpn"
            agent(phone, denied=True)
            over_vpn = dict(entry, share=roots["page"]["entries"][0]["share"])
            head = fetch(phone, over_vpn)
            tail = fetch(phone, dict(over_vpn, offset=1024*1024, version=head["page"]["version"]))
            assert head["network"] == tail["network"] == "vpn"
            assert base64.b64decode(head["page"]["data"]) + base64.b64decode(tail["page"]["data"]) == data
            directory_query = {"share": over_vpn["share"], "parts": ["新規"]}
            assert fetch(phone, dict(directory_query, write={"kind": "createFolder"}))["network"] == "vpn"
            big = {"share": over_vpn["share"], "parts": ["新規", "large.dat"]}
            transfer = str(uuid.uuid4())
            sent = hashlib.sha256()
            offset = 0
            for i in range(18):
                chunk = bytes([i]) * (1024 * 1024 if i < 17 else 37)
                assert upload(phone, big, offset, chunk, i == 17, transfer) == "vpn"
                sent.update(chunk)
                offset += len(chunk)
            received = hashlib.sha256()
            request = big.copy()
            while True:
                page = fetch(phone, request)["page"]
                data = base64.b64decode(page["data"])
                received.update(data)
                request["offset"] = request.get("offset", 0) + len(data)
                request["version"] = page["version"]
                if request["offset"] >= page["size"]:
                    break
            assert request["offset"] == offset and received.digest() == sent.digest()
            print(f"PASS: VPN upload and download, {offset} bytes, identical content")
            action = dict(kind="copy", transfer=str(uuid.uuid4()),
                          destination={"share": big["share"], "parts": ["large-copy.dat"]})
            copy = dict(big, version=request["version"], write=action)
            count = 0
            while True:
                result = fetch(phone, copy)
                assert result["network"] == "vpn"
                if result["page"]["kind"] == "written":
                    break
                count += 1
                assert not (folder / "large-copy.dat").exists()
                copy["offset"] = result["page"]["offset"]
            assert count > 0
            with (folder / "large-copy.dat").open("rb") as saved:
                assert hashlib.file_digest(saved, "sha256").digest() == sent.digest()
            print("PASS: multi-batch PC-local copy over VPN")
        pc("sync.files.configure", key=secret, enabled=False)
        assert free(VPN)
        print("PASS: consent, isolated folders, home, exclusions, live updates, chunk reads, revocation, LAN to VPN")

        # Two independent channels with live grants. Never deliver the
        # revocation notice to the first client: the host must enforce it.
        pc("sync.files.configure", key=secret, enabled=True, deviceName="PC")

        def enroll(device, name):
            pending, key = register(pc, secret, device, name)
            keys[device] = key
            token = device("sync.files.configure", key=key, deviceName=name, enabled=True)["code"]
            card = device("sync.files.exchange", key=key, files=[], deviceName=name)
            pc("sync.files.exchange", key=secret, link=pending["id"], files=[card], deviceName="PC")
            pc("sync.files.trust", key=secret, peer=token, home=True, writable=True, external=True)
            host = pc("sync.files.exchange", key=secret, link=pending["id"], files=[card], deviceName="PC")
            device("sync.files.exchange", key=key, files=[card, host], deviceName=name)
            return pending

        first = enroll(phone, "Phone")
        second = enroll(other, "Tablet")
        assert first["id"] != second["id"] and keys[phone] != keys[other]
        assert len(restart_pc()["grants"]) == 2
        grant_id = fetch(phone, {})["page"]["entries"][0]["share"]
        assert fetch(other, {})["page"]["entries"]
        assert agent(phone)["projects"]
        assert agent(other)["projects"]
        waiting = agent(phone, "send", **prompt)
        assert waiting["turn"] and waiting["approval"]
        viewer = agent(other, "read", session="chat")
        assert viewer["observing"] and viewer["approval"] is None and not waiting["observing"]
        assert agent(other, "interrupt", session="chat", turn=waiting["turn"])["error"] == "denied"
        grok_waiting = grok_prompt()
        grok_viewer = agent(other, "read", provider="grok", session="chat")
        assert grok_viewer["observing"] and not grok_viewer["approval"]
        assert agent(other, "decide", provider="grok", session="chat",
                     approval=grok_waiting["approval"]["id"], accept=True)["error"] == "denied"
        target = {"share": grant_id, "parts": ["Projects", "interrupted.txt"]}
        upload(phone, target, 0, b"incomplete", False)
        assert list(folder.glob(".gargantua-*.part"))
        pc("sync.pair.revoke", key=secret, device=first["id"], code=first["code"])
        assert not list(folder.glob(".gargantua-*.part"))
        assert not (folder / "interrupted.txt").exists()
        agent(phone, denied=True)
        assert agent(other)["projects"]
        agent(phone, provider="grok", denied=True)
        assert agent(other, provider="grok")["projects"]
        agent(phone, provider="opencode", denied=True)
        assert agent(other, provider="opencode")["projects"]
        for _ in range(150):
            log = (home / ".test-events").read_text()
            grok_log = (home / ".test-grok-events").read_text()
            if "decline\nturn/interrupt" in log and "reject-once\nsession/cancel" in grok_log:
                break
            time.sleep(.02)
        assert "decline\nturn/interrupt" in log
        assert "reject-once\nsession/cancel" in grok_log
        print("PASS: deleting the sync key also rejects pending approvals and interrupts the revoked device's turn")
        fetch(phone, {}, "Denied")
        assert fetch(other, {})["page"]["entries"]
        assert len(restart_pc()["grants"]) == 1
        fetch(phone, {}, "Denied")
        assert fetch(other, {})["page"]["entries"]
        pc("sync.pair.revoke", key=secret, device=second["id"], code=second["code"])
        assert not restart_pc()["grants"] and free(LAN) and free(VPN)
        print("PASS: deleting one device key revokes live and persisted file access without client cooperation")


if __name__ == "__main__":
    if sys.platform != "linux" or os.geteuid() == 0 or {name for _, name in socket.if_nameindex()} != {"lo"}:
        raise SystemExit("Run as a non-root user in a loopback-only Linux network namespace")
    addresses = json.loads(subprocess.check_output(["ip", "-j", "address", "show", "lo"]))
    assert {LAN, VPN} <= {info["local"] for info in addresses[0]["addr_info"]}
    with tempfile.TemporaryDirectory(prefix="GargantuaTest") as root:
        exercise(sys.argv[1], root)

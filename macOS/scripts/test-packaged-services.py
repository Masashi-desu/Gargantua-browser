#!/usr/bin/env python3
"""Smoke-test the packaged server and its clients using only an isolated store."""
import argparse
import json
import os
from pathlib import Path
import select
import shutil
import subprocess
import tempfile
from urllib.parse import urlsplit

ENV = {key: os.environ[key] for key in ("HOME", "TMPDIR", "PATH") if key in os.environ}


def check(ok, message):
    if not ok:
        raise RuntimeError(message)


def mcp_profiles(binary, options, root):
    requests = [
        {"id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18",
         "capabilities": {}, "clientInfo": {"name": "package-test", "version": "1"}}},
        {"method": "notifications/initialized"},
        {"id": 2, "method": "tools/list"},
        {"id": 3, "method": "tools/call", "params": {"name": "gargantua_profile_list", "arguments": {}}},
    ]
    payload = "".join(json.dumps(dict(jsonrpc="2.0", **item)) + "\n" for item in requests)
    reply = subprocess.run([binary, *options, "--token-file", root / "automation-mcp-token"],
                           input=payload, env=ENV, cwd=root, text=True, stdout=subprocess.PIPE,
                           timeout=25, check=True)
    messages = [json.loads(line) for line in reply.stdout.splitlines()]
    check([r["id"] for r in messages] == [1, 2, 3], "MCP response order")
    check(messages[0]["result"]["serverInfo"]["name"] == "gargantua-local", "MCP handshake")
    names = {tool["name"] for tool in messages[1]["result"]["tools"]}
    check("gargantua_profile_list" in names and "gargantua_profile_create" not in names,
          "MCP read-only tools")
    return messages[2]["result"]["structuredContent"]["result"]


def serve(contents, root, expected=None):
    clients = contents / "SharedSupport/bin"
    server = contents / "Helpers/gargantua-agent-server"
    with subprocess.Popen([server, "--port", "0", "--root", root], env=ENV, cwd=root,
                          stdout=subprocess.PIPE, text=True) as process:
        try:
            check(select.select([process.stdout], [], [], 25)[0], "startup timed out")
            line = process.stdout.readline()
            check(line, "packaged server exited during startup")
            status = json.loads(line)
            url = urlsplit(status["endpoint"])
            check(url.scheme == "http" and url.hostname == "127.0.0.1" and url.port
                  and int(status["pid"]) == process.pid and status["mode"] == "isolated-headless",
                  "unexpected server address or process")
            for key, name in (("tokenFile", "automation-token"), ("mcpTokenFile", "automation-mcp-token")):
                token = Path(status[key])
                check(token == root / name and token.stat().st_mode & 0o777 == 0o600, "token isolation")
            options = ["--endpoint", status["endpoint"], "--instance-id", status["instanceID"]]

            def cli(*args):
                return json.loads(subprocess.check_output(
                    [clients / "gargantua", *options, "--token-file", root / "automation-token", "--json", *args],
                    cwd=root, env=ENV, text=True, timeout=20))

            if expected is None:
                expected = cli("profile", "create", "検証用")
                check(expected["name"] == "検証用" and not expected["ephemeral"], "new profile")
            check(cli("profile", "get", expected["id"]) == expected, "profile identity across restarts")
            profiles = cli("profile", "list")
            check(expected in profiles, "CLI profile list")
            check(mcp_profiles(clients / "gargantua-mcp", options, root) == profiles, "CLI and MCP state")
            cli("server", "stop")
            check(process.wait(timeout=12) == 0 and not (root / "automation.json").exists(),
                  "clean server shutdown")
            return expected
        finally:
            if process.poll() is None:
                process.kill()


def check_provider_package(contents):
    # The browser ships the adapters and artwork. The installed CLIs and
    # their configuration, credentials and sessions belong to the user.
    icons = contents / "Resources/ProviderIcons"
    expected = {f"{name}_{theme}.png" for name in ("codex", "grok", "opencode", "google", "groq", "openrouter")
                for theme in ("dark", "light")}
    check({p.name for p in icons.iterdir()} == expected, "unexpected provider resources")
    check(all(p.is_file() and not p.is_symlink() and p.read_bytes().startswith(b"\x89PNG\r\n\x1a\n")
              for p in icons.iterdir()), "invalid provider icon")
    excluded = {".codex", ".grok", ".opencode", "codex", "grok", "opencode", "auth.json", "config.toml",
                "opencode.json", "opencode.jsonc", "sessions", "history.jsonl", ".env"}
    check(not any(p.name.lower() in excluded for p in contents.rglob("*")), "local harness data in app")
    for relative in ("Helpers/gargantua-core", "Frameworks/libgargantua_ui.dylib",
                     "SharedSupport/bin/gargantua-design"):
        binary = (contents / relative).read_bytes()
        check(b"/.cargo/registry/src/" not in binary and os.fsencode(Path.home()) + b"/" not in binary,
              f"builder's home in release binary {relative}")
    help_text = subprocess.check_output([contents / "SharedSupport/bin/gargantua-design", "--help"],
                                        text=True, timeout=15, env=ENV)
    check("--profile UUID" in help_text and "mcp [--write]" in help_text, "design CLI entry point")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("app", type=Path)
    contents = parser.parse_args().app.resolve(strict=True) / "Contents"
    check_provider_package(contents)
    with tempfile.TemporaryDirectory(prefix="gargantua-package-") as directory:
        work = Path(directory).resolve(strict=True)
        root = work / "isolated"
        root.mkdir(mode=0o700)
        profile = serve(contents, root)
        serve(contents, root, profile)

        # A packaged server must fail closed when its own core is missing,
        # even if the checkout also contains a SwiftPM build.
        incomplete = work / "Incomplete.app/Contents/Helpers/gargantua-agent-server"
        incomplete.parent.mkdir(parents=True)
        shutil.copy2(contents / "Helpers" / incomplete.name, incomplete)
        rejected = subprocess.run([incomplete, "--root", work / "refused"], cwd=work, env=ENV,
                                  capture_output=True, timeout=15)
        check(rejected.returncode == 1 and not rejected.stdout, "missing embedded core must stop startup")
    print("PASS: isolated packaged Rust service, CLI, read-only MCP, restart, missing helper rejection")


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Offline, isolated OpenCode 2.7 CLI + ACP. Accepts a test marker, never a user's key."""
import json
import os
from pathlib import Path
import sys


CATALOGS = {
    "groq": ["groq/openai/gpt-oss-120b", "groq/openai/gpt-oss-20b"],
    "openrouter": [
        "openrouter/google/gemma-4-31b-it:free", "openrouter/google/gemma-4-26b-a4b-it:free",
        "openrouter/openai/gpt-oss-20b",
    ],
    "google": ["google/gemini-sample", "google/gemini-thinking"],
    "deepseek": ["deepseek/chat-v1", "deepseek/reasoner-v2"],
}
EFFORT = {"groq": "low", "openrouter": "none", "google": "high", "deepseek": "max"}
SERVER = "http://127.0.0.1:54321"
PAID = "openrouter/google/gemma-4-31b-it"
BUILTIN = ["opencode/example-free", "company/internal-v3"]
ALIAS = "openrouter/~deepseek/deepseek-latest"
REMOVED = "openrouter/obsolete"

def available(root):
    models = BUILTIN.copy()
    for service, choices in CATALOGS.items():
        if (root / service).exists():
            models += choices
            if service == "openrouter":
                models.extend([PAID, ALIAS])
    return models



def test_key(provider):
    prefixes = {"groq": "gsk_", "openrouter": "sk-or-v1-", "google": "AQ."}
    return prefixes.get(provider, "sk-") + "offline_fixture_placeholder"


def emit(**fields):
    print(json.dumps(dict(jsonrpc="2.0", **fields)), flush=True)


def acp(root, log):
    selected = {}
    pending = {}
    models = available(root)
    for line in sys.stdin:
        request = json.loads(line)
        method = request.get("method")
        params = request.get("params", {})
        session = params.get("sessionId")
        if method is None:
            session = request["id"]
            choice = request["result"]["outcome"]["optionId"]
            assert choice in ("once", "reject")
            log(choice)
            emit(id=pending.pop(session), result=dict(stopReason="end_turn"))
            continue
        log(method)
        assert "_meta" not in params
        if method == "initialize":
            result = dict(protocolVersion=1, agentCapabilities=dict(loadSession=True, sessionCapabilities=dict(list={})))
        elif method == "session/list":
            result = dict(sessions=[dict(sessionId=name, cwd=str(Path.home() / "Projects"), title=name)
                                    for name in ("saved", "foreign")])
        elif method in ("session/new", "session/load"):
            assert params["mcpServers"] == [] and Path(params["cwd"]) == Path.home() / "Projects"
            session = session or f"new{len(selected)}"
            selected[session] = dict(model=REMOVED if session == "foreign" else models[0], mode="build")
            result = dict(sessionId=session, configOptions=[dict(id="model", currentValue=selected[session]["model"])])
        elif method == "session/set_config_option":
            name, value = params["configId"], params["value"]
            assert name in ("model", "effort", "mode")
            if name == "model":
                assert value in models
            selected[session][name] = value
            if (root / "unexpected-switch").exists():
                selected[session]["model"] = REMOVED
            result = dict(configOptions=[dict(id=k, currentValue=v) for k, v in selected[session].items()])
        elif method == "session/prompt":
            prompt = params["prompt"][0]["text"]
            assert selected[session]["model"] in models and prompt != "must not send"
            provider = selected[session]["model"].split("/")[0]
            if prompt in ("quota", "billing"):
                status = 429 if prompt == "quota" else 402
                emit(id=request["id"], error=dict(code=-32603, message="sensitive error", data=dict(status=status)))
                continue
            if prompt == "approval":
                assert selected[session] == dict(model=CATALOGS[provider][1], mode="plan",
                                                 effort=EFFORT[provider])
                pending[session] = request["id"]
                emit(id=session, method="session/request_permission", params=dict(
                    sessionId=session, toolCall=dict(title="Execute", rawInput=dict(command="pwd")),
                    options=[dict(kind="allow_always", optionId="always"),
                             dict(kind="allow_once", optionId="once"),
                             dict(kind="reject_once", optionId="reject")]))
                continue
            emit(method="session/update", params=dict(
                sessionId=session, update=dict(sessionUpdate="agent_message_chunk",
                                               content=dict(type="text", text=provider + " reply"))))
            result = dict(stopReason="end_turn")
        elif method == "session/cancel":
            if session in pending:
                emit(id=pending.pop(session), result=dict(stopReason="cancelled"))
            continue
        else:
            raise AssertionError(method)
        emit(id=request["id"], result=result)


def main():
    home = Path.home()
    assert (home / ".test-harness").is_file()
    root = home / ".test-opencode"
    root.mkdir(exist_ok=True)
    assert os.environ["OPENCODE_DISABLE_PROJECT_CONFIG"] == "1"
    assert not {"GROQ_API_KEY", "OPENROUTER_API_KEY", "GOOGLE_API_KEY", "GEMINI_API_KEY", "DEEPSEEK_API_KEY",
                "OPENCODE_CONFIG", "OPENCODE_AUTH_CONTENT"} & os.environ.keys()
    config = json.loads(os.environ["OPENCODE_CONFIG_CONTENT"])
    assert "model" not in config and config["agents"]["title"]["disabled"]
    assert config["share"] == "disabled" and config["compaction"]["background"] is False
    args = sys.argv[1:]
    assert "providers" not in config, "OpenCode and the account determine model limits"
    for service in CATALOGS:
        assert test_key(service) not in str(args) and test_key(service) not in str(os.environ)

    def log(event):
        with (root / "events").open("a") as stream:
            stream.write(event + "\n")

    def connections(provider):
        if provider not in CATALOGS or not (root / provider).exists():
            return []
        connection = dict(id="cred_gargantua_" + provider, type="credential", method="key", label="Gargantua")
        if (root / "foreign").exists():
            connection.update(id="cred_other", label="sensitive credential label")
        return [connection]

    log(" ".join(args))
    if args == ["--version"]:
        print("opencode v2.6.0" if (root / "old").exists() else "opencode v2.7.0")
    elif args == ["auth", "list", "--standalone", "--format", "json"]:
        accounts = [dict(id=provider, connections=connections(provider)) for provider in CATALOGS
                    if (root / provider).exists()]
        print(json.dumps(accounts))
    elif args == ["auth", "import", "--standalone"]:
        entry, = json.load(sys.stdin)
        provider = entry["integrationID"]
        assert provider in CATALOGS and not (root / provider).exists()
        assert entry["id"] == "cred_gargantua_" + provider and entry["active"] and entry["label"] == "Gargantua"
        assert entry["value"] == dict(type="key", key=test_key(provider))
        (root / provider).touch()
    elif args[:2] == ["auth", "logout"]:
        provider = args[2]
        assert provider in CATALOGS and args[3:] == ["cred_gargantua_" + provider, "--standalone"]
        assert not (root / "foreign").exists()
        (root / provider).unlink()
    elif args == ["serve", "--stdio", "--hostname", "127.0.0.1", "--port", "0"]:
        # No network binding. Exercise the parent process lease and the CLI protocol.
        if (root / "legacy").exists():
            sys.exit(1)
        assert os.environ["OPENCODE_PASSWORD"] not in str(args)
        print(json.dumps(dict(url=SERVER)), flush=True)
        assert not sys.stdin.read()
    elif args[:1] == ["api"]:
        assert args[2:] == ["--server", SERVER] and os.environ["OPENCODE_PASSWORD"] not in str(args)
        if args[1] == "integration.list":
            rows = [dict(id=k, name=k.title(), methods=[dict(type="key")], secret="sensitive") for k in CATALOGS]
            # A cold catalog can briefly omit a plugin even when others are ready.
            if (root / "pending-provider").exists():
                rows = [r for r in rows if r["id"] != "deepseek"]
                (root / "pending-provider").unlink()
            if (root / "oauth-only").exists():
                next(r for r in rows if r["id"] == "google")["methods"] = [dict(type="oauth")]
            rows.extend([dict(id="oauth", name="OAuth", methods=[dict(type="oauth")]),
                         dict(id="azure", name="Azure", methods=[dict(type="key", form=[dict(name="sensitive")])]),
                         dict(id="../bad", name="sensitive", methods=[dict(type="key")])])
            for row in rows:
                row["connections"] = connections(row["id"])
        else:
            assert args[1] == "model.list"
            if (root / "broken").exists():
                sys.exit(1)
            rows = []
            for route in available(root):
                provider, mid = route.split("/", 1)
                opts = [dict(id=EFFORT[provider])] if provider in CATALOGS and route in CATALOGS[provider] else []
                rows.append(dict(id=mid, providerID=provider, name=mid, variants=opts, headers={"X": "sensitive"}))
            if (root / "empty").exists():
                rows.clear()
        print(json.dumps(dict(data=rows)))
    elif args == ["models", "--standalone"]:
        if (root / "broken").exists():
            sys.exit(1)
        if (root / "empty").exists():
            return
        print(*available(root), "invalid output", "https://bad", sep="\n")
    elif args == ["acp"]:
        acp(root, log)
    else:
        assert args == ["update"]
        (root / "old").unlink(missing_ok=True)


if __name__ == "__main__":
    main()

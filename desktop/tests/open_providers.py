"""Provider tests for a local PC and for a paired device, without external accounts."""
import os
from pathlib import Path
import sys
import tempfile
import time

from opencode_fixture import ALIAS, BUILTIN, CATALOGS, EFFORT, PAID, REMOVED, available, test_key
from sync_smoke import core


def setup(pc, profile, provider, operation="check", **extra):
    job = pc("harness.setup", profileId=profile, provider=provider, operation=operation,
             confirmed=operation != "check", **extra)
    for _ in range(400):
        result = pc("harness.poll", profileId=profile, ticket=job["ticket"])["result"]
        if result is not None:
            assert result["provider"] == provider
            assert "sensitive" not in str(result) and not any(test_key(k) in str(result) for k in CATALOGS)
            return result
        time.sleep(.025)
    raise TimeoutError("OpenCode")


def key_operation(pc, profile, connection, operation="login"):
    extra = dict(connection=connection, expectedPath=os.environ["GARGANTUA_OPENCODE"])
    if operation == "login":
        extra.update(apiKey=test_key(connection), termsAccepted=True)
    return setup(pc, profile, "opencode", operation, **extra)


def enable(pc, profile):
    pc("harness.configure", profileId=profile, provider="opencode", confirmed=True, options=dict(enabled=True))
    for service in CATALOGS:
        status = key_operation(pc, profile, service)
        assert status["connections"][service] == "managed" and not status["error"], status
        assert all(m in [e["id"] for e in status["models"]] for m in CATALOGS[service])


def exercise(binary, home):
    os.environ["HOME"] = str(home)
    executable = str(Path(__file__).resolve().with_name("opencode_fixture.py"))
    os.environ["GARGANTUA_OPENCODE"] = executable
    (home / ".test-harness").touch()
    (home / "Projects").mkdir()
    database = home / "Browser.sqlite3"

    def agent(provider, kind, **params):
        job = pc("harness.start", profileId=profile, request=dict(provider=provider, action=dict(kind=kind, **params)))
        for _ in range(300):
            reply = pc("harness.poll", profileId=profile, ticket=job["ticket"])["result"]
            if reply is not None:
                assert not any(test_key(k) in str(reply) for k in CATALOGS) and "sensitive" not in str(reply)
                return reply
            time.sleep(.02)
        raise TimeoutError(kind)

    def wait(provider, session, pending=False):
        for _ in range(50):
            reply = agent(provider, "read", session=session)
            if reply.get("approval") if pending else not reply.get("turn"):
                return reply
            time.sleep(.02)
        raise TimeoutError(session)

    def prefs(provider, settings, error=None):
        result = pc("harness.configure", profileId=profile, provider=provider, confirmed=True,
                    preferences=settings, expected_error=error)
        if error:
            assert result.get("error") == error

    provider = "opencode"
    root = home / ".test-opencode"
    log = root / "events"
    with core(binary, "--database", database) as pc:
        profile = pc("profile.create", name="Work", engineId="org.gargantua.engine.chromium")["id"]
        prefs(provider, {"mode": "plan"})
        initial = setup(pc, profile, provider)
        assert not initial["enabled"] and not initial["canInstall"] and not root.exists()
        assert all(initial[k] is None for k in ("path", "executable", "config", "version", "models"))
        assert not initial.get("integrations") and not initial.get("connections")
        assert agent(provider, "list")["error"] == "disabled"
        pc("harness.configure", profileId=profile, provider=provider, confirmed=True, options=dict(enabled=True))
        root.mkdir(exist_ok=True)
        (root / "pending-provider").touch()
        inspection = setup(pc, profile, provider)
        assert [m["id"] for m in inspection["models"]] == BUILTIN
        assert "auth list" not in log.read_text(), "integration.list already includes the accounts"
        choices = {row["id"]: row for row in inspection["integrations"]}
        assert set(choices) == set(CATALOGS) | {"oauth", "azure"}
        assert all(choices[k]["acceptsKey"] for k in CATALOGS)
        for k in ("oauth", "azure"):
            assert not choices[k]["acceptsKey"] and choices[k]["cliLogin"]
        for k in ("oauth", "azure", "not-in-inventory"):
            assert key_operation(pc, profile, k)["error"] == "unsupported"
        (root / "oauth-only").touch()
        assert key_operation(pc, profile, "google")["error"] == "unsupported"
        (root / "oauth-only").unlink()
        assert "auth import" not in log.read_text()
        (root / "legacy").touch()
        fallback = setup(pc, profile, provider)
        assert "integrations" not in fallback and [m["id"] for m in fallback["models"]] == BUILTIN
        assert key_operation(pc, profile, "deepseek")["error"] == "unsupported"
        (root / "legacy").unlink()
        page = agent(provider, "list")
        assert [m["id"] for m in page["models"]] == BUILTIN and not page.get("defaultModel")
        assert page["models"][0] == dict(id=BUILTIN[0], name="example-free",
                                          llmProvider=dict(id="opencode", name="OpenCode"))
        # Simulate changing credentials through the standalone CLI without a
        # Gargantua setup call or a restart of the PC app.
        (root / "groq").touch()
        menu = agent(provider, "list")["models"]
        assert menu[-1] == dict(id=CATALOGS["groq"][1], name="GPT-OSS 20B",
                                llmProvider=dict(id="groq", name="Groq"))
        (root / "groq").unlink()
        assert agent(provider, "list")["models"] == page["models"]
        project = page["projects"][0]["id"]
        assert agent(provider, "send", project=project, text="must not send")["error"] == "invalidModel"
        (root / "old").touch()
        old = setup(pc, profile, provider)
        assert old["version"] == "2.6.0" and old["error"] == "unsupported"
        assert key_operation(pc, profile, "groq")["error"] == "unsupported"
        assert not (root / "groq").exists()
        assert setup(pc, profile, provider, "update")["version"] == "2.7.0"
        for key in CATALOGS:
            for consent in ({}, dict(termsAccepted=False), dict(termsAccepted="true")):
                pc("harness.setup", profileId=profile, provider=provider, operation="login", connection=key,
                   apiKey=test_key(key), expectedPath=executable, expected_error="Denied", confirmed=True, **consent)
        assert "auth import" not in log.read_text()
        for extra in [dict(apiKey=test_key("openrouter")), dict(connection="invalid"), dict(peer="test"),
                      dict(connection="google"), dict(connection="deepseek", apiKey=test_key("google")),
                      dict(connection="../bad", apiKey=test_key("deepseek")),
                      dict(confirmed=False), dict(apiKey="invalid")]:
            params = dict(connection="groq", apiKey=test_key("groq"), termsAccepted=True,
                          confirmed=True, expectedPath=executable)
            params.update(extra)
            assert pc("harness.setup", profileId=profile, provider=provider, operation="login",
                      expected_error="Denied", **params)["error"] == "Denied"
        wrong = setup(pc, profile, provider, "login", connection="groq", expectedPath=executable + ".old",
                      apiKey=test_key("groq"), termsAccepted=True)
        assert wrong["error"] and not (root / "groq").exists()
        enable(pc, profile)
        for flag, issue in [("broken", "unsupported"), ("empty", "noModels")]:
            (root / flag).touch()
            bad = setup(pc, profile, provider)
            assert bad["connections"]["groq"] == "managed" and bad["error"] == issue, bad
            removed = key_operation(pc, profile, "groq", "disconnect")
            assert removed["connections"] == {k: "managed" for k in CATALOGS if k != "groq"} and not (root / "groq").exists()
            (root / flag).unlink()
            assert not key_operation(pc, profile, "groq")["error"]
        for settings in (dict(model="noProvider"), dict(custom=[PAID]), dict(model=PAID, effort="../deep"),
                         dict(mode="yolo"), dict(rules="unreviewed")):
            prefs(provider, settings, "InvalidRequest")
        prefs(provider, dict(model=CATALOGS["groq"][1], effort="low", mode="plan", visibility={PAID: False}))

    with core(binary, "--database", database) as pc:
        profile = pc("profile.create", name="Other", engineId="org.gargantua.engine.chromium")["id"]
        page = agent(provider, "list")
        assert page["defaultModel"] == CATALOGS["groq"][1]
        assert [m["id"] for m in page["models"]] == [m for m in available(root) if m != PAID]
        twins = [m for m in page["models"] if m["name"] == "GPT-OSS 20B"]
        assert [m["llmProvider"]["id"] for m in twins] == ["groq", "openrouter"]
        assert "connections" not in page and "preferences" not in page
        project = page["projects"][0]["id"]
        args = dict(project=project, text="must not send")
        for model in (REMOVED, PAID, "openrouter/not-available:free"):
            assert agent(provider, "send", model=model, **args)["error"] == "invalidModel"
        assert agent(provider, "send", session="foreign", **args)["error"] == "invalidModel"
        (root / "unexpected-switch").touch()
        assert agent(provider, "send", **args)["error"] == "invalidModel"
        (root / "unexpected-switch").unlink()
        assert "session/prompt" not in log.read_text()
        prefs(provider, dict(model=CATALOGS["google"][1], effort="unsupported"))
        assert agent(provider, "send", **args)["error"] == "invalidModel"
        assert "session/prompt" not in log.read_text()
        for service, models in CATALOGS.items():
            prefs(provider, dict(model=models[1], effort=EFFORT[service], mode="plan"))
            live = agent(provider, "send", project=project, text="approval")
            assert live["model"] == models[1], live
            session = live["session"]
            approval = wait(provider, session, True)["approval"]
            assert setup(pc, profile, provider, "update")["error"] == "busy"
            assert key_operation(pc, profile, service, "disconnect")["error"] == "busy"
            accept = service == "groq"
            agent(provider, "decide", session=session, approval=approval["id"], accept=accept)
            wait(provider, session)
            assert ("once" if accept else "reject") in log.read_text().splitlines()
            denied = agent(provider, "send", session=session, project=project, text="quota")
            assert "利用上限" in str(wait(provider, denied["session"]))
            assert not setup(pc, profile, provider, "update")["error"]
            assert agent(provider, "list")["defaultModel"] == models[1]
        # The two routes can share a title. Either one can be the default or hidden.
        tagged = PAID + ":free"
        for selected, hidden in [(PAID, tagged), (tagged, PAID)]:
            prefs(provider, dict(model=selected, visibility={hidden: False}))
            page = agent(provider, "list")
            assert page["defaultModel"] == selected
            assert [m["id"] for m in page["models"]] == [m for m in available(root) if m != hidden]
            assert agent(provider, "send", model=hidden, **args)["error"] == "invalidModel"
            before = log.read_text().count("session/prompt")
            live = agent(provider, "send", project=project, text="billing")
            assert live["model"] == selected
            result = wait(provider, live["session"])
            assert "請求設定" in result["messages"][-1]["text"] and result["model"] == selected
            assert log.read_text().count("session/prompt") == before + 1
        # Clients send the route they displayed even when it was the default.
        # A hidden current model can continue but cannot start another chat.
        prefs(provider, dict(model=PAID, visibility={BUILTIN[0]: False}))
        assert agent(provider, "send", model=BUILTIN[0], **args)["error"] == "invalidModel"
        before = log.read_text().count("session/set_config_option")
        live = agent(provider, "send", model=BUILTIN[0], project=project, session="saved", text="continue")
        assert live["model"] == BUILTIN[0], live
        wait(provider, "saved")
        assert log.read_text().count("session/set_config_option") == before
        prefs(provider, dict(model=PAID))
        live = agent(provider, "send", model=CATALOGS["groq"][0], project=project, text="previous default")
        assert live["model"] == CATALOGS["groq"][0], live
        wait(provider, live["session"])
        for selected in [BUILTIN[1], twins[0]["id"], twins[1]["id"], ALIAS, PAID, tagged, PAID]:
            live = agent(provider, "send", model=selected, project=project, session="saved", text="same session")
            assert live["model"] == selected, live
            assert wait(provider, "saved")["messages"][-1]["text"] == selected.split("/")[0] + " reply"
        # A rejected model switch must not leave a stale selectable route in the cache.
        (root / "unexpected-switch").touch()
        before = log.read_text().count("session/prompt")
        assert agent(provider, "send", session="saved", model=ALIAS, **args)["error"] == "invalidModel"
        assert log.read_text().count("session/prompt") == before
        (root / "unexpected-switch").unlink()
        live = agent(provider, "send", session="saved", model=PAID, project=project, text="retry")
        assert live["model"] == PAID and wait(provider, "saved")["messages"][-1]["text"] == "openrouter reply"
        (root / "foreign").touch()
        assert key_operation(pc, profile, "groq", "disconnect")["error"] == "unsupported"
        assert key_operation(pc, profile, "groq")["error"]
        assert (root / "groq").exists()
        (root / "foreign").unlink()
        for service in CATALOGS:
            assert not key_operation(pc, profile, service, "disconnect")["error"]
        assert [m["id"] for m in agent(provider, "list")["models"]] == BUILTIN
        assert agent(provider, "send", **args)["error"] == "invalidModel"
    for f in home.glob("Browser.sqlite3*"):
        for provider in CATALOGS:
            assert test_key(provider).encode() not in f.read_bytes()
    print("PASS: one OpenCode catalog, same-session model switching, PC key management, approvals and quota errors")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="GargantuaOpenCode-") as root:
        exercise(Path(sys.argv[1]).resolve(), Path(root))

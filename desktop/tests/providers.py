"""Exercise local provider management with offline vendor protocol fixtures."""
import os
from pathlib import Path
import shutil
import sys
import tempfile
import time

import open_providers
from sync_smoke import core


def exercise(binary, home):
    # No global CLI, network install or user credentials, including on failure.
    os.environ["HOME"] = str(home)
    for provider, fixture in (("CODEX", "harness_fixture.py"), ("GROK", "grok_fixture.py")):
        path = Path(__file__).resolve().with_name(fixture)
        assert os.access(path, os.X_OK)
        os.environ["GARGANTUA_" + provider] = str(path)
        os.environ.pop(provider + "_HOME", None)
    (home / ".test-harness").touch()
    (home / "Projects").mkdir()
    database = home / "Browser.sqlite3"

    def poll(job):
        for _ in range(400):
            result = pc("harness.poll", profileId=profile, ticket=job["ticket"])["result"]
            if result:
                return result
            time.sleep(.025)
        raise TimeoutError("provider")

    def setup(provider, operation="check"):
        params = dict(profileId=profile, provider=provider, operation=operation, confirmed=operation != "check")
        status = poll(pc("harness.setup", **params))
        assert status["provider"] == provider and not status["canInstall"]
        assert "private@example.invalid" not in str(status) and "private provider output" not in str(status)
        return status

    def prefs(provider, settings, error=None, **other):
        result = pc("harness.configure", profileId=profile, provider=provider, confirmed=True,
                    preferences=settings, expected_error=error, **other)
        if error:
            assert result["error"] == error

    def agent(provider, kind, **values):
        return poll(pc("harness.start", profileId=profile, request=dict(
            provider=provider, action=dict(kind=kind, **values))))

    defaults = {
        "codex": dict(model="test-model", effort="high", serviceTier="priority",
                      webSearch="cached", summary="concise", custom=["local/extra"],
                      visibility={"internal": True, "other.1": False}),
        "grok": dict(model="test-model", effort="deep", contextWindow=200000, rules="Use Japanese")
    }

    with core(binary, "--database", database) as pc:
        profile = pc("profile.create", name="Work", engineId="org.gargantua.engine.chromium")["id"]
        for provider, version, label in (("codex", "0.180.0", "ChatGPT Pro"), ("grok", "1.0.122", "Grok アカウント")):
            # Even a fully configured CLI must remain untouched on a new installation.
            log = home / (".test-events" if provider == "codex" else ".test-grok-events")
            initial = setup(provider)
            assert not initial["enabled"] and initial["error"] is None
            assert all(initial[k] is None for k in ("path", "executable", "config", "version",
                                                   "accountLabel", "signedIn", "models"))
            assert not initial["preferences"].get("model")
            prefs(provider, {})
            assert agent(provider, "list")["error"] == "disabled"
            for action in ("login", "install", "update"):
                assert setup(provider, action)["error"] == "disabled"
            assert not log.exists()
            pc("harness.configure", profileId=profile, provider=provider, confirmed=True, options=dict(enabled=True))
            for action in ("check", "login", "update"):
                status = setup(provider, action)
                assert status["error"] is None and status["signedIn"]
                assert status["accountLabel"] == label and status["version"] == version
            assert setup(provider, "install")["error"] == "unsupported"
        assert "update" in (home / ".test-events").read_text().splitlines()
        assert not {"thread/start", "thread/resume"} & set((home / ".test-events").read_text().splitlines())
        assert "session/new" not in (home / ".test-grok-events").read_text()
        for key, data in defaults.items():
            prefs(key, data, "Denied", peer="aaaaaaaaaaaaaaaa")
            prefs(key, data, "InvalidRequest", options=dict(enabled=False))
            prefs(key, defaults["grok" if key == "codex" else "codex"], "InvalidRequest")
            prefs(key, dict(model="not valid"), "InvalidRequest")
            prefs(key, dict(model="test-model", visibility={"test-model": False}), "InvalidRequest")
            prefs(key, dict(model="test-model", effort="obsolete"))
            page = agent(key, "list")
            assert [m["id"] for m in page["models"]] == ["test-model", "other.1"]
            project = page["projects"][0]["id"]
            assert agent(key, "send", project=project, text="old")["error"] == "invalidModel"
            prefs(key, data)
        # PATH shims may point at a CLI in a helper app inside the owner app.
        owner = home / "Provider.app"
        helper = owner / "Contents/Resources/Helper.app/Contents/MacOS/codex"
        helper.parent.mkdir(parents=True)
        shutil.copy(os.environ["GARGANTUA_CODEX"], helper)
        shim = home / "codex"
        shim.symlink_to(helper)
        pc("harness.configure", profileId=profile, provider="codex", confirmed=True,
           options=dict(enabled=True, executable=str(shim)))
        status = setup("codex")
        assert status["signedIn"] and status["path"] == str(shim)
        if sys.platform == "darwin":
            assert status["bundlePath"] == str(owner.resolve())
            assert setup("codex", "update")["error"] == "unsupported"
            assert (home / ".test-events").read_text().splitlines().count("update") == 1
        else:
            assert status["bundlePath"] is None and setup("codex", "update")["error"] is None
        pc("harness.configure", profileId=profile, provider="codex", confirmed=True, options=dict(enabled=True))
        log = home / ".test-grok-events"
        assert "login --oauth" in log.read_text().splitlines()
        blocked = home / ".test-wait-version"
        blocked.touch()
        checking = pc("harness.setup", profileId=profile, provider="grok", operation="check")
        request = dict(provider="grok", action={"kind": "list"})
        assert poll(pc("harness.start", profileId=profile, request=request))["projects"]
        blocked.unlink()
        assert poll(checking)["signedIn"]
        (home / ".test-fail-update").touch()
        assert setup("grok", "update")["error"] == "failed"
        (home / ".test-block-login").touch()
        start = pc("harness.setup", profileId=profile, provider="grok", operation="login", confirmed=True)
        for _ in range(200):
            if log.read_text().splitlines().count("login --oauth") == 2:
                break
            time.sleep(.03)
        else:
            raise TimeoutError("login")
        # A slow login cannot start a second job or lock another provider.
        assert pc("harness.setup", profileId=profile, provider="grok", operation="check",
                  expected_error="Busy").get("error") == "Busy"
        assert setup("codex")["signedIn"]
        pc("harness.cancel", profileId=profile, ticket=start["ticket"])
        for _ in range(100):
            result = pc("harness.setup", profileId=profile, provider="grok", operation="check",
                        expected_error="Busy")
            if "ticket" in result:
                pc("harness.cancel", profileId=profile, ticket=result["ticket"])
                break
            time.sleep(.03)
        else:
            raise TimeoutError("login cancellation")
        path = home / "chosen CLI"
        path.symlink_to(os.environ["GARGANTUA_GROK"])
        pc("harness.configure", profileId=profile, provider="grok", confirmed=True,
           options=dict(enabled=False, executable=str(path)))
    with core(binary, "--database", database) as pc:
        profile = pc("profile.create", name="Home", engineId="org.gargantua.engine.chromium")["id"]
        disabled = setup("grok")
        assert not disabled["enabled"] and not disabled["version"] and disabled["executable"] == str(path)
        assert setup("grok", "update")["error"] == "disabled"
        assert setup("codex")["enabled"]
        pc("harness.configure", profileId=profile, provider="grok", confirmed=True,
           options=dict(enabled=True, executable=str(path)))
        assert setup("grok")["path"] == str(path)
        path.unlink()
        assert setup("grok")["error"] == "missing"
        pc("harness.configure", profileId=profile, provider="grok", confirmed=True, options=dict(enabled=True))
        assert setup("grok")["signedIn"]
        (home / ".test-defaults").touch()
        for provider, data in defaults.items():
            status = setup(provider)
            assert all(status["preferences"][k] == v for k, v in data.items())
            models = status["models"]
            page = agent(provider, "list")
            project = page["projects"][0]["id"]
            assert page["defaultModel"] == "test-model" and "Use Japanese" not in str(page)
            if provider == "codex":
                assert [m["id"] for m in models] == ["test-model", "internal", "other.1"]
                assert [m["id"] for m in page["models"]] == ["test-model", "internal", "local/extra"]
                assert models[0]["tiers"][0]["id"] == "priority"
                # Hiding an entry removes it from new selections, not from existing history.
                assert agent(provider, "read", session="chat")["model"] == "other.1"
                assert agent(provider, "send", project=project, model="other.1", text="hidden")["error"] == "invalidModel"
            else:
                assert models[0]["efforts"][0] == dict(id="deep", name="Deep")
                assert models[0]["windows"] == [100000, 200000] and not models[0]["tiers"]
            assert agent(provider, "send", project=project, model="unknown", text="no")["error"] == "invalidModel"
            current = agent(provider, "send", project=project, text="verify-defaults")
            assert current["model"] == "test-model", current
            session = current["session"]
            # Model edits must not terminate the CLI or discard open approvals.
            prefs(provider, dict(data, visibility={}))
            for _ in range(80):
                if current["approval"]:
                    break
                time.sleep(.02)
                current = agent(provider, "read", session=session)
            assert current["approval"], current
            agent(provider, "decide", session=session, approval=current["approval"]["id"], accept=True)
            for _ in range(80):
                if not agent(provider, "read", session=session)["turn"]:
                    break
                time.sleep(.02)
            switched = agent(provider, "send", project=project, session="chat", text="switch", model="other.1")
            assert switched["model"] == "other.1", switched
            assert setup(provider, "update")["error"] == "busy"
        assert "session/set_model" in log.read_text() and log.read_text().count("session/set_config_option") >= 2
    with core(binary, "--memory") as pc:
        profile = pc("profile.create", name="Fresh", engineId="org.gargantua.engine.chromium")["id"]
        for provider in defaults:
            status = setup(provider)
            assert not status["enabled"] and status["preferences"].get("model") is None
            assert status["executable"] is None and status["config"] is None
            assert agent(provider, "list")["error"] == "disabled"
    print("PASS: local CLI opt-in and isolation of provider settings across databases")
    print("PASS: provider-specific defaults, visibility, session model switching and live approval continuity")
    print("PASS: local provider detection, login, cancellation, update, path selection and persisted settings")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="GargantuaProviders-") as root:
        exercise(Path(sys.argv[1]).resolve(), Path(root))
    with tempfile.TemporaryDirectory(prefix="GargantuaOpenCode-") as root:
        open_providers.exercise(Path(sys.argv[1]).resolve(), Path(root))

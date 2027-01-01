#!/usr/bin/env python3
"""Offline Codex app-server protocol fixture for disposable test homes only."""
import json
from pathlib import Path
import sys

HOME = Path.home()
PROJECT = HOME / "Projects"


def emit(**fields):
    print(json.dumps(fields), flush=True)


def event(method, **params):
    emit(method=method, params=dict(threadId="chat", **params))


def main():
    assert (HOME / ".test-harness").is_file()
    state = HOME / ".test-events"
    args = sys.argv[1:]
    if args == ["--version"]:
        state.touch()
        print("codex-cli 0.180.0")
        return
    if args in (["login"], ["update"]):
        with state.open("a") as log:
            log.write(" ".join(args) + "\n")
        print("private provider output")
        return
    assert args == ["app-server", "--listen", "stdio://"]
    thread = dict(id="chat", cwd=str(PROJECT), model="other.1", updatedAt=700, name="Review", status={"type": "idle"})
    for line in sys.stdin:
        request = json.loads(line)
        method = request.get("method")
        params = request.get("params", {})
        with state.open("a") as log:
            log.write((method or request["result"]["decision"]) + "\n")
        if method == "initialized":
            continue
        if method is None:
            assert request["id"] == "permission"
            if request["result"]["decision"] == "accept":
                event("item/agentMessage/delta", turnId="t", itemId="a", delta="received")
                event("turn/completed", turn={"id": "t", "status": "completed"})
            continue
        if method == "initialize":
            result = {"userAgent": "test"}
        elif method == "account/read":
            assert params == {"refreshToken": False}
            result = dict(account=dict(type="chatgpt", email="private@example.invalid", planType="pro"),
                          requiresOpenaiAuth=True)
        elif method == "model/list":
            assert params["includeHidden"] is True
            if "cursor" not in params:
                result = dict(data=[dict(id="preset", model="test-model", displayName="Codex Default",
                                         isDefault=True, supportedReasoningEfforts=[dict(reasoningEffort="high")],
                                         serviceTiers=[dict(id="priority", name="Fast")],
                                         description="private provider output")], nextCursor="page-two")
            else:
                assert params["cursor"] == "page-two"
                result = dict(data=[dict(model="internal", hidden=True), dict(model="other.1"),
                                    dict(model="test-model"), dict(model="bad id")])
        elif method == "thread/list":
            result = dict(data=[thread, dict(thread, id="active", name="From a different client")])
            if (HOME / ".test-ui-pages").exists():
                if "cursor" in params:
                    assert params["cursor"] == "conversations-2"
                    result = dict(data=[dict(thread, id="old", updatedAt=100, name="Earlier")])
                    with state.open("a") as log:
                        log.write("older-conversations\n")
                else:
                    result["nextCursor"] = "conversations-2"
        elif method == "thread/turns/list":
            turn = dict(id="last", status="inProgress" if params["threadId"] == "active" else "completed",
                        items=[dict(id="a", type="agentMessage", text="prior")])
            result = dict(data=[turn])
            if (HOME / ".test-ui-pages").exists() and params["threadId"] == "chat":
                turn["items"].insert(0, dict(id="q", type="userMessage", content=[dict(type="text", text="prior")]))
                if "cursor" in params:
                    assert params["cursor"] == "messages-2"
                    result = dict(data=[dict(turn, id="first", items=[dict(id="b", type="agentMessage", text="first")])])
                    with state.open("a") as log:
                        log.write("older-messages\n")
                else:
                    result["nextCursor"] = "messages-2"
        elif method in ("thread/read", "thread/resume", "thread/start"):
            if method != "thread/read":
                assert params["cwd"] == str(PROJECT)
                assert not {"approvalPolicy", "sandbox", "developerInstructions"}.intersection(params)
                if (HOME / ".test-defaults").exists() and method == "thread/start":
                    assert params["config"] == {"web_search": "cached"} and params["model"] == "test-model"
                else:
                    assert "config" not in params
            result = dict(thread=dict(thread, id=params.get("threadId", "chat")), model=params.get("model", "test-model"))
        elif method == "turn/start":
            assert params["threadId"] == "chat"
            if params["input"][0]["text"] == "verify-defaults":
                assert params["model"] == "test-model" and params["effort"] == "high"
                assert params["serviceTier"] == "priority" and params["summary"] == "concise"
            elif params["input"][0]["text"] == "switch":
                assert params["model"] == "other.1" and not {"effort", "serviceTier", "summary"}.intersection(params)
            else:
                assert set(params) == {"threadId", "input"}
            if params["input"][0]["text"] == "drop-reply":
                return
            event("turn/started", turn={"id": "t"})
            emit(id="permission", method="item/commandExecution/requestApproval",
                 params=dict(threadId="chat", turnId="t", command="pwd", cwd=str(PROJECT)))
            result = dict(turn={"id": "t"})
        elif method == "turn/interrupt":
            event("turn/completed", turn={"id": "t", "status": "interrupted"})
            result = {}
        else:
            raise ValueError(method)
        emit(id=request["id"], result=result)


if __name__ == "__main__":
    main()

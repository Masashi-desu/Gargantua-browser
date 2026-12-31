#!/usr/bin/env python3
"""Offline Grok Build ACP fixture for an isolated test home."""
import json
from pathlib import Path
import sys
import time

HOME = Path.home()
PROJECT = HOME / "Projects"


def record(value):
    with (HOME / ".test-grok-events").open("a") as log:
        log.write(value + "\n")


def emit(**fields):
    print(json.dumps(dict(jsonrpc="2.0", **fields)), flush=True)


def message(session, text, kind="agent_message_chunk"):
    emit(method="session/update", params=dict(
        sessionId=session, update=dict(sessionUpdate=kind, content=dict(type="text", text=text))))


def main():
    assert (HOME / ".test-harness").is_file()
    args = sys.argv[1:]
    if args == ["--version"]:
        record("--version")
        while (HOME / ".test-wait-version").exists():
            time.sleep(.03)
        print("grok 1.0.122")
        return
    if args in (["update"], ["login", "--oauth"]):
        record(" ".join(args))
        print("private provider output")
        if args == ["login", "--oauth"] and (HOME / ".test-block-login").exists():
            time.sleep(20)
        if args == ["update"] and (HOME / ".test-fail-update").exists():
            sys.exit(1)
        return
    assert args == ["agent", "--no-leader", "stdio"]
    prompts = {}
    selected = {}
    for line in sys.stdin:
        request = json.loads(line)
        assert request["jsonrpc"] == "2.0"
        method, params = request.get("method"), request.get("params", {})
        session = params.get("sessionId")
        if method is None:
            choice = request["result"]["outcome"]["optionId"]
            assert choice in ("allow-once", "reject-once")
            record(choice)
            session = request["id"]
            if choice == "allow-once":
                message(session, "rece")
                message(session, "private provider output", "agent_thought_chunk")
                message(session, "ived")
                emit(id=prompts.pop(session), result=dict(stopReason="end_turn"))
            continue
        record(method)
        if method == "initialize":
            assert params["protocolVersion"] == 1 and not params["clientCapabilities"]
            result = dict(protocolVersion=1, agentCapabilities=dict(
                loadSession=True, sessionCapabilities=dict(list={}, close={})),
                _meta=dict(defaultAuthMethodId="cached_token"))
        elif method == "_x.ai/models/list":
            result = dict(result=dict(currentModelId="test-model", availableModels=[
                dict(modelId="test-model", name="Grok Default", _meta=dict(
                    totalContextTokens=100000, contextWindows=[100000, 200000], supportsReasoningEffort=True,
                    reasoningEfforts=[dict(id="deep", value="high", label="Deep")], private="private provider output")),
                dict(modelId="other.1", name="Second")]))
        elif method == "session/list":
            result = dict(sessions=[dict(sessionId="chat", cwd=str(PROJECT), title="Build",
                                         updatedAt="2026-12-01T00:00:00Z")])
        elif method in ("session/load", "session/new"):
            assert params["cwd"] == str(PROJECT) and not params["mcpServers"]
            for option in ("yoloMode", "autoMode", "x.ai/restore_code"):
                assert params["_meta"][option] is False
            if (HOME / ".test-defaults").exists() and method == "session/new":
                assert params["_meta"]["modelId"] == "test-model"
                assert params["_meta"]["rules"] == "Use Japanese"
            if method == "session/load":
                assert "rules" not in params["_meta"] and "modelId" not in params["_meta"]
            selected[session or "new"] = "test-model"
            result = dict(models=dict(currentModelId="test-model"))
            if method == "session/load":
                message(session, "grok prior")
            else:
                result.update(sessionId="new")
        elif method == "session/set_model":
            assert params["modelId"] == "test-model" and params["_meta"] == {"contextWindow": 200000}
            selected[session] = params["modelId"]
            result = {}
        elif method == "session/set_config_option":
            key = params["configId"]
            if key == "model":
                assert params["value"] in ("other.1", "test-model")
                selected[session] = params["value"]
            else:
                assert key == "reasoning_effort" and params["value"] == "deep"
            result = dict(configOptions=[dict(id="model", currentValue=selected[session]),
                                         dict(id="reasoning_effort", currentValue="deep")])
        elif method == "session/prompt":
            assert session not in prompts and params["prompt"][0]["type"] == "text"
            prompts[session] = request["id"]
            emit(id=session, method="session/request_permission", params=dict(
                sessionId=session, toolCall=dict(title="Execute", rawInput=dict(command="pwd")),
                options=[dict(kind="allow_once", optionId="enable-always-approve"),
                         dict(kind="allow_once", optionId="allow-once"),
                         dict(kind="reject_once", optionId="reject-once")]))
            continue
        elif method == "session/cancel":
            emit(id=prompts.pop(session), result=dict(stopReason="cancelled"))
            continue
        elif method == "session/close":
            result = {}
        else:
            raise ValueError(method)
        emit(id=request["id"], result=result)


if __name__ == "__main__":
    main()

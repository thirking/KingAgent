#!/usr/bin/python3
"""Script an approval and question turn over Claude streams, Grok ACP or Codex RPC."""

import json
from pathlib import Path
import sys


program = Path(__file__)
root = program.parent
agent = program.name
args = sys.argv[1:]


def send(**frame):
    print(json.dumps(frame), flush=True)


def read(*, required=False):
    line = sys.stdin.readline()
    if not line and not required:
        raise SystemExit(0)
    return json.loads(line)


def notify(method, **params):
    send(jsonrpc="2.0", method=method, params=params)


def rpc_request(request_id, method, **params):
    send(jsonrpc="2.0", id=request_id, method=method, params=params)
    response = read(required=True)
    assert response["jsonrpc"] == "2.0" and response["id"] == request_id, response
    return response["result"]


def reply(request, **result):
    send(jsonrpc="2.0", id=request["id"], result=result)


def claude_request(request_id, tool, **inputs):
    send(type="control_request", request_id=request_id, request={
        "subtype": "can_use_tool", "tool_name": tool, "input": inputs, "decision_reason": "fixture",
    })
    response = read()["response"]
    assert response["request_id"] == request_id, response
    return response["response"]


def acp_permission(request_id, kind, title, locations, **inputs):
    result = rpc_request(
        request_id, "session/request_permission", sessionId="fixture-session",
        toolCall={"kind": kind, "title": title, "locations": [{"path": path} for path in locations],
                  "rawInput": inputs, "reason": "fixture"},
        options=[{"optionId": "r", "kind": "reject_once", "name": "Reject"},
                 {"optionId": "a", "kind": "allow_once", "name": "Allow"}],
    )
    return result["outcome"]


def run_claude():
    full = "--dangerously-skip-permissions" in args
    sid = args[args.index("--resume") + 1] if "--resume" in args else "fixture-session"
    send(type="system", subtype="init", session_id=sid)
    if "--input-format" not in args:
        return
    while True:
        assert read()["type"] == "user"
        edit = claude_request("edit", "Edit", file_path=str(root / "source.swift"))
        assert edit["behavior"] == "allow" and edit["updatedInput"]["file_path"].endswith("/source.swift"), edit
        command = claude_request("command", "Bash", command="printf fixture")
        assert command["behavior"] == ("allow" if full else "deny"), command
        question = claude_request("ask", "AskUserQuestion", questions=QUESTIONS)
        assert question["updatedInput"]["answers"] == {"继续吗？": "继续"}, question
        send(type="assistant", text="approval fixture passed")
        send(type="result", subtype="success")


def run_grok():
    full = "--always-approve" in args
    while True:
        request = read()
        method = request["method"]
        if method == "initialize":
            reply(request)
        elif method in ("session/new", "session/resume"):
            meta = request["params"]["_meta"]
            assert meta["yoloMode"] is full and meta["autoMode"] is False, request
            reply(request, sessionId="fixture-session")
        elif method == "session/prompt":
            edit = acp_permission("01", "edit", "Edit source.swift", [str(root / "source.swift")])
            assert edit == {"outcome": "selected", "optionId": "a"}, edit
            outside = acp_permission("02", "edit", "Edit outside.swift", [str(root / "link" / "outside.swift")])
            assert outside == {"outcome": "selected", "optionId": "a" if full else "r"}, outside
            command = acp_permission(3, "execute", "Shell", [], command="printf fixture")
            assert command == {"outcome": "selected", "optionId": "a" if full else "r"}, command
            answer = rpc_request(0, "_x.ai/ask_user_question", questions=QUESTIONS)
            assert answer["answers"] == {"继续吗？": "继续"}, answer
            notify("session/update", update={
                "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "approval fixture passed"},
            })
            reply(request)


def assert_codex_policy(thread, turn):
    params = thread["params"]
    turn_params = turn["params"]
    assert params["approvalsReviewer"] == "user", params
    assert turn_params["approvalsReviewer"] == "user", turn_params
    assert turn_params["approvalPolicy"] == params["approvalPolicy"]
    assert args[:3] == ["app-server", "--listen", "stdio://"], args
    assert "approvals_reviewer=user" in args and "approvals_reviewer=auto_review" not in args
    assert "features.default_mode_request_user_input=true" in args
    policy = turn_params["sandboxPolicy"]
    if 'sandbox_mode="read-only"' in args:
        assert "approval_policy=untrusted" in args
        assert "sandbox_workspace_write.network_access=true" not in args
        assert params["approvalPolicy"] == "untrusted"
        assert params["sandbox"] == "read-only"
        assert policy == {"type": "readOnly", "networkAccess": False}, policy
    elif "sandbox_workspace_write.network_access=true" in args:
        assert 'sandbox_mode="workspace-write"' in args
        assert "approval_policy=on-request" in args
        assert "approvals_reviewer=user" in args
        assert params["approvalPolicy"] == "on-request"
        assert params["sandbox"] == "workspace-write"
        assert policy["type"] == "workspaceWrite", policy
        assert policy["networkAccess"] is True, policy
        assert policy["writableRoots"] == []
        assert policy["excludeTmpdirEnvVar"] is False
        assert policy["excludeSlashTmp"] is False
    elif 'sandbox_mode="danger-full-access"' in args:
        assert "approval_policy=never" in args
        assert params["approvalPolicy"] == "never"
        assert params["sandbox"] == "danger-full-access"
        assert policy == {"type": "dangerFullAccess"}, policy
    else:
        raise AssertionError(args)


def run_codex():
    init = read()
    assert init["method"] == "initialize"
    assert init["params"]["capabilities"]["requiredHumanApproval"]
    reply(init, userAgent="fixture")
    assert read()["method"] == "initialized"
    thread = read()
    assert thread["method"] == "thread/start" and thread["params"]["model"] == "test/codex"
    reply(thread, thread={"id": "session"})
    turn = read()
    assert turn["method"] == "turn/start"
    assert_codex_policy(thread, turn)
    full = turn["params"]["approvalPolicy"] == "never"
    reply(turn, turn={"id": "turn"})
    context = {"threadId": "session", "turnId": "turn"}
    common = dict(context, reason="fixture")
    notify("item/started", threadId="session", turnId="turn", item={
        "id": "edit", "type": "fileChange", "changes": [{"kind": "update", "path": str(root / "source.swift")}],
    })
    edit = rpc_request("01", "item/fileChange/requestApproval", itemId="edit", **common)
    if turn["params"]["input"][0]["text"] == "stop with approval":
        assert edit["decision"] == "cancel", edit
        return
    assert edit["decision"] == "accept", edit
    command = rpc_request(2, "item/commandExecution/requestApproval", command="printf fixture",
                          itemId="command", availableDecisions=["accept", "decline", "cancel"], **common)
    assert command["decision"] == ("accept" if full else "decline"), command
    if full:
        permissions = {"network": {"enabled": True}}
        grant = rpc_request(5, "item/permissions/requestApproval", itemId="permission",
                            permissions=permissions, **common)
        assert grant == {"permissions": permissions, "scope": "turn"}, grant
        elicitation = rpc_request(6, "mcpServer/elicitation/request", serverName="fixture",
                                  _meta={"codex_approval_kind": "mcp_tool_call"}, **context)
        assert elicitation == {"action": "accept", "content": {}}, elicitation

    ask = "item/tool/requestUserInput"
    question = dict(QUESTIONS[0], id="confirm", options=[{"label": "继续", "description": "继续处理"}])
    custom = dict(QUESTIONS[0], id="details", isOther=True, isSecret=True)
    empty = rpc_request(7, ask, itemId="empty", questions=[], **context)
    assert empty == {"answers": {}}, empty
    malformed = rpc_request(8, ask, itemId="malformed", questions=[{"id": "bad"}, None], **context)
    assert list(malformed["answers"]) == ["bad"], malformed
    assert "解析 Codex 提问失败" in malformed["answers"]["bad"]["answers"][0], malformed
    answer = rpc_request("03", ask, itemId="ask", questions=[question, custom], **context)
    assert answer == {"answers": {"confirm": {"answers": ["继续"]},
                                  "details": {"answers": ["继续", "补充, 原样"]}}}, answer

    notify("item/completed", **context,
           item={"id": "response", "type": "agentMessage", "text": "approval fixture passed"})
    send(jsonrpc="2.0", id=4, method=ask, params=dict(
        context, itemId="skip", isBlocking=False,
        questions=[question, custom, dict(custom, id="remaining", options=None)],
    ))
    notify("turn/completed", threadId="session", turn={"id": "turn", "status": "completed"})
    notify("item/completed", **context,
           item={"id": "after-turn", "type": "agentMessage", "text": "nonblocking fixture waiting"})
    skipped = read(required=True)
    skip = {"answers": ["用户跳过了这个提问，未作回答。"]}
    assert skipped["jsonrpc"] == "2.0" and skipped["id"] == 4, skipped
    assert skipped["result"] == {"answers": {
        "confirm": {"answers": ["继续"]}, "details": skip, "remaining": skip,
    }}, skipped
    assert not sys.stdin.read()


QUESTIONS = [{"question": "继续吗？", "header": "确认", "options": [{"label": "继续", "description": ""}]}]

(root / (agent + ".launch")).write_text(json.dumps(args))
if (root / "only-argv").exists():
    sys.exit(0)
{"claude": run_claude, "grok": run_grok, "codex": run_codex}[agent]()

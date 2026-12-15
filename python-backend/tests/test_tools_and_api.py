import asyncio
from pathlib import Path

from fastapi.testclient import TestClient

from main import BackendRuntime, create_app
from rag_memory import RagMemoryStore
from rules_loader import load_rules
from tools.file_reader import list_dir, read_file
from tools.web_search import _is_public_url


class FakeCoreClient:
    def __init__(self) -> None:
        self.calls = 0

    async def close(self) -> None:
        pass

    async def get(self, path: str):
        return {"items": []}

    async def post(self, path: str, payload: dict):
        return {"ok": True}

    async def chat_completion(self, **kwargs):
        self.calls += 1
        return {
            "model": "local",
            "choices": [
                {
                    "message": {
                        "role": "assistant",
                        "content": "<think>internal</think>Your notes say all systems are green.",
                        "tool_calls": [],
                    }
                }
            ],
        }


def test_read_only_mac_tools_and_ssrf(tmp_path, monkeypatch):
    import socket

    sample = tmp_path / "hello.txt"
    sample.write_text("Hello Dash!", encoding="utf-8")

    listing = asyncio.run(list_dir(str(tmp_path)))
    assert any(e["name"] == "hello.txt" for e in listing["entries"])

    read_res = asyncio.run(read_file(str(sample)))
    assert "Hello Dash!" in read_res["content"]

    def fake_getaddrinfo(host, port, type=0):
        if host == "huggingface.co":
            return [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("18.160.200.1", port))]
        if host == "internal.corp":
            return [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("10.0.0.8", port))]
        raise socket.gaierror("unknown")

    monkeypatch.setattr(socket, "getaddrinfo", fake_getaddrinfo)

    ok_pub, _ = _is_public_url("https://huggingface.co/unsloth/Qwen3.5-4B-GGUF")
    assert ok_pub is True

    ok_priv, _ = _is_public_url("http://127.0.0.1:18422/health")
    assert ok_priv is False

    ok_rfc1918, _ = _is_public_url("https://internal.corp/secret")
    assert ok_rfc1918 is False


class ApprovalCoreClient:
    def __init__(self) -> None:
        self.calls = 0
        self.seen_messages = []

    async def close(self) -> None:
        pass

    async def get(self, path: str):
        return []

    async def post(self, path: str, payload: dict):
        return {"ok": True}

    async def chat_completion(self, **kwargs):
        self.calls += 1
        msgs = kwargs.get("messages") or []
        self.seen_messages.append(msgs)
        if kwargs.get("json_mode"):
            return {
                "model": "local",
                "choices": [{
                    "message": {
                        "role": "assistant",
                        "content": "```json\n{\"should_speak\": true, \"confidence\": 0.91, \"message\": \"Switch branch first\"}\n```",
                    }
                }],
            }
        if self.calls == 1:
            return {
                "model": "local",
                "choices": [{
                    "message": {
                        "role": "assistant",
                        "content": "",
                        "tool_calls": [{
                            "id": "call_exact_999",
                            "type": "function",
                            "function": {
                                "name": "draft_communication",
                                "arguments": '{"channel":"mail","recipient":"a@b.com","body":"Hi"}',
                            },
                        }],
                    }
                }],
            }
        return {
            "model": "local",
            "choices": [{
                "message": {
                    "role": "assistant",
                    "content": "Drafted the email to a@b.com.",
                    "tool_calls": [],
                }
            }],
        }


def test_dash_branding_rules_and_proactive_fenced_json(tmp_path):
    rules = load_rules()
    assert rules.assistant_name == "Dash"
    assert "dash" in [a.lower() for a in (rules.identity.get("wake_aliases") or [])]

    rag = RagMemoryStore(tmp_path / "rag.db")
    core = ApprovalCoreClient()
    rt = BackendRuntime(rules=rules, rag=rag, core=core, ipc_token="tok")
    app = create_app(rt)
    with TestClient(app) as client:
        res = client.post(
            "/proactive/evaluate",
            headers={"X-IPC-Token": "tok"},
            json={"active_app": "Terminal", "window_title": "git", "ocr_text": "fatal: not on branch"},
        )
        assert res.status_code == 200
        body = res.json()
        assert body["should_speak"] is True
        assert body["message"] == "Switch branch first"


def test_approval_resumption_preserves_exact_tool_call_id(tmp_path, monkeypatch):
    async def fake_draft(**kwargs):
        return {"ok": True, "channel": kwargs.get("channel"), "recipient": kwargs.get("recipient")}

    monkeypatch.setattr("main.draft_communication", fake_draft)
    rag = RagMemoryStore(tmp_path / "rag.db")
    core = ApprovalCoreClient()
    rt = BackendRuntime(rules=load_rules(), rag=rag, core=core, ipc_token="tok")
    app = create_app(rt)
    with TestClient(app) as client:
        turn = client.post(
            "/turn",
            headers={"X-IPC-Token": "tok"},
            json={"text": "Email a@b.com saying Hi", "spoken_output": False},
        )
        assert turn.status_code == 200
        tjson = turn.json()
        assert tjson["status"] == "needs_confirmation"

        approved = client.post(
            "/tools/approve",
            headers={"X-IPC-Token": "tok"},
            json={
                "approval_token": tjson["approval_token"],
                "approved": True,
                "turn_id": tjson["turn_id"],
                "mode": "ask",
                "spoken_output": False,
            },
        )
        assert approved.status_code == 200
        assert approved.json()["status"] == "ok"
        resumed_msgs = core.seen_messages[-1]
        tool_msg = next(m for m in resumed_msgs if m.get("role") == "tool")
        assert tool_msg["tool_call_id"] == "call_exact_999"
        assert tool_msg["name"] == "draft_communication"


def test_fastapi_auth_turn_and_confirmation(tmp_path):
    rag = RagMemoryStore(tmp_path / "rag.db")
    rt = BackendRuntime(rules=load_rules(), rag=rag, core=FakeCoreClient(), ipc_token="secret-token")
    app = create_app(rt)

    with TestClient(app) as client:
        unauth = client.post("/turn", json={"text": "hi"})
        assert unauth.status_code == 401

        health = client.get("/health")
        assert health.status_code == 200

        res = client.post(
            "/turn",
            headers={"X-IPC-Token": "secret-token"},
            json={"text": "How are things?", "spoken_output": True},
        )
        assert res.status_code == 200
        body = res.json()
        assert body["reply"] == "Your notes say all systems are green."
        assert "<think>" not in body["reply"]

        blocked = client.post(
            "/tools/execute",
            headers={"X-IPC-Token": "secret-token"},
            json={"tool_name": "read_file", "args": {"path": "~/.ssh/id_ed25519"}},
        )
        assert blocked.status_code == 200
        assert blocked.json()["decision"] == "BLOCK"


def test_upstream_error_surfaces_as_502_and_silent_proactive(tmp_path):
    import httpx

    class FailingCoreClient(FakeCoreClient):
        async def chat_completion(self, **kwargs):
            if kwargs.get("json_mode"):
                return {
                    "model": "local",
                    "choices": [{"message": {"role": "assistant", "content": "SILENT"}}],
                }
            req = httpx.Request("POST", "https://127.0.0.1:18422/v1/chat/completions")
            resp = httpx.Response(502, json={"error": {"message": "No API key set for Gemini."}}, request=req)
            raise httpx.HTTPStatusError("Bad Gateway", request=req, response=resp)

    rag = RagMemoryStore(tmp_path / "rag.db")
    rt = BackendRuntime(rules=load_rules(), rag=rag, core=FailingCoreClient(), ipc_token="tok")
    app = create_app(rt)
    with TestClient(app) as client:
        turn = client.post("/turn", headers={"X-IPC-Token": "tok"}, json={"text": "Hello"})
        assert turn.status_code == 502
        assert "No API key set for Gemini." in turn.json()["detail"]

        pro = client.post(
            "/proactive/evaluate",
            headers={"X-IPC-Token": "tok"},
            json={"active_app": "Finder", "window_title": "", "ocr_text": "Desktop"},
        )
        assert pro.status_code == 200
        assert pro.json()["should_speak"] is False


def test_open_app_resolves_system_information_and_type_text_tool(tmp_path, monkeypatch):
    from tools.app_launcher import open_app, resolve_app_bundle

    resolved = resolve_app_bundle("System Information")
    assert resolved and resolved.endswith("System Information.app")
    alias_resolved = resolve_app_bundle("system info")
    assert alias_resolved and alias_resolved.endswith("System Information.app")

    launched_cmds = []

    class FakeProc:
        returncode = 0
        stdout = ""
        stderr = ""

    def fake_run(cmd, **kwargs):
        launched_cmds.append(cmd)
        return FakeProc()

    monkeypatch.setattr("tools.app_launcher.subprocess.run", fake_run)
    res = asyncio.run(open_app("System Information"))
    assert res["ok"] is True
    assert any("System Information.app" in part for part in launched_cmds[0])

    typed_calls = []

    async def fake_type_text(text: str, press_enter: bool = False):
        typed_calls.append((text, press_enter))
        return {"ok": True, "chars": len(text), "submitted": press_enter}

    monkeypatch.setattr("main.type_text_into_active_field", fake_type_text)

    class CaptureCore(FakeCoreClient):
        def __init__(self) -> None:
            super().__init__()
            self.seen_system_prompts = []

        async def chat_completion(self, **kwargs):
            msgs = kwargs.get("messages") or []
            if msgs and msgs[0].get("role") == "system":
                self.seen_system_prompts.append(msgs[0]["content"])
            return await super().chat_completion(**kwargs)

    core = CaptureCore()
    rt = BackendRuntime(rules=load_rules(), rag=RagMemoryStore(tmp_path / "rag.db"), core=core, ipc_token="tok")
    app = create_app(rt)
    with TestClient(app) as client:
        exec_res = client.post(
            "/tools/execute",
            headers={"X-IPC-Token": "tok"},
            json={"tool_name": "type_text", "args": {"text": "I'm vivek bharadwaj", "press_enter": False}},
        )
        assert exec_res.status_code == 200
        assert exec_res.json()["decision"] == "ALLOW"
        assert exec_res.json()["result"]["ok"] is True
        assert typed_calls == [("I'm vivek bharadwaj", False)]

        # Static system prompt prefix remains byte-identical across active_app switches (for KV cache hits).
        r1 = client.post("/turn", headers={"X-IPC-Token": "tok"}, json={"text": "Hello", "active_app": "Safari"})
        r2 = client.post("/turn", headers={"X-IPC-Token": "tok"}, json={"text": "Hi again", "active_app": "Notes"})
        assert r1.status_code == 200 and r2.status_code == 200
        assert core.seen_system_prompts[0] == core.seen_system_prompts[1]

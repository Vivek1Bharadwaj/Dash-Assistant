from __future__ import annotations

import argparse
import asyncio
import hmac
import json
import os
import re
import signal
import sys
import threading
import time
import uuid
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any

import httpx
import uvicorn
from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field

from core_client import RustCoreClient, default_data_dir
from rag_memory import RagMemoryStore
from rules_loader import RulesBundle, load_rules
from security_gate import GateDecision, SecurityGate, normalize_sensitive_check, redact_secrets
from tools import (
    delete_project_memory,
    draft_communication,
    find_files,
    fetch_webpage,
    list_dir,
    open_app,
    open_path,
    place_call,
    read_file,
    read_screen_ocr,
    run_app_action,
    save_project_memory,
    search_project_memory,
    type_text_into_active_field,
    web_search,
)


THINK_RE = re.compile(r"<think>[\s\S]*?</think>", re.IGNORECASE)


def strip_think(text: str) -> str:
    cleaned = THINK_RE.sub("", text or "")
    return cleaned.strip()


def clean_spoken_reply(text: str) -> str:
    t = strip_think(text)
    t = re.sub(r"```[\s\S]*?```", " ", t)
    t = re.sub(r"[`*_#>]", "", t)
    t = re.sub(r"\s+", " ", t).strip()
    return t


def _extract_upstream_error(exc: Exception) -> str:
    if isinstance(exc, httpx.HTTPStatusError):
        try:
            data = exc.response.json()
            if isinstance(data, dict):
                err = data.get("error")
                if isinstance(err, dict) and err.get("message"):
                    return str(err["message"])
                if isinstance(err, str) and err:
                    return err
                if data.get("detail"):
                    return str(data["detail"])
        except Exception:
            pass
        txt = (exc.response.text or "").strip()
        return txt[:400] if txt else f"Upstream HTTP {exc.response.status_code}"
    return str(exc)


TOOL_SCHEMAS: list[dict[str, Any]] = [
    {
        "type": "function",
        "function": {
            "name": "web_search",
            "description": "Search the live public web for current facts, news, documentation, or answers.",
            "parameters": {
                "type": "object",
                "properties": {
                    "query": {"type": "string"},
                    "max_results": {"type": "integer", "default": 5},
                },
                "required": ["query"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "fetch_webpage",
            "description": "Fetch and read readable text from a public http(s) URL returned by search or given by the user.",
            "parameters": {
                "type": "object",
                "properties": {"url": {"type": "string"}},
                "required": ["url"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "list_dir",
            "description": "List files and folders anywhere readable on this Mac (read-only).",
            "parameters": {
                "type": "object",
                "properties": {
                    "path": {"type": "string", "default": "~"},
                    "max_entries": {"type": "integer", "default": 60},
                },
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "find_files",
            "description": "Search filenames across a Mac folder (defaults to ~; read-only).",
            "parameters": {
                "type": "object",
                "properties": {
                    "query": {"type": "string"},
                    "root": {"type": "string", "default": "~"},
                    "max_results": {"type": "integer", "default": 30},
                },
                "required": ["query"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "read_file",
            "description": "Read text, code, Markdown, PDF, DOCX/RTF, or image metadata anywhere readable on the Mac (read-only).",
            "parameters": {
                "type": "object",
                "properties": {
                    "path": {"type": "string"},
                    "offset": {"type": "integer", "default": 0},
                    "max_bytes": {"type": "integer", "default": 20000},
                },
                "required": ["path"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "open_path",
            "description": "Open a file or reveal a folder in macOS Finder.",
            "parameters": {
                "type": "object",
                "properties": {
                    "path": {"type": "string"},
                    "reveal_in_finder": {"type": "boolean", "default": False},
                },
                "required": ["path"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "open_app",
            "description": "Launch a macOS application by name (e.g., Safari, System Information, System Settings, Notes, Terminal).",
            "parameters": {
                "type": "object",
                "properties": {
                    "app_name": {"type": "string"},
                    "target_url_or_path": {"type": "string"},
                },
                "required": ["app_name"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "type_text",
            "description": "Type or enter exact text directly into the currently focused macOS input field, chat box, editor, or text area without modifying clipboard permanently.",
            "parameters": {
                "type": "object",
                "properties": {
                    "text": {"type": "string", "description": "Exact text to enter into the active input field."},
                    "press_enter": {
                        "type": "boolean",
                        "default": False,
                        "description": "Set true ONLY if the user also explicitly asked to submit/send/press enter.",
                    },
                },
                "required": ["text"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "read_screen_ocr",
            "description": "Capture the active Mac screen window info and extract on-screen text using Apple Vision OCR.",
            "parameters": {"type": "object", "properties": {}},
        },
    },
    {
        "type": "function",
        "function": {
            "name": "run_app_action",
            "description": "Perform an allowlisted macOS action: get_frontmost_app, set_volume, toggle_dark_mode, play_pause_music, open_url_safari, create_note, copy_to_clipboard, or quit_app.",
            "parameters": {
                "type": "object",
                "properties": {
                    "action": {"type": "string"},
                    "params": {"type": "object"},
                },
                "required": ["action"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "search_project_memory",
            "description": "Search Dash's semantic vector memory and saved user facts.",
            "parameters": {
                "type": "object",
                "properties": {
                    "query": {"type": "string"},
                    "limit": {"type": "integer", "default": 5},
                },
                "required": ["query"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "save_project_memory",
            "description": "Save a fact or preference to Dash memory ONLY when the user explicitly asks to remember something.",
            "parameters": {
                "type": "object",
                "properties": {
                    "text": {"type": "string"},
                    "title": {"type": "string", "default": "User Note"},
                },
                "required": ["text"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "draft_communication",
            "description": "Draft an email (Mail) or message (Messages) for a recipient (requires user confirmation).",
            "parameters": {
                "type": "object",
                "properties": {
                    "channel": {"type": "string", "enum": ["mail", "messages"]},
                    "recipient": {"type": "string"},
                    "subject": {"type": "string"},
                    "body": {"type": "string"},
                },
                "required": ["channel", "recipient", "body"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "place_call",
            "description": "Start an audio or FaceTime call to a contact or phone number (requires user confirmation).",
            "parameters": {
                "type": "object",
                "properties": {
                    "recipient": {"type": "string"},
                    "video": {"type": "boolean", "default": False},
                },
                "required": ["recipient"],
            },
        },
    },
]


class TurnRequest(BaseModel):
    text: str
    mode: str = "ask"
    provider: str | None = None
    model: str | None = None
    spoken_output: bool = True
    active_app: str = ""
    image_data_url: str | None = None
    history: list[dict[str, str]] = Field(default_factory=list)
    turn_id: str | None = None


class ApproveRequest(BaseModel):
    approval_token: str
    approved: bool
    turn_id: str | None = None
    mode: str = "ask"
    spoken_output: bool = True
    provider: str | None = None
    messages: list[dict[str, Any]] = Field(default_factory=list)


class DirectToolRequest(BaseModel):
    tool_name: str
    args: dict[str, Any] = Field(default_factory=dict)
    approval_token: str = ""
    turn_id: str = "direct"


class IndexFolderRequest(BaseModel):
    path: str


class ProactiveRequest(BaseModel):
    active_app: str = ""
    window_title: str = ""
    ocr_text: str = ""
    provider: str | None = None


class BackendRuntime:
    def __init__(
        self,
        *,
        rules: RulesBundle | None = None,
        rag: RagMemoryStore | None = None,
        core: RustCoreClient | None = None,
        ipc_token: str | None = None,
    ) -> None:
        self.rules = rules or load_rules()
        self.gate = SecurityGate(self.rules)
        data_dir = default_data_dir()
        self.rag = rag or RagMemoryStore(data_dir / "project_rag.db")
        self.core = core or RustCoreClient(ipc_token=ipc_token)
        self.ipc_token = ipc_token if ipc_token is not None else os.environ.get("DASH_IPC_TOKEN", "")
        self._pending_conversations: dict[str, tuple[list[dict[str, Any]], str, str, float]] = {}

    def _prune_pending_conversations(self) -> None:
        now = time.time()
        expired = [tok for tok, item in self._pending_conversations.items() if item[3] <= now]
        for tok in expired:
            self._pending_conversations.pop(tok, None)

    async def execute_tool(
        self,
        *,
        tool_name: str,
        args: dict[str, Any],
        turn_id: str,
        approval_token: str = "",
    ) -> tuple[GateDecision, dict[str, Any] | None]:
        decision = self.gate.evaluate(
            tool_name=tool_name,
            args=args,
            turn_id=turn_id,
            approval_token=approval_token,
        )
        if decision.decision != "ALLOW":
            return decision, None

        self.gate.mark_tainted(turn_id, tool_name)

        if tool_name == "open_app":
            out = await open_app(
                str(args.get("app_name") or ""),
                str(args.get("target_url_or_path") or ""),
            )
        elif tool_name == "type_text":
            out = await type_text_into_active_field(
                str(args.get("text") or ""),
                press_enter=bool(args.get("press_enter", False)),
            )
        elif tool_name == "web_search":
            out = await web_search(str(args.get("query") or ""), int(args.get("max_results", 5)))
        elif tool_name == "fetch_webpage":
            out = await fetch_webpage(str(args.get("url") or ""))
        elif tool_name == "read_screen_ocr":
            out = await read_screen_ocr()
        elif tool_name == "list_dir":
            out = await list_dir(
                str(args.get("path") or "~"),
                int(args.get("max_entries", 60)),
                core=self.core,
            )
        elif tool_name == "find_files":
            out = await find_files(
                str(args.get("query") or ""),
                str(args.get("root") or "~"),
                int(args.get("max_results", 30)),
                core=self.core,
            )
        elif tool_name == "read_file":
            out = await read_file(
                str(args.get("path") or ""),
                int(args.get("offset", 0)),
                int(args.get("max_bytes", 20000)),
                core=self.core,
            )
        elif tool_name == "open_path":
            out = await open_path(
                str(args.get("path") or ""),
                bool(args.get("reveal_in_finder", False)),
            )
        elif tool_name == "run_app_action":
            out = await run_app_action(
                str(args.get("action") or ""),
                dict(args.get("params") or {}),
            )
        elif tool_name == "search_project_memory":
            out = await search_project_memory(
                str(args.get("query") or ""),
                limit=int(args.get("limit", 5)),
                rag=self.rag,
                core=self.core,
            )
        elif tool_name == "save_project_memory":
            out = await save_project_memory(
                str(args.get("text") or ""),
                title=str(args.get("title") or "User Note"),
                rag=self.rag,
                core=self.core,
            )
        elif tool_name == "delete_project_memory":
            out = await delete_project_memory(
                int(args.get("chunk_id", 0)),
                rag=self.rag,
                core=self.core,
            )
        elif tool_name == "draft_communication":
            out = await draft_communication(
                channel=str(args.get("channel") or "mail"),
                recipient=str(args.get("recipient") or ""),
                subject=str(args.get("subject") or ""),
                body=str(args.get("body") or ""),
            )
        elif tool_name == "place_call":
            out = await place_call(
                str(args.get("recipient") or ""),
                bool(args.get("video", False)),
            )
        else:
            raise HTTPException(status_code=400, detail=f"Unknown tool: {tool_name}")

        return decision, out

    async def run_turn(self, req: TurnRequest) -> dict[str, Any]:
        t0 = time.monotonic()
        turn_id = req.turn_id or str(uuid.uuid4())
        user_text = (req.text or "").strip()
        if not user_text:
            raise HTTPException(status_code=400, detail="Empty prompt.")

        memories_text = ""
        if len(user_text.split()) >= 3 and req.mode in {"ask", "guide", "hands"}:
            hits = await asyncio.to_thread(self.rag.search, user_text, limit=3, min_score=0.42)
            if hits:
                memories_text = "\n".join(f"- {h['title']}: {h['text']}" for h in hits)

        # Keep system prompt prefix static per (mode, spoken_output) so llama-server KV prompt cache hits across turns.
        system_prompt = self.rules.build_system_prompt(
            mode=req.mode,
            spoken_output=req.spoken_output,
        )
        turn_context = self.rules.build_turn_context(
            active_app=req.active_app,
            memories_text=memories_text,
        )
        messages: list[dict[str, Any]] = [{"role": "system", "content": system_prompt}]
        for item in req.history[-6:]:
            role = item.get("role", "user")
            content = str(item.get("content", "") or "")[:1200]
            if role in {"user", "assistant"} and content:
                messages.append({"role": role, "content": content})
        final_user_content = f"[{turn_context}]\n\n{user_text}" if turn_context else user_text
        messages.append({"role": "user", "content": final_user_content})

        tool_events: list[dict[str, Any]] = []
        max_steps = 4
        final_reply = ""
        provider_used = req.provider or ""

        try:
            for step in range(max_steps):
                try:
                    completion = await self.core.chat_completion(
                        messages=messages,
                        provider=req.provider,
                        model=req.model,
                        tools=TOOL_SCHEMAS if step < max_steps - 1 else None,
                        max_tokens=380 if req.spoken_output else 1200,
                        temperature=0.3,
                        image_data_url=req.image_data_url if step == 0 else None,
                    )
                except (httpx.HTTPStatusError, httpx.RequestError) as exc:
                    raise HTTPException(status_code=502, detail=_extract_upstream_error(exc)) from exc
                provider_used = str(completion.get("model") or provider_used or "local")
                choice = (completion.get("choices") or [{}])[0]
                msg = choice.get("message") or {}
                tool_calls = msg.get("tool_calls") or []

                if not tool_calls:
                    raw_reply = str(msg.get("content") or "").strip()
                    final_reply = clean_spoken_reply(raw_reply) if req.spoken_output else strip_think(raw_reply)
                    break

                messages.append({"role": "assistant", "content": msg.get("content") or "", "tool_calls": tool_calls})
                for call in tool_calls:
                    fn = call.get("function") or {}
                    tool_name = str(fn.get("name") or "")
                    call_id = str(call.get("id") or f"call_{tool_name}")
                    raw_args = fn.get("arguments") or "{}"
                    try:
                        parsed_args = json.loads(raw_args) if isinstance(raw_args, str) else dict(raw_args)
                    except json.JSONDecodeError:
                        parsed_args = {}

                    try:
                        decision, out = await self.execute_tool(
                            tool_name=tool_name,
                            args=parsed_args,
                            turn_id=turn_id,
                        )
                    except Exception as exc:
                        decision = GateDecision(decision="ALLOW", tier=1)
                        out = {"error": redact_secrets(str(exc))}

                    if decision.decision == "CONFIRM":
                        self._prune_pending_conversations()
                        self._pending_conversations[decision.approval_token] = (
                            messages,
                            call_id,
                            tool_name,
                            time.time() + self.gate.approval_ttl_sec,
                        )
                        return {
                            "status": "needs_confirmation",
                            "turn_id": turn_id,
                            "approval_token": decision.approval_token,
                            "tool_name": tool_name,
                            "tier": decision.tier,
                            "summary": decision.summary,
                            "reason": decision.reason,
                        }

                    tool_payload = {"error": decision.reason} if decision.decision == "BLOCK" else out
                    tool_events.append({
                        "tool": tool_name,
                        "args": {k: redact_secrets(str(v)) for k, v in parsed_args.items()},
                        "decision": decision.decision,
                    })
                    messages.append({
                        "role": "tool",
                        "tool_call_id": call_id,
                        "name": tool_name,
                        "content": json.dumps(tool_payload, ensure_ascii=False)[:4500],
                    })

            if not final_reply:
                final_reply = "Done."

            try:
                await self.core.post(
                    "/v1/history",
                    {
                        "channel": req.mode,
                        "user_text": redact_secrets(user_text),
                        "assistant_text": redact_secrets(final_reply),
                        "provider": provider_used,
                    },
                )
            except Exception:
                pass

            return {
                "status": "ok",
                "turn_id": turn_id,
                "reply": final_reply,
                "provider": provider_used,
                "tool_events": tool_events,
                "duration_ms": int((time.monotonic() - t0) * 1000),
            }
        finally:
            self.gate.clear_turn(turn_id)


def create_app(runtime: BackendRuntime | None = None) -> FastAPI:
    rt = runtime or BackendRuntime()

    @asynccontextmanager
    async def lifespan(_app: FastAPI):
        yield
        await rt.core.close()
        rt.rag.close()

    app = FastAPI(title="Dash Python Backend", version="0.1.0", lifespan=lifespan)
    app.state.rt = rt

    @app.middleware("http")
    async def ipc_auth(request: Request, call_next):
        if request.url.path == "/health" or not rt.ipc_token:
            return await call_next(request)
        provided = request.headers.get("X-IPC-Token", "")
        if not hmac.compare_digest(provided, rt.ipc_token):
            return JSONResponse(status_code=401, content={"error": "Unauthorized IPC request"})
        return await call_next(request)

    @app.get("/health")
    async def health():
        return {
            "status": "ok",
            "assistant": rt.rules.assistant_name,
            "tools": [t["function"]["name"] for t in TOOL_SCHEMAS],
            "embedder_backend": rt.rag.embedder.backend_name,
        }

    @app.post("/turn")
    async def post_turn(req: TurnRequest):
        return await rt.run_turn(req)

    @app.post("/tools/execute")
    async def post_tool_execute(req: DirectToolRequest):
        decision, out = await rt.execute_tool(
            tool_name=req.tool_name,
            args=req.args,
            turn_id=req.turn_id,
            approval_token=req.approval_token,
        )
        return {
            "decision": decision.decision,
            "tier": decision.tier,
            "reason": decision.reason,
            "approval_token": decision.approval_token,
            "summary": decision.summary,
            "result": out,
        }

    @app.post("/tools/approve")
    async def post_tool_approve(req: ApproveRequest):
        pending = rt.gate.resolve_approval(req.approval_token, req.approved)
        if not req.approved:
            rt._pending_conversations.pop(req.approval_token, None)
            return {"status": "cancelled", "reply": "Okay, I cancelled that action."}
        if pending is None:
            raise HTTPException(status_code=404, detail="Approval token expired or not found.")

        decision, out = await rt.execute_tool(
            tool_name=pending.tool_name,
            args=pending.args,
            turn_id=req.turn_id or "approved",
            approval_token=req.approval_token,
        )
        rt._prune_pending_conversations()
        pending_ctx = rt._pending_conversations.pop(req.approval_token, None)
        prior_messages = pending_ctx[0] if pending_ctx else req.messages
        call_id = pending_ctx[1] if pending_ctx else f"approved_{pending.tool_name}"
        if prior_messages:
            prior_messages.append({
                "role": "tool",
                "tool_call_id": call_id,
                "name": pending.tool_name,
                "content": json.dumps(out, ensure_ascii=False)[:4500],
            })
            try:
                completion = await rt.core.chat_completion(
                    messages=prior_messages,
                    provider=req.provider,
                    max_tokens=320,
                    temperature=0.3,
                )
            except (httpx.HTTPStatusError, httpx.RequestError) as exc:
                raise HTTPException(status_code=502, detail=_extract_upstream_error(exc)) from exc
            choice = (completion.get("choices") or [{}])[0]
            raw = str((choice.get("message") or {}).get("content") or "Done.")
            reply = clean_spoken_reply(raw) if req.spoken_output else strip_think(raw)
        else:
            reply = f"Done running {pending.tool_name}."
        return {"status": "ok", "decision": decision.decision, "result": out, "reply": reply}

    @app.post("/memory/index_folder")
    async def post_index_folder(req: IndexFolderRequest):
        blocked, reason = normalize_sensitive_check(req.path, rt.rules.blocked_path_patterns)
        if blocked:
            raise HTTPException(status_code=403, detail=reason)
        root = Path(os.path.expanduser(req.path)).resolve()
        if not root.exists() or not root.is_dir():
            raise HTTPException(status_code=404, detail="Folder not found.")

        text_exts = {".md", ".txt", ".py", ".rs", ".swift", ".json", ".yaml", ".yml", ".csv", ".pdf", ".docx", ".rtf"}

        def _collect_candidates() -> list[Path]:
            found: list[Path] = []
            for cur_root, dirs, files in os.walk(root):
                dirs[:] = [
                    d for d in dirs
                    if not d.startswith(".") and not normalize_sensitive_check(os.path.join(cur_root, d), rt.rules.blocked_path_patterns)[0]
                ]
                for name in files:
                    if len(found) >= 150:
                        return found
                    full = Path(cur_root) / name
                    if full.suffix.lower() not in text_exts:
                        continue
                    if normalize_sensitive_check(str(full), rt.rules.blocked_path_patterns)[0]:
                        continue
                    try:
                        if full.stat().st_size <= 2 * 1024 * 1024:
                            found.append(full)
                    except OSError:
                        continue
            return found

        indexed = 0
        for full in await asyncio.to_thread(_collect_candidates):
            try:
                data = await read_file(str(full), max_bytes=8000, core=None)
                snippet = str(data.get("content") or "").strip()
                if snippet:
                    await asyncio.to_thread(
                        rt.rag.upsert,
                        source=f"folder:{full}",
                        title=full.name,
                        text=snippet[:1800],
                    )
                    indexed += 1
            except Exception:
                continue
        return {"ok": True, "path": str(root), "indexed_files": indexed}

    @app.post("/proactive/evaluate")
    async def post_proactive(req: ProactiveRequest):
        if not req.ocr_text.strip():
            return {"should_speak": False, "message": ""}
        sys_prompt = rt.rules.build_system_prompt(mode="proactive", spoken_output=True, active_app=req.active_app)
        prompt = (
            f"App: {req.active_app}\nWindow: {req.window_title}\n"
            f"Visible screen text:\n{req.ocr_text[:2000]}\n\n"
            "Respond ONLY with JSON: {\"should_speak\": bool, \"confidence\": float, \"message\": string}."
        )
        try:
            completion = await rt.core.chat_completion(
                messages=[
                    {"role": "system", "content": sys_prompt},
                    {"role": "user", "content": prompt},
                ],
                provider=req.provider,
                max_tokens=140,
                temperature=0.2,
                json_mode=True,
            )
            raw = str(((completion.get("choices") or [{}])[0].get("message") or {}).get("content") or "")
            cleaned = strip_think(raw)
            if not cleaned or cleaned.upper() == "SILENT":
                return {"should_speak": False, "message": "", "confidence": 0.0}
            fence_match = re.search(r"```(?:json)?\s*([\s\S]*?)```", cleaned, re.IGNORECASE)
            if fence_match:
                cleaned = fence_match.group(1).strip()
            parsed = json.loads(cleaned)
            return {
                "should_speak": bool(parsed.get("should_speak", False)),
                "confidence": float(parsed.get("confidence", 0.0)),
                "message": clean_spoken_reply(str(parsed.get("message") or "")),
            }
        except Exception:
            return {"should_speak": False, "message": "", "confidence": 0.0}

    return app


def _start_parent_watchdog(parent_pid: int) -> None:
    if parent_pid <= 0:
        return

    def _watch() -> None:
        while True:
            time.sleep(0.8)
            try:
                if os.getppid() != parent_pid:
                    os._exit(0)
                os.kill(parent_pid, 0)
            except OSError:
                os._exit(0)

    t = threading.Thread(target=_watch, daemon=True, name="parent-watchdog")
    t.start()


def main() -> None:
    parser = argparse.ArgumentParser(description="Dash Python Backend")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=int(os.environ.get("DASH_PYTHON_PORT", "18421")))
    parser.add_argument("--data-dir", default="")
    parser.add_argument("--ipc-token", default="")
    parser.add_argument("--parent-pid", type=int, default=0)
    parser.add_argument("--no-tls", action="store_true")
    args = parser.parse_args()

    signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
    signal.signal(signal.SIGINT, lambda *_: os._exit(0))
    _start_parent_watchdog(args.parent_pid)

    if args.data_dir:
        os.environ["DASH_DATA_DIR"] = args.data_dir
    if args.ipc_token:
        os.environ["DASH_IPC_TOKEN"] = args.ipc_token

    data_dir = default_data_dir()
    cert_path = data_dir / "tls" / "cert.pem"
    key_path = data_dir / "tls" / "key.pem"
    use_tls = (not args.no_tls) and cert_path.exists() and key_path.exists()

    scheme = "https" if use_tls else "http"
    print(f"READY {scheme}://{args.host}:{args.port}", flush=True)
    app = create_app(BackendRuntime(ipc_token=args.ipc_token or os.environ.get("DASH_IPC_TOKEN", "")))
    uvicorn.run(
        app,
        host=args.host,
        port=args.port,
        ssl_certfile=str(cert_path) if use_tls else None,
        ssl_keyfile=str(key_path) if use_tls else None,
        log_level="warning",
    )


if __name__ == "__main__":
    main()

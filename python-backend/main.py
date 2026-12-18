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
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any

import httpx
import uvicorn
from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import JSONResponse, StreamingResponse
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


THINK_RE = re.compile(r"<think>[\s\S]*?(?:</think>|$)", re.IGNORECASE)
TOOL_XML_BLOCK_RE = re.compile(r"<(?:tool_call|toolcall)\b[^>]*>[\s\S]*?(?:</(?:tool_call|toolcall)>|$)", re.IGNORECASE)
FUNC_XML_BLOCK_RE = re.compile(r"<function\s*=[\s\S]*?(?:</function>|$)", re.IGNORECASE)
STRAY_TOOL_TAG_RE = re.compile(r"</?(?:tool_call|toolcall|function|parameter)(?:\b[^>]*)?>?", re.IGNORECASE)


def _strip_json_tool_blobs(text: str) -> str:
    """Removes standalone or trailing JSON objects/arrays that represent serialized tool calls."""
    s = (text or "").strip()
    if not s:
        return ""
    decoder = json.JSONDecoder()
    out: list[str] = []
    i = 0
    n = len(s)
    while i < n:
        ch = s[i]
        if ch in "{[":
            try:
                obj, end_rel = decoder.raw_decode(s[i:])
                is_tool_json = False
                if isinstance(obj, dict) and (
                    ("name" in obj and ("arguments" in obj or "parameters" in obj or "input" in obj))
                    or "tool_calls" in obj
                    or "tool_call" in obj
                    or "functionCall" in obj
                ):
                    is_tool_json = True
                elif isinstance(obj, list) and obj and all(
                    isinstance(item, dict) and ("name" in item or "function" in item or "tool_calls" in item)
                    for item in obj
                ):
                    is_tool_json = True
                if is_tool_json:
                    i += end_rel
                    continue
            except json.JSONDecodeError:
                pass
        out.append(ch)
        i += 1
    return "".join(out).strip()


def strip_tool_artifacts(text: str) -> str:
    t = TOOL_XML_BLOCK_RE.sub(" ", text or "")
    t = FUNC_XML_BLOCK_RE.sub(" ", t)
    t = STRAY_TOOL_TAG_RE.sub(" ", t)
    t = _strip_json_tool_blobs(t)
    return re.sub(r"\n{3,}", "\n\n", t).strip()


def strip_think(text: str) -> str:
    cleaned = THINK_RE.sub("", text or "")
    return strip_tool_artifacts(cleaned)


def clean_spoken_reply(text: str) -> str:
    t = THINK_RE.sub("", text or "")
    t = TOOL_XML_BLOCK_RE.sub(" ", t)
    t = FUNC_XML_BLOCK_RE.sub(" ", t)
    t = re.sub(r"```(?:json)?\s*([\s\S]*?)```", lambda m: " " if ('"name"' in m.group(1) or "tool_call" in m.group(1)) else " ", t)
    t = _strip_json_tool_blobs(t)
    t = STRAY_TOOL_TAG_RE.sub(" ", t)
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


KNOWN_TOOL_NAMES = {t["function"]["name"] for t in TOOL_SCHEMAS}

_TOOL_CUES_RE = re.compile(
    r"(?:\b(?:open|launch|close|quit|type|enter|insert|paste|press|"
    r"screen|see|look|capture|read|file|files|folder|folders|dir|directory|path|"
    r"find|search|browse|web|google|internet|latest|recent|today|currently|"
    r"news|weather|price|stock|score|remember|memory|memories|forget|note|notes|"
    r"email|mail|message|messages|call|facetime|volume|mute|copy|"
    r"clipboard|safari|terminal|system|settings|finder|app|application|window|"
    r"visible|showing)\b|(?:dark|light)\s+mode|write\s+(?:in|into|to|on)\b|send\s+(?:a\s+)?text\b|"
    r"who\s+won|what\s+happened|what(?:'s|s|\s+is)\s+on|https?://|www\.|~/|/)",
    re.IGNORECASE,
)


def _turn_needs_tools(user_text: str, mode: str) -> bool:
    if mode in {"guide", "hands"}:
        return True
    return bool(_TOOL_CUES_RE.search(user_text or ""))


def _extract_inline_tool_calls(raw_text: str) -> list[dict[str, Any]]:
    """Recovers explicit <tool_call> or JSON function calls if local LLM put them in content instead of tool_calls."""
    text = THINK_RE.sub("", raw_text or "").strip()
    if not text:
        return []
    recovered: list[dict[str, Any]] = []

    for m in re.finditer(r"<function\s*=\s*([a-zA-Z0-9_]+)\s*>([\s\S]*?)(?:</function>|</tool_call>|$)", text, re.IGNORECASE):
        name = m.group(1).strip()
        if name not in KNOWN_TOOL_NAMES:
            continue
        body = m.group(2)
        args: dict[str, Any] = {}
        for pm in re.finditer(r"<parameter\s*=\s*([a-zA-Z0-9_]+)\s*>([\s\S]*?)</parameter>", body, re.IGNORECASE):
            val_raw = pm.group(2).strip()
            try:
                args[pm.group(1).strip()] = json.loads(val_raw)
            except Exception:
                args[pm.group(1).strip()] = val_raw
        recovered.append({
            "id": f"call_inline_{len(recovered)}",
            "type": "function",
            "function": {"name": name, "arguments": json.dumps(args)},
        })
    if recovered:
        return recovered

    decoder = json.JSONDecoder()
    i = 0
    while i < len(text):
        if text[i] in "{[":
            try:
                obj, end_rel = decoder.raw_decode(text[i:])
                i += end_rel
                items = obj if isinstance(obj, list) else [obj]
                for item in items:
                    if not isinstance(item, dict):
                        continue
                    name = str(item.get("name") or item.get("tool") or "").strip()
                    if name in KNOWN_TOOL_NAMES:
                        raw_args = item.get("arguments") or item.get("parameters") or item.get("input") or {}
                        args = raw_args if isinstance(raw_args, dict) else {}
                        recovered.append({
                            "id": f"call_inline_{len(recovered)}",
                            "type": "function",
                            "function": {"name": name, "arguments": json.dumps(args)},
                        })
                continue
            except json.JSONDecodeError:
                pass
        i += 1
    return recovered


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

    async def _iter_turn_events(self, req: TurnRequest, *, stream_tokens: bool) -> AsyncIterator[dict[str, Any]]:
        t0 = time.monotonic()
        turn_id = req.turn_id or str(uuid.uuid4())
        user_text = (req.text or "").strip()
        if not user_text:
            yield {"type": "error", "status_code": 400, "detail": "Empty prompt."}
            return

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

        active_tools = TOOL_SCHEMAS if _turn_needs_tools(user_text, req.mode) else None
        tool_events: list[dict[str, Any]] = []
        max_steps = 5
        final_reply = ""
        provider_used = req.provider or ""
        failed_call_counts: dict[str, int] = {}
        last_tool_error = ""
        can_stream = stream_tokens and callable(getattr(self.core, "stream_chat_completion", None))

        try:
            for step in range(max_steps):
                is_final_synthesis = step == max_steps - 1
                step_messages = list(messages)
                if is_final_synthesis and tool_events:
                    step_messages.append({
                        "role": "system",
                        "content": "Respond directly to the user in plain natural text only. Do NOT output JSON, XML, or <tool_call> syntax.",
                    })
                step_tools = active_tools if not is_final_synthesis else None
                try:
                    if can_stream:
                        raw_parts: list[str] = []
                        tool_acc: dict[int, dict[str, Any]] = {}
                        hold_buf = ""
                        emitted_live = False
                        suppress_live = False
                        async for chunk in self.core.stream_chat_completion(
                            messages=step_messages,
                            provider=req.provider,
                            model=req.model,
                            tools=step_tools,
                            max_tokens=380 if req.spoken_output else 1200,
                            temperature=0.3,
                            image_data_url=req.image_data_url if step == 0 else None,
                        ):
                            if not provider_used and chunk.get("model"):
                                provider_used = str(chunk["model"])
                            c0 = (chunk.get("choices") or [{}])[0]
                            delta = c0.get("delta") or {}
                            for tc in delta.get("tool_calls") or []:
                                idx = int(tc.get("index", 0))
                                entry = tool_acc.setdefault(idx, {"id": "", "type": "function", "function": {"name": "", "arguments": ""}})
                                if tc.get("id"):
                                    entry["id"] = str(tc["id"])
                                fn = tc.get("function") or {}
                                if fn.get("name"):
                                    entry["function"]["name"] += str(fn["name"])
                                if fn.get("arguments"):
                                    entry["function"]["arguments"] += str(fn["arguments"])
                                suppress_live = True
                            dt = delta.get("content")
                            if isinstance(dt, str) and dt:
                                raw_parts.append(dt)
                                if not suppress_live:
                                    hold_buf += dt
                                    hold_buf = THINK_RE.sub("", hold_buf) if ("</think>" in hold_buf or not hold_buf.lstrip().startswith("<think")) else hold_buf
                                    stripped_lead = hold_buf.lstrip()
                                    if stripped_lead.startswith("<think") and "</think>" not in stripped_lead:
                                        continue
                                    if any(m in hold_buf for m in ("<tool_call", "<toolcall", "<function=", '{"name"', '{"tool_call')):
                                        suppress_live = True
                                        continue
                                    if not emitted_live and (
                                        (stripped_lead.startswith("<") and len(stripped_lead) < 16)
                                        or (stripped_lead.startswith("{") and len(stripped_lead) < 24)
                                        or (stripped_lead.startswith("[") and len(stripped_lead) < 24)
                                    ):
                                        continue
                                    if hold_buf:
                                        out_chunk = re.sub(r"[`*_#>]+", "", hold_buf) if req.spoken_output else hold_buf
                                        hold_buf = ""
                                        if out_chunk:
                                            emitted_live = True
                                            yield {"type": "delta", "text": out_chunk}
                        raw_content = "".join(raw_parts)
                        tool_calls = [tool_acc[k] for k in sorted(tool_acc)]
                        if not tool_calls and not is_final_synthesis:
                            tool_calls = _extract_inline_tool_calls(raw_content)
                        if not tool_calls and not suppress_live and hold_buf and not emitted_live:
                            cleaned_tail = clean_spoken_reply(hold_buf) if req.spoken_output else strip_think(hold_buf)
                            if cleaned_tail:
                                yield {"type": "delta", "text": cleaned_tail}
                    else:
                        completion = await self.core.chat_completion(
                            messages=step_messages,
                            provider=req.provider,
                            model=req.model,
                            tools=step_tools,
                            max_tokens=380 if req.spoken_output else 1200,
                            temperature=0.3,
                            image_data_url=req.image_data_url if step == 0 else None,
                        )
                        provider_used = str(completion.get("model") or provider_used or "local")
                        choice = (completion.get("choices") or [{}])[0]
                        msg = choice.get("message") or {}
                        raw_content = str(msg.get("content") or "")
                        tool_calls = msg.get("tool_calls") or []
                        if not tool_calls and not is_final_synthesis:
                            tool_calls = _extract_inline_tool_calls(raw_content)
                except (httpx.HTTPStatusError, httpx.RequestError) as exc:
                    yield {"type": "error", "status_code": 502, "detail": _extract_upstream_error(exc)}
                    return

                provider_used = provider_used or "local"
                if not tool_calls:
                    raw_reply = raw_content.strip()
                    cleaned = clean_spoken_reply(raw_reply) if req.spoken_output else strip_think(raw_reply)
                    if not cleaned and last_tool_error:
                        cleaned = f"I couldn't complete that because {last_tool_error}"
                    final_reply = cleaned
                    break

                messages.append({
                    "role": "assistant",
                    "content": strip_tool_artifacts(raw_content) if raw_content else "",
                    "tool_calls": tool_calls,
                })
                abort_to_user = False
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
                        out = {"ok": False, "error": redact_secrets(str(exc))}

                    if decision.decision == "CONFIRM":
                        self._prune_pending_conversations()
                        self._pending_conversations[decision.approval_token] = (
                            messages,
                            call_id,
                            tool_name,
                            time.time() + self.gate.approval_ttl_sec,
                        )
                        yield {
                            "type": "result",
                            "data": {
                                "status": "needs_confirmation",
                                "turn_id": turn_id,
                                "approval_token": decision.approval_token,
                                "tool_name": tool_name,
                                "tier": decision.tier,
                                "summary": decision.summary,
                                "reason": decision.reason,
                            },
                        }
                        return

                    tool_payload: dict[str, Any] | Any = {"error": decision.reason} if decision.decision == "BLOCK" else out
                    if isinstance(tool_payload, dict) and tool_payload.get("error"):
                        last_tool_error = str(tool_payload["error"])
                        fail_key = f"{tool_name}:{json.dumps(parsed_args, sort_keys=True)}"
                        failed_call_counts[fail_key] = failed_call_counts.get(fail_key, 0) + 1
                        if tool_payload.get("permission_denied") or failed_call_counts[fail_key] >= 2:
                            tool_payload = dict(tool_payload)
                            tool_payload["instruction"] = "Do NOT call this tool again in this turn. Tell the user the exact error concisely in plain English without any JSON or XML tags."
                            if tool_payload.get("permission_denied") and tool_name == "read_screen_ocr":
                                abort_to_user = True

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

                if abort_to_user and last_tool_error:
                    final_reply = clean_spoken_reply(last_tool_error) if req.spoken_output else last_tool_error
                    break

            if not final_reply:
                final_reply = f"I couldn't complete that because {last_tool_error}" if last_tool_error else "Done."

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

            yield {
                "type": "result",
                "data": {
                    "status": "ok",
                    "turn_id": turn_id,
                    "reply": final_reply,
                    "provider": provider_used,
                    "tool_events": tool_events,
                    "duration_ms": int((time.monotonic() - t0) * 1000),
                },
            }
        finally:
            self.gate.clear_turn(turn_id)

    async def run_turn(self, req: TurnRequest) -> dict[str, Any]:
        async for ev in self._iter_turn_events(req, stream_tokens=False):
            if ev["type"] == "error":
                raise HTTPException(status_code=int(ev["status_code"]), detail=str(ev["detail"]))
            if ev["type"] == "result":
                return ev["data"]
        raise HTTPException(status_code=500, detail="Turn completed without result.")

    async def stream_turn(self, req: TurnRequest) -> AsyncIterator[str]:
        async for ev in self._iter_turn_events(req, stream_tokens=True):
            if ev["type"] == "error":
                yield json.dumps({"type": "error", "status_code": ev["status_code"], "detail": ev["detail"]}) + "\n"
                return
            if ev["type"] == "delta":
                yield json.dumps({"type": "delta", "text": ev["text"]}) + "\n"
            elif ev["type"] == "result":
                yield json.dumps({"type": "done", "payload": ev["data"]}) + "\n"
                return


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

    @app.post("/turn/stream")
    async def post_turn_stream(req: TurnRequest):
        return StreamingResponse(rt.stream_turn(req), media_type="application/x-ndjson")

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
            f"Visible screen text:\n{req.ocr_text[:1200]}\n\n"
            "If there is meaningful task, article, code, or app content visible, give a brief natural 1-sentence spoken remark/tip relevant to what they are doing. "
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

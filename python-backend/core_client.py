from __future__ import annotations

import json
import os
import ssl
from collections.abc import AsyncIterator
from pathlib import Path
from typing import Any

import httpx


def default_data_dir() -> Path:
    env_dir = os.environ.get("DASH_DATA_DIR")
    if env_dir:
        return Path(env_dir)
    return Path.home() / "Library" / "Application Support" / "Dash"


class RustCoreClient:
    """Async HTTPS client talking to dash-core with pinned self-signed cert and X-IPC-Token."""

    def __init__(
        self,
        base_url: str | None = None,
        cert_path: Path | None = None,
        ipc_token: str | None = None,
    ) -> None:
        port = os.environ.get("DASH_CORE_PORT", "18422")
        self.base_url = (base_url or os.environ.get("DASH_CORE_URL") or f"https://127.0.0.1:{port}").rstrip("/")
        self.cert_path = cert_path or (
            Path(os.environ["DASH_CORE_CERT_PATH"])
            if os.environ.get("DASH_CORE_CERT_PATH")
            else default_data_dir() / "tls" / "cert.pem"
        )
        self.ipc_token = ipc_token if ipc_token is not None else os.environ.get("DASH_IPC_TOKEN", "")
        self._client: httpx.AsyncClient | None = None

    def _headers(self) -> dict[str, str]:
        headers = {"Content-Type": "application/json"}
        if self.ipc_token:
            headers["X-IPC-Token"] = self.ipc_token
        return headers

    def _ssl_context(self) -> ssl.SSLContext | bool:
        if self.cert_path.exists():
            ctx = ssl.create_default_context(cafile=str(self.cert_path))
            return ctx
        return True

    async def client(self) -> httpx.AsyncClient:
        if self._client is None:
            self._client = httpx.AsyncClient(
                base_url=self.base_url,
                headers=self._headers(),
                verify=self._ssl_context(),
                timeout=httpx.Timeout(120.0, connect=10.0),
            )
        return self._client

    async def close(self) -> None:
        if self._client is not None:
            await self._client.aclose()
            self._client = None

    async def get(self, path: str) -> dict[str, Any]:
        c = await self.client()
        resp = await c.get(path)
        resp.raise_for_status()
        return resp.json()

    async def post(self, path: str, payload: dict[str, Any]) -> dict[str, Any]:
        c = await self.client()
        resp = await c.post(path, json=payload)
        resp.raise_for_status()
        return resp.json()

    async def chat_completion(
        self,
        *,
        messages: list[dict[str, Any]],
        provider: str | None = None,
        model: str | None = None,
        tools: list[dict[str, Any]] | None = None,
        max_tokens: int = 420,
        temperature: float = 0.3,
        image_data_url: str | None = None,
        json_mode: bool = False,
    ) -> dict[str, Any]:
        body: dict[str, Any] = {
            "messages": messages,
            "stream": False,
            "max_tokens": max_tokens,
            "temperature": temperature,
        }
        if provider:
            body["provider"] = provider
        if model:
            body["model"] = model
        if tools:
            body["tools"] = tools
        if image_data_url:
            body["image_data_url"] = image_data_url
        if json_mode:
            body["json_mode"] = True
        return await self.post("/v1/chat/completions", body)

    async def stream_chat_completion(
        self,
        *,
        messages: list[dict[str, Any]],
        provider: str | None = None,
        model: str | None = None,
        tools: list[dict[str, Any]] | None = None,
        max_tokens: int = 420,
        temperature: float = 0.3,
        image_data_url: str | None = None,
    ) -> AsyncIterator[dict[str, Any]]:
        body: dict[str, Any] = {
            "messages": messages,
            "stream": True,
            "max_tokens": max_tokens,
            "temperature": temperature,
        }
        if provider:
            body["provider"] = provider
        if model:
            body["model"] = model
        if tools:
            body["tools"] = tools
        if image_data_url:
            body["image_data_url"] = image_data_url
        c = await self.client()
        async with c.stream("POST", "/v1/chat/completions", json=body) as resp:
            resp.raise_for_status()
            async for line in resp.aiter_lines():
                s = line.strip()
                if not s.startswith("data:"):
                    continue
                data = s[5:].strip()
                if not data or data == "[DONE]":
                    break
                chunk = json.loads(data)
                if isinstance(chunk, dict) and chunk.get("error"):
                    err_obj = chunk["error"]
                    err_msg = err_obj.get("message") if isinstance(err_obj, dict) else str(err_obj)
                    raise httpx.HTTPStatusError(
                        err_msg or "Upstream error",
                        request=resp.request,
                        response=httpx.Response(502, json=chunk, request=resp.request),
                    )
                yield chunk

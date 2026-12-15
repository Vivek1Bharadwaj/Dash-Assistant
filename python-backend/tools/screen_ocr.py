from __future__ import annotations

import asyncio
import json
import os
import socket
import subprocess
import tempfile
from pathlib import Path
from typing import Any


MAX_OCR_CHARS = 8000


def _query_native_ocr_socket(region: str = "full") -> dict[str, Any] | None:
    sock_path = os.environ.get("DASH_NATIVE_OCR_SOCK", "").strip()
    if not sock_path or not Path(sock_path).exists():
        return None
    token = os.environ.get("DASH_IPC_TOKEN", "")
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
            s.settimeout(30.0)
            s.connect(sock_path)
            req = json.dumps({"token": token, "region": region, "prompt": True}) + "\n"
            s.sendall(req.encode("utf-8"))
            chunks: list[bytes] = []
            while True:
                data = s.recv(8192)
                if not data:
                    break
                chunks.append(data)
                if b"\n" in data:
                    break
        raw = b"".join(chunks).split(b"\n", 1)[0].decode("utf-8", errors="replace").strip()
        if not raw:
            return None
        parsed = json.loads(raw)
        if isinstance(parsed, dict) and "ok" in parsed:
            return parsed
    except Exception:
        return None
    return None


def _find_dash_ocr_binary() -> Path | None:
    env_bin = os.environ.get("DASH_OCR_BIN")
    if env_bin and Path(env_bin).exists():
        return Path(env_bin)
    root = Path(__file__).resolve().parent.parent.parent
    candidates = [
        root / "swift-app" / ".build" / "release" / "dash-ocr",
        root / "swift-app" / ".build" / "debug" / "dash-ocr",
        Path(__file__).resolve().parent.parent.parent / "bin" / "dash-ocr",
        Path(__file__).resolve().parent.parent / "bin" / "dash-ocr",
    ]
    for cand in candidates:
        if cand.exists() and os.access(cand, os.X_OK):
            return cand
    return None


def _get_frontmost_window_info() -> tuple[str, str]:
    script = (
        'tell application "System Events"\n'
        'set fp to first application process whose frontmost is true\n'
        'set appName to name of fp\n'
        'set winName to ""\n'
        'try\n'
        'set winName to name of front window of fp\n'
        'end try\n'
        'return appName & "||" & winName\n'
        'end tell'
    )
    proc = subprocess.run(
        ["/usr/bin/osascript", "-e", script],
        capture_output=True,
        text=True,
        timeout=5,
        check=False,
    )
    if proc.returncode == 0 and "||" in proc.stdout:
        app_name, win_name = proc.stdout.strip().split("||", 1)
        return app_name.strip(), win_name.strip()
    return "", ""


async def read_screen_ocr(region: str = "full") -> dict[str, Any]:
    native = await asyncio.to_thread(_query_native_ocr_socket, region)
    if native is not None:
        return {
            "ok": bool(native.get("ok", False)),
            "permission_denied": bool(native.get("permission_denied", False)),
            "active_app": str(native.get("active_app") or ""),
            "window_title": str(native.get("window_title") or ""),
            "text": str(native.get("text") or "")[:MAX_OCR_CHARS],
            "error": str(native.get("error") or ""),
        }

    app_name, win_name = await asyncio.to_thread(_get_frontmost_window_info)
    fd, tmp_path = tempfile.mkstemp(prefix="dash_ocr_", suffix=".png")
    os.close(fd)
    try:
        cap = await asyncio.to_thread(
            subprocess.run,
            ["/usr/sbin/screencapture", "-x", tmp_path],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        if cap.returncode != 0 or not Path(tmp_path).exists():
            return {
                "ok": False,
                "permission_denied": True,
                "active_app": app_name,
                "window_title": win_name,
                "text": "",
                "error": cap.stderr.strip() or "screencapture failed (check Screen Recording permission).",
            }

        ocr_bin = _find_dash_ocr_binary()
        if ocr_bin is None:
            return {
                "ok": False,
                "active_app": app_name,
                "window_title": win_name,
                "text": "",
                "error": "dash-ocr helper binary not built yet.",
            }

        proc = await asyncio.to_thread(
            subprocess.run,
            [str(ocr_bin), tmp_path],
            capture_output=True,
            text=True,
            timeout=35,
            check=False,
        )
        text = proc.stdout.strip()[:MAX_OCR_CHARS]
        if proc.returncode == 0 and not text:
            return {
                "ok": False,
                "active_app": app_name,
                "window_title": win_name,
                "text": "",
                "error": "Screen capture contained no readable text. Verify Screen Recording permission for Dash in System Settings.",
            }
        return {
            "ok": proc.returncode == 0,
            "active_app": app_name,
            "window_title": win_name,
            "text": text,
            "error": proc.stderr.strip() if proc.returncode != 0 else "",
        }
    finally:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass

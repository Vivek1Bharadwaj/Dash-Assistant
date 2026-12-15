from __future__ import annotations

import asyncio
import os
import subprocess
import tempfile
from pathlib import Path
from typing import Any


MAX_OCR_CHARS = 8000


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
    app_name, win_name = await asyncio.to_thread(_get_frontmost_window_info)
    fd, tmp_path = tempfile.mkstemp(prefix="dash_ocr_", suffix=".png")
    os.close(fd)
    try:
        cap = await asyncio.to_thread(
            subprocess.run,
            ["/usr/sbin/screencapture", "-x", "-C", tmp_path],
            capture_output=True,
            text=True,
            timeout=8,
            check=False,
        )
        if cap.returncode != 0 or not Path(tmp_path).exists():
            return {
                "ok": False,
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
            timeout=15,
            check=False,
        )
        text = proc.stdout.strip()[:MAX_OCR_CHARS]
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

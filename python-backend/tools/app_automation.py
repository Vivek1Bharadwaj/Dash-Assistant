from __future__ import annotations

import asyncio
import html
import json
import os
import subprocess
import threading
from pathlib import Path
from typing import Any


def _find_dash_hands_binary() -> Path | None:
    env_bin = os.environ.get("DASH_HANDS_BIN", "").strip()
    if env_bin and Path(env_bin).exists():
        return Path(env_bin)
    root = Path(__file__).resolve().parent.parent.parent
    candidates = [
        root / "swift-app" / ".build" / "release" / "dash-hands",
        root / "swift-app" / ".build" / "debug" / "dash-hands",
        Path(__file__).resolve().parent.parent / "bin" / "dash-hands",
    ]
    for cand in candidates:
        if cand.exists() and os.access(cand, os.X_OK):
            return cand
    return None


def _run_dash_hands_text_sync(text: str, press_enter: bool = False) -> dict[str, Any]:
    bin_path = _find_dash_hands_binary()
    if bin_path is None:
        return {"ok": False, "error": "dash-hands accessibility helper binary is not available."}
    try:
        self_pid = int(os.environ.get("DASH_SELF_PID", "0") or "0")
    except ValueError:
        self_pid = 0

    proc = subprocess.Popen(
        [str(bin_path)],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    watchdog = threading.Timer(6.0, proc.kill)
    watchdog.daemon = True
    watchdog.start()
    try:
        assert proc.stdin is not None and proc.stdout is not None
        ready_line = proc.stdout.readline()
        if not ready_line:
            return {"ok": False, "error": "dash-hands failed to start."}

        fg_req: dict[str, Any] = {"id": 1, "op": "fg"}
        if self_pid > 0:
            fg_req["ignorePid"] = self_pid
        proc.stdin.write(json.dumps(fg_req) + "\n")
        proc.stdin.flush()

        fg_line = proc.stdout.readline()
        fg_res: dict[str, Any] = {}
        try:
            fg_res = json.loads(fg_line) if fg_line else {}
        except json.JSONDecodeError:
            fg_res = {}

        if not fg_res.get("trusted", True):
            return {
                "ok": False,
                "error": "Accessibility permission is off for Dash; enable it in System Settings -> Privacy & Security -> Accessibility.",
            }

        target_pid = int(fg_res.get("pid") or 0)
        text_req: dict[str, Any] = {
            "id": 2,
            "op": "keys.text",
            "text": text,
            "enter": bool(press_enter),
            "paste": True,
        }
        if target_pid > 0:
            text_req["pid"] = target_pid
        if self_pid > 0:
            text_req["selfPid"] = self_pid

        proc.stdin.write(json.dumps(text_req) + "\n")
        proc.stdin.flush()
        proc.stdin.close()

        out_line = proc.stdout.readline()
        proc.wait(timeout=4)
        res = json.loads(out_line) if out_line else {}
        if res.get("ok"):
            return {
                "ok": True,
                "chars": res.get("chars", len(text)),
                "how": res.get("how", "paste"),
                "window": res.get("window", fg_res.get("title", "")),
                "target_app": fg_res.get("process", ""),
                "submitted": bool(res.get("submitted", False)),
            }
        return {
            "ok": False,
            "error": str(res.get("error") or res.get("refused") or "Could not enter text into focused field."),
            "window": res.get("window", fg_res.get("title", "")),
        }
    except Exception as exc:
        return {"ok": False, "error": f"Failed to enter text: {exc}"}
    finally:
        watchdog.cancel()
        try:
            if proc.poll() is None:
                proc.kill()
        except Exception:
            pass


async def type_text_into_active_field(text: str, press_enter: bool = False) -> dict[str, Any]:
    clean = str(text or "")
    if not clean:
        raise ValueError("text is required.")
    return await asyncio.to_thread(_run_dash_hands_text_sync, clean, bool(press_enter))


def _run_osascript_with_argv(script: str, *args: str) -> tuple[bool, str, str]:
    proc = subprocess.run(
        ["/usr/bin/osascript", "-e", script, *args],
        capture_output=True,
        text=True,
        timeout=10,
        check=False,
    )
    return proc.returncode == 0, proc.stdout.strip(), proc.stderr.strip()


async def _run_osascript_async(script: str, *args: str) -> tuple[bool, str, str]:
    return await asyncio.to_thread(_run_osascript_with_argv, script, *args)


async def run_app_action(action: str, params: dict[str, Any] | None = None) -> dict[str, Any]:
    params = params or {}
    act = (action or "").strip()

    if act == "get_frontmost_app":
        script = (
            'tell application "System Events" to get {name, bundle identifier} of '
            "(first application process whose frontmost is true)"
        )
        ok, out, err = await _run_osascript_async(script)
        return {"ok": ok, "action": act, "output": out, "error": err}

    if act == "set_volume":
        level = max(0, min(100, int(params.get("level", 50))))
        ok, out, err = await _run_osascript_async(f"set volume output volume {level}")
        return {"ok": ok, "action": act, "level": level, "error": err}

    if act == "toggle_dark_mode":
        script = 'tell application "System Events" to tell appearance preferences to set dark mode to not dark mode'
        ok, out, err = await _run_osascript_async(script)
        return {"ok": ok, "action": act, "error": err}

    if act == "play_pause_music":
        script = 'tell application "Music" to playpause'
        ok, out, err = await _run_osascript_async(script)
        return {"ok": ok, "action": act, "error": err}

    if act == "open_url_safari":
        url = str(params.get("url") or "").strip()
        if not (url.startswith("https://") or url.startswith("http://")):
            raise ValueError("open_url_safari requires an http:// or https:// URL.")
        proc = await asyncio.to_thread(
            subprocess.run,
            ["/usr/bin/open", "-a", "Safari", url],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        return {"ok": proc.returncode == 0, "action": act, "url": url, "error": proc.stderr.strip()}

    if act == "create_note":
        title = str(params.get("title") or "Dash Note").strip()
        body = str(params.get("body") or "").strip()
        html_body = f"<b>{html.escape(title)}</b><br>{html.escape(body).replace(chr(10), '<br>')}"
        script = (
            "on run argv\n"
            "set noteBody to item 1 of argv\n"
            'tell application "Notes"\n'
            'make new note with properties {body:noteBody}\n'
            "end tell\n"
            "end run"
        )
        ok, out, err = await _run_osascript_async(script, html_body)
        return {"ok": ok, "action": act, "title": title, "error": err}

    if act == "copy_to_clipboard":
        text = str(params.get("text") or "")
        proc = await asyncio.to_thread(
            subprocess.run,
            ["/usr/bin/pbcopy"],
            input=text,
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        return {"ok": proc.returncode == 0, "action": act, "chars": len(text)}

    if act == "type_text":
        return await type_text_into_active_field(
            str(params.get("text") or ""),
            press_enter=bool(params.get("press_enter", False)),
        )

    if act == "quit_app":
        app_name = str(params.get("app_name") or "").strip()
        if not app_name:
            raise ValueError("quit_app requires app_name.")
        script = "on run argv\ntell application (item 1 of argv) to quit\nend run"
        ok, out, err = await _run_osascript_async(script, app_name)
        return {"ok": ok, "action": act, "app_name": app_name, "error": err}

    raise ValueError(f"Unsupported app action: {json.dumps(act)}")

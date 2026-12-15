from __future__ import annotations

import asyncio
import html
import json
import subprocess
from typing import Any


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

    if act == "quit_app":
        app_name = str(params.get("app_name") or "").strip()
        if not app_name:
            raise ValueError("quit_app requires app_name.")
        script = "on run argv\ntell application (item 1 of argv) to quit\nend run"
        ok, out, err = await _run_osascript_async(script, app_name)
        return {"ok": ok, "action": act, "app_name": app_name, "error": err}

    raise ValueError(f"Unsupported app action: {json.dumps(act)}")

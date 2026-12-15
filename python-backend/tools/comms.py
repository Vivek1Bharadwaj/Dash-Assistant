from __future__ import annotations

import asyncio
import subprocess
from typing import Any


def _run_osascript(script: str, *argv: str) -> tuple[bool, str, str]:
    proc = subprocess.run(
        ["/usr/bin/osascript", "-e", script, *argv],
        capture_output=True,
        text=True,
        timeout=12,
        check=False,
    )
    return proc.returncode == 0, proc.stdout.strip(), proc.stderr.strip()


async def draft_communication(
    *,
    channel: str,
    recipient: str,
    subject: str = "",
    body: str = "",
) -> dict[str, Any]:
    ch = (channel or "mail").strip().lower()
    if ch in {"mail", "email"}:
        script = (
            "on run argv\n"
            "set r to item 1 of argv\n"
            "set s to item 2 of argv\n"
            "set b to item 3 of argv\n"
            'tell application "Mail"\n'
            "set m to make new outgoing message with properties {subject:s, content:b, visible:true}\n"
            "tell m to make new to recipient at end of to recipients with properties {address:r}\n"
            "activate\n"
            "end tell\n"
            "end run"
        )
        ok, _, err = await asyncio.to_thread(_run_osascript, script, recipient, subject, body)
        return {"ok": ok, "channel": "mail", "recipient": recipient, "subject": subject, "error": err}

    if ch in {"messages", "imessage", "sms"}:
        script = (
            "on run argv\n"
            "set r to item 1 of argv\n"
            "set b to item 2 of argv\n"
            'tell application "Messages"\n'
            "activate\n"
            'send b to participant r of (1st account whose service type = iMessage)\n'
            "end tell\n"
            "end run"
        )
        ok, _, err = await asyncio.to_thread(_run_osascript, script, recipient, body)
        return {"ok": ok, "channel": "messages", "recipient": recipient, "error": err}

    raise ValueError(f"Unsupported communication channel: {channel}")


async def place_call(recipient: str, video: bool = False) -> dict[str, Any]:
    clean = (recipient or "").strip()
    if not clean:
        raise ValueError("recipient is required.")
    scheme = "facetime" if video else "tel"
    proc = await asyncio.to_thread(
        subprocess.run,
        ["/usr/bin/open", f"{scheme}://{clean}"],
        capture_output=True,
        text=True,
        timeout=8,
        check=False,
    )
    return {"ok": proc.returncode == 0, "scheme": scheme, "recipient": clean, "error": proc.stderr.strip()}

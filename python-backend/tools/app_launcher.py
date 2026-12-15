from __future__ import annotations

import asyncio
import os
import subprocess
from typing import Any


async def open_app(app_name: str, target_url_or_path: str = "") -> dict[str, Any]:
    clean_app = (app_name or "").strip()
    if not clean_app:
        raise ValueError("app_name is required.")
    cmd = ["/usr/bin/open", "-a", clean_app]
    if target_url_or_path.strip():
        cmd.append(os.path.expanduser(target_url_or_path.strip()))
    proc = await asyncio.to_thread(
        subprocess.run, cmd, capture_output=True, text=True, timeout=10, check=False
    )
    return {
        "ok": proc.returncode == 0,
        "app": clean_app,
        "stderr": proc.stderr.strip(),
    }

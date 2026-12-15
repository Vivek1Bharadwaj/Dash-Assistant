from __future__ import annotations

import asyncio
import os
import re
import subprocess
from pathlib import Path
from typing import Any


APP_ALIASES: dict[str, tuple[str, ...]] = {
    "system info": ("System Information",),
    "system information": ("System Information",),
    "system profiler": ("System Information",),
    "about this mac": ("About This Mac", "System Information"),
    "settings": ("System Settings",),
    "system settings": ("System Settings",),
    "system preferences": ("System Settings",),
    "preferences": ("System Settings",),
    "vs code": ("Visual Studio Code",),
    "vscode": ("Visual Studio Code",),
    "code": ("Visual Studio Code",),
    "activity monitor": ("Activity Monitor",),
    "disk utility": ("Disk Utility",),
    "terminal": ("Terminal",),
    "finder": ("Finder",),
    "calculator": ("Calculator",),
}

APP_SEARCH_ROOTS: tuple[Path, ...] = (
    Path("/Applications"),
    Path("/Applications/Utilities"),
    Path("~/Applications").expanduser(),
    Path("/System/Applications"),
    Path("/System/Applications/Utilities"),
    Path("/System/Library/CoreServices/Applications"),
    Path("/System/Library/CoreServices"),
)


def _norm_app_key(name: str) -> str:
    stem = (name or "").strip()
    if stem.lower().endswith(".app"):
        stem = stem[:-4]
    return re.sub(r"[^a-z0-9]+", "", stem.lower())


def _iter_app_bundles() -> list[Path]:
    bundles: list[Path] = []
    seen: set[str] = set()

    def scan_dir(folder: Path, recurse_subdirs: bool) -> None:
        try:
            with os.scandir(folder) as it:
                for entry in it:
                    name = entry.name
                    try:
                        is_directory = entry.is_dir(follow_symlinks=True)
                    except OSError:
                        continue
                    if name.endswith(".app") and is_directory:
                        if entry.path not in seen:
                            seen.add(entry.path)
                            bundles.append(Path(entry.path))
                    elif recurse_subdirs and is_directory and not name.startswith("."):
                        try:
                            if not entry.is_symlink():
                                scan_dir(Path(entry.path), recurse_subdirs=False)
                        except OSError:
                            continue
        except OSError:
            return

    for root in APP_SEARCH_ROOTS:
        try:
            exists = root.exists()
        except OSError:
            continue
        if exists:
            # Recurse shallowly inside user/global Applications folders without descending into CoreServices frameworks.
            shallow_sub = root.name in {"Applications", "Utilities"}
            scan_dir(root, recurse_subdirs=shallow_sub)
    return bundles


def resolve_app_bundle(app_name: str) -> str | None:
    raw = (app_name or "").strip()
    if not raw:
        return None
    expanded = os.path.expanduser(raw)
    if expanded.endswith(".app") and Path(expanded).is_dir():
        return expanded

    lowered = raw.lower()
    candidates = list(APP_ALIASES.get(lowered, ()))
    if raw not in candidates:
        candidates.append(raw)

    target_norms = [_norm_app_key(c) for c in candidates if _norm_app_key(c)]
    bundles = _iter_app_bundles()

    # Exact stem match first (e.g. "System Information" -> "/System/Applications/Utilities/System Information.app")
    for t_norm in target_norms:
        for bundle in bundles:
            if _norm_app_key(bundle.name) == t_norm:
                return str(bundle)

    # Prefix or substring match second
    for t_norm in target_norms:
        if len(t_norm) < 3:
            continue
        for bundle in bundles:
            b_norm = _norm_app_key(bundle.name)
            if b_norm.startswith(t_norm) or t_norm in b_norm:
                return str(bundle)

    # Spotlight fallback for apps installed outside standard directories
    try:
        safe_q = re.sub(r'["\\]', "", candidates[0])
        proc = subprocess.run(
            [
                "/usr/bin/mdfind",
                f'kMDItemContentType == "com.apple.application-bundle" && kMDItemFSName == "*{safe_q}*"cd',
            ],
            capture_output=True,
            text=True,
            timeout=3,
            check=False,
        )
        if proc.returncode == 0:
            hits = [line.strip() for line in proc.stdout.splitlines() if line.strip().endswith(".app")]
            for t_norm in target_norms:
                for hit in hits:
                    if _norm_app_key(Path(hit).name) == t_norm:
                        return hit
            if hits:
                return hits[0]
    except Exception:
        pass
    return None


async def open_app(app_name: str, target_url_or_path: str = "") -> dict[str, Any]:
    clean_app = (app_name or "").strip()
    if not clean_app:
        raise ValueError("app_name is required.")

    target = os.path.expanduser(target_url_or_path.strip()) if target_url_or_path.strip() else ""
    resolved = await asyncio.to_thread(resolve_app_bundle, clean_app)

    attempts: list[list[str]] = []
    if resolved:
        cmd_resolved = ["/usr/bin/open", "-a", resolved] if target else ["/usr/bin/open", resolved]
        if target:
            cmd_resolved.append(target)
        attempts.append(cmd_resolved)

    cmd_by_name = ["/usr/bin/open", "-a", clean_app]
    if target:
        cmd_by_name.append(target)
    if cmd_by_name not in attempts:
        attempts.append(cmd_by_name)

    last_err = ""
    for cmd in attempts:
        proc = await asyncio.to_thread(
            subprocess.run, cmd, capture_output=True, text=True, timeout=10, check=False
        )
        if proc.returncode == 0:
            return {
                "ok": True,
                "app": clean_app,
                "resolved_path": resolved or "",
                "stderr": proc.stderr.strip(),
            }
        last_err = proc.stderr.strip()

    return {
        "ok": False,
        "app": clean_app,
        "resolved_path": resolved or "",
        "stderr": last_err,
    }

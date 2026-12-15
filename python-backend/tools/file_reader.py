from __future__ import annotations

import asyncio
import os
import subprocess
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path
from typing import Any

from core_client import RustCoreClient
from security_gate import normalize_sensitive_check

try:
    import Quartz
    from Foundation import NSURL
except Exception:  # pragma: no cover
    Quartz = None
    NSURL = None


MAX_READ_CHARS = 28000
MAX_FILE_BYTES_READ = 15 * 1024 * 1024
DOC_EXTENSIONS = {".docx", ".doc", ".rtf", ".odt"}
IMAGE_EXTENSIONS = {".png", ".jpg", ".jpeg", ".webp", ".heic", ".tiff"}


def _guard(path_str: str) -> str:
    blocked, reason = normalize_sensitive_check(path_str)
    if blocked:
        raise PermissionError(reason)
    resolved = Path(os.path.expanduser(path_str)).resolve()
    blocked_resolved, reason_resolved = normalize_sensitive_check(str(resolved))
    if blocked_resolved:
        raise PermissionError(reason_resolved)
    return str(resolved)


async def list_dir(path: str = "~", max_entries: int = 80, core: RustCoreClient | None = None) -> dict[str, Any]:
    target = _guard(path or "~")
    if core is not None:
        return await core.post("/v1/fs/list", {"path": target, "limit": max_entries})
    entries = []
    p = Path(target)
    if not p.exists():
        raise FileNotFoundError(f"Directory does not exist: {target}")
    for child in sorted(p.iterdir(), key=lambda x: (not x.is_dir(), x.name.lower()))[:max_entries]:
        blocked, _ = normalize_sensitive_check(str(child))
        if blocked:
            continue
        stat = child.stat()
        entries.append({"name": child.name, "path": str(child), "is_dir": child.is_dir(), "size_bytes": stat.st_size})
    return {"path": target, "entries": entries}


async def find_files(
    query: str,
    root: str = "~",
    max_results: int = 40,
    core: RustCoreClient | None = None,
) -> dict[str, Any]:
    target_root = _guard(root or "~")
    if core is not None:
        return await core.post(
            "/v1/fs/search",
            {"query": query, "root": target_root, "max_results": max_results},
        )
    q = (query or "").strip().lower()
    matches = []
    for cur_root, dirs, files in os.walk(target_root):
        dirs[:] = [d for d in dirs if not normalize_sensitive_check(os.path.join(cur_root, d))[0]]
        for fname in files:
            full = os.path.join(cur_root, fname)
            if normalize_sensitive_check(full)[0]:
                continue
            if not q or q in fname.lower():
                matches.append({"name": fname, "path": full, "is_dir": False, "size_bytes": os.path.getsize(full)})
                if len(matches) >= max_results:
                    return {"root": target_root, "entries": matches}
    return {"root": target_root, "entries": matches}


def _read_pdf_text(path: Path) -> str:
    if Quartz is not None and NSURL is not None and hasattr(Quartz, "PDFDocument"):
        url = NSURL.fileURLWithPath_(str(path))
        doc = Quartz.PDFDocument.alloc().initWithURL_(url)
        if doc is not None:
            pages: list[str] = []
            count = doc.pageCount()
            total_len = 0
            for idx in range(count):
                page = doc.pageAtIndex_(idx)
                text = str(page.string() or "") if page is not None else ""
                if text:
                    pages.append(f"--- Page {idx + 1} ---\n{text}")
                    total_len += len(text)
                    if total_len >= MAX_READ_CHARS:
                        break
            return "\n\n".join(pages)[:MAX_READ_CHARS]
    raise RuntimeError("PDF reader unavailable on this host.")


def _read_docx_or_rtf(path: Path) -> str:
    textutil = Path("/usr/bin/textutil")
    if textutil.exists():
        proc = subprocess.run(
            [str(textutil), "-convert", "txt", "-stdout", str(path)],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        if proc.returncode == 0 and proc.stdout.strip():
            return proc.stdout[:MAX_READ_CHARS]

    if path.suffix.lower() == ".docx":
        with zipfile.ZipFile(path, "r") as zf:
            xml_bytes = zf.read("word/document.xml")
        root = ET.fromstring(xml_bytes)
        texts = [elem.text for elem in root.iter() if elem.tag.endswith("}t") and elem.text]
        return " ".join(texts)[:MAX_READ_CHARS]
    raise RuntimeError(f"Could not extract text from document: {path.name}")


async def read_file(
    path: str,
    offset: int = 0,
    max_bytes: int = 24000,
    core: RustCoreClient | None = None,
) -> dict[str, Any]:
    target = _guard(path)
    p = Path(target)
    if not p.exists():
        raise FileNotFoundError(f"File not found: {target}")
    if p.is_dir():
        return await list_dir(target, core=core)

    size = p.stat().st_size
    if size > MAX_FILE_BYTES_READ:
        raise ValueError(f"File exceeds {MAX_FILE_BYTES_READ // (1024 * 1024)} MB read safety limit.")

    ext = p.suffix.lower()
    if ext == ".pdf":
        text = await asyncio.to_thread(_read_pdf_text, p)
        return {"path": target, "format": "pdf", "total_bytes": size, "content": text, "truncated": len(text) >= MAX_READ_CHARS}
    if ext in DOC_EXTENSIONS:
        text = await asyncio.to_thread(_read_docx_or_rtf, p)
        return {"path": target, "format": ext.lstrip("."), "total_bytes": size, "content": text, "truncated": len(text) >= MAX_READ_CHARS}
    if ext in IMAGE_EXTENSIONS:
        return {"path": target, "format": "image", "total_bytes": size, "note": "Image file located (read-only metadata returned)."}

    if core is not None:
        return await core.post("/v1/fs/read", {"path": target, "offset": offset, "max_bytes": min(max_bytes, MAX_READ_CHARS)})

    with p.open("rb") as f:
        f.seek(max(0, offset))
        chunk = f.read(min(max_bytes, MAX_READ_CHARS))
    return {
        "path": target,
        "format": "text",
        "offset": offset,
        "total_bytes": size,
        "truncated": (offset + len(chunk)) < size,
        "content": chunk.decode("utf-8", errors="replace"),
    }


async def open_path(path: str, reveal_in_finder: bool = False) -> dict[str, Any]:
    target = _guard(path)
    p = Path(target)
    if not p.exists():
        raise FileNotFoundError(f"Path not found: {target}")
    cmd = ["/usr/bin/open", "-R", target] if reveal_in_finder else ["/usr/bin/open", target]
    proc = await asyncio.to_thread(
        subprocess.run, cmd, capture_output=True, text=True, timeout=10, check=False
    )
    return {"opened": target, "ok": proc.returncode == 0, "stderr": proc.stderr.strip()}

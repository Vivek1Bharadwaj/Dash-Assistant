from __future__ import annotations

from typing import Any

from core_client import RustCoreClient
from rag_memory import RagMemoryStore


async def search_project_memory(
    query: str,
    *,
    limit: int = 5,
    rag: RagMemoryStore | None = None,
    core: RustCoreClient | None = None,
) -> dict[str, Any]:
    semantic_hits = rag.search(query, limit=limit) if rag is not None else []
    saved_memories: list[dict[str, Any]] = []
    if core is not None:
        try:
            all_items = await core.get("/v1/memory")
            if isinstance(all_items, list):
                q_lower = (query or "").strip().lower()
                for item in all_items:
                    fact = str(item.get("value") or item.get("fact") or "")
                    if not q_lower or q_lower in fact.lower():
                        saved_memories.append(item)
                saved_memories = saved_memories[:limit]
        except Exception:
            pass
    return {"query": query, "semantic_hits": semantic_hits, "saved_memories": saved_memories}


async def save_project_memory(
    text: str,
    *,
    title: str = "User Note",
    source: str = "user",
    rag: RagMemoryStore | None = None,
    core: RustCoreClient | None = None,
) -> dict[str, Any]:
    chunk_id = rag.upsert(source=source, title=title, text=text) if rag is not None else None
    saved_item = None
    if core is not None:
        try:
            saved_item = await core.post("/v1/memory", {"key": title, "value": text, "source": source})
        except Exception:
            pass
    return {"ok": True, "chunk_id": chunk_id, "core_memory": saved_item}


async def delete_project_memory(
    chunk_id: int,
    *,
    rag: RagMemoryStore | None = None,
    core: RustCoreClient | None = None,
) -> dict[str, Any]:
    rag_deleted = rag.delete(chunk_id) if rag is not None else False
    return {"ok": rag_deleted, "deleted_id": chunk_id}

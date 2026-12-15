import pytest

from rag_memory import RagMemoryStore


def test_rag_upsert_search_and_delete(tmp_path):
    store = RagMemoryStore(tmp_path / "rag.db")
    try:
        cid = store.upsert(source="user", title="Preferred Editor", text="I prefer Zed for Swift and Rust projects.")
        assert cid > 0

        hits = store.search("Which code editor for Rust?", limit=3, min_score=0.05)
        assert hits
        assert "Zed" in hits[0]["text"]

        with pytest.raises(ValueError):
            store.upsert(source="user", title="Leak", text="My secret is AIzaSyDummyKeyValue1234567890")

        assert store.delete(cid) is True
        assert store.delete(cid) is False
    finally:
        store.close()

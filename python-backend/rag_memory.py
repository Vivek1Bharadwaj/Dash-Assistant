from __future__ import annotations

import hashlib
import os
import sqlite3
import struct
import threading
import time
from pathlib import Path
from typing import Any

import numpy as np

from security_gate import contains_secret, redact_secrets

try:
    import onnxruntime as ort
    from tokenizers import Tokenizer
except Exception:  # pragma: no cover
    ort = None
    Tokenizer = None

try:
    import sqlite_vec
except Exception:  # pragma: no cover
    sqlite_vec = None


EMBEDDING_DIM = 384


def default_embeddings_dir() -> Path:
    env = os.environ.get("DASH_EMBEDDINGS_DIR")
    if env and Path(env).exists():
        return Path(env)
    root = Path(__file__).resolve().parent.parent
    candidate = root / "memory" / "embeddings"
    if candidate.exists():
        return candidate
    return Path.cwd() / "memory" / "embeddings"


def _serialize_f32(vec: np.ndarray) -> bytes:
    arr = vec.astype(np.float32).tolist()
    return struct.pack(f"<{len(arr)}f", *arr)


class LocalEmbedder:
    def __init__(self, embeddings_dir: Path | None = None) -> None:
        self.embeddings_dir = embeddings_dir or default_embeddings_dir()
        self._lock = threading.RLock()
        self._session: Any = None
        self._tokenizer: Any = None
        self.backend_name = "hash-fallback"

    def _ensure_loaded(self) -> None:
        with self._lock:
            if self._session is not None:
                return
            onnx_path = self.embeddings_dir / "onnx" / "model_quantized.onnx"
            tok_path = self.embeddings_dir / "tokenizer.json"
            if ort is not None and Tokenizer is not None and onnx_path.exists() and tok_path.exists():
                sess_opts = ort.SessionOptions()
                sess_opts.intra_op_num_threads = 2
                sess_opts.inter_op_num_threads = 1
                self._session = ort.InferenceSession(
                    str(onnx_path),
                    sess_options=sess_opts,
                    providers=["CPUExecutionProvider"],
                )
                self._tokenizer = Tokenizer.from_file(str(tok_path))
                self._tokenizer.enable_truncation(max_length=256)
                self._tokenizer.enable_padding(length=256)
                self.backend_name = "onnx-minilm-q8"

    def embed(self, text: str) -> np.ndarray:
        with self._lock:
            self._ensure_loaded()
            clean = (text or "").strip()
            if not clean:
                vec = np.zeros(EMBEDDING_DIM, dtype=np.float32)
                vec[0] = 1.0
                return vec

            if self._session is not None and self._tokenizer is not None:
                enc = self._tokenizer.encode(clean)
                input_ids = np.array([enc.ids], dtype=np.int64)
                attention_mask = np.array([enc.attention_mask], dtype=np.int64)
                token_type_ids = np.zeros_like(input_ids, dtype=np.int64)
                feed = {
                    "input_ids": input_ids,
                    "attention_mask": attention_mask,
                }
                input_names = {i.name for i in self._session.get_inputs()}
                if "token_type_ids" in input_names:
                    feed["token_type_ids"] = token_type_ids
                outputs = self._session.run(None, feed)
                hidden = outputs[0][0]  # (seq, 384)
                mask = attention_mask[0].reshape(-1, 1).astype(np.float32)
                pooled = (hidden * mask).sum(axis=0) / np.maximum(mask.sum(), 1e-6)
                norm = float(np.linalg.norm(pooled))
                return (pooled / max(norm, 1e-6)).astype(np.float32)

        # Deterministic normalized hash projection fallback for unit tests without ONNX model files
        vec = np.zeros(EMBEDDING_DIM, dtype=np.float32)
        for token in clean.lower().split():
            h = int.from_bytes(hashlib.blake2b(token.encode("utf-8"), digest_size=4).digest(), "little")
            idx = h % EMBEDDING_DIM
            sign = 1.0 if ((h >> 8) & 1) == 0 else -1.0
            vec[idx] += sign
        norm = float(np.linalg.norm(vec))
        if norm > 0:
            vec /= norm
        else:
            vec[0] = 1.0
        return vec

    def unload(self) -> None:
        with self._lock:
            self._session = None
            self._tokenizer = None


class RagMemoryStore:
    def __init__(self, db_path: Path, embeddings_dir: Path | None = None) -> None:
        self.db_path = db_path
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self.embedder = LocalEmbedder(embeddings_dir)
        self._lock = threading.RLock()
        self._has_vec = False
        self._conn = sqlite3.connect(str(self.db_path), check_same_thread=False)
        self._conn.execute("PRAGMA journal_mode=WAL")
        self._conn.execute("PRAGMA busy_timeout=5000")
        if sqlite_vec is not None:
            try:
                self._conn.enable_load_extension(True)
                sqlite_vec.load(self._conn)
                self._conn.enable_load_extension(False)
                self._has_vec = True
            except Exception:
                self._has_vec = False
        self._init_schema()
        try:
            os.chmod(self.db_path, 0o600)
        except OSError:
            pass

    def _init_schema(self) -> None:
        self._conn.execute(
            """
            CREATE TABLE IF NOT EXISTS memory_chunks (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                source TEXT NOT NULL,
                title TEXT NOT NULL,
                text TEXT NOT NULL,
                embedding BLOB NOT NULL,
                created_at INTEGER NOT NULL
            )
            """
        )
        if self._has_vec:
            self._conn.execute(
                f"CREATE VIRTUAL TABLE IF NOT EXISTS vec_memory_chunks USING vec0(embedding float[{EMBEDDING_DIM}])"
            )
        self._conn.commit()

    def close(self) -> None:
        with self._lock:
            self._conn.close()

    def upsert(self, *, source: str, title: str, text: str) -> int:
        if contains_secret(text):
            raise ValueError("Refusing to store sensitive API key or token in vector memory.")
        clean_text = redact_secrets((text or "").strip())
        if not clean_text:
            raise ValueError("Cannot store empty memory chunk.")
        vec = self.embedder.embed(f"{title}\n{clean_text}")
        blob = _serialize_f32(vec)
        now = int(time.time())
        with self._lock:
            cur = self._conn.cursor()
            cur.execute(
                "INSERT INTO memory_chunks (source, title, text, embedding, created_at) VALUES (?, ?, ?, ?, ?)",
                (source, title, clean_text, blob, now),
            )
            row_id = int(cur.lastrowid)
            if self._has_vec:
                cur.execute(
                    "INSERT INTO vec_memory_chunks (rowid, embedding) VALUES (?, ?)",
                    (row_id, blob),
                )
            self._conn.commit()
            return row_id

    def delete(self, chunk_id: int) -> bool:
        with self._lock:
            cur = self._conn.cursor()
            cur.execute("DELETE FROM memory_chunks WHERE id = ?", (chunk_id,))
            deleted = cur.rowcount > 0
            if self._has_vec:
                cur.execute("DELETE FROM vec_memory_chunks WHERE rowid = ?", (chunk_id,))
            self._conn.commit()
            return deleted

    def search(self, query: str, *, limit: int = 5, min_score: float = 0.20) -> list[dict[str, Any]]:
        q = (query or "").strip()
        if not q:
            return []
        with self._lock:
            if not self._conn.execute("SELECT 1 FROM memory_chunks LIMIT 1").fetchone():
                return []
        q_vec = self.embedder.embed(q)
        rows: list[dict[str, Any]] = []

        with self._lock:
            if self._has_vec:
                q_blob = _serialize_f32(q_vec)
                sql = """
                    SELECT m.id, m.source, m.title, m.text, m.created_at, v.distance
                    FROM vec_memory_chunks v
                    JOIN memory_chunks m ON m.id = v.rowid
                    WHERE v.embedding MATCH ? AND k = ?
                    ORDER BY v.distance ASC
                """
                for cid, source, title, text, created_at, distance in self._conn.execute(sql, (q_blob, limit * 2)):
                    score = max(0.0, 1.0 - (float(distance) ** 2) / 2.0)
                    if score >= min_score:
                        rows.append({
                            "id": cid,
                            "source": source,
                            "title": title,
                            "text": text,
                            "created_at": created_at,
                            "score": round(score, 4),
                        })
                return rows[:limit]

            # Pure numpy cosine similarity fallback
            for cid, source, title, text, blob, created_at in self._conn.execute(
                "SELECT id, source, title, text, embedding, created_at FROM memory_chunks"
            ):
                vec = np.frombuffer(blob, dtype=np.float32)
                score = float(np.dot(q_vec, vec))
                if score >= min_score:
                    rows.append({
                        "id": cid,
                        "source": source,
                        "title": title,
                        "text": text,
                        "created_at": created_at,
                        "score": round(score, 4),
                    })
            rows.sort(key=lambda item: item["score"], reverse=True)
            return rows[:limit]

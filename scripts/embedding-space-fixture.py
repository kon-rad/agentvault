"""Populate an empty, migrated scratch AgentVault database with a deterministic 100k cloud."""
import struct
import hashlib
import pathlib
import random
import sqlite3
import sys


def populate(path):
    rng = random.Random(12891)
    harnesses = ("codex", "claude-code", "hermes", "pi")
    kinds = ("user", "assistant", "tool_call", "tool_result")
    with sqlite3.connect(path.as_uri() + "?mode=rw", uri=True) as db:
        db.execute("PRAGMA foreign_keys=ON")
        if db.execute("SELECT EXISTS(SELECT 1 FROM sessions)").fetchone()[0]:
            raise ValueError("fixture requires an empty database")
        db.executemany(
            "INSERT INTO sessions(key,harness,machine,native_id,title,started_at) VALUES(?,?,?,?,?,1)",
            ((str(i), harnesses[i % 4], "fixture", str(i), f"Session {i}") for i in range(1001)),
        )
        for i in range(100000):
            session = str(i % 1000)
            kind = kinds[(i // 1000) % 4]
            body = f"Seeded embedding benchmark passage {i}."
            payload = f"Session: {session}\nRole: {kind}\n\n{body}"
            digest = hashlib.sha256(("fixture\0" + payload).encode()).hexdigest()
            # Consecutive pairs share a direction and differ slightly on one axis.
            if i % 2 == 0:
                vector = [rng.uniform(-1, 1) for _ in range(1024)]
            else:
                vector[i % 1024] += 0.01
            db.execute("INSERT INTO events(id,key,session_key,seq,ts,kind,text) VALUES(?,?,?,?,?,?,?)",
                       (i + 1, str(i), session, i // 1000, i + 1, kind, body))
            db.execute("""INSERT INTO event_embeddings(event_id,session_key,chunk_index,content_hash,
                        model,dims,vector,created_at,indexed_text) VALUES(?,?,0,?,'fixture',1024,?,1,?)""",
                       (i + 1, session, digest, struct.pack("<1024e", *vector), payload))


if __name__ == "__main__":
    populate(pathlib.Path(sys.argv[1]).resolve())

"""Local submission receipts prevent paid work from being repeated after a dropped response."""
from contextlib import closing
import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import time

from .provider import ProviderError


def state_path(variable, filename):
    path = Path(os.environ.get(variable, Path.home() / ".local/share/opennotes" / filename))
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    path.touch(mode=0o600, exist_ok=True)
    return path


def run_once(owner, route, key, fingerprint, operation, equivalent=()):
    if key and not re.fullmatch(r"[A-Za-z0-9_./+:=-]{1,160}", key):
        raise ProviderError("invalid_request", "Invalid Idempotency-Key.", 400)
    # Gateway v1 used two encodings for auto-detected transcription language.
    # Only the route can supply known equivalent, fully specified input fingerprints.
    fingerprints = (fingerprint, *equivalent)
    keys = (key,) if key else fingerprints
    ids = [hashlib.sha256(json.dumps([owner, route, k]).encode()).hexdigest() for k in keys]
    digest = ids[0]
    path = state_path("OPENNOTES_RECEIPTS_DB", "receipts.sqlite3")
    with closing(sqlite3.connect(path, timeout=10)) as db, db:
        db.execute("""CREATE TABLE IF NOT EXISTS receipts(
            id TEXT PRIMARY KEY, digest TEXT NOT NULL, state TEXT NOT NULL, result TEXT, created REAL NOT NULL)""")
        db.execute("BEGIN IMMEDIATE")
        if "owner_hash" not in {row[1] for row in db.execute("PRAGMA table_info(receipts)")}:
            db.execute("ALTER TABLE receipts ADD COLUMN owner_hash TEXT")
        # Discard personal content after one day. Keep a compact tombstone so an old retry cannot resubmit.
        db.execute("UPDATE receipts SET result=NULL WHERE result IS NOT NULL AND created < ?", (time.time() - 86400,))
        placeholders = ",".join("?" for _ in ids)
        existing = db.execute(f"""SELECT digest,state,result FROM receipts WHERE id IN ({placeholders})
            ORDER BY (state='done' AND result IS NOT NULL) DESC, created ASC LIMIT 1""",ids).fetchone()
        if existing:
            actual, state, result = existing
            if actual not in fingerprints:
                raise ProviderError("idempotency_conflict", "This request ID belongs to different input.", 409)
            if state == "done" and result:
                return json.loads(result)
            if state == "error" and result:
                status, code, message = json.loads(result)
                raise ProviderError(code, message, status)
            raise ProviderError("previous_submission", "This request has already been submitted. No duplicate was sent.", 409)
        db.execute("INSERT INTO receipts (id,digest,state,result,created,owner_hash) VALUES(?,?,'pending',NULL,?,?)",
                   (digest, fingerprint, time.time(), hashlib.sha256(owner.encode()).hexdigest()))
    try:
        result = operation()
    except Exception as error:
        if getattr(error, "status", 500) in (400, 401, 403, 413, 415, 429) or getattr(error, "code", "") == "provider_input_rejected":
            with closing(sqlite3.connect(path)) as db, db:
                db.execute("DELETE FROM receipts WHERE id=?", (digest,))
        elif hasattr(error, "code") and hasattr(error, "status"):
            with closing(sqlite3.connect(path)) as db, db:
                db.execute("UPDATE receipts SET state='error', result=? WHERE id=?",
                           (json.dumps([error.status, error.code, str(error)]), digest))
        raise
    with closing(sqlite3.connect(path)) as db, db:
        db.execute("UPDATE receipts SET state='done', result=? WHERE id=?", (json.dumps(result), digest))
    return result

def purge_receipts(owner):
    path = Path(os.environ.get("OPENNOTES_RECEIPTS_DB",Path.home()/".local/share/opennotes/receipts.sqlite3"))
    if path.is_file():
        with closing(sqlite3.connect(path,timeout=12)) as db, db:
            columns = {row[1] for row in db.execute("PRAGMA table_info(receipts)")}
            if "owner_hash" in columns:
                for namespace in (owner, "fixture/" + owner):
                    db.execute("DELETE FROM receipts WHERE owner_hash=?", (hashlib.sha256(namespace.encode()).hexdigest(),))
            if columns:
                db.execute("UPDATE receipts SET result=NULL WHERE created < ?",(time.time()-86400,))

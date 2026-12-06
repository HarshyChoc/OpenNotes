"""Device credentials, paired notebook sync, and independently published meeting summaries."""
import hashlib
import json
import os
import re
import secrets
import sqlite3
import threading
import time
from contextlib import closing
from pathlib import Path
from urllib.parse import urlsplit

from .collab_viewer import VIEWER_HTML
from . import collab_folders, collab_workspace, collab_threads

DB_PATH = Path(os.environ.get("OPENNOTES_COLLAB_DB", Path.home() / ".local/share/opennotes/collab.sqlite3"))
_SCHEMA_LOCK = threading.Lock()
PAGE_SIZE = 50
MAX_BODY = 12 * 1024 * 1024
SCHEMA = """
CREATE TABLE IF NOT EXISTS principals(id TEXT PRIMARY KEY, name TEXT NOT NULL, created REAL NOT NULL);
CREATE TABLE IF NOT EXISTS devices(id TEXT PRIMARY KEY, principal_id TEXT NOT NULL, label TEXT NOT NULL, token_hash TEXT UNIQUE NOT NULL, created REAL NOT NULL);
CREATE TABLE IF NOT EXISTS account_links(issuer TEXT NOT NULL, subject TEXT NOT NULL, owner TEXT NOT NULL UNIQUE REFERENCES principals(id) ON DELETE CASCADE, PRIMARY KEY(issuer,subject));
CREATE TABLE IF NOT EXISTS pair_codes(hash TEXT PRIMARY KEY, owner TEXT NOT NULL, expires REAL NOT NULL, redeemed TEXT);
CREATE TABLE IF NOT EXISTS editions(id TEXT PRIMARY KEY, meeting TEXT NOT NULL, owner TEXT NOT NULL, title TEXT NOT NULL, summary TEXT NOT NULL, transcript TEXT NOT NULL DEFAULT '', version INTEGER NOT NULL DEFAULT 1, link_hash TEXT, UNIQUE(meeting,owner));
CREATE TABLE IF NOT EXISTS invitations(id TEXT PRIMARY KEY, edition TEXT NOT NULL REFERENCES editions(id) ON DELETE CASCADE, email TEXT NOT NULL, role TEXT NOT NULL, transcript INTEGER NOT NULL, hash TEXT UNIQUE NOT NULL, UNIQUE(edition,email));
CREATE TABLE IF NOT EXISTS note_changes(seq INTEGER PRIMARY KEY AUTOINCREMENT, owner TEXT NOT NULL, meeting TEXT NOT NULL, payload TEXT NOT NULL);
CREATE INDEX IF NOT EXISTS changes_owner_meeting ON note_changes(owner, meeting, seq);
CREATE INDEX IF NOT EXISTS changes_owner_cursor ON note_changes(owner, seq);
"""


class Problem(Exception):
    def __init__(self, status, message):
        self.status = status
        super().__init__(message)


def _db():
    DB_PATH.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.close(os.open(DB_PATH, os.O_RDWR | os.O_CREAT, 0o600))
    db = sqlite3.connect(DB_PATH, timeout=15)
    db.row_factory = sqlite3.Row
    db.execute("PRAGMA foreign_keys=ON")
    with _SCHEMA_LOCK:
        db.executescript(SCHEMA + collab_folders.SCHEMA + collab_workspace.SCHEMA + collab_threads.SCHEMA)
        collab_folders.migrate_membership(db)
    return db


def _digest(token):
    return hashlib.sha256(token.encode()).hexdigest()


def _token():
    return secrets.token_urlsafe(32)


def _body(handler):
    return handler.json_body(MAX_BODY)


def _string(data, key, limit=300, empty=False):
    value = data.get(key)
    if not isinstance(value, str) or len(value) > limit or (not empty and not value.strip()):
        raise Problem(400, "Invalid " + key + ".")
    return value


def _natural(data, key):
    value = data.get(key)
    if type(value) is not int or value < 0 or value > 2**63 - 1:
        raise Problem(400, "Invalid " + key + ".")
    return value


def _bearer(handler):
    header = handler.headers.get("Authorization", "")
    return header[7:] if header.startswith("Bearer ") else ""


def _device(handler, db):
    return db.execute("SELECT * FROM devices WHERE token_hash=?", (_digest(_bearer(handler)),)).fetchone()


def authenticated_principal(handler):
    if not _bearer(handler):
        return None
    with closing(_db()) as db:
        device = _device(handler, db)
        return device["principal_id"] if device else None


def _add_device(db, owner, data, token=None):
    device_id = secrets.token_urlsafe(18)
    token = token or _token()
    label = _string(data, "device_label", 100) if "device_label" in data else "iPhone"
    db.execute("INSERT INTO devices VALUES(?,?,?,?,?)", (device_id, owner, label, _digest(token), time.time()))
    return {"principal_id": owner, "device_id": device_id, "device_token": token}


def _by_bearer(db, token):
    if not isinstance(token,str) or not token:
        return None
    return db.execute("SELECT * FROM devices WHERE token_hash=?", (_digest(token),)).fetchone()


def account_info(bearer):
    """Inspect the validated local device's account without creating one."""
    with closing(_db()) as db:
        device = _by_bearer(db,bearer)
        if not device:
            return None
        row = db.execute("""SELECT p.name,l.issuer FROM principals p LEFT JOIN account_links l ON l.owner=p.id
            WHERE p.id=?""", (device["principal_id"],)).fetchone()
        if not row:
            return None
        result = {"principal_id":device["principal_id"],"name":row["name"],"linked":row["issuer"] is not None}
        if row["issuer"] is not None:
            result["issuer"] = row["issuer"]
        return result


def account_subject(bearer):
    """Internal subject identifier for removing authorization state on erasure."""
    with closing(_db()) as db:
        device = _by_bearer(db,bearer)
        if not device:
            return None
        row = db.execute("SELECT issuer,subject FROM account_links WHERE owner=?", (device["principal_id"],)).fetchone()
        return (row["issuer"],row["subject"]) if row else None


def oidc_signed_device(bearer):
    with closing(_db()) as db:
        device = _by_bearer(db,bearer)
        return bool(device and collab_workspace.signed_device(db,device["id"]))


def account_login(issuer, subject, name, existing_bearer=None, verified_email=None, hosted_domain=None):
    """Called only after the gateway verifies the provider's issuer and subject."""
    if not all(isinstance(v,str) and v for v in (issuer,subject)):
        raise ValueError("Verified issuer and subject are required.")
    name = (name.strip() if isinstance(name,str) else "")[:100] or "OpenNotes user"
    with closing(_db()) as db, db:
        db.execute("BEGIN IMMEDIATE")
        linked = db.execute("SELECT owner FROM account_links WHERE issuer=? AND subject=?", (issuer,subject)).fetchone()
        existing = _by_bearer(db,existing_bearer)
        if linked:
            owner = linked["owner"]
        else:
            owner = existing["principal_id"] if existing else None
            if owner and db.execute("SELECT 1 FROM account_links WHERE owner=?", (owner,)).fetchone():
                owner = None
            if not owner:
                owner = secrets.token_urlsafe(18)
                db.execute("INSERT INTO principals VALUES(?,?,?)", (owner,name,time.time()))
            db.execute("INSERT INTO account_links VALUES(?,?,?)", (issuer,subject,owner))
        db.execute("UPDATE principals SET name=? WHERE id=?", (name,owner))
        if existing and existing["principal_id"] == owner:
            token = _token()
            db.execute("UPDATE devices SET token_hash=? WHERE id=?", (_digest(token),existing["id"]))
            result = {"principal_id":owner,"device_id":existing["id"],"device_token":token}
        else:
            result = _add_device(db,owner,{"device_label":"Signed-in device"})
        collab_workspace.observe_login(db,owner,result["device_id"],issuer,verified_email,hosted_domain)
        result["name"] = name
        return result


def account_sign_out(bearer):
    with closing(_db()) as db, db:
        db.execute("BEGIN IMMEDIATE")
        device = _by_bearer(db,bearer)
        if device:
            db.execute("DELETE FROM devices WHERE id=?", (device["id"],))
            db.execute("DELETE FROM pair_codes WHERE owner=?", (device["principal_id"],))
        return bool(device)


def account_erase(bearer):
    with closing(_db()) as db, db:
        db.execute("PRAGMA secure_delete=ON")
        db.execute("BEGIN IMMEDIATE")
        device = _by_bearer(db,bearer)
        if not device:
            return None
        owner = device["principal_id"]
        for table in ("note_changes","editions","folder_state","note_folder","pair_codes","private_threads"):
            db.execute("DELETE FROM " + table + " WHERE owner=?", (owner,))
        db.execute("DELETE FROM folder_grants WHERE owner=? OR recipient=?", (owner,owner))
        # Older gateway databases also contained direct shares, invite grants, and events.
        old = {r[0] for r in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        if "shares" in old:
            for table in ("grants","link_keys"):
                if table in old:
                    db.execute("DELETE FROM " + table + " WHERE share_id IN (SELECT id FROM shares WHERE owner=?)", (owner,))
            db.execute("DELETE FROM shares WHERE owner=?", (owner,))
        if "events" in old:
            db.execute("DELETE FROM events WHERE principal_id=?", (owner,))
        db.execute("DELETE FROM devices WHERE principal_id=?", (owner,))
        db.execute("DELETE FROM principals WHERE id=?", (owner,))
        return owner


def _origin(handler):
    public_base = os.environ.get("OPENNOTES_PUBLIC_BASE_URL", "").strip().rstrip("/")
    if public_base:
        root = urlsplit(public_base)
        if (root.scheme != "https" or not root.hostname or root.username is not None or root.password is not None
                or root.query or root.fragment or root.path):
            raise Problem(503, "Configure OPENNOTES_PUBLIC_BASE_URL as an HTTPS origin.")
        return public_base, "loopback" if root.hostname in ("localhost","127.0.0.1","::1") else "HTTPS"
    # Derive local URLs only from the listening socket, never an untrusted Host header.
    host, port = handler.server.server_address[:2]
    if host not in ("127.0.0.1", "::1"):
        raise Problem(503, "Set a reachable HTTPS public origin before publishing.")
    return f"http://{'[::1]' if host == '::1' else host}:{port}", "loopback"


def _link(handler, edition, token):
    base, hosting = _origin(handler)
    return {"url": f"{base}/share/{edition}#{token}", "hosting": hosting}


def _edition(db, owner, mid):
    return db.execute("SELECT * FROM editions WHERE owner=? AND meeting=?", (owner, mid)).fetchone()


def _management(db, row):
    if row is None:
        return {"published": False}
    grants = db.execute("SELECT id,email,role,transcript FROM invitations WHERE edition=? ORDER BY email", (row["id"],))
    return {"published": True, "title": row["title"], "summary": row["summary"], "version": row["version"],
            "link_active": bool(row["link_hash"]), "invitations": [dict(g) for g in grants]}


def _manage(handler, db, owner, action, data):
    mid = _string(data, "meeting_id", 128)
    row = _edition(db, owner, mid)
    if action == "manage":
        return _management(db, row)
    if action == "publish":
        title = _string(data, "title", 300)
        summary = _string(data, "published_summary", 200000)
        expected = _natural(data, "version")
        if expected != (row["version"] if row else 0):
            raise Problem(409, "The published summary changed. Reload it before publishing.")
        if row:
            db.execute("UPDATE editions SET title=?,summary=?,version=version+1 WHERE id=?", (title, summary, row["id"]))
        else:
            db.execute("INSERT INTO editions(id,meeting,owner,title,summary) VALUES(?,?,?,?,?)",
                       (secrets.token_urlsafe(18), mid, owner, title, summary))
        return _management(db, _edition(db, owner, mid))
    if not row:
        raise Problem(404, "There is no published summary for this meeting.")
    sid = row["id"]
    if action == "link":
        token = _token()
        link = _link(handler, sid, token)
        db.execute("UPDATE editions SET link_hash=? WHERE id=?", (_digest(token), sid))
        return link
    if action == "invite":
        email = _string(data, "email", 254).strip().lower()
        if not re.fullmatch(r"[^\s@]+@[^\s@]+\.[^\s@]+", email):
            raise Problem(400, "Enter a valid email address.")
        role = data.get("role")
        scope = data.get("include_transcript", False)
        if role not in ("viewer", "editor") or type(scope) is not bool:
            raise Problem(400, "Invalid invitation permissions.")
        if scope:
            transcript = _string(data, "transcript", 2_000_000)
            db.execute("UPDATE editions SET transcript=? WHERE id=?", (transcript, sid))
        token = _token()
        link = _link(handler, sid, token)
        db.execute("INSERT OR REPLACE INTO invitations(id,edition,email,role,transcript,hash) VALUES(?,?,?,?,?,?)",
                   (secrets.token_urlsafe(18), sid, email, role, int(scope), _digest(token)))
        return link
    if action == "revoke":
        target = _string(data, "target", 100)
        if target == "link":
            db.execute("UPDATE editions SET link_hash=NULL WHERE id=?", (sid,))
        elif target == "all":
            db.execute("DELETE FROM editions WHERE id=?", (sid,))
        else:
            db.execute("DELETE FROM invitations WHERE edition=? AND id=?", (sid, target))
        if not db.execute("SELECT 1 FROM invitations WHERE edition=? AND transcript=1", (sid,)).fetchone():
            db.execute("UPDATE editions SET transcript='' WHERE id=?", (sid,))
        return {"ok": True}
    raise Problem(404, "Unknown sharing action.")


def _recipient(handler, db, sid, action, data):
    token_hash = _digest(_bearer(handler))
    row = db.execute("SELECT * FROM editions WHERE id=?", (sid,)).fetchone()
    if not row:
        raise Problem(403, "This link is invalid or access was revoked.")
    grant = db.execute("SELECT * FROM invitations WHERE edition=? AND hash=?", (sid, token_hash)).fetchone()
    if not grant and not secrets.compare_digest(row["link_hash"] or "", token_hash):
        raise Problem(403, "This link is invalid or access was revoked.")
    role = grant["role"] if grant else "viewer"
    if action == "edit":
        if role != "editor":
            raise Problem(403, "This action requires editor access.")
        if set(data) != {"summary", "version"}:
            raise Problem(400, "Editors may change only the published summary.")
        summary = _string(data, "summary", 200000)
        version = _natural(data, "version")
        if version != row["version"]:
            raise Problem(409, "Someone edited this summary. Copy your changes and reload.")
        db.execute("UPDATE editions SET summary=?, version=version+1 WHERE id=?", (summary, sid))
        return {"summary": summary, "version": version + 1}
    result = {"title": row["title"], "summary": row["summary"], "role": role, "version": row["version"]}
    if grant and grant["transcript"]:
        result["transcript"] = row["transcript"]
    return result


def _pair(db, data, device):
    code = _string(data, "code", 128)
    token = _string(data, "device_token", 128)
    if not re.fullmatch(r"[A-Za-z0-9_\-]{43,128}", token):
        raise Problem(400, "A random device credential is required.")
    pair = db.execute("SELECT * FROM pair_codes WHERE hash=? AND expires>?", (_digest(code), time.time())).fetchone()
    if not pair:
        raise Problem(403, "Pairing code is invalid or expired.")
    if device and device["principal_id"] != pair["owner"]:
        old = device["principal_id"]
        occupied = db.execute("""SELECT EXISTS(SELECT 1 FROM note_changes WHERE owner=?)
            OR EXISTS(SELECT 1 FROM editions WHERE owner=?)
            OR EXISTS(SELECT 1 FROM private_threads WHERE owner=?)
            OR EXISTS(SELECT 1 FROM folder_state WHERE owner=?)
            OR EXISTS(SELECT 1 FROM folder_grants WHERE recipient=?)
            OR EXISTS(SELECT 1 FROM account_links WHERE owner=?)
            OR (SELECT COUNT(*) FROM devices WHERE principal_id=?)>1""", (old,old,old,old,old,old,old)).fetchone()[0]
        if occupied:
            raise Problem(409, "This device already belongs to a notebook with synced data or shares. Pair a new device instead.")
    if pair["redeemed"]:
        previous = db.execute("SELECT * FROM devices WHERE id=? AND token_hash=?", (pair["redeemed"], _digest(token))).fetchone()
        if not previous:
            raise Problem(403, "Pairing code has already been used.")
        return {"principal_id": pair["owner"], "device_id": previous["id"], "device_token": token}
    if device and device["principal_id"] == pair["owner"]:
        raise Problem(409, "This device already belongs to this notebook.")
    result = _add_device(db, pair["owner"], data, token)
    db.execute("UPDATE pair_codes SET redeemed=? WHERE hash=?", (result["device_id"], _digest(code)))
    return result


def _sync(db, owner, action, data):
    if action == "latest":
        mid = _string(data, "meeting_id", 128)
        row = db.execute("SELECT seq,payload FROM note_changes WHERE owner=? AND meeting=? ORDER BY seq DESC LIMIT 1", (owner,mid)).fetchone()
        if not row:
            raise Problem(404,"This meeting has no synced version.")
        return {"revision":row["seq"],"meeting":collab_folders.paired_projection(db,owner,json.loads(row["payload"]))}
    if action == "push":
        mid = _string(data, "meeting_id", 128)
        expected = _natural(data, "base_revision")
        payload = data.get("meeting")
        if not isinstance(payload, dict) or payload.get("id") != mid or payload.get("status") != "ready":
            raise Problem(400, "Sync accepts completed meetings with a matching ID.")
        if payload.get("audioFiles") or payload.get("completedAudio"):
            raise Problem(400, "Recording paths are device-local.")
        latest = db.execute("SELECT seq,payload FROM note_changes WHERE owner=? AND meeting=? ORDER BY seq DESC LIMIT 1", (owner, mid)).fetchone()
        payload = collab_folders.paired_projection(db,owner,payload)
        encoded = json.dumps(payload, ensure_ascii=False, separators=(",", ":"), sort_keys=True, allow_nan=False)
        if latest and latest["payload"] == encoded:
            return {"revision": latest["seq"], "accepted": True, "folder_ids":payload.get("folderIDs",[])}
        if expected != (latest["seq"] if latest else 0):
            return {"revision": latest["seq"] if latest else 0, "accepted": False,
                    "meeting": collab_folders.paired_projection(db,owner,json.loads(latest["payload"])) if latest else None}
        collab_folders.project_membership(db, owner, mid, payload)
        seq = db.execute("INSERT INTO note_changes(owner,meeting,payload) VALUES(?,?,?)", (owner, mid, encoded)).lastrowid
        return {"revision": seq, "accepted": True, "folder_ids":payload.get("folderIDs",[])}
    since = _natural(data, "since")
    # Current state per meeting lets a new device skip superseded large attachments.
    rows = db.execute("""SELECT seq,payload FROM note_changes n WHERE owner=? AND seq>?
        AND NOT EXISTS (SELECT 1 FROM note_changes newer WHERE newer.owner=n.owner
            AND newer.meeting=n.meeting AND newer.seq>n.seq) ORDER BY seq LIMIT ?""", (owner, since, PAGE_SIZE+1))
    events, size, more = [], 0, False
    for row in rows:
        size += len(row["payload"].encode())
        if events and (len(events) >= PAGE_SIZE or size > MAX_BODY):
            more = True
            break
        events.append({"revision": row["seq"], "meeting": collab_folders.paired_projection(db,owner,json.loads(row["payload"]))})
    return {"events": events, "cursor": events[-1]["revision"] if events else since, "has_more": more}


def _dispatch(handler, db, path):
    if handler.command != "POST":
        raise Problem(405, "Use POST for this operation.")
    data = _body(handler)
    db.execute("BEGIN IMMEDIATE")
    if path == "/v1/collab/identity":
        if {"principal_id", "device_id", "device_token"}.intersection(data):
            raise Problem(400, "Use a pairing code to join an existing notebook.")
        owner = secrets.token_urlsafe(18)
        db.execute("INSERT INTO principals VALUES(?,?,?)", (owner, "OpenNotes user", time.time()))
        return _add_device(db, owner, data)
    if path == "/v1/collab/pair/redeem":
        return _pair(db, data, _device(handler, db))
    match = re.fullmatch(r"/share/([A-Za-z0-9_-]+)/(read|edit)", path)
    if match:
        return _recipient(handler, db, *match.groups(), data)
    device = _device(handler, db)
    if not device:
        raise Problem(401, "Device access is unavailable. Register or pair this device.")
    owner = device["principal_id"]
    if path == "/v1/collab/pair/create":
        token = _token()
        db.execute("DELETE FROM pair_codes WHERE expires<=? OR (owner=? AND redeemed IS NULL)", (time.time(), owner))
        db.execute("INSERT INTO pair_codes VALUES(?,?,?,NULL)", (_digest(token), owner, time.time()+600))
        return {"code": token, "expires_in": 600}
    if path == "/v1/collab/devices":
        return {"devices": [dict(d) for d in db.execute("SELECT id,label FROM devices WHERE principal_id=? ORDER BY created", (owner,))], "current": device["id"], "principal_id":owner}
    if path == "/v1/collab/devices/revoke":
        did = _string(data, "device_id", 128)
        if did == device["id"]:
            raise Problem(400, "Choose another device to revoke.")
        db.execute("DELETE FROM devices WHERE id=? AND principal_id=?", (did, owner))
        db.execute("DELETE FROM pair_codes WHERE owner=?", (owner,))
        return {"ok": True}
    match = re.fullmatch(r"/v1/collab/workspace/(state|publish|inbox|read)",path)
    if match:
        return collab_workspace.handle(db,device,match[1],data)
    match = re.fullmatch(r"/v1/collab/folders/(list|push|grant|grants|revoke|join|inbox|read|transcript)", path)
    if match:
        return collab_folders.handle(db, device, match[1], data)
    match = re.fullmatch(r"/v1/collab/threads/(list|read|push)", path)
    if match:
        return collab_threads.handle(db, owner, match[1], data)
    match = re.fullmatch(r"/v1/collab/sync/(push|pull|latest)", path)
    if match:
        return _sync(db, owner, match[1], data)
    match = re.fullmatch(r"/v1/collab/(manage|publish|link|invite|revoke)", path)
    if match:
        result = _manage(handler, db, owner, match[1], data)
        if match[1] in ("manage","publish"):
            result["workspace"] = collab_workspace.state(db,device["id"],_edition(db,owner,data["meeting_id"]))
        return result
    raise Problem(404, "Unknown collaboration operation.")


def handle_collab_request(handler):
    path = urlsplit(handler.path).path
    if not path.startswith(("/v1/collab/", "/share/")):
        return False
    try:
        if handler.command == "GET" and re.fullmatch(r"/share/[A-Za-z0-9_-]+", path):
            raw = VIEWER_HTML.encode()
            handler.send_response(200)
            for key,value in {"Content-Type":"text/html; charset=utf-8","Content-Length":str(len(raw)),
                "Referrer-Policy":"no-referrer","Cache-Control":"no-store","X-Content-Type-Options":"nosniff",
                "Content-Security-Policy":"default-src 'none'; connect-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"}.items():
                handler.send_header(key,value)
            handler.end_headers()
            handler.wfile.write(raw)
            return True
        with closing(_db()) as db, db:
            result = _dispatch(handler, db, path)
        handler.send_json(200, result)
    except Problem as e:
        codes = {400:"invalid_request",401:"identity_required",403:"access_denied",404:"not_found",
                 405:"method_not_allowed",409:"conflict",413:"too_large",503:"unavailable"}
        handler.send_json(e.status, {"error": {"code":codes.get(e.status,"invalid_request"),"message":str(e)}})
    except (ValueError, TypeError, UnicodeError):
        handler.send_json(400, {"error":{"code":"invalid_request","message":"Invalid request data."}})
    except sqlite3.Error:
        handler.send_json(503, {"error":{"code":"unavailable","message":"The notebook database is unavailable. Retry shortly."}})
    return True

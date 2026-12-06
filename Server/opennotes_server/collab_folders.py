"""Paired-device folder metadata and explicit, read-only grants to other notebooks."""
import json
import secrets
import time

SCHEMA = """
CREATE TABLE IF NOT EXISTS folder_state(owner TEXT NOT NULL, id TEXT NOT NULL, version INTEGER NOT NULL, metadata TEXT, PRIMARY KEY(owner,id));
CREATE TABLE IF NOT EXISTS note_folder(owner TEXT NOT NULL, meeting TEXT NOT NULL, folder TEXT NOT NULL, PRIMARY KEY(owner,folder,meeting));
CREATE TABLE IF NOT EXISTS folder_grants(id TEXT PRIMARY KEY, owner TEXT NOT NULL, folder TEXT NOT NULL, label TEXT NOT NULL, recipient TEXT, hash TEXT UNIQUE, expires REAL NOT NULL);
CREATE TABLE IF NOT EXISTS folder_transcripts(grant_id TEXT PRIMARY KEY REFERENCES folder_grants(id) ON DELETE CASCADE);
CREATE INDEX IF NOT EXISTS folder_grant_recipient ON folder_grants(recipient);
CREATE TABLE IF NOT EXISTS collab_migrations(name TEXT PRIMARY KEY);
"""


def paired_projection(db, owner, meeting):
    """Only explicitly shared folder membership may leave its originating device."""
    from .collab import Problem
    ids = meeting.get("folderIDs")
    if ids is None:
        return meeting
    if not isinstance(ids,list) or len(ids)>2000 or not all(isinstance(i,str) and 0<len(i)<=128 for i in ids):
        raise Problem(400,"Invalid folder membership.")
    if not ids:
        return meeting
    shared = {r[0] for r in db.execute("SELECT id FROM folder_state WHERE owner=? AND metadata IS NOT NULL",(owner,))}
    return {**meeting,"folderIDs":sorted(i for i in set(ids) if i in shared)}


def project_membership(db, owner, mid, meeting):
    from .collab import Problem
    ids = meeting.get("folderIDs", [])
    if not isinstance(ids, list) or len(ids) > 2000 or not all(isinstance(i, str) and 0 < len(i) <= 128 for i in ids):
        raise Problem(400, "Invalid folder membership.")
    db.execute("DELETE FROM note_folder WHERE owner=? AND meeting=?", (owner,mid))
    if meeting.get("deletedAt") is None:
        db.executemany("INSERT INTO note_folder VALUES(?,?,?)", ((owner,mid,fid) for fid in set(ids)))


def migrate_membership(db):
    """Backfill membership for notes synced before folder publishing was enabled."""
    marker = "note-folder-membership-v1"
    if db.execute("SELECT 1 FROM collab_migrations WHERE name=?", (marker,)).fetchone():
        return
    with db:
        db.execute("BEGIN IMMEDIATE")
        inserted = db.execute("INSERT OR IGNORE INTO collab_migrations VALUES(?)", (marker,)).rowcount
        if not inserted:
            return
        latest = db.execute("""SELECT owner,meeting,payload FROM note_changes WHERE seq IN
            (SELECT MAX(seq) FROM note_changes GROUP BY owner,meeting)""")
        from .collab import Problem
        for row in latest:
            try:
                project_membership(db,row["owner"],row["meeting"],json.loads(row["payload"]))
            except (Problem, ValueError, AttributeError):
                # An unreadable legacy record cannot contribute published folder members.
                continue


def _record(row):
    return {"id":row["id"],"version":row["version"],"folder":json.loads(row["metadata"]) if row["metadata"] else None}


def handle(db, device, action, data):
    from .collab_workspace import signed_device
    owner = device["principal_id"]
    from .collab import Problem, _string, _natural, _digest, _token
    if action == "list":
        return {"folders":[_record(r) for r in db.execute("SELECT * FROM folder_state WHERE owner=? ORDER BY id", (owner,))]}
    if action == "join":
        code = _string(data,"code",128)
        grant = db.execute("SELECT * FROM folder_grants WHERE hash=?", (_digest(code),)).fetchone()
        if not grant or grant["expires"] < time.time() or (grant["recipient"] and grant["recipient"] != owner):
            raise Problem(403, "Invitation is invalid, expired or already claimed.")
        if db.execute("SELECT 1 FROM folder_transcripts WHERE grant_id=?", (grant["id"],)).fetchone() and not signed_device(db,device["id"]):
            raise Problem(403,"Sign in on this device before accepting a folder invitation with transcript access.")
        if grant["owner"] == owner:
            raise Problem(409, "This folder belongs to your notebook already.")
        db.execute("UPDATE folder_grants SET recipient=? WHERE id=?", (owner,grant["id"]))
        return {"id":grant["id"]}
    if action == "inbox":
        rows = db.execute("""SELECT g.id, f.metadata FROM folder_grants g JOIN folder_state f
            ON f.owner=g.owner AND f.id=g.folder WHERE g.recipient=? AND f.metadata IS NOT NULL""", (owner,))
        return {"folders":[{"grant_id":r["id"],"folder":json.loads(r["metadata"])} for r in rows]}
    if action in ("read","transcript"):
        gid = _string(data,"grant_id",128)
        grant = db.execute("""SELECT g.owner,g.folder,f.metadata FROM folder_grants g JOIN folder_state f
            ON f.owner=g.owner AND f.id=g.folder WHERE g.id=? AND g.recipient=? AND f.metadata IS NOT NULL""", (gid,owner)).fetchone()
        if not grant:
            raise Problem(403, "Folder access is unavailable.")
        granted = db.execute("SELECT 1 FROM folder_transcripts WHERE grant_id=?", (gid,)).fetchone() is not None
        can_read_transcript = granted and signed_device(db,device["id"])
        if action == "transcript":
            if not can_read_transcript:
                raise Problem(403,"This transcript requires a signed-in device and explicit folder transcript access.")
            edition = _string(data,"edition_id",128)
            source = db.execute("""SELECT e.title,c.payload FROM editions e JOIN note_folder nf
                ON nf.owner=e.owner AND nf.meeting=e.meeting JOIN note_changes c ON c.owner=e.owner AND c.meeting=e.meeting
                WHERE e.id=? AND nf.owner=? AND nf.folder=? ORDER BY c.seq DESC LIMIT 1""",
                (edition,grant["owner"],grant["folder"])).fetchone()
            if not source:
                raise Problem(403,"This meeting is unavailable in the shared folder.")
            turns = json.loads(source["payload"]).get("turns") or []
            transcript = "\n".join(f"{t.get('speaker') or 'Speaker'}: {t['text']}" for t in turns if isinstance(t,dict) and isinstance(t.get("text"),str))
            return {"title":source["title"],"transcript":transcript}
        # Project only explicitly published titles/summaries of current, non-trashed members.
        rows = db.execute("""SELECT e.id,e.title,e.summary FROM note_folder n JOIN editions e
            ON e.owner=n.owner AND e.meeting=n.meeting WHERE n.owner=? AND n.folder=? ORDER BY e.title,e.id""",
                          (grant["owner"],grant["folder"]))
        return {"folder":json.loads(grant["metadata"]), "notes":[dict(r) for r in rows],
                "transcript_access":can_read_transcript, "transcript_needs_signin":granted and not can_read_transcript}
    fid = _string(data,"folder_id",128)
    row = db.execute("SELECT * FROM folder_state WHERE owner=? AND id=?", (owner,fid)).fetchone()
    if action == "push":
        expected = _natural(data,"base_revision")
        value = data.get("folder")
        if "folder" not in data or (value is not None and not isinstance(value,dict)):
            raise Problem(400,"Invalid folder.")
        metadata = None
        if value is not None:
            value = {"id":fid,"name":_string(value,"name",300),"description":_string(value,"description",10000,True),
                     "icon":_string(value,"icon",80),"isPublic":True,"isFavorite":False}
            metadata = json.dumps(value,ensure_ascii=False,sort_keys=True)
        if row and row["metadata"] == metadata:
            return {"accepted":True,**_record(row)}
        current = row["version"] if row else 0
        if expected != current:
            return {"accepted":False,"id":fid,"version":current,"folder":json.loads(row["metadata"]) if row and row["metadata"] else None}
        db.execute("INSERT OR REPLACE INTO folder_state VALUES(?,?,?,?)", (owner,fid,current+1,metadata))
        if metadata is None:
            db.execute("DELETE FROM folder_grants WHERE owner=? AND folder=?", (owner,fid))
        return {"accepted":True,"id":fid,"version":current+1,"folder":value}
    if not row or row["metadata"] is None:
        raise Problem(404,"Sync this folder to your notebook before inviting someone.")
    if action == "grant":
        label = _string(data,"label",100)
        scope = data.get("include_transcript",False)
        if type(scope) is not bool:
            raise Problem(400,"Choose whether to include transcripts.")
        token = _token()
        gid = secrets.token_urlsafe(18)
        db.execute("INSERT INTO folder_grants VALUES(?,?,?,?,NULL,?,?)", (gid,owner,fid,label,_digest(token),time.time()+86400))
        if scope:
            db.execute("INSERT INTO folder_transcripts VALUES(?)",(gid,))
        return {"code":token,"id":gid}
    if action == "grants":
        rows = db.execute("SELECT g.id,g.label,g.recipient,g.expires,t.grant_id FROM folder_grants g LEFT JOIN folder_transcripts t ON t.grant_id=g.id WHERE g.owner=? AND g.folder=? ORDER BY g.label", (owner,fid))
        return {"grants":[{"id":g["id"],"label":g["label"],"scope":"Summary and transcript" if g["grant_id"] else "Summary only","state":"Accepted" if g["recipient"] else ("Expired" if g["expires"] < time.time() else "Awaiting acceptance")} for g in rows]}
    if action == "revoke":
        db.execute("DELETE FROM folder_grants WHERE owner=? AND folder=? AND id=?", (owner,fid,_string(data,"grant_id",128)))
        return {"ok":True}
    raise Problem(404,"Unknown folder action.")

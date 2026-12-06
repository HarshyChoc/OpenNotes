"""Opt-in workspace publications. Only verified OIDC devices can browse their domain."""
import os
import re
import time
from urllib.parse import urlsplit

SCHEMA = """
CREATE TABLE IF NOT EXISTS login_devices(
    device TEXT PRIMARY KEY REFERENCES devices(id) ON DELETE CASCADE,
    signed_at REAL NOT NULL, issuer TEXT, domain TEXT
);
CREATE TABLE IF NOT EXISTS workspace_editions(
    edition TEXT PRIMARY KEY REFERENCES editions(id) ON DELETE CASCADE,
    issuer TEXT NOT NULL, domain TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS workspace_audience ON workspace_editions(issuer,domain);
"""
MAX_VERIFICATION_AGE = 24 * 3600
PERSONAL_DOMAINS = {"gmail.com", "googlemail.com", "outlook.com", "hotmail.com", "live.com",
                    "msn.com", "icloud.com", "me.com", "mac.com", "yahoo.com", "aol.com",
                    "proton.me", "protonmail.com", "fastmail.com", "gmx.com", "mail.com"}


def settings():
    issuer = os.environ.get("OPENNOTES_WORKSPACE_ISSUER", "").strip().rstrip("/")
    domain = os.environ.get("OPENNOTES_WORKSPACE_DOMAIN", "").strip().lower()
    try:
        url = urlsplit(issuer)
    except ValueError:
        return None
    if (url.scheme != "https" or not url.hostname or url.username or url.password or url.fragment or url.query
            or domain in PERSONAL_DOMAINS or len(domain) > 253
            or not re.fullmatch(r"(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}",domain)):
        return None
    return issuer,domain


def observe_login(db, owner, device, issuer, verified_email, hosted_domain):
    configured = settings()
    audience = None
    if configured and configured[0] == issuer and isinstance(verified_email,str):
        domain = configured[1]
        email = verified_email.strip().lower()
        if (re.fullmatch(r"[^\s@]+@[^\s@]+",email) and email.rsplit("@",1)[1] == domain
                and (issuer != "https://accounts.google.com" or str(hosted_domain).lower() == domain)):
            audience = configured
    if configured and not audience:
        # A new verification for this subject supersedes remembered workspace eligibility.
        db.execute("UPDATE login_devices SET issuer=NULL, domain=NULL WHERE device IN (SELECT id FROM devices WHERE principal_id=?)", (owner,))
        db.execute("DELETE FROM workspace_editions WHERE edition IN (SELECT id FROM editions WHERE owner=?)", (owner,))
    db.execute("INSERT OR REPLACE INTO login_devices VALUES(?,?,?,?)",
               (device,time.time(),audience[0] if audience else None,audience[1] if audience else None))


def signed_device(db, device):
    return db.execute("SELECT 1 FROM login_devices WHERE device=?", (device,)).fetchone() is not None


def audience(db, device):
    configured = settings()
    if not configured:
        return None
    match = db.execute("""SELECT 1 FROM login_devices WHERE device=? AND issuer=? AND domain=? AND signed_at>?""",
                       (device,*configured,time.time()-MAX_VERIFICATION_AGE)).fetchone()
    return configured if match else None


def state(db, device, row=None):
    allowed = audience(db,device)
    publication = db.execute("SELECT issuer,domain FROM workspace_editions WHERE edition=?", (row["id"],)).fetchone() if row else None
    policy = settings()
    return {"configured":bool(policy), "eligible":bool(allowed), "domain":allowed[1] if allowed else None,
            "published":bool(publication), "published_domain":publication["domain"] if publication else None,
            "active":bool(publication and tuple(publication) == policy)}


def handle(db, device, action, data):
    from .collab import Problem, _string, _edition
    owner = device["principal_id"]
    if action == "state":
        return state(db,device["id"])
    if action == "publish":
        enabled = data.get("enabled")
        row = _edition(db,owner,_string(data,"meeting_id",128))
        if not row:
            raise Problem(404,"Publish a summary before choosing a workspace audience.")
        if type(enabled) is not bool:
            raise Problem(400,"Choose a workspace sharing setting.")
        if not enabled:
            db.execute("DELETE FROM workspace_editions WHERE edition=?", (row["id"],))
            return state(db,device["id"],row)
    allowed = audience(db,device["id"])
    if not allowed:
        raise Problem(403,"Sign in with a verified workspace account to use this audience.")
    if action == "publish":
        db.execute("INSERT OR REPLACE INTO workspace_editions VALUES(?,?,?)",(row["id"],*allowed))
        return state(db,device["id"],row)
    if action == "inbox":
        rows = db.execute("""SELECT e.id,e.title FROM workspace_editions w JOIN editions e ON e.id=w.edition
            WHERE w.issuer=? AND w.domain=? ORDER BY e.title,e.id""", allowed)
        return {"domain":allowed[1],"notes":[dict(r) for r in rows]}
    row = db.execute("""SELECT e.title,e.summary FROM workspace_editions w JOIN editions e ON e.id=w.edition
        WHERE w.issuer=? AND w.domain=? AND e.id=?""",(*allowed,_string(data,"edition_id",128))).fetchone()
    if not row:
        raise Problem(403,"Workspace access to this meeting is unavailable.")
    return {"title":row["title"],"summary":row["summary"],"role":"viewer"}

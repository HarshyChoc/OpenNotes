"""Read the synced notebook in a browser paired by its owner. No third-party assets."""
from contextlib import closing
from datetime import datetime, timezone, timedelta
from hashlib import sha256
from html import escape
from http.cookies import SimpleCookie
import json
import os
import re
import secrets
import time
from urllib.parse import parse_qs, quote, urlsplit

from . import collab

ROOT = "/desktop"
COOKIE = "OpenNotesDesktop"
SESSION_SECONDS = 12 * 60 * 60

STYLE = """
:root{color-scheme:light dark;--paper:#f7f7f2;--ink:#1e231b;--line:#d6d8ce;--card:#fff;--accent:#444c19}
@media(prefers-color-scheme:dark){:root{--paper:#202220;--ink:#f1f2e8;--line:#424541;--card:#282a27;--accent:#d1dd8c}}
*{box-sizing:border-box}body{margin:0;background:var(--paper);color:var(--ink);font:16px/1.55 -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif}
main{max-width:850px;margin:0 auto;padding:28px 22px 72px}header{display:flex;align-items:center;justify-content:space-between;border-bottom:1px solid var(--line);padding-bottom:16px;margin-bottom:42px}
.brand{font:600 19px system-ui;color:var(--ink);text-decoration:none}.brand span{display:inline-block;width:10px;height:15px;border-radius:3px;background:#acbc55;transform:rotate(-9deg);margin-right:9px}
h1,h2{font-family:Georgia,serif;font-weight:normal;letter-spacing:-.035em;line-height:1.12}h1{font-size:clamp(36px,6vw,56px);margin:.5em 0}h2{font-size:24px;margin:1.35em 0 .45em}
a{color:var(--accent)}input,button{font:inherit;border:1px solid var(--line);background:var(--card);color:var(--ink);border-radius:12px;padding:9px 14px}button{cursor:pointer}input{width:min(100%,480px)}
label{display:block;margin-bottom:6px;font-weight:600}.row{display:flex;gap:10px;flex-wrap:wrap}.list{list-style:none;padding:0}.list li{border-bottom:1px solid var(--line)}.list a{color:var(--ink);display:block;text-decoration:none;padding:15px 3px}
.list a:hover{text-decoration:underline}small,.muted{opacity:.72}details{border-top:1px solid var(--line);margin-top:22px;padding-top:15px}summary{cursor:pointer;font-weight:600}
pre{white-space:pre-wrap;font:inherit;overflow-wrap:anywhere}.turn{margin:18px 0}.turn strong{display:block}h1,p,li{overflow-wrap:anywhere}
"""


def _seed(handler):
    cookie = SimpleCookie()
    try:
        cookie.load(handler.headers.get("Cookie", ""))
        value = cookie[COOKIE].value if COOKIE in cookie else ""
    except (KeyError, ValueError):
        value = ""
    return value if re.fullmatch(r"[A-Za-z0-9_-]{43,100}", value) else ""


def _csrf(seed):
    return sha256(("OpenNotes desktop form " + seed).encode()).hexdigest()


def _cookie(seed, secure, age=SESSION_SECONDS):
    return f"{COOKIE}={seed}; Path=/desktop; HttpOnly; SameSite=Strict; Max-Age={age}" + ("; Secure" if secure else "")


def _send(handler, status, body="", cookie=None, location=None):
    blob = body.encode()
    handler.send_response(status)
    for k, v in {
        "Content-Type": "text/html; charset=utf-8",
        "Content-Length": str(len(blob)), "Cache-Control": "no-store",
        "Referrer-Policy": "no-referrer", "X-Content-Type-Options": "nosniff",
        "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'",
    }.items():
        handler.send_header(k, v)
    if cookie: handler.send_header("Set-Cookie", cookie)
    if location: handler.send_header("Location", location)
    handler.end_headers()
    if blob: handler.wfile.write(blob)


def _page(title, inner, seed=None):
    logout = ""
    if seed:
        logout = f'<form action="/desktop/logout" method="post"><input type="hidden" name="csrf" value="{_csrf(seed)}"><button>Disconnect</button></form>'
    return ('<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">'
            + f'<title>{escape(title)} · OpenNotes</title><style>{STYLE}</style><main><header><a class="brand" href="/desktop"><span></span>OpenNotes</a>{logout}</header>{inner}</main></html>')


def _connection(seed, message=""):
    return _page("Pair this browser", '<h1>Your notebook on this computer</h1><p>In OpenNotes on iPhone, open Settings and device sync. Sync your completed notes and create a pairing code for this computer.</p>'
                 + (f'<p role="alert">{escape(message)}</p>' if message else "")
                 + f'<form action="/desktop/pair" method="post"><input type="hidden" name="csrf" value="{_csrf(seed)}">'
                 '<label for="code">One-time pairing code</label><div class="row"><input id="code" name="code" maxlength="128" autocomplete="off" required><button>Pair browser</button></div></form>'
                 '<p class="muted">Pair only a browser you control. This gives it access to your synced summaries, private notes and transcripts for up to 12 hours.</p>')


def _latest(db, owner, meeting=None):
    params = [owner]
    where = "owner=?"
    if meeting is not None:
        where += " AND meeting=?"
        params.append(meeting)
    cursor = db.execute(f"SELECT payload FROM note_changes WHERE seq IN (SELECT MAX(seq) FROM note_changes WHERE {where} GROUP BY meeting) ORDER BY seq DESC", params)
    for row in cursor:
        record = json.loads(row["payload"])
        if not record.get("deletedAt") and record.get("status") == "ready":
            yield record


def _date(value):
    try: return (datetime(2001, 1, 1, tzinfo=timezone.utc) + timedelta(seconds=float(value))).strftime("%b %d, %Y")
    except (ValueError, TypeError, OverflowError): return ""


def _matches(note, query):
    fields = [note.get(k,"") for k in ("title","privateNotes","summary")]
    fields.extend(turn.get("text","") for turn in note.get("turns",[]) if isinstance(turn,dict))
    return any(query in str(v).casefold() for v in fields)


def _markdown(s):
    lines = []
    for line in s.splitlines():
        content = re.sub(r"\*\*([^*]+)\*\*", r"<strong>\1</strong>", escape(line.strip()))
        if not content: continue
        if content.startswith("#"):
            lines.append("<h2>" + content.lstrip("# ") + "</h2>")
        elif content.startswith(("- ", "* ")):
            lines.append('<p class="point">• ' + content[2:] + "</p>")
        else: lines.append("<p>"+content+"</p>")
    return "".join(lines)


def handle_desktop(handler, route):
    if route != ROOT and not route.startswith(ROOT+"/"): return False
    secure = bool(os.environ.get("OPENNOTES_PUBLIC_BASE_URL"))
    seed = _seed(handler)
    with closing(collab._db()) as db, db:
        db.execute("CREATE TABLE IF NOT EXISTS desktop_sessions (hash TEXT PRIMARY KEY, device TEXT NOT NULL, expires REAL NOT NULL)")
        cutoff = time.time()
        db.execute("DELETE FROM devices WHERE id IN (SELECT device FROM desktop_sessions WHERE expires <= ?)", (cutoff,))
        db.execute("DELETE FROM desktop_sessions WHERE expires <= ?", (cutoff,))
        principal = db.execute("SELECT d.principal_id AS owner,d.id AS device FROM desktop_sessions s JOIN devices d ON s.device=d.id WHERE s.hash=? AND s.expires>?",
                               (collab._digest(seed),cutoff)).fetchone() if seed else None
        if handler.command == "POST":
            # Validate the same origin independently of cookie and per-form proof.
            origin = os.environ.get("OPENNOTES_PUBLIC_BASE_URL","").rstrip("/") or ("http://" + handler.headers.get("Host",""))
            if handler.headers.get("Origin") != origin or handler.headers.get("Sec-Fetch-Site","same-origin") != "same-origin":
                _send(handler,403,_page("Request blocked","<h1>Open this page directly in your browser.</h1>")); return True
            if handler.headers.get("Content-Type","").split(";")[0] != "application/x-www-form-urlencoded":
                _send(handler,415); return True
            form = parse_qs(handler.body(4096).decode(),max_num_fields=5)
            proof = form.get("csrf",[""])[0]
            if not seed or not secrets.compare_digest(_csrf(seed),proof):
                _send(handler,403,_page("Refresh required","<h1>Reopen the notebook and try again.</h1>")); return True
            if route == ROOT+"/logout":
                if principal:
                    db.execute("DELETE FROM devices WHERE id=?", (principal["device"],))
                    db.execute("DELETE FROM desktop_sessions WHERE hash=?", (collab._digest(seed),))
                _send(handler,303,cookie=_cookie("",secure,0),location=ROOT); return True
            if route != ROOT+"/pair" or principal:
                _send(handler,409); return True
            try:
                device = collab._pair(db, {"code":form.get("code",[""])[0].strip(), "device_token":secrets.token_urlsafe(48),"device_label":"Desktop browser"}, None)
            except collab.Problem as error:
                _send(handler,error.status,_connection(seed,str(error))); return True
            new = secrets.token_urlsafe(36)
            db.execute("INSERT INTO desktop_sessions VALUES(?,?,?)", (collab._digest(new),device["device_id"],cutoff + SESSION_SECONDS))
            _send(handler,303,cookie=_cookie(new,secure),location=ROOT); return True
        if handler.command != "GET": _send(handler,405); return True
        if not principal:
            anonymous = seed or secrets.token_urlsafe(36)
            _send(handler,200,_connection(anonymous),cookie=_cookie(anonymous,secure,1200)); return True
        if route == ROOT or route == ROOT+"/":
            query = parse_qs(urlsplit(handler.path).query).get("q",[""])[0][:200]
            items = []
            for note in _latest(db,principal["owner"]):
                if query and not _matches(note,query.casefold()): continue
                items.append('<li><a href="/desktop/note/'+quote(note["id"],safe="")+'"><strong>'+escape(note.get("title") or "Untitled note")+'</strong><br><small>'+_date(note.get("createdAt"))+'</small></a></li>')
            section = ('<h1>Your meetings</h1><form action="/desktop" method="get"><label for="q">Search titles, notes and transcripts</label><div class="row">'
                       + f'<input id="q" name="q" value="{escape(query,quote=True)}" type="search"><button>Search</button></div></form>')
            section += '<ul class="list">'+"".join(items)+'</ul>' if items else "<p>No matching synced meetings.</p>"
            _send(handler,200,_page("Your meetings",section,seed)); return True
        if route.startswith(ROOT+"/note/"):
            mid = route.rsplit("/",1)[-1]
            item = next(_latest(db,principal["owner"],mid),None)
            if not item: _send(handler,404,_page("Unavailable","<h1>Meeting unavailable</h1>",seed)); return True
            title = item.get("title") or "Untitled note"
            turns = "".join('<p class="turn"><strong>'+escape(t.get("speaker") or "Speaker")+'</strong>'+escape(t.get("text") or "")+'</p>' for t in item.get("turns",[]) if isinstance(t,dict))
            detail = (f'<a href="/desktop">All meetings</a><h1>{escape(title)}</h1><p class="muted">{_date(item.get("createdAt"))}</p>'
                      + _markdown(item.get("summary") or "")+'<details><summary>My private notes</summary><pre>'+escape(item.get("privateNotes") or "")+'</pre></details><details open><summary>Full transcript</summary>'+turns+'</details>')
            _send(handler,200,_page(title,detail,seed)); return True
        _send(handler,404,_page("Unavailable","<h1>Page unavailable</h1>",seed))
        return True

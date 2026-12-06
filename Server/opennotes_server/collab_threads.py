"""Private chat history for devices paired to the same principal.

Keep one current value per thread. A deletion replaces the body with a tombstone.
Only revision numbers and IDs are listed, so unchanged attachments never get pulled.
"""
import json
from uuid import UUID

SCHEMA = """
CREATE TABLE IF NOT EXISTS private_threads(
    owner TEXT NOT NULL REFERENCES principals(id) ON DELETE CASCADE,
    thread TEXT NOT NULL, version INTEGER NOT NULL, folder TEXT, payload TEXT,
    PRIMARY KEY(owner,thread)
);
"""


def _uuid(value):
    from .collab import Problem
    if isinstance(value, str):
        try:
            if str(UUID(value)).upper() == value:
                return value
        except ValueError:
            pass
    raise Problem(400, "Expected a thread or scope identifier.")


def _folder(db, owner, thread):
    from .collab import Problem
    scope = thread.get("scope")
    if not isinstance(scope, dict) or len(scope) != 1:
        raise Problem(400, "Invalid chat scope.")
    kind, args = next(iter(scope.items()))
    if kind == "all" and args == {}:
        return None
    if kind not in ("meeting", "folder") or not isinstance(args, dict):
        raise Problem(400, "Invalid chat scope.")
    scope_id = _uuid(args.get("_0"))
    if kind == "meeting":
        return None
    if not db.execute("SELECT 1 FROM folder_state WHERE owner=? AND id=? AND metadata IS NOT NULL",
                      (owner, scope_id)).fetchone():
        raise Problem(409, "Sync this folder before syncing its chats.")
    return scope_id


# A folder which became private must stop appearing in both manifests and reads.
_VISIBLE = """(folder IS NULL OR EXISTS (
    SELECT 1 FROM folder_state f WHERE f.owner=private_threads.owner
    AND f.id=private_threads.folder AND f.metadata IS NOT NULL))"""


def handle(db, owner, action, data):
    from .collab import PAGE_SIZE, Problem, _natural
    if not db.execute("SELECT 1 FROM devices WHERE principal_id=? LIMIT 1 OFFSET 1", (owner,)).fetchone():
        raise Problem(409, "Pair another device before syncing private chats.")
    if action == "list":
        after = _uuid(data["after"]) if "after" in data else ""
        rows = db.execute("SELECT thread,version FROM private_threads WHERE owner=? AND thread>? AND "
                          + _VISIBLE + " ORDER BY thread LIMIT ?", (owner, after, PAGE_SIZE + 1)).fetchall()
        return {"threads": [{"id": row["thread"], "version": row["version"]} for row in rows[:PAGE_SIZE]],
                "has_more": len(rows) > PAGE_SIZE}
    tid = _uuid(data.get("thread_id"))
    row = db.execute("SELECT version,payload,folder," + _VISIBLE + " AS visible FROM private_threads "
                     "WHERE owner=? AND thread=?", (owner, tid)).fetchone()
    if row and not row["visible"]:
        raise Problem(409, "This chat belongs to a folder that is no longer synced.")
    version = row["version"] if row else 0
    if action == "read":
        if not row:
            raise Problem(404, "This chat is unavailable.")
        return {"version": version, "thread": json.loads(row["payload"]) if row["payload"] else None}
    expected = _natural(data, "base_revision")
    if "thread" not in data:
        raise Problem(400, "A thread or deletion marker is required.")
    thread = data["thread"]
    folder = row["folder"] if row else None
    encoded = None
    if thread is not None:
        if (not isinstance(thread, dict) or thread.get("id") != tid
                or not isinstance(thread.get("title"), str) or not isinstance(thread.get("pinned"), bool)
                or type(thread.get("updatedAt")) not in (int, float)
                or not isinstance(thread.get("messages"), list) or not thread["messages"]):
            raise Problem(400, "Invalid saved chat.")
        for message in thread["messages"]:
            if (not isinstance(message, dict) or message.get("role") not in ("user", "assistant")
                    or not isinstance(message.get("text"), str)):
                raise Problem(400, "Invalid chat message.")
            _uuid(message.get("id"))
        if thread["messages"][-1]["role"] != "assistant":
            raise Problem(400, "Wait for the chat response before syncing.")
        folder = _folder(db, owner, thread)
        encoded = json.dumps(thread, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False)
    if row and row["payload"] == encoded:
        return {"version": version, "accepted": True}
    if version != expected or (not row and thread is None):
        return {"version": version, "accepted": False}
    db.execute("INSERT OR REPLACE INTO private_threads(owner,thread,version,folder,payload) VALUES(?,?,?,?,?)",
               (owner, tid, version + 1, folder, encoded))
    return {"version": version + 1, "accepted": True}

"""Public gateway workflows using two synthetic notebook owners and a paired device."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from http.client import HTTPConnection
from http.server import ThreadingHTTPServer
import json
import os
from pathlib import Path
import secrets
import sqlite3
import tempfile
import threading
import unittest
from unittest.mock import patch
from urllib.parse import urlsplit
from uuid import uuid4

from opennotes_server import collab
from opennotes_server.server import Handler


class CollaborationHTTPTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.database = Path(temporary.name) / "notebook.sqlite"
        for context in (patch.object(collab, "DB_PATH", self.database),
                        patch.dict(os.environ, {"OPENNOTES_PUBLIC_BASE_URL": "", "OPENNOTES_PROVIDER":"fixture"})):
            context.start()
            self.addCleanup(context.stop)
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.thread.join)
        self.addCleanup(self.server.shutdown)
        self.a = self.ok("identity", {"device_label":"Alice phone"})
        self.b = self.ok("identity", {"device_label":"Bob phone"})
        self.alice = self.a["device_token"]
        self.bob = self.b["device_token"]

    def http(self, path, body=None, token=None, method="POST", headers=None):
        conn = HTTPConnection("127.0.0.1", self.server.server_port, timeout=5)
        fields = {"Content-Type":"application/json", **(headers or {})}
        if token:
            fields["Authorization"] = "Bearer " + token
        conn.request(method, path, None if body is None else json.dumps(body).encode(), fields)
        response = conn.getresponse()
        raw = response.read()
        conn.close()
        return response.status, (json.loads(raw) if "json" in response.getheader("Content-Type", "") else raw.decode())

    def request(self, name, body=None, token=None):
        return self.http("/v1/collab/" + name, body or {}, token)

    def ok(self, name, body=None, token=None):
        status, result = self.request(name, body, token)
        self.assertEqual(status, 200, result)
        return result

    def pair(self):
        code = self.ok("pair/create", token=self.alice)["code"]
        data = {"code":code, "device_token":secrets.token_urlsafe(32), "device_label":"Alice tablet"}
        paired = self.ok("pair/redeem", data)
        self.assertEqual(self.ok("pair/redeem", data), paired)
        self.assertEqual(self.request("pair/redeem", {**data,"device_token":secrets.token_urlsafe(32)})[0],403)
        return paired

    def use(self, url, action="read", data=None, headers=None):
        parsed = urlsplit(url)
        return self.http(parsed.path + "/" + action, data or {}, parsed.fragment,
                         headers=headers or {"Origin":f"http://127.0.0.1:{self.server.server_port}"})

    def test_summary_invitation_edit_revoke_and_owner_isolation(self):
        note = {"meeting_id":"m", "title":"Release", "published_summary":"Ship Tuesday", "version":0,
                "meeting":{"privateNotes":"Private reminder","turns":[{"text":"Unpublished conversation"}]},
                "transcript":"Unexpected embedded transcript", "chats":["Not shared"]}
        self.ok("publish", note, self.alice)
        self.assertFalse(self.ok("manage", {"meeting_id":"m"}, self.bob)["published"])
        self.assertEqual(self.request("invite", {"meeting_id":"m"}, self.bob)[0],404)
        link = self.ok("link", {"meeting_id":"m"}, self.alice)
        self.assertEqual(link["hosting"],"loopback")
        self.assertEqual(urlsplit(link["url"]).netloc,f"127.0.0.1:{self.server.server_port}")
        self.assertEqual(urlsplit(link["url"]).query,"")
        self.assertEqual(self.http(urlsplit(link["url"]).path, method="GET")[0],200)
        self.assertEqual(self.use(link["url"]), (200,{"title":"Release","summary":"Ship Tuesday","role":"viewer","version":1}))
        self.assertEqual(self.use(link["url"],"edit",{"version":1,"summary":"Denied"})[0],403)
        invite = {"meeting_id":"m","email":"reader@example.test","role":"viewer","include_transcript":True,
                  "transcript":"Specific authorized transcript"}
        reader = self.ok("invite", invite, self.alice)["url"]
        self.assertEqual(self.use(reader)[1]["transcript"],invite["transcript"])
        self.assertEqual(self.use(reader,"edit",{"version":1,"summary":"Denied"})[0],403)
        editor = self.ok("invite",{**invite,"email":"editor@example.test","role":"editor","include_transcript":False},self.alice)["url"]
        self.assertNotIn("transcript",self.use(editor)[1])
        self.assertEqual(self.use(editor,"edit",{"version":1,"summary":"Changed","privateNotes":"No"})[0],400)
        self.assertEqual(self.use(editor,"edit",{"version":1,"summary":"Ship Thursday"})[0],200)
        self.assertEqual(self.use(editor,"edit",{"version":1,"summary":"Stale"})[0],409)
        self.assertEqual(self.use(link["url"])[1]["summary"], "Ship Thursday")
        self.assertEqual(self.ok("manage",{"meeting_id":"m"},self.alice)["summary"],"Ship Thursday")
        self.assertEqual(self.use(editor,"read",headers={"Origin":"https://different.example"})[0],403)
        self.assertEqual(self.request("devices",token=urlsplit(editor).fragment)[0],401)
        self.assertEqual(self.request("publish",note,self.alice)[0],409)
        grants = self.ok("manage",{"meeting_id":"m"},self.alice)["invitations"]
        editor_id = next(g["id"] for g in grants if g["role"]=="editor")
        self.ok("revoke",{"meeting_id":"m","target":editor_id},self.alice)
        self.assertEqual(self.use(editor)[0],403)
        self.ok("revoke",{"meeting_id":"m","target":"link"},self.alice)
        self.assertEqual(self.use(link["url"])[0],403)
        self.assertEqual(self.use(reader)[0],200)
        self.ok("revoke",{"meeting_id":"m","target":"all"},self.alice)
        self.assertEqual(self.use(reader)[0],403)

    @staticmethod
    def meeting(mid, summary, **extra):
        return {"id":mid, "status":"ready", "summary":summary, "privateNotes":"private to paired devices",
                "audioFiles":[], "completedAudio":[], **extra}

    def push(self, token, meeting, base=0):
        return self.ok("sync/push", {"meeting_id":meeting["id"],"base_revision":base,"meeting":meeting},token)

    def test_pairing_identity_conflict_retry_tombstone_and_revocation(self):
        self.assertEqual(self.request("identity",{"principal_id":self.a["principal_id"],"device_id":"copied"})[0],400)
        second = self.pair()
        tablet = second["device_token"]
        self.assertEqual(second["principal_id"],self.a["principal_id"])
        self.assertNotEqual(tablet,self.alice)
        original = self.meeting("one","Original")
        initial = self.push(self.alice, original)
        self.assertEqual(initial,self.push(self.alice, original))
        row = self.ok("sync/pull",{"since":0},tablet)["events"][0]
        self.assertEqual(row,{"revision":initial["revision"],"meeting":original})
        self.assertEqual(self.ok("sync/pull",{"since":0},self.bob)["events"],[])
        replacements = [self.meeting("one", "Phone edit"), self.meeting("one", "Tablet edit")]
        with ThreadPoolExecutor(max_workers=2) as workers:
            results = list(workers.map(lambda pair:self.push(pair[0],pair[1],initial["revision"]),zip([self.alice,tablet],replacements)))
        self.assertEqual(sorted(item["accepted"] for item in results),[False,True])
        winner = next(i for i,r in enumerate(results) if r["accepted"])
        conflict = results[1-winner]
        self.assertEqual(conflict["meeting"],replacements[winner])
        self.assertEqual(self.ok("sync/latest",{"meeting_id":"one"},tablet)["meeting"],replacements[winner])
        tombstone = {**replacements[winner],"deletedAt":810000000.0}
        self.push(tablet,tombstone,conflict["revision"])
        self.assertEqual(self.ok("sync/pull",{"since":conflict["revision"]},self.alice)["events"][0]["meeting"],tombstone)
        self.assertEqual(self.ok("devices",token=self.bob)["devices"],[{"id":self.b["device_id"],"label":"Bob phone"}])
        self.ok("devices/revoke",{"device_id":second["device_id"]},self.bob)
        self.assertEqual(len(self.ok("devices",token=tablet)["devices"]),2)
        self.ok("devices/revoke",{"device_id":second["device_id"]},self.alice)
        self.assertEqual(self.request("sync/pull",{"since":0},tablet)[0],401)
        with closing(sqlite3.connect(self.database)) as db, db:
            stored = db.execute("SELECT token_hash FROM devices").fetchall()
        self.assertNotIn(self.alice,str(stored))
        self.assertNotIn(self.bob,str(stored))

    def test_paginated_pull_does_not_skip_records_and_excludes_drafts(self):
        with patch.object(collab,"PAGE_SIZE",2):
            for index in range(5):
                self.push(self.alice,self.meeting(str(index),str(index)))
            seen = []
            cursor = 0
            while True:
                page = self.ok("sync/pull",{"since":cursor},self.alice)
                seen.extend(e["meeting"]["id"] for e in page["events"])
                self.assertEqual(page["cursor"],page["events"][-1]["revision"])
                cursor = page["cursor"]
                if not page["has_more"]:
                    break
            self.assertEqual(seen,["0","1","2","3","4"])
        for changes in ({"status":"draft"},{"audioFiles":["local.m4a"]}):
            data = self.meeting("bad","do not publish",**changes)
            self.assertEqual(self.request("sync/push",{"meeting_id":"bad","meeting":data,"base_revision":0},self.alice)[0],400)

    def test_temporary_code_expiration_and_notebook_switch_guard(self):
        self.push(self.bob,self.meeting("my-meeting","Bob owns this"))
        code = self.ok("pair/create",token=self.alice)["code"]
        candidate = {"code":code,"device_token":secrets.token_urlsafe(32)}
        self.assertEqual(self.request("pair/redeem",candidate,self.bob)[0],409)
        self.assertEqual(self.ok("sync/latest",{"meeting_id":"my-meeting"},self.bob)["meeting"]["summary"],"Bob owns this")
        with closing(sqlite3.connect(self.database)) as db, db:
            db.execute("UPDATE pair_codes SET expires=0")
        self.assertEqual(self.request("pair/redeem",candidate)[0],403)

    @staticmethod
    def chat(scope=None):
        return {"id":str(uuid4()).upper(), "scope":scope or {"all":{}}, "title":"Private research",
                "messages":[{"id":str(uuid4()).upper(), "role":"assistant", "text":"Private answer",
                             "feedback":0, "images":["AQID"], "citations":[]}], "pinned":False, "updatedAt":123.25}

    def test_private_chats_require_pairing_and_keep_conflicts_and_tombstones(self):
        chat = self.chat()
        body = {"thread_id":chat["id"], "thread":chat, "base_revision":0}
        self.assertEqual(self.request("threads/push",body)[0],401)
        self.assertEqual(self.request("threads/push",body,self.alice)[0],409)
        other = self.pair()
        tablet = other["device_token"]
        initial = self.ok("threads/push",body,self.alice)
        self.assertEqual(initial,{"accepted":True,"version":1})
        self.assertEqual(initial,self.ok("threads/push",body,tablet))
        self.assertEqual(self.ok("threads/list",{},tablet)["threads"],[{"id":chat["id"],"version":1}])
        self.assertEqual(self.ok("threads/read",body,tablet)["thread"],chat)
        self.assertEqual(self.ok("sync/pull",{"since":0},tablet)["events"],[])
        changed = dict(body,thread=dict(chat,pinned=True),base_revision=1)
        self.assertEqual(self.ok("threads/push",changed,tablet)["version"],2)
        self.assertEqual(self.ok("threads/push",dict(body,thread=None,base_revision=1),self.alice),
                         {"accepted":False,"version":2})
        self.assertTrue(self.ok("threads/read",body,self.alice)["thread"]["pinned"])
        deletion = dict(body,thread=None,base_revision=2)
        self.assertEqual(self.ok("threads/push",deletion,self.alice),{"accepted":True,"version":3})
        self.assertEqual(self.ok("threads/push",deletion,tablet),{"accepted":True,"version":3})
        self.assertEqual(self.ok("threads/read",body,tablet),{"thread":None,"version":3})
        self.assertFalse(self.ok("threads/push",changed,tablet)["accepted"])
        self.ok("devices/revoke",{"device_id":other["device_id"]},self.alice)
        self.assertEqual(self.request("threads/list",{},tablet)[0],401)
        self.assertEqual(self.request("threads/list",{},self.alice)[0],409)
        self.assertEqual(collab.account_erase(self.alice),self.a["principal_id"])
        with closing(sqlite3.connect(self.database)) as db:
            self.assertEqual(db.execute("SELECT COUNT(*) FROM private_threads").fetchone()[0],0)

    def test_chat_folder_scope_pagination_and_private_audience(self):
        self.pair()
        code = self.ok("pair/create",token=self.bob)["code"]
        self.ok("pair/redeem",{"code":code,"device_token":secrets.token_urlsafe(32)})
        fid = str(uuid4()).upper()
        folder = {"id":fid,"name":"Projects","description":"","icon":"📁"}
        chat = self.chat({"folder":{"_0":fid}})
        body = {"thread_id":chat["id"], "thread":chat, "base_revision":0}
        self.assertEqual(self.request("threads/push",body,self.alice)[0],409)
        self.ok("folders/push",{"folder_id":fid,"base_revision":0,"folder":folder},self.alice)
        self.assertTrue(self.ok("threads/push",body,self.alice)["accepted"])
        invitation = self.ok("folders/grant",{"folder_id":fid,"label":"Reader"},self.alice)
        self.ok("folders/join",{"code":invitation["code"]},self.bob)
        self.assertNotIn("Private answer",str(self.ok("folders/read",{"grant_id":invitation["id"]},self.bob)))
        self.assertEqual(self.ok("threads/list",{},self.bob)["threads"],[])
        self.assertEqual(self.request("threads/read",body,self.bob)[0],404)
        self.ok("folders/push",{"folder_id":fid,"folder":None,"base_revision":1},self.alice)
        self.assertEqual(self.ok("threads/list",{},self.alice)["threads"],[])
        self.assertEqual(self.request("threads/read",body,self.alice)[0],409)
        ids = []
        for _ in range(5):
            item = self.chat()
            ids.append(item["id"])
            self.ok("threads/push",dict(body,thread_id=item["id"],thread=item),self.alice)
        with patch.object(collab,"PAGE_SIZE",2):
            page, seen = {}, []
            while True:
                result = self.ok("threads/list",page,self.alice)
                seen.extend(row["id"] for row in result["threads"])
                if not result["has_more"]:
                    break
                page = {"after":seen[-1]}
            self.assertEqual(seen,sorted(ids))

    def test_shared_folder_claim_membership_publication_and_withdrawal(self):
        tablet = self.pair()["device_token"]
        fid = "folder-a"
        folder = {"id":fid,"name":"Research","description":"Progress","icon":"📁"}
        initial = self.ok("folders/push",{"folder_id":fid,"base_revision":0,"folder":folder},self.alice)
        self.assertTrue(initial["accepted"])
        self.assertEqual(self.ok("folders/list",token=tablet)["folders"][0]["folder"]["name"],"Research")
        self.assertEqual(self.ok("folders/list",token=self.bob)["folders"],[])
        # Separate devices changing the same folder cannot overwrite an unseen rename.
        renamed = {**folder,"name":"Research notes"}
        saved = self.ok("folders/push",{"folder_id":fid,"base_revision":1,"folder":renamed},tablet)
        self.assertEqual(saved["version"],2)
        stale = self.ok("folders/push",{"folder_id":fid,"base_revision":1,"folder":{**folder,"name":"Offline"}},self.alice)
        self.assertFalse(stale["accepted"])
        self.assertEqual(stale["folder"]["name"],"Research notes")
        # Sync notes first. An authored publication is the only source of recipient-facing text.
        member = self.meeting("member","Private owner version",folderIDs=[fid],turns=[{"text":"Private source"}])
        first = self.push(self.alice,member)
        self.push(self.alice,self.meeting("unpublished","Unpublished member",folderIDs=[fid]))
        accepted = self.push(self.alice,self.meeting("elsewhere","Different folder",folderIDs=["local-only"]))
        self.assertEqual(accepted["folder_ids"],[])
        self.assertEqual(self.ok("sync/latest",{"meeting_id":"elsewhere"},tablet)["meeting"]["folderIDs"],[])
        for mid in ("member","elsewhere"):
            self.ok("publish",{"meeting_id":mid,"title":mid,"published_summary":"Approved public copy "+mid,"version":0},self.alice)
        invitation = self.ok("folders/grant",{"folder_id":fid,"label":"Review team"},self.alice)
        gid = invitation["id"]
        self.assertEqual(self.request("folders/read",{"grant_id":gid},self.bob)[0],403)
        self.assertEqual(self.request("folders/join",{"code":invitation["code"]})[0],401)
        self.assertEqual(self.ok("folders/join",{"code":invitation["code"]},self.bob)["id"],gid)
        self.assertEqual(self.ok("folders/join",{"code":invitation["code"]},self.bob)["id"],gid)
        other = self.ok("identity",{})["device_token"]
        self.assertEqual(self.request("folders/join",{"code":invitation["code"]},other)[0],403)
        self.assertEqual(self.request("folders/read",{"grant_id":gid},other)[0],403)
        self.assertEqual(self.ok("folders/inbox",token=self.bob)["folders"][0]["folder"]["name"],"Research notes")
        notes = self.ok("folders/read",{"grant_id":gid},self.bob)["notes"]
        self.assertEqual([(n["title"],n["summary"]) for n in notes],[("member","Approved public copy member")])
        self.assertEqual(set(notes[0]),{"id","title","summary"})
        self.assertEqual(self.request("folders/revoke",{"folder_id":fid,"grant_id":gid},self.bob)[0],404)
        moved = self.push(tablet,{**member,"folderIDs":[]},first["revision"])
        self.assertEqual(self.ok("folders/read",{"grant_id":gid},self.bob)["notes"],[])
        restored = self.push(tablet,member,moved["revision"])
        self.assertEqual(len(self.ok("folders/read",{"grant_id":gid},self.bob)["notes"]),1)
        self.push(tablet,{**member,"deletedAt":821.0},restored["revision"])
        self.assertEqual(self.ok("folders/read",{"grant_id":gid},self.bob)["notes"],[])
        self.ok("folders/revoke",{"folder_id":fid,"grant_id":gid},tablet)
        self.assertEqual(self.request("folders/read",{"grant_id":gid},self.bob)[0],403)
        invitation = self.ok("folders/grant",{"folder_id":fid,"label":"Second review"},self.alice)
        self.ok("folders/join",{"code":invitation["code"]},self.bob)
        self.ok("folders/push",{"folder_id":fid,"folder":None,"base_revision":2},self.alice)
        self.assertEqual(self.ok("folders/inbox",token=self.bob)["folders"],[])
        self.assertEqual(self.request("folders/read",{"grant_id":invitation["id"]},self.bob)[0],403)

    def test_verified_account_link_rotation_signout_and_erasure(self):
        # This direct helper input stands for already-verified claims from the OIDC adapter.
        issuer = "https://accounts.example.test"
        self.push(self.bob,self.meeting("bob","Independent notebook"))
        self.push(self.alice,self.meeting("owned","Notebook to link"))
        self.ok("publish",{"meeting_id":"owned","title":"Share","published_summary":"Published","version":0},self.alice)
        url = self.ok("link",{"meeting_id":"owned"},self.alice)["url"]
        signed = collab.account_login(issuer,"subject-a","Alice",self.alice)
        token = signed["device_token"]
        self.assertIsNone(collab.account_info(self.alice))
        self.assertEqual(collab.account_subject(token),(issuer,"subject-a"))
        self.assertIsNone(collab.account_subject(self.bob))
        self.assertTrue(collab.account_info(token)["linked"])
        self.assertEqual(collab.account_info(token)["issuer"],issuer)
        self.assertEqual(signed["principal_id"],self.a["principal_id"])
        self.assertEqual(signed["device_id"],self.a["device_id"])
        self.assertEqual(self.ok("sync/latest",{"meeting_id":"owned"},token)["meeting"]["summary"],"Notebook to link")
        independent = collab.account_login(issuer,"subject-b","Another user",token)
        self.assertNotEqual(independent["principal_id"],signed["principal_id"])
        self.assertEqual(self.ok("sync/pull",{"since":0},independent["device_token"])["events"],[])
        again = collab.account_login(issuer,"subject-a","Alice renamed",self.bob)
        self.assertEqual(again["principal_id"],signed["principal_id"])
        self.assertEqual(collab.account_info(self.bob)["principal_id"],self.b["principal_id"])
        self.assertEqual(collab.account_info(again["device_token"])["name"],"Alice renamed")
        code = self.ok("pair/create",token=token)["code"]
        self.assertTrue(collab.account_sign_out(token))
        self.assertFalse(collab.account_sign_out(token))
        self.assertEqual(self.request("devices",token=token)[0],401)
        self.assertEqual(self.request("pair/redeem",{"code":code,"device_token":secrets.token_urlsafe(32)})[0],403)
        self.assertEqual(collab.account_erase(again["device_token"]),signed["principal_id"])
        self.assertEqual(self.use(url)[0],403)
        self.assertIsNone(collab.account_info(again["device_token"]))
        self.assertIsNone(collab.account_erase(again["device_token"]))
        self.assertEqual(self.ok("sync/latest",{"meeting_id":"bob"},self.bob)["meeting"]["summary"],"Independent notebook")
        fresh = collab.account_login(issuer,"subject-a","Alice")
        self.assertNotEqual(fresh["principal_id"],signed["principal_id"])
        self.assertEqual(self.ok("sync/pull",{"since":0},fresh["device_token"])["events"],[])

    def test_workspace_audience_requires_verified_managed_domain_and_current_device(self):
        issuer = "https://accounts.google.com"
        domain = "opennotes.example"
        env = {"OPENNOTES_WORKSPACE_DOMAIN":domain, "OPENNOTES_WORKSPACE_ISSUER":issuer}
        with patch.dict(os.environ,env):
            def login(subject,email=None,hd=None,claimed_issuer=issuer,bearer=None):
                return collab.account_login(claimed_issuer, subject, subject, bearer, verified_email=email, hosted_domain=hd)["device_token"]
            owner = login("owner","owner@"+domain,domain,bearer=self.alice)
            reader = login("reader","reader@"+domain,domain)
            no_hd = login("unmanaged","unmanaged@"+domain)
            outside = login("outsider","person@different.example","different.example")
            wrong_issuer = login("wrong","wrong@"+domain,domain,"https://untrusted.example")
            unverified = login("unverified",None,domain)
            paired_code = self.ok("pair/create",token=owner)["code"]
            paired = self.ok("pair/redeem",{"code":paired_code,"device_token":secrets.token_urlsafe(32)})["device_token"]
            self.assertTrue(self.ok("workspace/state",token=reader)["eligible"])
            for unauthorized in (self.bob,no_hd,outside,wrong_issuer,unverified,paired):
                self.assertFalse(self.ok("workspace/state",token=unauthorized)["eligible"])
                self.assertEqual(self.request("workspace/inbox",token=unauthorized)[0],403)
            self.ok("publish",{"meeting_id":"work","title":"Release","published_summary":"Workspace copy","version":0},owner)
            self.assertEqual(self.ok("workspace/inbox",token=reader)["notes"],[])
            self.assertEqual(self.request("workspace/publish",{"meeting_id":"work","enabled":True},paired)[0],403)
            self.ok("workspace/publish",{"meeting_id":"work","enabled":True},owner)
            index = self.ok("workspace/inbox",token=reader)
            self.assertEqual(index["domain"],domain)
            note = index["notes"][0]
            self.assertEqual(self.ok("workspace/read",{"edition_id":note["id"]},reader),
                             {"title":"Release","summary":"Workspace copy","role":"viewer"})
            self.assertEqual(self.request("workspace/read",{"edition_id":note["id"]},outside)[0],403)
            self.assertEqual(self.request("workspace/publish",{"meeting_id":"work","enabled":False},reader)[0],404)
            self.ok("workspace/publish",{"meeting_id":"work","enabled":False},owner)
            self.assertEqual(self.request("workspace/read",{"edition_id":note["id"]},reader)[0],403)
            with closing(sqlite3.connect(self.database)) as db, db:
                db.execute("UPDATE login_devices SET signed_at=0")
            self.assertEqual(self.request("workspace/inbox",token=reader)[0],403)
        for forbidden in ("gmail.com","googlemail.com"):
            with patch.dict(os.environ,{**env,"OPENNOTES_WORKSPACE_DOMAIN":forbidden}):
                self.assertFalse(self.ok("workspace/state",token=reader)["configured"])

    def test_folder_transcript_requires_explicit_grant_signed_in_device_and_current_membership(self):
        reader = collab.account_login("https://issuer.example","reader","Reader",self.bob)["device_token"]
        third = collab.account_login("https://issuer.example","other","Other")["device_token"]
        fid = "team"
        self.ok("folders/push",{"folder_id":fid,"base_revision":0,"folder":{"name":"Team","description":"","icon":"📁"}},self.alice)
        m = self.meeting("planning","Private internal copy",folderIDs=[fid],turns=[{"speaker":"Alex","text":"Granted transcript."}])
        rev = self.push(self.alice,m)["revision"]
        self.ok("publish",{"meeting_id":"planning","title":"Planning","published_summary":"Approved summary","version":0},self.alice)
        public = self.ok("link",{"meeting_id":"planning"},self.alice)["url"]
        self.assertNotIn("transcript",self.use(public)[1])
        basic = self.ok("folders/grant",{"folder_id":fid,"label":"Viewer"},self.alice)
        self.ok("folders/join",{"code":basic["code"]},reader)
        source = self.ok("folders/read",{"grant_id":basic["id"]},reader)["notes"][0]
        def read(grant,token):
            return self.request("folders/transcript",{"grant_id":grant["id"],"edition_id":source["id"]},token)
        self.assertEqual(read(basic,reader)[0],403)
        advanced = self.ok("folders/grant",{"folder_id":fid,"label":"Transcript reader","include_transcript":True},self.alice)
        anonymous = self.ok("identity")["device_token"]
        self.assertEqual(self.request("folders/join",{"code":advanced["code"]},anonymous)[0],403)
        self.ok("folders/join",{"code":advanced["code"]},reader)
        self.assertEqual(read(advanced,reader),(200,{"title":"Planning","transcript":"Alex: Granted transcript."}))
        self.assertEqual(read(advanced,third)[0],403)
        self.assertNotIn("transcript",self.ok("folders/read",{"grant_id":advanced["id"]},reader)["notes"][0])
        self.assertNotIn("transcript",self.use(public)[1])
        code = self.ok("pair/create",token=reader)["code"]
        paired = self.ok("pair/redeem",{"code":code,"device_token":secrets.token_urlsafe(32)})["device_token"]
        self.assertTrue(self.ok("folders/read",{"grant_id":advanced["id"]},paired)["transcript_needs_signin"])
        self.assertEqual(read(advanced,paired)[0],403)
        rev = self.push(self.alice,{**m,"folderIDs":[]},rev)["revision"]
        self.assertEqual(read(advanced,reader)[0],403)
        self.push(self.alice,m,rev)
        self.ok("folders/revoke",{"folder_id":fid,"grant_id":advanced["id"]},self.alice)
        self.assertEqual(read(advanced,reader)[0],403)

import json
import os
import re
import tempfile
import threading
import unittest
from http.client import HTTPConnection
from http.server import ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch
from urllib.parse import urlencode

from opennotes_server import collab
from opennotes_server.server import Handler


class PairedDesktopTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.enterContext(patch.object(collab, "DB_PATH", Path(tmp.name)/"desktop.sqlite"))
        self.enterContext(patch.dict(os.environ, {"OPENNOTES_PUBLIC_BASE_URL":"", "OPENNOTES_PROVIDER":"fixture"}))
        self.server = ThreadingHTTPServer(("127.0.0.1",0), Handler)
        thread = threading.Thread(target=self.server.serve_forever,daemon=True)
        thread.start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(thread.join)
        self.addCleanup(self.server.shutdown)
        self.origin = f"http://127.0.0.1:{self.server.server_port}"

    def exchange(self, path, *, data=None, headers=None):
        c = HTTPConnection("127.0.0.1",self.server.server_port,timeout=4)
        try:
            c.request("GET" if data is None else "POST",path,body=data,headers=headers or {})
            r = c.getresponse()
            return r.status, dict(r.getheaders()), r.read().decode()
        finally: c.close()

    def api(self, route, body, token=None):
        headers = {"Content-Type":"application/json"}
        if token: headers["Authorization"] = "Bearer "+token
        status,_,text=self.exchange("/v1/collab/"+route,data=json.dumps(body).encode(),headers=headers)
        self.assertEqual(status,200,text)
        return json.loads(text)

    def test_pair_browser_read_owned_meeting_search_and_disconnect(self):
        alice = self.api("identity",{"device_label":"Alice iPhone"})["device_token"]
        bob = self.api("identity",{"device_label":"Bob iPhone"})["device_token"]
        for token,key,title in [(alice,"alice-note","Garden rehearsal"),(bob,"bob-note","Other person's meeting")]:
            m={"id":key,"title":title,"summary":"## Logistics\nA short **summary**.","privateNotes":"owner-only notebook entry","turns":[{"id":"turn","speaker":"A","text":"The copper teapot code."}],"status":"ready","createdAt":765000000,"folderIDs":[]}
            self.api("sync/push",{"meeting":m,"meeting_id":key,"base_revision":0},token)
        code = self.api("pair/create",{},alice)["code"]
        _,headers,login = self.exchange("/desktop")
        cookie=headers["Set-Cookie"].split(";",1)[0]
        proof=re.search(r'name="csrf" value="([^"]+)',login)[1]
        form={"Cookie":cookie,"Origin":self.origin,"Content-Type":"application/x-www-form-urlencoded"}
        body=urlencode({"code":code,"csrf":proof})
        self.assertEqual(self.exchange("/desktop/pair",data=body,headers={**form,"Origin":"https://other.invalid"})[0],403)
        status,header,_=self.exchange("/desktop/pair",data=body,headers=form)
        self.assertEqual(status,303); newcookie=header["Set-Cookie"].split(";",1)[0]
        self.assertNotEqual(cookie,newcookie)
        self.assertIn("HttpOnly",header["Set-Cookie"])
        form["Cookie"]=newcookie
        status,_,index=self.exchange("/desktop?q=copper",headers={"Cookie":newcookie})
        self.assertEqual(status,200)
        self.assertIn("Garden rehearsal",index);self.assertNotIn("Other person",index)
        _,_,note=self.exchange("/desktop/note/alice-note",headers={"Cookie":newcookie})
        self.assertIn("owner-only notebook entry",note);self.assertIn("The copper teapot code.",note)
        self.assertEqual(self.exchange("/desktop/note/bob-note",headers={"Cookie":newcookie})[0],404)
        proof=re.search(r'name="csrf" value="([^"]+)',index)[1]
        self.assertEqual(self.exchange("/desktop/logout",data=urlencode({"csrf":proof}),headers=form)[0],303)
        _,_,disconnected=self.exchange("/desktop/note/alice-note",headers={"Cookie":newcookie})
        self.assertIn("One-time pairing code",disconnected);self.assertNotIn("copper teapot",disconnected)

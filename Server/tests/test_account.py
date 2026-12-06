"""Real OAuth/OIDC HTTP callback, key verification, ticket exchange, account lifecycle.

Provider HTTP runs only on a local ephemeral port. Logical HTTPS provider addresses are
mapped there by a test transport; credentials and keys are synthetic.
"""
from contextlib import closing
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import secrets
import sqlite3
import threading
import time
import unittest
from urllib.parse import parse_qs, urlencode, urlsplit
from unittest.mock import patch

from opennotes_server.account import AccountService, challenge
from test_gateway import HTTPHarness

try:
    import jwt
    from cryptography.hazmat.primitives.asymmetric import rsa
except ImportError:
    jwt = None

ISSUER = "https://id.example.invalid/tenant"
GATEWAY = "https://account.example.invalid"
ENROLL = "synthetic-operator-enrollment-001"


class AccountConfigTests(HTTPHarness, unittest.TestCase):
    def test_disabled_status_and_no_browser_access_to_native_exchange(self):
        with patch.dict(os.environ,{"OPENNOTES_OIDC_PROVIDERS":"[]"}):
            status, data = self.request("GET","/v1/account/status")
            self.assertEqual((status, data["configured"], data["providers"]), (200,False,[]))
            self.assertIn("not configured",data["message"])
            self.assertEqual(self.request("POST","/v1/account/start",{})[0],503)
            self.assertEqual(self.request("POST","/v1/account/exchange",{},{"Origin":GATEWAY})[0],403)


@unittest.skipUnless(jwt, "Install optional Server/requirements-account.txt to verify OIDC signatures.")
class AccountFlowTests(HTTPHarness, unittest.TestCase):
    def setUp(self):
        super().setUp()
        self.enterContext(patch.dict(os.environ, {"OPENNOTES_PUBLIC_BASE_URL":GATEWAY,
            "OPENNOTES_ENROLLMENT_TOKEN":ENROLL,"OPENNOTES_ACCOUNTS_DB":str(self.directory/"accounts.db"),
            "OPENNOTES_CALLS_DB":str(self.directory/"calls.db")}))
        case = self
        self.private = rsa.generate_private_key(public_exponent=65537,key_size=2048)
        self.jwk = json.loads(jwt.algorithms.RSAAlgorithm.to_jwk(self.private.public_key()))
        self.jwk.update(kid="provider-key",alg="RS256",use="sig")
        self.codes = {}
        self.tamper = None
        self.signed_claims = {}
        self.userinfo_claims = {}
        self.subject = "verified-subject-1"
        class Provider(BaseHTTPRequestHandler):
            def log_message(self,*args): pass
            def send(self,status,data):
                raw = json.dumps(data).encode()
                self.send_response(status)
                self.send_header("Content-Length",str(len(raw))); self.end_headers(); self.wfile.write(raw)
            def do_GET(self):
                path = urlsplit(self.path)
                if path.path.endswith("/.well-known/openid-configuration"):
                    self.send(200,{"issuer":ISSUER,**{k:ISSUER+"/"+v for k,v in [
                        ("authorization_endpoint","authorize"),("token_endpoint","token"),("userinfo_endpoint","userinfo"),("jwks_uri","keys")]}})
                elif path.path.endswith("/authorize"):
                    params = parse_qs(path.query)
                    if params["code_challenge_method"] != ["S256"] or params["redirect_uri"] != [GATEWAY+"/v1/account/callback"]:
                        return self.send(403,{})
                    code = secrets.token_urlsafe(32)
                    case.codes[code] = params
                    self.send_response(302)
                    self.send_header("Location", params["redirect_uri"][0]+"?"+urlencode({"code":code,"state":params["state"][0],"iss":ISSUER}))
                    self.send_header("Content-Length","0"); self.end_headers()
                elif path.path.endswith("/keys"):
                    self.send(200,{"keys":[case.jwk]})
                elif path.path.endswith("/userinfo") and self.headers.get("Authorization") == "Bearer synthetic-access-token":
                    self.send(200,{"sub":case.subject if case.tamper != "userinfo" else "different-subject","name":"QA User",**case.userinfo_claims})
                else: self.send(404,{})
            def do_POST(self):
                form = parse_qs(self.rfile.read(int(self.headers["Content-Length"])).decode())
                params = case.codes.pop(form.get("code",[""])[0],None)
                if not params or not self.path.endswith("/token") or form.get("client_secret") != ["provider-test-secret"]:
                    return self.send(403,{})
                if challenge(form["code_verifier"][0]) != params["code_challenge"][0] or form["redirect_uri"] != params["redirect_uri"]:
                    return self.send(400,{})
                now = int(time.time())
                claims = {"iss":ISSUER,"aud":"native-service","sub":case.subject,"iat":now,"exp":now+300,"nonce":params["nonce"][0]}
                claims.update(case.signed_claims)
                if case.tamper == "nonce": claims["nonce"] = "unrelated-request"
                if case.tamper == "audience": claims["aud"] = "different-client"
                if case.tamper == "expiration": claims["exp"] = now-300
                key = rsa.generate_private_key(public_exponent=65537,key_size=2048) if case.tamper == "signature" else case.private
                token = jwt.encode(claims,key,algorithm="RS256",headers={"kid":"provider-key"})
                self.send(200,{"token_type":"Bearer","id_token":token,"access_token":"synthetic-access-token"})
        self.idp = ThreadingHTTPServer(("127.0.0.1",0),Provider)
        thread = threading.Thread(target=self.idp.serve_forever,kwargs={"poll_interval":.02},daemon=True)
        thread.start()
        self.addCleanup(self.idp.server_close)
        self.addCleanup(thread.join,3)
        self.addCleanup(self.idp.shutdown)
        self.server.accounts = AccountService(GATEWAY,[{"id":"work","issuer":ISSUER,"client_id":"native-service","client_secret":"provider-test-secret"}],self.fetch)

    def fetch(self,url,fields=None,headers=None):
        self.assertTrue(url.startswith(ISSUER+"/"))
        local = http.client.HTTPConnection("127.0.0.1",self.idp.server_port,timeout=3)
        local.request("POST" if fields else "GET",urlsplit(url).path,urlencode(fields) if fields else None,headers or {})
        resp = local.getresponse()
        data = resp.read()
        local.close()
        self.assertEqual(resp.status,200)
        return json.loads(data)

    @staticmethod
    def get_redirect(port,path):
        cli = http.client.HTTPConnection("127.0.0.1",port,timeout=3)
        cli.request("GET",path,headers={"Sec-Fetch-Mode":"navigate"})
        reply = cli.getresponse(); status = reply.status; value = reply.getheader("Location"); reply.read(); cli.close()
        return status,value

    def start(self,native=None):
        verifier = secrets.token_urlsafe(32)
        headers = native or {"X-OpenNotes-Enrollment":ENROLL}
        status,body = self.request("POST","/v1/account/start",{"provider":"work","app_challenge":challenge(verifier)},headers)
        self.assertEqual(status,200,body)
        parsed = urlsplit(body["authorization_url"])
        status, callback = self.get_redirect(self.idp.server_port,parsed.path+"?"+parsed.query)
        self.assertEqual(status,302)
        return verifier,callback

    def callback(self,url):
        u = urlsplit(url)
        return self.get_redirect(self.server.server_port,u.path+"?"+u.query)

    def login(self,initial=None):
        verifier, redirect = self.start(initial)
        status,link = self.callback(redirect)
        self.assertEqual(status,302)
        self.assertTrue(link.startswith("opennotes://account/complete?ticket="))
        self.assertEqual(self.callback(redirect)[0],403)
        ticket = parse_qs(urlsplit(link).query)["ticket"][0]
        self.assertEqual(self.request("POST","/v1/account/exchange",{"app_verifier":secrets.token_urlsafe(32),"ticket":ticket},initial)[0],403)
        body = {"app_verifier":verifier,"ticket":ticket}
        status,session = self.request("POST","/v1/account/exchange",body,initial)
        self.assertEqual(status,200,session)
        self.assertEqual(self.request("POST","/v1/account/exchange",body,initial)[0],403)
        return session, {"Authorization":"Bearer "+session["device_token"]}

    def test_signed_sessions_map_stable_subject_and_erase_only_own_data(self):
        self.assertEqual(self.request("POST","/v1/account/start",{"provider":"work","app_challenge":challenge("a"*43)})[0],403)
        first, a = self.login()
        second, b = self.login()
        self.assertEqual(first["principal_id"],second["principal_id"])
        self.assertNotEqual(a,b)
        status,info = self.request("GET","/v1/account/status",headers=a)
        self.assertTrue(info["account"]["linked"])
        self.assertEqual(self.request("POST","/v1/account/signout",{},a)[0],200)
        self.assertEqual(self.request("POST","/v1/summary",{"transcript":"QA."},a)[0],401)
        self.assertEqual(self.request("POST","/v1/summary",{"transcript":"QA."},b)[0],200)
        stale_verifier,pending_redirect = self.start()
        status,stale_link = self.callback(pending_redirect)
        self.assertEqual(status,302)
        stale_ticket = parse_qs(urlsplit(stale_link).query)["ticket"][0]
        self.subject = "independent-subject"
        _,other = self.login()
        self.assertEqual(self.request("POST","/v1/summary",{"transcript":"Other QA."},other)[0],200)
        self.assertEqual(self.request("POST","/v1/account/delete",{"confirm":"no"},b)[0],422)
        self.assertEqual(self.request("POST","/v1/account/delete",{"confirm":"DELETE"},b)[0],200)
        self.assertEqual(self.request("POST","/v1/account/exchange",{"ticket":stale_ticket,"app_verifier":stale_verifier})[0],403)
        self.assertEqual(self.request("POST","/v1/summary",{"transcript":"QA."},b)[0],401)
        self.assertTrue(self.request("GET","/v1/account/status",headers=other)[1]["account"]["linked"])
        with closing(sqlite3.connect(self.directory/"receipts.db")) as db:
            self.assertEqual(db.execute("SELECT count(*) FROM receipts WHERE state='done'").fetchone()[0],1)

    def test_signature_nonce_audience_expiry_and_profile_subject_must_match(self):
        for tamper in ("signature","nonce","audience","expiration","userinfo"):
            with self.subTest(tamper=tamper):
                self.tamper = tamper
                verifier, redirect = self.start()
                self.assertEqual(self.callback(redirect)[0],403)

    def test_workspace_requires_provider_verified_email_and_signin_to_delete(self):
        with patch.dict(os.environ,{"OPENNOTES_WORKSPACE_DOMAIN":"school.example","OPENNOTES_WORKSPACE_ISSUER":ISSUER}):
            self.signed_claims = {"email":"test@school.example","email_verified":"true"}
            _,session = self.login()
            self.assertFalse(self.request("POST","/v1/collab/workspace/state",{},session)[1]["eligible"])
            self.signed_claims["email_verified"] = True
            _,session = self.login()
            self.assertTrue(self.request("POST","/v1/collab/workspace/state",{},session)[1]["eligible"])
            status,pair = self.request("POST","/v1/collab/pair/create",{},session)
            self.assertEqual(status,200)
            status,paired = self.request("POST","/v1/collab/pair/redeem",{"code":pair["code"],"device_token":secrets.token_urlsafe(48)})
            self.assertEqual(status,200,paired)
            paired_headers = {"Authorization":"Bearer "+paired["device_token"]}
            self.assertFalse(self.request("GET","/v1/account/status",headers=paired_headers)[1]["account"]["signed_in_on_device"])
            self.assertEqual(self.request("POST","/v1/account/delete",{"confirm":"DELETE"},paired_headers)[0],403)
            self.assertTrue(self.request("GET","/v1/account/status",headers=session)[1]["account"]["signed_in_on_device"])

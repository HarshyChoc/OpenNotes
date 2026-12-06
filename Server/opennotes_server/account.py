"""Authorization-code sign-in for a vetted native device, with independent browser and app PKCE bindings."""
import base64
from contextlib import closing
import hashlib
import hmac
import json
import os
import re
import secrets
import sqlite3
import time
import threading
import urllib.error
import urllib.parse
import urllib.request

from . import collab
from .provider import ProviderError
from .receipts import state_path


ACCOUNT_CHANGE_LOCK = threading.Lock()


def fail(code, message, status=400):
    raise ProviderError(code, message, status)


def hash_text(value):
    return hashlib.sha256(value.encode()).hexdigest()


def challenge(verifier):
    return base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()


def bearer(handler):
    return handler.headers.get("Authorization", "").removeprefix("Bearer ") if handler.headers.get("Authorization","").startswith("Bearer ") else ""


def https_url(url):
    if not isinstance(url, str) or len(url) > 1800 or any(c.isspace() for c in url):
        fail("oidc_config", "The identity provider requires fixed HTTPS endpoints.", 503)
    parts = urllib.parse.urlsplit(url)
    if parts.scheme != "https" or not parts.hostname or parts.username or parts.password or parts.fragment:
        fail("oidc_config", "The identity provider requires fixed HTTPS endpoints.", 503)
    return url


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def fetch_json(url, fields=None, headers=None):
    # All network locations come from operator configuration or trusted HTTPS discovery.
    req = urllib.request.Request(https_url(url), urllib.parse.urlencode(fields).encode() if fields else None,
                                 headers={"Accept":"application/json", **(headers or {})})
    try:
        with urllib.request.build_opener(_NoRedirect()).open(req, timeout=12) as resp:
            raw = resp.read(240_001)
        if len(raw) > 240_000:
            raise ValueError
        data = json.loads(raw)
        if not isinstance(data, dict):
            raise ValueError
        return data
    except (ValueError, OSError, urllib.error.URLError) as exc:
        raise ProviderError("oidc_provider_error", "The identity provider did not complete this sign-in.", 502) from exc


def verified_jwt(token, keys, issuer, client_id, nonce):
    try:
        import jwt
    except ImportError:
        fail("oidc_dependency", "Install the optional account gateway requirements.", 503)
    try:
        header = jwt.get_unverified_header(token)
        if header.get("alg") != "RS256" or not isinstance(header.get("kid"), str):
            raise ValueError
        candidates = [k for k in keys.get("keys", []) if k.get("kid") == header["kid"] and k.get("kty") == "RSA"
                      and k.get("use", "sig") == "sig" and k.get("alg","RS256") == "RS256"]
        if len(candidates) != 1:
            raise ValueError
        key = jwt.PyJWK.from_dict(candidates[0], algorithm="RS256").key
        claims = jwt.decode(token, key, algorithms=["RS256"], audience=client_id, issuer=issuer, leeway=30,
                            options={"require":["exp","iat","sub","aud","iss","nonce"]})
        if not isinstance(claims["sub"],str) or not 0 < len(claims["sub"]) <= 255:
            raise ValueError
        if not hmac.compare_digest(str(claims["nonce"]).encode(), nonce.encode()):
            raise ValueError
        if (isinstance(claims["aud"],list) and len(claims["aud"]) > 1 or "azp" in claims) and claims.get("azp") != client_id:
            raise ValueError
        return claims
    except (jwt.PyJWTError, TypeError, KeyError, ValueError) as exc:
        raise ProviderError("oidc_invalid_token","The identity provider's signed identity could not be verified.", 403) from exc


class AccountService:
    def __init__(self, origin="", providers=None, fetch=fetch_json):
        self.origin = origin.rstrip("/")
        self.fetch = fetch
        self.providers = {}
        self.reason = None
        if providers is None:
            try:
                providers = json.loads(os.environ.get("OPENNOTES_OIDC_PROVIDERS", "[]"))
            except ValueError:
                providers = None
        try:
            if not isinstance(providers,list) or len(providers) > 8:
                raise ValueError
            for entry in providers:
                pid = entry["id"]
                if not re.fullmatch("[a-z][a-z0-9_-]{0,31}",pid) or pid in self.providers:
                    raise ValueError
                issuer = https_url(entry["issuer"]).rstrip("/")
                if urllib.parse.urlsplit(issuer).query or not isinstance(entry["client_id"],str) or not entry["client_id"].strip():
                    raise ValueError
                if entry.get("token_auth","client_secret_post") not in ("client_secret_post","client_secret_basic","none"):
                    raise ValueError
                self.providers[pid] = {**entry, "issuer":issuer,"label":str(entry.get("label") or pid)[:64]}
            if self.providers:
                https_url(self.origin)
                import jwt
                from jwt.algorithms import RSAAlgorithm
                if not RSAAlgorithm:
                    raise ImportError
            else:
                self.reason = "The operator has not configured a sign-in provider."
        except ImportError:
            self.reason = "Install Server/requirements-account.txt to enable sign-in."
        except (TypeError, KeyError, ValueError, ProviderError):
            self.reason = "Check the HTTPS gateway origin and identity provider configuration."

    def _db(self):
        db = sqlite3.connect(state_path("OPENNOTES_ACCOUNTS_DB", "accounts.sqlite3"), timeout=12)
        db.row_factory = sqlite3.Row
        db.execute("""CREATE TABLE IF NOT EXISTS oidc_flows(
            state TEXT PRIMARY KEY, provider TEXT NOT NULL, app_challenge TEXT NOT NULL,
            initial_bearer_hash TEXT, nonce TEXT NOT NULL, verifier TEXT NOT NULL,
            expires INTEGER NOT NULL, ticket TEXT UNIQUE, subject TEXT, name TEXT, stage TEXT NOT NULL)""")
        db.execute("BEGIN IMMEDIATE")
        columns = {c[1] for c in db.execute("PRAGMA table_info(oidc_flows)")}
        if "verified_email" not in columns:
            db.execute("ALTER TABLE oidc_flows ADD COLUMN verified_email TEXT")
            db.execute("ALTER TABLE oidc_flows ADD COLUMN hosted_domain TEXT")
        if "started" not in columns:
            db.execute("ALTER TABLE oidc_flows ADD COLUMN started REAL NOT NULL DEFAULT 0")
        db.execute("CREATE TABLE IF NOT EXISTS oidc_recent_erasure(identity_hash TEXT PRIMARY KEY, erased REAL NOT NULL)")
        db.execute("DELETE FROM oidc_recent_erasure WHERE erased<?",(time.time()-610,))
        db.execute("DELETE FROM oidc_flows WHERE expires<=?",(time.time(),))
        db.commit()
        return db

    def discovery(self, provider):
        doc = self.fetch(provider["issuer"] + "/.well-known/openid-configuration")
        if doc.get("issuer") != provider["issuer"]:
            fail("oidc_config","Provider discovery returned a different issuer.",503)
        for field in ("authorization_endpoint","token_endpoint","userinfo_endpoint","jwks_uri"):
            https_url(doc.get(field))
        return doc

    def status(self, token):
        info = collab.account_info(token) if token else None
        if info:
            info["signed_in_on_device"] = collab.oidc_signed_device(token)
        return {"configured":self.reason is None, "message":self.reason,
                "providers":[{"id":p["id"],"label":p["label"]} for p in self.providers.values()] if not self.reason else [],
                "account":info}

    def start(self, data, token, enrollment):
        if self.reason:
            fail("oidc_disabled", self.reason, 503)
        expected = os.environ.get("OPENNOTES_ENROLLMENT_TOKEN","")
        if token:
            if not collab.account_info(token):
                fail("identity_required","The device credential is no longer valid.",401)
        elif len(expected) < 24 or not hmac.compare_digest(expected.encode(), enrollment.encode()):
            fail("enrollment_required","Enter the operator's enrollment credential first.",403)
        pid, app = data.get("provider"), data.get("app_challenge")
        if not isinstance(pid,str) or pid not in self.providers or not isinstance(app,str) or not re.fullmatch("[A-Za-z0-9_-]{43}",app):
            fail("invalid_login","Select a configured provider and provide an S256 challenge.")
        provider = self.providers[pid]
        doc = self.discovery(provider)
        state, nonce, verifier = (secrets.token_urlsafe(32) for _ in range(3))
        with closing(self._db()) as db, db:
            if db.execute("SELECT count(*) FROM oidc_flows").fetchone()[0] >= 1000:
                fail("busy","Too many sign-in sessions are open.",429)
            db.execute("""INSERT INTO oidc_flows(state,provider,app_challenge,initial_bearer_hash,nonce,verifier,expires,stage,started)
                          VALUES(?,?,?,?,?,?,?,'started',?)""",
                       (hash_text(state),pid,app,hash_text(token) if token else None,nonce,verifier,time.time()+600,time.time()))
        params = {"client_id":provider["client_id"],"response_type":"code","scope":"openid profile",
                  "redirect_uri":self.origin+"/v1/account/callback","state":state,"nonce":nonce,
                  "code_challenge":challenge(verifier),"code_challenge_method":"S256"}
        if self.workspace_enabled(provider):
            params["scope"] += " email"
        return {"authorization_url":doc["authorization_endpoint"]+("&" if "?" in doc["authorization_endpoint"] else "?")+urllib.parse.urlencode(params)}

    @staticmethod
    def workspace_enabled(provider):
        return (bool(os.environ.get("OPENNOTES_WORKSPACE_DOMAIN","").strip()) and
                os.environ.get("OPENNOTES_WORKSPACE_ISSUER","").strip().rstrip("/") == provider["issuer"])

    def callback(self, query):
        state, code = query.get("state",[""])[0], query.get("code",[""])[0]
        if not re.fullmatch("[A-Za-z0-9_-]{43}",state) or not code or len(code) > 5000 or "error" in query:
            fail("login_cancelled","Sign-in was canceled or expired.")
        with closing(self._db()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            row = db.execute("SELECT * FROM oidc_flows WHERE state=? AND stage='started'",(hash_text(state),)).fetchone()
            if not row:
                fail("invalid_login","Sign-in is invalid or expired.",403)
            db.execute("UPDATE oidc_flows SET stage='exchanging' WHERE state=?",(row["state"],))
        provider = self.providers[row["provider"]]
        if "iss" in query and query["iss"] != [provider["issuer"]]:
            fail("issuer_mismatch","The sign-in response came from another provider.",403)
        doc = self.discovery(provider)
        fields = {"grant_type":"authorization_code", "code":code, "redirect_uri":self.origin+"/v1/account/callback",
                  "client_id":provider["client_id"],"code_verifier":row["verifier"]}
        headers = {}
        secret = provider.get("client_secret")
        if secret:
            if provider.get("token_auth") == "client_secret_basic":
                creds = urllib.parse.quote_plus(provider["client_id"]) + ":" + urllib.parse.quote_plus(secret)
                headers["Authorization"] = "Basic " + base64.b64encode(creds.encode()).decode()
            else:
                fields["client_secret"] = secret
        tokens = self.fetch(doc["token_endpoint"], fields, headers)
        at, token = tokens.get("access_token"), tokens.get("id_token")
        if not isinstance(at,str) or not at or not isinstance(token,str) or tokens.get("token_type","").lower() != "bearer":
            fail("oidc_invalid_token","Provider did not confirm the account identity.",403)
        signed = verified_jwt(token,self.fetch(doc["jwks_uri"]),provider["issuer"],provider["client_id"],row["nonce"])
        subject = signed["sub"]
        claims = self.fetch(doc["userinfo_endpoint"],headers={"Authorization":"Bearer "+at})
        if claims.get("sub") != subject:
            fail("oidc_invalid_token","The provider returned a different profile identity.",403)
        email, hosted_domain = None, None
        if self.workspace_enabled(provider):
            verified = {c["email"].strip().lower() for c in (signed,claims)
                        if c.get("email_verified") is True and isinstance(c.get("email"),str) and 0 < len(c["email"]) <= 254}
            if len(verified) == 1:
                email = verified.pop()
            if provider["issuer"] == "https://accounts.google.com" and isinstance(signed.get("hd"),str):
                hosted_domain = signed["hd"].strip().lower()[:253]
        name = str(claims.get("name") or "OpenNotes user")[:100]
        ticket = secrets.token_urlsafe(32)
        with closing(self._db()) as db, db:
            self._check_erasure(db,provider["issuer"],subject,row["started"])
            updated = db.execute("UPDATE oidc_flows SET stage='ready',verifier='',nonce='',ticket=?,subject=?,name=?,verified_email=?,hosted_domain=?,expires=? WHERE state=? AND stage='exchanging'",
                                 (hash_text(ticket),subject,name,email,hosted_domain,time.time()+90,row["state"])).rowcount
            if not updated:
                fail("login_expired","Sign-in expired.",403)
        return "opennotes://account/complete?ticket="+ticket

    def exchange(self, data, token):
        ticket, verifier = data.get("ticket"), data.get("app_verifier")
        if not all(isinstance(v,str) and re.fullmatch("[A-Za-z0-9_-]{43}",v) for v in (ticket,verifier)):
            fail("invalid_login","Invalid sign-in ticket.")
        with closing(self._db()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            row = db.execute("SELECT * FROM oidc_flows WHERE ticket=? AND stage='ready'",(hash_text(ticket),)).fetchone()
            if not row or not hmac.compare_digest(challenge(verifier),row["app_challenge"]):
                fail("invalid_login","This sign-in belongs to another device session or has expired.",403)
            if row["initial_bearer_hash"] != (hash_text(token) if token else None) or (token and not collab.account_info(token)):
                fail("invalid_login","The original device session is required.",403)
            self._check_erasure(db,self.providers[row["provider"]]["issuer"],row["subject"],row["started"])
            # Commit consumption before minting a credential. A lost response requires starting a new sign-in.
            db.execute("DELETE FROM oidc_flows WHERE state=?",(row["state"],))
        return collab.account_login(self.providers[row["provider"]]["issuer"],row["subject"],row["name"],token or None,
                                    verified_email=row["verified_email"],hosted_domain=row["hosted_domain"])

    @staticmethod
    def _check_erasure(db, issuer, subject, started):
        identity = hash_text(json.dumps([issuer,subject]))
        if db.execute("SELECT 1 FROM oidc_recent_erasure WHERE identity_hash=? AND erased>=?",(identity,started)).fetchone():
            fail("login_expired","Start a new sign-in after the account change.",403)

    def forget_account(self, token, issuer, subject):
        with closing(self._db()) as db, db:
            identity = hash_text(json.dumps([issuer,subject]))
            db.execute("INSERT OR REPLACE INTO oidc_recent_erasure VALUES(?,?)",(identity,time.time()))
            pids = [p["id"] for p in self.providers.values() if p["issuer"] == issuer]
            for pid in pids:
                db.execute("DELETE FROM oidc_flows WHERE provider=? AND subject=?",(pid,subject))
            db.execute("DELETE FROM oidc_flows WHERE initial_bearer_hash=?",(hash_text(token),))


def handle_account(handler, route):
    service = getattr(handler.server,"accounts",None)
    if service is None:
        from .server import public_url
        origin = public_url()
        service = handler.server.accounts = AccountService(origin.geturl() if origin else "")
    token = bearer(handler)
    if handler.command == "GET":
        if route == "/v1/account/status":
            return handler.send_json(200,service.status(token))
        if route == "/v1/account/callback":
            if service.reason:
                fail("oidc_disabled",service.reason,503)
            location = service.callback(urllib.parse.parse_qs(urllib.parse.urlsplit(handler.path).query))
            handler.send_response(302)
            handler.send_header("Location",location)
            handler.send_header("Cache-Control","no-store")
            handler.send_header("Referrer-Policy","no-referrer")
            handler.send_header("Content-Length","0")
            handler.end_headers()
            return
    if handler.command == "POST":
        data = handler.json_body(12000)
        if route == "/v1/account/start":
            return handler.send_json(200,service.start(data,token,handler.headers.get("X-OpenNotes-Enrollment","")))
        if route == "/v1/account/exchange":
            if service.reason:
                fail("oidc_disabled",service.reason,503)
            with ACCOUNT_CHANGE_LOCK:
                result = service.exchange(data,token)
            return handler.send_json(200,result)
        if route == "/v1/account/signout":
            if not token or not collab.account_sign_out(token):
                fail("identity_required","This device has no active account session.",401)
            return handler.send_json(200,{"signed_out":True})
        if route == "/v1/account/delete":
            if data.get("confirm") != "DELETE":
                fail("confirmation_required","Confirm account deletion first.",422)
            with ACCOUNT_CHANGE_LOCK:
                info = collab.account_info(token) if token else None
                if not info or not info.get("linked"):
                    fail("identity_required","Sign in to the account before deleting it.",401)
                if not collab.oidc_signed_device(token):
                    fail("signed_device_required","Sign in with your identity provider on this device before deleting the account.",403)
                from .receipts import purge_receipts
                from .telephony import purge_calls
                owner = info["principal_id"]
                identity = collab.account_subject(token)
                if not identity:
                    fail("identity_required","The account identity could not be verified.",401)
                service.forget_account(token,*identity)
                purge_receipts(owner)
                purge_calls(owner)
                if not collab.account_erase(token):
                    fail("identity_required","The account session could not be verified.",401)
            return handler.send_json(200,{"deleted":True})
    fail("not_found","Account route not found.",404)

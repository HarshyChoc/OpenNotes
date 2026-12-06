"""Opt-in Twilio Verify and outbound call adapter.

This module never buys numbers. It is deliberately inert unless every Twilio
credential is configured. Callers must enforce authenticated client identity;
the service binds verification to that identity and requires a separate
recording/call consent at call time.
"""
from __future__ import annotations

from contextlib import closing
from .provider import secure_open
from .receipts import state_path
import base64
import json
import os
import re
import sqlite3
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass


class TelephonyError(Exception):
    def __init__(self, code: str, message: str, status: int = 400):
        super().__init__(message)
        self.code, self.status = code, status


@dataclass(frozen=True)
class TwilioConfig:
    account_sid: str
    auth_token: str
    verify_service_sid: str
    caller_id: str

    @classmethod
    def from_env(cls, env=os.environ):
        names = ("OPENNOTES_TWILIO_ACCOUNT_SID", "OPENNOTES_TWILIO_AUTH_TOKEN",
                 "OPENNOTES_TWILIO_VERIFY_SERVICE_SID", "OPENNOTES_TWILIO_CALLER_ID")
        values = [env.get(n, "").strip() for n in names]
        if not all(values):
            return None
        if not (re.fullmatch(r"AC[0-9a-fA-F]{32}", values[0]) and re.fullmatch(r"VA[0-9a-fA-F]{32}", values[2])
                and re.fullmatch(r"\+[1-9][0-9]{7,14}", values[3])):
            raise ValueError("Invalid Twilio account, service, or caller ID configuration.")
        return cls(*values)


class TwilioTelephony:
    """Small REST adapter. Recording is opt-in and the bridge notice is spoken."""
    def __init__(self, config: TwilioConfig, opener=secure_open, db_path=None):
        self.config, self.opener = config, opener
        self.db_path = str(db_path or state_path("OPENNOTES_CALLS_DB", "calls.sqlite3"))
        self._init_db()

    def _db(self):
        db = sqlite3.connect(self.db_path, timeout=10)
        db.row_factory = sqlite3.Row
        return db

    def _init_db(self):
        with closing(self._db()) as db, db:
            db.executescript("""
                CREATE TABLE IF NOT EXISTS call_challenges (
                    principal_id TEXT PRIMARY KEY, phone TEXT NOT NULL, verification_sid TEXT NOT NULL, created REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS call_verified_phones (
                    principal_id TEXT PRIMARY KEY, phone TEXT NOT NULL, verified_at REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS call_records (
                    call_sid TEXT PRIMARY KEY, principal_id TEXT NOT NULL, destination TEXT NOT NULL,
                    status TEXT NOT NULL, recording_sid TEXT, recording_duration REAL,
                    created REAL NOT NULL, updated REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS call_records_owner ON call_records(principal_id, created DESC);
            """)

    @property
    def configured(self):
        return bool(self.config)

    def status(self, client_id):
        with closing(self._db()) as db:
            row = db.execute("SELECT phone FROM call_verified_phones WHERE principal_id=?", (client_id,)).fetchone()
        return {"configured": self.configured, "verified_phone": row["phone"] if row else None,
                "service_number": self.config.caller_id}

    @classmethod
    def from_env(cls, env=os.environ, opener=secure_open, db_path=None):
        config = TwilioConfig.from_env(env)
        return cls(config, opener, db_path) if config else None

    def _post(self, url, fields):
        auth = base64.b64encode(f"{self.config.account_sid}:{self.config.auth_token}".encode()).decode()
        req = urllib.request.Request(url, urllib.parse.urlencode(fields).encode(), {
            "Authorization": "Basic " + auth, "Content-Type": "application/x-www-form-urlencoded"})
        try:
            with self.opener(req, timeout=20) as response:
                raw = response.read(1_000_001)
                if len(raw) > 1_000_000:
                    raise TelephonyError("provider_protocol", "Telephony provider returned oversized data.", 502)
                data = json.loads(raw)
                if not isinstance(data, dict):
                    raise TelephonyError("provider_protocol", "Telephony provider returned invalid data.", 502)
                return data
        except urllib.error.HTTPError as exc:
            # Do not echo provider response: it may contain phone numbers or credentials.
            raise TelephonyError("telephony_provider_error", f"Telephony provider returned HTTP {exc.code}", 502) from exc
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            raise TelephonyError("telephony_unavailable", "Telephony provider is unavailable", 502) from exc

    def _get_json(self, url):
        auth = base64.b64encode(f"{self.config.account_sid}:{self.config.auth_token}".encode()).decode()
        req = urllib.request.Request(url, headers={"Authorization": "Basic " + auth})
        try:
            with self.opener(req, timeout=30) as response:
                raw = response.read(1_000_001)
                if len(raw) > 1_000_000:
                    raise TelephonyError("provider_protocol", "Telephony provider returned oversized data.", 502)
                data = json.loads(raw)
                if not isinstance(data, dict):
                    raise TelephonyError("provider_protocol", "Telephony provider returned invalid data.", 502)
                return data
        except urllib.error.HTTPError as exc:
            raise TelephonyError("telephony_provider_error", f"Telephony provider returned HTTP {exc.code}", 502) from exc
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            raise TelephonyError("telephony_unavailable", "Telephony provider is unavailable", 502) from exc

    @staticmethod
    def _phone(value):
        value = str(value or "").strip()
        if not re.fullmatch(r"\+[1-9][0-9]{7,14}", value):
            raise TelephonyError("invalid_phone", "Enter a phone number in international E.164 format")
        return value

    def start_verification(self, client_id, phone):
        if not client_id: raise TelephonyError("unauthorized", "Authentication is required", 401)
        phone = self._phone(phone)
        url = f"https://verify.twilio.com/v2/Services/{self.config.verify_service_sid}/Verifications"
        result = self._post(url, {"To": phone, "Channel": "sms"})
        sid = result.get("sid", "")
        if not re.fullmatch(r"VE[0-9a-fA-F]{32}", sid) or result.get("status") != "pending":
            raise TelephonyError("verification_unconfirmed", "Provider did not confirm the verification.", 502)
        with closing(self._db()) as db, db:
            db.execute("INSERT OR REPLACE INTO call_challenges VALUES(?,?,?,?)", (client_id, phone, sid, time.time()))
        return {"status": "pending"}

    def check_verification(self, client_id, phone, code):
        if not client_id: raise TelephonyError("unauthorized", "Authentication is required", 401)
        phone, code = self._phone(phone), str(code or "").strip()
        if not re.fullmatch(r"[0-9]{4,10}", code):
            raise TelephonyError("invalid_code", "Enter the verification code")
        url = f"https://verify.twilio.com/v2/Services/{self.config.verify_service_sid}/VerificationCheck"
        with closing(self._db()) as db:
            challenge = db.execute("SELECT verification_sid FROM call_challenges WHERE principal_id=? AND phone=? AND created>?",
                                   (client_id, phone, time.time()-600)).fetchone()
        if not challenge:
            raise TelephonyError("verification_required", "Request a code for this phone first.", 403)
        result = self._post(url, {"VerificationSid": challenge[0], "Code": code})
        verified = result.get("status") == "approved"
        if verified:
            with closing(self._db()) as db, db:
                deleted = db.execute("DELETE FROM call_challenges WHERE principal_id=? AND verification_sid=?", (client_id, challenge[0])).rowcount
                if not deleted:
                    raise TelephonyError("challenge_changed", "Request a new verification code.", 409)
                db.execute("INSERT INTO call_verified_phones VALUES(?,?,?) ON CONFLICT(principal_id) DO UPDATE SET phone=excluded.phone,verified_at=excluded.verified_at",
                           (client_id, phone, time.time()))
        return {"verified": verified}

    def start_call(self, client_id, destination, *, call_consent, recording_consent):
        if not client_id: raise TelephonyError("unauthorized", "Authentication is required", 401)
        if not call_consent or not recording_consent:
            raise TelephonyError("consent_required", "Confirm call and recording consent before continuing", 403)
        with closing(self._db()) as db, db:
            row = db.execute("SELECT phone FROM call_verified_phones WHERE principal_id=?", (client_id,)).fetchone()
        caller = row["phone"] if row else None
        if not caller: raise TelephonyError("verification_required", "Verify your own phone number first", 403)
        destination = self._phone(destination)
        if destination == caller: raise TelephonyError("invalid_destination", "Choose a different call destination")
        # Verify SMS proves possession. Twilio separately controls which numbers may be presented as caller ID.
        presented = self.config.caller_id
        if caller != presented:
            verified = self._get_json(self._account_url("OutgoingCallerIds.json") + "?" + urllib.parse.urlencode({"PhoneNumber": caller}))
            if any(r.get("phone_number") == caller for r in verified.get("outgoing_caller_ids", [])):
                presented = caller
        twiml = ('<Response><Say>Connecting your recorded OpenNotes call.</Say>'
                 f'<Dial callerId="{presented}" record="record-from-answer-dual" timeLimit="7200">'
                 f'<Number>{destination}</Number></Dial></Response>')
        result = self._post(self._account_url("Calls.json"), {
            "To": caller, "From": self.config.caller_id, "Twiml": twiml, "Timeout": "30"})
        sid = result.get("sid")
        if not sid: raise TelephonyError("telephony_provider_error", "Provider did not confirm the call", 502)
        if not re.fullmatch(r"CA[0-9a-fA-F]{32}", sid):
            raise TelephonyError("telephony_provider_error", "Provider returned an invalid call identifier", 502)
        created = time.time()
        with closing(self._db()) as db, db:
            db.execute("INSERT INTO call_records(call_sid,principal_id,destination,status,created,updated) VALUES(?,?,?,?,?,?)",
                       (sid, client_id, destination, result.get("status", "queued"), created, created))
        return {"status": result.get("status", "queued"), "call_id": sid}

    def _account_url(self, resource):
        return f"https://api.twilio.com/2010-04-01/Accounts/{self.config.account_sid}/{resource}"

    def list_calls(self, client_id):
        """Refresh only this principal's call state from provider, never trusting a client SID."""
        with closing(self._db()) as db, db:
            calls = db.execute("SELECT * FROM call_records WHERE principal_id=? ORDER BY created DESC LIMIT 50", (client_id,)).fetchall()
        results = []
        refresh_budget = 4
        for call in calls:
            sid = call["call_sid"]
            state = call["status"] if call["status"] in ("ready", "failed") else "pending"
            duration = call["recording_duration"]
            if state == "pending" and refresh_budget and (time.time() - call["updated"] > 4 or call["created"] == call["updated"]):
                refresh_budget -= 1
                try:
                    info = self._get_json(self._account_url(f"Calls/{sid}.json"))
                    recording = None
                    if info.get("status") == "completed":
                        recs = self._get_json(self._account_url(f"Calls/{sid}/Recordings.json")).get("recordings", [])
                        recording = next((r for r in recs if r.get("status") == "completed" and r.get("call_sid") == sid
                                          and re.fullmatch(r"RE[0-9a-fA-F]{32}", str(r.get("sid", "")))), None)
                    if recording:
                        state, duration = "ready", float(recording.get("duration") or 0)
                    elif info.get("status") in ("failed", "busy", "no-answer", "canceled") or (
                            info.get("status") == "completed" and time.time() - call["created"] > 86400):
                        state = "failed"
                    with closing(self._db()) as db, db:
                        db.execute("UPDATE call_records SET status=?,recording_sid=?,recording_duration=?,updated=? WHERE call_sid=? AND principal_id=? AND recording_sid IS NULL",
                                   (state, recording["sid"] if recording else None, duration, time.time(), sid, client_id))
                except TelephonyError:
                    pass
            results.append({"call_id": sid, "status": state, "started_at": call["created"],
                            "duration": duration, "title": "Call to " + call["destination"]})
        return results

    def fetch_recording(self, client_id, call_sid, max_bytes=80 * 1024 * 1024):
        """Fetch audio only after a per-principal ownership lookup and recording refresh."""
        if not re.fullmatch(r"CA[0-9a-fA-F]{32}", str(call_sid or "")):
            raise TelephonyError("recording_not_found", "Recording not found", 404)
        with closing(self._db()) as db, db:
            row = db.execute("SELECT recording_sid FROM call_records WHERE call_sid=? AND principal_id=?", (call_sid, client_id)).fetchone()
        if not row:
            raise TelephonyError("recording_not_found", "Recording not found", 404)
        if not row["recording_sid"]:
            self.list_calls(client_id)
            with closing(self._db()) as db, db:
                row = db.execute("SELECT recording_sid FROM call_records WHERE call_sid=? AND principal_id=?", (call_sid, client_id)).fetchone()
        if not row or not row["recording_sid"]:
            raise TelephonyError("recording_not_ready", "Call recording is not ready yet", 409)
        recording_sid = row["recording_sid"]
        if not re.fullmatch(r"RE[0-9a-fA-F]{32}", recording_sid):
            raise TelephonyError("recording_not_found", "Recording not found", 404)
        url = f"https://api.twilio.com/2010-04-01/Accounts/{self.config.account_sid}/Recordings/{recording_sid}.mp3?RequestedChannels=2"
        auth = base64.b64encode(f"{self.config.account_sid}:{self.config.auth_token}".encode()).decode()
        req = urllib.request.Request(url, headers={"Authorization": "Basic " + auth})
        try:
            with self.opener(req, timeout=60) as response:
                data = response.read(max_bytes + 1)
                if len(data) > max_bytes:
                    raise TelephonyError("recording_too_large", "Recording exceeds the import size limit", 413)
                if not data or not (response.headers.get("Content-Type", "").startswith("audio/") or data[:3] == b"ID3"):
                    raise TelephonyError("recording_unavailable", "Provider did not return audio", 502)
                mime = response.headers.get("Content-Type", "").partition(";")[0].strip().lower()
                return data, "audio/mp4" if mime == "audio/mp4" else "audio/mpeg"
        except urllib.error.HTTPError as exc:
            if exc.code in (404, 409): raise TelephonyError("recording_not_ready", "Call recording is not ready yet", 409) from exc
            raise TelephonyError("telephony_provider_error", f"Telephony provider returned HTTP {exc.code}", 502) from exc
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            raise TelephonyError("telephony_unavailable", "Telephony provider is unavailable", 502) from exc

def purge_calls(owner):
    """Erase local call and verification records even when the operator has disabled Twilio."""
    from pathlib import Path
    path = Path(os.environ.get("OPENNOTES_CALLS_DB", Path.home()/".local/share/opennotes/calls.sqlite3"))
    if path.is_file():
        with closing(sqlite3.connect(path,timeout=12)) as db, db:
            tables = {row[0] for row in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
            for table in ("call_challenges","call_verified_phones","call_records"):
                if table in tables:
                    db.execute(f"DELETE FROM {table} WHERE principal_id=?",(owner,))

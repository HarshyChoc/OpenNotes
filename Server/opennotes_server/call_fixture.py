"""Explicitly offline carrier for simulator QA; all requests terminate in memory."""
from contextlib import closing
import hashlib
import io
import json
from pathlib import Path
import re
import time
from urllib.parse import parse_qs, urlsplit
import uuid

from .telephony import TelephonyError, TwilioConfig, TwilioTelephony


class _Response(io.BytesIO):
    def __init__(self, data, content_type):
        super().__init__(data)
        self.headers = {"Content-Type": content_type}


class CompletedCallFixture(TwilioTelephony):
    phone = "+12025550100"
    destination = "+12025550101"

    def __init__(self, db_path):
        path = Path(__file__).resolve().parents[2] / "OpenNotes/Resources/QA-Speech.m4a"
        self.audio = path.read_bytes()
        super().__init__(TwilioConfig("AC"+"0"*32, "offline", "VA"+"0"*32, "+12025550102"),
                         opener=self._respond, db_path=db_path)

    def status(self, client_id):
        sid = "CA" + hashlib.sha256(client_id.encode()).hexdigest()[:32]
        now = time.time()
        with closing(self._db()) as db, db:
            db.execute("INSERT OR IGNORE INTO call_verified_phones VALUES(?,?,?)",(client_id,self.phone,now))
            db.execute("""INSERT OR IGNORE INTO call_records(call_sid,principal_id,destination,status,created,updated)
                          VALUES(?,?,?,'queued',?,?)""",(sid,client_id,self.destination,now,now))
        return {**super().status(client_id), "fixture": True}

    def _respond(self, request, timeout):
        path = urlsplit(request.full_url).path
        if path.endswith("/Verifications"):
            data = {"sid":"VE"+uuid.uuid4().hex, "status":"pending"}
        elif path.endswith("/VerificationCheck"):
            approved = parse_qs(request.data.decode()).get("Code") == ["123456"]
            data = {"status":"approved" if approved else "pending"}
        elif path.endswith("/OutgoingCallerIds.json"):
            data = {"outgoing_caller_ids":[{"phone_number":self.phone}]}
        elif path.endswith("/Calls.json"):
            data = {"sid":"CA"+uuid.uuid4().hex, "status":"queued"}
        elif re.search(r"/Calls/CA[0-9a-f]{32}\.json$",path):
            data = {"status":"completed"}
        elif match := re.search(r"/Calls/(CA([0-9a-f]{32}))/Recordings\.json$",path):
            data = {"recordings":[{"sid":"RE"+match[2],"call_sid":match[1],"status":"completed","duration":"5"}]}
        elif re.search(r"/Recordings/RE[0-9a-f]{32}\.mp3$",path):
            return _Response(self.audio, "audio/mp4")
        else:
            raise TelephonyError("fixture_only", "Unsupported synthetic carrier operation.", 400)
        return _Response(json.dumps(data).encode(), "application/json")

"""Exercise public HTTP routes with isolated on-disk state and controlled provider transport."""
import base64
from email.parser import BytesParser
from email.policy import default
import http.client
from http.server import ThreadingHTTPServer
import io
import json
import os
from pathlib import Path
import tempfile
import threading
import unittest
from unittest.mock import patch

from opennotes_server import collab
from opennotes_server.provider import DIARIZE_MODEL, MINI_MODEL, TEXT_MODEL, OpenAIProvider
from opennotes_server.server import Handler


class HTTPHarness:
    def setUp(self):
        directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.directory = directory
        self.enterContext(patch.dict(os.environ, {
            "OPENNOTES_PROVIDER": "fixture", "OPENAI_API_KEY": "synthetic-key",
            "OPENNOTES_PUBLIC_BASE_URL": "", "OPENNOTES_RECEIPTS_DB": str(directory / "receipts.db"),
            "OPENNOTES_TRANSCRIPTION_MODEL": MINI_MODEL, "OPENNOTES_TEXT_MODEL": TEXT_MODEL}))
        self.enterContext(patch.object(collab, "DB_PATH", directory / "collab.db"))
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": .02}, daemon=True)
        thread.start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(thread.join, 3)
        self.addCleanup(self.server.shutdown)

    def request(self, method, path, body=None, headers=None):
        conn = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=6)
        data = body if isinstance(body, bytes) else (json.dumps(body).encode() if body is not None else None)
        conn.request(method, path, data, {"Content-Type": "application/json", **(headers or {})})
        response = conn.getresponse()
        raw = response.read()
        conn.close()
        return response.status, json.loads(raw) if response.headers.get_content_type() == "application/json" else raw

    def register(self, extra=None):
        status, reply = self.request("POST", "/v1/collab/identity", {"device_label": "Test phone"}, extra)
        self.assertIn(status, (200, 201), reply)
        return {"Authorization": "Bearer " + reply["device_token"]}

    def transcribe(self, model, boundary, key=None, language="", blob=b"synthetic audio", duration="3.5", offset="17.5"):
        parts = [f'--{boundary}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode()
                 for k,v in [("model", model), ("duration_seconds", duration), ("offset_seconds", offset), ("language", language)]]
        parts.append(f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="clip.m4a"\r\nContent-Type: audio/mp4\r\n\r\n'.encode())
        parts.extend([blob, f'\r\n--{boundary}--\r\n'.encode()])
        return self.request("POST", "/v1/transcribe", b"".join(parts), {"Content-Type": "multipart/form-data; boundary="+boundary,
                            **({"Idempotency-Key": key} if key else {})})


def message(text):
    return {"status": "completed", "output": [{"type": "message", "content": [{"type": "output_text", "text": text}]}]}


class GatewayHTTPTests(HTTPHarness, unittest.TestCase):
    def wire(self, callback):
        self.sent = []
        def opener(request, timeout):
            self.sent.append(request)
            return io.BytesIO(json.dumps(callback(request)).encode())
        p = OpenAIProvider("synthetic-key", opener=opener)
        self.enterContext(patch("opennotes_server.server.get_provider", return_value=p))

    def test_status_and_host_boundary(self):
        status, data = self.request("GET", "/v1/status")
        self.assertEqual((status, data["agent_model"], data["transcription_model"]), (200, TEXT_MODEL, MINI_MODEL))
        self.assertNotIn("synthetic-key", json.dumps(data))
        for headers in ({"Host":"unrecognized.example"}, {"Origin":"null"}, {"Sec-Fetch-Site":"same-origin"}, {"X-Forwarded-For":"203.0.113.10"}):
            status, _ = self.request("POST", "/v1/summary", {"transcript":"sample"}, headers)
            self.assertEqual(status, 403)
        with patch.dict(os.environ, {"OPENNOTES_TEXT_MODEL":"other-model"}):
            self.assertEqual(self.request("GET","/v1/status")[0], 503)

    def test_hosted_enrollment_and_bearer(self):
        with patch.dict(os.environ, {"OPENNOTES_PUBLIC_BASE_URL":"https://notes.example", "OPENNOTES_ENROLLMENT_TOKEN":"test-operator-credential-at-least-24"}):
            host = {"Host":"notes.example"}
            self.assertEqual(self.request("POST","/v1/collab/identity", {}, host)[0], 403)
            self.assertEqual(self.request("POST","/v1/summary", {"transcript":"sample"}, host)[0], 401)
            token = self.register({**host, "X-OpenNotes-Enrollment":"test-operator-credential-at-least-24"})
            self.assertEqual(self.request("POST","/v1/summary", {"transcript":"sample"}, {**host, **token})[0], 200)

    def test_adapter_encodes_audio_formats_and_replays_completed_receipt(self):
        def reply(req):
            msg = BytesParser(policy=default).parsebytes(b"Content-Type: "+ req.get_header("Content-type").encode() + b"\r\n\r\n" + req.data)
            parts = {p.get_param("name",header="content-disposition"):p.get_payload(decode=True) for p in msg.iter_parts()}
            self.assertEqual(parts["file"], b"synthetic audio")
            if parts["model"].decode() == MINI_MODEL:
                self.assertEqual(parts["response_format"], b"json")
                self.assertNotIn("chunking_strategy", parts)
                return {"text":"Hello"}
            self.assertEqual((parts["response_format"],parts["chunking_strategy"]), (b"diarized_json",b"auto"))
            return {"text":"Hello", "segments":[{"start":0.5,"end":2,"speaker":"A","text":"Hello"}]}
        self.wire(reply)
        for model, start, end, speaker in ((MINI_MODEL,17.5,21,None),(DIARIZE_MODEL,18,19.5,"A")):
            key = base64.b64encode(model.encode()).decode()
            expected = {"text":"Hello","segments":[{"start":start,"end":end,"speaker_id":speaker,"text":"Hello"}]}
            self.assertEqual(self.transcribe(model, "initial", key), (200,expected))
            self.assertEqual(self.transcribe(model, "new-boundary", key), (200,expected))
        self.assertEqual(len(self.sent), 2)

    def test_provider_timeout_retries_do_not_duplicate(self):
        def timeout(_): raise TimeoutError
        self.wire(timeout)
        self.assertEqual(self.transcribe(MINI_MODEL, "first")[0], 504)
        self.assertEqual(self.transcribe(MINI_MODEL, "retry")[0], 504)
        self.assertEqual(len(self.sent),1)

    def test_public_summary_excludes_private_and_raw_layers(self):
        def reply(req):
            wire = json.loads(req.data)
            self.assertNotIn("secret reminder", json.dumps(wire))
            self.assertEqual((wire["model"],wire["store"]), (TEXT_MODEL, False))
            self.assertIn("agreed on Monday",wire["input"][0]["content"])
            detail = json.loads(wire["input"][0]["content"])
            self.assertEqual(detail["topic_hints"],["Monday"])
            self.assertEqual(detail["optional_profile"],{"role":"Researcher"})
            return message("## Next steps\n\nMeet on Monday.")
        self.wire(reply)
        status, body = self.request("POST","/v1/summary",{"transcript":"We agreed on Monday after the call.","private_notes":"# Monday\nsecret reminder","profile":{"role":"Researcher"}})
        self.assertEqual((status,body),(200,{"markdown":"## Next steps\n\nMeet on Monday."}))

    def test_desktop_summary_template_is_validated_and_forwarded(self):
        def reply(req):
            wire = json.loads(req.data)
            self.assertIn("progress, plans and blockers", wire["instructions"])
            self.assertEqual(wire["model"], TEXT_MODEL)
            return message("## Standup\n\nDiscussed the launch.")
        self.wire(reply)
        data = {"transcript": "We discussed the launch.", "template": "standup"}
        status, body = self.request("POST", "/v1/summary", data)
        self.assertEqual(status, 200)
        self.assertIn("Standup", body["markdown"])
        data["template"] = "unknown-template"
        self.assertEqual(self.request("POST", "/v1/summary", data)[0], 400)
        self.assertEqual(len(self.sent), 1)

    def test_two_tool_rounds_retain_evidence_and_exact_ids(self):
        turns = [{"id":str(i),"text":"Routine status."} for i in range(61)]
        turns[-2]["text"] = "The codeword is alfalfa."
        turns[-1]["text"] = "Alfalfa ships on Tuesday."
        def reply(req):
            wire = json.loads(req.data)
            outs = [item for item in wire["input"] if item.get("type") == "function_call_output"]
            if len(outs) == 2:
                self.assertEqual([o["call_id"] for o in outs], ["request0","request1"])
                self.assertIn("Alfalfa ships", outs[-1]["output"])
                return message("It ships on Tuesday. [note:actual-note turn:60]")
            i = len(outs)
            return {"output":[{"type":"function_call","name":"search_local_notes","call_id":"request"+str(i),
                               "arguments":json.dumps({"query":"codeword" if i == 0 else "alfalfa ships"})}]}
        self.wire(reply)
        status, answer = self.request("POST","/v1/chat",{"question":"When does the codeword ship?","notes":[{"id":"actual-note","turns":turns}]})
        self.assertEqual(status,200,answer)
        self.assertEqual(len(self.sent),3)
        self.assertEqual(answer["citations"],[{"note_id":"actual-note","turn_id":"60","quote":"Alfalfa ships on Tuesday."}])

    def test_unknown_or_uncited_evidence_does_not_reach_client(self):
        self.wire(lambda _:message("Unsupported claim. [note:something turn:wrong]"))
        status, reply = self.request("POST","/v1/chat",{"question":"What?","notes":[{"id":"n","turns":[{"id":"t","text":"Hi"}]}]})
        self.assertEqual(status,200)
        self.assertEqual(reply["citations"],[])
        self.assertNotIn("Unsupported claim",reply["answer"])
        self.assertEqual(self.request("POST","/v1/chat",{"question":"What?","notes":[]})[0],400)

    def test_fixture_accepts_photo_only_and_input_is_bounded(self):
        data = {"question":"What is shown?","history":[{"role":"user","text":"Look at the photo."}],
                "images":[base64.b64encode(b"\xff\xd8\xffsynthetic").decode()]}
        self.assertEqual(self.request("POST","/v1/chat",data)[0],200)
        self.assertEqual(self.request("POST","/v1/chat",{**data,"images":["bad"]})[0],400)

    def test_proposals_validate_targets_and_return_preview_only(self):
        proposal = {"kind":"add_to_folder","note_id":"note-3","folder_id":"folder-4","text":""}
        def reply(req):
            data = json.loads(req.data)
            self.assertEqual(data["text"]["format"]["type"],"json_schema")
            self.assertTrue(data["text"]["format"]["strict"])
            self.assertEqual(data["model"],TEXT_MODEL)
            return message(json.dumps(proposal))
        self.wire(reply)
        data = {"instruction":"File the meeting under Work","notes":[{"id":"note-3","title":"Meeting"}],
                "folders":[{"id":"folder-4","name":"Work"}]}
        self.assertEqual(self.request("POST","/v1/actions",data),(200,{"action":dict(proposal)}))
        proposal["folder_id"] = "absent-folder"
        self.assertEqual(self.request("POST","/v1/actions",{**data,"instruction":"File this note now"})[0],422)
        # An unsupported instruction is rejected even with syntactically valid schema.
        proposal.update(kind="unsupported", folder_id=None, note_id=None)
        self.assertEqual(self.request("POST","/v1/actions",{**data,"instruction":"Delete everything"})[0],422)

    def test_fixture_proposal_for_actual_selected_note(self):
        status, data = self.request("POST","/v1/actions",{"instruction":"Rename this note to Planning",
                                "notes":[{"id":"uuid-123","title":"Meeting"}],"folders":[]})
        self.assertEqual((status,data), (200,{"action":{"kind":"rename_note","note_id":"uuid-123","folder_id":None,"text":"Planning"}}))

    def test_false_quote_with_valid_turn_rejected(self):
        self.wire(lambda _:message('She said "I promise a Friday release" [note:n turn:t].'))
        status, result = self.request("POST","/v1/chat",{"question":"What was said?","notes":[{"id":"n","turns":[{"id":"t","text":"We have not selected a release date."}]}]})
        self.assertEqual(status,200)
        self.assertEqual(result["citations"],[])
        self.assertNotIn("Friday release",result["answer"])

    def test_private_only_chat_fixture_has_real_note_source(self):
        status, result = self.request("POST","/v1/chat",{"question":"What is my reminder?","notes":[{"id":"real-id","private_notes":"Bring the samples."}]})
        self.assertEqual(status,200)
        self.assertEqual(result["citations"],[{"note_id":"real-id","turn_id":None,"quote":"Bring the samples."}])

    def test_definitive_rate_rejection_can_retry_manually(self):
        from urllib.error import HTTPError
        attempts = []
        def reply(req):
            attempts.append(req)
            if len(attempts) == 1:
                raise HTTPError(req.full_url,429,"rate limit",{},io.BytesIO(b"{}"))
            return {"text":"Recovered"}
        self.wire(reply)
        self.assertEqual(self.transcribe(MINI_MODEL, "one", "stable-key")[0],429)
        self.assertEqual(self.transcribe(MINI_MODEL, "two", "stable-key")[1]["text"],"Recovered")
        self.assertEqual(self.transcribe(MINI_MODEL, "three", "stable-key")[1]["text"],"Recovered")
        self.assertEqual(len(attempts),2)

    def test_explicit_dictation_cleanup_review_and_transcription_language(self):
        captured = []
        def reply(req):
            if req.full_url.endswith("audio/transcriptions"):
                self.assertIn(b'name="language"\r\n\r\nfr\r\n',req.data)
                return {"text":"Bonjour"}
            wire = json.loads(req.data)
            self.assertEqual(wire["model"],TEXT_MODEL)
            captured.append(json.loads(wire["input"][0]["content"]))
            return message("Private generated output")
        self.wire(reply)
        clean = {"text":"Please bring the sample", "style":"professional","language":"en","dictionary":["OpenNotes"]}
        self.assertEqual(self.request("POST","/v1/dictation/clean",clean),(200,{"text":"Private generated output"}))
        self.assertEqual(captured[-1],clean)
        review = {"year":2026,"meetings":[{"title":"Research meeting","summary":"The team collected samples."}]}
        self.assertEqual(self.request("POST","/v1/review",review),(200,{"text":"Private generated output"}))
        self.assertEqual(captured[-1],review)
        self.assertEqual(self.transcribe(MINI_MODEL,"with-language",language="fr")[1]["text"],"Bonjour")
        self.assertEqual(self.transcribe(MINI_MODEL,"bad-language",language="not-a-language")[0],400)
        self.assertEqual(self.request("POST","/v1/review",{"year":2026,"meetings":[]})[0],400)

    def test_both_historical_iphone_audio_receipts_replay_without_resubmission(self):
        from contextlib import closing
        import hashlib
        import sqlite3
        import time
        audio = (Path(__file__).resolve().parents[2]/"OpenNotes/Resources/QA-Speech.m4a").read_bytes()
        key = hashlib.sha256(MINI_MODEL.encode()+audio).hexdigest()
        # Exact completed receipt fingerprints observed in the persistent simulator gateway.
        canonical = "d2e24827d62dc695e789d7784ea69382afb252a1eb65280f54eb799510ea5061"
        empty_language = "7cb1ed79429d6383cd1c54755ac1d8c859e11f77da86ece3b4adcc9bf97586c2"
        stored = [(key,canonical),(key+"-compat-17",empty_language),(empty_language,empty_language)]
        observed = time.time()
        with closing(sqlite3.connect(self.directory/"receipts.db")) as db, db:
            db.execute("CREATE TABLE receipts(id TEXT PRIMARY KEY,digest TEXT NOT NULL,state TEXT NOT NULL,result TEXT,created REAL NOT NULL)")
            for prior_key, fingerprint in stored:
                record = hashlib.sha256(json.dumps(["fixture/local","/v1/transcribe",prior_key]).encode()).hexdigest()
                db.execute("INSERT INTO receipts VALUES(?,?,'done',?,?)",(record,fingerprint,json.dumps({"text":prior_key}),observed))
        self.wire(lambda _: self.fail("A previously accepted audio request was resubmitted"))
        for transport_key, saved_key in [(key,key),(key+"-compat-17",key+"-compat-17"),(None,empty_language)]:
            result = self.transcribe(MINI_MODEL,"different-boundary",transport_key,blob=audio,
                                     duration="10.052607709750568",offset="0")
            self.assertEqual(result,(200,{"text":saved_key}))
        for change in ({"language":"fr"},{"offset":"1"},{"duration":"1"},{"blob":b"different audio"}):
            fields = {"duration":"10.052607709750568","offset":"0","blob":audio,**change}
            self.assertEqual(self.transcribe(MINI_MODEL,"different",key,**fields)[0],409)
        self.assertEqual(self.transcribe(DIARIZE_MODEL,"different",key,blob=audio,duration="10.052607709750568",offset="0")[0],409)
        self.assertEqual(self.sent,[])
        with closing(sqlite3.connect(self.directory/"receipts.db")) as db:
            self.assertEqual(db.execute("SELECT count(*) FROM receipts WHERE state='done' AND created=?",(observed,)).fetchone()[0],3)

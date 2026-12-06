"""Native device bearer → verification → two carrier legs → owned audio, across restarts."""
import io
import json
from urllib.parse import parse_qs
import unittest

from opennotes_server.telephony import TwilioConfig, TwilioTelephony
from test_gateway import HTTPHarness


class Response(io.BytesIO):
    def __init__(self, payload, audio=False):
        super().__init__(payload if audio else json.dumps(payload).encode())
        self.headers = {"Content-Type": "audio/mpeg" if audio else "application/json"}


class CallHTTPTests(HTTPHarness, unittest.TestCase):
    caller = "+12025550123"
    destination = "+12025550124"
    gateway_number = "+12025550125"
    sid, recording_sid = "CA"+"c"*32, "RE"+"d"*32
    voice = b"ID3synthetic media fixture"

    def setUp(self):
        super().setUp()
        self.sent = []
        self.eligible = True
        self.config = TwilioConfig("AC"+"a"*32,"synthetic-secret","VA"+"b"*32,self.gateway_number)
        self.restart_adapter()
        self.owner = self.register()
        self.other = self.register()

    def restart_adapter(self):
        self.server.telephony = TwilioTelephony(self.config, self.provider, self.directory/"calls.db")

    def provider(self, request, timeout):
        url = request.full_url
        self.sent.append(request)
        self.assertTrue(request.get_header("Authorization").startswith("Basic "))
        if url.endswith("/Verifications"):
            return Response({"status":"pending", "sid":"VE"+"e"*32})
        if url.endswith("/VerificationCheck"):
            self.assertEqual(parse_qs(request.data.decode())["VerificationSid"],["VE"+"e"*32])
            return Response({"status":"approved"})
        if "/OutgoingCallerIds.json?" in url:
            return Response({"outgoing_caller_ids":[{"phone_number":self.caller}] if self.eligible else []})
        if url.endswith("Calls.json"):
            return Response({"sid":self.sid, "status":"queued"})
        if url.endswith("Calls/"+self.sid+".json"):
            return Response({"sid":self.sid, "status":"completed"})
        if url.endswith(self.sid+"/Recordings.json"):
            return Response({"recordings":[{"call_sid":self.sid, "sid":self.recording_sid, "duration":"4", "status":"completed"}]})
        if "/Recordings/"+self.recording_sid+".mp3" in url:
            return Response(self.voice, True)
        self.fail("Unexpected provider URL")

    def verify(self):
        self.assertEqual(self.request("POST","/v1/calls/verification/start",{"phone":self.caller},self.owner),(200,{"status":"pending"}))
        args = {"phone":self.caller,"code":"123456"}
        self.assertEqual(self.request("POST","/v1/calls/verification/check",args,self.other)[0],403)
        self.assertEqual(self.request("POST","/v1/calls/verification/check",args,self.owner),(200,{"verified":True}))

    def call(self, consent=True, who=None):
        return self.request("POST","/v1/calls/start",{"destination":self.destination,
            "call_consent":True,"recording_consent":consent},{**(who or self.owner),"Idempotency-Key":"device-call-id"})

    def test_two_leg_call_persists_and_only_owner_can_import(self):
        self.assertEqual(self.call()[0],403)
        self.verify()
        self.assertEqual(self.call(consent="true")[0],403)
        self.assertEqual(self.call(who=self.other)[0],403)
        self.assertEqual(self.call(), (200,{"call_id":self.sid,"status":"queued"}))
        self.restart_adapter()
        self.assertEqual(self.call()[0],200)
        posts = [r for r in self.sent if r.full_url.endswith("Calls.json")]
        self.assertEqual(len(posts),1)
        fields = parse_qs(posts[0].data.decode())
        self.assertEqual(fields["To"],[self.caller])
        self.assertEqual(fields["From"],[self.gateway_number])
        self.assertIn(f'callerId="{self.caller}"',fields["Twiml"][0])
        self.assertIn(f"<Number>{self.destination}</Number>",fields["Twiml"][0])
        self.assertIn('record="record-from-answer-dual"',fields["Twiml"][0])
        self.assertEqual(self.request("GET","/v1/calls",headers=self.other),(200,{"calls":[]}))
        route = f"/v1/calls/{self.sid}/recording"
        count = len(self.sent)
        self.assertEqual(self.request("GET",route,headers=self.other)[0],404)
        self.assertEqual(len(self.sent),count)
        self.assertEqual(self.request("GET",route)[0],401)
        status, result = self.request("GET","/v1/calls",headers=self.owner)
        self.assertEqual((status,result["calls"][0]["status"]),(200,"ready"))
        self.restart_adapter()
        self.assertEqual(self.request("GET",route,headers=self.owner),(200,self.voice))

    def test_sms_verified_number_requires_separate_outbound_caller_id_eligibility(self):
        self.eligible = False
        self.verify()
        self.assertEqual(self.call()[0],200)
        twiml = parse_qs(self.sent[-1].data.decode())["Twiml"][0]
        self.assertIn(f'callerId="{self.gateway_number}"',twiml)

    def test_disabled_and_invalid_phone_do_not_submit(self):
        self.assertEqual(self.request("POST","/v1/calls/verification/start",{"phone":"555"},self.owner)[0],400)
        self.server.telephony = TwilioTelephony.from_env({})
        self.assertEqual(self.request("GET","/v1/calls/status"), (200,{"configured":False}))
        self.assertEqual(self.request("POST","/v1/calls/verification/start",{"phone":self.caller},self.owner)[0],503)
        self.assertEqual(self.sent, [])

    def test_completed_fixture_serves_bundled_speech_through_owned_route(self):
        from opennotes_server.call_fixture import CompletedCallFixture
        from pathlib import Path
        service = CompletedCallFixture(self.directory/"simulated.db")
        self.server.telephony = service
        for _ in range(2):
            self.assertTrue(self.request("GET","/v1/calls/status",headers=self.owner)[1]["fixture"])
            response = self.request("GET","/v1/calls",headers=self.owner)
            self.assertEqual(len(response[1]["calls"]),1)
        call = response[1]["calls"][0]
        self.assertEqual(call["status"],"ready")
        route = "/v1/calls/" + call["call_id"] + "/recording"
        self.assertEqual(self.request("GET",route,headers=self.other)[0],404)
        expected = (Path(__file__).resolve().parents[2]/"OpenNotes/Resources/QA-Speech.m4a").read_bytes()
        self.assertEqual(self.request("GET",route,headers=self.owner), (200,expected))

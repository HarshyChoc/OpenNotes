"""HTTP entry point for OpenNotes. Native clients and capability-scoped web viewers."""
from collections import defaultdict, deque
from email.parser import BytesParser
from email.policy import default
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import ipaddress
import json
import math
import os
import re
from pathlib import Path
import secrets
import sys
import threading
import tempfile
import time
from urllib.parse import urlsplit

from .extras import clean, review
from .actions import actions
from .notes import chat, summary
from .provider import DIARIZE_MODEL, MINI_MODEL, TEXT_MODEL, FixtureProvider, OpenAIProvider, ProviderError
from .receipts import run_once, state_path
from .telephony import TelephonyError, TwilioTelephony

MAX_BODY = 25_000_000
HTTP_SLOTS = threading.BoundedSemaphore(8)
OWNER_LOCKS = [threading.RLock() for _ in range(64)]
RATE_LOCK = threading.Lock()
STARTS = defaultdict(deque)
LOOPBACK = {"127.0.0.1", "[::1]", "localhost"}


def load_env():
    path = Path(__file__).resolve().parent.parent / ".env"
    if path.is_file():
        for line in path.read_text().splitlines():
            if "=" in line and not line.lstrip().startswith("#"):
                key, value = line.split("=", 1)
                os.environ.setdefault(key.strip(), value.strip().strip("\"'"))


def default_audio_model():
    model = os.environ.get("OPENNOTES_TRANSCRIPTION_MODEL", MINI_MODEL)
    if model not in (MINI_MODEL, DIARIZE_MODEL):
        raise ProviderError("invalid_configuration", "Configure a supported transcription model.", 503)
    return model


def get_provider():
    if os.environ.get("OPENNOTES_TEXT_MODEL", TEXT_MODEL) != TEXT_MODEL:
        raise ProviderError("invalid_configuration", "OpenNotes requires gpt-6-luna for agent work.", 503)
    model = default_audio_model()
    if os.environ.get("OPENNOTES_PROVIDER") == "fixture":
        return FixtureProvider(TEXT_MODEL, model)
    key = os.environ.get("OPENAI_API_KEY", "").strip()
    return OpenAIProvider(key, TEXT_MODEL, model) if key else None


def public_url():
    raw = os.environ.get("OPENNOTES_PUBLIC_BASE_URL", "").strip()
    if not raw:
        return None
    url = urlsplit(raw)
    if url.scheme != "https" or not url.hostname or url.username or url.password or url.path.strip("/") or url.query or url.fragment:
        raise ProviderError("invalid_configuration", "The public gateway address must be an HTTPS origin.", 503)
    return url


def rate_limit(owner, route):
    limit = {"/v1/calls/start": 12, "/v1/calls/verification/start": 4, "/v1/calls/verification/check": 12}.get(route, 160)
    now = time.monotonic()
    with RATE_LOCK:
        for key in list(STARTS):
            if not STARTS[key] or STARTS[key][-1] <= now - 3600:
                del STARTS[key]
        events = STARTS[(owner, route)]
        while events and events[0] <= now - 3600:
            events.popleft()
        if len(events) >= limit:
            raise ProviderError("rate_limit", "Hourly gateway request limit reached.", 429)
        events.append(now)


def digest(data):
    return hashlib.sha256(data).hexdigest()


class Handler(BaseHTTPRequestHandler):
    server_version = "OpenNotesGateway/1"
    timeout = 30

    def log_message(self, fmt, *args):
        # Paths, query strings, headers, and bodies can carry personal data or capabilities.
        pass

    def send_bytes(self, status, raw, content_type):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        if raw:
            self.wfile.write(raw)

    def send_json(self, status, obj):
        self.send_bytes(status, json.dumps(obj, ensure_ascii=False, allow_nan=False).encode(), "application/json; charset=utf-8")

    def body(self, limit=MAX_BODY):
        sizes = self.headers.get_all("Content-Length") or []
        if len(sizes) != 1 or not sizes[0].isdigit() or self.headers.get("Transfer-Encoding"):
            raise ProviderError("invalid_request", "A single Content-Length is required.", 400)
        size = int(sizes[0])
        if not 0 < size <= limit:
            raise ProviderError("invalid_size", "The request is empty or exceeds the size limit.", 413)
        data = self.rfile.read(size)
        if len(data) != size:
            raise ProviderError("incomplete_request", "Incomplete request body.", 400)
        return data

    def json_body(self, limit):
        if self.headers.get_content_type() != "application/json":
            raise ProviderError("invalid_media", "Use application/json.", 415)
        data = json.loads(self.body(limit))
        if not isinstance(data, dict):
            raise ProviderError("invalid_request", "Expected a JSON object.", 400)
        return data

    def validate_origin(self, route):
        origin = public_url()
        host = (self.headers.get("Host") or "").lower()
        local_hosts = LOOPBACK | {f"{h}:{self.server.server_port}" for h in LOOPBACK}
        if len(self.headers.get_all("Host") or []) != 1 or (host not in local_hosts and (not origin or host != origin.netloc.lower())):
            raise ProviderError("invalid_host", "Unrecognized gateway host.", 403)
        if not origin and (not ipaddress.ip_address(self.client_address[0]).is_loopback or
                           any(self.headers.get(h) for h in ("Forwarded", "X-Forwarded-For", "X-Forwarded-Host", "X-Forwarded-Proto"))):
            raise ProviderError("invalid_host", "A hosted gateway address is required.", 403)
        browser = any(self.headers.get(h) is not None for h in ("Origin", "Referer", "Sec-Fetch-Mode", "Sec-Fetch-Site"))
        desktop = route == "/desktop" or route.startswith("/desktop/")
        callback = route == "/v1/account/callback" and self.command == "GET"
        if browser and not route.startswith("/share/") and not desktop and not callback:
            raise ProviderError("native_only", "This route requires the native OpenNotes client.", 403)
        if browser and self.command == "POST" and route.startswith("/share/"):
            expected = f"{'https' if origin and host == origin.netloc.lower() else 'http'}://{host}"
            if self.headers.get("Origin") != expected:
                raise ProviderError("invalid_origin", "Use the original shared meeting page.", 403)
        if origin and self.command == "POST" and route == "/v1/collab/identity":
            enrollment = os.environ.get("OPENNOTES_ENROLLMENT_TOKEN", "")
            supplied = self.headers.get("X-OpenNotes-Enrollment", "")
            if len(enrollment) < 24 or not secrets.compare_digest(enrollment.encode(), supplied.encode()):
                raise ProviderError("enrollment_required", "Enter the operator's enrollment code in device settings.", 403)
        return bool(origin)

    def principal(self):
        from .collab import authenticated_principal
        owner = authenticated_principal(self)
        if not owner:
            raise ProviderError("identity_required", "Register this device and send its bearer token.", 401)
        return owner

    def transcribe(self, p, owner):
        if self.headers.get_content_type() != "multipart/form-data":
            raise ProviderError("invalid_media", "Upload a multipart audio file.", 415)
        data = self.body()
        mime = self.headers["Content-Type"].encode()
        msg = BytesParser(policy=default).parsebytes(b"Content-Type: " + mime + b"\r\nMIME-Version: 1.0\r\n\r\n" + data)
        fields = {}
        for part in msg.iter_parts():
            name = part.get_param("name", header="content-disposition")
            if not name or name in fields or part.is_multipart():
                raise ProviderError("invalid_request", "Invalid multipart field.", 400)
            if name == "file":
                fields[name] = part.get_payload(decode=True)
                extension = Path(part.get_filename() or "").suffix.lower().lstrip(".")
            else:
                value = part.get_payload(decode=True) or b""
                if len(value) > 100:
                    raise ProviderError("invalid_request", "Invalid multipart field.", 400)
                fields[name] = value.decode("utf8")
        if not fields.get("file") or extension not in {"mp3", "mp4", "mpeg", "mpga", "m4a", "wav", "webm"}:
            raise ProviderError("invalid_audio", "A supported, nonempty audio file is required.", 400)
        model = fields.get("model") or default_audio_model()
        if model not in (MINI_MODEL, DIARIZE_MODEL):
            raise ProviderError("invalid_model", "Unsupported transcription model.", 400)
        offset, duration = (float(fields.get(k, 0)) for k in ("offset_seconds", "duration_seconds"))
        if not all(math.isfinite(v) and 0 <= v <= 31536000 for v in (offset, duration)):
            raise ProviderError("invalid_time", "Audio offsets and durations must be finite, nonnegative seconds.", 400)
        language = fields.get("language") or ""
        if language and not re.fullmatch("[a-z]{2}", language):
            raise ProviderError("invalid_language", "Use a two-letter transcription language code.", 400)
        blob = fields["file"]
        fingerprint_fields = [digest(blob), model, offset, duration, extension]
        if language:
            fingerprint_fields.append(language)
        fingerprint = digest(json.dumps(fingerprint_fields).encode())
        equivalent = () if language else (digest(json.dumps([*fingerprint_fields, ""]).encode()),)
        return self.submit(owner, "/v1/transcribe", fingerprint,
                           lambda: p.transcribe(blob, extension, model, offset, duration, language), equivalent)

    def submit(self, owner, route, fingerprint, operation, equivalent=()):
        def run():
            rate_limit(owner, route)
            return operation()
        namespace = ("fixture/" if os.environ.get("OPENNOTES_PROVIDER") == "fixture" and not route.startswith("/v1/calls/") else "") + owner
        return run_once(namespace, route, self.headers.get("Idempotency-Key"), fingerprint, run, equivalent)

    def calls(self, route):
        service = getattr(self.server, "telephony", None)
        if self.command == "GET" and route == "/v1/calls/status" and not service:
            return self.send_json(200, {"configured": False})
        owner = self.principal()
        if not service:
            raise ProviderError("calls_disabled", "The operator has not configured Twilio.", 503)
        if self.command == "GET":
            if route == "/v1/calls/status":
                return self.send_json(200, service.status(owner))
            if route == "/v1/calls":
                return self.send_json(200, {"calls": service.list_calls(owner)})
            parts = route.split("/")
            if len(parts) == 5 and parts[4] == "recording":
                data, mime = service.fetch_recording(owner, parts[3])
                return self.send_bytes(200, data, mime)
        if self.command == "POST":
            data = self.json_body(4000)
            if route == "/v1/calls/verification/start":
                rate_limit(owner, route)
                return self.send_json(200, service.start_verification(owner, data.get("phone")))
            if route == "/v1/calls/verification/check":
                rate_limit(owner, route)
                return self.send_json(200, service.check_verification(owner, data.get("phone"), data.get("code")))
            if route == "/v1/calls/start":
                if not self.headers.get("Idempotency-Key"):
                    raise ProviderError("idempotency_required", "Supply an ID for this call attempt.", 400)
                fingerprint = digest(json.dumps(data, sort_keys=True).encode())
                result = self.submit(owner, route, fingerprint, lambda: service.start_call(owner, data.get("destination"),
                                     call_consent=data.get("call_consent") is True, recording_consent=data.get("recording_consent") is True))
                return self.send_json(200, result)
        raise ProviderError("not_found", "Call route not found.", 404)

    def dispatch(self):
        route = urlsplit(self.path).path
        hosted = self.validate_origin(route)
        if route == "/desktop" or route.startswith("/desktop/"):
            from .desktop import handle_desktop
            if handle_desktop(self, route):
                return
        if route.startswith("/v1/account/"):
            from .account import handle_account
            if route == "/v1/account/delete" and self.command == "POST":
                owner = self.principal()
                with OWNER_LOCKS[int(digest(owner.encode())[:2], 16) % len(OWNER_LOCKS)]:
                    return handle_account(self, route)
            return handle_account(self, route)
        from .collab import handle_collab_request
        if handle_collab_request(self):
            return
        if route == "/v1/calls" or route.startswith("/v1/calls/"):
            if self.headers.get("Authorization"):
                owner = self.principal()
                with OWNER_LOCKS[int(digest(owner.encode())[:2],16) % len(OWNER_LOCKS)]:
                    return self.calls(route)
            return self.calls(route)
        if self.command == "GET" and route == "/v1/status":
            p = get_provider()
            result = {"configured": bool(p), "agent_model": TEXT_MODEL, "transcription_model": default_audio_model(),
                      "fixture": isinstance(p, FixtureProvider)}
            if not p:
                result["message"] = "Configure OPENAI_API_KEY on the gateway."
            return self.send_json(200, result)
        if self.command != "POST" or route not in ("/v1/transcribe", "/v1/chat", "/v1/summary", "/v1/actions", "/v1/dictation/clean", "/v1/review"):
            raise ProviderError("not_found", "Route not found.", 404)
        owner = self.principal() if hosted else "local"
        if hosted:
            with OWNER_LOCKS[int(digest(owner.encode())[:2],16) % len(OWNER_LOCKS)]:
                return self.ai_route(route, self.principal())
        return self.ai_route(route, owner)

    def ai_route(self, route, owner):
        p = get_provider()
        if not p:
            raise ProviderError("not_configured", "Configure OPENAI_API_KEY on the gateway.", 503)
        if route == "/v1/transcribe":
            result = self.transcribe(p, owner)
        else:
            data = self.json_body(17_000_000 if route == "/v1/chat" else 2_000_000)
            fingerprint = digest(json.dumps(data, sort_keys=True, separators=(",", ":")).encode())
            operation = {"/v1/chat": chat, "/v1/summary": summary, "/v1/actions": actions, "/v1/dictation/clean": clean, "/v1/review": review}[route]
            result = self.submit(owner, route, fingerprint, lambda: operation(p, data))
        self.send_json(200, result)

    def handle_operation(self):
        if not HTTP_SLOTS.acquire(blocking=False):
            return self.send_json(503, {"error": {"code": "busy", "message": "Gateway is busy."}})
        try:
            self.dispatch()
        except (ProviderError, TelephonyError) as exc:
            self.send_json(exc.status, {"error": {"code": exc.code, "message": str(exc)}})
        except (ValueError, TypeError, KeyError, RecursionError):
            self.send_json(400, {"error": {"code": "invalid_request", "message": "Invalid request data."}})
        except (BrokenPipeError, ConnectionResetError, TimeoutError):
            pass
        except Exception as exc:
            print(f"Gateway internal error ({type(exc).__name__})", file=sys.stderr)
            self.send_json(500, {"error": {"code": "internal_error", "message": "Unexpected gateway error."}})
        finally:
            HTTP_SLOTS.release()

    do_GET = do_POST = do_OPTIONS = handle_operation


def main():
    load_env()
    origin = public_url()
    host = os.environ.get("OPENNOTES_HOST", "127.0.0.1")
    if host not in ("127.0.0.1", "localhost"):
        raise SystemExit("Bind the gateway to loopback behind a TLS reverse proxy.")
    if origin and len(os.environ.get("OPENNOTES_ENROLLMENT_TOKEN", "")) < 24:
        raise SystemExit("Hosted mode requires OPENNOTES_ENROLLMENT_TOKEN of at least 24 characters.")
    server = ThreadingHTTPServer((host, int(os.environ.get("OPENNOTES_PORT", "8765"))), Handler)
    fixture_state = None
    if os.environ.get("OPENNOTES_PROVIDER") == "fixture":
        fixture_state = tempfile.TemporaryDirectory(prefix="opennotes-fixture-")
        for key, filename in [("OPENNOTES_COLLAB_DB", "collab.sqlite3"), ("OPENNOTES_RECEIPTS_DB", "receipts.sqlite3"),
                              ("OPENNOTES_CALLS_DB", "calls.sqlite3"), ("OPENNOTES_ACCOUNTS_DB", "accounts.sqlite3")]:
            os.environ.setdefault(key, str(Path(fixture_state.name) / filename))
        if os.environ.get("OPENNOTES_CALLS_FIXTURE") == "completed":
            if origin:
                raise SystemExit("The synthetic carrier requires a local fixture server.")
            from .call_fixture import CompletedCallFixture
            server.telephony = CompletedCallFixture(state_path("OPENNOTES_CALLS_DB", "calls.sqlite3"))
    elif os.environ.get("OPENNOTES_CALLS_FIXTURE"):
        raise SystemExit("OPENNOTES_CALLS_FIXTURE requires OPENNOTES_PROVIDER=fixture.")
    else:
        server.telephony = TwilioTelephony.from_env(db_path=state_path("OPENNOTES_CALLS_DB", "calls.sqlite3"))
    print(f"OpenNotes gateway listening on http://{host}:{server.server_port}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
        if fixture_state:
            fixture_state.cleanup()

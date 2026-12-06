"""OpenAI adapter. Submission requests run exactly once, including on timeouts."""
import json
import math
import re
import urllib.error
import urllib.request
import uuid

TEXT_MODEL = "gpt-6-luna"
MINI_MODEL = "gpt-4o-mini-transcribe"
DIARIZE_MODEL = "gpt-4o-transcribe-diarize"


class ProviderError(Exception):
    def __init__(self, code, message, status=502):
        super().__init__(message)
        self.code, self.status = code, status


class SafeRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Never forward credentials on a redirect. Only signed HTTPS media GETs may follow."""
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if req.get_method() != "GET" or not newurl.startswith("https://"):
            return None
        request = super().redirect_request(req, fp, code, msg, headers, newurl)
        if request:
            request.remove_header("Authorization")
        return request


def secure_open(request, timeout):
    return urllib.request.build_opener(SafeRedirectHandler()).open(request, timeout=timeout)


class OpenAIProvider:
    def __init__(self, api_key, text_model=TEXT_MODEL, transcription_model=MINI_MODEL, opener=secure_open):
        self.api_key = api_key
        self.text_model = text_model
        self.transcription_model = transcription_model
        self.opener = opener

    def _request(self, endpoint, data, content_type):
        request = urllib.request.Request("https://api.openai.com/v1/" + endpoint, data=data,
            headers={"Authorization": "Bearer " + self.api_key, "Content-Type": content_type})
        try:
            with self.opener(request, timeout=150) as response:
                raw = response.read(6_000_001)
                if len(raw) > 6_000_000:
                    raise ProviderError("response_too_large", "Provider response exceeded the size limit.")
                payload = json.loads(raw)
                if not isinstance(payload, dict):
                    raise ValueError
                return payload
        except urllib.error.HTTPError as exc:
            with exc:
                # The provider's free-form message can contain the submitted text or credentials.
                raise ProviderError("provider_input_rejected" if 400 <= exc.code < 500 else "provider_rejected",
                                    f"OpenAI returned HTTP {exc.code}.", 429 if exc.code == 429 else 502) from exc
        except (urllib.error.URLError, OSError) as exc:
            raise ProviderError("submission_unknown", "OpenAI did not confirm the request. It may have been processed.", 504) from exc
        except (ValueError, TypeError) as exc:
            raise ProviderError("provider_protocol", "OpenAI returned an unreadable response.") from exc

    def generate(self, instructions, inputs, tool=None, choice="auto", output_format=None):
        payload = {"model": self.text_model, "instructions": instructions, "input": inputs,
                   "store": False, "max_output_tokens": 3500}
        if output_format:
            payload["text"] = {"format": output_format}
        if tool:
            payload.update(tools=[tool], tool_choice=choice, parallel_tool_calls=False,
                           include=["reasoning.encrypted_content"])
        return self._request("responses", json.dumps(payload).encode(), "application/json")

    def transcribe(self, blob, extension, model, offset, duration, language=""):
        boundary = "OpenNotes-" + uuid.uuid4().hex
        fields = {"model": model, "response_format": "diarized_json" if model == DIARIZE_MODEL else "json"}
        if language:
            fields["language"] = language
        if model == DIARIZE_MODEL:
            fields["chunking_strategy"] = "auto"
        mime = {"m4a": "audio/mp4", "mp4": "audio/mp4", "wav": "audio/wav", "mp3": "audio/mpeg",
                "webm": "audio/webm", "mpeg": "audio/mpeg", "mpga": "audio/mpeg"}[extension]
        parts = [f'--{boundary}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode()
                 for k, v in fields.items()]
        parts.extend([f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="audio.{extension}"\r\nContent-Type: {mime}\r\n\r\n'.encode(),
                      blob, f'\r\n--{boundary}--\r\n'.encode()])
        data = self._request("audio/transcriptions", b"".join(parts), f"multipart/form-data; boundary={boundary}")
        transcript = data.get("text")
        if not isinstance(transcript, str):
            raise ProviderError("provider_protocol", "Transcription did not contain text.")
        if model == MINI_MODEL:
            segments = [{"start": offset, "end": offset + duration if duration else None,
                         "text": transcript, "speaker_id": None}] if transcript.strip() else []
        else:
            segments = []
            try:
                for segment in data["segments"]:
                    start, end = float(segment["start"]), float(segment["end"])
                    if not (math.isfinite(start) and math.isfinite(end) and 0 <= start <= end):
                        raise ValueError
                    if not isinstance(segment["text"], str) or not isinstance(segment["speaker"], str):
                        raise ValueError
                    segments.append({"start": start + offset, "end": end + offset, "text": segment["text"],
                                     "speaker_id": segment["speaker"]})
                if transcript.strip() and not segments:
                    raise ValueError
            except (TypeError, ValueError, KeyError) as exc:
                raise ProviderError("provider_protocol", "Diarized transcription did not contain valid speaker turns.") from exc
        return {"text": transcript, "segments": segments}


class FixtureProvider:
    """Deterministic synthetic adapter for device QA. Does not send network requests."""
    def __init__(self, text_model=TEXT_MODEL, transcription_model=MINI_MODEL):
        self.text_model, self.transcription_model = text_model, transcription_model

    def transcribe(self, blob, extension, model, offset, duration, language=""):
        text = "Synthetic fixture transcript."
        return {"text": text, "segments": [{"start": offset, "end": offset + (duration or 1), "text": text,
                "speaker_id": "speaker_0" if model == DIARIZE_MODEL else None}]}

    def generate(self, instructions, inputs, tool=None, choice="auto", output_format=None):
        def message(text):
            return {"output": [{"type": "message", "content": [{"type": "output_text", "text": text}]}]}
        if output_format:
            from .actions import fixture_action
            return message(json.dumps(fixture_action(json.loads(inputs[0]["content"]))))
        if not tool and "dictated message" in instructions:
            return message(json.loads(inputs[0]["content"])["text"].strip())
        if not tool and "year-in-review" in instructions:
            return message("## Year in review\n\n" + json.loads(inputs[0]["content"])["meetings"][0]["summary"])
        if not tool:
            return message("## Summary\n\nThe participants discussed the fixture meeting.")
        data = json.loads(inputs[0]["content"][0]["text"])
        if choice == "required":
            words = re.findall(r"\w+", data["question"])
            return {"output": [{"type": "function_call", "call_id": "fixture-1", "name": tool["name"],
                                "arguments": json.dumps({"query": " ".join(words[:15])})}]}
        turns = data["turns"]
        if inputs[-1].get("type") == "function_call_output":
            turns = json.loads(inputs[-1]["output"]) or turns
        if turns:
            t = turns[0]
            return message(f'{t["text"][:220]} [note:{t["note_id"]} turn:{t["turn_id"]}]')
        for note in data["notes"]:
            for field, marker in (("private_notes", "private"), ("summary", "summary")):
                if note.get(field):
                    return message(f'{note[field][:220]} [note:{note["id"]} source:{marker}]')
        return message("The attached image is available for review.")

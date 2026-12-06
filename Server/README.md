# OpenNotes gateway

Run from the Server directory with Python 3.11 or newer. The gateway uses the standard library.

```sh
python3 -m opennotes_server
```

The iOS simulator can connect to `http://127.0.0.1:8765`. Put `OPENAI_API_KEY` in the process environment or in the ignored, owner-readable `Server/.env` file. Restart the process when configuration changes. Use `OPENNOTES_PORT` to select another port. The listener binds to IPv4 loopback. Its status endpoint reports configured model IDs and whether a credential is present.

## Physical devices and shared links

Point a TLS reverse proxy on the gateway host at its loopback listener. Configure DNS and the certificate for your own hostname, preserve the original Host header, limit request bodies to 25 MB, and allow adequate upstream timeouts for model calls. On the server, set both of these values before starting the process.

- `OPENNOTES_PUBLIC_BASE_URL` is the external HTTPS origin, such as `https://notes.example.com`.
- `OPENNOTES_ENROLLMENT_TOKEN` is an operator-generated secret. Generate a suitable value with `python3 -c 'import secrets; print(secrets.token_urlsafe(32))'` and give it privately to approved device owners.

Set the same HTTPS address in the iPhone app. Enter the enrollment secret in device settings or use a valid single-use pairing code from an enrolled device. Public mode requires enrollment for new identities and a registered device bearer for AI and call operations, even when a reverse proxy connects from loopback. A viewer link grants only its own meeting permissions. Local mode accepts native AI requests from processes running on the gateway computer. Browser requests to native routes, unrecognized Host headers and attempts to use reverse proxy headers in local mode are rejected.

## AI requests

| Operation | Request and result |
| --- | --- |
| `GET /v1/status` | Returns `configured`, `agent_model`, `transcription_model`, and an optional `message`. |
| `POST /v1/transcribe` | Send multipart `file` and optional `model`, `offset_seconds`, and `duration_seconds`. Returns `text` and ordered `segments` with seconds and optional `speaker_id`. Each request, including framing, must fit within 25,000,000 bytes. |
| `POST /v1/summary` | Send JSON containing `title`, `transcript` or `turns`, optional `private_notes` and `profile`. An optional `template` accepts `one-on-one`, `standup`, `customer-call`, `interview`, `action-items` or `weekly-team`. Returns enhanced Markdown as `markdown`. The app keeps the private notes and full transcript in their own fields. Transcript-supported vocabulary in manual notes can guide emphasis and order. The optional profile guides terminology. Summary requests support up to 320,000 transcript characters and 2 MB of JSON. |
| `POST /v1/chat` | Send a `question`, scoped `notes` with stable note/turn IDs, optional `history` and up to four base64 JPEG or PNG photos, each up to 3 MB. Returns `answer` and `citations` containing note ID, optional turn ID and a source excerpt. Chat accepts up to 17 MB of JSON, 3,000 notes and 120,000 transcript turns. |

`POST /v1/actions` accepts an explicit `instruction`, scoped `notes` (ID, title, summary and private notes), and `folders` (ID and name). It returns a single proposed edit under `action`, containing `kind`, `note_id`, `folder_id` and `text`. Targets must be present in the supplied scope. Proposals cover renaming notes/folders, replacing a summary, updating private notes, creating a folder and adding/removing a note from a folder. Unresolvable or unsupported proposals return HTTP 422. The app previews the proposal and applies it only with user confirmation.

`POST /v1/dictation/clean` accepts an explicit cleanup request with `text` (up to 24,000 characters), `style` (raw, plain, concise, professional or casual), optional two-letter `language`, and up to 100 dictionary terms. `POST /v1/review` accepts a year and up to 40 selected meeting titles and summaries (300 and 1,200 characters respectively). Both return `{"text":"…"}`. Dictation may also send an optional lowercase ISO-639-1 `language` multipart field when transcribing audio.

Text generation uses `gpt-6-luna` exclusively. The Responses adapter uses `store: false`. Chat sends up to 12 recent messages and an initial source preview. It can call a local transcript search up to three times, retaining each tool result and encrypted reasoning item while evaluating the next step. The gateway checks citation IDs against material actually supplied to the model. Larger collections use a compact note index, and every submitted transcript remains searchable within the request limits. Source verification establishes provenance. Users should read the cited turn to evaluate a claim.

Audio defaults to `gpt-4o-mini-transcribe` with JSON output. The economy model gives chunk-level text. `gpt-4o-transcribe-diarize` uses `diarized_json` and automatic chunking to return timestamped speaker turns. An explicitly selected multipart model overrides `OPENNOTES_TRANSCRIPTION_MODEL`. Speaker labels are specific to each uploaded audio file. [OpenAI audio guide](https://developers.openai.com/api/docs/guides/speech-to-text) · [OpenAI function calling](https://developers.openai.com/api/docs/guides/function-calling)

Use a stable `Idempotency-Key` per logical paid submission. The gateway also fingerprints AI input so multipart boundaries and JSON field order do not affect replay. A SQLite receipt is reserved before submission. Completed results can be replayed for 24 hours. On subsequent receipt operations, older result bodies are discarded and identifiers retained. An ambiguous timeout, interrupted process, or failed follow-up after a successful search retains the existing submission record. A definitively rejected initial request can be retried after correcting the cause. The gateway does not automatically retry paid provider POSTs. Endpoint errors include an HTTP status and a JSON error message.

## Optional account sign-in

The local notebook, device pairing, and AI gateway can run without an identity provider. OIDC sign-in requires a hosted HTTPS origin, the operator enrollment policy above, and the optional packages in `requirements-account.txt`.

```sh
python3 -m venv .venv
.venv/bin/python -m pip install -r requirements-account.txt
.venv/bin/python -m opennotes_server
```

Register a web application with Google, a *specific Microsoft Entra tenant*, or an enterprise OpenID Connect provider. Register the exact HTTPS callback `https://YOUR-GATEWAY/v1/account/callback`. Start with one provider and store its client secret in the server environment. `OPENNOTES_OIDC_PROVIDERS` is a single-line JSON array. Example configuration for Google and Microsoft follows. Replace placeholders privately.

```json
[{"id":"google","label":"Google","issuer":"https://accounts.google.com","client_id":"YOUR_CLIENT_ID","client_secret":"YOUR_CLIENT_SECRET"},{"id":"microsoft","label":"Microsoft","issuer":"https://login.microsoftonline.com/YOUR_TENANT_UUID/v2.0","client_id":"YOUR_CLIENT_ID","client_secret":"YOUR_CLIENT_SECRET"}]
```

For another provider, supply a distinct `id`, `label`, exact HTTPS `issuer`, and `client_id`. The provider must expose discovery metadata, RS256 JWKS, an authorization-code endpoint with S256 PKCE and a userinfo endpoint. Secret-bearing clients default to `client_secret_post`. Set `token_auth` to `client_secret_basic` where required. Use a tenant-specific Microsoft issuer so the signed issuer can be matched exactly. [OpenID Connect Core](https://openid.net/specs/openid-connect-core-1_0.html) · [Google OpenID Connect](https://developers.google.com/identity/openid-connect/openid-connect) · [Microsoft userinfo](https://learn.microsoft.com/en-us/entra/identity-platform/userinfo)

To enable membership in one domain workspace, set both `OPENNOTES_WORKSPACE_ISSUER` to the exact OIDC issuer and `OPENNOTES_WORKSPACE_DOMAIN` to the allowed email domain. Only that configured provider is asked for email scope. Membership requires the provider’s explicitly verified email claim. Google Workspace additionally requires a matching hosted-domain claim from its signed ID token. A provider that omits verified email cannot grant workspace membership. Personal sign-in remains available. Authenticated workspace operations use `POST /v1/collab/workspace/{state,publish,inbox,read}`. Eligible devices can browse summaries explicitly published to their workspace for 24 hours following verification. Sign in again to renew access.

The native app starts a browser session using a device-held verifier. The gateway exchanges the authorization code using a separate PKCE verifier, validates the ID token's RS256 signature, issuer, audience, authorized party, nonce and time claims, and matches its subject with trusted provider userinfo. The browser returns only a one-use ticket to the initiating app. Tickets expire after 90 seconds, initial flows after 10 minutes. Gateway login records contain ephemeral PKCE material while sign-in is pending. Provider access tokens and ID tokens are never persisted. Stable accounts are keyed by issuer and subject.

- `GET /v1/account/status` reports configured providers and a disabled reason when appropriate. A valid optional device bearer adds the current account.
- `POST /v1/account/start` requires an enrolled device bearer or operator enrollment secret, provider ID and app S256 challenge. When registering a new installation, the operator's credential must be supplied independently of the provider login.
- `GET /v1/account/callback` receives the provider's redirect. `POST /v1/account/exchange` redeems the one-time ticket with the native verifier and the original device credential if one was supplied.
- `POST /v1/account/signout` revokes the current device. `POST /v1/account/delete` requires a device bearer issued through OIDC sign-in on this device and `{"confirm":"DELETE"}`. It erases this account's server identity, device access, sync, shares, folder grants, local call records and owned model receipts. The iPhone separately confirms deletion of its local account notebook. Other devices' copies, exports, backups and upstream provider records may remain. Gateway receipts created before stored owner hashes expire under their original 24-hour result policy.
- `OPENNOTES_ACCOUNTS_DB` sets the private SQLite path for temporary login state. By default it is `~/.local/share/opennotes/accounts.sqlite3`.

To run the signed-token and fake-provider HTTP tests, use the virtual environment Python with `-m unittest discover -s tests -v`. The base suite exercises disabled-account behavior without the optional dependency.

## Calls

To enable calls, configure a Twilio account with Voice, a voice-capable service number and a Verify service with SMS enabled for your permitted destinations. Set `OPENNOTES_TWILIO_ACCOUNT_SID`, `OPENNOTES_TWILIO_AUTH_TOKEN`, `OPENNOTES_TWILIO_VERIFY_SERVICE_SID`, and `OPENNOTES_TWILIO_CALLER_ID` (the service number in E.164 form). Enable and maintain geographic and spend controls in the provider account. The device needs the operator's enrollment credential in hosted mode. Callers must verify their callback phone through the SMS code and confirm everyone has already consented to recording.

The server calls the user's verified phone first. After answer, TwiML dials the destination and records the connected conversation to dual channels. The recipient sees the caller's number if it is a Twilio-verified outgoing caller ID, otherwise the configured service number. The UI discloses this fallback before dialing. The participant uses their phone's normal carrier call controls. Verify SMS proves possession of the callback phone. Presentation of that number on an outbound call requires separate Twilio approval. [Twilio Dial documentation](https://www.twilio.com/docs/voice/twiml/dial) · [Twilio recording resource](https://www.twilio.com/docs/voice/api/recording)

- `GET /v1/calls/status` reports configuration and, for an authenticated caller, their verified number.
- `POST /v1/calls/verification/start` and `/check` issue and validate the SMS challenge for one device principal.
- `POST /v1/calls/start` requires JSON with a destination and explicit call and recording consent. Supply a new `Idempotency-Key` for each intentionally new call.
- `GET /v1/calls` lists up to 50 recent calls for the device principal and checks for completed recordings.
- `GET /v1/calls/{call_id}/recording` looks up ownership before downloading audio through the gateway. Twilio credentials and media URLs stay on the server. With Calls open, the app periodically imports completed recordings into its normal transcription and summary flow. Opening Calls later also recovers pending recordings.

## Sharing and device sync

Owner operations use `POST /v1/collab/{manage,publish,link,invite,revoke}`. Owners review and publish a summary before sharing. Recipient links use `/share/{id}#capability`. The web viewer sends the capability as a bearer to `POST /share/{id}/read` and, for editor invitations, `POST /share/{id}/edit`. The token is in the URL fragment so it is omitted from the initial browser request. Transcript access requires an explicit invitation grant. Invitation links are shared manually.

Native installation registration uses `POST /v1/collab/identity`. Existing devices create 10-minute single-use pairing codes through `/v1/collab/pair/create`, which the new device submits to `/v1/collab/pair/redeem`. Device routes include `/v1/collab/devices` and `/v1/collab/devices/revoke`. Sync uses `/v1/collab/sync/{push,pull,latest}`. Device tokens are hashed on the gateway and stored in Keychain on iOS.

The Mac and iPhone clients use the same pairing and revision checks. Team-signed Mac builds use Keychain. The ad hoc Mac build keeps device credentials in owner-only files in a backup-excluded directory under Application Support so reinstalling the app preserves pairing. The OpenAI key stays in the server environment.

Each native device can opt into private chat sync for a particular paired notebook. `POST /v1/collab/threads/{list,read,push}` exchanges completed threads, attachments, citations, pins and versioned deletion markers. Shared links and folder invitations do not grant access to private chat history. Disabling chat sync leaves existing copies in place.

Authenticated folder operations use `POST /v1/collab/folders/{list,push,grant,grants,revoke,join,inbox,read}`. Paired devices sync selected folder metadata with version checks. A single-use folder grant expires after 24 hours unless accepted. Recipients can read published titles and summaries for synced, active folder members. A separate, explicit folder transcript grant can authorize `POST /v1/collab/folders/transcript` from a device signed in through OIDC.

The SQLite databases default to `~/.local/share/opennotes/`. Override their locations with `OPENNOTES_COLLAB_DB`, `OPENNOTES_CALLS_DB` and `OPENNOTES_RECEIPTS_DB`. They contain personal meeting information, device grants, call metadata, or recent AI results. Keep these files in a private directory and restrict access to backups.

## Offline verification

```sh
python3 -m unittest discover -s tests -v
OPENNOTES_PROVIDER=fixture OPENNOTES_PORT=8766 python3 -m opennotes_server
```

The test suite exercises real local HTTP, identity, storage, provider request construction, multi-round search, both transcription shapes, replay, and call ownership. External provider responses and audio are synthetic. Fixture server mode substitutes the AI adapter, disables Twilio, and makes no provider requests. Without explicit database paths, fixture processes use temporary, isolated SQLite files.

To test the entire native recording import without a carrier, run the following command from Server and set the simulator's gateway to `http://127.0.0.1:8767`.

```sh
OPENNOTES_PROVIDER=fixture OPENNOTES_CALLS_FIXTURE=completed OPENNOTES_PORT=8767 python3 -m opennotes_server
```

Open Calls. The authenticated offline carrier seeds one completed call per registered principal and returns the bundled synthetic speech file through the normal ownership-checked recording endpoint. OpenNotes saves the imported note, runs the fixture transcription and summary, and marks the row “Saved to notes.” Reopening Calls uses the same call ID. This fixture can also exercise the dialer and accepts verification code `123456`. All carrier requests terminate inside the fixture process, even if carrier credentials are present.

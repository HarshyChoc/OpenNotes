# Testing OpenNotes

The gateway tests run on Python. The native suites require Xcode. The normal test schemes use synthetic input, and the two **Live** schemes opt into billable OpenAI requests.

## Try a cited answer with no API key

The fixture provider gives a deterministic answer based on the submitted example. You can exercise the HTTP request, transcript lookup and citation format on any computer with Python 3.11+ and curl.

Start a disposable gateway from the repository root in one terminal.

```sh
cd Server
OPENNOTES_PROVIDER=fixture OPENNOTES_PORT=8766 python3 -m opennotes_server
```

In another terminal, send a single turn from a rehearsal.

```sh
curl -fsS http://127.0.0.1:8766/v1/chat \
  -H 'Content-Type: application/json' \
  -d '{
  "question": "Who will bring the lanterns?",
  "notes": [{
    "id": "rehearsal",
    "title": "Garden rehearsal",
    "turns": [{
      "id": "turn-1",
      "speaker": "Sam",
      "text": "Maya will bring three blue lanterns on Friday."
    }]
  }]
}'
```

The answer names Maya. The first citation has `note_id` equal to `rehearsal`, `turn_id` equal to `turn-1` and a quote from Sam. Stop the fixture server with Control-C. Its default databases are temporary.

## Gateway suite

From the repository root, create a virtual environment and install the optional identity dependencies so the signed-token tests run too.

```sh
cd Server
python3 -m venv .venv
.venv/bin/python -m pip install -r requirements-account.txt
.venv/bin/python -m unittest discover -s tests -v
```

The tests run local HTTP servers, exercise SQLite persistence, and simulate model, identity and carrier responses. They cover malformed input, duplicate uploads, interrupted provider requests, incorrect quotations, device revocation and shared-note access. [GitHub Actions workflow](../.github/workflows/gateway.yml)

## Native tests

Open [OpenNotes.xcodeproj](../OpenNotes.xcodeproj) in Xcode. Use the **OpenNotesMac** scheme on My Mac for audio mixing, capture, document parsing, attachments and citation resolution. For an Apple silicon Mac, run the same nine checks from the terminal.

```sh
xcodebuild -project OpenNotes.xcodeproj -scheme OpenNotesMac \
  -destination 'platform=macOS,arch=arm64' \
  -only-testing:OpenNotesMacTests/MacAudioTests \
  -only-testing:OpenNotesMacTests/MacChatTests \
  -only-testing:OpenNotesMacTests/MacTranscriptImportTests test
```

For the **OpenNotes** iOS scheme, choose an iPhone simulator. The notebook unit tests use temporary storage. The UI suite expects two local fixture servers, each started in its own terminal from the repository root. Reuse the first server if the example above is still running.

```sh
cd Server
OPENNOTES_PROVIDER=fixture OPENNOTES_PORT=8766 python3 -m opennotes_server
```

```sh
cd Server
OPENNOTES_PROVIDER=fixture OPENNOTES_CALLS_FIXTURE=completed OPENNOTES_PORT=8767 python3 -m opennotes_server
```

### Sync in both directions

Use an Apple silicon Mac and a dedicated iPhone simulator. The driver installs Debug builds and resets its UI-test notebook. It starts a separate temporary gateway on an available port. Replace the placeholder with the simulator identifier from the first command.

```sh
xcrun simctl list devices available
./scripts/test-mac-sync --device '<simulator UDID>'
```

1. The Mac test host creates completed notes, a local draft, a synced folder and a device-only folder. It issues a single-use pairing code.
2. The iPhone UI redeems the code, verifies content offline, edits a summary and moves two notes to Trash.
3. A new Mac process receives the edits, resolves a conflict, restores a note and retries a failed folder update.
4. The iPhone reopens offline and verifies the final state. The driver checks the gateway database for the expected revisions and verifies that draft audio paths stayed local.

The two Mac and two iPhone cases skip when the driver is absent. It prints the paths of its Xcode result bundles and a JSON summary. [Test driver](../scripts/test-mac-sync)

### Live provider checks

Start the configured development gateway on port 8765. Both tests use the bundled ten-second synthetic recording. Each run can incur OpenAI charges.

- **OpenNotesMacLive** runs `MacLiveGatewayTests/testRehearsalToCitedAnswer` in a temporary notebook. It checks transcription, summary content, a saved answer and citation resolution after reloading.
- **OpenNotesLive** runs `LiveGatewayUITests/testSpokenRehearsalToCitedAnswer` on an iPhone simulator. It creates or reuses the sample note and opens the cited passage. Use a dedicated simulator because this test saves the example in the normal notebook.

## Recorded development results

The December 3, 2026 run used macOS 26.6.1 and iOS 26.5 simulators. These are historical results for the initial source release. The [workflow runs](https://github.com/HarshyChoc/OpenNotes/actions/workflows/gateway.yml) show the gateway status for each push.

| Check | Passed | What the run exercised |
| --- | ---: | --- |
| [Python gateway](../QA/Mac/gateway.json) | 35 | HTTP, storage, retrieval, permissions, identity, retry and call adapters |
| [Mac](../QA/Mac/native.json) | 9 | Audio, transcript imports, attachments and citations |
| [iPhone](../QA/Mac/iphone.json) | 6 | Notebook recovery, account isolation, sync, export and Settings navigation |
| [Mac and iPhone](../QA/Mac/sync.json) | 4 | Two paired clients and nine revisions across three completed notes |
| [Mac with the live gateway](../QA/Mac/live-gateway.json) | 1 | Synthetic speech through the configured OpenAI gateway to a cited answer |

The installed Mac app also paired with an iPhone 17 Pro simulator through the regular pairing screens. Both clients loaded two matching notes and one saved chat. A title change reached the phone automatically. The Mac opened the phone’s saved citation in the correct transcript turn.

The simulated runs leave physical microphone quality, Mac system audio permissions, Watch transfer and physical-device HTTPS connectivity for hardware testing.

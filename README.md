![OpenNotes](docs/images/opennotes.png)

**OpenNotes is a native meeting notebook for Mac and iPhone.** Write during a call, record it or import a transcript, then ask a question and jump straight to the passage behind the answer. Your own notes, the transcript and the editable Markdown summary stay separate.

[Get started](#get-started) · [Try a demo without an API key](docs/testing.md#try-a-cited-answer-with-no-api-key) · [How it works](#how-it-works) · [Gateway setup](Server/README.md) · [Test results](docs/testing.md#recorded-development-results)

![A Mac meeting note alongside a searchable transcript, with the rehearsal code highlighted](QA/Mac/mac-transcript-search.jpg)

## From a recording to an answer

A teammate asks, “What was the rehearsal code?” In the sample meeting the summary covers the plan for Friday, but the code appears only in the transcript. Ask OpenNotes and it returns **“copper teapot”** with a source link. Open the link to check the speaker’s exact words.

| Ask a meeting or a folder | Save a question as a recipe |
| --- | --- |
| [![An answer with its transcript source](QA/Mac/mac-answer.jpg)](QA/Mac/mac-answer.jpg) | [![Recipes for follow-ups, action items and weekly reviews](QA/Mac/mac-recipes.jpg)](QA/Mac/mac-recipes.jpg) |

On iPhone, start a recording from the timeline, a calendar event or the widget. Add a photo or jot down the point you want to follow up on. After the meeting, open the generated summary, switch to your own notes, or search across past meetings.

![OpenNotes on iPhone, from Home and live capture to the summary and a cited answer](QA/OpenNotes-preview.jpg)

## Get started

You’ll need a Mac with Xcode and Python 3.11 or newer. The app targets macOS 15+ and iOS 18+. The included Xcode project was tested with Xcode 26.6. For the iPhone app, install an iOS Simulator runtime in Xcode.

```sh
git clone https://github.com/HarshyChoc/OpenNotes.git
cd OpenNotes
```

### Choose how to try it

- **Write and search locally.** Skip key setup. On Mac, press **⇧⌘I** to paste a transcript or import a TXT, SRT or WebVTT file. Press **⌘K** to find a phrase in it.
- **Try a cited response on any platform.** The [gateway demo](docs/testing.md#try-a-cited-answer-with-no-api-key) uses a synthetic provider and one sample transcript turn.
- **Use OpenAI for transcription and chat.** Before the first launch, create the gateway’s private configuration file with the commands below. Set `OPENAI_API_KEY` in your editor and save. Your OpenAI project needs access to the [configured models](#models-and-data). API usage is billed to that project.

```sh
cp -n Server/.env.example Server/.env
chmod 600 Server/.env
open -e Server/.env
```

### Launch the apps

Run either command from the repository root. Both launchers start or reuse the same Python gateway on `http://127.0.0.1:8765`.

| Command | What opens |
| --- | --- |
| `./scripts/run-mac` | A locally signed Release build installed in `~/Applications/OpenNotes.app`. Quit a running copy before updating. |
| `./scripts/run-simulator` | A Debug build installed on an available iPhone simulator. Use `--device` with a name or simulator UDID to choose one. |

To compile the Mac app without installing it, run `./scripts/run-mac --build-only`. To work in Xcode, open [OpenNotes.xcodeproj](OpenNotes.xcodeproj) and select **OpenNotesMac** or **OpenNotes**. When running directly in Xcode, start the [gateway](Server/README.md) separately.

For your first recording on Mac, press **⌥⌘R**, grant microphone access, then choose **End meeting** when you’re done. To include the other side of a call, enable **Settings → Preferences → Include audio from other apps** before recording. For a written note, press **⌘N** and choose **Finish note** when it’s ready to sync.

### Pair a Mac and iPhone

1. Open **Settings → Device sync** on iPhone or **Connect** on Mac. Choose **Create pairing code** on the device that holds your notebook.
2. On the other device, enter the code within ten minutes. Choose **Join paired notebook**, then **Join and sync**.
3. Check for **Synced at** on both devices. Enable **Sync private chat history** on each device if you want to carry conversations and attachments between them.

The simulator can reach the Mac’s loopback address. A physical iPhone needs a signed device build and the same reachable HTTPS gateway configured on both devices. Set your signing team, unique app and extension bundle IDs, and a shared App Group matching the [keyboard handoff](Extensions/Shared/VoiceTypingHandoff.swift). Follow the [HTTPS and enrollment guide](Server/README.md#physical-devices-and-shared-links) before pairing.

## How it works

```mermaid
flowchart LR
    Mac["Mac · SwiftUI + AppKit"] <--> Gateway["Python gateway"]
    Phone["iPhone · SwiftUI"] <--> Gateway
    Mac <--> M[("Mac notebook")]
    Phone <--> P[("iPhone notebook")]
    Gateway <--> DB[("SQLite · sync and receipts")]
    Gateway <-->|Audio and selected context| AI["OpenAI"]
```

**Capture and recovery.** The native apps write audio in segments and save progress as each chunk finishes. If the connection drops, the next attempt resumes from saved work. The gateway identifies repeated requests and can replay a completed result. The app releases temporary audio after it saves the transcript and summary. [Notebook store](OpenNotes/Core/NotesStore.swift) · [Request receipts](Server/opennotes_server/receipts.py)

**Search and citations.** Ordinary search runs on the device. For AI chat, choose a meeting, folder or notebook. The app ranks relevant passages and sends a bounded selection to the gateway. Luna can search the submitted transcript turns up to three times. The gateway validates source IDs and quoted text, and the app checks each citation against the saved note before opening it. [Swift client](OpenNotes/Core/OpenAIGateway.swift) · [Retrieval and citation checks](Server/opennotes_server/notes.py)

**Sync and sharing.** Each app keeps its own local notebook. While the Mac app is open and the iPhone app is active, they exchange revisions through the gateway. If both devices change a note offline, you can review both versions. A share link publishes a separate edition with its own access controls. [Sync engine](OpenNotes/Sharing/NotebookSync.swift) · [Sharing API](Server/README.md#sharing-and-device-sync)

### Models and data

| Operation | What happens |
| --- | --- |
| Transcription | The gateway sends recorded audio to `gpt-4o-mini-transcribe`. Enable **Identify speakers** to use `gpt-4o-transcribe-diarize`. |
| Summaries and chat | The gateway uses `gpt-6-luna`. Summaries can include private writing and profile context. Chat can include selected passages, recent messages and attachments. |
| Storage | Drafts and recording files stay on the originating device between processing attempts. Completed notes, private writing, photos, transcripts, selected folders and Trash can sync to your gateway. |
| Gateway | Your API key lives on the server. By default SQLite data lives under `~/.local/share/opennotes/`. Request results are eligible for cleanup after 24 hours. |

The Mac launcher saves the gateway location so it can restart the service after a reboot. Keep the checkout and Python interpreter in place. After changing `Server/.env`, restart the gateway and check `curl -fsS http://127.0.0.1:8765/v1/status`. For live AI, look for `configured: true` and `fixture: false`.

## Development

| Path | Contents |
| --- | --- |
| [OpenNotes](OpenNotes) | iPhone UI, shared Swift models, notebook storage and device sync |
| [Mac](Mac) | Mac window, TextKit editor, ScreenCaptureKit audio mixer, chat and recipes |
| [Extensions](Extensions) | Widget, Live Activities, keyboard, Watch recorder and complication |
| [Server](Server) | Python HTTP service, browser companion, SQLite, OpenAI adapter and optional integrations |
| [Testing guide](docs/testing.md) | Local demo, automated tests, two-device setup and recorded results |

The standard project includes the iPhone widget and keyboard. To embed the optional Watch app, use XcodeGen with `xcodegen generate --spec project-watch.yml`. Regenerate the default project with `xcodegen generate --spec project.yml`. The [server guide](Server/README.md) covers optional OpenID Connect sign-in, Twilio calls and the browser companion at `/desktop`.

Contributions are welcome. Include the steps to reproduce a bug, the platform you tested and the checks you ran. Use synthetic meeting content in public issues, tests and screenshots.

[MIT license](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md) · [Gateway CI](https://github.com/HarshyChoc/OpenNotes/actions/workflows/gateway.yml)

#if DEBUG
import XCTest
@testable import OpenNotesMac

/// Opt-in, billable acceptance test. The host has no notebook window or sync loop.
@MainActor
final class MacLiveGatewayTests: XCTestCase {
    func testRehearsalToCitedAnswer() async throws {
        let process = ProcessInfo.processInfo
        try XCTSkipUnless(process.environment["OPENNOTES_MAC_LIVE_QA"] == "1",
                          "Use the OpenNotesMacLive scheme to run this test against OpenAI.")
        continueAfterFailure = false
        guard process.arguments.contains("-synthetic-mic"),
              Bundle.main.url(forResource: "QA-Speech", withExtension: "m4a") != nil else {
            return XCTFail("This test requires the bundled synthetic microphone.")
        }
        let base = "http://127.0.0.1:8765"
        let health = try XCTUnwrap(URL(string: base + "/v1/status"))
        let (data, _) = try await CollaborationTransport.session.data(from: health)
        let status = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        guard status["configured"] as? Bool == true, status["fixture"] as? Bool != true,
              status["agent_model"] as? String == "gpt-6-luna",
              status["transcription_model"] as? String == "gpt-4o-mini-transcribe" else {
            return XCTFail("Start the development gateway with Luna and mini transcription.")
        }

        // Override profile and audio preferences in this test process only.
        let settings = UserDefaults.standard
        let saved = settings.volatileDomain(forName: UserDefaults.argumentDomain)
        var temporary = saved
        let keys = ["name", "job", "company", "description", "role"].map { "opennotes.profile." + $0 }
        for key in keys { temporary[key] = "" }
        temporary["opennotes.diarization"] = false
        settings.setVolatileDomain(temporary, forName: UserDefaults.argumentDomain)
        defer { settings.setVolatileDomain(saved, forName: UserDefaults.argumentDomain) }
        guard keys.allSatisfy({ settings.string(forKey: $0) == "" }),
              !settings.bool(forKey: "opennotes.diarization") else {
            return XCTFail("Could not isolate the synthetic test profile.")
        }

        let run = UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(run, isDirectory: true)
        let suite = "OpenNotes.MacLive." + run
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = NotesStore(storageDirectory: root, defaults: defaults)
        guard store.notebookDirectory == root, store.meetings.isEmpty, store.threads.isEmpty else {
            return XCTFail("A fresh temporary notebook is required.")
        }
        store.gatewayURL = base
        let id = store.newDraft()
        XCTAssertTrue(store.update(id) {
            $0.title = "Mac rehearsal"
            $0.privateNotes = "Include the agreed plan and day."
        })
        await store.startCapture(id)
        XCTAssertEqual(store.activeID, id)
        await store.finish(id)
        let note = try XCTUnwrap(store.meeting(id))
        XCTAssertEqual(note.status, .ready, note.failure ?? "Could not finish the rehearsal")
        XCTAssertTrue(note.audioFiles.isEmpty)
        let turn = try XCTUnwrap(note.turns.first { $0.text.localizedCaseInsensitiveContains("copper teapot") })
        XCTAssertTrue(note.summary.localizedCaseInsensitiveContains("lantern"))
        XCTAssertTrue(note.summary.localizedCaseInsensitiveContains("Friday"))

        let request = "What is the rehearsal code? Quote its exact words from the transcript and cite the speaker turn."
        let thread = ChatThread(scope: .meeting(id), title: request)
        XCTAssertTrue(store.saveThread(thread))
        try await store.respond(threadID: thread.id, scope: thread.scope, question: request, images: [])
        let fresh = NotesStore(storageDirectory: root, defaults: defaults)
        let savedNote = try XCTUnwrap(fresh.meeting(id))
        let answer = try XCTUnwrap(fresh.threads.first?.messages.last)
        XCTAssertEqual(answer.role, "assistant")
        XCTAssertTrue(answer.text.localizedCaseInsensitiveContains("copper teapot"))
        XCTAssertTrue(answer.citations.contains { MacChatSource.resolve($0, in: savedNote) == .transcript(turn.id) })
    }
}
#endif

import SwiftUI
import UIKit

struct KeyboardDictationView: View {
    @EnvironmentObject private var store: NotesStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var scheme
    let requestID: UUID
    @StateObject private var recorder = MeetingRecorder()
    @State private var working = false
    @State private var savedAudio: URL?
    @State private var errorMessage: String?
    @State private var microphoneDenied = false
    @State private var rawTranscript: String?
    @State private var finished = false
    @State private var abandoned = false

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: finished ? "checkmark.circle" : recorder.isRecording ? "waveform" : "mic")
                .font(.system(size: 42, weight: .light))
                .foregroundStyle(recorder.isRecording ? .red : OpenNotesStyle.primaryText(scheme))
            Text(finished ? "Dictation ready" : recorder.isRecording ? "Listening" : working ? "Please wait…" : "Voice typing")
                .font(OpenNotesStyle.editorial(30))
            Text(finished ? "Switch back to your original app. Tap the text field, choose the OpenNotes keyboard and tap Insert dictation." : recorder.isRecording ? "Tap Stop when you’re done speaking." : "Audio is transcribed using your OpenAI gateway.")
                .font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if recorder.isRecording {
                Text(Duration.seconds(recorder.duration).formatted(.time(pattern: .minuteSecond(padMinuteToLength: 1))))
                    .font(.headline).monospacedDigit()
            }
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            if microphoneDenied {
                Button("Open iOS Settings") { openURL(URL(string: UIApplication.openSettingsURLString)!) }
            }
            if finished {
                Button("Done") { dismiss() }.buttonStyle(OpenNotesPrimaryButtonStyle())
            } else {
                Button {
                    if recorder.isRecording {
                        recorder.pause()
                        savedAudio = recorder.segmentURLs.last
                        transcribe()
                    } else if savedAudio != nil {
                        transcribe()
                    } else {
                        startRecording()
                    }
                } label: {
                    Text(recorder.isRecording ? "Stop and transcribe" : savedAudio == nil ? "Start dictation" : rawTranscript == nil ? "Retry transcription" : "Retry writing style")
                }
                .buttonStyle(OpenNotesPrimaryButtonStyle())
                .disabled(working)
                .accessibilityIdentifier("keyboardDictation.toggle")
                if let rawTranscript, errorMessage != nil, !working {
                    Button("Use verbatim transcript") { finish(rawTranscript) }
                }
                if savedAudio != nil, !working {
                    Button("Record again") { clearAudio(); startRecording() }
                }
                Button("Cancel", role: .cancel) { dismiss() }
            }
        }
        .padding(24).frame(maxWidth: 500)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(OpenNotesStyle.canvas(scheme).ignoresSafeArea())
        .interactiveDismissDisabled(recorder.isRecording || working)
        .onAppear {
            if FileManager.default.fileExists(atPath: audioURL.path) {
                savedAudio = audioURL
                errorMessage = "A previous recording was saved. Retry it or record again."
            }
            recorder.onInterruption = {
                savedAudio = recorder.segmentURLs.last
                errorMessage = "Recording was interrupted. You can transcribe the audio captured so far."
            }
        }
        .onDisappear {
            abandoned = true
            if recorder.isRecording { recorder.pause() }
            clearAudio()
            if !finished { VoiceTypingHandoff.clear(requestID) }
        }
    }

    private var audioURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("OpenNotes-Keyboard-\(requestID.uuidString).m4a")
    }

    private func clearAudio() {
        try? FileManager.default.removeItem(at: audioURL)
        savedAudio = nil
        rawTranscript = nil
    }

    private func startRecording() {
        guard !working else { return }
        working = true
        errorMessage = nil
        microphoneDenied = false
        Task {
            defer { working = false }
            do {
                try await recorder.start(fileURL: audioURL)
                if abandoned { recorder.pause(); clearAudio() }
            } catch {
                errorMessage = error.localizedDescription
                if case RecorderError.microphoneDenied = error { microphoneDenied = true }
            }
        }
    }

    private func transcribe() {
        guard !working, let savedAudio else { return }
        working = true
        errorMessage = nil
        Task {
            defer { working = false }
            do {
                let utterance: String
                if let rawTranscript { utterance = rawTranscript }
                else {
                    let gateway = try OpenAIGateway(baseURL: store.gatewayURL)
                    let turns = try await gateway.transcribe(file: savedAudio, identifySpeakers: false, language: VoiceTypingPreferences.language)
                    utterance = turns.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !utterance.isEmpty else { throw SharingError.gateway("No speech was recognized. Record again to try another phrase.") }
                    rawTranscript = utterance
                }
                guard !abandoned else { return }
                let style = VoiceTypingPreferences.requestStyle(requestID)
                if style == .raw { finish(utterance) }
                else {
                    guard utterance.count <= 24_000 else { throw SharingError.gateway("This dictation exceeds the writing-style limit. You can use the verbatim transcript.") }
                    let text = try await PersonalizedText.request(base: store.gatewayURL, route: "/v1/dictation/clean",
                        values: ["text": utterance, "style": style.rawValue, "language": VoiceTypingPreferences.language ?? "", "dictionary": VoiceTypingPreferences.dictionary])
                    if !abandoned { finish(text) }
                }
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func finish(_ text: String) {
        if VoiceTypingHandoff.complete(requestID: requestID, text: text) {
            do {
                if store.isDeviceNotebook { try SavedDictation.migrateDeviceHistory(to: store.dictationHistoryURL) }
                try SavedDictation.add(text, request: requestID, to: store.dictationHistoryURL)
            } catch { errorMessage = "Your keyboard text is ready. This notebook’s history could not be saved." }
            finished = true
            clearAudio()
        } else { errorMessage = "This keyboard request expired. Start a new dictation from the keyboard." }
    }
}

import AppKit
import AVFoundation
import Combine
import ScreenCaptureKit

/// Each pause closes the encoder synchronously. NotesStore may read the URL immediately.
@MainActor
final class MeetingRecorder: NSObject, ObservableObject, AVAudioRecorderDelegate {
    @Published private(set) var level: Double = 0
    @Published private(set) var isRecording = false
    @Published private(set) var segmentURLs: [URL] = []
    @Published private(set) var duration: TimeInterval = 0
    var onInterruption: (() -> Void)?
    var onSegmentFinalized: ((URL, TimeInterval) -> Void)?

    private var directory: URL?
    private var precedingDuration: TimeInterval = 0
    private var mic: AVAudioRecorder?
    private var mixed: SystemAudioCapture?
    private var timer: Timer?
    private var starting = false

    override init() {
        super.init()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(willStop(_:)),
            name: NSWorkspace.willSleepNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(willStop(_:)),
            name: NSApplication.willTerminateNotification, object: nil)
    }

    deinit {
        timer?.invalidate()
        mic?.stop()
        mixed?.stop()
    }

    func start(fileURL: URL) async throws {
        guard !isRecording, !starting else { return }
        directory = fileURL.deletingLastPathComponent()
        segmentURLs = []
        duration = 0
        try await begin(at: fileURL)
    }

    func resume() async throws {
        guard !isRecording, !starting, let directory else { return }
        try await begin(at: directory.appendingPathComponent("audio-\(UUID().uuidString).m4a"))
    }

    private func begin(at url: URL) async throws {
        starting = true
        defer { starting = false }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard !FileManager.default.fileExists(atPath: url.path) else { throw CocoaError(.fileWriteFileExists) }
        precedingDuration = duration
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-synthetic-mic") {
            guard let fixture = Bundle.main.url(forResource: "QA-Speech", withExtension: "m4a") else {
                throw RecorderError.syntheticFixtureMissing
            }
            let seconds = await AudioChunks.duration(of: fixture)
            guard seconds > 0 else { throw RecorderError.syntheticFixtureMissing }
            try FileManager.default.copyItem(at: fixture, to: url)
            duration += seconds
            segmentURLs.append(url)
            level = 0.18
            isRecording = true
            return
        }
        #endif

        let includeSystem = UserDefaults.standard.bool(forKey: "recordSystemAudio")
        guard await AVCaptureDevice.requestAccess(for: .audio) else { throw RecorderError.microphoneDenied }
        try Task.checkCancellation()
        do {
            if includeSystem {
                let capture = try await SystemAudioCapture.start(at: url)
                mixed = capture
            } else {
                let input = try AVAudioRecorder(url: url, settings: meetingAudioSettings)
                input.delegate = self
                input.isMeteringEnabled = true
                mic = input
                guard input.prepareToRecord(), input.record() else { throw RecorderError.couldNotStart }
            }
            // Wait for actual input before NotesStore advertises an active recording.
            for _ in 0..<60 {
                try await Task.sleep(for: .milliseconds(50))
                if let mixed {
                    let status = mixed.status
                    if let error = status.error { throw error }
                    if status.hasMicrophone { break }
                } else if let mic, mic.isRecording, mic.currentTime > 0 { break }
            }
            guard mixed?.status.hasMicrophone == true || (mic?.isRecording == true && (mic?.currentTime ?? 0) > 0) else {
                throw RecorderError.couldNotStart
            }
        } catch {
            stopInputs()
            // NotesStore rolls back the filename on a failed start. Keep no orphan
            // system audio if that stream appeared before a failed microphone.
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        segmentURLs.append(url)
        isRecording = true
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateMeter() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func updateMeter() {
        guard isRecording else { return }
        if let mic {
            guard mic.isRecording else { interrupt(); return }
            mic.updateMeters()
            level = min(1, max(0, (Double(mic.averagePower(forChannel: 0)) + 60) / 60))
            duration = precedingDuration + mic.currentTime
        } else if let mixed {
            let status = mixed.status
            guard status.error == nil, status.hasMicrophone else { interrupt(); return }
            level = status.level
            duration = precedingDuration + status.seconds
        }
    }

    private func stopInputs() {
        timer?.invalidate()
        timer = nil
        mic?.stop()
        mic = nil
        mixed?.stop()
        mixed = nil
    }

    func pause() {
        guard isRecording, let url = segmentURLs.last else { return }
        isRecording = false
        level = 0
        stopInputs()
        if let audio = try? AVAudioFile(forReading: url), audio.length > 0 {
            let seconds = Double(audio.length) / audio.fileFormat.sampleRate
            duration = precedingDuration + seconds
            onSegmentFinalized?(url, seconds)
        }
    }

    @objc private func willStop(_ notification: Notification) {
        interrupt()
    }

    private func interrupt() {
        guard isRecording else { return }
        pause()
        onInterruption?()
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor in if self.mic === recorder { self.interrupt() } }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        Task { @MainActor in if self.mic === recorder { self.interrupt() } }
    }
}

let meetingAudioSettings: [String: Any] = [
    AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: 24_000,
    AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 48_000
]

enum RecorderError: LocalizedError {
    case microphoneDenied, systemAudioDenied, couldNotStart, syntheticFixtureMissing, invalidBuffer

    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            return "Allow OpenNotes in System Settings → Privacy & Security → Microphone, then try again."
        case .systemAudioDenied:
            return "Allow OpenNotes in System Settings → Privacy & Security → Screen & System Audio Recording and reopen the app, or turn off system audio to use the microphone alone."
        case .couldNotStart:
            return "No microphone input arrived. Check the selected input in System Settings → Sound."
        case .syntheticFixtureMissing:
            return "QA-Speech.m4a is missing or unreadable. Synthetic mode never opens the microphone."
        case .invalidBuffer:
            return "OpenNotes couldn’t convert the captured audio. Check your audio devices and try again."
        }
    }
}

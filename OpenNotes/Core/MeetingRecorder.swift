import AVFoundation
import Combine
import Foundation

/// Owns one durable M4A per recording interval. Every pause/interruption stops and finalizes
/// the current file; resume starts a new uniquely named file beside the initial URL.
@MainActor
final class MeetingRecorder: NSObject, ObservableObject, AVAudioRecorderDelegate {
    @Published private(set) var level: Double = 0
    @Published private(set) var isRecording = false
    @Published private(set) var segmentURLs: [URL] = []
    @Published private(set) var duration: TimeInterval = 0
    var onInterruption: (() -> Void)?
    var onSegmentFinalized: ((URL, TimeInterval) -> Void)?

    private var recorder: AVAudioRecorder?
    private var timer: Timer?
    private var precedingDuration: TimeInterval = 0
    private var currentURL: URL?
    private var directory: URL?
    private var synthetic = false
    private var interruptionObserver: NSObjectProtocol?
    private var routeObserver: NSObjectProtocol?

    override init() {
        super.init()
        interruptionObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(), queue: .main) { [weak self] note in
            Task { @MainActor in self?.handleInterruption(note) }
        }
        routeObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(), queue: .main) { [weak self] note in
            Task { @MainActor in self?.handleRouteChange(note) }
        }
    }

    deinit {
        timer?.invalidate()
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
    }

    /// Requests microphone access and begins a fresh M4A segment. In DEBUG builds only,
    /// `-synthetic-mic` substitutes the bundled QA-Speech.m4a fixture and never opens input.
    func start(fileURL: URL) async throws {
        guard !isRecording else { return }
        let parent = fileURL.deletingLastPathComponent()
        directory = parent
        segmentURLs = []
        precedingDuration = 0
        duration = 0
        synthetic = false
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-synthetic-mic") {
            try installSyntheticFixture(at: fileURL)
            synthetic = true
            segmentURLs = [fileURL]
            duration = await AudioChunks.duration(of: fileURL)
            level = 0.18
            isRecording = true
            return
        }
        #endif
        let allowed: Bool
        if #available(iOS 17.0, *) { allowed = await AVAudioApplication.requestRecordPermission() }
        else { allowed = await withCheckedContinuation { continuation in AVAudioSession.sharedInstance().requestRecordPermission { continuation.resume(returning: $0) } } }
        guard allowed else { throw RecorderError.microphoneDenied }
        try beginSegment(at: fileURL)
    }

    /// Finalizes the current file, making it safe to checkpoint and upload.
    func pause() {
        guard isRecording else { return }
        if synthetic { isRecording = false; level = 0; return }
        finalizeCurrentSegment()
    }

    /// Continues with a new file, retaining all previously finalized segments.
    func resume() async throws {
        guard !isRecording, let directory else { return }
        #if DEBUG
        if synthetic {
            let destination = directory.appendingPathComponent("audio-\(UUID().uuidString).m4a")
            try installSyntheticFixture(at: destination)
            segmentURLs.append(destination)
            duration += await AudioChunks.duration(of: destination)
            isRecording = true; level = 0.18
            return
        }
        #endif
        let url = directory.appendingPathComponent("audio-\(UUID().uuidString).m4a")
        if recorder == nil {
            let allowed: Bool
            if #available(iOS 17.0, *) { allowed = await AVAudioApplication.requestRecordPermission() }
            else { allowed = await withCheckedContinuation { continuation in AVAudioSession.sharedInstance().requestRecordPermission { continuation.resume(returning: $0) } } }
            guard allowed else { throw RecorderError.microphoneDenied }
        }
        try beginSegment(at: url)
    }

    private func beginSegment(at url: URL) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true)
        let settings: [String: Any] = [AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: 24_000, AVNumberOfChannelsKey: 1, AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue, AVEncoderBitRateKey: 48_000]
        var started = false
        defer { if !started { try? session.setActive(false, options: .notifyOthersOnDeactivation) } }
        let audioRecorder = try AVAudioRecorder(url: url, settings: settings)
        audioRecorder.delegate = self
        audioRecorder.isMeteringEnabled = true
        guard audioRecorder.prepareToRecord(), audioRecorder.record() else { throw RecorderError.couldNotStart }
        currentURL = url
        recorder = audioRecorder
        started = true
        precedingDuration = duration
        isRecording = true
        segmentURLs.append(url)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateMeter() }
        }
    }

    private func updateMeter() {
        guard let recorder, isRecording else { level = 0; return }
        recorder.updateMeters()
        let db = Double(recorder.averagePower(forChannel: 0))
        level = min(1, max(0, (db + 60) / 60))
        duration = precedingDuration + recorder.currentTime
    }

    private func finalizeCurrentSegment() {
        timer?.invalidate(); timer = nil
        let url = currentURL
        if let recorder { duration = precedingDuration + recorder.currentTime; recorder.stop() }
        recorder = nil
        currentURL = nil
        isRecording = false
        level = 0
        if let url {
            Task { @MainActor in
                let seconds = await AudioChunks.duration(of: url)
                onSegmentFinalized?(url, seconds)
            }
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    nonisolated func audioRecorderDidFinishRecording(_ finished: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor in stopUnexpectedRecorder(finished) }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ failed: AVAudioRecorder, error: Error?) {
        Task { @MainActor in stopUnexpectedRecorder(failed) }
    }

    private func stopUnexpectedRecorder(_ stopped: AVAudioRecorder) {
        guard recorder === stopped, isRecording else { return }
        pause()
        onInterruption?()
    }

    private func handleInterruption(_ notification: Notification) {
        guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              AVAudioSession.InterruptionType(rawValue: raw) == .began, isRecording else { return }
        // stop() writes the trailer and closes the file before the OS takes the audio unit.
        pause()
        onInterruption?()
    }

    private func handleRouteChange(_ notification: Notification) {
        guard isRecording, let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
        // Route loss can invalidate the capture path; preserve bytes and let the UI resume.
        pause()
        onInterruption?()
    }

    #if DEBUG
    private func installSyntheticFixture(at destination: URL) throws {
        guard let fixture = Bundle.main.url(forResource: "QA-Speech", withExtension: "m4a") else { throw RecorderError.syntheticFixtureMissing }
        if fixture.standardizedFileURL != destination.standardizedFileURL {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.copyItem(at: fixture, to: destination)
        }
    }
    #endif
}

enum RecorderError: LocalizedError {
    case microphoneDenied, couldNotStart, syntheticFixtureMissing
    var errorDescription: String? {
        switch self {
        case .microphoneDenied: return "Microphone access is disabled. Enable it in Settings to record a note."
        case .couldNotStart: return "The microphone recorder could not start."
        case .syntheticFixtureMissing: return "QA-Speech.m4a is missing from the app bundle; synthetic mode will not access the microphone."
        }
    }
}

import AVFoundation
import ScreenCaptureKit

/// The optional mode subscribes to audio only. No display frames enter the app.
final class SystemAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    struct Status {
        var seconds: Double = 0
        var level: Double = 0
        var hasMicrophone = false
        var error: Error?
    }

    private let queue = DispatchQueue(label: "build.opennotes.mac.audio")
    private var stream: SCStream?
    private var mixer: MeetingAudioMixer?
    private var failure: Error?
    private var lastMicrophone: TimeInterval?

    static func start(at url: URL) async throws -> SystemAudioCapture {
        let content: SCShareableContent
        do { content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
        catch { throw RecorderError.systemAudioDenied }
        guard let display = content.displays.first else { throw RecorderError.systemAudioDenied }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.captureMicrophone = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        let sink = SystemAudioCapture()
        let stream = SCStream(filter: filter, configuration: config, delegate: sink)
        sink.stream = stream
        do {
            try stream.addStreamOutput(sink, type: .audio, sampleHandlerQueue: sink.queue)
            try stream.addStreamOutput(sink, type: .microphone, sampleHandlerQueue: sink.queue)
            sink.mixer = try MeetingAudioMixer(url: url)
            try await stream.startCapture()
            return sink
        } catch {
            sink.stop()
            throw error
        }
    }

    var status: Status {
        queue.sync {
            let recent = lastMicrophone.map { ProcessInfo.processInfo.systemUptime - $0 < 3 } ?? false
            return Status(seconds: mixer?.seconds ?? 0, level: mixer?.level ?? 0,
                          hasMicrophone: recent, error: failure)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { self.failure = error }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let mixer, failure == nil, sample.isValid, sample.dataReadiness == .ready,
              sample.numSamples > 0, type == .microphone || type == .audio else { return }
        do {
            try sample.withAudioBufferList { list, _ in
                guard let description = sample.formatDescription,
                      let buffer = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(cmAudioFormatDescription: description),
                                                    bufferListNoCopy: list.unsafePointer) else {
                    throw RecorderError.invalidBuffer
                }
                try mixer.append(buffer, at: sample.presentationTimeStamp.seconds, microphone: type == .microphone)
                if type == .microphone { lastMicrophone = ProcessInfo.processInfo.systemUptime }
            }
        } catch { failure = error }
    }

    func stop() {
        // Drain callbacks already queued and close the file before letting NotesStore continue.
        // Late callbacks from ScreenCaptureKit see a nil mixer.
        stream?.stopCapture(completionHandler: nil)
        stream = nil
        queue.sync {
            do { try mixer?.close() } catch { failure = error }
            mixer = nil
        }
    }
}

/// Both ScreenCaptureKit outputs carry presentation timestamps. Mix into one mono
/// timeline with a short holdback for out-of-order callbacks, even when one input
/// goes silent. Memory use is independent of the length of the meeting.
final class MeetingAudioMixer {
    private let file: AVAudioFile
    private var micConverter: AVAudioConverter?
    private var systemConverter: AVAudioConverter?
    private var origin: Double?
    private var written = 0
    private var pending = [Float]()
    private(set) var level: Double = 0
    var seconds: Double { Double(written + pending.count) / file.processingFormat.sampleRate }

    init(url: URL) throws {
        file = try AVAudioFile(forWriting: url, settings: meetingAudioSettings)
    }

    func append(_ source: AVAudioPCMBuffer, at time: Double, microphone: Bool) throws {
        guard time.isFinite else { throw RecorderError.invalidBuffer }
        let target = file.processingFormat
        let rate = target.sampleRate
        var converter = microphone ? micConverter : systemConverter
        if converter?.inputFormat != source.format {
            converter = AVAudioConverter(from: source.format, to: target)
            converter?.primeMethod = .none
            if microphone { micConverter = converter } else { systemConverter = converter }
        }
        let capacity = ceil(Double(source.frameLength) * rate / source.format.sampleRate) + 64
        guard let converter, let buffer = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(capacity)) else {
            throw RecorderError.invalidBuffer
        }
        var consumed = false
        var error: NSError?
        let result = converter.convert(to: buffer, error: &error) { _, status in
            if consumed { status.pointee = .noDataNow; return nil }
            consumed = true
            status.pointee = .haveData
            return source
        }
        if let error { throw error }
        guard result != .error, let samples = buffer.floatChannelData?[0] else { throw RecorderError.invalidBuffer }
        if origin == nil { origin = time }
        let offset = ((time - (origin ?? time)) * rate).rounded() - Double(written)
        // A device clock reset must not generate a huge silence allocation.
        guard abs(offset) < 5 * rate else { throw RecorderError.invalidBuffer }
        let start = Int(offset)
        let count = Int(buffer.frameLength)
        guard start + count > 0 else { return }
        if start + count > pending.count {
            pending.append(contentsOf: repeatElement(0, count: start + count - pending.count))
        }
        for i in max(0, -start)..<count {
            pending[start + i] += samples[i] * 0.65
        }
        let holdback = Int(rate * 0.3)
        if pending.count >= holdback + 1024 { try write(pending.count - holdback) }
    }

    private func write(_ count: Int) throws {
        guard count > 0 else { return }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(count)),
              let samples = buffer.floatChannelData?[0] else { throw RecorderError.invalidBuffer }
        buffer.frameLength = AVAudioFrameCount(count)
        var power = 0.0
        for i in 0..<count {
            let value = min(1, max(-1, pending[i]))
            samples[i] = value
            power += Double(value * value)
        }
        level = min(1, max(0, (10 * log10(max(1e-6, power / Double(count))) + 60) / 60))
        try file.write(from: buffer)
        pending.removeFirst(count)
        written += count
    }

    func close() throws {
        defer { file.close() }
        try write(pending.count)
    }
}

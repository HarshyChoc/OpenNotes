import AVFoundation
import XCTest
@testable import OpenNotesMac

/// Exercises the production converters and AAC writer without opening an input device.
final class MacAudioTests: XCTestCase {
    func testDelayedStereoAndMonoInputsShareOneTimeline() async throws {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: output) }
        let mixer = try MeetingAudioMixer(url: output)
        let mic = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let system = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))

        // Two seconds of simultaneous tones in 10 ms callbacks. The system
        // callbacks arrive 200 ms later than their microphone counterparts.
        for i in 0..<220 {
            if i < 200 {
                try mixer.append(tone(440, mic, i), at: 1000 + Double(i) / 100, microphone: true)
            }
            if i >= 20 {
                let index = i - 20
                try mixer.append(tone(880, system, index), at: 1000 + Double(index) / 100, microphone: false)
            }
        }
        XCTAssertGreaterThan(mixer.level, 0)
        XCTAssertLessThanOrEqual(mixer.level, 1)
        try mixer.close()

        let seconds = await AudioChunks.duration(of: output)
        XCTAssertEqual(seconds, 2, accuracy: 0.1)
        let input = try AVAudioFile(forReading: output)
        let rate = input.processingFormat.sampleRate
        XCTAssertEqual(rate, 24_000)
        XCTAssertEqual(input.processingFormat.channelCount, 1)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: AVAudioFrameCount(input.length)))
        try input.read(into: buffer)
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        func magnitude(_ frequency: Double) -> Double {
            var cosine = 0.0, sine = 0.0
            for i in 0..<Int(buffer.frameLength) {
                let angle = 2 * Double.pi * frequency * Double(i) / rate
                cosine += cos(angle) * Double(samples[i])
                sine += sin(angle) * Double(samples[i])
            }
            return 2 * hypot(cosine, sine) / Double(buffer.frameLength)
        }
        XCTAssertGreaterThan(magnitude(440), 0.1)
        XCTAssertGreaterThan(magnitude(880), 0.1)
        XCTAssertLessThan(magnitude(1200), 0.01)
    }

    private func tone(_ frequency: Double, _ format: AVAudioFormat, _ index: Int) throws -> AVAudioPCMBuffer {
        let frames = Int(format.sampleRate / 100)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0..<Int(format.channelCount) {
            for frame in 0..<frames {
                let time = Double(index * frames + frame) / format.sampleRate
                channels[channel][frame] = Float(0.35 * sin(2 * Double.pi * frequency * time))
            }
        }
        return buffer
    }

    #if DEBUG
    @MainActor
    func testSyntheticPauseAndResumeFinalizeDistinctReadableSegments() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.arguments.contains("-synthetic-mic"),
                          "Launch the Debug test host with -synthetic-mic to exercise fixture capture.")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = MeetingRecorder()
        var finalized = [URL]()
        recorder.onSegmentFinalized = { url, length in
            XCTAssertGreaterThan(length, 0)
            finalized.append(url)
        }
        try await recorder.start(fileURL: directory.appendingPathComponent("first.m4a"))
        XCTAssertTrue(recorder.isRecording)
        XCTAssertGreaterThan(recorder.level, 0)
        recorder.pause()
        let firstDuration = recorder.duration
        XCTAssertGreaterThan(firstDuration, 0)
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(recorder.level, 0)
        try await recorder.resume()
        recorder.pause()
        recorder.pause()
        XCTAssertEqual(recorder.duration, firstDuration * 2, accuracy: 0.02)
        XCTAssertEqual(recorder.segmentURLs, finalized)
        XCTAssertEqual(Set(finalized).count, 2)
        XCTAssertEqual(finalized.count, 2)
        for segment in finalized {
            let actual = await AudioChunks.duration(of: segment)
            XCTAssertEqual(actual, firstDuration, accuracy: 0.1)
            let input = try AVAudioFile(forReading: segment)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: 4096))
            try input.read(into: pcm)
            XCTAssertGreaterThan(pcm.frameLength, 0)
        }
    }
    #endif
}

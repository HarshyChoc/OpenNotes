import XCTest
@testable import OpenNotesMac

final class MacTranscriptImportTests: XCTestCase {
    func testSRTWithMultilineCuesCRLFAndSpeakerLabels() throws {
        let input = "1\r\n00:00:01,300 --> 00:00:03,450\r\nAlex: one\r\ntwo\r\n\r\n2\r\n01:02:06,000 --> 01:02:07,000\r\nHarsh: café"
        let cues = try MacTranscriptImport.parse(input, fileExtension: "SRT")
        XCTAssertEqual(cues.map(\.speaker), ["Alex", "Harsh"])
        XCTAssertEqual(cues.map(\.text), ["one two", "café"])
        XCTAssertEqual(cues.map(\.start), [1.3, 3726])
        XCTAssertEqual(cues.map(\.end), [3.45, 3727])
        XCTAssertEqual(Set(cues.map(\.id)).count, 2)
    }

    func testWebVTTKeepsVoiceAndTimesWithoutCueMetadata() throws {
        let input = """
        \u{feff}WEBVTT

        NOTE This comment is not a speaker
        It spans lines.

        cue-123
        00:03.000 --> 00:05.750 align:start
        <v Alice><b>Test &amp; verify</b></v>

        00:06.000 --> 00:08.000
        Bob: Yes.
        """
        let cues = try MacTranscriptImport.parse(input, fileExtension: "vtt")
        XCTAssertEqual(cues.map(\.speaker), ["Alice", "Bob"])
        XCTAssertEqual(cues.map(\.text), ["Test & verify", "Yes."])
        XCTAssertEqual(cues.map(\.start), [3, 6])
        XCTAssertEqual(cues.map(\.end), [5.75, 8])
    }

    func testPlainTextPreservesUnattributedTextAndSubsequentColons() throws {
        let cues = try MacTranscriptImport.parse("First line\n\nAlex: Bob: third\nhttps://example.com", fileExtension: "txt")
        XCTAssertEqual(cues.map(\.text), ["First line", "Bob: third", "https://example.com"])
        XCTAssertEqual(cues.map(\.speaker), ["Speaker", "Alex", "Speaker"])
        XCTAssertTrue(cues.allSatisfy { $0.start == nil && $0.end == nil })
    }

    func testBadInputDoesNotCreateAnEmptyOrPartiallyTimedMeeting() {
        for input in ["1\n01:00 --> 00:30\nBad times", "nonsense", "1\n00:01 --> 00:02\nGood\n\n2\nUntimed words", "1\n01:00 --> 01:99\nBad second",
                      "1\n00:01 --> 00:02\nOK\n\n2\n00:03 --> NaN:12\nBad"] {
            XCTAssertThrowsError(try MacTranscriptImport.parse(input, fileExtension: "srt"))
        }
        XCTAssertThrowsError(try MacTranscriptImport.parse(" \n\t", fileExtension: "txt"))
        XCTAssertThrowsError(try MacTranscriptImport.parse("WEBVTT\n\nNOTE\nComment", fileExtension: "vtt"))
    }

    func testReadUTF16WithByteOrderMark() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: url) }
        let text = "李: 你好"
        try XCTUnwrap(text.data(using: .utf16)).write(to: url)
        XCTAssertEqual(try MacTranscriptImport.readSource(url), text)
    }
}

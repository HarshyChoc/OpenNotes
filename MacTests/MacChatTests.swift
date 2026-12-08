import CoreGraphics
import XCTest
@testable import OpenNotesMac

final class MacChatTests: XCTestCase {
    func testAttachmentsRenderAllPagesOrRejectTheImport() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let text = folder.appendingPathComponent("brief.md")
        let pdf = folder.appendingPathComponent("notes.pdf")
        let jpeg = folder.appendingPathComponent("image.jpg")
        try "# Test meeting\nSet a date".write(to: text, atomically: true, encoding: .utf8)
        let page = try XCTUnwrap(MacChatFiles.load([text], available: 4).first)
        try page.write(to: jpeg)
        var bounds = CGRect(x: 0, y: 0, width: 480, height: 640)
        let canvas = try XCTUnwrap(CGContext(pdf as CFURL, mediaBox: &bounds, nil))
        for _ in 0..<2 {
            canvas.beginPDFPage(nil)
            canvas.fill(CGRect(x: 10, y: 10, width: 10, height: 10))
            canvas.endPDFPage()
        }
        canvas.closePDF()

        let files = [text, pdf, jpeg]
        let pages = try MacChatFiles.load(files, available: 4)
        XCTAssertEqual(pages.count, 4)
        XCTAssertTrue(pages.allSatisfy { $0.starts(with: [0xFF, 0xD8, 0xFF]) && $0.count <= 3_000_000 })
        XCTAssertThrowsError(try MacChatFiles.load(files, available: 3)) {
            XCTAssertEqual($0.localizedDescription, MacChatFiles.limitMessage)
        }
        try String(repeating: "Test\n", count: 10_000).write(to: text, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try MacChatFiles.load([text], available: 4)) {
            XCTAssertEqual($0.localizedDescription, MacChatFiles.limitMessage)
        }
    }

    func testCitationIsVerifiedAgainstCurrentSourceAndTurn() {
        let turn = TranscriptTurn(speaker: "Alex", text: "Send the proposal this Tuesday.")
        var note = Meeting(privateNotes: "Call after lunch.", summary: "Proposal review", turns: [turn])
        let citation = Citation(noteID: note.id, turnID: turn.id, quote: "this Tuesday")
        XCTAssertEqual(MacChatSource.resolve(citation, in: note), .transcript(turn.id))
        note.turns[0].text = "Next week."
        XCTAssertNil(MacChatSource.resolve(citation, in: note))
        note.turns = [TranscriptTurn(speaker: "Alex", text: turn.text)]
        XCTAssertNil(MacChatSource.resolve(citation, in: note))
        XCTAssertEqual(MacChatSource.resolve(Citation(noteID: note.id, quote: "after lunch"), in: note), .privateNotes)
        XCTAssertEqual(MacChatSource.resolve(Citation(noteID: note.id, quote: "proposal review"), in: note), .summary)
        XCTAssertNil(MacChatSource.resolve(Citation(noteID: UUID(), quote: "after lunch"), in: note))
        XCTAssertNil(MacChatSource.resolve(Citation(noteID: note.id, quote: ""), in: note))
    }
}

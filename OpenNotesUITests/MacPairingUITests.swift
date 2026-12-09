import XCTest

/// These two phases run on either side of a Mac app-host restart. The driver
/// hands off only the pairing code and identifiers. All notebook data travels
/// through the application's real HTTP sync and file persistence paths.
@MainActor
final class MacPairingUITests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment
    private let app = XCUIApplication()

    private func launch(reset: Bool = false, offline: Bool = false) throws {
        continueAfterFailure = false
        guard env["OPENNOTES_MAC_SYNC_TEST"] == "1" else {
            throw XCTSkip("Run scripts/test-mac-sync with a dedicated simulator.")
        }
        let nonce = try XCTUnwrap(env["OPENNOTES_QA_SYNC_RUN"].flatMap(UUID.init(uuidString:)))
        let base = try XCTUnwrap(env["OPENNOTES_GATEWAY_URL"])
        guard let port = URL(string: base)?.port, port > 1024, base == "http://127.0.0.1:\(port)" else {
            throw XCTSkip("Only the isolated gateway on loopback is supported.")
        }
        app.launchArguments = ["-ui-testing", "-synthetic-mic"] + (reset ? ["-reset-test-data"] : [])
        app.launchEnvironment["OPENNOTES_QA_SYNC_RUN"] = nonce.uuidString
        app.launchEnvironment["OPENNOTES_GATEWAY_URL"] = offline ? "http://127.0.0.1:1" : base
        app.launch()
        XCTAssertTrue(app.buttons["home.settings"].waitForExistence(timeout: 15))
    }

    private func press(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let button = app.buttons[name].firstMatch
        XCTAssertTrue(button.exists || button.waitForExistence(timeout: 8), "Missing \(name)", file: file, line: line)
        button.tap()
    }

    private func row(_ key: String) throws -> XCUIElement {
        let id = try XCTUnwrap(env["OPENNOTES_ID_" + key])
        return app.buttons["meeting.row." + id].firstMatch
    }

    private func reveal(_ item: XCUIElement) {
        for _ in 0..<6 {
            if item.exists && item.isHittable { return }
            app.swipeUp()
        }
        XCTAssertTrue(item.exists && item.isHittable)
    }

    private func settings() {
        press("home.settings")
        let sync = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Device sync")).firstMatch
        reveal(sync)
        sync.tap()
    }

    private func screenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func verifyText(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        let item = app.staticTexts.matching(NSPredicate(format: "label == %@", text)).firstMatch
        XCTAssertTrue(item.exists || item.waitForExistence(timeout: 10), "Missing \(text)", file: file, line: line)
    }

    func testRedeemEditAndTrash() throws {
        try launch(reset: true)
        defer { app.terminate() }
        settings()
        let field = app.secureTextFields["sync.joinCode"]
        reveal(field)
        field.tap()
        field.typeText(try XCTUnwrap(env["OPENNOTES_PAIR_CODE"]) + "\n")
        reveal(app.buttons["sync.join"])
        press("sync.join")
        press("Join and sync")
        let paired = app.staticTexts["Device paired."]
        let deadline = Date().addingTimeInterval(20)
        while !paired.exists && Date() < deadline { app.swipeUp() }
        reveal(paired)
        app.terminate()
        // The downloaded note must be available from disk even without a sync.
        try launch(offline: true)
        let main = try row("main")
        XCTAssertTrue(main.waitForExistence(timeout: 10))
        XCTAssertTrue(main.label.contains("Mac planning note"))
        press("home.openFolders")
        let folder = app.buttons["folder.row." + (try XCTUnwrap(env["OPENNOTES_ID_folder"]))].firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 10))
        XCTAssertTrue(folder.label.contains("Planning team"))
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Mac only'")).firstMatch.exists)
        folder.tap()
        let filed = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Mac planning note'")).firstMatch
        XCTAssertTrue(filed.waitForExistence(timeout: 10))
        screenshot("Mac folder on iPhone")
        filed.tap()
        verifyText("Draft from Mac.")
        press("note.privateNotes")
        verifyText("Remember the amber sample.")
        press("note.privateNotes")
        press("note.transcript")
        verifyText("We agreed on Friday.")
        screenshot("Mac transcript on iPhone")
        press("Close")
        press("note.editSummary")
        let editor = app.textViews["note.markdown"]
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        XCTAssertEqual(editor.value as? String, "Draft from Mac.")
        editor.tap()
        // iOS may position the insertion point at either end when re-opening
        // TextEditor. Require the exact edit and preservation of the original.
        editor.typeText("Edited on iPhone.")
        let edited = try XCTUnwrap(editor.value as? String)
        XCTAssertTrue(edited.contains("Edited on iPhone."))
        XCTAssertEqual(edited.replacingOccurrences(of: "Edited on iPhone.", with: ""), "Draft from Mac.")
        press("note.saveSummary")
        verifyText(edited)
        app.terminate()
        try launch(offline: true)
        for key in ["trash", "conflict"] {
            let note = try row(key)
            XCTAssertTrue(note.waitForExistence(timeout: 8))
            note.tap()
            press("More note actions")
            press("Move to trash")
            XCTAssertTrue(note.waitForNonExistence(timeout: 8))
        }
        app.terminate()
        try launch()
        settings()
        let success = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Synced at '")).firstMatch
        XCTAssertTrue(success.waitForExistence(timeout: 15), "Automatic sync must upload pending offline edits.")
    }

    func testVerifyMacResolutionAfterRestart() throws {
        try launch()
        defer { app.terminate() }
        let restored = try row("trash")
        XCTAssertTrue(restored.waitForExistence(timeout: 15))
        XCTAssertTrue(restored.label.contains("Restore rehearsal"))
        app.terminate()
        try launch(offline: true)
        let main = try row("main")
        XCTAssertTrue(main.waitForExistence(timeout: 8))
        XCTAssertTrue(main.label.contains("Reviewed on Mac"))
        XCTAssertTrue(try row("trash").exists)
        XCTAssertTrue(try row("conflict").exists)
        screenshot("Restored and resolved on iPhone")
        main.tap()
        let summary = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Edited on iPhone.'")).firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 8))
        XCTAssertEqual(summary.label.replacingOccurrences(of: "Edited on iPhone.", with: ""), "Draft from Mac.")
        screenshot("Round trip on iPhone")
        press("Back")
        try row("conflict").tap()
        verifyText("Newer Mac edit.")
        press("Back")
        press("home.openFolders")
        let recovered = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Recovered filing'")).firstMatch
        XCTAssertTrue(recovered.waitForExistence(timeout: 8))
    }
}

import XCTest

/// Exercises the app as a user on iPhone. The fixture gateway sits across a real
/// HTTP boundary, and the bundled recording uses the production upload path.
final class OpenNotesLifecycleUITests: XCTestCase {
    private var app: XCUIApplication!
    private let credentialNamespace = UUID().uuidString
    private let title = "QA rehearsal"
    private let privateBody = "Personal amber reminder"
    private let transcript = "Synthetic fixture transcript."
    private let folderName = "Rehearsals"
    private var fixtureURL: String {
        ProcessInfo.processInfo.environment["OPENNOTES_GATEWAY_URL"] ?? "http://127.0.0.1:8766"
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        try requireFixture(at: fixtureURL)
    }

    override func tearDownWithError() throws {
        if app.state != .notRunning { app.terminate() }
    }

    func testRecordingSearchAndChatCitation() {
        launch(reset: true)
        assertPresent(app.staticTexts["Your notes will appear here."])
        screenshot("01-fresh-home")
        beginNote()
        input(app.descendants(matching: .any)["capture.title"].firstMatch, title)
        input(app.textViews["capture.privateNotes"], privateBody)
        screenshot("02-recording")
        press("capture.pause")
        assertPresent(app.buttons["capture.resume"])
        screenshot("03-paused")
        press("capture.close")
        openTimelineNote()
        XCTAssertEqual(app.textViews["capture.privateNotes"].value as? String, privateBody)
        press("capture.resume")
        assertPresent(app.buttons["capture.pause"])
        endRecording()
        openReaderAfterFinish()
        assertSummary()
        screenshot("04-finished-note")

        press("note.privateNotes")
        XCTAssertEqual(app.staticTexts["note.privateNotes.body"].label, privateBody)
        press("note.privateNotes")
        press("note.transcript")
        assertPresent(app.staticTexts[transcript].firstMatch)
        screenshot("05-transcript")
        press("Close")

        press("Back")

        press("home.search")
        let search = app.textFields["search.query"]
        input(search, title)
        assertPresent(buttonContaining(title))
        press("Clear search query")
        input(search, privateBody)
        assertPresent(buttonContaining("MY NOTES"))
        screenshot("07-private-note-search")
        press("Clear search query")
        input(search, "unfindable")
        assertPresent(app.staticTexts["No results"])
        press("Back")

        press("home.askAnything")
        input(app.descendants(matching: .any)["chat.composer"].firstMatch, "What does the transcript say?")
        press("chat.send")
        assertPresent(app.staticTexts["SOURCES"])
        let citation = app.buttons["chat.citation"].firstMatch
        assertPresent(citation)
        screenshot("08-chat-citation")
        citation.tap()
        assertPresent(app.navigationBars["Transcript"])
        assertPresent(app.staticTexts[transcript].firstMatch)
        assertPresent(app.descendants(matching: .any)["transcript.citedTurn"].firstMatch)
        screenshot("09-citation-opened")
    }

    func testPublishedSummaryExcludesPrivateNotesAndCanBeRevoked() {
        launch(reset: true)
        beginNote()
        input(app.descendants(matching: .any)["capture.title"].firstMatch, title)
        input(app.textViews["capture.privateNotes"], privateBody)
        endRecording()
        openReaderAfterFinish()
        assertSummary()
        press("Share notes")
        let publishedEditor = app.textFields.matching(NSPredicate(format: "identifier == %@ OR placeholderValue == %@", "sharing.summaryDraft", "Write a shareable summary")).firstMatch
        input(publishedEditor, "Published rehearsal recap.")
        press("Publish summary")
        assertPresent(app.buttons["Create summary link"])
        screenshot("06-sharing-options")
        press("Create summary link")
        verifySummaryLink()
        press("Done")
    }

    func testInterruptedRecordingFailedUploadAndRetryAfterRelaunch() {
        // Closed loopback port forces a real URLSession connection failure.
        launch(reset: true, endpoint: "http://127.0.0.1:1")
        beginNote()
        input(app.descendants(matching: .any)["capture.title"].firstMatch, title)
        input(app.textViews["capture.privateNotes"], privateBody)
        app.terminate()
        launch(reset: false, endpoint: "http://127.0.0.1:1")
        openTimelineNote()
        assertPresent(app.buttons["capture.resume"])
        XCTAssertEqual(app.textViews["capture.privateNotes"].value as? String, privateBody)
        screenshot("10-recovered-draft")
        endRecording()
        assertPresent(app.buttons["Retry"].firstMatch)
        screenshot("11-failed-upload")
        app.terminate()
        launch(reset: false)
        openTimelineNote()
        press("Retry")
        assertSummary()
        screenshot("12-retry-finished")
        app.terminate()
        launch(reset: false)
        openTimelineNote()
        assertSummary()
        press("note.privateNotes")
        XCTAssertEqual(app.staticTexts["note.privateNotes.body"].label, privateBody)
        press("note.transcript")
        assertPresent(app.staticTexts[transcript].firstMatch)
    }

    func testFolderFilingAndAppearance() {
        launch(reset: true)
        beginNote()
        input(app.descendants(matching: .any)["capture.title"].firstMatch, title)
        press("capture.pause")
        press("capture.close")
        press("home.openFolders")
        press("folders.create")
        input(app.textFields["folders.name"], folderName)
        press("folders.save")
        let folder = buttonContaining(folderName)
        assertPresent(folder)
        folder.tap()
        press("folder.addNotes")
        buttonContaining(title).tap()
        press("folder.notesSave")
        assertPresent(buttonContaining(title))
        screenshot("13-filed-note")

        app.terminate()
        launch(reset: false)
        press("home.settings")
        let picker = app.segmentedControls.firstMatch
        assertPresent(picker)
        picker.buttons["Light"].tap()
        XCTAssertTrue(picker.buttons["Light"].isSelected)
        screenshot("14-settings-light")
        picker.buttons["Dark"].tap()
        XCTAssertTrue(picker.buttons["Dark"].isSelected)
        screenshot("15-settings-dark")
        app.terminate()
        launch(reset: false)
        press("home.settings")
        XCTAssertTrue(app.segmentedControls.firstMatch.buttons["Dark"].isSelected)
        app.segmentedControls.firstMatch.buttons["Auto"].tap()
    }

    func testCompletedCarrierFixtureImportsOnce() throws {
        // The second, opt-in local process serves an already-completed recording.
        let carrier = "http://127.0.0.1:8767"
        let status = try XCTUnwrap(URL(string: carrier + "/v1/status"))
        try XCTSkipUnless((try? Data(contentsOf: status)) != nil, "Start the offline completed-call fixture on port 8767 to run carrier import QA.")
        try requireFixture(at: carrier)
        launch(reset: true, endpoint: carrier)
        press("home.calls")
        assertPresent(app.staticTexts["Offline call fixture"])
        assertPresent(app.staticTexts["Saved to notes"])
        screenshot("23-carrier-import")
        press("Back")
        let callTitle = "Call to +12025550101"
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "meeting.row.", callTitle))
        XCTAssertEqual(rows.count, 1)
        rows.firstMatch.tap()
        assertSummary()
        press("note.transcript")
        assertPresent(app.staticTexts[transcript].firstMatch)
        screenshot("24-carrier-transcript")
        app.terminate()
        launch(reset: false, endpoint: carrier)
        press("home.calls")
        assertPresent(app.staticTexts["Saved to notes"])
        press("Back")
        XCTAssertEqual(rows.count, 1)
    }

    func testReviewedAgentEditPersistsOnlyAfterApply() {
        launch(reset: true)
        beginNote()
        input(app.descendants(matching: .any)["capture.title"].firstMatch, title)
        press("capture.pause")
        press("capture.close")
        press("home.askAnything")
        previewRename()
        press("action.cancel")
        press("Back")
        assertPresent(buttonContaining(title))

        press("home.askAnything")
        previewRename()
        screenshot("16-agent-change-preview")
        press("action.apply")
        app.terminate()
        launch(reset: false)
        assertPresent(buttonContaining("Planning"))
        XCTAssertFalse(buttonContaining(title).exists)
    }

    private func previewRename() {
        press("chat.actions")
        input(app.descendants(matching: .any)["action.instruction"].firstMatch, "Rename this note to Planning")
        press("action.preview")
        let after = app.staticTexts["action.after"]
        assertPresent(after)
        XCTAssertEqual(after.label, "Planning")
    }

    private func verifySummaryLink() {
        let preview = app.descendants(matching: .any).matching(identifier: "Preview on this device").firstMatch
        assertPresent(preview)
        preview.tap()
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        XCTAssertTrue(safari.wait(for: .runningForeground, timeout: 10))
        let page = safari.webViews.firstMatch
        assertPresent(page)
        let text = page.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Published rehearsal recap.")).firstMatch
        assertPresent(text)
        XCTAssertFalse(page.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", privateBody)).firstMatch.exists)
        XCTAssertFalse(page.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", transcript)).firstMatch.exists)
        app.activate()
        assertPresent(app.buttons["Revoke summary link"])
        press("Revoke summary link")
        assertPresent(app.buttons["Create summary link"])
    }

    private func requireFixture(at endpoint: String) throws {
        let url = try XCTUnwrap(URL(string: endpoint))
        XCTAssertTrue(["127.0.0.1", "localhost", "[::1]"].contains(url.host ?? ""))
        let bytes = try Data(contentsOf: url.appendingPathComponent("v1/status"))
        let status = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(status["fixture"] as? Bool, true, "Start the local gateway with OPENNOTES_PROVIDER=fixture before running synthetic tests.")
    }

    private func launch(reset: Bool, endpoint: String? = nil) {
        app.launchArguments = ["-ui-testing", "-synthetic-mic"]
        if reset { app.launchArguments.append("-reset-test-data") }
        app.launchEnvironment["OPENNOTES_GATEWAY_URL"] = endpoint ?? fixtureURL
        app.launchEnvironment["OPENNOTES_QA_SYNC_RUN"] = credentialNamespace
        app.launch()
        let newNote = app.buttons["home.newNote"]
        assertPresent(newNote)
        // XCTest can attach to an instance opened by iOS before the runner’s launch.
        // Check the existing control before touching any notebook or microphone.
        if newNote.value as? String != "Synthetic test notebook" {
            app.terminate()
            app.launch()
            assertPresent(newNote)
        }
        XCTAssertEqual(newNote.value as? String, "Synthetic test notebook")
    }

    private func beginNote() {
        press("home.newNote")
        assertPresent(app.buttons["capture.pause"])
    }

    private func endRecording() {
        if app.buttons["Hide keyboard"].exists { press("Hide keyboard") }
        press("capture.finish")
        press("End and generate notes")
    }

    private func openTimelineNote() {
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "meeting.row.")).firstMatch
        assertPresent(row)
        XCTAssertTrue(row.label.contains(title) || row.staticTexts[title].exists)
        row.tap()
    }

    private func openReaderAfterFinish() {
        if !app.buttons["note.transcript"].waitForExistence(timeout: 3) {
            if app.buttons["capture.close"].exists { press("capture.close") }
            if app.buttons["home.newNote"].exists { openTimelineNote() }
        }
        assertPresent(app.buttons["note.transcript"])
    }

    private func assertSummary(file: StaticString = #filePath, line: UInt = #line) {
        let summary = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", "The participants discussed the fixture meeting.")).firstMatch
        assertPresent(summary, file: file, line: line)
    }

    private func buttonContaining(_ text: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", text)).firstMatch
    }

    private func input(_ field: XCUIElement, _ text: String, file: StaticString = #filePath, line: UInt = #line) {
        assertPresent(field, file: file, line: line)
        field.tap()
        field.typeText(text)
    }

    private func press(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let button = app.buttons[name].firstMatch
        assertPresent(button, file: file, line: line)
        button.tap()
    }

    private func assertPresent(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.waitForExistence(timeout: 12), "Missing \(element)", file: file, line: line)
    }

    private func screenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

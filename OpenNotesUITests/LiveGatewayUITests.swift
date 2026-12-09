import XCTest

/// Opt-in live acceptance. The dedicated scheme runs with a synthetic microphone
/// and the real loopback development gateway. No key is installed on the phone.
final class LiveGatewayUITests: XCTestCase {
    func testSpokenRehearsalToCitedAnswer() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["OPENNOTES_LIVE_QA"] == "1",
                          "The OpenNotesLive scheme opts in to billable calls for the synthetic rehearsal.")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-synthetic-mic"]
        app.launchEnvironment["OPENNOTES_GATEWAY_URL"] = "http://127.0.0.1:8765"
        app.launch()
        let title = "Lantern rehearsal (OpenNotes sample)"
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "meeting.row.", title)).firstMatch
        let new = app.buttons["home.newNote"]
        XCTAssertTrue(new.waitForExistence(timeout: 15))
        if row.exists {
            row.tap()
        } else {
            new.tap()
            XCTAssertTrue(app.buttons["capture.pause"].waitForExistence(timeout: 15))
            let field = app.descendants(matching: .any).matching(identifier: "capture.title").firstMatch
            field.tap(); field.typeText(title)
            let notes = app.textViews["capture.privateNotes"]; notes.tap(); notes.typeText("Focus on the rehearsal plan.")
            if app.buttons["Hide keyboard"].exists { app.buttons["Hide keyboard"].tap() }
            let end = app.buttons["capture.finish"]; end.tap()
            app.buttons["End and generate notes"].tap()
        }
        let transcriptButton = app.buttons["note.transcript"]
        if !transcriptButton.waitForExistence(timeout: 2), app.buttons["capture.finish"].exists, app.buttons["capture.finish"].label == "Retry" {
            app.buttons["capture.finish"].tap()
        }
        if !transcriptButton.exists {
            let readerOrHome = NSPredicate { _, _ in transcriptButton.exists || (row.exists && new.isHittable && !app.buttons["capture.close"].exists) }
            _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: readerOrHome, object: app)], timeout: 95)
            if row.exists && !transcriptButton.exists && new.isHittable { row.tap() }
        }
        if app.buttons["Retry"].exists { app.buttons["Retry"].tap() }
        XCTAssertTrue(transcriptButton.waitForExistence(timeout: 60), "Summary reader should open after real transcription and enhancement")
        attach("01-live-summary", app)
        transcriptButton.tap()
        let spoken = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@ AND label CONTAINS[c] %@", "lantern", "Friday")).firstMatch
        XCTAssertTrue(spoken.waitForExistence(timeout: 10), "The uploaded audio must actually be transcribed")
        attach("02-live-transcript", app)
        app.buttons["Close"].tap()
        let ask = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Ask")).firstMatch
        XCTAssertTrue(ask.waitForExistence(timeout: 6)); ask.tap()
        let composer = app.descendants(matching: .any).matching(identifier: "chat.composer").firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 8)); composer.tap()
        composer.typeText("According to the transcript, what is the rehearsal code? Quote the exact words and cite the speaker turn.")
        app.buttons["chat.send"].tap()
        let citation = app.buttons["chat.citation"].firstMatch
        XCTAssertTrue(citation.waitForExistence(timeout: 80), "Luna must return a source the app can resolve")
        let answer = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", "copper teapot")).firstMatch
        XCTAssertTrue(answer.waitForExistence(timeout: 6))
        attach("03-live-answer", app)
        citation.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "transcript.citedTurn").firstMatch.waitForExistence(timeout: 15))
        attach("04-live-cited-turn", app)
    }
    private func attach(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot)
    }
}

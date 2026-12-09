import XCTest

/// Uses the UI-test notebook. It never signs into a provider, records audio,
/// changes the user's keyboard or sends the diagnostic report.
final class ProductSettingsUITests: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() {
        continueAfterFailure = false
        app.launchArguments = ["-ui-testing", "-opennotes.theme", "dark"]
        app.launchEnvironment["OPENNOTES_GATEWAY_URL"] = "http://127.0.0.1:1"
        app.launch()
        app.buttons["home.settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 8))
    }

    func testDeviceAndPrivacyRoutes() {
        open("Your year in notes", heading: "Year in review")
        back()
        open("OpenNotes for your computer", heading: "Desktop companion")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "On your Mac, open OpenNotes")).firstMatch.exists)
        app.buttons["Devices & sync"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Devices & sync"].waitForExistence(timeout: 5))
        back()
        XCTAssertTrue(app.navigationBars["Desktop companion"].waitForExistence(timeout: 5))
        scrollTo(app.buttons["Remind me tomorrow"])
        XCTAssertTrue(app.buttons["Remind me tomorrow"].exists)
        back()
        open("Chat & transcription", heading: "Chat & transcription")
        XCTAssertTrue(app.switches["Identify speakers"].exists)
        back()
        open("Voice typing", heading: "Voice typing")
        app.buttons["Set up your keyboard"].tap()
        XCTAssertTrue(app.navigationBars["Keyboard setup"].waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
        app.buttons["Voice preferences"].tap()
        XCTAssertTrue(app.navigationBars["Voice preferences"].waitForExistence(timeout: 5))
        back()
        back()
        open("Phone calls", heading: "Calls")
        back()
        open("Apple Watch recordings", heading: "Watch recordings")
        back()
        open("Device sync", heading: "Devices & sync")
        back()
        open("Data & privacy", heading: "Data & privacy")
        scrollTo(app.buttons["Prepare notebook JSON"])
        XCTAssertTrue(app.buttons["Prepare notebook JSON"].exists)
        back()
        open("Support diagnostics", heading: "Help & recovery")
        let diagnostics = app.switches["Include redacted diagnostics"]
        scrollTo(diagnostics)
        diagnostics.tap()
        let report = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Share report")).firstMatch
        XCTAssertTrue(report.exists && report.isEnabled)
    }

    private func open(_ title: String, heading: String) {
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] %@", title)).firstMatch
        scrollTo(row)
        row.tap()
        XCTAssertTrue(app.navigationBars[heading].waitForExistence(timeout: 5), heading)
    }

    private func scrollTo(_ element: XCUIElement) {
        for _ in 0..<12 {
            if element.exists && element.isHittable { return }
            app.swipeUp()
        }
        XCTFail("Could not reach \(element)")
    }

    private func back() { app.navigationBars.buttons.firstMatch.tap() }
}

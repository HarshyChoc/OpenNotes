import XCTest

final class PairedNotebookUITests: XCTestCase {
    @MainActor
    func testPairPullAndPersistFolderMembership() async throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let base = ProcessInfo.processInfo.environment["OPENNOTES_GATEWAY_URL"] ?? "http://127.0.0.1:8766"
        let origin = try XCTUnwrap(URL(string:base))
        try XCTSkipUnless(origin.scheme == "http" && ["127.0.0.1","localhost"].contains(origin.host ?? ""), "Requires the isolated loopback fixture.")
        let nonce = UUID().uuidString
        let mid = UUID().uuidString, fid = UUID().uuidString
        let title = "Paired planning " + String(nonce.prefix(6))
        let folderName = "Planning team " + String(nonce.prefix(6))

        func post(_ path: String, _ data: [String:Any], bearer: String? = nil) async throws -> [String:Any] {
            var request = URLRequest(url:origin.appendingPathComponent("v1/collab/").appendingPathComponent(path))
            request.httpMethod = "POST"; request.setValue("application/json",forHTTPHeaderField:"Content-Type")
            if let bearer { request.setValue("Bearer " + bearer,forHTTPHeaderField:"Authorization") }
            request.httpBody = try JSONSerialization.data(withJSONObject:data)
            let (bytes,response) = try await URLSession.shared.data(for:request)
            let status = try XCTUnwrap(response as? HTTPURLResponse).statusCode
            XCTAssertEqual(status,200,"Fixture failed at \(path)")
            return try XCTUnwrap(JSONSerialization.jsonObject(with:bytes) as? [String:Any])
        }
        let identity = try await post("identity",["device_label":"Fixture owner"])
        let owner = try XCTUnwrap(identity["device_token"] as? String)
        let metadata: [String:Any] = ["id":fid,"name":folderName,"description":"A synced folder","icon":"📁"]
        _ = try await post("folders/push",["folder_id":fid,"base_revision":0,"folder":metadata],bearer:owner)
        let meeting: [String:Any] = ["id":mid,"title":title,"status":"ready","createdAt":Date().timeIntervalSinceReferenceDate,
                                     "summary":"A complete planning note.","privateNotes":"Private planning detail.","turns":[],
                                     "folderIDs":[fid],"localRevision":0]
        _ = try await post("sync/push",["meeting_id":mid,"base_revision":0,"meeting":meeting],bearer:owner)
        let pairing = try await post("pair/create",[:],bearer:owner)
        let code = try XCTUnwrap(pairing["code"] as? String)

        func launch(reset: Bool) {
            app.launchArguments = ["-ui-testing","-synthetic-mic"] + (reset ? ["-reset-test-data"] : [])
            app.launchEnvironment["OPENNOTES_QA_SYNC_RUN"] = nonce
            app.launchEnvironment["OPENNOTES_GATEWAY_URL"] = base
            app.launch()
        }
        func reveal(_ item: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
            for _ in 0..<6 {
                if item.exists && item.isHittable { return }
                app.swipeUp()
            }
            XCTAssertTrue(item.exists && item.isHittable,"Expected visible item",file:file,line:line)
        }
        launch(reset:true)
        let settings = app.buttons["home.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout:10))
        settings.tap()
        let deviceSync = app.buttons.matching(NSPredicate(format:"label CONTAINS %@", "Device sync")).firstMatch
        reveal(deviceSync); deviceSync.tap()
        let field = app.secureTextFields["sync.joinCode"]
        reveal(field); field.tap(); field.typeText(code + "\n")
        let join = app.buttons["sync.join"]
        reveal(join); join.tap()
        app.buttons["Join and sync"].tap()
        let paired = app.staticTexts["Device paired."]
        let until = Date().addingTimeInterval(20)
        while !paired.exists && Date() < until { app.swipeUp() }
        reveal(paired)
        app.terminate()
        launch(reset:false)
        let homeNote = app.buttons["meeting.row." + mid].firstMatch
        XCTAssertTrue(homeNote.waitForExistence(timeout:10))
        XCTAssertTrue(homeNote.label.contains(title))
        app.buttons["home.openFolders"].tap()
        let folder = app.buttons["folder.row." + fid].firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout:10))
        XCTAssertTrue(folder.label.contains(folderName))
        folder.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format:"label CONTAINS %@",title)).firstMatch.waitForExistence(timeout:10))
        let attachment = XCTAttachment(screenshot:app.screenshot())
        attachment.name = "Paired notebook folder membership"
        attachment.lifetime = .keepAlways; add(attachment)
        app.terminate()
    }
}

import XCTest
@testable import OpenNotesMac

/// The driver alternates these two launches with the actual iOS app. No direct
/// writes to the sync database, Keychain or notebook files are used to seed data.
@MainActor
final class MacSyncTests: XCTestCase {
    private let environment = ProcessInfo.processInfo.environment
    private var sync: NotebookSync { NotebookSync.shared }

    private func fixture() async throws -> (URL, NotesStore) {
        continueAfterFailure = false
        let run = try requireDriverRun()
        let root = URL(fileURLWithPath: try XCTUnwrap(environment["OPENNOTES_MAC_QA_ROOT"]), isDirectory: true)
        let base = try XCTUnwrap(environment["OPENNOTES_GATEWAY_URL"])
        guard root.lastPathComponent == run, SyncPreferences.scope == ".qa." + run,
              let url = URL(string: base), url.host == "127.0.0.1", url.scheme == "http",
              let port = url.port, port > 1024, base == "http://127.0.0.1:\(port)" else {
            throw NotebookError.message("Refusing to run outside the dedicated Mac fixture scope.")
        }
        let (bytes, _) = try await URLSession.shared.data(from: url.appendingPathComponent("v1/status"))
        let status = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        guard status["fixture"] as? Bool == true else { throw NotebookError.message("Expected fixture mode.") }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "OpenNotes.PairingTests." + run))
        let store = NotesStore(storageDirectory: root.appendingPathComponent("Notebook"), defaults: defaults)
        XCTAssertEqual(store.gatewayURL, base)
        XCTAssertNil(store.notice)
        return (root.appendingPathComponent("pair.json"), store)
    }

    private func requireDriverRun() throws -> String {
        guard environment["OPENNOTES_MAC_SYNC_TEST"] == "1" else {
            throw XCTSkip("Run scripts/test-mac-sync with a dedicated simulator.")
        }
        return try XCTUnwrap(environment["OPENNOTES_QA_SYNC_RUN"].flatMap(UUID.init(uuidString:))).uuidString
    }

    func testSeedAndOfferPairing() async throws {
        let (handoff, store) = try await fixture()
        XCTAssertTrue(store.meetings.isEmpty)
        let folder = Folder(name: "Planning team", isPublic: true)
        let local = Folder(name: "Mac only")
        XCTAssertTrue(store.saveFolder(folder))
        XCTAssertTrue(store.saveFolder(local))
        let main = store.newDraft()
        XCTAssertTrue(store.update(main) {
            $0.title = "Mac planning note"
            $0.summary = "Draft from Mac."
            $0.privateNotes = "Remember the amber sample."
            $0.turns = [TranscriptTurn(speaker: "Sam", text: "We agreed on Friday.", start: 2, end: 4)]
            $0.folderIDs = [folder.id, local.id]
            $0.audioFiles = ["local.m4a"]
            $0.status = .ready
        })
        let trash = store.newDraft()
        XCTAssertTrue(store.update(trash) { $0.title = "Restore rehearsal"; $0.summary = "Recover me."; $0.status = .ready })
        let conflict = store.newDraft()
        XCTAssertTrue(store.update(conflict) { $0.title = "Concurrent edit"; $0.summary = "Original."; $0.status = .ready })
        _ = store.newDraft()
        await sync.run(store)
        XCTAssertTrue(sync.status.hasPrefix("Synced at "), sync.status)
        let result = try await CollabClient(base: store.gatewayURL).post("pair/create")
        let code = try XCTUnwrap(result["code"] as? String)
        // Leave an edit only on Mac so the next launch pushes against a stale revision.
        XCTAssertTrue(store.update(conflict) { $0.summary = "Mac offline edit." })
        let ids = ["main": main.uuidString, "folder": folder.id.uuidString, "trash": trash.uuidString,
                   "conflict": conflict.uuidString, "code": code]
        try JSONEncoder().encode(ids).write(to: handoff, options: .atomic)
    }

    func testReceiveEditsResolveConflictAndRestore() async throws {
        let (handoff, store) = try await fixture()
        let ids = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: handoff))
        func id(_ key: String) throws -> UUID { try XCTUnwrap(ids[key].flatMap(UUID.init(uuidString:))) }
        let main = try id("main"), trash = try id("trash"), conflict = try id("conflict")
        XCTAssertEqual(store.meeting(main)?.summary, "Draft from Mac.")
        XCTAssertEqual(store.meeting(conflict)?.summary, "Mac offline edit.")
        let headers = try await SharingSession.shared.currentAuthorizationHeaders(base: store.gatewayURL)
        XCTAssertFalse(headers.isEmpty, "Mac identity must survive process restart.")
        let client = CollabClient(base: store.gatewayURL)
        let devices = try await client.post("devices")
        XCTAssertEqual((devices["devices"] as? [[String: Any]])?.count, 2)
        await sync.run(store)
        let received = try XCTUnwrap(store.meeting(main))
        XCTAssertTrue(received.summary.contains("Edited on iPhone."))
        XCTAssertEqual(received.summary.replacingOccurrences(of: "Edited on iPhone.", with: ""), "Draft from Mac.")
        XCTAssertEqual(received.title, "Mac planning note")
        XCTAssertEqual(received.audioFiles, ["local.m4a"])
        XCTAssertEqual(received.privateNotes, "Remember the amber sample.")
        XCTAssertEqual(received.turns.first?.text, "We agreed on Friday.")
        XCTAssertEqual(received.turns.first?.speaker, "Sam")
        XCTAssertEqual(received.turns.first?.start, 2)
        XCTAssertEqual(received.turns.first?.end, 4)
        XCTAssertEqual(Set(received.folderIDs), Set(store.folders.map(\.id)))
        XCTAssertTrue(received.folderIDs.contains(try id("folder")))
        XCTAssertTrue(store.trashItems.contains { $0.id == trash && $0.deletedAt != nil })
        XCTAssertNil(store.meeting(trash))
        XCTAssertEqual(sync.conflicts.map(\.id), [conflict], sync.status)
        let choice = try XCTUnwrap(sync.conflicts.first)
        XCTAssertNotNil(choice.remote.deletedAt)
        XCTAssertEqual(store.meeting(conflict)?.summary, "Mac offline edit.")
        XCTAssertTrue(store.update(conflict) { $0.summary = "Newer Mac edit." })
        await sync.run(store, resolution: (choice, false))
        XCTAssertTrue(sync.status.contains("changed again"), sync.status)
        XCTAssertEqual(store.meeting(conflict)?.summary, "Newer Mac edit.")
        await sync.run(store)
        let refreshed = try XCTUnwrap(sync.conflicts.first)
        XCTAssertEqual(refreshed.id, conflict)
        await sync.run(store, resolution: (refreshed, true))
        XCTAssertTrue(sync.conflicts.isEmpty, sync.status)

        // Force a real 400 from folders/push while unrelated meeting writes succeed.
        var invalid = Folder(name: String(repeating: "x", count: 301), isPublic: true)
        XCTAssertTrue(store.saveFolder(invalid))
        store.restore(trash)
        XCTAssertTrue(store.update(main) { $0.title = "Reviewed on Mac" })
        await sync.run(store)
        XCTAssertTrue(sync.status.contains("Folders:"), sync.status)
        let latest = try await client.post("sync/latest", ["meeting_id": main.uuidString])
        XCTAssertEqual((latest["meeting"] as? [String: Any])?["title"] as? String, "Reviewed on Mac")
        let restored = try await client.post("sync/latest", ["meeting_id": trash.uuidString])
        let payload = try XCTUnwrap(restored["meeting"] as? [String: Any])
        XCTAssertNil(payload["deletedAt"])
        XCTAssertEqual(payload["summary"] as? String, "Recover me.")
        invalid.name = "Recovered filing"
        XCTAssertTrue(store.saveFolder(invalid))
        await sync.run(store)
        XCTAssertTrue(sync.status.hasPrefix("Synced at ") && !sync.status.contains("Folders:"), sync.status)
        let retry = try await client.post("sync/latest", ["meeting_id": main.uuidString])
        XCTAssertEqual(try XCTUnwrap(retry["revision"] as? Int), try XCTUnwrap(latest["revision"] as? Int))
        let (_, reloaded) = try await fixture()
        XCTAssertEqual(reloaded.meeting(main)?.summary, received.summary)
        XCTAssertEqual(reloaded.meeting(conflict)?.summary, "Newer Mac edit.")
        XCTAssertEqual(reloaded.meeting(trash)?.summary, "Recover me.")
        XCTAssertTrue(reloaded.trashItems.isEmpty)
        try await SharingSession.shared.clearAccountToken(base: store.gatewayURL)
    }
}

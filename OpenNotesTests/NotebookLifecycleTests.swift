import Foundation
import XCTest
@testable import OpenNotes

@MainActor final class NotebookLifecycleTests: XCTestCase {
    private var root: URL!
    private var library: URL!
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        library = root.appendingPathComponent("Local")
        suite = "OpenNotes.tests." + UUID().uuidString
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }
    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    func testSwitchingAccountsRestoresSeparateNotebooksAndProfiles() throws {
        let store = NotesStore(storageDirectory: library, defaults: defaults)
        let local = store.newDraft(); store.update(local) { $0.privateNotes = "Device-only." }
        defaults.set("Local name", forKey:"opennotes.profile.name")
        let origin = "https://meetings.example"
        try store.activateAccount(origin: origin, principal: "alice")
        XCTAssertTrue(store.isActiveAccount(origin: origin, principal: "alice"))
        XCTAssertNil(store.meeting(local)); XCTAssertNil(defaults.string(forKey:"opennotes.profile.name"))
        let first = store.newDraft(); store.update(first) { $0.privateNotes = "Alice's private note." }
        defaults.set("Alice", forKey:"opennotes.profile.name")
        try store.activateAccount(origin: origin, principal: "bob")
        XCTAssertTrue(store.meetings.isEmpty)
        XCTAssertNil(defaults.string(forKey:"opennotes.profile.name"))
        let relaunched = NotesStore(storageDirectory: library, defaults: defaults)
        XCTAssertTrue(relaunched.isActiveAccount(origin: origin, principal: "bob"))
        XCTAssertNil(relaunched.meeting(first))
        try relaunched.activateAccount(origin: origin, principal: "alice")
        XCTAssertEqual(relaunched.meeting(first)?.privateNotes,"Alice's private note.")
        XCTAssertEqual(defaults.string(forKey:"opennotes.profile.name"),"Alice")
        try relaunched.eraseLocalNotebook()
        try relaunched.returnToDeviceNotebook()
        XCTAssertEqual(relaunched.meeting(local)?.privateNotes,"Device-only.")
        XCTAssertEqual(defaults.string(forKey:"opennotes.profile.name"),"Local name")
        try relaunched.activateAccount(origin: origin, principal: "alice"); XCTAssertTrue(relaunched.meetings.isEmpty)
    }

    func testCorruptionPreservesOriginalAndRecoversReadableBackup() throws {
        let first = NotesStore(storageDirectory: library, defaults: defaults)
        let id = first.newDraft()
        first.update(id) { $0.title = "Saved title"; $0.privateNotes = "Before the edit" }
        let second = NotesStore(storageDirectory: library, defaults: defaults)
        second.update(id) { $0.privateNotes = "Later edit" }
        XCTAssertTrue(second.hasRecoveryBackup)
        let damaged = Data("damaged notebook".utf8)
        try damaged.write(to:library.appendingPathComponent("notebook.json"))
        let recovered = NotesStore(storageDirectory: library, defaults: defaults)
        XCTAssertNotNil(recovered.notice)
        XCTAssertEqual(try recovered.recoverFromBackup(),1)
        XCTAssertEqual(recovered.meeting(id)?.privateNotes,"Before the edit")
        let preserved = try XCTUnwrap(FileManager.default.contentsOfDirectory(at:library,includingPropertiesForKeys:nil).first { $0.lastPathComponent.hasPrefix("before-recovery-") })
        XCTAssertEqual(try Data(contentsOf:preserved),damaged)
    }

    func testSyncConflictsAndExportOmitLocalRecordingReferences() throws {
        let store = NotesStore(storageDirectory: library, defaults: defaults)
        let id = store.newDraft()
        store.update(id) { $0.title = "Review"; $0.audioFiles = ["private.m4a"] }
        var remote = try XCTUnwrap(store.meeting(id)); remote.status = .ready
        XCTAssertEqual(store.applySyncedMeeting(remote,remoteRevision:1,baseLocalRevision:remote.localRevision),.conflict)
        store.update(id) { $0.status = .ready }
        let rev = try XCTUnwrap(store.meeting(id)?.localRevision)
        remote.summary = "Remote summary"
        XCTAssertEqual(store.applySyncedMeeting(remote,remoteRevision:2,baseLocalRevision:rev),.applied)
        store.update(id) { $0.summary = "New local edit"; $0.audioFiles=["secret.m4a"] }
        XCTAssertEqual(store.applySyncedMeeting(remote,remoteRevision:3,baseLocalRevision:rev),.conflict)
        let export = try store.exportNotebook()
        defer { try? FileManager.default.removeItem(at:export.deletingLastPathComponent()) }
        let data = try String(contentsOf:export,encoding:.utf8)
        XCTAssertTrue(data.contains("New local edit"))
        XCTAssertFalse(data.contains("secret.m4a"))
        store.trash(id); XCTAssertNil(store.meeting(id))
        store.restore(id); XCTAssertEqual(store.meeting(id)?.summary,"New local edit")
    }
    func testTrashExpiryStripsContentAndLeavesSyncDeletionMarker() throws {
        let store = NotesStore(storageDirectory: library, defaults: defaults)
        let id = store.newDraft()
        store.update(id) { $0.status = .ready; $0.title = "Expired rehearsal"; $0.privateNotes = "Old words"; $0.summary = "Old summary" }
        store.trash(id)
        store.expireTrash(now: .now.addingTimeInterval(29 * 86_400))
        XCTAssertEqual(store.trashItems.count, 1)
        store.expireTrash(now: .now.addingTimeInterval(31 * 86_400))
        XCTAssertTrue(store.trashItems.isEmpty)
        let marker = try XCTUnwrap(store.syncedMeetings().first { $0.id == id })
        XCTAssertEqual(marker.summary, ""); XCTAssertEqual(marker.privateNotes, ""); XCTAssertNotNil(marker.deletedAt)
        let restored = NotesStore(storageDirectory: library, defaults: defaults)
        XCTAssertTrue(restored.trashItems.isEmpty)
        XCTAssertEqual(restored.syncedMeetings().first?.id, id)
    }
    func testLegacyMeetingsDecodeBeforeSyncRevisionWasIntroduced() throws {
        let data = try JSONEncoder().encode(Meeting())
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
        json.removeValue(forKey:"localRevision")
        let loaded = try JSONDecoder().decode(Meeting.self,from:JSONSerialization.data(withJSONObject:json))
        XCTAssertEqual(loaded.localRevision,1)
    }
}

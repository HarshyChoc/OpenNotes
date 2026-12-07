import Combine
import CryptoKit
import Foundation
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
import UserNotifications

@MainActor final class NotesStore: ObservableObject {
    @Published private(set) var syncGeneration: UUID?
    @Published private(set) var meetings: [Meeting] = []
    @Published private(set) var folders: [Folder] = []
    @Published private(set) var threads: [ChatThread] = []
    @Published private(set) var deletedThreadIDs: Set<UUID> = []
    @Published private(set) var trashItems: [Meeting] = []
    @Published private(set) var agenda: [AgendaEvent] = []
    @Published private(set) var calendarEnabled = false
    @Published var activeID: UUID?
    @Published var requestedCapture: UUID?
    @Published var requestedMeeting: UUID?
    @Published var level = 0.0
    @Published var elapsed = 0.0
    @Published var notice: String?
    @Published var gatewayStatus = "Connection has not been checked."
    @Published var gatewayURL: String { didSet { preferences.set(gatewayURL, forKey: endpointPreference) } }

    private let preferences: UserDefaults
    private let deviceFolder: URL
    private var folder: URL
    private var lastBackup: Date?
    private var namespacePreference: String { endpointPreference + ".scope" }
    var canSwitchNotebook: Bool { activeID == nil && startingID == nil && processing.isEmpty && waitingThreads.isEmpty && !NotebookSync.shared.busy }
    var hasRecoveryBackup: Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent("notebook.previous.json").path) }
    private let endpointPreference: String
    private let calendar = CalendarAccess()
    private let recorder = MeetingRecorder()
    private var timer: Timer?
    private var segmentBegan: Date?
    private var precedingDuration = 0.0
    private var startingID: UUID?
    private var processing = Set<UUID>()
    private var waitingThreads = Set<UUID>()
    private var recoveredIDs = Set<UUID>()
    private var deletionMarkers: [Meeting] = []
    private var storageReadable = true
    #if os(iOS)
    private var backgroundTasks: [UUID: UIBackgroundTaskIdentifier] = [:]
    #endif
    var notebookDirectory: URL { folder }
    private var gateway: OpenAIGateway { get throws { try OpenAIGateway(baseURL: gatewayURL) } }
    private var notebookFile: URL { folder.appendingPathComponent("notebook.json") }

    #if os(iOS)
    private static let saveOptions: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
    private static let exportOptions: Data.WritingOptions = [.atomic, .completeFileProtection]
    #else
    private static let saveOptions: Data.WritingOptions = .atomic
    private static let exportOptions: Data.WritingOptions = .atomic
    #endif

    init(storageDirectory: URL? = nil, defaults: UserDefaults = .standard) {
        preferences = defaults
        let process = ProcessInfo.processInfo
        #if os(macOS)
        let appName = "OpenNotesMac"
        #else
        let appName = "OpenNotes"
        #endif
        #if DEBUG
        let testing = process.arguments.contains("-ui-testing")
        let directoryName = testing ? appName + "UITests" : appName
        endpointPreference = testing ? "opennotes.test.endpoint" : "opennotes.endpoint"
        #else
        let directoryName = appName
        endpointPreference = "opennotes.endpoint"
        #endif
        let savedEndpoint = defaults.string(forKey: endpointPreference)
        #if targetEnvironment(simulator) || os(macOS)
        let defaultURL = "http://127.0.0.1:8765"
        #else
        let defaultURL = ""
        #endif
        gatewayURL = process.environment["OPENNOTES_GATEWAY_URL"] ?? savedEndpoint ?? defaultURL
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let local = storageDirectory ?? base.appendingPathComponent(directoryName, isDirectory: true)
        deviceFolder = local
        let preference = endpointPreference + ".scope"
        let savedScope = defaults.string(forKey: preference)
        if let key = savedScope, key.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil {
            folder = local.deletingLastPathComponent().appendingPathComponent(local.lastPathComponent + "Accounts", isDirectory: true).appendingPathComponent(key, isDirectory: true)
        } else { folder = local }
        do {
            #if DEBUG
            if testing && process.arguments.contains("-reset-test-data") {
                defaults.removeObject(forKey: preference)
                folder = local
                if FileManager.default.fileExists(atPath: local.path) { try FileManager.default.removeItem(at: local) }
            }
            #endif
            try loadNotebook(from: folder)
        } catch {
            storageReadable = false
            notice = "Your saved notebook could not be opened. Its file has been preserved. Open Settings → Recovery to inspect the saved backup."
        }
        recorder.onInterruption = { [weak self] in
            Task { @MainActor in self?.pauseCapture() }
        }
        calendarEnabled = calendar.allowed
    }

    private func loadNotebook(from location: URL) throws {
        try FileManager.default.createDirectory(at: location, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let path = location.appendingPathComponent("notebook.json")
        let snapshot: Notebook
        if FileManager.default.fileExists(atPath: path.path) {
            snapshot = try JSONDecoder().decode(Notebook.self, from: Data(contentsOf: path))
            guard snapshot.version == 1 else { throw NotebookError.message("This notebook needs a newer version of OpenNotes.") }
        } else { snapshot = Notebook() }
        folder = location
        meetings = snapshot.meetings
        recoveredIDs = []
        for i in meetings.indices {
            switch meetings[i].status {
            case .recording: meetings[i].status = .paused; recoveredIDs.insert(meetings[i].id)
            case .transcribing, .summarizing:
                meetings[i].status = .failed
                meetings[i].failure = "Processing was interrupted. Retry to continue from saved progress."
            default: break
            }
        }
        folders = snapshot.folders; threads = snapshot.threads; trashItems = snapshot.trash; deletionMarkers = snapshot.tombstones
        deletedThreadIDs = snapshot.deletedThreadIDs
        syncGeneration = snapshot.syncGeneration
        lastBackup = nil; storageReadable = true
        requestedCapture = nil; requestedMeeting = nil; elapsed = 0; level = 0
    }

    var dictationHistoryURL: URL { folder.appendingPathComponent("voice-history.json") }
    var isDeviceNotebook: Bool { folder == deviceFolder }
    private func accountKey(origin: String, principal: String) -> String {
        SHA256.hash(data: Data((origin + "/" + principal).utf8)).map { String(format: "%02x", $0) }.joined()
    }
    func isActiveAccount(origin: String, principal: String) -> Bool {
        !isDeviceNotebook && folder.lastPathComponent == accountKey(origin: origin, principal: principal)
    }
    func activateAccount(origin: String, principal: String) throws {
        guard !origin.isEmpty, !principal.isEmpty else { throw NotebookError.message("The account could not be identified.") }
        let key = accountKey(origin: origin, principal: principal)
        let location = deviceFolder.deletingLastPathComponent()
            .appendingPathComponent(deviceFolder.lastPathComponent + "Accounts", isDirectory: true)
            .appendingPathComponent(key, isDirectory: true)
        try switchNotebook(to: location, key: key)
    }

    func returnToDeviceNotebook() throws { try switchNotebook(to: deviceFolder, key: nil) }

    private func switchNotebook(to location: URL, key: String?) throws {
        if folder == location { return }
        guard canSwitchNotebook else { throw NotebookError.message("Finish recording or processing before switching accounts.") }
        let defaults = preferences
        let previousKey = defaults.string(forKey: namespacePreference) ?? "device"
        let prefix = "opennotes.profile."
        let profile = defaults.dictionaryRepresentation().filter { $0.key.hasPrefix(prefix) }
        try loadNotebook(from: location)
        defaults.set(profile, forKey: namespacePreference + ".profile." + previousKey)
        defaults.removeObject(forKey: SyncPreferences.autoKey)
        for k in profile.keys { defaults.removeObject(forKey: k) }
        if let saved = defaults.dictionary(forKey: namespacePreference + ".profile." + (key ?? "device")) {
            for (k,value) in saved where k.hasPrefix(prefix) { defaults.set(value, forKey: k) }
        }
        if let key { defaults.set(key, forKey: namespacePreference) } else { defaults.removeObject(forKey: namespacePreference) }
        notice = nil
    }

    func exportNotebook() throws -> URL {
        guard storageReadable else { throw NotebookError.message("Recover the notebook before exporting it.") }
        struct Export: Encodable { let format = "OpenNotes notebook export"; let exportedAt = Date(); let notebook: Notebook }
        func withoutAudio(_ m: Meeting) -> Meeting { var m = m; m.audioFiles = []; m.completedAudio = []; return m }
        let snapshot = Notebook(meetings: meetings.map(withoutAudio), folders: folders, threads: threads, trash: trashItems.map(withoutAudio))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("OpenNotes-Exports").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let output = dir.appendingPathComponent("OpenNotes notebook.json")
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(Export(notebook: snapshot)).write(to: output, options: Self.exportOptions)
        return output
    }

    func eraseLocalNotebook() throws {
        guard canSwitchNotebook else { throw NotebookError.message("Finish recording or processing before erasing this notebook.") }
        let empty = try JSONEncoder().encode(Notebook(syncGeneration: UUID()))
        try empty.write(to: notebookFile, options: Self.saveOptions)
        preferences.removeObject(forKey: SyncPreferences.autoKey)
        try loadNotebook(from: folder)
        for url in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) where url.lastPathComponent != "notebook.json" {
            try FileManager.default.removeItem(at: url)
        }
        let exports = FileManager.default.temporaryDirectory.appendingPathComponent("OpenNotes-Exports")
        if FileManager.default.fileExists(atPath: exports.path) { try FileManager.default.removeItem(at: exports) }
    }

    @discardableResult func recoverFromBackup() throws -> Int {
        guard canSwitchNotebook else { throw NotebookError.message("Finish recording or processing before recovering the notebook.") }
        guard hasRecoveryBackup else { throw NotebookError.message("There is no previous saved notebook to recover on this device.") }
        let file = folder.appendingPathComponent("notebook.previous.json")
        let bytes = try Data(contentsOf: file)
        var restored = try JSONDecoder().decode(Notebook.self, from: bytes)
        guard restored.version == 1 else { throw NotebookError.message("This backup requires a newer version of OpenNotes.") }
        if FileManager.default.fileExists(atPath: notebookFile.path) {
            let previous = folder.appendingPathComponent("before-recovery-" + UUID().uuidString + ".json")
            try FileManager.default.copyItem(at: notebookFile, to: previous)
        }
        restored.syncGeneration = UUID()
        try JSONEncoder().encode(restored).write(to: notebookFile, options: Self.saveOptions)
        try loadNotebook(from: folder)
        notice = nil
        return restored.meetings.count
    }

    @discardableResult private func save() -> Bool {
        guard storageReadable else { notice = "Your saved notebook must be recovered before further edits can be saved."; return false }
        do {
            let notebook = Notebook(meetings: meetings, folders: folders, threads: threads, trash: trashItems, tombstones: deletionMarkers, deletedThreadIDs: deletedThreadIDs, syncGeneration: syncGeneration)
            let bytes = try JSONEncoder().encode(notebook)
            // Keep one recent, previously readable version for explicit recovery in Settings.
            if lastBackup.map({ Date().timeIntervalSince($0) >= 90 }) ?? true,
               let previous = try? Data(contentsOf: notebookFile), (try? JSONDecoder().decode(Notebook.self, from: previous)) != nil {
                try? previous.write(to: folder.appendingPathComponent("notebook.previous.json"), options: Self.saveOptions)
                lastBackup = Date()
            }
            try bytes.write(to: notebookFile, options: Self.saveOptions)
            return true
        } catch {
            notice = "OpenNotes could not save your changes. Check available storage. \(error.localizedDescription)"
            return false
        }
    }

    func meeting(_ id: UUID) -> Meeting? { meetings.first { $0.id == id } }
    @discardableResult func update(_ id: UUID, _ change: (inout Meeting) -> Void) -> Bool {
        guard let i = meetings.firstIndex(where: { $0.id == id }), storageReadable else { return false }
        let original = meetings[i]
        change(&meetings[i])
        guard meetings[i] != original else { return true }
        meetings[i].localRevision += 1
        if save() { return true }
        meetings[i] = original
        return false
    }
    func recoverInterruptedDurations() async {
        let pending = recoveredIDs
        recoveredIDs.removeAll()
        for id in pending {
            guard let draft = meeting(id), draft.status == .paused, let dir = try? mediaDirectory(id) else { continue }
            var duration = 0.0
            for filename in draft.audioFiles { duration += await AudioChunks.duration(of: dir.appendingPathComponent(filename)) }
            if let current = meeting(id), current.status == .paused, current.audioFiles == draft.audioFiles, duration > 0 {
                update(id) { $0.duration = duration }
            }
        }
    }
    func newDraft(event: AgendaEvent? = nil) -> UUID {
        if let id = activeID ?? startingID { return id }
        if let event, let existing = meetings.first(where: { $0.eventID == event.id && [.draft, .paused].contains($0.status) }) { return existing.id }
        var item = Meeting()
        if let event { item.title = event.title; item.eventID = event.id; item.attendees = event.attendees }
        meetings.insert(item, at: 0)
        save()
        return item.id
    }

    @discardableResult func saveFolder(_ item: Folder) -> Bool {
        guard storageReadable, !item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let previous = folders
        if let i = folders.firstIndex(where: { $0.id == item.id }) { folders[i] = item } else { folders.append(item) }
        if save() { return true }
        folders = previous
        return false
    }
    func applyPairedFolder(_ item: Folder, replacing original: Folder?) -> Bool {
        let current = folders.first { $0.id == item.id }
        guard current == original, storageReadable else { return false }
        let snapshot = folders
        if let i = folders.firstIndex(where: { $0.id == item.id }) { folders[i] = item } else { folders.append(item) }
        guard save() else { folders = snapshot; return false }
        return true
    }
    func unpublishPairedFolder(_ id: UUID, replacing original: Folder?) -> Bool {
        guard var current = folders.first(where: { $0.id == id }), current == original else { return original == nil }
        current.isPublic = false
        return applyPairedFolder(current, replacing: original)
    }
    @discardableResult func saveThread(_ item: ChatThread) -> Bool {
        commitThread(item, id: item.id)
    }
    @discardableResult func deleteThread(_ id: UUID) -> Bool {
        commitThread(nil, id: id)
    }
    func canSyncThread(_ id: UUID) -> Bool {
        storageReadable && !waitingThreads.contains(id)
    }
    @discardableResult func applySyncedThread(_ item: ChatThread?, id: UUID) -> Bool {
        guard canSyncThread(id), item == nil || item?.id == id else { return false }
        return commitThread(item, id: id)
    }
    private func commitThread(_ item: ChatThread?, id: UUID) -> Bool {
        guard storageReadable else { return false }
        let previousThreads = threads
        let previousDeletions = deletedThreadIDs
        if let item {
            if let i = threads.firstIndex(where: { $0.id == id }) {
                if item == threads[i], !deletedThreadIDs.contains(id) { return true }
                threads[i] = item
            } else { threads.insert(item, at: 0) }
            deletedThreadIDs.remove(id)
        } else {
            threads.removeAll { $0.id == id }
            deletedThreadIDs.insert(id)
        }
        if save() { return true }
        threads = previousThreads
        deletedThreadIDs = previousDeletions
        return false
    }
    func trash(_ id: UUID) {
        if activeID == id { pauseCapture() }
        guard !processing.contains(id), startingID != id, var item = meeting(id) else {
            notice = "Wait for processing to finish before moving this note to Trash."; return
        }
        let snapshot = meetings
        item.deletedAt = Date(); item.localRevision += 1
        trashItems.insert(item, at: 0)
        meetings.removeAll { $0.id == id }
        if !save() {
            trashItems.removeFirst()
            meetings = snapshot
        }
    }
    func restore(_ id: UUID) {
        guard let i = trashItems.firstIndex(where: { $0.id == id }) else { return }
        let original = trashItems.remove(at: i)
        var item = original
        item.deletedAt = nil; item.localRevision += 1
        meetings.insert(item, at: 0)
        if !save() {
            meetings.removeFirst()
            trashItems.insert(original, at: i)
        }
    }

    private func mediaDirectory(_ id: UUID) throws -> URL {
        let output = folder.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        return output
    }

    func startCapture(_ id: UUID) async {
        guard let item = meeting(id), !processing.contains(id), item.status != .ready, startingID == nil else { return }
        guard activeID == nil else {
            if activeID != id { notice = "Pause the current recording before starting another." }; return
        }
        startingID = id
        defer { startingID = nil }
        do {
            let directory = try mediaDirectory(id)
            let basename = UUID().uuidString + ".m4a"
            let destination = directory.appendingPathComponent(basename)
            // Persist the destination before opening the microphone so a killed app can recover the segment.
            guard update(id, { $0.audioFiles.append(basename); $0.status = .paused; $0.failure = nil }) else {
                throw NotebookError.message("Make space to save the recording before starting the microphone.")
            }
            do { try await recorder.start(fileURL: destination) }
            catch {
                update(id) { $0.audioFiles.removeAll { $0 == basename } }
                throw error
            }
            activeID = id
            precedingDuration = item.duration
            segmentBegan = Date()
            elapsed = item.duration
            update(id) { $0.status = .recording }
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 0.18, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let start = self.segmentBegan else { return }
                    self.elapsed = self.precedingDuration + Date().timeIntervalSince(start)
                    self.level = Double(self.recorder.level)
                }
            }
            #if os(iOS)
            await DeviceExperienceCoordinator.startActivity(id: id, title: item.displayTitle, duration: item.duration)
            #endif
        } catch {
            update(id) { $0.status = $0.audioFiles.isEmpty ? .draft : .paused; $0.failure = error.localizedDescription }
            notice = error.localizedDescription
        }
    }

    func pauseCapture() {
        guard let id = activeID else { return }
        recorder.pause()
        let duration = precedingDuration + (segmentBegan.map { Date().timeIntervalSince($0) } ?? 0)
        timer?.invalidate(); timer = nil; segmentBegan = nil; level = 0; elapsed = duration; activeID = nil
        update(id) { $0.duration = duration; $0.status = .paused }
        #if os(iOS)
        Task { await DeviceExperienceCoordinator.updateActivity(id: id, duration: duration, paused: true) }
        #endif
    }

    func finish(_ id: UUID) async {
        if activeID == id { pauseCapture() }
        guard !processing.contains(id), startingID != id, let original = meeting(id), original.status != .ready else { return }
        guard !original.audioFiles.isEmpty || !original.turns.isEmpty else {
            update(id) { $0.failure = "Record or import audio to generate a transcript. Your written notes are saved." }; return
        }
        processing.insert(id)
        #if os(iOS)
        backgroundTasks[id] = UIApplication.shared.beginBackgroundTask(withName: "Process meeting") { [weak self] in
            Task { @MainActor in self?.endBackgroundTask(id) }
        }
        defer { processing.remove(id); endBackgroundTask(id) }
        await DeviceExperienceCoordinator.endActivity(id: id)
        #else
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Processing meeting audio")
        defer { processing.remove(id); ProcessInfo.processInfo.endActivity(activity) }
        #endif
        do {
            let directory = try mediaDirectory(id)
            var offset = 0.0
            for filename in original.audioFiles {
                update(id) { $0.status = .transcribing; $0.failure = nil }
                let source = directory.appendingPathComponent(filename)
                let cache = directory.appendingPathComponent("parts-" + filename, isDirectory: true)
                let chunks = try await AudioChunks.prepare(url: source, directory: cache)
                for (index, chunk) in chunks.enumerated() {
                    let key = filename + "#" + String(index)
                    let duration = await AudioChunks.duration(of: chunk)
                    if !(meeting(id)?.completedAudio.contains(key) ?? false) {
                        var turns = try await gateway.transcribe(file: chunk)
                        for i in turns.indices {
                            if let t = turns[i].start { turns[i].start = t + offset }
                            if let t = turns[i].end { turns[i].end = t + offset }
                        }
                        guard let i = meetings.firstIndex(where: { $0.id == id }) else { return }
                        meetings[i].turns.append(contentsOf: turns)
                        meetings[i].completedAudio.append(key)
                        guard save() else { throw NotebookError.message("The transcript could not be saved to this device.") }
                    }
                    offset += duration
                }
                if FileManager.default.fileExists(atPath: cache.path) { try? FileManager.default.removeItem(at: cache) }
            }
            guard let input = meeting(id), !input.turns.isEmpty else { throw NotebookError.message("No speech was found. Your private notes are saved. Record another segment or import an audio file.") }
            update(id) { $0.status = .summarizing; $0.failure = nil; $0.duration = max($0.duration, offset) }
            let markdown = try await gateway.summarize(meeting: input)
            guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw NotebookError.message("The summary was empty. Retry to use your saved transcript.") }
            guard let i = meetings.firstIndex(where: { $0.id == id }) else { return }
            let savedCheckpoint = meetings[i]
            meetings[i].summary = markdown
            meetings[i].localRevision += 1
            if meetings[i].title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let line = markdown.components(separatedBy: .newlines).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
                let candidate = line.trimmingCharacters(in: CharacterSet(charactersIn: "#*- \t"))
                meetings[i].title = String((candidate.isEmpty ? "Meeting notes" : candidate).prefix(100))
            }
            meetings[i].status = .ready
            meetings[i].audioFiles.removeAll()
            meetings[i].completedAudio.removeAll()
            guard save() else { meetings[i] = savedCheckpoint; throw NotebookError.message("Could not save the finished note. The recording has been retained.") }
            // The durable summary and transcript now exist, so temporary audio is no longer needed.
            for name in original.audioFiles { try? FileManager.default.removeItem(at: directory.appendingPathComponent(name)) }
            let finishedTitle = meetings[i].displayTitle
            #if os(iOS)
            let background = UIApplication.shared.applicationState != .active
            #else
            let background = !NSApplication.shared.isActive
            #endif
            if background, await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .authorized {
                let alert = UNMutableNotificationContent()
                alert.title = "Your meeting notes are ready"
                alert.body = finishedTitle
                alert.userInfo = ["completedMeeting": id.uuidString]
                try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "ready." + id.uuidString, content: alert, trigger: nil))
            }
        } catch {
            update(id) { $0.status = .failed; $0.failure = error.localizedDescription }
        }
    }
    #if os(iOS)
    private func endBackgroundTask(_ id: UUID) {
        if let task = backgroundTasks.removeValue(forKey: id), task != .invalid { UIApplication.shared.endBackgroundTask(task) }
    }
    #endif
    func retry(_ id: UUID) async { await finish(id) }

    private func copyAudio(_ url: URL, into id: UUID) throws {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
        let ext = url.pathExtension.lowercased()
        guard ["wav","m4a","mp3","mp4","caf","aac","aif","aiff","aifc","mov","webm","flac","ogg","mpeg","mpga"].contains(ext) else { throw NotebookError.message("Choose an audio file such as M4A, WAV or MP3.") }
        let name = UUID().uuidString + "." + ext
        let saved = try mediaDirectory(id).appendingPathComponent(name)
        try FileManager.default.copyItem(at: url, to: saved)
        guard update(id, { $0.audioFiles.append(name); $0.status = .paused; $0.failure = nil }) else {
            try? FileManager.default.removeItem(at: saved)
            throw NotebookError.message("The imported audio could not be attached to this notebook.")
        }
    }
    func importAudio(_ url: URL, into id: UUID) async {
        guard let item = meeting(id), item.status != .ready, !processing.contains(id) else { return }
        if activeID == id { pauseCapture() }
        do { try copyAudio(url, into: id); await finish(id) } catch { notice = error.localizedDescription }
    }
    @discardableResult func importWatchRecording(audioURL: URL, title: String, startedAt: Date) async -> Bool {
        await importExternalRecording(audioURL, title: title, date: startedAt, source: "watch-" + audioURL.lastPathComponent)
    }
    @discardableResult func importCallRecording(audioURL: URL, title: String, startedAt: Date, callID: String) async -> Bool {
        await importExternalRecording(audioURL, title: title, date: startedAt, source: "call-" + callID)
    }
    private func importExternalRecording(_ url: URL, title: String, date: Date, source: String) async -> Bool {
        if (meetings + trashItems).contains(where: { $0.eventID == source }) { return true }
        var item = Meeting(); item.createdAt = date; item.title = title; item.eventID = source
        meetings.insert(item, at: 0)
        do {
            try copyAudio(url, into: item.id)
            guard save() else { meetings.removeAll { $0.id == item.id }; return false }
            await finish(item.id)
            return true
        } catch { meetings.removeAll { $0.id == item.id }; save(); notice = error.localizedDescription; return false }
    }

    func expireTrash(now: Date = .now) {
        let cutoff = now.addingTimeInterval(-30 * 24 * 3600)
        let expired = trashItems.filter { ($0.deletedAt ?? .distantFuture) <= cutoff }
        guard !expired.isEmpty, storageReadable else { return }
        let ids = Set(expired.map(\.id))
        let previousTrash = trashItems, previousMarkers = deletionMarkers
        trashItems.removeAll { ids.contains($0.id) }
        for item in expired where item.status == .ready {
            var marker = Meeting()
            marker.id = item.id; marker.status = .ready; marker.deletedAt = item.deletedAt
            marker.createdAt = item.deletedAt ?? now; marker.localRevision = item.localRevision + 1
            deletionMarkers.removeAll { $0.id == item.id }; deletionMarkers.append(marker)
        }
        if save() {
            for id in ids { try? FileManager.default.removeItem(at: folder.appendingPathComponent(id.uuidString)) }
            // Do not retain expired meeting data in the automatic recovery copy.
            if let data = try? Data(contentsOf: notebookFile) {
                try? data.write(to: folder.appendingPathComponent("notebook.previous.json"), options: Self.saveOptions)
            }
        } else { trashItems = previousTrash; deletionMarkers = previousMarkers }
    }
    func syncedMeetings() -> [Meeting] { (meetings + trashItems).filter { $0.status == .ready } + deletionMarkers }
    func syncRecord(id: UUID) -> Meeting? { (meetings + trashItems + deletionMarkers).first { $0.id == id } }
    func applySyncedMeeting(_ downloaded: Meeting, remoteRevision: Int64, baseLocalRevision: Int64) -> SyncApplyResult {
        guard downloaded.status == .ready, storageReadable, !processing.contains(downloaded.id),
              activeID != downloaded.id, startingID != downloaded.id, remoteRevision > 0 else { return .unavailable }
        let existing = syncRecord(id: downloaded.id)
        if let existing, existing.status != .ready { return .conflict }
        guard (existing?.localRevision ?? 0) == baseLocalRevision else { return .conflict }
        var item = downloaded
        item.audioFiles = existing?.audioFiles ?? []
        item.completedAudio = existing?.completedAudio ?? []
        item.failure = nil
        item.localRevision = baseLocalRevision + 1
        let originalMeetings = meetings, originalTrash = trashItems, originalMarkers = deletionMarkers
        deletionMarkers.removeAll { $0.id == item.id }
        meetings.removeAll { $0.id == item.id }; trashItems.removeAll { $0.id == item.id }
        if let deleted = item.deletedAt, Date().timeIntervalSince(deleted) >= 30 * 86_400 {
            var marker = Meeting()
            marker.id = item.id
            marker.status = .ready
            marker.deletedAt = deleted
            marker.createdAt = deleted
            marker.localRevision = item.localRevision
            deletionMarkers.append(marker)
        } else if item.deletedAt != nil {
            trashItems.append(item)
        } else {
            meetings.append(item)
        }
        if save() { return .applied }
        meetings = originalMeetings; trashItems = originalTrash; deletionMarkers = originalMarkers; return .unavailable
    }
    func dictate(_ audio: URL) async throws -> String {
        let parts = try await gateway.transcribe(file: audio, identifySpeakers: false)
        let text = parts.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw NotebookError.message("No speech was detected.") }
        return text
    }

    func respond(threadID: UUID, scope: ChatScope, question: String, images: [Data], selection: Set<UUID> = []) async throws {
        guard let thread = threads.first(where: { $0.id == threadID && $0.scope == scope }) else { throw NotebookError.message("This conversation is no longer available.") }
        guard waitingThreads.insert(threadID).inserted else { throw NotebookError.message("A response is already in progress.") }
        defer { waitingThreads.remove(threadID) }
        var candidates: [Meeting]
        switch scope {
        case .all: candidates = meetings
        case .meeting(let id): candidates = meetings.filter { $0.id == id }
        case .folder(let id): candidates = meetings.filter { $0.folderIDs.contains(id) }
        }
        let requestedIDs = Set(thread.selectedMeetingIDs ?? Array(selection))
        if !requestedIDs.isEmpty {
            candidates = candidates.filter { requestedIDs.contains($0.id) }
        }
        guard !candidates.isEmpty || !images.isEmpty else { throw NotebookError.message("Add a note to this collection before asking a question.") }
        var requesting = thread
        if !requestedIDs.isEmpty { requesting.selectedMeetingIDs = Array(requestedIDs) }
        let retrying = thread.messages.last.map { $0.role == "user" && $0.text == question && $0.images == images } ?? false
        if !retrying { requesting.messages.append(ChatMessage(role: "user", text: question, images: images)) }
        requesting.updatedAt = Date()
        guard saveThread(requesting) else { throw NotebookError.message("The question could not be saved.") }
        let history = retrying ? Array(thread.messages.dropLast()) : thread.messages
        let (answer, citations) = try await gateway.chat(question: question, history: history, notes: candidates, images: images)
        guard var live = threads.first(where: { $0.id == threadID }) else { return }
        let validated = citations.filter { citation in
            guard let source = candidates.first(where: { $0.id == citation.noteID }), meeting(source.id) != nil else { return false }
            let quote = citation.quote.trimmingCharacters(in: .whitespacesAndNewlines)
            if let id = citation.turnID { return source.turns.contains { $0.id == id && (quote.isEmpty || $0.text.localizedCaseInsensitiveContains(quote)) } }
            return !quote.isEmpty && [source.privateNotes,source.summary,source.displayTitle].contains { $0.localizedCaseInsensitiveContains(quote) }
        }
        live.messages.append(ChatMessage(role: "assistant", text: answer, citations: validated))
        live.updatedAt = Date()
        guard saveThread(live) else { throw NotebookError.message("The answer could not be saved.") }
    }

    func events(on date: Date) -> [AgendaEvent] { agenda.filter { Calendar.current.isDate($0.start, inSameDayAs: date) } }
    func refreshCalendar() async {
        calendarEnabled = calendar.allowed
        agenda = calendar.upcoming()
        #if os(iOS)
        WatchCaptureBridge.shared.updateAgenda(agenda.map { (title: $0.title, start: $0.start, end: $0.end) })
        #endif
        await calendar.scheduleReminders(events: agenda, enabled: UserDefaults.standard.bool(forKey: "opennotes.meetingNotifications"))
    }
    func requestCalendar() async {
        do { calendarEnabled = try await calendar.request()
            if !calendarEnabled { notice = "Calendar access is off. Enable it in your system settings, or record an ad-hoc meeting." }
        } catch { notice = error.localizedDescription }
        await refreshCalendar()
    }
    func checkConnection() async {
        do { gatewayStatus = try await gateway.status() }
        catch { gatewayStatus = error.localizedDescription }
    }
}

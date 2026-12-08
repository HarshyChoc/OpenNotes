import Foundation
import SwiftUI
import WatchConnectivity

public struct WatchCaptureItem: Codable, Identifiable, Hashable {
    public var id: UUID
    public var title: String
    public var startedAt: Date
    public var fileName: String
}

private enum WatchInboxFiles {
    static let changed = Notification.Name("OpenNotesWatchInboxChanged")
    static let error = Notification.Name("OpenNotesWatchInboxError")
    private static let lock = NSLock()
    private struct Index: Codable {
        var items: [WatchCaptureItem]
        var imported: Set<UUID>
    }

    static func directory() throws -> URL {
        let url = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("WatchInbox", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func read(_ dir: URL) throws -> Index {
        let url = dir.appendingPathComponent("inbox.json")
        if FileManager.default.fileExists(atPath: url.path) {
            return try JSONDecoder().decode(Index.self, from: Data(contentsOf: url))
        }
        let legacy = UserDefaults(suiteName: VoiceTypingHandoff.appGroup)?.data(forKey: "watchCaptureInbox")
        return Index(items: try legacy.map { try JSONDecoder().decode([WatchCaptureItem].self, from: $0) } ?? [], imported: [])
    }

    private static func save(_ index: Index, in directory: URL) throws {
        try JSONEncoder().encode(index).write(to: directory.appendingPathComponent("inbox.json"), options: .atomic)
    }

    static func list() throws -> [WatchCaptureItem] {
        lock.lock(); defer { lock.unlock() }
        return try read(directory()).items.sorted { $0.startedAt > $1.startedAt }
    }

    /// Called synchronously during WCSession's temporary-file callback. ACK only
    /// after both audio and identity survive process death.
    static func receive(_ file: URL, as item: WatchCaptureItem) throws -> URL? {
        lock.lock(); defer { lock.unlock() }
        let dir = try directory()
        var index = try read(dir)
        guard !index.imported.contains(item.id) else { return nil }
        let url = dir.appendingPathComponent(item.fileName)
        if !FileManager.default.fileExists(atPath: url.path) {
            let staging = dir.appendingPathComponent(".incoming-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: staging) }
            try FileManager.default.copyItem(at: file, to: staging)
            try FileManager.default.moveItem(at: staging, to: url)
        }
        if !index.items.contains(where: { $0.id == item.id }) {
            index.items.append(item)
            try save(index, in: dir)
        }
        return url
    }

    static func remove(_ item: WatchCaptureItem) throws {
        lock.lock(); defer { lock.unlock() }
        let dir = try directory()
        var index = try read(dir)
        index.items.removeAll { $0.id == item.id }
        index.imported.insert(item.id)
        try save(index, in: dir)
        let url = dir.appendingPathComponent(item.fileName)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}

public final class WatchCaptureBridge: NSObject, WCSessionDelegate {
    public static let shared = WatchCaptureBridge()
    private var receiveHandler: ((URL, String, Date) -> Void)?
    private var agenda: [[String: Any]] = []
    private override init() { super.init() }

    @MainActor public func updateAgenda(_ events: [(title: String, start: Date, end: Date)]) {
        agenda = events.filter { $0.end > .now }.prefix(10).map { ["title": $0.title, "start": $0.start, "end": $0.end] }
        sendAgenda()
    }

    @MainActor private func sendAgenda() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return }
        try? session.updateApplicationContext(["agenda": agenda])
    }

    @MainActor public func start(onReceive: @escaping (URL, String, Date) -> Void) {
        receiveHandler = onReceive
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    public func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Task { @MainActor in self.sendAgenda() }
        changed()
    }
    public func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in self.sendAgenda() }
        changed()
    }
    public func sessionDidBecomeInactive(_ session: WCSession) { changed() }
    public func sessionDidDeactivate(_ session: WCSession) { session.activate() }

    private func changed() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: WatchInboxFiles.changed, object: nil) }
    }

    public func session(_ session: WCSession, didReceive file: WCSessionFile) {
        let metadata = file.metadata ?? [:]
        let id = (metadata["id"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
        let item = WatchCaptureItem(id: id, title: metadata["title"] as? String ?? "Watch recording",
                                    startedAt: metadata["startedAt"] as? Date ?? .now, fileName: id.uuidString + ".m4a")
        do {
            let url = try WatchInboxFiles.receive(file.fileURL, as: item)
            session.transferUserInfo(["savedRecording": id.uuidString])
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: WatchInboxFiles.changed, object: nil)
                if let url { self.receiveHandler?(url, item.title, item.startedAt) }
            }
        } catch {
            DispatchQueue.main.async { NotificationCenter.default.post(name: WatchInboxFiles.error, object: "This iPhone couldn’t save a recording. Free up space, then choose Retry transfer on your Watch.") }
        }
    }
}

@MainActor public final class WatchCaptureInbox: ObservableObject {
    @Published public private(set) var items: [WatchCaptureItem] = []
    @Published var message: String?
    @Published private(set) var watchStatus = "Checking for Apple Watch…"

    public init() { refresh() }

    public func refresh() {
        do { items = try WatchInboxFiles.list() }
        catch { message = "The Watch inbox couldn’t be read. Pull down to try again." }
        guard WCSession.isSupported() else { watchStatus = "Apple Watch is unavailable"; return }
        let session = WCSession.default
        guard session.activationState == .activated else { watchStatus = "Waiting for Apple Watch connection"; return }
        watchStatus = !session.isPaired ? "No Apple Watch found" : session.isWatchAppInstalled ? "Apple Watch connected" : "Install OpenNotes on your Watch"
    }

    public func fileURL(for item: WatchCaptureItem) -> URL? {
        guard let url = try? WatchInboxFiles.directory().appendingPathComponent(item.fileName),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    public func remove(_ item: WatchCaptureItem) {
        do { try WatchInboxFiles.remove(item) }
        catch { message = "Couldn’t clear the imported recording from the inbox. Pull down to refresh." }
        refresh()
        NotificationCenter.default.post(name: WatchInboxFiles.changed, object: nil)
    }
}

public struct WatchCaptureInboxView: View {
    @Environment(\.colorScheme) private var scheme
    @StateObject private var inbox = WatchCaptureInbox()
    @State private var importing = Set<UUID>()
    private let onImport: (URL, String, Date) async -> Bool
    public init(onImport: @escaping (URL, String, Date) async -> Bool) { self.onImport = onImport }

    public var body: some View {
        List {
            Section {
                VStack(spacing: 14) {
                    Text("Apple Watch").font(OpenNotesStyle.editorial(32))
                    Image(systemName: "applewatch").font(.system(size: 55, weight: .light))
                        .foregroundStyle(OpenNotesStyle.accentText(scheme)).accessibilityHidden(true)
                    Text(inbox.watchStatus).font(.headline)
                    Text("Start a note on your Watch. It stays there until it transfers to your iPhone.")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center)
                }.padding(.vertical, 16).frame(maxWidth: .infinity)
            }.listRowBackground(Color.clear)

            Section("Recordings") {
                if inbox.items.isEmpty { Text("No recordings waiting to import").foregroundStyle(.secondary) }
                ForEach(inbox.items) { item in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.title).font(.headline)
                            Text(item.startedAt.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if importing.contains(item.id) { ProgressView() }
                        else {
                            Button("Import") {
                                guard let url = inbox.fileURL(for: item) else {
                                    inbox.message = "The audio file is missing from this iPhone. Retry transfer on your Watch if it still has a copy."
                                    return
                                }
                                importing.insert(item.id)
                                Task {
                                    if await onImport(url, item.title, item.startedAt) { inbox.remove(item) }
                                    else { inbox.message = "Couldn’t import this recording. The inbox copy has been kept. Try again." }
                                    importing.remove(item.id)
                                }
                            }
                        }
                    }
                }
            }
            if let message = inbox.message { Text(message).foregroundStyle(.secondary) }
        }
        .scrollContentBackground(.hidden)
        .background(OpenNotesStyle.canvas(scheme).ignoresSafeArea())
        .navigationTitle("Watch recordings")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { inbox.message = nil; inbox.refresh() }
        .onAppear { inbox.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: WatchInboxFiles.changed)) { _ in inbox.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: WatchInboxFiles.error)) { note in inbox.message = note.object as? String }
    }
}

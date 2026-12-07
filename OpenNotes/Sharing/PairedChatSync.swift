import SwiftUI
import CryptoKit

/// Separate device consent and checkpoints prevent a new pairing from inheriting
/// permission to send local conversations to a different notebook.
@MainActor final class PairedChatSync: ObservableObject {
    static let shared = PairedChatSync()
    struct Conflict: Identifiable {
        let id: UUID
        let local: ChatThread?
        let remote: ChatThread?
        let version: Int64
        let identity: String
    }
    private struct Mark: Codable {
        let version: Int64
        let fingerprint: String?
    }
    @Published private(set) var conflicts = [Conflict]()
    @Published private(set) var enabled = false
    @Published private(set) var paired = false
    private var identity: String?
    private var consentKey: String { "opennotes.sync.privateChats" + SyncPreferences.scope }
    private var consent: String? { UserDefaults.standard.string(forKey: consentKey) }

    func reset(forgetConsent: Bool = false) {
        if forgetConsent { UserDefaults.standard.removeObject(forKey: consentKey) }
        enabled = false; paired = false; identity = nil; conflicts = []
    }

    func observe(_ info: [String: Any], store: NotesStore, base: String) {
        guard store.gatewayURL == base, let origin = try? CollaborationTransport.origin(base),
              let pid = info["principal_id"] as? String, let device = info["current"] as? String,
              store.isDeviceNotebook || store.isActiveAccount(origin: origin, principal: pid),
              let devices = info["devices"] as? [[String: Any]] else { reset(); return }
        let key = [origin, pid, device, NotebookSync.notebookKey(store)].joined(separator: "|")
        if identity != key { conflicts = [] }
        identity = key
        paired = devices.count > 1
        enabled = consent == key
        if !paired || !enabled { conflicts = [] }
    }

    func setEnabled(_ value: Bool, store: NotesStore) async throws {
        if !value { resetConsent(); return }
        let base = store.gatewayURL
        guard !(try await SharingSession.shared.currentAuthorizationHeaders(base: base)).isEmpty else {
            throw SharingError.gateway("Pair another device first.")
        }
        let expected = identity
        let info = try await CollabClient(base: base).post("devices")
        observe(info, store: store, base: base)
        guard let identity, paired, expected == nil || expected == identity else {
            throw SharingError.gateway("Refresh the paired devices before enabling chat sync.")
        }
        UserDefaults.standard.set(identity, forKey: consentKey)
        enabled = true
    }

    private func resetConsent() {
        UserDefaults.standard.removeObject(forKey: consentKey)
        enabled = false; conflicts = []
    }

    private func eligible(_ thread: ChatThread, store: NotesStore) -> Bool {
        guard thread.messages.last?.role == "assistant" else { return false }
        switch thread.scope {
        case .all: break
        case .meeting(let id):
            guard store.syncRecord(id: id)?.status == .ready else { return false }
        case .folder(let id):
            guard store.folders.contains(where: { $0.id == id && $0.isPublic }) else { return false }
        }
        let sources = (thread.selectedMeetingIDs ?? []) + thread.messages.flatMap { $0.citations.map(\.noteID) }
        return sources.allSatisfy { store.syncRecord(id: $0)?.status == .ready }
    }

    private static func fingerprint(_ item: ChatThread?) throws -> String? {
        guard let item else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return Data(SHA256.hash(data: try encoder.encode(item))).base64EncodedString()
    }

    func reconcile(_ store: NotesStore, client: CollabClient, choice: (Conflict, Bool)? = nil) async throws {
        guard let key = identity, paired, enabled, consent == key else { return }
        let pref = consentKey + ".marks." + key + "." + (store.syncGeneration?.uuidString ?? "original")
        var marks = try UserDefaults.standard.data(forKey: pref).map {
            try JSONDecoder().decode([String: Mark].self, from: $0)
        } ?? [:]
        func check() throws {
            try Task.checkCancellation()
            guard store.gatewayURL == client.base, paired, identity == key, consent == key else {
                throw CancellationError()
            }
        }
        func record(_ id: UUID, _ version: Int64, _ fingerprint: String?) throws {
            marks[id.uuidString] = Mark(version: version, fingerprint: fingerprint)
            UserDefaults.standard.set(try JSONEncoder().encode(marks), forKey: pref)
        }
        var remote = [UUID: Int64]()
        var query = [String: Any]()
        repeat {
            try check()
            let page = try await client.post("threads/list", query)
            try check()
            guard let rows = page["threads"] as? [[String: Any]], let more = page["has_more"] as? Bool else {
                throw SharingError.noResponse
            }
            for row in rows {
                guard let name = row["id"] as? String, let id = UUID(uuidString: name),
                      let version = (row["version"] as? NSNumber)?.int64Value, version > 0,
                      remote[id] == nil else { throw SharingError.noResponse }
                remote[id] = version
            }
            if !more { break }
            guard let last = rows.last?["id"] as? String else { throw SharingError.noResponse }
            query["after"] = last
        } while true

        var unresolved = [Conflict]()
        var oversized = 0
        let ids = Set(remote.keys).union(store.threads.map(\.id))
        for id in ids {
            try check()
            guard store.canSyncThread(id) else { continue }
            let local = store.threads.first { $0.id == id }
            let deleted = store.deletedThreadIDs.contains(id)
            if let local, !eligible(local, store: store) { continue }
            let mark = marks[id.uuidString]
            let localPrint = try Self.fingerprint(local)
            let localChanged = local != nil ? localPrint != mark?.fingerprint : deleted && (mark == nil || mark?.fingerprint != nil)
            let version = remote[id] ?? 0
            // An absent row may belong to a folder that was made private while offline.
            if version == 0 && mark != nil { continue }
            let missingLocalCopy = local == nil && !deleted && mark?.fingerprint != nil
            let remoteChanged = version != (mark?.version ?? 0) || missingLocalCopy
            if !localChanged && !remoteChanged { continue }
            let selection = choice?.0
            let reviewed = selection?.id == id && selection?.identity == key && selection?.version == version && selection?.local == local
            if localChanged && (!remoteChanged || (reviewed && choice?.1 == true)) {
                var values: [String: Any] = ["thread_id": id.uuidString, "base_revision": version, "thread": NSNull()]
                if let local { values["thread"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(local)) }
                let result: [String: Any]
                do { result = try await client.post("threads/push", values) }
                catch SharingError.payloadTooLarge { oversized += 1; continue }
                try check()
                if result["accepted"] as? Bool == true, let revision = (result["version"] as? NSNumber)?.int64Value {
                    // Keep an edit or deletion made during the POST dirty for the next pass.
                    try record(id, revision, localPrint)
                    continue
                }
            }
            let data = try await client.post("threads/read", ["thread_id": id.uuidString])
            try check()
            guard let revision = (data["version"] as? NSNumber)?.int64Value, let raw = data["thread"] else {
                throw SharingError.noResponse
            }
            let incoming: ChatThread?
            if raw is NSNull { incoming = nil }
            else {
                incoming = try JSONDecoder().decode(ChatThread.self, from: JSONSerialization.data(withJSONObject: raw))
                guard incoming?.id == id else { throw SharingError.noResponse }
            }
            guard store.canSyncThread(id), store.threads.first(where: { $0.id == id }) == local,
                  store.deletedThreadIDs.contains(id) == deleted else { continue }
            if let incoming, !eligible(incoming, store: store) { continue }
            let incomingPrint = try Self.fingerprint(incoming)
            if incomingPrint != localPrint {
                if localChanged && !(reviewed && choice?.1 == false && revision == version) {
                    unresolved.append(Conflict(id: id, local: local, remote: incoming, version: revision, identity: key))
                    continue
                }
                guard store.applySyncedThread(incoming, id: id) else {
                    throw SharingError.gateway("Could not save the paired chat. The local version was kept.")
                }
            }
            try record(id, revision, incomingPrint)
        }
        conflicts = unresolved
        if oversized > 0 { throw SharingError.gateway("Some chats exceed the gateway upload limit and remain on this device.") }
    }
}

struct ChatSyncSection: View {
    @EnvironmentObject private var store: NotesStore
    @ObservedObject private var chats = PairedChatSync.shared
    @ObservedObject private var sync = NotebookSync.shared
    @State private var saving = false
    @State private var error = ""

    var body: some View {
        Section("Chat history") {
            Toggle("Sync private chat history", isOn: Binding(get: { chats.enabled }, set: { value in
                saving = true
                error = ""
                Task {
                    defer { saving = false }
                    do {
                        try await chats.setEnabled(value, store: store)
                        if value { await sync.run(store) }
                    } catch { self.error = error.localizedDescription }
                }
            }))
            .disabled(saving || (!chats.enabled && !chats.paired))
            .accessibilityIdentifier("sync.chatHistory")
            Text("Turn this on separately on each device. Saved messages, attachments, pins and deletions sync through this gateway only within your paired notebook. Shared links, folder invitees and workspace members can’t see these chats.")
                .font(.footnote).foregroundStyle(.secondary)
            if !chats.paired { Text("Pair another device, then choose Load devices.").font(.footnote) }
            if chats.enabled {
                Text("Unfinished chats and chats in device-only folders stay local. Turning sync off keeps existing copies.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if !error.isEmpty { Text(error).font(.footnote) }
            ForEach(chats.conflicts) { conflict in
                NavigationLink("Review chat · " + (conflict.local?.title ?? conflict.remote?.title ?? "Deleted")) {
                    Form {
                        version("On this device", conflict.local)
                        version("Paired notebook", conflict.remote)
                        Section("Keep one version") {
                            Button(conflict.local == nil ? "Keep local deletion" : "Keep this device’s chat") {
                                Task { await sync.run(store, chatChoice: (conflict, true)) }
                            }
                            Button(conflict.remote == nil ? "Use paired deletion" : "Use paired chat") {
                                Task { await sync.run(store, chatChoice: (conflict, false)) }
                            }
                        }
                        .disabled(sync.busy || !chats.conflicts.contains {
                            $0.id == conflict.id && $0.version == conflict.version && $0.local == conflict.local && $0.identity == conflict.identity
                        })
                        Text(sync.status)
                    }.navigationTitle("Review chat versions")
                }
            }
        }
    }

    @ViewBuilder private func version(_ label: String, _ thread: ChatThread?) -> some View {
        Section(label) {
            if let thread {
                Text(thread.title).font(.headline)
                Text(thread.pinned ? "Pinned" : "Unpinned").font(.caption)
                ForEach(thread.messages) { message in
                    VStack(alignment: .leading) {
                        Text(message.role == "assistant" ? "Luna" : "You").font(.caption.bold())
                        Text(message.text).textSelection(.enabled)
                        if !message.images.isEmpty { Text("Attachments · " + String(message.images.count)).font(.caption) }
                    }
                }
            } else { Text("Deleted") }
        }
    }
}

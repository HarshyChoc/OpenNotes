import SwiftUI
import CryptoKit
import Combine
#if os(macOS)
import AppKit
#endif

@MainActor final class NotebookSync: ObservableObject {
    static let shared = NotebookSync()
    struct Conflict: Identifiable {
        var id: UUID { remote.id }
        let remote: Meeting
        let revision: Int64
        let account: String
        let localRevision: Int64
    }
    private struct Mark: Codable {
        var remote: Int64
        var local: Int64
        var publicFolderIDs: [UUID]?
    }
    private struct Checkpoint: Codable {
        var cursor: Int64 = 0
        var marks: [String:Mark] = [:]
    }
    @Published private(set) var busy = false
    @Published private(set) var status = ""
    @Published private(set) var conflicts = [Conflict]()
    private var currentAccount = ""
    private(set) var consecutiveFailures = 0

    private func accountPrefix(_ origin: String) -> String { "opennotes.sync.v2" + SyncPreferences.scope + "." + origin + "." }
    private func lastAccountKey(_ origin: String) -> String { "opennotes.sync.last" + SyncPreferences.scope + "." + origin }

    static func notebookKey(_ store: NotesStore) -> String {
        var path = store.notebookDirectory.standardizedFileURL.path
        #if os(iOS)
        // Container UUIDs can change during a normal app update.
        if let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
           path.hasPrefix(root.standardizedFileURL.path + "/") {
            path = String(path.dropFirst(root.standardizedFileURL.path.count))
        }
        #endif
        return SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func clearPresentation() {
        conflicts = []; currentAccount = ""; status = ""; consecutiveFailures = 0
        PairedFolderSync.shared.clearConflicts()
        PairedChatSync.shared.reset()
    }

    func accountChanged(origin: String) {
        let key = lastAccountKey(origin)
        if let previous = UserDefaults.standard.string(forKey:key), previous.hasPrefix(accountPrefix(origin)) {
            UserDefaults.standard.removeObject(forKey:previous)
            UserDefaults.standard.removeObject(forKey:previous + ".folders")
        }
        UserDefaults.standard.removeObject(forKey:key)
        clearPresentation()
        PairedChatSync.shared.reset(forgetConsent: true)
    }

    func run(_ store: NotesStore, resolution: (Conflict, Bool)? = nil, folderChoice: (PairedFolderSync.Clash,Bool)? = nil,
             chatChoice: (PairedChatSync.Conflict, Bool)? = nil) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let base = store.gatewayURL
        do {
            let token = try await SharingSession.shared.deviceToken(base:base)
            let client = CollabClient(base:base,token:token)
            let info = try await client.post("devices")
            guard let pid = info["principal_id"] as? String else { throw SharingError.noResponse }
            let origin = try CollaborationTransport.origin(base)
            guard base == store.gatewayURL,
                  store.isDeviceNotebook || store.isActiveAccount(origin: origin, principal: pid) else {
                throw SharingError.gateway("Open this account’s notebook or return to the device notebook before syncing.")
            }
            let generation = store.syncGeneration?.uuidString ?? "original"
            let account = accountPrefix(origin) + [pid, Self.notebookKey(store), generation].joined(separator: ".")
            if currentAccount != account { clearPresentation(); currentAccount = account }
            PairedChatSync.shared.observe(info, store: store, base: base)
            UserDefaults.standard.set(account,forKey:lastAccountKey(origin))
            var pending = [String]()
            do { try await PairedFolderSync.shared.reconcile(store,client:client,account:account,choice:folderChoice) }
            catch is CancellationError { throw CancellationError() }
            catch SharingError.unauthorized(let message) { throw SharingError.unauthorized(message) }
            catch { pending.append("Folders: " + error.localizedDescription) }
            guard base == store.gatewayURL else { throw CancellationError() }
            var checkpoint = try UserDefaults.standard.data(forKey:account).map { try JSONDecoder().decode(Checkpoint.self, from:$0) } ?? Checkpoint()
            let startingCursor = checkpoint.cursor
            func persist() throws {
                guard base == store.gatewayURL else { throw SharingError.gateway("Gateway changed during sync. Try again.") }
                UserDefaults.standard.set(try JSONEncoder().encode(checkpoint), forKey:account)
            }
            func recordConflict(_ m: Meeting, _ revision: Int64) {
                conflicts.removeAll { $0.id == m.id }
                conflicts.append(Conflict(remote:m, revision:revision, account:account, localRevision:store.syncRecord(id:m.id)?.localRevision ?? 0))
            }
            func publicMembership(_ m: Meeting) -> [UUID] {
                let shared = Set(store.folders.filter(\.isPublic).map(\.id))
                return m.folderIDs.filter(shared.contains).sorted { $0.uuidString < $1.uuidString }
            }
            func apply(_ m: Meeting, _ revision: Int64, _ local: Int64) throws {
                guard base == store.gatewayURL else { throw SharingError.gateway("Gateway changed during sync.") }
                let shared = Set(store.folders.filter(\.isPublic).map(\.id))
                let localOnly = store.syncRecord(id:m.id)?.folderIDs.filter { !shared.contains($0) } ?? []
                var merged = m
                merged.folderIDs = publicMembership(m) + localOnly
                switch store.applySyncedMeeting(merged, remoteRevision:revision, baseLocalRevision:local) {
                case .applied:
                    guard let now = store.syncRecord(id:m.id) else { throw SharingError.noResponse }
                    checkpoint.marks[m.id.uuidString] = Mark(remote:revision,local:now.localRevision,publicFolderIDs:m.folderIDs.sorted { $0.uuidString < $1.uuidString })
                    conflicts.removeAll { $0.id == m.id }
                    try persist()
                case .conflict: recordConflict(m, revision)
                case .unavailable: throw SharingError.gateway("A meeting is busy or could not be saved. Try sync again.")
                }
            }
            func push(_ m: Meeting, _ expected: Int64) async throws {
                guard base == store.gatewayURL, m.status == .ready else { throw CancellationError() }
                let membership = publicMembership(m)
                let data = try await client.post("sync/push", ["meeting_id":m.id.uuidString,"base_revision":expected,"meeting":try Self.wire(m,folderIDs:membership)])
                guard base == store.gatewayURL, let revision = (data["revision"] as? NSNumber)?.int64Value,
                      let accepted = data["accepted"] as? Bool else { throw SharingError.noResponse }
                if accepted {
                    checkpoint.marks[m.id.uuidString] = Mark(remote:revision,local:m.localRevision,publicFolderIDs:(data["folder_ids"] as? [String])?.compactMap(UUID.init(uuidString:)) ?? membership)
                    conflicts.removeAll { $0.id == m.id }
                    try persist()
                } else {
                    recordConflict(try Self.decode(data["meeting"]), revision)
                }
            }
            if let (item, useLocal) = resolution {
                guard item.account == account, let now = store.syncRecord(id:item.id), now.localRevision == item.localRevision else {
                    throw SharingError.gateway("The meeting changed again. Sync and review the two versions.")
                }
                if useLocal { try await push(now, item.revision) }
                else {
                    // Refresh the remote copy before discarding any local edit.
                    let latest = try await client.post("sync/latest", ["meeting_id":item.id.uuidString])
                    guard let rev = (latest["revision"] as? NSNumber)?.int64Value else { throw SharingError.noResponse }
                    let m = try Self.decode(latest["meeting"])
                    if rev != item.revision { recordConflict(m,rev); throw SharingError.gateway("The synced version changed. Review it before choosing.") }
                    try apply(m,rev,item.localRevision)
                }
            }
            for local in store.syncedMeetings() {
                try Task.checkCancellation()
                let mark = checkpoint.marks[local.id.uuidString]
                if conflicts.contains(where: { $0.id == local.id && $0.localRevision == local.localRevision }) { continue }
                if mark?.local != local.localRevision || mark?.publicFolderIDs != publicMembership(local) {
                    do { try await push(local,mark?.remote ?? 0) }
                    catch SharingError.payloadTooLarge { pending.append(local.displayTitle + " exceeds the gateway upload limit.") }
                }
            }
            var scanCursor = checkpoint.cursor
            var hasBlockedEvent = false
            while true {
                try Task.checkCancellation()
                let page = try await client.post("sync/pull", ["since":scanCursor])
                guard let events = page["events"] as? [[String:Any]], let cursor = (page["cursor"] as? NSNumber)?.int64Value,
                      let more = page["has_more"] as? Bool else { throw SharingError.noResponse }
                for event in events {
                    guard let revision = (event["revision"] as? NSNumber)?.int64Value else { throw SharingError.noResponse }
                    let remote = try Self.decode(event["meeting"])
                    let mark = checkpoint.marks[remote.id.uuidString]
                    if (mark?.remote ?? 0) >= revision { continue }
                    // Folder sync can be incomplete or a folder can arrive between the two requests.
                    // Preserve the cursor so missing membership is retried instead of silently removed.
                    if remote.folderIDs.contains(where: { folderID in
                        !store.folders.contains(where: { $0.id == folderID && $0.isPublic })
                    }) {
                        hasBlockedEvent = true
                        if pending.isEmpty { pending.append("Waiting for folder changes.") }
                        continue
                    }
                    try apply(remote,revision,mark?.local ?? 0)
                    // Keep the durable cursor behind unresolved edits, and continue fetching unrelated meetings.
                    if conflicts.contains(where: { $0.id == remote.id }) { hasBlockedEvent = true }
                    if !hasBlockedEvent { checkpoint.cursor = revision }
                }
                scanCursor = cursor
                if !hasBlockedEvent { checkpoint.cursor = cursor }
                if checkpoint.cursor != startingCursor { try persist() }
                if !more { break }
            }
            do { try await PairedChatSync.shared.reconcile(store, client: client, choice: chatChoice) }
            catch is CancellationError { throw CancellationError() }
            catch SharingError.unauthorized(let message) { throw SharingError.unauthorized(message) }
            catch { pending.append("Chats: " + error.localizedDescription) }
            let summary: String
            if !conflicts.isEmpty || !PairedFolderSync.shared.conflicts.isEmpty || !PairedChatSync.shared.conflicts.isEmpty {
                summary = "Review the conflicting versions below."
            } else if !pending.isEmpty {
                summary = "Some changes are still waiting to sync."
            } else {
                summary = "Synced at " + Date().formatted(date:.omitted,time:.shortened)
            }
            consecutiveFailures = pending.isEmpty ? 0 : consecutiveFailures + 1
            status = ([summary] + pending).joined(separator:"\n")
        } catch is CancellationError { }
        catch SharingError.unauthorized(let message) {
            if UserDefaults.standard.string(forKey: SyncPreferences.autoKey) == base {
                UserDefaults.standard.removeObject(forKey: SyncPreferences.autoKey)
            }
            clearPresentation()
            status = message + " Automatic sync stopped."
        }
        catch {
            consecutiveFailures += 1
            status = error.localizedDescription
        }
    }

    private static func wire(_ m: Meeting, folderIDs:[UUID]) throws -> [String:Any] {
        var copy = m; copy.folderIDs = folderIDs; copy.audioFiles = []; copy.completedAudio = []; copy.localRevision = 0; copy.failure = nil
        guard let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(copy)) as? [String:Any] else { throw SharingError.noResponse }
        return object
    }
    private static func decode(_ obj: Any?) throws -> Meeting {
        guard let obj = obj as? [String:Any] else { throw SharingError.noResponse }
        return try JSONDecoder().decode(Meeting.self, from:JSONSerialization.data(withJSONObject:obj))
    }
}

struct NotebookAutoSync: ViewModifier {
    @EnvironmentObject private var store: NotesStore
    @Environment(\.scenePhase) private var phase
    @AppStorage(SyncPreferences.autoKey) private var enabledOrigin = ""
    private var activeOrigin: String? {
        #if os(iOS)
        guard phase == .active else { return nil }
        #endif
        return !enabledOrigin.isEmpty && enabledOrigin == store.gatewayURL ? enabledOrigin : nil
    }

    func body(content: Content) -> some View {
        content.task(id: activeOrigin) {
            guard let origin = activeOrigin else { return }
            while !Task.isCancelled && store.gatewayURL == origin {
                await NotebookSync.shared.run(store)
                let interval = 4 << min(NotebookSync.shared.consecutiveFailures, 4)
                do { try await Task.sleep(for: .seconds(interval)) } catch { return }
            }
        }
        .onChange(of: store.gatewayURL) { _, _ in NotebookSync.shared.clearPresentation() }
        .onChange(of: store.notebookDirectory) { _, _ in NotebookSync.shared.clearPresentation() }
        .onChange(of: store.syncGeneration) { _, _ in NotebookSync.shared.clearPresentation() }
        .onReceive(Publishers.Merge4(
            store.$threads.dropFirst().map { _ in () },
            store.$meetings.dropFirst().map { _ in () },
            store.$trashItems.dropFirst().map { _ in () },
            store.$folders.dropFirst().map { _ in () }
        ).debounce(for: .milliseconds(800), scheduler: RunLoop.main)) {
            guard let origin = activeOrigin else { return }
            Task {
                guard origin == store.gatewayURL, origin == enabledOrigin else { return }
                await NotebookSync.shared.run(store)
            }
        }
    }
}

struct DeviceSyncSettingsView: View {
    @EnvironmentObject private var store: NotesStore
    @ObservedObject private var sync = NotebookSync.shared
    @ObservedObject private var folderSync = PairedFolderSync.shared
    @AppStorage(SyncPreferences.autoKey) private var enabledOrigin = ""
    @State private var code = ""
    @State private var input = ""
    @State private var enrollment = ""
    @State private var message = ""
    @State private var devices = [PairedDevice]()
    @State private var current = ""
    @State private var working = false
    @State private var confirmJoin = false
    @State private var confirmDisconnect = false
    @State private var hasCredential = false
    @State private var workspaceConfigured = false
    @State private var workspaceDomain: String?
    private struct PairedDevice: Identifiable { let id: String; let label: String }
    private var client: CollabClient { CollabClient(base:store.gatewayURL) }

    var body: some View {
        Form {
            #if os(macOS)
            MacSyncGatewaySection()
            #endif
            Section("Meeting sync") {
                #if os(macOS)
                NavigationLink("Account") { AccountSettingsView() }.accessibilityIdentifier("sync.account")
                #endif
                Text("Sync completed meetings, private notes, transcripts, photos and Trash through this gateway. Recordings and unfinished drafts stay on this device.").font(.footnote)
                Toggle("Sync while OpenNotes is open", isOn: Binding(get:{ enabledOrigin == store.gatewayURL && !enabledOrigin.isEmpty },
                    set:{ enabledOrigin = $0 ? store.gatewayURL : "" }))
                HStack {
                    Button("Sync now") { Task { await sync.run(store); await loadSession() } }
                        .accessibilityIdentifier("sync.now").disabled(sync.busy)
                    if sync.busy { ProgressView().controlSize(.small) }
                }
                if !sync.status.isEmpty { Text(sync.status).font(.footnote).accessibilityIdentifier("sync.status") }
            }
            if !sync.conflicts.isEmpty {
                Section("Conflicting versions") {
                    ForEach(sync.conflicts) { c in
                        NavigationLink(c.remote.displayTitle) { conflictDetail(c) }
                            .accessibilityIdentifier("sync.conflict." + c.id.uuidString)
                    }
                }
            }
            Section("Folders") {
                NavigationLink("Shared folders") { SharedFoldersView() }
                if let workspaceDomain {
                    NavigationLink("Workspace notes · " + workspaceDomain) { WorkspaceNotesView() }
                } else if workspaceConfigured {
                    Text("Sign in with a verified organization account on this device to read workspace notes.").font(.footnote)
                }
                ForEach(folderSync.conflicts) { c in
                    VStack(alignment:.leading) {
                        Text("Folder changed on both devices").font(.headline)
                        Text("This device: " + (c.local?.name ?? "Unpublished"))
                        Text("Paired notebook: " + (c.remote?.name ?? "Unpublished"))
                        Button("Use this device’s folder settings") { Task { await sync.run(store,folderChoice:(c,true)) } }
                        Button("Use paired folder settings") { Task { await sync.run(store,folderChoice:(c,false)) } }
                    }.disabled(sync.busy)
                }
            }
            Section("Pair another device") {
                Text("Use the same reachable HTTPS gateway on both devices. Paste the single-use code in OpenNotes on the new device within 10 minutes. Creating a code enables sync. A paired device can read and edit your completed meetings.")
                    .font(.footnote)
                Button("Create pairing code") {
                    work {
                        guard try CollaborationTransport.canIssueCode(store.gatewayURL) else {
                            throw SharingError.gateway("Loopback reaches only this device. Configure an HTTPS gateway on both devices to pair.")
                        }
                        let result = try await client.post("pair/create")
                        guard let value = result["code"] as? String else { throw SharingError.noResponse }
                        code = value
                        hasCredential = true
                        enabledOrigin = store.gatewayURL
                        try await refresh()
                    }
                }.accessibilityIdentifier("sync.createCode").disabled(sync.busy)
                if !code.isEmpty {
                    Text(code).font(.system(.caption,design:.monospaced)).textSelection(.enabled)
                        .task(id: code) {
                            do { try await Task.sleep(for: .seconds(600)) } catch { return }
                            code = ""
                        }
                    Button("Copy pairing code") {
                        #if os(macOS)
                        let board = NSPasteboard.general
                        board.prepareForNewContents(with: .currentHostOnly)
                        board.setString(code, forType: .string)
                        let written = board.changeCount
                        Task {
                            try? await Task.sleep(for: .seconds(600))
                            if board.changeCount == written { board.clearContents() }
                        }
                        #else
                        UIPasteboard.general.setItems([["public.utf8-plain-text":code]], options:[.localOnly:true,.expirationDate:Date().addingTimeInterval(600)])
                        #endif
                    }.accessibilityIdentifier("sync.copyCode")
                }
                SecureField("Code from another device",text:$input).accessibilityIdentifier("sync.joinCode").submitLabel(.done)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                if !store.isDeviceNotebook {
                    Text("Sign out of the account notebook to join another notebook.").font(.footnote)
                }
                Button("Join paired notebook") { confirmJoin = true }.accessibilityIdentifier("sync.join").disabled(sync.busy || !store.isDeviceNotebook || input.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            }
            Section("Paired devices") {
                Button("Load devices") { work { try await refresh() } }
                if hasCredential && store.isDeviceNotebook {
                    Button("Disconnect this device", role: .destructive) { confirmDisconnect = true }
                        .accessibilityIdentifier("sync.disconnect").disabled(sync.busy)
                }
                ForEach(devices) { d in
                    HStack { Text(d.label); Spacer()
                        if current == d.id { Text("This device").font(.caption) }
                        else { Button("Revoke",role:.destructive) { work { _ = try await client.post("devices/revoke",["device_id":d.id]); code = ""; try await refresh() } } }
                    }
                }
            }
            ChatSyncSection()
            Section("Gateway enrollment") {
                SecureField("Operator enrollment code",text:$enrollment)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                Button("Save enrollment code") {
                    work { try await SharingSession.shared.saveEnrollment(enrollment,base:store.gatewayURL); enrollment = ""; message = "Enrollment code saved for this gateway." }
                }.disabled(enrollment.isEmpty)
            }
            if !message.isEmpty { Section { Text(message).font(.footnote) } }
        }
        #if os(iOS)
        .scrollDismissesKeyboard(.interactively)
        #endif
        .disabled(working)
        .navigationTitle("Devices & sync")
        .onChange(of: store.gatewayURL) { _, _ in
            devices = []; current = ""; message = ""; code = ""; input = ""; enrollment = ""
        }
        .task(id: store.gatewayURL) { await loadSession() }
        .confirmationDialog("Disconnect this device?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) {
                work {
                    let base = store.gatewayURL
                    enabledOrigin = ""
                    try await SharingSession.shared.disconnect(base: base)
                    hasCredential = false
                    code = ""; devices = []; current = ""; workspaceDomain = nil
                    message = "Disconnected. Local notes were kept."
                }
            }
        } message: {
            Text("This revokes this device’s access and stops sync. Local notes stay here. Keep another paired device or a linked account to reconnect to the same notebook.")
        }
        .confirmationDialog("Join this notebook and merge completed meetings from this device?", isPresented:$confirmJoin, titleVisibility: .visible) {
            Button("Join and sync") {
                work {
                    let base = store.gatewayURL
                    try await SharingSession.shared.join(base:base,code:input)
                    guard base == store.gatewayURL else { throw CancellationError() }
                    input = ""; code = ""; hasCredential = true
                    await sync.run(store)
                    enabledOrigin = base
                    await loadSession()
                    message = "Device paired."
                }
            }
        }
    }
    @ViewBuilder private func conflictDetail(_ c: NotebookSync.Conflict) -> some View {
        Form {
            if let local = store.syncRecord(id:c.id) { conflictVersion("On this device",local) }
            conflictVersion("From paired notebook",c.remote)
            if store.syncRecord(id: c.id)?.status != .ready {
                Text("Finish this draft on this device before choosing a version.")
            }
            Section("Keep one version") {
                Button("Keep this device’s version") { Task { await sync.run(store,resolution:(c,true)) } }
                    .accessibilityIdentifier("sync.keepLocal")
                Button("Use paired notebook version") { Task { await sync.run(store,resolution:(c,false)) } }
                    .accessibilityIdentifier("sync.keepRemote")
            }.disabled(sync.busy || store.syncRecord(id: c.id)?.status != .ready || !sync.conflicts.contains(where:{ $0.id == c.id && $0.revision == c.revision && $0.localRevision == c.localRevision }))
            Text(sync.status).font(.footnote)
        }.navigationTitle("Review versions")
    }
    @ViewBuilder private func conflictVersion(_ name: String, _ m: Meeting) -> some View {
        Section(name) {
            Text(m.displayTitle).font(.headline)
            if m.deletedAt != nil { Text("In Trash") }
            if !m.summary.isEmpty { Text(m.summary).textSelection(.enabled) }
            if !m.privateNotes.isEmpty { Text("Private notes").font(.subheadline.bold()); Text(m.privateNotes).textSelection(.enabled) }
            if !m.attendees.isEmpty { Text("Attendees · " + m.attendees.joined(separator: ", ")) }
            let names = store.folders.filter { m.folderIDs.contains($0.id) }.map(\.name)
            if !names.isEmpty { Text("Folders · " + names.joined(separator: ", ")) }
            if !m.turns.isEmpty { DisclosureGroup("Transcript") { ForEach(m.turns) { turn in Text("\(turn.speaker): \(turn.text)") } } }
            if !m.photos.isEmpty {
                DisclosureGroup("Photos (\(m.photos.count))") {
                    ForEach(m.photos.indices, id: \.self) { i in
                        #if os(macOS)
                        if let photo = NSImage(data: m.photos[i]) { Image(nsImage: photo).resizable().scaledToFit().frame(maxHeight: 200) }
                        #else
                        if let photo = UIImage(data: m.photos[i]) { Image(uiImage: photo).resizable().scaledToFit().frame(maxHeight: 200) }
                        #endif
                    }
                }
            }
        }
    }
    private func loadSession() async {
        workspaceConfigured = false; workspaceDomain = nil
        hasCredential = false
        guard let headers = try? await SharingSession.shared.currentAuthorizationHeaders(base:store.gatewayURL), !headers.isEmpty else { return }
        hasCredential = true
        try? await refresh()
        guard let state = try? await client.post("workspace/state") else { return }
        workspaceConfigured = state["configured"] as? Bool == true
        workspaceDomain = state["eligible"] as? Bool == true ? state["domain"] as? String : nil
    }
    private func refresh() async throws {
        let base = store.gatewayURL
        let result = try await client.post("devices")
        guard base == store.gatewayURL else { throw CancellationError() }
        PairedChatSync.shared.observe(result, store: store, base: base)
        hasCredential = true
        current = result["current"] as? String ?? ""
        devices = (result["devices"] as? [[String:String]] ?? []).compactMap { row in
            guard let id = row["id"], let label = row["label"] else { return nil }; return PairedDevice(id:id,label:label)
        }
    }
    private func work(_ action: @escaping @MainActor () async throws -> Void) {
        guard !working else { return }; working = true; message = ""
        Task { defer { working = false }; do { try await action() } catch { message = error.localizedDescription } }
    }
}

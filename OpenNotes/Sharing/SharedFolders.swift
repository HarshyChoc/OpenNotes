import SwiftUI
import CryptoKit

@MainActor final class PairedFolderSync: ObservableObject {
    static let shared = PairedFolderSync()
    struct Clash: Identifiable {
        let id: UUID
        let local: Folder?
        let remote: Folder?
        let version: Int64
        let account: String
    }
    private struct Mark: Codable {
        let version: Int64
        let fingerprint: String?
    }
    private struct Record {
        let id: UUID
        let version: Int64
        let folder: Folder?
        init(_ data: [String:Any]) throws {
            guard let text = data["id"] as? String, let id = UUID(uuidString:text),
                  let revision = (data["version"] as? NSNumber)?.int64Value,
                  data["folder"] != nil else { throw SharingError.noResponse }
            self.id = id; version = revision
            if let obj = data["folder"] as? [String:Any] {
                folder = try JSONDecoder().decode(Folder.self,from:JSONSerialization.data(withJSONObject:obj))
                guard folder?.id == id else { throw SharingError.noResponse }
            } else {
                guard data["folder"] is NSNull else { throw SharingError.noResponse }
                folder = nil
            }
        }
    }
    @Published private(set) var conflicts = [Clash]()
    private var running = false
    func clearConflicts() { conflicts = [] }
    func reconcile(_ store: NotesStore, client: CollabClient, account: String, choice: (Clash,Bool)? = nil) async throws {
        guard !running else { throw SharingError.gateway("Folder sync is already running.") }
        running = true
        defer { running = false }
        let pref = account + ".folders"
        var marks = try UserDefaults.standard.data(forKey:pref).map { try JSONDecoder().decode([String:Mark].self,from:$0) } ?? [:]
        let response = try await client.post("folders/list")
        guard let rows = response["folders"] as? [[String:Any]] else { throw SharingError.noResponse }
        let records = try rows.map(Record.init)
        let remote = Dictionary(uniqueKeysWithValues:records.map { ($0.id,$0) })
        let ids = Set(remote.keys).union(store.folders.filter(\.isPublic).map(\.id))
        var unresolved = [Clash]()
        for id in ids {
            guard store.gatewayURL == client.base else { throw SharingError.gateway("Gateway changed during sync.") }
            let local = store.folders.first { $0.id == id }
            let syncedLocal = local?.isPublic == true ? local : nil
            let record = remote[id], mark = marks[id.uuidString]
            let localPrint = try Self.fingerprint(syncedLocal)
            let remotePrint = try Self.fingerprint(record?.folder)
            let revision = record?.version ?? 0
            let localChanged = localPrint != mark?.fingerprint
            let remoteChanged = revision != (mark?.version ?? 0)
            let validChoice = choice?.0.id == id && choice?.0.account == account &&
                choice?.0.local == local && choice?.0.version == revision
            var accepted = revision
            if localPrint != remotePrint {
                // A private folder with this UUID may have been independently restored on this device.
                let hasCollision = (localChanged && remoteChanged) || (mark == nil && local != nil && syncedLocal == nil)
                if hasCollision && !validChoice {
                    unresolved.append(Clash(id:id,local:local,remote:record?.folder,version:revision,account:account))
                    continue
                }
                if validChoice ? choice?.1 == true : localChanged {
                    let body: [String:Any] = ["folder_id":id.uuidString, "base_revision":revision,
                                              "folder":try Self.object(syncedLocal)]
                    let result = try await client.post("folders/push",body)
                    let latest = try Record(result)
                    guard store.gatewayURL == client.base else { throw SharingError.gateway("Gateway changed during sync.") }
                    if result["accepted"] as? Bool != true {
                        unresolved.append(Clash(id:id,local:local,remote:latest.folder,version:latest.version,account:account))
                        continue
                    }
                    accepted = latest.version
                } else {
                    let didSave: Bool
                    if var folder = record?.folder {
                        folder.isFavorite = local?.isFavorite ?? false
                        didSave = store.applyPairedFolder(folder,replacing:local)
                    } else { didSave = store.unpublishPairedFolder(id,replacing:local) }
                    guard didSave else { throw SharingError.gateway("Could not save the synced folder. Retry when local edits finish.") }
                }
            }
            // An edit made during the POST must remain dirty for the next sync.
            let newFingerprint: String?
            if localPrint == remotePrint { newFingerprint = localPrint }
            else if validChoice ? choice?.1 == true : localChanged { newFingerprint = localPrint }
            else { newFingerprint = remotePrint }
            if mark?.version != accepted || mark?.fingerprint != newFingerprint {
                marks[id.uuidString] = Mark(version:accepted,fingerprint:newFingerprint)
                UserDefaults.standard.set(try JSONEncoder().encode(marks),forKey:pref)
            }
        }
        conflicts = unresolved
    }
    private static func object(_ folder: Folder?) throws -> Any {
        guard var folder else { return NSNull() }
        folder.isFavorite = false
        return try JSONSerialization.jsonObject(with:JSONEncoder().encode(folder))
    }
    private static func fingerprint(_ folder: Folder?) throws -> String? {
        guard let folder else { return nil }
        let data = try JSONSerialization.data(withJSONObject:object(folder),options:[.sortedKeys])
        return Data(SHA256.hash(data:data)).base64EncodedString()
    }
}

struct SharedFoldersView: View {
    @EnvironmentObject private var store: NotesStore
    @State private var received = [InboxFolder]()
    #if os(macOS)
    @State private var workspaceDomain: String?
    @State private var workspaceConfigured = false
    #endif
    @State private var code = ""
    @State private var error = ""
    @State private var loading = false
    private struct InboxFolder: Identifiable { let id: String; let name: String }
    private var client: CollabClient { CollabClient(base:store.gatewayURL) }
    var body: some View {
        Form {
            #if os(macOS)
            Section("Workspace") {
                if let workspaceDomain {
                    NavigationLink("Workspace notes · " + workspaceDomain) { WorkspaceNotesView() }
                } else if workspaceConfigured {
                    NavigationLink("Sign in with your organization") { AccountSettingsView() }
                } else {
                    Text("Workspace notes require a gateway with organization sign-in.").foregroundStyle(.secondary)
                }
            }
            #endif
            Section("Shared with me") {
                if received.isEmpty { Text("No accepted folders.").foregroundStyle(.secondary) }
                ForEach(received) { folder in NavigationLink(folder.name) { ReceivedFolderView(grant:folder.id,name:folder.name) } }
                Button("Refresh folders") { Task { await refresh() } }
            }
            Section("Accept an invitation") {
                Text("Use the sender’s HTTPS gateway. An accepted invitation is linked to this notebook and its paired devices.").font(.footnote)
                SecureField("Folder invitation code",text:$code).autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                Button("Accept folder invitation") {
                    Task {
                        loading = true; defer { loading = false }
                        do { _ = try await client.post("folders/join",["code":code.trimmingCharacters(in:.whitespacesAndNewlines)])
                            code = ""; await refresh()
                        } catch { self.error = error.localizedDescription }
                    }
                }.disabled(code.isEmpty)
            }
            Section("Invite people to my folders") {
                let folders = store.folders.filter(\.isPublic)
                if folders.isEmpty { Text("In a folder’s settings, turn on sync to paired devices. Then sync your notebook.").font(.footnote) }
                ForEach(folders) { f in NavigationLink(f.name) { FolderInvitationsView(folder:f) } }
            }
            if !error.isEmpty { Text(error).font(.footnote) }
        }.navigationTitle("Shared folders").disabled(loading).task { await refresh() }
    }
    private func refresh() async {
        do {
            let result = try await client.post("folders/inbox")
            guard let rows = result["folders"] as? [[String:Any]] else { throw SharingError.noResponse }
            received = rows.compactMap { row in
                guard let id = row["grant_id"] as? String, let folder = row["folder"] as? [String:Any], let name = folder["name"] as? String else { return nil }
                return InboxFolder(id:id,name:name)
            }; error = ""
            #if os(macOS)
            if let state = try? await client.post("workspace/state") {
                workspaceConfigured = state["configured"] as? Bool == true
                workspaceDomain = state["eligible"] as? Bool == true ? state["domain"] as? String : nil
            }
            #endif
        } catch { self.error = error.localizedDescription }
    }
}

private struct ReceivedFolderView: View {
    @EnvironmentObject private var store: NotesStore
    let grant: String
    let name: String
    private struct PublishedNote: Identifiable { let id:String; let title:String; let summary:String }
    @State private var notes = [PublishedNote]()
    @State private var canReadTranscript = false
    @State private var message = ""
    var body: some View {
        List {
            ForEach(notes) { note in
                DisclosureGroup(note.title) {
                    Text(note.summary).textSelection(.enabled)
                    if canReadTranscript {
                        NavigationLink("Read transcript") { FolderTranscriptView(grant:grant,edition:note.id) }
                    }
                }
            }
            if notes.isEmpty && message.isEmpty { Text("No published meetings in this folder.") }
            if !message.isEmpty { Text(message) }
        }.navigationTitle(name).task { await refresh() }.refreshable { await refresh() }
        #if os(macOS)
        .toolbar { Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } } }
        #endif
    }
    private func refresh() async {
        do {
            let data = try await CollabClient(base:store.gatewayURL).post("folders/read",["grant_id":grant])
            guard let rows = data["notes"] as? [[String:String]] else { throw SharingError.noResponse }
            notes = rows.compactMap { row in guard let id = row["id"],let title = row["title"],let summary = row["summary"] else { return nil }
                return PublishedNote(id:id,title:title,summary:summary) }
            canReadTranscript = data["transcript_access"] as? Bool == true
            message = data["transcript_needs_signin"] as? Bool == true ? "Sign in on this device to open the granted transcripts." : ""
        } catch { notes = []; message = error.localizedDescription }
    }
}

struct FolderInvitationsView: View {
    @EnvironmentObject private var store: NotesStore
    let folder: Folder
    private struct Grant: Identifiable { let id:String; let label:String; let state:String; let scope:String }
    @State private var grants = [Grant]()
    @State private var includeTranscripts = false
    @State private var label = ""
    @State private var code = ""
    @State private var message = ""
    @State private var busy = false
    private var client: CollabClient { CollabClient(base:store.gatewayURL) }
    var body: some View {
        Form {
            Section("Read-only access") {
                Text("Recipients see this folder’s name, description, and every current or future member meeting with a published summary. Publish each summary in Share meeting. Membership changes reach the gateway when your notebook syncs.").font(.footnote)
                TextField("Invitation label",text:$label)
                Toggle("Include full transcripts",isOn:$includeTranscripts)
                if includeTranscripts {
                    Text("The signed-in recipient can open the full transcript of each published member meeting, including meetings added later.").font(.footnote)
                }
                Button("Create invitation code") { work {
                    guard try CollaborationTransport.canIssueCode(store.gatewayURL) else { throw SharingError.gateway("Configure a reachable HTTPS gateway before inviting another notebook.") }
                    let r = try await client.post("folders/grant",["folder_id":folder.id.uuidString,"label":label,"include_transcript":includeTranscripts])
                    guard let value = r["code"] as? String else { throw SharingError.noResponse }
                    code = value; try await refresh()
                } }.disabled(label.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                if !code.isEmpty {
                    Text("The first enrolled notebook to accept this code gets access. The code expires in 24 hours.").font(.footnote)
                    Text(code).font(.caption.monospaced()).textSelection(.enabled)
                    ShareLink(item:"Open OpenNotes on \(store.gatewayURL). In Devices & sync → Shared folders, accept this code: " + code)
                }
            }
            Section("Invitations") {
                ForEach(grants) { g in
                    HStack { VStack(alignment:.leading) { Text(g.label); Text(g.state + " · " + g.scope).font(.caption) }; Spacer()
                        Button("Revoke",role:.destructive) { work {
                            _ = try await client.post("folders/revoke",["folder_id":folder.id.uuidString,"grant_id":g.id])
                            code = ""; try await refresh()
                        } }
                    }
                }
                Button("Refresh invitations") { work { try await refresh() } }
            }
            if !message.isEmpty { Text(message) }
        }.disabled(busy).navigationTitle(folder.name).task { do { try await refresh() } catch { message = error.localizedDescription } }
    }
    private func refresh() async throws {
        let result = try await client.post("folders/grants",["folder_id":folder.id.uuidString])
        guard let rows = result["grants"] as? [[String:String]] else { throw SharingError.noResponse }
        grants = rows.compactMap { r in guard let id = r["id"],let label = r["label"],let state = r["state"] else { return nil }
            return Grant(id:id,label:label,state:state,scope:r["scope"] ?? "Summary only") }
    }
    private func work(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }; busy = true; message = ""
        Task { defer { busy = false }; do { try await action() } catch { message = error.localizedDescription } }
    }
}

private struct FolderTranscriptView: View {
    @EnvironmentObject private var store: NotesStore
    let grant: String
    let edition: String
    @State private var bodyText = ""
    var body: some View {
        ScrollView {
            Text(bodyText).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading).padding()
        }.navigationTitle("Shared transcript").task { await load() }.refreshable { await load() }
        #if os(macOS)
        .toolbar { Button("Refresh", systemImage: "arrow.clockwise") { Task { await load() } } }
        #endif
    }
    private func load() async {
        do {
            let r = try await CollabClient(base:store.gatewayURL).post("folders/transcript",["grant_id":grant,"edition_id":edition])
            guard let transcript = r["transcript"] as? String else { throw SharingError.noResponse }
            bodyText = transcript.isEmpty ? "This meeting has no transcript." : transcript
        } catch { bodyText = error.localizedDescription }
    }
}

struct WorkspaceNotesView: View {
    @EnvironmentObject private var store: NotesStore
    private struct Item: Identifiable { let id:String; let title:String }
    @State private var notes = [Item]()
    @State private var message = ""
    var body: some View {
        List {
            ForEach(notes) { n in NavigationLink(n.title) { WorkspaceSummaryView(id:n.id) } }
            if !message.isEmpty { Text(message) }
        }.navigationTitle("Workspace notes").task { await load() }.refreshable { await load() }
        #if os(macOS)
        .toolbar { Button("Refresh", systemImage: "arrow.clockwise") { Task { await load() } } }
        #endif
    }
    private func load() async {
        do {
            let r = try await CollabClient(base:store.gatewayURL).post("workspace/inbox")
            guard let items = r["notes"] as? [[String:String]] else { throw SharingError.noResponse }
            notes = items.compactMap { n in
                guard let id = n["id"], let title = n["title"] else { return nil }
                return Item(id:id,title:title)
            }
            message = notes.isEmpty ? "No summaries have been shared with this workspace." : ""
        } catch { notes = []; message = error.localizedDescription }
    }
}

private struct WorkspaceSummaryView: View {
    @EnvironmentObject private var store: NotesStore
    let id: String
    @State private var title = ""
    @State private var summary = ""
    var body: some View {
        ScrollView { Text(summary).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading).padding() }
            .navigationTitle(title).task { await load() }.refreshable { await load() }
        #if os(macOS)
        .toolbar { Button("Refresh", systemImage: "arrow.clockwise") { Task { await load() } } }
        #endif
    }
    private func load() async {
        do {
            let r = try await CollabClient(base:store.gatewayURL).post("workspace/read",["edition_id":id])
            guard let name = r["title"] as? String, let text = r["summary"] as? String else { throw SharingError.noResponse }
            title = name; summary = text
        } catch { title = "Workspace note"; summary = error.localizedDescription }
    }
}

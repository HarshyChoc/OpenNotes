import SwiftUI
import UserNotifications

struct DesktopCompanionView: View {
    @EnvironmentObject private var store: NotesStore
    @State private var message: String?
    private var url: URL? {
        (try? CollaborationTransport.origin(store.gatewayURL)).flatMap(URL.init(string:))?.appendingPathComponent("desktop")
    }
    var body: some View {
        Form {
            Section {
                Image(systemName: "desktopcomputer").font(.system(size: 45, weight: .light))
                Text("OpenNotes on your computer").font(.system(.title, design: .serif))
                Text("On your Mac, open OpenNotes and choose Connect. Use the same gateway on both devices.")
                Text("Choose Create pairing code on this iPhone. Enter the code on your Mac and choose Join paired notebook within 10 minutes.")
                    .font(.callout).foregroundStyle(.secondary)
                NavigationLink("Devices & sync") { DeviceSyncSettingsView() }
            }
            if let url {
                Section("Browser companion") {
                    Text("You can also open this link in a browser and pair it with a new code.")
                    Text(url.absoluteString).font(.callout.monospaced()).textSelection(.enabled)
                    if url.scheme == "http" {
                        Text("This loopback address works on the computer running your gateway. Other computers need a reachable HTTPS gateway.").font(.footnote)
                    }
                    ShareLink(item: url) { Label("Share link", systemImage: "square.and.arrow.up") }
                }
                Section {
                    Button("Remind me tomorrow") { Task { await remind() } }
                    if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                }
            } else { Text("Set a gateway address in Settings to get your computer link.") }
        }.navigationTitle("Desktop companion").navigationBarTitleDisplayMode(.inline)
    }

    private func remind() async {
        do {
            let center = UNUserNotificationCenter.current()
            guard try await center.requestAuthorization(options: [.alert,.sound]) else {
                message = "Notifications are off. Enable them in iOS Settings to schedule this reminder."; return
            }
            let content = UNMutableNotificationContent()
            content.title = "Open OpenNotes on your computer"
            content.body = "Your desktop companion link is ready in Settings."
            content.userInfo = ["openDesktopCompanion": true]
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 86_400, repeats: false)
            try await center.add(UNNotificationRequest(identifier: "opennotes.desktop.reminder", content: content, trigger: trigger))
            message = "Reminder scheduled for tomorrow."
        } catch { message = error.localizedDescription }
    }
}

struct NotebookPrivacyView: View {
    @EnvironmentObject private var store: NotesStore
    @State private var exportURL: URL?
    @State private var error: String?
    @State private var erase = false
    @State private var done = false
    @AppStorage(SyncPreferences.autoKey) private var autoSyncOrigin = ""
    var body: some View {
        Form {
            Section("On this iPhone") {
                Text("OpenNotes saves notes, transcripts, photos, chat history and folders in the app’s local storage. Draft audio is retained for processing and retry.")
            }
            Section("What leaves the phone") {
                Text("Your gateway sends audio to OpenAI for transcription. Summaries can use transcripts, private notes and your work profile. Chat sends your question, relevant notes and attachments.")
                Text("Sync copies finished notes, transcripts and photos to the gateway and paired devices. Private chat sync also includes conversations and attachments. You choose separately what to share with others.")
            }
            Section("Export a notebook copy") {
                Text("The JSON export includes notes, photos, folders, chat history and trash. It excludes draft audio, saved dictations, credentials and settings.").font(.footnote)
                if let exportURL {
                    ShareLink(item: exportURL) { Label("Share notebook JSON", systemImage: "square.and.arrow.up") }
                    Button("Prepare a fresh export") { prepare() }
                } else { Button("Prepare notebook JSON") { prepare() } }
            }
            Section("Erase this device’s notebook") {
                Text("Remove this notebook’s meetings, draft audio, folders, chat, trash and saved dictations from this iPhone. This pauses automatic sync. Your remote notebook, published links, account and preferences are managed separately.").font(.footnote)
                Button("Erase local notebook…", role: .destructive) { erase = true }
                if done { Text("Local notebook erased.").foregroundStyle(.secondary) }
            }
            if let error { Section { Text(error).foregroundStyle(.secondary) } }
        }
        .navigationTitle("Data & privacy").navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Permanently erase the local notebook?", isPresented: $erase, titleVisibility: .visible) {
            Button("Erase notebook on this iPhone", role: .destructive) {
                autoSyncOrigin = ""
                do { try store.eraseLocalNotebook(); discardExport(); done = true; error = nil }
                catch { self.error = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This also deletes draft audio. This action cannot be undone.") }
        .onDisappear { discardExport() }
    }
    private func prepare() {
        do { let next = try store.exportNotebook(); if next != exportURL { discardExport() }; exportURL = next; error = nil }
        catch { self.error = error.localizedDescription }
    }
    private func discardExport() {
        if let exportURL { try? FileManager.default.removeItem(at: exportURL) }
        exportURL = nil
    }
}

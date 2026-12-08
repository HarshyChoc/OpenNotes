import AppKit
import SwiftUI
import UserNotifications
import ServiceManagement

struct MacSettingsView: View {
    enum Pane: String, CaseIterable, Identifiable {
        case preferences = "Preferences", profile = "Profile", calendar = "Calendar", sync = "Devices & sync", account = "Account", gateway = "AI connection", recovery = "Data & recovery"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .preferences: "slider.horizontal.3"
            case .profile: "person.crop.circle"
            case .calendar: "calendar"
            case .sync: "arrow.triangle.2.circlepath"
            case .account: "person.badge.shield.checkmark"
            case .gateway: "waveform"
            case .recovery: "externaldrive"
            }
        }
    }

    @EnvironmentObject private var store: NotesStore
    @Environment(\.dismiss) private var dismiss
    @State private var pane: Pane = .preferences
    @State private var endpoint = ""
    @State private var testing = false
    @State private var message: String?
    @State private var confirmingRestore = false
    @State private var automaticLaunch = SMAppService.mainApp.status == .enabled
    @AppStorage("opennotes.theme") private var theme = "dark"
    @AppStorage("opennotes.meetingNotifications") private var reminders = false
    @AppStorage("opennotes.diarization") private var separateSpeakers = false
    @AppStorage("recordSystemAudio") private var recordSystemAudio = false
    @AppStorage("opennotes.profile.name") private var name = ""
    @AppStorage("opennotes.profile.job") private var job = ""
    @AppStorage("opennotes.profile.company") private var company = ""
    @AppStorage("opennotes.profile.description") private var about = ""
    @AppStorage("opennotes.profile.role") private var role = "Other"
    @AppStorage("opennotes.profile.email") private var email = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Settings").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(16)
            Divider()
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Pane.allCases) { entry in
                        Button { pane = entry } label: {
                            Label(entry.rawValue, systemImage: entry.icon)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 8).padding(.horizontal, 9)
                                .background(pane == entry ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 7))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    Spacer()
                    Text("OpenNotes for Mac").font(.caption).foregroundStyle(.secondary).padding(8)
                }.padding(10).frame(width: 185)
                Divider()
                VStack(alignment: .leading, spacing: 0) {
                    switch pane {
                    case .sync: MacSyncView()
                    case .account: NavigationStack { AccountSettingsView() }.formStyle(.grouped)
                    default:
                        Form {
                            switch pane {
                            case .preferences: preferences
                            case .profile: profile
                            case .calendar: calendar
                            case .gateway: gateway
                            case .recovery: recovery
                            default: EmptyView()
                            }
                        }.formStyle(.grouped)
                    }
                    if let info = message ?? store.notice {
                        Text(info).foregroundStyle(.secondary).textSelection(.enabled).font(.callout).padding(14)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 750, height: 530)
        .onAppear { endpoint = store.gatewayURL }
        .onChange(of: pane) { _,_ in message = nil }
    }

    private var preferences: some View {
        Group {
            Section("General") {
                Picker("Appearance", selection: $theme) {
                    Text("System").tag("auto"); Text("Light").tag("light"); Text("Dark").tag("dark")
                }.pickerStyle(.segmented)
                Toggle("Open at login", isOn: Binding(get: { automaticLaunch }, set: setLogin))
            }
            Section("Meeting audio") {
                Toggle("Include audio from other apps", isOn: $recordSystemAudio)
                Text("New recordings use the microphone. Including Mac audio also requires Screen & System Audio Recording permission.").font(.caption).foregroundStyle(.secondary)
                Toggle("Identify speakers", isOn: $separateSpeakers)
                Text(separateSpeakers ? "OpenAI separates speaker turns and supplies timestamps." : "Using the lower-cost transcription model with a single speaker label.").font(.caption).foregroundStyle(.secondary)
                Button("Open microphone settings") { openPrivacy("Microphone") }
                Button("Open screen and audio settings") { openPrivacy("ScreenCapture") }
            }
        }
    }

    private var profile: some View {
        Section("Personal details") {
            TextField("Name", text: $name)
            TextField("Email", text: $email)
            TextField("Job title", text: $job)
            TextField("Company", text: $company)
            Picker("Work", selection: $role) {
                ForEach(["Investing", "Recruiting", "Customer facing", "Startup / generalist", "Other"], id: \.self) { Text($0) }
            }
            TextField("Company description", text: $about, axis: .vertical).lineLimit(2...5)
        }
    }

    private var calendar: some View {
        Section("Upcoming meetings") {
            Text(store.calendarEnabled ? "Connected to the calendars on this Mac." : "Connect Calendar to see upcoming events and prepare meeting notes.").foregroundStyle(.secondary)
            if store.calendarEnabled {
                Button("Refresh events") { Task { await store.refreshCalendar() } }
            } else {
                Button("Connect Calendar") { Task { await store.requestCalendar() } }
            }
            Button("Open calendar settings") { openPrivacy("Calendars") }
            Toggle("Remind me one minute before a meeting", isOn: Binding(get: { reminders }, set: { enabled in
                if !enabled { reminders = false; return }
                Task {
                    do {
                        reminders = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                        if !reminders { message = "Enable notifications for OpenNotes in System Settings." }
                    } catch { message = error.localizedDescription }
                }
            })).disabled(!store.calendarEnabled)
        }
    }

    private var gateway: some View {
        Section("OpenAI gateway") {
            TextField("Gateway address", text: $endpoint).textFieldStyle(.roundedBorder)
            HStack {
                Button("Save and check connection") {
                    do {
                        let base = try CollaborationTransport.origin(endpoint)
                        if base != store.gatewayURL {
                            UserDefaults.standard.removeObject(forKey: SyncPreferences.autoKey)
                            store.gatewayURL = base
                        }
                        message = nil
                        testing = true
                        Task { await MacLocalGateway.connect(store); testing = false }
                    } catch { message = error.localizedDescription }
                }.disabled(testing || !store.isDeviceNotebook || !store.canSwitchNotebook)
                if testing { ProgressView().controlSize(.small) }
            }
            Text(store.gatewayStatus).textSelection(.enabled)
            Text("The Mac and iPhone use the same gateway. Luna writes summaries and answers questions. The OpenAI key stays on the gateway.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var recovery: some View {
        Section("This notebook") {
            LabeledContent("Meetings", value: String(store.meetings.count))
            LabeledContent("In Trash", value: String(store.trashItems.count))
            Button("Export notebook…") {
                let panel = NSSavePanel(); panel.nameFieldStringValue = "OpenNotes notebook.json"
                guard panel.runModal() == .OK, let destination = panel.url else { return }
                do {
                    let export = try store.exportNotebook()
                    defer { try? FileManager.default.removeItem(at: export.deletingLastPathComponent()) }
                    try Data(contentsOf: export).write(to: destination, options: .atomic)
                    message = "Notebook exported."
                } catch { message = error.localizedDescription }
            }
            if store.hasRecoveryBackup {
                Button("Restore previous copy…") { confirmingRestore = true }
                    .confirmationDialog("Replace local changes with the previous saved copy?", isPresented: $confirmingRestore) {
                        Button("Restore", role: .destructive) {
                            do { let count = try store.recoverFromBackup(); message = "Recovered \(count) notes." }
                            catch { message = error.localizedDescription }
                        }
                    }
            }
            Text("Export includes private notes, attachments, transcripts, conversations and Trash. Draft audio stays on this Mac.").foregroundStyle(.secondary).font(.caption)
        }
    }

    private func openPrivacy(_ category: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + category) {
            NSWorkspace.shared.open(url)
        }
    }

    private func setLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            automaticLaunch = SMAppService.mainApp.status == .enabled
            if enabled && !automaticLaunch { SMAppService.openSystemSettingsLoginItems() }
        } catch { message = error.localizedDescription }
    }
}

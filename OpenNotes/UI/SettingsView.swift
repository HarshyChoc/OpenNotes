import SwiftUI
import UserNotifications
import EventKit
import UIKit

struct SettingsView: View {
    @EnvironmentObject private var store: NotesStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL

    @AppStorage("opennotes.theme") private var theme = "auto"
    @AppStorage("opennotes.profile.name") private var profileName = ""
    @AppStorage("opennotes.profile.email") private var profileEmail = ""
    @AppStorage("opennotes.profile.job") private var profileJob = ""
    @AppStorage("opennotes.profile.company") private var profileCompany = ""
    @AppStorage("opennotes.profile.description") private var profileDescription = ""
    @AppStorage("opennotes.profile.linkedin") private var profileLinkedIn = ""
    @AppStorage("opennotes.profile.role") private var profileRole = "Other"
    @AppStorage("opennotes.autoSendDictation") private var autoSendDictation = false
    @AppStorage("opennotes.diarization") private var identifySpeakers = false
    @AppStorage("opennotes.meetingNotifications") private var meetingNotifications = false

    @State private var endpointDraft = ""
    @State private var showingProfile = false
    @State private var showingNotificationHelp = false
    @State private var connectionCheckInProgress = false
    @State private var calendarActionInProgress = false

    private let roles = ["Investing", "Recruiting", "Customer facing", "Startup / generalist", "Other"]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 19) {
                reviewSection
                SettingsNavigationRow(icon: "desktopcomputer", title: "OpenNotes for your computer", detail: "Pair the Mac app or a browser", destination: DesktopCompanionView())
                    .background(OpenNotesStyle.surface(colorScheme), in: RoundedRectangle(cornerRadius: 16))
                profileSection
                preferencesSection
                deviceFeaturesSection
                connectionsSection
                recoverySection
                SettingsSection(title: "Data & sharing") {
                    SettingsNavigationRow(icon: "hand.raised", title: "Data & privacy", detail: "Storage, export and local deletion", destination: NotebookPrivacyView())
                }
                helpSection
                footer
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 34)
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
        }
        .background(OpenNotesStyle.canvas(colorScheme).ignoresSafeArea())
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showingProfile) { profileEditor }
        .alert("Notifications are off", isPresented: $showingNotificationHelp) {
            Button("Open iOS Settings") { openSystemSettings() }
            Button("Not now", role: .cancel) { }
        } message: {
            Text("Turn on notifications there, then enable Meeting reminders in OpenNotes.")
        }
        .onAppear { endpointDraft = store.gatewayURL }

    }

    private var profileHeader: some View {
        HStack(spacing: 15) {
            ZStack {
                Circle().fill(OpenNotesStyle.accent.opacity(0.22))
                Text(profileInitials)
                    .font(.system(size: 23, weight: .medium, design: .serif))
                    .foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
            }
            .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(profileName.isEmpty ? "Your profile" : profileName)
                    .font(OpenNotesStyle.editorial(23))
                    .foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
                Text(profileSummary)
                    .font(OpenNotesStyle.metadata())
                    .foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
            Button("Edit") { showingProfile = true }
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(OpenNotesStyle.accentText(colorScheme))
                .accessibilityHint("Edit your OpenNotes profile")
        }
        .padding(.vertical, 10)
    }

    private var profileInitials: String {
        let initials = profileName.split(whereSeparator: \.isWhitespace).prefix(2).compactMap(\.first)
        return initials.isEmpty ? "O" : String(initials)
    }

    private var profileSummary: String {
        let detail = [profileJob, profileCompany].filter { !$0.isEmpty }.joined(separator: " · ")
        return detail.isEmpty ? "Personal details" : detail
    }

    private var profileSection: some View {
        SettingsSection(title: "Account") {
            profileHeader.padding(.horizontal, 15)
            SettingsDivider()
            SettingsNavigationRow(icon: "person.badge.key", title: "Account", detail: "Sign-in and account controls", destination: AccountSettingsView())
            SettingsDivider()
            SettingsToggleRow(icon: "bell", title: "Meeting reminders", detail: "One minute before calendar meetings", isOn: $meetingNotifications, action: updateNotificationPreference)
        }
    }

    private var preferencesSection: some View {
        SettingsSection(title: "Appearance") {
            VStack(alignment: .leading, spacing: 12) {
                Label("Theme", systemImage: "circle.lefthalf.filled")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
                Picker("Appearance", selection: $theme) {
                    Text("Auto").tag("auto")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("Appearance")
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 12)

        }
    }

    private var reviewSection: some View {
        NavigationLink { YearReviewView() } label: {
            HStack(spacing: 12) {
                Image(systemName: "book.pages").font(.system(size: 30, weight: .light))
                VStack(alignment: .leading, spacing: 4) {
                    Text("Your year in notes").font(OpenNotesStyle.editorial(24))
                    Text("Year in review").font(OpenNotesStyle.metadata())
                }
                Spacer()
                Image(systemName: "arrow.up.right").font(.body.weight(.medium))
            }.padding(17)
            .foregroundStyle(Color(red: 0.15, green: 0.17, blue: 0.09))
            .background(Color(red: 0.82, green: 0.85, blue: 0.61), in: RoundedRectangle(cornerRadius: 16))
        }.buttonStyle(.plain)
    }

    private var connectionsSection: some View {
        SettingsSection(title: "Connections") {
            SettingsNavigationRow(icon: "arrow.triangle.2.circlepath", title: "Device sync", detail: "Pair devices and sync your notes", destination: DeviceSyncSettingsView())
            SettingsDivider()
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: connectionSymbol)
                        .foregroundStyle(connectionTint)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("AI gateway")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
                        Text(store.gatewayStatus.isEmpty ? "Not checked" : store.gatewayStatus)
                            .font(OpenNotesStyle.metadata())
                            .foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
                            .textSelection(.enabled)
                    }
                    Spacer()
                    Button {
                        Task { await checkGateway() }
                    } label: {
                        if connectionCheckInProgress { ProgressView().controlSize(.small) }
                        else { Text("Check") }
                    }
                    .disabled(connectionCheckInProgress)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(OpenNotesStyle.accentText(colorScheme))
                    .accessibilityLabel("Check AI gateway connection")
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Gateway address")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
                    TextField("http://127.0.0.1:8765", text: $endpointDraft)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityHint("Use the local simulator address or a trusted HTTPS server")
                    Text("Simulator default: http://127.0.0.1:8765. For another device or server, enter a trusted HTTPS address.")
                        .font(OpenNotesStyle.metadata(12))
                        .foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
                }
                .padding(.top, 2)

                Button {
                    saveAndCheckGateway()
                } label: {
                    Text("Save address and check")
                        .frame(maxWidth: .infinity, minHeight: 42)
                }
                .buttonStyle(OpenNotesQuietButtonStyle())
                .disabled(connectionCheckInProgress || !isAllowedEndpoint(endpointDraft))
                .accessibilityHint("Saves this address and tests whether the gateway is reachable")
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 12)

            SettingsDivider()
            HStack(spacing: 10) {
                Image(systemName: "calendar")
                    .foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Calendar")
                        .font(.system(size: 16, weight: .medium))
                    Text(store.calendarEnabled ? "Connected · \(store.agenda.count) calendar events" : "Not connected")
                        .font(OpenNotesStyle.metadata())
                        .foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
                }
                Spacer()
                Button {
                    Task { await connectOrRefreshCalendar() }
                } label: {
                    if calendarActionInProgress { ProgressView().controlSize(.small) }
                    else { Text(store.calendarEnabled ? "Refresh" : EKEventStore.authorizationStatus(for: .event) == .denied ? "Open Settings" : "Connect") }
                }
                .disabled(calendarActionInProgress)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(OpenNotesStyle.accentText(colorScheme))
                .accessibilityLabel(store.calendarEnabled ? "Refresh calendar" : "Connect calendar")
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 12)
        }
    }

    private var deviceFeaturesSection: some View {
        SettingsSection(title: "Features") {
            SettingsNavigationRow(icon: "bubble.left", title: "Chat & transcription", detail: "Dictation and speaker labels", destination: recordingPreferences)
            SettingsDivider()
            SettingsNavigationRow(icon: "keyboard", title: "Voice typing", detail: "Dictate into another app", destination: VoiceTypingSetupView())
            SettingsDivider()
            SettingsNavigationRow(icon: "phone.arrow.up.right", title: "Phone calls", detail: "Calling and recording consent", destination: CallsView())
            SettingsDivider()
            SettingsNavigationRow(icon: "applewatch", title: "Apple Watch recordings", detail: "Import recordings from your watch", destination: WatchCaptureInboxView { url, title, date in
                await store.importWatchRecording(audioURL: url, title: title, startedAt: date)
            })
        }
    }

    private var recordingPreferences: some View {
        Form {
            Section("Chat") {
                Toggle("Auto-send dictation", isOn: $autoSendDictation)
                Text("Send a dictated chat question when transcription ends.").font(.footnote).foregroundStyle(.secondary)
            }
            Section("Meeting transcription") {
                Toggle("Identify speakers", isOn: $identifySpeakers)
                Text("Use diarized transcription to label different speakers in new recordings. With this off, OpenNotes uses the default transcription model.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Chat & transcription")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var recoverySection: some View {
        SettingsSection(title: "Recently deleted") {
            if store.trashItems.isEmpty {
                SettingsEmptyRow(icon: "trash", title: "Nothing to restore", detail: "Notes you move to trash will appear here.")
            } else {
                ForEach(store.trashItems) { meeting in
                    SettingsActionRow(icon: "doc.text", title: meeting.title, detail: "Deleted note", action: { store.restore(meeting.id) }, trailing: "Restore")
                    if meeting.id != store.trashItems.last?.id { SettingsDivider() }
                }
            }
        }
    }

    private var helpSection: some View {
        SettingsSection(title: "Help") {
            SettingsLinkRow(icon: "questionmark.circle", title: "OpenAI Help Center", subtitle: "Help with OpenAI services", url: URL(string: "https://help.openai.com/")!)
            SettingsDivider()
            SettingsNavigationRow(icon: "stethoscope", title: "Support diagnostics", detail: "Choose whether to share limited troubleshooting data", destination: SupportDiagnosticsView())

            SettingsDivider()
            SettingsActionRow(icon: "gear", title: "iOS app settings", detail: "Notifications, microphone and calendar permissions", action: openSystemSettings)
        }
    }

    private var footer: some View {
        VStack(spacing: 6) {
            Text("OpenNotes")
                .font(OpenNotesStyle.editorial(20))
            Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"))")
                .font(OpenNotesStyle.metadata())
                .foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
        }
        .foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
        .frame(maxWidth: .infinity)
        .padding(.top, 4)
    }

    private var profileEditor: some View {
        NavigationStack {
            Form {
                Section("About you") {
                    TextField("Name", text: $profileName)
                        .textContentType(.name)
                    TextField("Contact email (optional)", text: $profileEmail)
                        .keyboardType(.emailAddress).textContentType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Picker("What best describes your work?", selection: $profileRole) {
                        ForEach(roles, id: \.self) { Text($0).tag($0) }
                    }
                    TextField("Job title", text: $profileJob)
                    TextField("Company", text: $profileCompany)
                    TextField("A little about your work", text: $profileDescription, axis: .vertical)
                        .lineLimit(3...6)
                }
                Section("Profile link") {
                    TextField("LinkedIn username or URL", text: $profileLinkedIn)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    if let url = normalizedProfileURL { Link(url.absoluteString, destination: url).font(.footnote) }
                }
                Section {
                    Text("Your contact email is local to this profile. OpenNotes sends your name, role and work details to your configured AI gateway when preparing a meeting summary.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Your profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { showingProfile = false }
                }
            }
        }
    }

    private var connectionSymbol: String {
        let status = store.gatewayStatus.lowercased()
        if status.hasPrefix("connected ·") || ["configured=true", "connected", "ready", "ok"].contains(status) { return "checkmark.circle.fill" }
        if !status.isEmpty && !status.contains("not been checked") { return "exclamationmark.triangle.fill" }
        return "circle.dashed"
    }

    private var connectionTint: Color {
        connectionSymbol == "checkmark.circle.fill" ? OpenNotesStyle.accent : OpenNotesStyle.secondaryText(colorScheme)
    }

    private var normalizedProfileURL: URL? {
        guard !profileLinkedIn.isEmpty else { return nil }
        let value = profileLinkedIn.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = value.contains("://") ? value : "https://www.linkedin.com/in/\(value)"
        guard let url = URL(string: candidate), url.scheme == "https", ["linkedin.com", "www.linkedin.com"].contains(url.host?.lowercased() ?? "") else { return nil }
        return url
    }

    private func isAllowedEndpoint(_ value: String) -> Bool {
        (try? CollaborationTransport.origin(value)) != nil
    }

    private func saveAndCheckGateway() {
        guard isAllowedEndpoint(endpointDraft) else { return }
        guard let address = try? CollaborationTransport.origin(endpointDraft) else { return }
        if address != (try? CollaborationTransport.origin(store.gatewayURL)), !store.isDeviceNotebook {
            store.notice = "Sign out and return to this device’s notebook before changing gateways."
            return
        }
        store.gatewayURL = address
        Task { await checkGateway() }
    }

    private func checkGateway() async {
        connectionCheckInProgress = true
        await store.checkConnection()
        connectionCheckInProgress = false
    }

    private func connectOrRefreshCalendar() async {
        let permission = EKEventStore.authorizationStatus(for: .event)
        if permission == .denied || permission == .restricted {
            openSystemSettings()
            return
        }
        calendarActionInProgress = true
        if store.calendarEnabled { await store.refreshCalendar() }
        else { await store.requestCalendar() }
        calendarActionInProgress = false
    }

    private func updateNotificationPreference(_ enabled: Bool) {
        guard enabled else { Task { await store.refreshCalendar() }; return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            DispatchQueue.main.async {
                if !granted {
                    meetingNotifications = false
                    showingNotificationHelp = true
                } else { Task { await store.refreshCalendar() } }
            }
        }
    }

    private func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        openURL(url)
    }
}

private struct SettingsSection<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    var subtitle: String? = nil
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title)
                .font(OpenNotesStyle.metadata(13))
                .foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
            if let subtitle {
                Text(subtitle)
                    .font(OpenNotesStyle.metadata())
                    .foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 2)
            }
            OpenNotesCard { content }
        }
    }
}

private struct SettingsDivider: View {
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        Rectangle().fill(OpenNotesStyle.separator).frame(height: 0.7).padding(.leading, 48)
    }
}

private struct SettingsActionRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let icon: String
    let title: String
    let detail: String
    let action: () -> Void
    var trailing: String? = nil

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 17))
                    .foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 16, weight: .medium)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
                    Text(detail).font(OpenNotesStyle.metadata(13)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme)).lineLimit(2)
                }
                Spacer(minLength: 8)
                if let trailing {
                    Text(trailing).font(.system(size: 14, weight: .semibold)).foregroundStyle(OpenNotesStyle.accentText(colorScheme))
                } else {
                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme).opacity(0.65))
                }
            }
            .contentShape(Rectangle())
            .padding(.horizontal, 15)
            .padding(.vertical, 13)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }
}

private struct SettingsToggleRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let icon: String
    let title: String
    let detail: String
    @Binding var isOn: Bool
    var action: ((Bool) -> Void)? = nil

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 17)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme)).frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 16, weight: .medium)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
                Text(detail).font(OpenNotesStyle.metadata(13)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme)).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .tint(OpenNotesStyle.accent)
                .onChange(of: isOn) { _, value in action?(value) }
                .accessibilityLabel(title)
        }
        .padding(.horizontal, 15).padding(.vertical, 13)
    }
}

private struct SettingsEmptyRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let icon: String
    let title: String
    let detail: String
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 19)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(OpenNotesStyle.sectionTitle()).foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
                Text(detail).font(OpenNotesStyle.metadata()).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SettingsLinkRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let icon: String
    let title: String
    let subtitle: String
    let url: URL

    var body: some View {
        Link(destination: url) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 17)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme)).frame(width: 24)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 16, weight: .medium)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
                    Text(subtitle).font(OpenNotesStyle.metadata()).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
                }
                Spacer()
                Image(systemName: "arrow.up.right").font(.system(size: 12)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
            }
            .padding(.horizontal, 15).padding(.vertical, 13)
            .contentShape(Rectangle())
        }
    }
}

private struct SettingsNavigationRow<Destination: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let icon: String
    let title: String
    let detail: String
    let destination: Destination

    var body: some View {
        NavigationLink(destination: destination) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 17)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme)).frame(width: 24)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 16, weight: .medium)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
                    Text(detail).font(OpenNotesStyle.metadata()).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme)).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme).opacity(0.65))
            }
            .contentShape(Rectangle()).padding(.horizontal, 15).padding(.vertical, 13)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }
}

import SwiftUI

/// Local recovery tools and an explicitly opted-in, redacted diagnostics export.
struct SupportDiagnosticsView: View {
    var focus: DeviceShortcutRouter.Target? = nil
    @EnvironmentObject private var store: NotesStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var includeDiagnostics = false
    @State private var restoreBackup = false
    @State private var restoreMessage: String?
    @State private var retrying: Set<UUID> = []
    @State private var steps = ""
    @State private var expected = ""
    @State private var actual = ""
    @State private var tried = ""

    private var failedMeetings: [Meeting] {
        store.meetings.filter { $0.status == .failed || !($0.failure ?? "").isEmpty }
            .sorted { $0.createdAt > $1.createdAt }
    }

    private var diagnostics: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "Unknown"
        let statuses = Dictionary(grouping: store.meetings, by: \.status).mapValues(\.count)
        let statusLines = MeetingStatus.allCases.map { "\($0.rawValue): \(statuses[$0, default: 0])" }.joined(separator: "\n")
        return "OpenNotes diagnostics\nApp version: \(version) (\(build))\nSaved note count: \(store.meetings.count)\n\(statusLines)\nFailed or interrupted notes: \(failedMeetings.count)\nAI gateway check: \(redactedStatus(store.gatewayStatus))\nCalendar connected: \(store.calendarEnabled ? "yes" : "no")\n\nThis report excludes note titles, transcripts, summaries, attendees, audio, account details, and gateway addresses. Review it before sharing."
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if focus == .report { diagnosticsCard; failedUploads }
                else { failedUploads; diagnosticsCard }
                if store.hasRecoveryBackup {
                    OpenNotesCard {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Notebook backup").font(OpenNotesStyle.sectionTitle())
                            Text("Restore this device’s last readable notebook if the current copy is damaged.").font(.footnote).foregroundStyle(.secondary)
                            Button("Restore from backup…") { restoreBackup = true }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
                    }
                }
                if let restoreMessage { Text(restoreMessage).font(.footnote) }
                if let notice = store.notice, !notice.isEmpty {
                    OpenNotesCard {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                            Text(notice).font(OpenNotesStyle.metadata()).foregroundStyle(OpenNotesStyle.primaryText(colorScheme)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }.padding(15)
                    }
                }

            }.padding(20).frame(maxWidth: 640).frame(maxWidth: .infinity, alignment: .top)
        }
        .background(OpenNotesStyle.canvas(colorScheme).ignoresSafeArea())
        .navigationTitle("Help & recovery")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Restore an older notebook?", isPresented: $restoreBackup, titleVisibility: .visible) {
            Button("Restore last readable copy", role: .destructive) {
                do { let count = try store.recoverFromBackup(); restoreMessage = "Restored a notebook with \(count) notes." }
                catch { restoreMessage = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This replaces the current local notebook with the backup. Recent changes may be absent. OpenNotes preserves the previous file on this device.")
        }
    }

    private var failedUploads: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("FAILED OR INTERRUPTED NOTES").font(.system(size: 12, weight: .semibold)).tracking(0.8).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
            if failedMeetings.isEmpty {
                OpenNotesCard {
                    HStack(spacing: 11) {
                        Image(systemName: "checkmark.circle").foregroundStyle(OpenNotesStyle.accentText(colorScheme))
                        VStack(alignment: .leading, spacing: 3) {
                            Text("No failed uploads").font(OpenNotesStyle.sectionTitle()).foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
                            Text("Notes that need attention will appear here.").font(OpenNotesStyle.metadata()).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(15)
                }
            } else {
                ForEach(failedMeetings) { meeting in
                    OpenNotesCard {
                        VStack(alignment: .leading, spacing: 11) {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(meeting.displayTitle).font(OpenNotesStyle.sectionTitle()).foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
                                    Text(meeting.createdAt.formatted(date: .abbreviated, time: .shortened)).font(OpenNotesStyle.metadata(12)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
                                }
                                Spacer()
                                Button {
                                    retrying.insert(meeting.id)
                                    Task { await store.retry(meeting.id); retrying.remove(meeting.id) }
                                } label: {
                                    if retrying.contains(meeting.id) { ProgressView().controlSize(.small) }
                                    else { Label("Retry", systemImage: "arrow.clockwise") }
                                }
                                .font(.system(size: 13, weight: .semibold)).foregroundStyle(OpenNotesStyle.accentText(colorScheme))
                                .disabled(retrying.contains(meeting.id))
                                .accessibilityHint("Retries transcription and processing for this saved note")
                            }
                            if let failure = meeting.failure, !failure.isEmpty {
                                Text(failure).font(OpenNotesStyle.metadata(13)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            }
                            Text("\(meeting.audioFiles.count) audio file\(meeting.audioFiles.count == 1 ? "" : "s") saved on this device")
                                .font(OpenNotesStyle.metadata(12)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(15)
                    }
                }
            }
        }
    }

    private var report: String {
        let sections = [("Steps", steps), ("Expected", expected), ("Actual", actual), ("Tried", tried)]
            .filter { !$0.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { "\($0.0)\n\($0.1)" }
        return (["OpenNotes problem report"] + sections + (includeDiagnostics ? [diagnostics] : [])).joined(separator: "\n\n")
    }

    private var diagnosticsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Report a problem").font(OpenNotesStyle.editorial(25))
            OpenNotesCard {
                VStack(alignment: .leading, spacing: 15) {
                    reportField("Steps to reproduce", $steps)
                    reportField("Expected behavior", $expected)
                    reportField("What happened", $actual)
                    reportField("What you tried", $tried)
                    Toggle("Include redacted diagnostics", isOn: $includeDiagnostics)
                    if includeDiagnostics {
                        Text(diagnostics).font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    ShareLink(item: report) {
                        Label("Share report…", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(OpenNotesPrimaryButtonStyle())
                    .disabled(!includeDiagnostics && [steps, expected, actual, tried].allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
                }.padding(16)
            }
        }
    }

    private func reportField(_ label: String, _ text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.subheadline.weight(.medium))
            TextField(label, text: text, axis: .vertical).labelsHidden().lineLimit(1...5)
                .padding(10).background(OpenNotesStyle.raisedSurface(colorScheme), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func redactedStatus(_ status: String) -> String {
        let value = status.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "not checked" }
        let normalized = value.lowercased()
        if normalized.contains("not been checked") { return "not checked" }
        if normalized.hasPrefix("connected ·") || ["configured=true", "ok", "ready", "connected"].contains(normalized) { return "connected" }
        return "unavailable or needs configuration"
    }
}

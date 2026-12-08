import SwiftUI

/// Statistics and excerpt cards are local. A personalized highlight uses only
/// selected titles and summary excerpts after a separate confirmation.
struct YearReviewView: View {
    @EnvironmentObject private var store: NotesStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedYear = Calendar.current.component(.year, from: .now)
    @State private var selectedIDs: Set<UUID> = []
    @State private var confirmHighlight = false
    @State private var generating = false
    @State private var personalized: String?
    @State private var requestError: String?
    @State private var generationID: UUID?
    private var chosen: [Meeting] { meetings.filter { selectedIDs.contains($0.id) } }

    private var availableYears: [Int] {
        let years = Set(store.meetings.filter { $0.status == .ready }.map { Calendar.current.component(.year, from: $0.createdAt) })
        return years.sorted(by: >)
    }

    private var meetings: [Meeting] {
        store.meetings.filter {
            $0.status == .ready && Calendar.current.component(.year, from: $0.createdAt) == selectedYear
        }.sorted { $0.createdAt < $1.createdAt }
    }

    private var words: Int { meetings.reduce(0) { $0 + $1.turns.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count } } }
    private var minutes: Int { Int(meetings.reduce(0) { $0 + max(0, $1.duration) } / 60) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if availableYears.isEmpty {
                    OpenNotesCard { emptyState }
                } else {
                    yearPicker
                    stats
                    VStack(alignment: .leading, spacing: 10) {
                        Text("YOUR HIGHLIGHTS").font(.system(size: 12, weight: .semibold)).tracking(0.8).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
                        Text("Choose notes to make a private set of shareable cards. Excerpts come directly from your summaries, notes, or transcript.")
                            .font(OpenNotesStyle.metadata()).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
                        ForEach(meetings) { meeting in highlightCard(meeting) }
                    }
                    if !selectedIDs.isEmpty {
                        ShareLink(item: meetings.filter { selectedIDs.contains($0.id) }.map { cardText($0, excerpt: highlight(for: $0)) }.joined(separator: "\n\n——\n\n")) {
                            Label("Share \(selectedIDs.count) selected highlight\(selectedIDs.count == 1 ? "" : "s")", systemImage: "square.and.arrow.up")
                        }.buttonStyle(OpenNotesPrimaryButtonStyle())
                        if !chosen.allSatisfy({ $0.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                            Button(generating ? "Preparing highlight…" : "Make a highlight with Luna") { confirmHighlight = true }
                                .buttonStyle(.bordered).disabled(generating || chosen.count > 40)
                            Text(chosen.count > 40 ? "Choose up to 40 notes for a personalized highlight." : "Luna uses the titles and summary excerpts you select.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        if let requestError { Text(requestError).font(.footnote).foregroundStyle(.secondary) }
                        if let personalized {
                            OpenNotesCard {
                                VStack(alignment: .leading, spacing: 14) {
                                    Text("Your highlight").font(OpenNotesStyle.editorial(25))
                                    NoteMarkdown(text: personalized)
                                    ShareLink(item: personalized) { Label("Share highlight", systemImage: "square.and.arrow.up") }
                                }.padding(16)
                            }
                        }
                    }
                }
            }
            .padding(20).frame(maxWidth: 640).frame(maxWidth: .infinity, alignment: .top)
        }
        .background(OpenNotesStyle.canvas(colorScheme).ignoresSafeArea())
        .navigationTitle("Year in review")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: availableYears, initial: true) { _, years in
            if !years.contains(selectedYear), let first = years.first { selectedYear = first }
        }
        .onChange(of: selectedYear) { _, _ in selectedIDs.removeAll() }
        .onChange(of: selectedIDs) { _, _ in generationID = nil; generating = false; personalized = nil; requestError = nil }
        .confirmationDialog("Send selected summaries to Luna?", isPresented: $confirmHighlight, titleVisibility: .visible) {
            Button("Generate highlight") { Task { await generateHighlight() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your gateway will receive the titles and up to 1,200 characters of summary from each selected note. The highlight is private until you choose Share.")
        }
    }

    private func generateHighlight() async {
        guard !generating, (1...40).contains(chosen.count) else { return }
        let request = UUID()
        generating = true; generationID = request; requestError = nil
        let rows = chosen.map { ["title": String($0.displayTitle.prefix(300)), "summary": String($0.summary.prefix(1200))] }
        do {
            let result = try await PersonalizedText.request(base: store.gatewayURL, route: "/v1/review", values: ["year": selectedYear, "meetings": rows])
            if generationID == request { personalized = result }
        } catch { if generationID == request { requestError = error.localizedDescription } }
        if generationID == request { generating = false }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Your review will appear here", systemImage: "sparkles").font(OpenNotesStyle.sectionTitle())
            Text("Complete a meeting note to start a private year in review.").font(OpenNotesStyle.metadata()).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
        }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
    }

    private var yearPicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("A year of conversations").font(OpenNotesStyle.editorial(30)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
            Picker("Review year", selection: $selectedYear) {
                ForEach(availableYears, id: \.self) { Text(String($0)).tag($0) }
            }.pickerStyle(.menu).tint(OpenNotesStyle.accent)
        }
    }

    private var stats: some View {
        HStack(spacing: 10) {
            stat("\(meetings.count)", label: "completed notes", icon: "doc.text")
            stat("\(minutes)", label: "recorded minutes", icon: "clock")
            stat("\(words)", label: "transcript words", icon: "text.alignleft")
        }
    }

    private func stat(_ value: String, label: String, icon: String) -> some View {
        OpenNotesCard {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: icon).foregroundStyle(OpenNotesStyle.accentText(colorScheme))
                Text(value).font(OpenNotesStyle.editorial(24)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme)).minimumScaleFactor(0.7).lineLimit(1)
                Text(label).font(OpenNotesStyle.metadata(11)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme)).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, minHeight: 94, alignment: .leading).padding(12)
        }
    }

    private func highlightCard(_ meeting: Meeting) -> some View {
        let excerpt = highlight(for: meeting)
        let selected = selectedIDs.contains(meeting.id)
        return OpenNotesCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(meeting.displayTitle).font(OpenNotesStyle.sectionTitle()).foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
                        Text(meeting.createdAt.formatted(date: .abbreviated, time: .omitted)).font(OpenNotesStyle.metadata(12)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
                    }
                    Spacer()
                    Button {
                        if selected { selectedIDs.remove(meeting.id) } else { selectedIDs.insert(meeting.id) }
                    } label: { Label(selected ? "Selected" : "Select", systemImage: selected ? "checkmark.circle.fill" : "circle") }
                        .font(.system(size: 13, weight: .medium)).foregroundStyle(OpenNotesStyle.accentText(colorScheme))
                        .accessibilityLabel(selected ? "Remove \(meeting.displayTitle) from highlights" : "Add \(meeting.displayTitle) to highlights")
                }
                Text(excerpt).font(.system(size: 15, design: .serif)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme)).lineLimit(5).fixedSize(horizontal: false, vertical: true)
                ShareLink(item: cardText(meeting, excerpt: excerpt)) { Label("Share card", systemImage: "square.and.arrow.up") }
                    .font(.system(size: 14, weight: .semibold)).foregroundStyle(OpenNotesStyle.accentText(colorScheme))
                    .accessibilityHint("Opens the system share sheet for this note excerpt")
            }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
        }
    }

    private func highlight(for meeting: Meeting) -> String {
        let source = [meeting.summary, meeting.privateNotes, meeting.turns.map(\.text).joined(separator: " ")]
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? "No summary or transcript excerpt was saved for this note."
        let cleaned = source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return cleaned.count > 260 ? String(cleaned.prefix(257)) + "…" : cleaned
    }

    private func cardText(_ meeting: Meeting, excerpt: String) -> String {
        "\(meeting.displayTitle) · \(meeting.createdAt.formatted(date: .abbreviated, time: .omitted))\n\n\(excerpt)\n\nFrom my private OpenNotes year in review."
    }
}

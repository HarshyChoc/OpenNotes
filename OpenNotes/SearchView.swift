import SwiftUI

struct SearchView: View {
    @EnvironmentObject private var store: NotesStore
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var focused: Bool

    @Environment(\.colorScheme) private var colorScheme
    private var canvas: Color { OpenNotesStyle.canvas(colorScheme) }
    private let lime = Color(red: 0.706, green: 0.749, blue: 0.341)

    private var results: [SearchMatch] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        return store.meetings.compactMap { meeting in
            let fields = [(meeting.displayTitle, "Title"), (meeting.attendees.joined(separator: ", "), "People"), (meeting.privateNotes, "My notes")]
            func matches(_ value: String) -> Bool {
                value.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
            if let hit = fields.first(where: { matches($0.0) }) {
                return SearchMatch(meeting: meeting, excerpt: makeExcerpt(hit.0, query: needle), section: hit.1)
            }
            if let turn = meeting.turns.first(where: { matches($0.text) || matches($0.speaker) }) {
                return SearchMatch(meeting: meeting, excerpt: makeExcerpt("\(turn.speaker): \(turn.text)", query: needle), section: "Transcript", turnID: turn.id)
            }
            if matches(meeting.summary) {
                return SearchMatch(meeting: meeting, excerpt: makeExcerpt(meeting.summary, query: needle), section: "Summary")
            }
            return nil
        }.sorted { $0.meeting.createdAt > $1.meeting.createdAt }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            canvas.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 0) {
                header
                if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    landing
                } else if results.isEmpty {
                    ContentUnavailableView {
                        Text("No results").font(.system(size: 29, weight: .regular, design: .serif))
                    } description: {
                        Text("No meetings found for “\(query)”")
                    }.accessibilityIdentifier("search.empty").foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.75))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    resultList
                }
            }
            searchField
        }
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { focused = true } }
    }

    private var header: some View {
        HStack {
            Button { dismiss() } label: { Image(systemName: "chevron.left").font(.system(size: 16, weight: .semibold)).frame(width: 40, height: 40).background(OpenNotesStyle.primaryText(colorScheme).opacity(0.08), in: Circle()) }
                .accessibilityLabel("Back")
            Spacer()
            Text("Search").font(.system(size: 16, weight: .semibold)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.8))
            Spacer()
            Button { query = ""; focused = true } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.4)).frame(width: 40, height: 40) }
                .opacity(query.isEmpty ? 0 : 1).accessibilityLabel("Clear search")
        }.padding(.horizontal, 17).padding(.top, 8)
    }

    private var landing: some View {
        VStack(spacing: 14) {
            Image(systemName: "magnifyingglass").font(.system(size: 37, weight: .light)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.63))
            Text("Search your notes").font(.system(size: 31, weight: .regular, design: .serif)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
            Text("Search by title, notes, transcript, or people").font(.system(size: 15)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.55))

        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var resultList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 13) {
                Text("Previous meetings").font(.system(size: 19, weight: .semibold, design: .serif)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.84))
                    .padding(.top, 21).padding(.bottom, 3)
                ForEach(results) { result in
                    NavigationLink {
                        if [.draft, .paused, .recording].contains(result.meeting.status) {
                            CaptureView(id: result.meeting.id)
                        } else {
                            MeetingView(id: result.meeting.id, turnID: result.turnID, initiallyPrivate: result.section == "My notes", citedQuote: query.trimmingCharacters(in: .whitespacesAndNewlines))
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 7) {
                                highlight(result.meeting.displayTitle, query: query)
                                    .font(.system(size: 16, weight: .medium)).lineLimit(2)
                                Spacer(minLength: 2)
                                Text(result.section.uppercased()).font(.system(size: 9, weight: .bold)).tracking(0.8).foregroundStyle(OpenNotesStyle.accentText(colorScheme))
                            }
                            highlight(result.excerpt, query: query).font(.system(size: 13)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.57)).lineLimit(2)
                            Text(result.meeting.createdAt.formatted(date: .abbreviated, time: .shortened))
                                .font(.system(size: 11)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.4))
                        }
                        .foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.9))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Rectangle().fill(OpenNotesStyle.primaryText(colorScheme).opacity(0.1)).frame(height: 1)
                }
            }.padding(.horizontal, 22).padding(.bottom, 95)
        }
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.48))
            TextField("Search meetings", text: $query)
                .font(.system(size: 16)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme)).tint(OpenNotesStyle.accentText(colorScheme))
                .focused($focused).submitLabel(.search).onSubmit { focused = false }
                .accessibilityLabel("Search by title, notes, transcript, or people")
                .accessibilityIdentifier("search.query")
            if !query.isEmpty {
                Button { query = ""; focused = true } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.45)) }
                    .accessibilityLabel("Clear search query")
            }
            Button { focused.toggle() } label: { Image(systemName: focused ? "keyboard.chevron.compact.down" : "keyboard").frame(width: 32, height: 40) }.accessibilityLabel(focused ? "Hide keyboard" : "Show keyboard")
        }
        .padding(.horizontal, 16).frame(height: 52).background(OpenNotesStyle.primaryText(colorScheme).opacity(0.1), in: Capsule())
        .padding(.horizontal, 16).padding(.bottom, 8)
        .background(LinearGradient(colors: [canvas.opacity(0), canvas.opacity(0.95), canvas], startPoint: .top, endPoint: .bottom).ignoresSafeArea())
    }

    private func makeExcerpt(_ text: String, query: String) -> String {
        guard let range = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) else { return String(text.prefix(140)) }
        let lower = text.index(range.lowerBound, offsetBy: -min(45, text.distance(from: text.startIndex, to: range.lowerBound)))
        let upper = text.index(range.upperBound, offsetBy: min(90, text.distance(from: range.upperBound, to: text.endIndex)))
        let prefix = lower > text.startIndex ? "…" : ""
        let suffix = upper < text.endIndex ? "…" : ""
        return prefix + String(text[lower..<upper]) + suffix
    }

    private func highlight(_ text: String, query: String) -> Text {
        guard !query.isEmpty, let range = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) else { return Text(text) }
        return Text(String(text[..<range.lowerBound])) + Text(String(text[range])).bold().foregroundColor(OpenNotesStyle.accentText(colorScheme)) + Text(String(text[range.upperBound...]))
    }
}

private struct SearchMatch: Identifiable {
    var id: UUID { meeting.id }
    let meeting: Meeting
    let excerpt: String
    let section: String
    var turnID: UUID? = nil
}


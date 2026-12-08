import SwiftUI
import AppKit

func macTurnTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return "––:––" }
    let total = Int(seconds)
    if total >= 3600 { return String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60) }
    return String(format: "%02d:%02d", total / 60, total % 60)
}

func macTranscriptText(_ meeting: Meeting) -> String {
    meeting.turns.map { turn in
        let prefix = turn.start.map { "[\(macTurnTime($0))] " } ?? ""
        return "\(prefix)\(turn.speaker): \(turn.text)"
    }.joined(separator: "\n\n")
}

@MainActor func macCopyMeetingText(_ value: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
}

struct MacTranscriptPane: View {
    let meeting: Meeting
    let citation: Citation?
    var close: () -> Void
    var importTranscript: () -> Void
    var mayImport: Bool

    @State private var query = ""
    @State private var selected: UUID?
    @State private var copied = false
    @FocusState private var finding: Bool

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var matches: [UUID] {
        guard !term.isEmpty else { return [] }
        return meeting.turns.compactMap { turn in
            turn.text.localizedStandardContains(term) || turn.speaker.localizedStandardContains(term) ? turn.id : nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Text("Transcript").font(.system(size: 16, weight: .semibold))
                Spacer()
                Button {
                    macCopyMeetingText(macTranscriptText(meeting))
                    copied = true
                } label: {
                    Label(copied ? "Copied" : "Copy all", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .disabled(meeting.turns.isEmpty)
                .accessibilityIdentifier("transcript.copy")
                .task(id: copied) {
                    guard copied else { return }
                    try? await Task.sleep(for: .seconds(2))
                    copied = false
                }
                Button("Close transcript", systemImage: "xmark", action: close)
                    .labelStyle(.iconOnly).help("Close transcript")
            }
            .buttonStyle(.plain).padding(.bottom, 16)
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Find in transcript", text: $query).textFieldStyle(.plain)
                    .focused($finding).onSubmit { step(1) }.accessibilityIdentifier("transcript.find")
                if !query.isEmpty {
                    let results = matches
                    Text("\(results.firstIndex(where: { $0 == selected }).map { $0 + 1 } ?? 0)/\(results.count)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Button("Clear", systemImage: "xmark.circle.fill") { query = "" }
                        .foregroundStyle(.secondary)
                }
                Button("Previous match", systemImage: "chevron.up") { step(-1) }
                    .keyboardShortcut("g", modifiers: [.command, .shift]).disabled(matches.isEmpty)
                Button("Next match", systemImage: "chevron.down") { step(1) }
                    .keyboardShortcut("g").disabled(matches.isEmpty)
            }
            .buttonStyle(.plain).labelStyle(.iconOnly).padding(9)
            .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
            .padding(.bottom, 10)
            if meeting.turns.isEmpty {
                ContentUnavailableView {
                    Label("No transcript yet", systemImage: "waveform")
                } description: {
                    Text("End a recording to transcribe it, or import an existing transcript.")
                } actions: {
                    if mayImport { Button("Import transcript…", action: importTranscript) }
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 5) {
                            ForEach(meeting.turns) { turn in
                                row(turn).id(turn.id)
                            }
                        }.padding(.vertical, 6)
                    }
                    .onChange(of: query) { _, _ in selected = matches.first }
                    .onChange(of: selected) { _, id in
                        if let id { proxy.scrollTo(id, anchor: .center) }
                    }
                    .task(id: citation) {
                        guard let citation, citation.noteID == meeting.id else { return }
                        query = ""
                        await Task.yield()
                        selected = citation.turnID ?? meeting.turns.first(where: {
                            !citation.quote.isEmpty && $0.text.localizedStandardContains(citation.quote)
                        })?.id
                        if let selected { proxy.scrollTo(selected, anchor: .center) }
                    }
                }
            }
        }
        .padding(.horizontal, 16).padding(.top, 18).padding(.bottom, 8)
        .background(.black.opacity(0.1))
        .onExitCommand { if query.isEmpty { close() } else { query = "" } }
        .background {
            Button("Find in transcript") { finding = true }.keyboardShortcut("f").hidden()
        }
    }

    private func row(_ turn: TranscriptTurn) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(turn.speaker).fontWeight(.medium)
                Spacer()
                if let date = turn.start { Text(macTurnTime(date)).monospacedDigit() }
            }.font(.caption).foregroundStyle(.secondary)
            Text(highlighted(turn)).font(.system(size: 14)).lineSpacing(3).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
        .background(.primary.opacity(selected == turn.id ? 0.09 : 0), in: RoundedRectangle(cornerRadius: 9))
        .contextMenu {
            Button("Copy passage") { macCopyMeetingText(turn.text) }
            Button("Copy with speaker") { macCopyMeetingText("\(turn.speaker): \(turn.text)") }
        }
    }

    private func highlighted(_ turn: TranscriptTurn) -> AttributedString {
        let phrase = term.isEmpty && selected == turn.id ? citation?.quote ?? "" : term
        var value = AttributedString(turn.text)
        guard !phrase.isEmpty else { return value }
        var start = value.startIndex
        while start < value.endIndex, let range = value[start...].range(of: phrase, options: [.caseInsensitive, .diacriticInsensitive]), range.upperBound > start {
            value[range].backgroundColor = .yellow.opacity(0.28)
            start = range.upperBound
        }
        return value
    }

    private func step(_ offset: Int) {
        let results = matches
        guard !results.isEmpty else { return }
        let index = results.firstIndex(where: { $0 == selected }) ?? (offset > 0 ? -1 : 0)
        selected = results[(index + offset + results.count) % results.count]
    }
}

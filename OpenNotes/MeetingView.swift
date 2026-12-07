import SwiftUI
import UIKit

struct MeetingView: View {
    @EnvironmentObject private var store: NotesStore
    @Environment(\.dismiss) private var dismiss
    let id: UUID
    var turnID: UUID? = nil
    var initiallyPrivate = false
    var citedQuote: String? = nil

    @State private var showPrivateNotes = false
    @State private var edit: MeetingSummaryDraft?
    @State private var editingTitle: Meeting?
    @State private var showTranscript = false
    @State private var showShare = false
    @State private var copied = false
    @State private var showingAttendees = false
    @State private var showingFiler = false

    @Environment(\.colorScheme) private var colorScheme
    private var canvas: Color { OpenNotesStyle.canvas(colorScheme) }
    private var lime: Color { OpenNotesStyle.accent }
    private var meeting: Meeting? { store.meeting(id) }

    var body: some View {
        ZStack(alignment: .bottom) {
            canvas.ignoresSafeArea()
            if let meeting {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            heading(meeting)
                            if meeting.status == .transcribing || meeting.status == .summarizing {
                                HStack { ProgressView(); Text(meeting.status == .transcribing ? "Uploading recording…" : "Generating notes…") }
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }

                            HStack(spacing: 7) {
                                Button { showPrivateNotes.toggle() } label: {
                                    Text(showPrivateNotes ? "Go back to AI summary" : "Show my notes")
                                        .font(.system(size: 13, weight: .medium)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.86))
                                        .padding(.horizontal, 13).padding(.vertical, 9).background(OpenNotesStyle.primaryText(colorScheme).opacity(0.08), in: Capsule())
                                }
                                .accessibilityIdentifier("note.privateNotes")
                                Button { showTranscript = true } label: {
                                    Label("Transcript", systemImage: "text.alignleft").font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.72)).padding(.horizontal, 13).padding(.vertical, 9).background(OpenNotesStyle.primaryText(colorScheme).opacity(0.06), in: Capsule())
                                }
                                .accessibilityIdentifier("note.transcript")
                                Button { beginSummaryEdit() } label: {
                                    Image(systemName: "pencil").font(.system(size: 13)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.65))
                                        .frame(width: 34, height: 34).background(OpenNotesStyle.primaryText(colorScheme).opacity(0.06), in: Circle())
                                }.accessibilityLabel("Edit summary").accessibilityIdentifier("note.editSummary")
                            }
                            if showPrivateNotes {
                                Text(meeting.privateNotes.isEmpty ? "No personal notes yet." : meeting.privateNotes)
                                    .font(.system(size: 18, weight: .regular, design: .serif)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.82))
                                    .textSelection(.enabled).accessibilityIdentifier("note.privateNotes.body")
                            } else {
                                NoteMarkdown(text: meeting.summary.isEmpty ? "_No summary has been generated yet._" : meeting.summary)
                                    .accessibilityIdentifier("note.summary")
                            }
                            if !meeting.photos.isEmpty {
                                ScrollView(.horizontal) { HStack {
                                    ForEach(Array(meeting.photos.enumerated()), id: \.offset) { index, data in
                                        if let image = UIImage(data: data) { Image(uiImage: image).resizable().scaledToFill().frame(width: 120, height: 90).clipShape(RoundedRectangle(cornerRadius: 12)).accessibilityLabel("Attached photo \(index + 1)") }
                                    }
                                } }
                            }
                            if let failure = meeting.failure, !failure.isEmpty {
                                HStack(alignment: .top, spacing: 10) {
                                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text("Note processing needs attention").font(.system(size: 14, weight: .semibold)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
                                        Text(failure).font(.system(size: 13)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.64))
                                        NavigationLink("Add recording or import audio") { CaptureView(id: id) }
                                        Button { Task { await store.retry(id) } } label: { Label("Retry", systemImage: "arrow.clockwise") }
                                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(OpenNotesStyle.accentText(colorScheme)).padding(.top, 3)
                                    }
                                }.padding(14).frame(maxWidth: .infinity, alignment: .leading).background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 14))
                            }
                            Color.clear.frame(height: 75).id("bottom")
                        }
                        .padding(.horizontal, 24).padding(.top, 18).padding(.bottom, 25)
                    }
                    .onChange(of: turnID) { _, value in if value != nil { withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } } }
                }
            } else {
                ContentUnavailableView("Note unavailable", systemImage: "doc.questionmark", description: Text("This note may have been removed."))
                    .foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
            }
            chatButton
        }
        .toolbar(.hidden, for: .navigationBar)
        .safeAreaInset(edge: .top, spacing: 0) { toolbar }
        .sheet(isPresented: $showTranscript) { if let meeting { TranscriptSheet(meeting: meeting, turnID: turnID, quote: citedQuote) } }
        .sheet(isPresented: $showingAttendees) { MeetingAttendeesView(meetingID: id) }
        .sheet(isPresented: $showShare) { MeetingSharingView(meetingID: id) }
        .sheet(item: $editingTitle) { MeetingTitleEditor(original: $0) }
        .fullScreenCover(item: $edit) { request in
            MeetingSummaryEditor(request: request) {
                showPrivateNotes = meeting?.prefersWrittenNotes ?? false
            }
        }
        .sheet(isPresented: $showingFiler) { FileMeetingView(meetingID: id) }
        .alert("Copied", isPresented: $copied) { Button("OK", role: .cancel) { } } message: { Text("Meeting notes copied to clipboard.") }
        .task(id: id) {
            showPrivateNotes = initiallyPrivate || meeting?.prefersWrittenNotes == true
            if turnID != nil { showTranscript = true }
        }
    }

    private var toolbar: some View {
        HStack {
            Button { dismiss() } label: { Image(systemName: "chevron.left").font(.system(size: 16, weight: .semibold)).frame(width: 40, height: 40).background(OpenNotesStyle.primaryText(colorScheme).opacity(0.08), in: Circle()) }
                .accessibilityLabel("Back")
            Spacer()
            Button { showShare = true } label: { Image(systemName: "square.and.arrow.up").font(.system(size: 16)).frame(width: 40, height: 40) }
                .accessibilityLabel("Share notes")
            Menu {
                Button("Edit title", systemImage: "pencil") { editingTitle = meeting }
                Button("Edit notes", systemImage: "text.cursor") { beginSummaryEdit() }
                Button("View transcript", systemImage: "text.alignleft") { showTranscript = true }
                Button(showPrivateNotes ? "Go back to AI summary" : "Show my notes", systemImage: "note.text") { showPrivateNotes.toggle() }
                Button("Copy notes", systemImage: "doc.on.doc") { UIPasteboard.general.string = meeting?.summary; copied = true }
                Button("Add to folder", systemImage: "folder.badge.plus") { showingFiler = true }
                Button("Move to trash", systemImage: "trash", role: .destructive) { store.trash(id); dismiss() }
            } label: { Image(systemName: "ellipsis").font(.system(size: 18, weight: .medium)).frame(width: 40, height: 40) }
                .accessibilityLabel("More note actions")
        }
        .foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
        .padding(.horizontal, 17).padding(.top, 4).padding(.bottom, 8)
        .background(canvas)
    }

    @ViewBuilder private func heading(_ meeting: Meeting) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(meeting.displayTitle).font(.system(size: 34, weight: .regular, design: .serif)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
                .fixedSize(horizontal: false, vertical: true)
            Button { showingAttendees = true } label: { HStack(spacing: 7) {
                Text(meeting.createdAt.formatted(date: .abbreviated, time: .shortened))
                if !meeting.attendees.isEmpty { Text("·  \(meeting.attendees.count) attendees") }
            }.font(.system(size: 13)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.65)) }.accessibilityLabel("Meeting date and attendees")
            Button { showingFiler = true } label: { HStack(spacing: 8) {
                Image(systemName: "folder").font(.system(size: 12))
                Text(folderNames(for: meeting)).font(.system(size: 12, weight: .medium))
            }.foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.69)).padding(.horizontal, 12).padding(.vertical, 8).background(OpenNotesStyle.primaryText(colorScheme).opacity(0.07), in: Capsule()) }
                .accessibilityLabel("Add to folder")
        }
    }

    private var chatButton: some View {
        HStack {
            NavigationLink { ChatView(scope: .meeting(id)) } label: {
                Label("Ask about this meeting", systemImage: "sparkle")
                    .font(.system(size: 14, weight: .medium)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
                    .padding(.horizontal, 18).padding(.vertical, 13).background(OpenNotesStyle.primaryText(colorScheme).opacity(0.12), in: Capsule())
            }.accessibilityIdentifier("note.search")
            Spacer()
        }.padding(.horizontal, 22).padding(.bottom, 8)
        .background(LinearGradient(colors: [canvas.opacity(0), canvas.opacity(0.96), canvas], startPoint: .top, endPoint: .bottom).ignoresSafeArea())
    }

    private func folderNames(for meeting: Meeting) -> String {
        let names = store.folders.filter { meeting.folderIDs.contains($0.id) }.map(\.name)
        return names.isEmpty ? "Add to folder" : names.joined(separator: ", ")
    }

    private func beginSummaryEdit() {
        guard let meeting else { return }
        edit = MeetingSummaryDraft(id: meeting.id, base: meeting.summary)
    }
}

private extension Meeting {
    var prefersWrittenNotes: Bool {
        summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !privateNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

private struct MeetingSummaryDraft: Identifiable {
    let id: UUID
    let base: String

    enum Decision: Equatable { case unchanged, write, review(String), unavailable }
    func decision(draft: String, current: String?, reviewed: String?) -> Decision {
        guard let current else { return .unavailable }
        if draft == base || draft == current { return .unchanged }
        // A second update while comparing versions needs its own review.
        guard current == (reviewed ?? base) else { return .review(current) }
        return .write
    }
}

private struct MeetingSummaryEditor: View {
    @EnvironmentObject private var store: NotesStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    let request: MeetingSummaryDraft
    let saved: () -> Void
    @State private var draft: String
    @State private var reviewed: String?
    @State private var issue: String?

    init(request: MeetingSummaryDraft, saved: @escaping () -> Void) {
        self.request = request
        self.saved = saved
        _draft = State(initialValue: request.base)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                if let reviewed {
                    Text("The summary changed while you were editing.").font(.headline)
                    Text("Saved version").font(.subheadline.bold())
                    ScrollView {
                        Text(reviewed.isEmpty ? "(Empty)" : reviewed).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 175)
                    Button("Keep saved version") { keepSaved(reviewed) }
                        .accessibilityIdentifier("note.keepSaved")
                    Divider()
                    Text("Your draft").font(.subheadline.bold())
                }
                if let issue {
                    Text(issue).foregroundStyle(.orange)
                    Button("Copy draft") { UIPasteboard.general.string = draft }
                }
                TextEditor(text: $draft)
                    .font(.system(.body, design: .monospaced)).scrollContentBackground(.hidden)
                    .accessibilityIdentifier("note.markdown")
            }
            .padding(.horizontal).padding(.top, 10)
            .background(OpenNotesStyle.canvas(scheme))
            .navigationTitle("Edit notes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(reviewed == nil ? "Save" : "Keep mine", action: save)
                        .accessibilityIdentifier("note.saveSummary")
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Hide keyboard") { hideKeyboard() }
                }
            }
        }
        .interactiveDismissDisabled(draft != request.base)
    }

    private func hideKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func keepSaved(_ expected: String) {
        guard let current = store.meeting(request.id)?.summary else {
            issue = "The note is unavailable. Copy your draft before closing."
            return
        }
        guard current == expected else {
            reviewed = current
            issue = "The saved version changed again. Review the latest text."
            return
        }
        saved()
        dismiss()
    }

    private func save() {
        let current = store.meeting(request.id)?.summary
        switch request.decision(draft: draft, current: current, reviewed: reviewed) {
        case .unchanged: break
        case .write:
            guard store.update(request.id, { $0.summary = draft }) else {
                issue = "Couldn’t save. Your draft is still here. Try again or copy it before closing."
                return
            }
        case .review(let latest):
            issue = reviewed == nil ? nil : "The saved version changed again. Review the latest text."
            reviewed = latest
            hideKeyboard()
            return
        case .unavailable:
            issue = "The note is unavailable. Copy your draft before closing."
            return
        }
        saved()
        dismiss()
    }
}

private struct TranscriptSheet: View {
    let meeting: Meeting
    var turnID: UUID? = nil
    var quote: String? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var didCopy = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in ScrollView {
                if meeting.turns.isEmpty {
                    ContentUnavailableView("Transcript unavailable", systemImage: "waveform", description: Text("No transcript has been saved for this note."))
                        .padding(.top, 70)
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(meeting.turns) { turn in
                            HStack(alignment: .top, spacing: 12) {
                                Text(String(turn.speaker.prefix(1)).uppercased())
                                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.8))
                                    .frame(width: 30, height: 30).background(OpenNotesStyle.primaryText(colorScheme).opacity(0.1), in: Circle())
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(turn.speaker).font(.system(size: 13, weight: .semibold)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.85))
                                    turnText(turn).font(.system(size: 15)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.84)).textSelection(.enabled)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 13)
                            .padding(.horizontal, 8)
                            .background(turn.id == turnID ? OpenNotesStyle.accent.opacity(0.24) : .clear, in: RoundedRectangle(cornerRadius: 12))
                            .accessibilityIdentifier(turn.id == turnID ? "transcript.citedTurn" : "transcript.turn.\(turn.id)")
                            .id(turn.id)
                            Rectangle().fill(OpenNotesStyle.primaryText(colorScheme).opacity(0.09)).frame(height: 1)
                        }
                    }.padding(.horizontal, 20)
                }
            }.task(id: turnID) {
                guard let turnID, meeting.turns.contains(where: { $0.id == turnID }) else { return }
                await Task.yield()
                if let turn = meeting.turns.first(where: { $0.id == turnID }), match(in: turn) != nil {
                    proxy.scrollTo(turnID, anchor: .top)
                    await Task.yield()
                    proxy.scrollTo("cited-words", anchor: .center)
                } else { proxy.scrollTo(turnID, anchor: .center) }
            } }
            .background(OpenNotesStyle.canvas(colorScheme))
            .navigationTitle("Transcript")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: transcriptText) { Image(systemName: "square.and.arrow.up") }
                        .disabled(meeting.turns.isEmpty).accessibilityLabel("Share transcript")
                }
                ToolbarItem(placement: .bottomBar) {
                    Button { UIPasteboard.general.string = transcriptText; didCopy = true } label: { Label(didCopy ? "Copied" : "Copy transcript", systemImage: didCopy ? "checkmark" : "doc.on.doc") }
                        .disabled(meeting.turns.isEmpty)
                }
            }
        }
    }

    private func match(in turn: TranscriptTurn) -> Range<String.Index>? {
        guard turn.id == turnID, let quote, !quote.isEmpty else { return nil }
        return turn.text.range(of: quote, options: [.caseInsensitive, .diacriticInsensitive])
    }

    @ViewBuilder private func turnText(_ turn: TranscriptTurn) -> some View {
        if let range = match(in: turn) {
            let before = String(turn.text[..<range.lowerBound])
            let after = String(turn.text[range.upperBound...])
            VStack(alignment: .leading, spacing: 3) {
                if !before.isEmpty { Text(before) }
                Text(String(turn.text[range])).fontWeight(.semibold)
                    .background(OpenNotesStyle.accent.opacity(0.23), in: RoundedRectangle(cornerRadius: 3))
                    .id("cited-words")
                if !after.isEmpty { Text(after) }
            }
        } else { Text(turn.text) }
    }

    private var transcriptText: String { meeting.turns.map { "\($0.speaker): \($0.text)" }.joined(separator: "\n\n") }
}


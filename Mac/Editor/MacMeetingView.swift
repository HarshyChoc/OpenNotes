import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct MacMeetingView: View {
    @EnvironmentObject private var store: NotesStore
    let id: UUID
    @State private var unsaved: MacUnsavedText?
    var body: some View {
        Group {
            if let note = store.meeting(id) {
                MacMeetingDocument(note: note, unsaved: $unsaved).id(id)
            } else {
                ContentUnavailableView("Note unavailable", systemImage: "doc.questionmark")
            }
        }
        .sheet(item: $unsaved) { edit in
            MacRecoverText(edit: edit)
        }
    }
}

private struct MacMeetingDocument: View {
    @EnvironmentObject private var store: NotesStore
    @EnvironmentObject private var nav: MacNavigation
    @Environment(\.colorScheme) private var scheme
    let note: Meeting
    @Binding var unsaved: MacUnsavedText?
    @State private var enhanced = false
    @State private var transcript = false
    @State private var attendees = false
    @State private var importingTranscript = false
    @State private var importingAudio = false
    @State private var importingPhotos = false
    @State private var previewPhoto: Data?
    @State private var confirmTrash = false
    @State private var linkCopied = false
    @State private var working = false
    @State private var generating = false
    @State private var review: MacSummaryProposal?
    @FocusState private var editingTitle: Bool

    private var id: UUID { note.id }
    private var busy: Bool { [.summarizing, .transcribing].contains(note.status) || working }
    private var canImport: Bool { note.audioFiles.isEmpty && note.turns.isEmpty && !busy && note.status != .recording }
    private var canGenerate: Bool { !note.turns.isEmpty && note.status == .ready && !generating }
    private var folderNames: [String] { store.folders.filter { note.folderIDs.contains($0.id) }.map(\.name) }
    private var canvas: Color { scheme == .dark ? Color(white: 40 / 255) : Color(white: 0.99) }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    document
                    if transcript {
                        Divider()
                        MacTranscriptPane(meeting: note, citation: nav.focusTurnID.map {
                            Citation(noteID: id, turnID: $0, quote: "")
                        }, close: { transcript = false }, importTranscript: {
                            importingTranscript = true
                        }, mayImport: canImport)
                        .frame(width: min(405, max(276, geometry.size.width * 0.34)))
                    }
                }
            }
        }
        .background(canvas.ignoresSafeArea())
        .onAppear {
            enhanced = !nav.focusPrivateNotes && !note.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let transcriptOnly = note.summary.isEmpty && note.privateNotes.isEmpty && !note.turns.isEmpty
            transcript = nav.focusTurnID != nil || (transcriptOnly && !nav.focusPrivateNotes)
        }
        .onChange(of: nav.focusTurnID) { _, value in if value != nil { transcript = true } }
        .onChange(of: nav.focusPrivateNotes) { _, value in
            if value { enhanced = false; transcript = false }
        }
        .onChange(of: note.status) { old, status in
            if status == .ready && old == .summarizing && !note.summary.isEmpty { enhanced = true }
            if status == .ready && old != .ready && !note.turns.isEmpty && note.summary.isEmpty { transcript = true }
        }
        .sheet(isPresented: $importingTranscript) { MacTranscriptImportView(meetingID: id) }
        .sheet(item: $review) { proposal in
            MacSummaryReview(proposal: proposal) { enhanced = true }
        }
        .sheet(isPresented: Binding(get: { previewPhoto != nil }, set: { if !$0 { previewPhoto = nil } })) {
            photoPreview
        }
        .fileImporter(isPresented: $importingAudio, allowedContentTypes: [.audio, .movie]) { result in
            do {
                let url = try result.get()
                guard !busy, note.status != .ready else { return }
                working = true
                Task { await store.importAudio(url, into: id); working = false }
            } catch { store.notice = error.localizedDescription }
        }
        .fileImporter(isPresented: $importingPhotos, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
            Task {
                do {
                    let urls = try result.get()
                    let images = try await Task.detached(priority: .userInitiated) { try urls.map(MacMeetingPhoto.read) }.value
                    guard store.update(id, { $0.photos.append(contentsOf: images) }) else {
                        throw NotebookError.message("Couldn’t attach the photos.")
                    }
                } catch { store.notice = error.localizedDescription }
            }
        }
        .alert("Move this note to Trash?", isPresented: $confirmTrash) {
            Button("Cancel", role: .cancel) {}
            Button("Move to Trash", role: .destructive) {
                store.trash(id)
                if store.meeting(id) == nil { nav.back() }
            }
        } message: { Text("You can recover it from Trash for 30 days.") }
    }

    private var toolbar: some View {
        HStack(spacing: 11) {
            HStack(spacing: 3) {
                Button("Back", systemImage: "chevron.left") { nav.back() }
                    .frame(width: 29, height: 28).help("Back").accessibilityIdentifier("mac.meeting.back")
                Button("Toggle sidebar", systemImage: "sidebar.left") { nav.sidebarVisible.toggle() }
                    .frame(width: 29, height: 28).help("Toggle sidebar")
            }
            .labelStyle(.iconOnly).padding(.horizontal, 4).background(.primary.opacity(0.065), in: Capsule())
            Spacer()
            Menu { actions } label: {
                Image(systemName: "ellipsis").font(.system(size: 16, weight: .medium)).frame(width: 30, height: 30)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("More note actions")
            HStack(spacing: 0) {
                Button("Share") { nav.sheet = .share(id) }
                    .padding(.leading, 15).padding(.trailing, 12).accessibilityIdentifier("mac.meeting.share")
                Rectangle().fill(.black.opacity(0.16)).frame(width: 1, height: 17)
                Button("Copy local note link", systemImage: linkCopied ? "checkmark" : "link") {
                    macCopyMeetingText("opennotes-mac://meeting/\(id.uuidString)")
                    linkCopied = true
                }
                .labelStyle(.iconOnly).frame(width: 36, height: 30)
                .help("Copy a link that opens this note in OpenNotes on Mac")
                .task(id: linkCopied) {
                    guard linkCopied else { return }
                    try? await Task.sleep(for: .seconds(2))
                    linkCopied = false
                }
            }
            .font(.system(size: 13, weight: .medium)).foregroundStyle(.black)
            .background(.white, in: Capsule()).overlay(Capsule().strokeBorder(.black.opacity(0.07)))
        }
        .buttonStyle(.plain).padding(.leading, nav.sidebarVisible ? 17 : 84).padding(.trailing, 18).frame(height: 50)
    }

    @ViewBuilder private var actions: some View {
        Button("Rename", systemImage: "pencil") { editingTitle = true }
        Button("Edit attendees", systemImage: "person.2") { attendees = true }
        Button("Add to folder…", systemImage: "folder.badge.plus") { nav.sheet = .file([id]) }
        Button("Add photos…", systemImage: "photo") { importingPhotos = true }
        Divider()
        Button(transcript ? "Hide transcript" : "View transcript", systemImage: "waveform") { transcript.toggle() }
        Button("Import transcript…", systemImage: "doc.text") { importingTranscript = true }.disabled(!canImport)
        if note.status != .ready {
            Button("Import audio and transcribe…", systemImage: "waveform.badge.plus") { importingAudio = true }
                .disabled(busy || note.status == .recording)
        }
        Divider()
        Button("Copy my notes") { macCopyMeetingText(note.privateNotes) }.disabled(note.privateNotes.isEmpty)
        Button("Copy enhanced notes") { macCopyMeetingText(note.summary) }.disabled(note.summary.isEmpty)
        Button("Copy transcript") { macCopyMeetingText(macTranscriptText(note)) }.disabled(note.turns.isEmpty)
        Divider()
        Button("Move to Trash", systemImage: "trash", role: .destructive) { confirmTrash = true }
            .disabled(busy || store.activeID == id)
    }

    private var document: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    TextField("Untitled note", text: field(\.title), axis: .vertical)
                        .textFieldStyle(.plain).font(.system(size: 27, design: .serif))
                        .focused($editingTitle).accessibilityIdentifier("mac.meeting.title")
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { modes; metadata }.fixedSize()
                        VStack(alignment: .leading, spacing: 8) { modes; metadata }
                    }
                    .padding(.top, 14).padding(.bottom, 24)
                    if note.status != .ready || generating { recording }
                    if let failure = note.failure, !failure.isEmpty {
                        Label(failure, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange).textSelection(.enabled).padding(.bottom, 14)
                    }
                    if !note.photos.isEmpty { photos.padding(.bottom, 15) }
                    writingArea
                }
                .frame(maxWidth: 610, alignment: .leading)
                .padding(.horizontal, 28).padding(.top, 9).padding(.bottom, 65)
                .frame(maxWidth: .infinity, alignment: .top)
            }
            HStack(alignment: .bottom, spacing: 11) {
                Button {
                    transcript.toggle()
                } label: {
                    Image(systemName: "waveform").font(.system(size: 17, weight: .medium))
                        .frame(width: 40, height: 40)
                        .background(.primary.opacity(transcript ? 0.16 : 0.075), in: Circle())
                }
                .buttonStyle(.plain).accessibilityIdentifier("mac.meeting.transcript")
                .accessibilityLabel(transcript ? "Hide transcript" : "Show transcript").help("Transcript")
                MacComposer(scope: .meeting(id), suggestion: "Write follow up email")
            }.frame(maxWidth: 662).padding(.horizontal, 20).padding(.bottom, 19)
        }.frame(maxWidth: .infinity)
    }

    private var writingArea: some View {
        let value = enhanced ? note.summary : note.privateNotes
        return ZStack(alignment: .topLeading) {
            if value.isEmpty {
                Text(enhanced ? "Write a summary or choose a template…" : "Start taking notes…")
                    .font(.system(size: 15)).foregroundStyle(.tertiary).padding(.top, 3).allowsHitTesting(false)
            }
            MacMarkdownEditor(text: field(enhanced ? \.summary : \.privateNotes),
                              label: enhanced ? "Enhanced notes" : "My notes",
                              identifier: enhanced ? "mac.meeting.summary" : "mac.meeting.privateNotes")
                .id(enhanced)
        }
    }

    private func field(_ key: WritableKeyPath<Meeting, String>) -> Binding<String> {
        // The baseline belongs to this rendered control. Several keystrokes can
        // arrive before the next render, so advance it after each durable write.
        var expected = note[keyPath: key]
        return Binding(get: { expected }, set: { value in
            guard value != expected, unsaved == nil else { return }
            let current = store.meeting(id)?[keyPath: key]
            if current == value { expected = value; return }
            guard current == expected, store.update(id, { $0[keyPath: key] = value }) else {
                unsaved = MacUnsavedText(id: id, key: key, draft: value, saved: current, failed: current == expected)
                return
            }
            expected = value
        })
    }

    private var modes: some View {
        HStack(spacing: 1) {
            Button { enhanced = false } label: {
                Label("My notes", systemImage: "text.alignleft")
                    .padding(.horizontal, 9).frame(height: 26)
                    .background(.primary.opacity(enhanced ? 0 : 0.10), in: Capsule())
            }.accessibilityIdentifier("mac.meeting.mine")
            HStack(spacing: 4) {
                Button { enhanced = true } label: { Label("Enhanced", systemImage: "sparkles") }
                    .disabled(note.status != .ready)
                    .accessibilityIdentifier("mac.meeting.enhanced")
                Menu {
                    Button(note.summary.isEmpty ? "Generate enhanced notes" : "Regenerate notes",
                           systemImage: "arrow.clockwise") { generate(nil) }.disabled(!canGenerate)
                    Divider()
                    ForEach(MacNoteTemplate.allCases, id: \.self) { template in
                        Button(template.title) { generate(template) }.disabled(!canGenerate)
                    }
                    if note.turns.isEmpty { Text("A transcript is required to generate notes.") }
                } label: { Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("Choose a template or regenerate").accessibilityLabel("Note templates")
            }
            .padding(.horizontal, 9).frame(height: 26)
            .background(.primary.opacity(enhanced ? 0.10 : 0), in: Capsule())
        }
        .buttonStyle(.plain).labelStyle(.titleAndIcon).font(.system(size: 12, weight: .medium))
        .fixedSize().padding(2).background(.primary.opacity(0.055), in: Capsule())
    }

    private var metadata: some View {
        HStack(spacing: 8) {
            Button { attendees = true } label: {
                HStack(spacing: 5) {
                    Image(systemName: "calendar")
                    Text(note.createdAt.formatted(.dateTime.month(.abbreviated).day()))
                    if !note.attendees.isEmpty {
                        Text("·")
                        Text(note.attendees.count == 1 ? note.attendees[0] : "\(note.attendees.count) attendees")
                            .lineLimit(1).frame(maxWidth: 115, alignment: .leading)
                    }
                }.padding(.horizontal, 10).frame(height: 29).background(.primary.opacity(0.055), in: Capsule())
            }
            .popover(isPresented: $attendees) { MacAttendeeEditor(meeting: note) }
            .accessibilityLabel("Meeting date and attendees")
            Button { nav.sheet = .file([id]) } label: {
                Label(folderNames.isEmpty ? "Add to folder" : folderNames.joined(separator: ", "), systemImage: "folder")
                    .lineLimit(1).padding(.horizontal, 10).frame(height: 29)
                    .background(.primary.opacity(0.055), in: Capsule())
            }
        }
        .font(.system(size: 12)).buttonStyle(.plain).foregroundStyle(.secondary).labelStyle(.titleAndIcon)
    }

    @ViewBuilder private var recording: some View {
        HStack(spacing: 10) {
            if generating || busy {
                ProgressView().controlSize(.small)
                Text(generating || note.status == .summarizing ? "Generating notes…" :
                        note.status == .transcribing ? "Transcribing…" : "Preparing recording…")
                    .foregroundStyle(.secondary)
            } else {
                if note.status == .recording {
                    Circle().fill(.red).frame(width: 8, height: 8)
                    Text(macTurnTime(store.elapsed)).monospacedDigit()
                    Button("Pause", systemImage: "pause.fill") { if store.activeID == id { store.pauseCapture() } }
                        .accessibilityIdentifier("mac.recording.pause")
                } else {
                    let resume = !note.audioFiles.isEmpty
                    Button(resume ? "Resume" : "Record", systemImage: resume ? "play.fill" : "mic.fill") {
                        working = true
                        Task { await store.startCapture(id); working = false }
                    }.disabled(store.activeID != nil).accessibilityIdentifier("mac.recording.start")
                    if resume { Text(macTurnTime(note.duration)).foregroundStyle(.secondary).monospacedDigit() }
                    Menu {
                        Button("Add photos…") { importingPhotos = true }
                        Button("Import audio and transcribe…") { importingAudio = true }
                        Button("Import transcript…") { importingTranscript = true }.disabled(!canImport)
                    } label: { Image(systemName: "plus") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Attach a file")
                }
                Spacer()
                if note.audioFiles.isEmpty && note.turns.isEmpty {
                    Button("Finish note") {
                        if store.update(id, { $0.status = .ready; $0.failure = nil }) {
                            syncCompletedNote()
                        }
                    }
                    .disabled(note.photos.isEmpty && (note.privateNotes + note.summary + note.title).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("mac.meeting.finish")
                } else {
                    Button(note.status == .failed ? "Retry" : "End meeting", systemImage: note.status == .failed ? "arrow.clockwise" : "stop.fill") {
                        working = true
                        Task {
                            if note.status == .failed { await store.retry(id) } else { await store.finish(id) }
                            working = false
                            if store.meeting(id)?.status == .ready { syncCompletedNote() }
                        }
                    }
                    .accessibilityIdentifier("mac.recording.finish")
                }
            }
        }
        .font(.system(size: 13, weight: .medium)).controlSize(.regular)
        .padding(.bottom, 18)
    }

    private func syncCompletedNote() {
        guard !store.gatewayURL.isEmpty, UserDefaults.standard.string(forKey: SyncPreferences.autoKey) == store.gatewayURL else { return }
        Task { await NotebookSync.shared.run(store) }
    }

    private func generate(_ template: MacNoteTemplate?) {
        guard canGenerate else { return }
        let snapshot = note
        let gateway = store.gatewayURL
        generating = true
        Task {
            defer { generating = false }
            do {
                let markdown = try await OpenAIGateway(baseURL: gateway).summarize(meeting: snapshot, template: template?.rawValue)
                guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw NotebookError.message("The summary was empty. Your notes haven’t changed.")
                }
                guard store.gatewayURL == gateway, store.meeting(snapshot.id) == snapshot else {
                    throw NotebookError.message("The meeting changed during generation. Your latest edits have been kept.")
                }
                review = MacSummaryProposal(original: snapshot, template: template?.title ?? "Enhanced notes", markdown: markdown)
            } catch { store.notice = error.localizedDescription }
        }
    }

    private var photos: some View {
        ScrollView(.horizontal) {
            HStack {
                ForEach(Array(note.photos.enumerated()), id: \.offset) { index, data in
                    if let image = NSImage(data: data) {
                        Button { previewPhoto = data } label: {
                            Image(nsImage: image).resizable().scaledToFill().frame(width: 120, height: 86)
                                .clipShape(RoundedRectangle(cornerRadius: 9))
                        }
                        .buttonStyle(.plain).accessibilityLabel("View photo \(index + 1)")
                    }
                }
            }
        }
    }

    @ViewBuilder private var photoPreview: some View {
        if let previewPhoto, let image = NSImage(data: previewPhoto) {
            VStack {
                Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: 680, maxHeight: 485)
                HStack {
                    Button("Remove photo", role: .destructive) {
                        if store.update(id, { note in
                            if let index = note.photos.firstIndex(of: previewPhoto) { note.photos.remove(at: index) }
                        }) { self.previewPhoto = nil }
                    }
                    Spacer()
                    Button("Done") { self.previewPhoto = nil }.keyboardShortcut(.defaultAction)
                }
            }.padding(18)
        }
    }
}

private enum MacNoteTemplate: String, CaseIterable {
    case oneOnOne = "one-on-one", standup, customer = "customer-call", interview, actions = "action-items", weekly = "weekly-team"
    var title: String {
        switch self {
        case .oneOnOne: return "One-on-one"
        case .standup: return "Daily standup"
        case .customer: return "Customer call"
        case .interview: return "Interview"
        case .actions: return "Action items"
        case .weekly: return "Weekly team meeting"
        }
    }
}

private struct MacSummaryProposal: Identifiable {
    let id = UUID()
    let original: Meeting
    let template: String
    let markdown: String
}

private struct MacSummaryReview: View {
    @EnvironmentObject private var store: NotesStore
    @Environment(\.dismiss) private var dismiss
    let proposal: MacSummaryProposal
    let applied: () -> Void
    @State private var markdown = ""
    @State private var error = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Review enhanced notes").font(.system(size: 24, design: .serif))
            Text(proposal.template).foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 14) {
                if !proposal.original.summary.isEmpty {
                    VStack(alignment: .leading) {
                        Text("Current").font(.headline)
                        ScrollView {
                            Text(proposal.original.summary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    Divider()
                }
                VStack(alignment: .leading) {
                    Text("Proposed").font(.headline)
                    TextEditor(text: $markdown).scrollContentBackground(.hidden).font(.body)
                        .accessibilityLabel("Proposed enhanced notes")
                }
            }.frame(height: 340)
            if !error.isEmpty { Text(error).foregroundStyle(.orange) }
            HStack {
                Button("Copy proposed notes") { macCopyMeetingText(markdown) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply") {
                    guard store.meeting(proposal.original.id) == proposal.original else {
                        error = "This meeting changed. Copy the proposal before closing to keep both versions."
                        return
                    }
                    if store.update(proposal.original.id, { $0.summary = markdown }) { applied(); dismiss() }
                    else { error = "Couldn’t save this summary." }
                }.keyboardShortcut(.defaultAction).disabled(markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24).frame(width: proposal.original.summary.isEmpty ? 590 : 760)
        .onAppear { markdown = proposal.markdown }
    }
}

private struct MacUnsavedText: Identifiable {
    let id: UUID
    let key: WritableKeyPath<Meeting, String>
    let draft: String
    let saved: String?
    let failed: Bool

    var name: String {
        if key == \.title { return "title" }
        if key == \.summary { return "summary" }
        return "personal notes"
    }
}

/// Stay open after a write failure or a second sync. A decision only applies to
/// the exact text shown in the comparison, never a later incoming version.
private struct MacRecoverText: View {
    @EnvironmentObject private var store: NotesStore
    @Environment(\.dismiss) private var dismiss
    let edit: MacUnsavedText
    @State private var reviewed: String?
    @State private var draft: String
    @State private var issue = ""

    init(edit: MacUnsavedText) {
        self.edit = edit
        _reviewed = State(initialValue: edit.saved)
        _draft = State(initialValue: edit.draft)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(edit.failed ? "Couldn’t save your \(edit.name)" : "Review changes to your \(edit.name)")
                .font(.system(size: 22, design: .serif))
            if let reviewed {
                Text("Saved version").font(.headline)
                ScrollView {
                    Text(reviewed.isEmpty ? "(Empty)" : reviewed).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: edit.key == \.title ? 60 : 130)
            } else {
                Text("This note is unavailable. Copy your draft before closing.")
            }
            Text("Your draft").font(.headline)
            TextEditor(text: $draft).font(.body).frame(height: edit.key == \.title ? 65 : 150)
                .accessibilityIdentifier("mac.meeting.unsavedDraft")
            if !issue.isEmpty { Text(issue).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Button("Copy draft") { macCopyMeetingText(draft) }
                Spacer()
                if reviewed == nil {
                    Button("Close") { dismiss() }
                } else {
                    Button("Keep saved version") { resolve(useDraft: false) }
                    Button(edit.failed && reviewed == edit.saved ? "Retry save" : "Keep mine") { resolve(useDraft: true) }
                }
            }
        }
        .padding(24).frame(width: 530).interactiveDismissDisabled()
    }

    private func resolve(useDraft: Bool) {
        let current = store.meeting(edit.id)?[keyPath: edit.key]
        guard let current, current == reviewed else {
            reviewed = current
            issue = current == nil ? "" : "The saved version changed again. Review the latest text."
            return
        }
        if useDraft && draft != current && !store.update(edit.id, { $0[keyPath: edit.key] = draft }) {
            issue = "Couldn’t save. Your draft is still here. Retry or copy it before closing."
            return
        }
        dismiss()
    }
}

import SwiftUI
import UniformTypeIdentifiers
import ImageIO

struct MacTranscriptImportView: View {
    @EnvironmentObject private var store: NotesStore
    @EnvironmentObject private var nav: MacNavigation
    @Environment(\.dismiss) private var dismiss
    var meetingID: UUID? = nil
    @State private var title = ""
    @State private var content = ""
    @State private var format = "txt"
    @State private var error = ""
    @State private var choosing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Import transcript").font(.system(size: 24, design: .serif))
            if meetingID == nil {
                TextField("Meeting title", text: $title).controlSize(.large)
            }
            HStack {
                Text("Paste a transcript or choose a text or caption file.").foregroundStyle(.secondary)
                Spacer()
                Button("Choose file…") { choosing = true }
            }
            TextEditor(text: $content).font(.body).padding(6).scrollContentBackground(.hidden)
                .frame(height: 220).background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 9))
                .accessibilityLabel("Transcript text")
            Picker("Format", selection: $format) {
                Text("Plain text").tag("txt")
                Text("SRT").tag("srt")
                Text("WebVTT").tag("vtt")
            }.pickerStyle(.segmented).fixedSize()
            if !error.isEmpty { Text(error).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Text("Generate enhanced notes later from the template menu.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Import", action: save).keyboardShortcut(.defaultAction)
                    .disabled(content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24).frame(width: 565)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.plainText] + ["srt", "vtt"].compactMap { UTType(filenameExtension: $0) }) { result in
            do {
                let url = try result.get()
                content = try MacTranscriptImport.readSource(url)
                let ext = url.pathExtension.lowercased()
                format = ["srt", "vtt"].contains(ext) ? ext : "txt"
                if title.isEmpty { title = url.deletingPathExtension().lastPathComponent }
                error = ""
            } catch { self.error = error.localizedDescription }
        }
    }

    private func save() {
        do {
            let turns = try MacTranscriptImport.parse(content, fileExtension: format)
            let id: UUID
            if let meetingID {
                guard let note = store.meeting(meetingID), note.turns.isEmpty, note.audioFiles.isEmpty,
                      [.draft, .ready, .paused, .failed].contains(note.status) else {
                    throw NotebookError.message("The meeting changed. Import into a new note to keep the current transcript.")
                }
                id = meetingID
            } else {
                guard store.activeID == nil else { throw NotebookError.message("Pause the current recording before importing.") }
                let previous = Set(store.meetings.map(\.id))
                id = store.newDraft()
                guard !previous.contains(id) else { throw NotebookError.message("Wait for recording to start, then pause it before importing.") }
            }
            guard store.update(id, { note in
                if meetingID == nil { note.title = title.trimmingCharacters(in: .whitespacesAndNewlines) }
                note.turns = turns
                note.duration = turns.compactMap(\.end).max() ?? 0
                note.status = .ready
                note.failure = nil
            }) else { throw NotebookError.message("Couldn’t save the transcript. Your text is still here.") }
            dismiss()
            if meetingID == nil { nav.openMeeting(id) }
        } catch { self.error = error.localizedDescription }
    }
}

struct MacAttendeeEditor: View {
    @EnvironmentObject private var store: NotesStore
    @Environment(\.dismiss) private var dismiss
    let meeting: Meeting
    @State private var people: [String] = []
    @State private var original: [String] = []
    @State private var draft = ""
    @State private var error = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(meeting.createdAt.formatted(date: .complete, time: .shortened)).font(.callout).foregroundStyle(.secondary)
            Text("Attendees").font(.headline)
            if !people.isEmpty {
                ScrollView {
                    VStack(spacing: 7) {
                        ForEach(people.indices, id: \.self) { index in
                            HStack {
                                TextField("Name or email", text: $people[index])
                                Button("Remove attendee", systemImage: "minus.circle") { people.remove(at: index) }
                                    .buttonStyle(.plain).labelStyle(.iconOnly)
                            }
                        }
                    }
                }.frame(height: min(215, CGFloat(people.count) * 32))
            }
            HStack {
                TextField("Add a name or email", text: $draft).onSubmit(add)
                Button("Add", action: add).disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Done") {
                    guard store.meeting(meeting.id)?.attendees == original else {
                        error = "Attendees changed on another device. Reopen this list before editing."
                        return
                    }
                    add()
                    var seen = Set<String>()
                    let cleaned = people.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
                    if store.update(meeting.id, { $0.attendees = cleaned }) { dismiss() }
                    else { error = "Couldn’t save attendees." }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(18).frame(width: 340)
            .onAppear { original = meeting.attendees; people = original }
    }
    private func add() {
        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { people.append(name) }
        draft = ""
    }
}

enum MacMeetingPhoto {
    static func read(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 2048]
        let data = NSMutableData()
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw NotebookError.message("Couldn’t read \(url.lastPathComponent) as an image.")
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw NotebookError.message("Couldn’t save the photo.") }
        return data as Data
    }
}

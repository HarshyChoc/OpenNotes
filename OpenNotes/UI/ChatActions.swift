import SwiftUI

struct ChatActionSheet: View {
    @EnvironmentObject private var store: NotesStore
    @Environment(\.dismiss) private var dismiss
    let scope: ChatScope
    @State var instruction: String
    var onApplied: (String) -> Void
    @State private var plan: EditPreview?
    @State private var working = false
    @State private var error: String?

    private var notes: [Meeting] {
        switch scope {
        case .all: return store.meetings
        case .meeting(let id): return store.meetings.filter { $0.id == id }
        case .folder(let id): return store.meetings.filter { $0.folderIDs.contains(id) }
        }
    }
    private var folders: [Folder] {
        if case .folder(let id) = scope { return store.folders.filter { $0.id == id } }
        return store.folders
    }
    var body: some View {
        NavigationStack {
            Form {
                if let plan {
                    Section("Proposed change") {
                        Label(plan.description, systemImage: "pencil").font(.headline)
                        Text(plan.target).foregroundStyle(.secondary)
                    }
                    if let before = plan.before {
                        Section("Current value") { Text(before.isEmpty ? "Empty" : before).textSelection(.enabled) }
                    }
                    Section("After this change") { Text(plan.after).textSelection(.enabled).accessibilityIdentifier("action.after") }
                    Section {
                        Button("Apply change") { apply(plan) }.accessibilityIdentifier("action.apply")
                        Button("Revise request") { self.plan = nil; error = nil }
                    }
                } else {
                    Section {
                        TextField("Describe a note or folder change", text: $instruction, axis: .vertical)
                            .lineLimit(3...8).accessibilityIdentifier("action.instruction")
                    } header: { Text("Requested edit") } footer: { Text("Luna prepares one change for you to review.") }
                    Section {
                        Button { Task { await prepare() } } label: {
                            HStack { if working { ProgressView() }; Text(working ? "Preparing preview…" : "Preview change") }
                        }.disabled(working || instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .accessibilityIdentifier("action.preview")
                    }
                }
                if let error { Section { Text(error).foregroundStyle(.secondary).accessibilityIdentifier("action.error") } }
            }
            .navigationTitle("Edit with Luna").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.accessibilityIdentifier("action.cancel") } }
        }
    }

    private func prepare() async {
        guard !working else { return }
        working = true; error = nil
        defer { working = false }
        do {
            let snapshot = notes, folderSnapshot = folders
            let gateway = try OpenAIGateway(baseURL: store.gatewayURL)
            let action = try await gateway.proposeEdit(instruction: instruction, notes: snapshot, folders: folderSnapshot)
            plan = try preview(action, notes: snapshot, folders: folderSnapshot)
        } catch { self.error = error.localizedDescription }
    }

    private func preview(_ action: ChatEditAction, notes: [Meeting], folders: [Folder]) throws -> EditPreview {
        let note = notes.first { $0.id == action.noteID }
        let folder = folders.first { $0.id == action.folderID }
        let text = action.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let invalid = NotebookError.message("The suggested change did not identify an editable note or folder in this conversation.")
        let titleLimit = 250
        let folderNameLimit = 120
        switch action.kind {
        case .renameNote, .replaceSummary, .updatePrivateNotes:
            guard let note, action.folderID == nil, !text.isEmpty else { throw invalid }
            guard ![.transcribing, .summarizing].contains(note.status) else { throw NotebookError.message("Wait for this meeting to finish processing before editing it.") }
            let field: String, before: String
            switch action.kind {
            case .renameNote:
                guard text.count <= titleLimit else { throw invalid }
                field = "Rename meeting"; before = note.title
            case .replaceSummary:
                guard note.status == .ready else { throw NotebookError.message("This meeting has no completed summary to edit.") }
                field = "Replace summary"; before = note.summary
            default: field = "Update private notes"; before = note.privateNotes
            }
            guard text.count <= 60_000, before != text else { throw NotebookError.message("The suggestion does not produce a valid change.") }
            return .init(action: action, description: field, target: note.displayTitle, before: before, after: text)
        case .createFolder:
            guard scope == .all, action.noteID == nil, action.folderID == nil,
                  !text.isEmpty, text.count <= folderNameLimit else { throw invalid }
            guard !folders.contains(where: { $0.name.localizedCaseInsensitiveCompare(text) == .orderedSame }) else {
                throw NotebookError.message("A folder with this name already exists.")
            }
            return .init(action: action, description: "Create folder", target: "Your folders", before: nil, after: text)
        case .renameFolder:
            if case .meeting = scope { throw invalid }
            guard let folder, action.noteID == nil, !text.isEmpty, text.count <= folderNameLimit, text != folder.name else { throw invalid }
            return .init(action: action, description: "Rename folder", target: folder.name, before: folder.name, after: text)
        case .addToFolder, .removeFromFolder:
            guard let note, let folder else { throw invalid }
            let alreadyFiled = note.folderIDs.contains(folder.id)
            guard alreadyFiled == (action.kind == .removeFromFolder) else { throw NotebookError.message("This meeting already has the requested folder membership.") }
            return .init(action: action, description: alreadyFiled ? "Remove meeting from folder" : "Add meeting to folder",
                         target: note.displayTitle, before: alreadyFiled ? "In “\(folder.name)”" : "Outside “\(folder.name)”",
                         after: alreadyFiled ? "Outside “\(folder.name)”" : "In “\(folder.name)”")
        }
    }

    private func apply(_ plan: EditPreview) {
        do {
            let current = try preview(plan.action, notes: notes, folders: folders)
            guard current.before == plan.before, current.after == plan.after, current.target == plan.target else {
                throw NotebookError.message("The item changed after this preview. Revise the request to review the current version.")
            }
            let action = plan.action
            let saved: Bool
            switch action.kind {
            case .renameNote, .replaceSummary, .updatePrivateNotes, .addToFolder, .removeFromFolder:
                guard let noteID = action.noteID else { return }
                saved = store.update(noteID) { note in
                    switch action.kind {
                    case .renameNote: note.title = plan.after
                    case .replaceSummary: note.summary = plan.after
                    case .updatePrivateNotes: note.privateNotes = plan.after
                    case .addToFolder: if let folderID = action.folderID { note.folderIDs.append(folderID) }
                    case .removeFromFolder: note.folderIDs.removeAll { $0 == action.folderID }
                    default: break
                    }
                }
            case .createFolder: saved = store.saveFolder(Folder(name: plan.after))
            case .renameFolder:
                guard var folder = folders.first(where: { $0.id == action.folderID }) else { return }
                folder.name = plan.after; saved = store.saveFolder(folder)
            }
            guard saved else { throw NotebookError.message(store.notice ?? "The change could not be saved to this device.") }
            onApplied("Change applied"); dismiss()
        } catch { self.error = error.localizedDescription }
    }

    private struct EditPreview {
        let action: ChatEditAction
        let description: String
        let target: String
        let before: String?
        let after: String
    }
}

import SwiftUI

struct MacFolderEditor: View {
    @EnvironmentObject private var store: NotesStore
    @Environment(\.dismiss) private var dismiss
    @State private var item = Folder(name: "")
    @State private var original: Folder?
    @State private var error = ""
    @FocusState private var focused: Bool
    let folderID: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(folderID == nil ? "New folder" : "Folder settings").font(.system(size: 24, design: .serif))
            HStack(spacing: 9) {
                Menu {
                    ForEach(["📁", "🗂️", "💼", "🗓️", "📌", "📊", "💻", "💡", "📚", "🎯", "🎨", "🎬", "🌿", "✨"], id: \.self) { icon in
                        Button(icon) { item.icon = icon }
                    }
                } label: { Text(item.icon).font(.title2) }
                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Folder icon")
                TextField("Folder name", text: $item.name).focused($focused)
                    .accessibilityIdentifier("mac.folder.name")
            }
            TextField("Description (optional)", text: $item.description, axis: .vertical).lineLimit(2...5)
            Divider()
            Toggle("Add to favorites", isOn: $item.isFavorite)
            VStack(alignment: .leading, spacing: 5) {
                Toggle("Sync folder to paired devices", isOn: $item.isPublic)
                Text(item.isPublic ? "Sync includes the name, description and membership. Invitations are managed separately." : "The folder and its membership stay on this Mac.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(folderID == nil ? "Create" : "Save", action: save)
                    .disabled(item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.defaultAction).accessibilityIdentifier("mac.folder.save")
            }
        }
        .controlSize(.large).padding(26).frame(width: 432)
        .onAppear {
            if let folderID, let existing = store.folders.first(where: { $0.id == folderID }) {
                item = existing
                original = existing
            }
            focused = true
        }
    }

    private func save() {
        if let folderID, original == nil || store.folders.first(where: { $0.id == folderID }) != original {
            error = "This folder changed while you were editing. Reopen it to see the latest version."
            return
        }
        item.name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
        item.description = item.description.trimmingCharacters(in: .whitespacesAndNewlines)
        if store.saveFolder(item) { dismiss() } else { error = "Couldn’t save the folder. Please try again." }
    }
}

/// Only persist an explicit change. A mixed selection must preserve the existing
/// membership for individual notes if the user never touched that folder.
struct MacFilingView: View {
    @EnvironmentObject private var store: NotesStore
    @EnvironmentObject private var nav: MacNavigation
    @Environment(\.dismiss) private var dismiss
    @State private var changes = [UUID: Bool]()
    @State private var newFolders: [Folder] = []
    @State private var query = ""
    @State private var error = ""
    let meetingIDs: [UUID]

    private var notes: [Meeting] { meetingIDs.compactMap { store.meeting($0) } }
    private var folders: [Folder] {
        (store.folders + newFolders).filter { query.isEmpty || $0.name.localizedStandardContains(query) }.sortedForSidebar
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Organize \(meetingIDs.count == 1 ? "note" : "\(meetingIDs.count) notes")")
                .font(.system(size: 24, design: .serif))
            TextField("Find or create a folder", text: $query).controlSize(.large)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(folders) { folder in
                        let count = notes.filter { $0.folderIDs.contains(folder.id) }.count
                        let checked = changes[folder.id] ?? (count == notes.count)
                        let mixed = changes[folder.id] == nil && count > 0 && count < notes.count
                        Button { changes[folder.id] = !checked } label: {
                            HStack(spacing: 9) {
                                Image(systemName: mixed ? "minus.square.fill" : checked ? "checkmark.square.fill" : "square")
                                    .foregroundStyle(checked || mixed ? Color.accentColor : .secondary)
                                Text(folder.icon)
                                Text(folder.name).lineLimit(1)
                                Spacer()
                                if mixed { Text("Some").foregroundStyle(.secondary) }
                                if folder.isPublic { Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.secondary) }
                            }.padding(.horizontal, 5).frame(height: 32).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityValue(mixed ? "Some" : checked ? "Included" : "Excluded")
                    }
                    let name = query.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !name.isEmpty && !(store.folders + newFolders).contains(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) {
                        Button {
                            let folder = Folder(name: name)
                            newFolders.append(folder)
                            changes[folder.id] = true
                            query = ""
                        } label: { Label("Create “\(name)”", systemImage: "plus").lineLimit(1) }
                            .buttonStyle(.plain).padding(5)
                    } else if folders.isEmpty {
                        Text("Type a name above to create your first folder.").foregroundStyle(.secondary).padding(.vertical)
                    }
                }
            }.frame(height: 214)
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply", action: apply).keyboardShortcut(.defaultAction).disabled(changes.isEmpty)
            }.controlSize(.large)
        }.padding(24).frame(width: 400)
    }

    private func apply() {
        let valid = Set((store.folders + newFolders).map(\.id))
        guard Set(changes.keys).isSubset(of: valid), notes.count == meetingIDs.count else {
            error = "The notebook changed. Reopen this selection to try again."
            return
        }
        for folder in newFolders where changes[folder.id] == true {
            guard store.saveFolder(folder) else { error = "Couldn’t save the new folder."; return }
            newFolders.removeAll { $0.id == folder.id }
        }
        for id in meetingIDs {
            guard store.update(id, { note in
                for (folderID, include) in changes {
                    if include {
                        if !note.folderIDs.contains(folderID) { note.folderIDs.append(folderID) }
                    } else { note.folderIDs.removeAll { $0 == folderID } }
                }
            }) else { error = "Some changes could not be saved. Please retry."; return }
        }
        nav.selected.subtract(meetingIDs)
        dismiss()
    }
}

extension Array where Element == Folder {
    var sortedForSidebar: [Folder] {
        sorted {
            if $0.isFavorite != $1.isFavorite { return $0.isFavorite }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}

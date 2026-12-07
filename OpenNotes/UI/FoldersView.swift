import SwiftUI

struct FoldersView: View {
    @EnvironmentObject private var store: NotesStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    var onClose: (() -> Void)? = nil
    @State private var query = ""
    @State private var showingEditor = false
    @State private var editingFolder: Folder?
    @State private var favoritesOnly = false

    private var matchingFolders: [Folder] {
        store.folders.filter { folder in
            (!favoritesOnly || folder.isFavorite) && (query.isEmpty || folder.name.localizedCaseInsensitiveContains(query) || folder.description.localizedCaseInsensitiveContains(query))
        }.sorted { lhs, rhs in
            if lhs.isFavorite != rhs.isFavorite { return lhs.isFavorite }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    var body: some View {
        VStack(spacing: 0) {
                HStack {
                    Button { if let onClose { onClose() } else { dismiss() } } label: { Image(systemName: "chevron.left").font(.system(size: 15, weight: .semibold)).frame(width: 38, height: 38).background(OpenNotesStyle.raisedSurface(colorScheme), in: Circle()) }.accessibilityLabel("Back")
                    Text("Folders").font(OpenNotesStyle.editorial(34)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
                    Spacer()
                    Button {
                        editingFolder = nil
                        showingEditor = true
                    } label: {
                        Label("New folder", systemImage: "folder.badge.plus")
                            .labelStyle(.iconOnly)
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(Color(red: 0.12, green: 0.12, blue: 0.10))
                            .frame(width: 44, height: 44)
                            .background(OpenNotesStyle.accent, in: Circle())
                    }
                    .accessibilityIdentifier("folders.create")
                }.padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 16)

                HStack {
                    Text(favoritesOnly ? "FAVORITES" : "YOUR FOLDERS").font(.system(size: 11, weight: .semibold)).tracking(1.2).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
                    Spacer()
                    Button { favoritesOnly.toggle() } label: { Label(favoritesOnly ? "All" : "Favorites", systemImage: favoritesOnly ? "folder" : "star").font(.system(size: 12, weight: .medium)).foregroundStyle(favoritesOnly ? OpenNotesStyle.accent : OpenNotesStyle.secondaryText(colorScheme)) }
                        .accessibilityIdentifier("folders.favoritesFilter")
                }.padding(.horizontal, 22).padding(.top, 23).padding(.bottom, 9)

                if matchingFolders.isEmpty {
                    ContentUnavailableView(query.isEmpty ? "No folders yet" : "No matching folders", systemImage: query.isEmpty ? "folder" : "magnifyingglass", description: Text(query.isEmpty ? "Create a folder to organize related notes." : "Try another name or description."))
                        .frame(maxHeight: .infinity)
                } else {
                    List {
                        ForEach(matchingFolders) { folder in
                            NavigationLink { FolderDetailView(id: folder.id).environmentObject(store) } label: { FolderRow(folder: folder) }
                                .listRowBackground(OpenNotesStyle.surface(colorScheme))
                                .listRowSeparatorTint(OpenNotesStyle.separator)
                                .accessibilityIdentifier("folder.row.\(folder.id.uuidString)")
                                .contextMenu {
                                    Button { var changed = folder; changed.isFavorite.toggle(); store.saveFolder(changed) } label: { Label(folder.isFavorite ? "Remove from favorites" : "Add to favorites", systemImage: folder.isFavorite ? "star.slash" : "star") }
                                    Button { editingFolder = folder; showingEditor = true } label: { Label("Edit folder", systemImage: "pencil") }
                                }
                        }
                    }.listStyle(.plain).scrollContentBackground(.hidden).background(OpenNotesStyle.canvas(colorScheme))
                }
                HStack(spacing: 9) {
                    Image(systemName: "magnifyingglass").foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
                    TextField("Search folders", text: $query).font(.system(size: 15)).accessibilityIdentifier("folders.search")
                    if !query.isEmpty { Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(OpenNotesStyle.secondaryText(colorScheme)) }.accessibilityLabel("Clear search") }
                }.padding(.horizontal, 14).frame(height: 46).background(OpenNotesStyle.raisedSurface(colorScheme), in: RoundedRectangle(cornerRadius: 14)).padding(.horizontal, 18).padding(.vertical, 12)
            }
        .background(OpenNotesStyle.canvas(colorScheme))
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showingEditor) { FolderEditorView(folder: editingFolder).environmentObject(store) }
    }
}

private struct FolderRow: View {
    @EnvironmentObject private var store: NotesStore
    @Environment(\.colorScheme) private var colorScheme
    let folder: Folder
    private var noteCount: Int { store.meetings.filter { $0.folderIDs.contains(folder.id) }.count }

    var body: some View {
        HStack(spacing: 14) {
            Text(folder.icon).font(.system(size: 24)).frame(width: 48, height: 48).background(OpenNotesStyle.raisedSurface(colorScheme), in: RoundedRectangle(cornerRadius: 15))
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) { Text(folder.name).font(.system(size: 16, weight: .semibold)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme)); if folder.isFavorite { Image(systemName: "star.fill").font(.system(size: 10)).foregroundStyle(OpenNotesStyle.accentText(colorScheme)) } }
                Text(folder.description.isEmpty ? "\(noteCount) \(noteCount == 1 ? "note" : "notes")" : folder.description).font(.system(size: 12)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme)).lineLimit(1)
            }
            Spacer()
            Text("\(noteCount)").font(.system(size: 12, weight: .medium)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme)).padding(.horizontal, 9).padding(.vertical, 5).background(OpenNotesStyle.raisedSurface(colorScheme), in: Capsule())
            Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme).opacity(0.7))
        }.padding(.vertical, 8).contentShape(Rectangle())
    }
}

private struct FolderEditorView: View {
    @EnvironmentObject private var store: NotesStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    let folder: Folder?
    @State private var name = ""
    @State private var description = ""
    @State private var icon = "📁"
    @State private var isPublic = false
    @State private var isFavorite = false
    @State private var choosingIcon = false
    private let iconGroups = [
        ("Work", ["📁", "🗂️", "💼", "🗓️", "📌", "📊", "💻", "✏️"]),
        ("Ideas", ["💡", "🧠", "📚", "🎯", "🎨", "🧪", "🎬", "🎵"]),
        ("Favorites", ["✨", "🚀", "🌿", "🔒", "🌙", "⭐️", "🌻", "🏡"])
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 14) {
                    Button { choosingIcon = true } label: { Text(icon).font(.system(size: 31)).frame(width: 56, height: 56).background(OpenNotesStyle.raisedSurface(colorScheme), in: RoundedRectangle(cornerRadius: 16)) }
                            .accessibilityLabel("Choose folder icon")
                        TextField("Folder name", text: $name).font(.system(size: 17, weight: .medium)).accessibilityIdentifier("folders.name")
                    }.listRowBackground(OpenNotesStyle.surface(colorScheme))
                    TextField("Description (optional)", text: $description, axis: .vertical).lineLimit(2...4).listRowBackground(OpenNotesStyle.surface(colorScheme))
                } header: { Text("DETAILS") }
                Section {
                    Toggle("Sync folder to paired devices", isOn: $isPublic)
                    Toggle("Add to favorites", isOn: $isFavorite).tint(OpenNotesStyle.accent)
                } header: { Text("ACCESS") } footer: { Text(isPublic ? "Devices paired to your notebook can also sync this folder’s name, description and membership. Run Devices & sync on both devices." : "The folder and its membership are stored on this device.") }
            }
            .scrollContentBackground(.hidden).background(OpenNotesStyle.canvas(colorScheme))
            .navigationTitle(folder == nil ? "New folder" : "Folder settings").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button(folder == nil ? "Create" : "Save") { save() }.fontWeight(.semibold).disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty).accessibilityIdentifier("folders.save") }
            }
            .sheet(isPresented: $choosingIcon) {
                NavigationStack {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            ForEach(iconGroups, id: \.0) { category, values in
                                Text(category).font(.headline)
                                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6)) {
                                    ForEach(values, id: \.self) { value in
                                        Button { icon = value; choosingIcon = false } label: {
                                            Text(value).font(.title2).frame(width: 40, height: 40)
                                                .background(value == icon ? OpenNotesStyle.accent.opacity(0.23) : .clear, in: Circle())
                                        }
                                    }
                                }
                            }
                        }.padding(20)
                    }.navigationTitle("Folder icon").navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { choosingIcon = false } } }
                }.presentationDetents([.medium, .large])
            }
            .onAppear { if let folder { name = folder.name; description = folder.description; icon = folder.icon; isPublic = folder.isPublic; isFavorite = folder.isFavorite } }
        }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
    }

    private func save() {
        var result = folder ?? Folder(name: "")
        result.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        result.description = description.trimmingCharacters(in: .whitespacesAndNewlines)
        result.icon = icon; result.isPublic = isPublic; result.isFavorite = isFavorite
        store.saveFolder(result); dismiss()
    }
}

struct FolderDetailView: View {
    @EnvironmentObject private var store: NotesStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var showingEditor = false
    @State private var showingFiler = false
    let id: UUID
    private var folder: Folder? { store.folders.first(where: { $0.id == id }) }
    private var notes: [Meeting] { store.meetings.filter { $0.folderIDs.contains(id) }.sorted { $0.createdAt > $1.createdAt } }

    var body: some View {
        Group {
            if let folder {
                ScrollView {
                    VStack(spacing: 22) {
                        VStack(spacing: 10) {
                            Text(folder.icon).font(.system(size: 43)).frame(width: 82, height: 82).background(OpenNotesStyle.raisedSurface(colorScheme), in: RoundedRectangle(cornerRadius: 25))
                            Text(folder.name).font(OpenNotesStyle.editorial(30)).multilineTextAlignment(.center).foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
                            Text(folder.description.isEmpty ? (folder.isPublic ? "Syncs to paired devices" : "Private folder") : folder.description).font(OpenNotesStyle.metadata(14)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme)).multilineTextAlignment(.center)
                        }.padding(.top, 22)
                        HStack(spacing: 10) {
                            NavigationLink { ChatView(scope: .folder(id)).environmentObject(store) } label: { Label("Chat with folder", systemImage: "sparkle") }.buttonStyle(OpenNotesPrimaryButtonStyle()).accessibilityIdentifier("folder.chat")
                            Button { showingFiler = true } label: { Image(systemName: "folder.badge.plus").font(.system(size: 16, weight: .semibold)).frame(width: 50, height: 50).background(OpenNotesStyle.raisedSurface(colorScheme), in: Circle()) }.accessibilityLabel("Add notes to folder").accessibilityIdentifier("folder.addNotes")
                        }
                        if folder.isPublic {
                            NavigationLink { FolderInvitationsView(folder: folder) } label: {
                                Label("Manage folder invitations", systemImage: "person.badge.plus")
                            }.accessibilityIdentifier("folder.invitations")
                        }
                        HStack { Text("NOTES").font(.system(size: 11, weight: .semibold)).tracking(1.2).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme)); Spacer(); Text("\(notes.count)").font(OpenNotesStyle.metadata(12)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme)) }.padding(.top, 6)
                        if notes.isEmpty {
                            VStack(spacing: 10) { Image(systemName: "doc.text").font(.system(size: 24)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme)); Text("No notes yet").font(OpenNotesStyle.editorial(21)); Text("Add notes here to keep related conversations together.").font(.system(size: 13)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme)).multilineTextAlignment(.center) }.frame(maxWidth: .infinity).padding(.vertical, 34).background(OpenNotesStyle.surface(colorScheme), in: RoundedRectangle(cornerRadius: 18)).accessibilityIdentifier("folder.notes")
                        } else {
                            VStack(spacing: 0) {
                                ForEach(notes) { note in
                                    NavigationLink { if [.draft, .paused, .recording].contains(note.status) { CaptureView(id: note.id) } else { MeetingView(id: note.id) } } label: { NoteFolderRow(meeting: note) }
                                    if note.id != notes.last?.id { Divider().overlay(OpenNotesStyle.separator).padding(.leading, 54) }
                                }
                            }.padding(.horizontal, 13).background(OpenNotesStyle.surface(colorScheme), in: RoundedRectangle(cornerRadius: 18))
                        }
                    }.padding(.horizontal, 18).padding(.bottom, 30)
                }.background(OpenNotesStyle.canvas(colorScheme))
                    .navigationTitle(folder.name).navigationBarTitleDisplayMode(.inline)
                    .toolbar(.visible, for: .navigationBar)
                    .toolbar { ToolbarItem(placement: .topBarTrailing) { Menu {
                        Button { var changed = folder; changed.isFavorite.toggle(); store.saveFolder(changed) } label: { Label(folder.isFavorite ? "Remove from favorites" : "Add to favorites", systemImage: folder.isFavorite ? "star.slash" : "star") }
                        Button { showingEditor = true } label: { Label("Folder settings", systemImage: "slider.horizontal.3") }
                    } label: { Image(systemName: "ellipsis").foregroundStyle(OpenNotesStyle.primaryText(colorScheme)) }.accessibilityLabel("Folder actions") } }
                    .sheet(isPresented: $showingEditor) { FolderEditorView(folder: folder).environmentObject(store) }
                    .sheet(isPresented: $showingFiler) { AddNotesToFolderView(folderID: id).environmentObject(store) }
            } else { ContentUnavailableView("Folder unavailable", systemImage: "folder") }
        }
    }
}

private struct NoteFolderRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let meeting: Meeting
    var body: some View {
        HStack(spacing: 13) {
            Image(systemName: "doc.text").font(.system(size: 16)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme)).frame(width: 38, height: 38).background(OpenNotesStyle.raisedSurface(colorScheme), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 4) { Text(meeting.displayTitle.isEmpty ? meeting.title : meeting.displayTitle).font(.system(size: 15, weight: .medium)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme)).lineLimit(1); Text(meeting.createdAt.formatted(date: .abbreviated, time: .shortened)).font(.system(size: 11)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme)) }
            Spacer(); Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme))
        }.padding(.vertical, 11).contentShape(Rectangle())
    }
}

struct FileMeetingView: View {
    @EnvironmentObject private var store: NotesStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    let meetingID: UUID
    @State private var selected = Set<UUID>()
    @State private var query = ""
    @State private var showingCreate = false
    private var folders: [Folder] { store.folders.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending } }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack { Image(systemName: "magnifyingglass").foregroundStyle(OpenNotesStyle.secondaryText(colorScheme)); TextField("Search folders", text: $query).accessibilityIdentifier("filing.search") }.padding(13).background(OpenNotesStyle.raisedSurface(colorScheme), in: RoundedRectangle(cornerRadius: 13)).padding(16)
                Button { showingCreate = true } label: { Label("Create new folder", systemImage: "folder.badge.plus").font(.system(size: 15, weight: .medium)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme)).frame(maxWidth: .infinity, alignment: .leading).padding(16) }.accessibilityIdentifier("filing.create")
                List {
                    ForEach(folders) { folder in
                        Button { if selected.contains(folder.id) { selected.remove(folder.id) } else { selected.insert(folder.id) } } label: {
                            HStack(spacing: 13) { Text(folder.icon).font(.system(size: 22)).frame(width: 36); Text(folder.name).foregroundStyle(OpenNotesStyle.primaryText(colorScheme)); Spacer(); Image(systemName: selected.contains(folder.id) ? "checkmark.circle.fill" : "circle").foregroundStyle(selected.contains(folder.id) ? OpenNotesStyle.accent : OpenNotesStyle.secondaryText(colorScheme)) }
                        }.listRowBackground(OpenNotesStyle.surface(colorScheme))
                    }
                }.listStyle(.plain).scrollContentBackground(.hidden)
            }.background(OpenNotesStyle.canvas(colorScheme)).navigationTitle("Add to folder").navigationBarTitleDisplayMode(.inline).toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { fileNote() }.fontWeight(.semibold).accessibilityIdentifier("filing.save") }
            }.sheet(isPresented: $showingCreate) { FolderEditorView(folder: nil).environmentObject(store) }
        }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible).onAppear { if let meeting = store.meeting(meetingID) { selected = Set(meeting.folderIDs) } }
    }

    private func fileNote() {
        guard store.meeting(meetingID) != nil else { dismiss(); return }
        store.update(meetingID) { $0.folderIDs = Array(selected) }
        dismiss()
    }
}

private struct AddNotesToFolderView: View {
    @EnvironmentObject private var store: NotesStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    let folderID: UUID
    @State private var query = ""
    @State private var selected = Set<UUID>()
    private var notes: [Meeting] { store.meetings.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.displayTitle.localizedCaseInsensitiveContains(query) }.sorted { $0.createdAt > $1.createdAt } }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack { Image(systemName: "magnifyingglass").foregroundStyle(OpenNotesStyle.secondaryText(colorScheme)); TextField("Search notes", text: $query).accessibilityIdentifier("folder.notesSearch") }.padding(13).background(OpenNotesStyle.raisedSurface(colorScheme), in: RoundedRectangle(cornerRadius: 13)).padding(16)
                List {
                    ForEach(notes) { note in
                        Button { if selected.contains(note.id) { selected.remove(note.id) } else { selected.insert(note.id) } } label: {
                            HStack(spacing: 12) { VStack(alignment: .leading, spacing: 4) { Text(note.displayTitle.isEmpty ? note.title : note.displayTitle).foregroundStyle(OpenNotesStyle.primaryText(colorScheme)).lineLimit(1); Text(note.createdAt.formatted(date: .abbreviated, time: .shortened)).font(.system(size: 11)).foregroundStyle(OpenNotesStyle.secondaryText(colorScheme)) }; Spacer(); Image(systemName: selected.contains(note.id) ? "checkmark.circle.fill" : "circle").foregroundStyle(selected.contains(note.id) ? OpenNotesStyle.accent : OpenNotesStyle.secondaryText(colorScheme)) }
                        }.listRowBackground(OpenNotesStyle.surface(colorScheme))
                    }
                }.listStyle(.plain).scrollContentBackground(.hidden)
            }.background(OpenNotesStyle.canvas(colorScheme)).navigationTitle("Add notes").navigationBarTitleDisplayMode(.inline).toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.fontWeight(.semibold).accessibilityIdentifier("folder.notesSave") }
            }.onAppear { selected = Set(store.meetings.filter { $0.folderIDs.contains(folderID) }.map(\.id)) }
        }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
    }

    private func save() {
        for meeting in store.meetings {
            let shouldContain = selected.contains(meeting.id)
            guard shouldContain != meeting.folderIDs.contains(folderID) else { continue }
            store.update(meeting.id) { value in
                value.folderIDs.removeAll { $0 == folderID }
                if shouldContain { value.folderIDs.append(folderID) }
            }
        }
        dismiss()
    }
}

import SwiftUI

struct MacLibraryView: View {
    @EnvironmentObject private var store: NotesStore
    @EnvironmentObject private var nav: MacNavigation
    let page: MacPage
    let index: MacLibraryIndex
    @Binding var directoryKey: String?
    @State private var anchor: UUID?
    @State private var filter = ""
    @State private var confirmingTrash = false
    @State private var addingToFolder: Folder?
    @State private var renaming: Meeting?

    private var folder: Folder? {
        if case .folder(let id) = page { return store.folders.first { $0.id == id } }
        return nil
    }
    private var directory: [MacLibraryIndex.Entry] { page == .people ? index.people : index.companies }
    private var isDirectory: Bool { page == .people || page == .companies }
    private var contact: MacLibraryIndex.Entry? { isDirectory ? directory.first { $0.id == directoryKey } : nil }
    private var title: String {
        switch page {
        case .allNotes: return "My notes"
        case .team: return "Team"
        case .trash: return "Trash"
        case .customerCalls: return "Customer calls"
        case .folder: return folder?.name ?? "Folder unavailable"
        case .people: return contact?.label ?? "People"
        case .companies: return contact?.label ?? "Companies"
        default: return "Notes"
        }
    }

    private var notes: [Meeting] {
        if page == .trash { return store.trashItems.sorted { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) } }
        let subset: [Meeting]
        switch page {
        case .folder(let id): subset = store.meetings.filter { $0.folderIDs.contains(id) }
        case .people, .companies:
            let ids = contact?.notes ?? []
            subset = store.meetings.filter { ids.contains($0.id) }
        case .customerCalls: subset = store.meetings.filter { index.customerCalls.contains($0.id) }
        case .team: return []
        default: subset = store.meetings
        }
        return subset.sorted { $0.createdAt > $1.createdAt }
    }

    var body: some View {
        let visible = notes
        let ids = visible.map(\.id)
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if page == .home {
                        MacComingUp { nav.openMeeting($0) }.padding(.bottom, 11)
                    } else { heading }
                    if page == .team { team }
                    else if isDirectory && contact == nil { directoryView }
                    else if visible.isEmpty { empty }
                    else { rows(visible, ids: ids) }
                }
                .frame(maxWidth: 624, alignment: .leading)
                .padding(.horizontal, 32).padding(.top, 27).padding(.bottom, 32)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: ids) { _, current in nav.selected.formIntersection(current) }
            if !nav.selected.isEmpty && page != .trash { bulkActions }
            else if page == .home || page == .allNotes || (folder != nil && !visible.isEmpty) {
                composer(scope: folder.map { .folder($0.id) } ?? .all, ids: [])
            } else if (isDirectory || page == .customerCalls) && !visible.isEmpty {
                composer(scope: .all, ids: Set(ids))
            }
        }
        .sheet(item: $renaming) { MacLibraryTitleEditor(original: $0) }
        .sheet(item: $addingToFolder) { destination in
            MacSourcePicker(title: "Add notes to " + destination.name, single: false, selected: []) { ids in
                guard store.folders.contains(where: { $0.id == destination.id }) else {
                    store.notice = "This folder is no longer available."
                    return
                }
                for id in ids {
                    store.update(id) { note in
                        if !note.folderIDs.contains(destination.id) { note.folderIDs.append(destination.id) }
                    }
                }
            }
        }
        .onExitCommand {
            if !nav.selected.isEmpty { nav.selected.removeAll() }
            else if contact != nil { directoryKey = nil }
        }
        .confirmationDialog("Move \(nav.selected.count) notes to Trash?", isPresented: $confirmingTrash, titleVisibility: .visible) {
            Button("Move to Trash", role: .destructive) {
                for id in nav.selected { store.trash(id) }
                nav.selected.removeAll()
            }
        } message: { Text("You can restore them for 30 days.") }
    }

    private func composer(scope: ChatScope, ids: Set<UUID>) -> some View {
        MacComposer(scope: scope, selection: ids, suggestion: "List recent todos")
            .frame(maxWidth: 672).padding(.horizontal, 22).padding(.bottom, 22)
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 10) {
            if contact != nil {
                Button {
                    nav.selected.removeAll()
                    directoryKey = nil
                } label: { Label(page == .people ? "People" : "Companies", systemImage: "chevron.left") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
            }
            HStack {
                if let folder { Text(folder.icon).font(.title2) }
                Text(title).font(.system(size: 27, design: .serif)).lineLimit(2)
                Spacer()
                if let folder {
                    Button("Add notes…") { addingToFolder = folder }
                    Button { nav.sheet = .editFolder(folder.id) } label: {
                        Image(systemName: "slider.horizontal.3").frame(width: 28, height: 28)
                    }.buttonStyle(.plain).help("Edit folder").accessibilityLabel("Edit folder")
                }
                if page == .allNotes || page == .team { Button("New folder") { nav.sheet = .newFolder } }
            }
            if page == .allNotes || isDirectory {
                HStack(spacing: 20) {
                    libraryTab("My notes", page: .allNotes)
                    libraryTab("Companies", page: .companies)
                    libraryTab("People", page: .people)
                    Spacer()
                }.overlay(alignment: .bottom) { Divider() }.padding(.top, 5)
            }
            Group {
                if page == .trash { Text("Deleted notes stay here for 30 days.") }
                if page == .customerCalls { Text("Based on titles mentioning customers, clients, demos, discovery, prospects or sales.") }
                if page == .companies && contact == nil { Text("Grouped by work email domain in your attendee lists.") }
                if let folder, !folder.description.isEmpty { Text(folder.description) }
            }.foregroundStyle(.secondary).font(.callout)
        }.padding(.bottom, 9)
    }

    private func libraryTab(_ name: String, page destination: MacPage) -> some View {
        let selected = page == destination
        return Button {
            directoryKey = nil
            nav.show(destination)
        } label: {
            Text(name).font(.system(size: 13, weight: .medium))
                .foregroundStyle(selected ? Color.primary : .secondary)
                .padding(.bottom, 9)
                .overlay(alignment: .bottom) { if selected { Capsule().fill(.primary).frame(height: 2) } }
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private func rows(_ notes: [Meeting], ids: [UUID]) -> some View {
        let calendar = Calendar.current
        let groups = Dictionary(grouping: notes) { note in
            calendar.startOfDay(for: page == .trash ? note.deletedAt ?? note.createdAt : note.createdAt)
        }
        ForEach(groups.keys.sorted(by: >), id: \.self) { day in
            Text(dayTitle(day)).font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
                .padding(.top, 23).padding(.bottom, 9)
            ForEach(groups[day] ?? []) { note in
                MacNoteRow(note: note, trashed: page == .trash, rename: { renaming = note }) { extend in
                    if extend, let anchor, let start = ids.firstIndex(of: anchor), let end = ids.firstIndex(of: note.id) {
                        nav.selected.formUnion(ids[min(start, end)...max(start, end)])
                    } else {
                        if !nav.selected.insert(note.id).inserted { nav.selected.remove(note.id) }
                        anchor = note.id
                    }
                }.padding(.horizontal, -9)
            }
        }
    }

    private func dayTitle(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        if calendar.isDate(date, equalTo: .now, toGranularity: .year) {
            return date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
        }
        return date.formatted(date: .long, time: .omitted)
    }

    private var bulkActions: some View {
        HStack(spacing: 16) {
            Button { nav.selected.removeAll() } label: { Image(systemName: "xmark") }.accessibilityLabel("Clear selection")
            Text("\(nav.selected.count) selected").fontWeight(.medium)
            Divider().frame(height: 17)
            Button { nav.beginChat(scope: .all, selection: nav.selected) } label: { Label("Chat", systemImage: "bubble.left") }
            Button { nav.sheet = .file(Array(nav.selected)) } label: { Label("Organize", systemImage: "folder") }
            Button { confirmingTrash = true } label: { Label("Trash", systemImage: "trash") }
        }.buttonStyle(.plain).padding(.horizontal, 20).frame(height: 48)
            .background(.regularMaterial, in: Capsule()).overlay(Capsule().strokeBorder(.primary.opacity(0.12)))
            .shadow(color: .black.opacity(0.12), radius: 10, y: 3).padding(.bottom, 24)
    }

    private var directoryView: some View {
        let entries = directory.filter { filter.isEmpty || $0.label.localizedStandardContains(filter) }
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(page == .people ? "Find a person" : "Find a company", text: $filter).textFieldStyle(.plain)
            }.padding(10).background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8)).padding(.vertical, 10)
            if entries.isEmpty {
                Text(!filter.isEmpty ? "No matches" : page == .people ? "Add attendees to a note or open a calendar event to see people here." : "Add a work email address to a meeting’s attendees to see its domain here.")
                    .foregroundStyle(.secondary).padding(.vertical)
            }
            ForEach(entries) { entry in
                Button { directoryKey = entry.id } label: {
                    HStack(spacing: 12) {
                        Image(systemName: page == .people ? "person" : "building.2").frame(width: 32, height: 32)
                            .background(.primary.opacity(0.06), in: Circle())
                        Text(entry.label).lineLimit(1)
                        Spacer()
                        Text(entry.notes.count == 1 ? "1 note" : "\(entry.notes.count) notes").foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                    }.frame(height: 42).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
    }

    private var team: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Workspace").font(.headline)
            Button { nav.show(.shared) } label: {
                Label("Shared folders, invitations and workspace notes", systemImage: "person.2")
            }
            Divider().padding(.vertical, 8)
            Text("Your synced folders").font(.headline)
            Text("These folders belong to you. Pairing syncs them across your devices. Other notebooks need an invitation to see published notes.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(store.folders.filter(\.isPublic).sortedForSidebar) { folder in
                Button { nav.show(.folder(folder.id)) } label: {
                    HStack { Text(folder.icon); Text(folder.name); Spacer(); Image(systemName: "chevron.right") }
                        .frame(height: 34).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }.padding(.top, 18)
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 10) {
            if page == .trash { Text("Trash is empty").foregroundStyle(.secondary) }
            else if page == .customerCalls { Text("No matching calls yet.").foregroundStyle(.secondary) }
            else if case .folder = page {
                Text("No notes in this folder").font(.headline)
                Text("Choose Add notes to file existing notes here, or start a new note in this folder.").foregroundStyle(.secondary)
            } else {
                Text("Your notes").font(.system(size: 21, design: .serif))
                Text("Start a note here or pair your iPhone to bring over existing notes.").foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button { nav.newNote(in: store) } label: { Label("New note", systemImage: "square.and.pencil").libraryPill() }
                    Button { nav.sheet = .sync } label: { Label("Pair iPhone", systemImage: "iphone").libraryPill() }
                    Button { nav.sheet = .importTranscript } label: { Label("Import transcript", systemImage: "square.and.arrow.down").libraryPill() }
                }.buttonStyle(.plain).padding(.top, 5)
            }
        }.padding(.top, 28)
    }
}

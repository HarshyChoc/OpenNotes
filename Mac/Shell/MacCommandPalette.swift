import SwiftUI

struct MacCommandPalette: View {
    @EnvironmentObject private var store: NotesStore
    @EnvironmentObject private var nav: MacNavigation
    @FocusState private var focused: Bool
    @State private var query = ""
    @State private var cursor = 0
    @State private var results: [Result] = []
    let index: MacLibraryIndex
    @Binding var directoryKey: String?

    private struct Result: Identifiable {
        let title: String
        let detail: String
        let icon: String
        let action: Action
        var id: Action { action }
    }

    private enum Action: Hashable {
        case page(MacPage), directory(MacPage, String), create, record, folder, settings, pair, transcript, toggleSidebar
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search notes, people, folders and commands", text: $query)
                    .textFieldStyle(.plain).focused($focused).accessibilityIdentifier("mac.search.query")
                    .onSubmit { if results.indices.contains(cursor) { run(results[cursor].action) } }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
                    .onKeyPress(.downArrow) { move(1); return .handled }
                Button("esc") { nav.searchPresented = false }.buttonStyle(.plain).font(.caption)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(.primary.opacity(0.09), in: RoundedRectangle(cornerRadius: 5))
            }.font(.system(size: 16)).padding(18)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        if results.isEmpty {
                            Text("No results for “\(query)”").foregroundStyle(.secondary).lineLimit(2).padding(32)
                        }
                        ForEach(Array(results.enumerated()), id: \.offset) { offset, result in
                            Button { run(result.action) } label: {
                                HStack(spacing: 11) {
                                    Image(systemName: result.icon).frame(width: 20).foregroundStyle(.secondary)
                                    Text(result.title).lineLimit(1)
                                    Spacer(minLength: 12)
                                    Text(result.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    if offset == cursor { Image(systemName: "return").font(.caption).foregroundStyle(.secondary) }
                                }.padding(.horizontal, 11).frame(height: 37).contentShape(Rectangle())
                            }.buttonStyle(.plain).id(offset)
                                .background(.primary.opacity(offset == cursor ? 0.1 : 0), in: RoundedRectangle(cornerRadius: 7))
                                .onContinuousHover { phase in
                                    if case .active = phase { cursor = offset }
                                }
                        }
                    }.padding(7)
                }
                .onChange(of: cursor) { _, index in proxy.scrollTo(index) }
                .onChange(of: query) { _, _ in refresh(); proxy.scrollTo(0, anchor: .top) }
            }
            Divider()
            HStack(spacing: 12) {
                Text("↑↓  Navigate")
                Text("↵  Open")
                Spacer()
                Text("⌘K")
            }.foregroundStyle(.secondary).font(.caption).padding(.horizontal, 17).frame(height: 33)
        }
        .frame(width: 560).frame(maxHeight: 460)
        .background(Color.libraryCanvas, in: RoundedRectangle(cornerRadius: 15))
        .clipShape(RoundedRectangle(cornerRadius: 15))
        .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(.primary.opacity(0.12)))
        .shadow(color: .black.opacity(0.36), radius: 36, y: 12)
        .onAppear { focused = true; refresh() }
        .onExitCommand { nav.searchPresented = false }
        .onReceive(store.$meetings.dropFirst()) { _ in
            Task { @MainActor in refresh() }
        }
    }

    private func move(_ amount: Int) {
        guard !results.isEmpty else { return }
        cursor = (cursor + amount + results.count) % results.count
    }

    private func refresh() {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var matches: [Result] = []
        let notes = store.meetings.sorted { $0.createdAt > $1.createdAt }
        for note in notes {
            if let hit = MacLibraryIndex.match(note, query: term) {
                let date = note.createdAt.formatted(date: .abbreviated, time: .omitted)
                matches.append(Result(title: note.displayTitle, detail: hit + " · " + date, icon: "doc.text", action: .page(.meeting(note.id))))
                if term.isEmpty && matches.count == 5 { break }
            }
        }
        func include(_ title: String) -> Bool { term.isEmpty || title.localizedStandardContains(term) }
        let commands: [(String, String, Action)] = [
            ("New note", "square.and.pencil", .create), ("Start recording", "waveform", .record),
            ("New folder", "folder.badge.plus", .folder), ("Import transcript", "square.and.arrow.down", .transcript),
            ("Home", "house", .page(.home)), ("My notes", "doc.text", .page(.allNotes)),
            ("Chat", "bubble.left", .page(.chat)), ("Recipes", "book.closed", .page(.recipes)),
            ("People", "person.2", .page(.people)), ("Companies", "building.2", .page(.companies)),
            ("Customer calls", "phone", .page(.customerCalls)), ("Shared with me", "person.2", .page(.shared)),
            ("Team", "person.3", .page(.team)), ("Trash", "trash", .page(.trash)),
            ("Connect", "link", .page(.connect)), ("Pair iPhone and sync", "iphone", .pair),
            ("Settings", "gearshape", .settings), ("Toggle sidebar", "sidebar.left", .toggleSidebar)
        ]
        for (title, icon, action) in commands where include(title) {
            matches.append(Result(title: title, detail: "Command", icon: icon, action: action))
        }
        for folder in store.folders.sortedForSidebar where include(folder.name) || folder.description.localizedStandardContains(term) {
            matches.append(Result(title: folder.name, detail: "Folder", icon: "folder", action: .page(.folder(folder.id))))
        }
        if !term.isEmpty {
            for person in index.people where include(person.label) {
                matches.append(Result(title: person.label, detail: "Person", icon: "person", action: .directory(.people, person.id)))
            }
            for company in index.companies where include(company.label) {
                matches.append(Result(title: company.label, detail: "Company", icon: "building.2", action: .directory(.companies, company.id)))
            }
            // Rank names and commands ahead of deep transcript-only matches.
            func rank(_ result: Result) -> Int {
                if result.title.localizedCaseInsensitiveCompare(term) == .orderedSame { return 0 }
                return include(result.title) ? 1 : 2
            }
            matches.sort { rank($0) < rank($1) }
        }
        results = matches
        cursor = 0
    }

    private func run(_ action: Action) {
        nav.searchPresented = false
        directoryKey = nil
        switch action {
        case .page(.meeting(let id)): nav.openMeeting(id)
        case .page(let page): nav.show(page)
        case .directory(let page, let key): directoryKey = key; nav.show(page)
        case .create: nav.newNote(in: store)
        case .record: nav.newNote(in: store, record: true)
        case .folder: nav.sheet = .newFolder
        case .settings: nav.sheet = .settings
        case .pair: nav.sheet = .sync
        case .transcript: nav.sheet = .importTranscript
        case .toggleSidebar: nav.sidebarVisible.toggle()
        }
    }
}

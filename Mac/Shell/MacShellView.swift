import SwiftUI

extension Color {
    static let libraryCanvas = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 40/255, alpha: 1) : NSColor(white: 0.99, alpha: 1)
    })
    static let libraryRail = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 33/255, alpha: 1) : NSColor(white: 0.95, alpha: 1)
    })
}

struct MacShellView: View {
    @EnvironmentObject private var store: NotesStore
    @EnvironmentObject private var nav: MacNavigation
    @State private var index = MacLibraryIndex()
    @State private var directoryKey: String?
    @State private var inviting = false

    var body: some View {
        ZStack(alignment: .top) {
            HStack(spacing: 0) {
                if nav.sidebarVisible {
                    MacSidebar(directoryKey: $directoryKey).frame(width: 192)
                    Rectangle().fill(.primary.opacity(0.045)).frame(width: 1)
                }
                VStack(spacing: 0) {
                    if case .meeting(let id) = nav.page {
                        MacMeetingView(id: id).id(id)
                    } else {
                        topBar
                        page.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .disabled(nav.searchPresented)
            .accessibilityHidden(nav.searchPresented)
            if nav.searchPresented {
                Color.black.opacity(0.35).onTapGesture { nav.searchPresented = false }
                MacCommandPalette(index: index, directoryKey: $directoryKey)
                    .padding(.top, 76).padding(.bottom, 36)
            }
        }
        .background(Color.libraryCanvas)
        .ignoresSafeArea(.container, edges: .top)
        .sheet(isPresented: $inviting) { MacInvitationPicker() }
        .onReceive(store.$meetings) { index = MacLibraryIndex($0) }
        .onChange(of: nav.page) { _, page in
            if page != .people && page != .companies { directoryKey = nil }
        }
    }

    @ViewBuilder private var page: some View {
        switch nav.page {
        case .shared: MacSharedView()
        case .connect: MacSyncView()
        case .chat: MacChatView()
        case .recipes: MacRecipesView()
        default:
            MacLibraryView(page: nav.page, index: index, directoryKey: $directoryKey)
                .id(nav.page)
        }
    }

    private func newNote() {
        // newDraft can return an existing active recording. Never silently file it.
        guard case .folder(let folderID) = nav.page, store.folders.contains(where: { $0.id == folderID }) else {
            nav.newNote(in: store)
            return
        }
        let existing = Set(store.meetings.map(\.id))
        nav.newNote(in: store)
        if case .meeting(let id) = nav.page, !existing.contains(id) {
            store.update(id) { $0.folderIDs.append(folderID) }
        }
    }

    private var topBar: some View {
        HStack(spacing: 9) {
            if !nav.sidebarVisible {
                Spacer().frame(width: 70)
                SidebarControls()
            }
            if nav.page != .home {
                Button { nav.back() } label: {
                    Image(systemName: "chevron.left").frame(width: 24, height: 24).contentShape(Rectangle())
                }.help("Back").accessibilityLabel("Back")
            }
            Spacer()
            if let id = store.activeID {
                Button { nav.openMeeting(id) } label: {
                    Label("Recording", systemImage: "waveform").foregroundStyle(.red)
                }.help("Return to the recording")
            }
            Button {
                if nav.selected.count == 1, let id = nav.selected.first { nav.sheet = .share(id) }
                else { inviting = true }
            } label: {
                Label("Invite", systemImage: "person.badge.plus").libraryPill()
            }.help(nav.selected.count == 1 ? "Invite people to this note" : "Invite people to a folder")
                .accessibilityIdentifier("mac.invite")
            Button(action: newNote) {
                Label("New note", systemImage: "square.and.pencil").libraryPill()
            }.help("New note (⌘N)").accessibilityIdentifier("mac.newNote")
        }
        .buttonStyle(.plain).font(.system(size: 13, weight: .medium))
        .padding(.horizontal, 15).frame(height: 48)
    }
}

private struct MacInvitationPicker: View {
    @EnvironmentObject private var store: NotesStore
    @EnvironmentObject private var nav: MacNavigation
    @Environment(\.dismiss) private var dismiss
    @State private var destination: UUID?
    @State private var editing: Folder?
    @State private var creating = false

    var body: some View {
        let synced = store.folders.filter(\.isPublic).sortedForSidebar
        let local = store.folders.filter { !$0.isPublic }.sortedForSidebar
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                if destination != nil {
                    Button { destination = nil } label: { Image(systemName: "chevron.left") }
                        .buttonStyle(.plain).accessibilityLabel("Choose another folder")
                }
                Text(synced.first(where: { $0.id == destination })?.name ?? "Invite to a folder")
                    .font(.system(size: 22, design: .serif)).lineLimit(1)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(19)
            Divider()
            if let folder = synced.first(where: { $0.id == destination }) {
                FolderInvitationsView(folder: folder).id(folder.id).formStyle(.grouped)
            } else {
                Form {
                    Section("Choose a synced folder") {
                        if synced.isEmpty {
                            Text("Enable sync in a folder’s settings, then sync your notebook in Connect. Return here to create an invitation code.")
                                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        ForEach(synced) { folder in
                            Button { destination = folder.id } label: {
                                HStack {
                                    Text(folder.icon)
                                    Text(folder.name)
                                    Spacer()
                                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                        Button("New folder…") { creating = true }
                        Button("Open Connect") { dismiss(); nav.show(.connect) }
                    }
                    if !local.isEmpty {
                        Section("On this Mac") {
                            ForEach(local) { folder in
                                HStack {
                                    Text(folder.icon)
                                    Text(folder.name)
                                    Spacer()
                                    Button("Folder settings…") { editing = folder }
                                }
                            }
                        }
                    }
                    Section {
                        Text("To invite someone to a single note, select that note in the library and choose Invite.")
                            .foregroundStyle(.secondary).font(.callout)
                    }
                }.formStyle(.grouped)
            }
        }
        .frame(width: 520, height: 490)
        .onAppear {
            if case .folder(let id) = nav.page, synced.contains(where: { $0.id == id }) { destination = id }
        }
        .sheet(item: $editing) { MacFolderEditor(folderID: $0.id) }
        .sheet(isPresented: $creating) { MacFolderEditor(folderID: nil) }
    }
}

extension View {
    func libraryPill() -> some View {
        padding(.horizontal, 12).frame(height: 29)
            .background(.primary.opacity(0.025), in: Capsule())
            .overlay(Capsule().strokeBorder(.primary.opacity(0.16)))
            .contentShape(Capsule())
    }
}

private struct SidebarControls: View {
    @EnvironmentObject private var nav: MacNavigation
    var body: some View {
        HStack(spacing: 7) {
            Button { nav.sidebarVisible.toggle() } label: {
                Image(systemName: "sidebar.left").frame(width: 24, height: 24).contentShape(Rectangle())
            }.accessibilityLabel("Toggle sidebar").help("Toggle sidebar")
            Button { nav.searchPresented = true } label: {
                Image(systemName: "magnifyingglass").frame(width: 24, height: 24).contentShape(Rectangle())
            }.accessibilityLabel("Search").help("Search (⌘K)").accessibilityIdentifier("mac.search")
        }.buttonStyle(.plain).font(.system(size: 14)).foregroundStyle(.secondary)
    }
}

private struct MacSidebar: View {
    @EnvironmentObject private var store: NotesStore
    @EnvironmentObject private var nav: MacNavigation
    @AppStorage("opennotes.profile.name") private var name = ""
    @AppStorage("mac.sidebar.recents") private var recents = false
    @AppStorage("mac.sidebar.folders") private var folders = true
    @AppStorage("mac.sidebar.team") private var team = false
    @Binding var directoryKey: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack { Spacer(); SidebarControls() }.padding(.trailing, 14).frame(height: 48)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    link("Home", "house", .home, "home")
                    link("Shared with me", "person.2", .shared, "shared")
                    link("Chat", "bubble.left", .chat, "chat", disclosure: $recents)
                    if recents { recentThreads }
                    link("Connect", "link", .connect, "connect")
                    HStack {
                        Text("Spaces").font(.system(size: 12, weight: .medium))
                        Spacer()
                        Button { nav.sheet = .newFolder } label: {
                            Image(systemName: "plus").frame(width: 22, height: 22).contentShape(Rectangle())
                        }.help("New folder").accessibilityLabel("New folder").accessibilityIdentifier("mac.folder.new")
                    }.foregroundStyle(.secondary).padding(.leading, 10).padding(.trailing, 5).padding(.top, 22)
                    link("My notes", "doc.text", .allNotes, "allNotes", disclosure: $folders)
                        .contextMenu { Button("New folder…") { nav.sheet = .newFolder } }
                    if folders {
                        ForEach(store.folders.sortedForSidebar) { folder in folderLink(folder) }
                        if store.folders.isEmpty {
                            Button { nav.sheet = .newFolder } label: {
                                Label("New folder", systemImage: "plus").foregroundStyle(.secondary)
                                    .padding(.leading, 29).frame(height: 27)
                            }
                        }
                    }
                    link("Team", "person.2.crop.square.stack", .team, "team", disclosure: $team)
                    if team {
                        Button { nav.show(.shared) } label: {
                            Label("Workspace", systemImage: "rectangle.stack")
                                .padding(.leading, 27).frame(height: 28)
                        }
                        ForEach(store.folders.filter(\.isPublic).sortedForSidebar) { folder in folderLink(folder) }
                    }
                }.padding(.horizontal, 9).padding(.vertical, 8)
            }.scrollIndicators(.hidden)
            footer
        }
        .font(.system(size: 13)).buttonStyle(.plain)
        .background(Color.libraryRail)
    }

    private var recentThreads: some View {
        let threads = store.threads.sorted {
            if $0.pinned != $1.pinned { return $0.pinned }
            return $0.updatedAt > $1.updatedAt
        }
        return VStack(alignment: .leading, spacing: 1) {
            if threads.isEmpty {
                Text("No recent chats").foregroundStyle(.secondary).padding(.vertical, 5)
            }
            ForEach(threads.prefix(6)) { thread in
                Button { nav.beginChat(scope: thread.scope, threadID: thread.id) } label: {
                    HStack(spacing: 4) {
                        if thread.pinned { Image(systemName: "pin.fill").font(.caption2) }
                        Text(thread.title).lineLimit(1)
                    }.frame(maxWidth: .infinity, alignment: .leading).frame(height: 26).contentShape(Rectangle())
                }.help(thread.title)
            }
        }.font(.system(size: 12)).padding(.leading, 32).padding(.trailing, 5)
    }

    private func folderLink(_ folder: Folder) -> some View {
        SidebarHighlight(selected: nav.page == .folder(folder.id)) {
            Button { nav.show(.folder(folder.id)) } label: {
                HStack(spacing: 7) {
                    if folder.icon == "📁" { Image(systemName: "folder").foregroundStyle(.secondary) }
                    else { Text(folder.icon) }
                    Text(folder.name).lineLimit(1)
                    Spacer(minLength: 0)
                    if folder.isFavorite { Image(systemName: "star.fill").font(.system(size: 9)).foregroundStyle(.secondary) }
                }.padding(.leading, 25).padding(.trailing, 10).frame(height: 28).contentShape(Rectangle())
            }.help(folder.name)
        }.contextMenu {
            Button("Edit folder…") { nav.sheet = .editFolder(folder.id) }
            Button(folder.isFavorite ? "Remove from favorites" : "Add to favorites") {
                var changed = folder
                changed.isFavorite.toggle()
                store.saveFolder(changed)
            }
            Button("Chat with folder") { nav.beginChat(scope: .folder(folder.id)) }
        }
    }

    private func link(_ title: String, _ icon: String, _ page: MacPage, _ identifier: String, disclosure: Binding<Bool>? = nil) -> some View {
        SidebarHighlight(selected: nav.page == page) {
            HStack(spacing: 0) {
                Button {
                    directoryKey = nil
                    nav.show(page)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: icon).font(.system(size: 14)).frame(width: 19)
                        Text(title).lineLimit(1)
                        Spacer(minLength: 0)
                    }.padding(.leading, 8).frame(height: 32).contentShape(Rectangle())
                }.accessibilityIdentifier("mac.sidebar." + identifier)
                if let disclosure {
                    Button { disclosure.wrappedValue.toggle() } label: {
                        Image(systemName: disclosure.wrappedValue ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                            .frame(width: 29, height: 30).contentShape(Rectangle())
                    }.accessibilityLabel((disclosure.wrappedValue ? "Collapse " : "Expand ") + title)
                }
            }
        }
    }

    private var footer: some View {
        VStack(spacing: 10) {
            HStack {
                utility("Recipes", "book.closed") { nav.show(.recipes) }
                Spacer()
                Menu {
                    Button("Customer calls") { directoryKey = nil; nav.show(.customerCalls) }
                    Button("People") { directoryKey = nil; nav.show(.people) }
                    Button("Companies") { directoryKey = nil; nav.show(.companies) }
                } label: { Image(systemName: "square.grid.2x2").frame(width: 26, height: 26) }
                    .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize().help("Views").accessibilityLabel("Views")
                Spacer()
                utility("Start recording", "waveform") { nav.newNote(in: store, record: true) }
                Spacer()
                utility("Trash", "trash") { nav.show(.trash) }
            }.foregroundStyle(.secondary).font(.system(size: 15)).padding(.horizontal, 7)
            Divider()
            Menu {
                Button("Settings…") { nav.sheet = .settings }
                Button("Devices & sync…") { nav.sheet = .sync }
                Button("Shared with me") { nav.show(.shared) }
                Divider()
                Button("Import transcript…") { nav.sheet = .importTranscript }
            } label: {
                HStack(spacing: 9) {
                    Text(name.isEmpty ? "O" : String(name.prefix(1)).uppercased())
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(Color(white: 0.15))
                        .frame(width: 26, height: 26).background(Color(red: 0.78, green: 0.83, blue: 0.65), in: Circle())
                    Text(name.isEmpty ? "My workspace" : name).fontWeight(.medium).lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.secondary)
                }.padding(.horizontal, 5).frame(height: 32).contentShape(Rectangle())
            }
            .menuIndicator(.hidden).menuStyle(.button).buttonStyle(.plain)
            .accessibilityLabel("Workspace and settings")
            .accessibilityValue(name.isEmpty ? "My workspace" : name)
            .accessibilityIdentifier("mac.workspace")
        }.padding(.horizontal, 12).padding(.bottom, 13).padding(.top, 9)
    }

    private func utility(_ name: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).frame(width: 26, height: 26).contentShape(Rectangle()) }
            .accessibilityLabel(name).help(name)
    }
}

private struct SidebarHighlight<Content: View>: View {
    var selected: Bool
    @ViewBuilder let content: () -> Content
    @State private var hovered = false
    var body: some View {
        content().background(.primary.opacity(selected ? 0.095 : hovered ? 0.055 : 0), in: RoundedRectangle(cornerRadius: 7))
            .onHover { hovered = $0 }
    }
}

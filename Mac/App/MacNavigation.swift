import SwiftUI

enum MacPage: Hashable {
    case home, shared, chat, connect, recipes, allNotes, team, people, companies, customerCalls, trash
    case folder(UUID), meeting(UUID)
}

enum MacSheet: Hashable, Identifiable {
    case settings, sync, newFolder, importTranscript
    case share(UUID), editFolder(UUID), file([UUID])
    var id: Self { self }
}

@MainActor final class MacNavigation: ObservableObject {
    @Published var page: MacPage = .home
    @Published var sidebarVisible = true
    @Published var searchPresented = false
    @Published var selected: Set<UUID> = []
    @Published var focusTurnID: UUID?
    @Published var focusPrivateNotes = false
    @Published var sheet: MacSheet?
    @Published var chatScope: ChatScope = .all
    @Published var chatSelection: Set<UUID> = []
    @Published var draftPrompt = ""
    @Published var selectedThreadID: UUID?
    @Published var chatRequestID = UUID()

    private var history: [MacPage] = []
    private var librarySidebar = true

    func show(_ destination: MacPage) {
        searchPresented = false
        selected.removeAll()
        if page != destination {
            if destination == .home { history.removeAll() }
            else {
                history.append(page)
                if history.count > 50 { history.removeFirst() }
            }
            move(to: destination)
        }
    }

    private func move(to destination: MacPage) {
        if case .meeting = page { sidebarVisible = librarySidebar }
        if case .meeting = destination {
            librarySidebar = sidebarVisible
            sidebarVisible = false
        }
        focusTurnID = nil
        focusPrivateNotes = false
        page = destination
    }

    func back() {
        searchPresented = false
        selected.removeAll()
        move(to: history.popLast() ?? .home)
    }

    func openMeeting(_ id: UUID, turnID: UUID? = nil) {
        show(.meeting(id))
        focusPrivateNotes = false
        focusTurnID = turnID
    }

    func newNote(in store: NotesStore, event: AgendaEvent? = nil, record: Bool = false) {
        let id = store.newDraft(event: event)
        openMeeting(id)
        if record { Task { await store.startCapture(id) } }
    }

    func beginChat(scope: ChatScope, selection: Set<UUID> = [], prompt: String = "", threadID: UUID? = nil) {
        chatScope = scope
        chatSelection = selection
        draftPrompt = prompt
        selectedThreadID = threadID
        chatRequestID = UUID()
        show(.chat)
    }

    func resetForNotebookChange() {
        sheet = nil
        beginChat(scope: .all)
        show(.home)
    }
}

import AppKit
import SwiftUI
import EventKit
import UserNotifications

@main struct OpenNotesMacApp: App {
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) var delegate
    private let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil || NSClassFromString("XCTestCase") != nil

    var body: some Scene {
        Window("OpenNotes", id: "notebook") {
            if isTestHost {
                Color.clear.frame(width: 1, height: 1)
            } else {
                MacNotebookWindow()
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1200, height: 840)
        .commands { MacNotebookCommands() }
    }
}

@MainActor final class MacAppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    static let notificationOpened = Notification.Name("OpenNotesNotificationOpened")
    static var pendingMeeting: UUID?
    static var pendingEvent: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        UNUserNotificationCenter.current().delegate = self
        NSWindow.allowsAutomaticWindowTabbing = false
        NSApp.activate(ignoringOtherApps: true)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let fields = response.notification.request.content.userInfo
        let event = fields["eventID"] as? String
        let id = (fields["completedMeeting"] as? String).flatMap(UUID.init(uuidString:))
        DispatchQueue.main.async {
            defer { completionHandler() }
            Self.pendingEvent = event
            Self.pendingMeeting = id
            NotificationCenter.default.post(name: Self.notificationOpened, object: nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

private struct MacNotebookWindow: View {
    @StateObject private var store = NotesStore()
    @StateObject private var nav = MacNavigation()
    @StateObject private var indicator = MacRecordingIndicator()
    @AppStorage("opennotes.theme") private var theme = "dark"
    @AppStorage("opennotes.meetingNotifications") private var reminders = false
    @Environment(\.openWindow) private var openWindow
    @Environment(\.scenePhase) private var phase
    @State private var initialized = false

    var body: some View {
        MacShellView()
            .frame(minWidth: 960, minHeight: 640)
            .ignoresSafeArea(.container, edges: .top)
            .modifier(NotebookAutoSync())
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !store.gatewayStatus.hasPrefix("Connected") && store.gatewayStatus != "Connection has not been checked." {
                    HStack(spacing: 12) {
                        Image(systemName: "icloud.slash")
                        Text(store.gatewayStatus).lineLimit(2)
                        Spacer()
                        Button("Retry") { Task { await MacLocalGateway.connect(store) } }
                        Button("Settings…") { nav.sheet = .settings }
                    }
                    .font(.callout).padding(.horizontal, 16).padding(.vertical, 8).background(.bar)
                }
            }
            .sheet(item: $nav.sheet) { sheet in
                Group {
                    switch sheet {
                    case .settings: MacSettingsView()
                    case .sync: MacSyncView(asSheet: true)
                    case .newFolder: MacFolderEditor(folderID: nil)
                    case .editFolder(let id): MacFolderEditor(folderID: id)
                    case .file(let ids): MacFilingView(meetingIDs: ids)
                    case .share(let id): MacShareView(meetingID: id)
                    case .importTranscript: MacTranscriptImportView()
                    }
                }.environmentObject(store).environmentObject(nav)
            }
            .preferredColorScheme(theme == "dark" ? .dark : theme == "light" ? .light : nil)
            .environmentObject(store).environmentObject(nav)
            .focusedSceneObject(nav).focusedSceneObject(store)
            .onOpenURL { url in
                guard url.scheme == "opennotes-mac" else { return }
                if url.host == "new" { nav.newNote(in: store) }
                if url.host == "meeting", let id = UUID(uuidString: url.lastPathComponent) {
                    if store.meeting(id) != nil { nav.openMeeting(id) }
                    else { store.notice = "This note is unavailable in the current notebook. Check Devices & sync." }
                }
            }
            .task {
                guard !initialized else { return }
                initialized = true
                await store.recoverInterruptedDurations()
                store.expireTrash()
                await store.refreshCalendar()
                presentPendingNotification()
                await MacLocalGateway.connect(store)
            }
            .onChange(of: store.activeID) { _, id in
                indicator.update(id: id, store: store) {
                    openWindow(id: "notebook")
                    if let id = store.activeID { nav.openMeeting(id) }
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
            .onChange(of: store.notebookDirectory) { _, _ in nav.resetForNotebookChange() }
            .onChange(of: reminders) { _, _ in Task { await store.refreshCalendar() } }
            .onReceive(NotificationCenter.default.publisher(for: MacAppDelegate.notificationOpened)) { _ in presentPendingNotification() }
            .onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged)) { _ in Task { await store.refreshCalendar() } }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in store.pauseCapture() }
            .onChange(of: phase) { _, next in
                if next == .active && initialized { store.expireTrash(); Task { await store.refreshCalendar() } }
            }
            .alert("OpenNotes", isPresented: Binding(get: { store.notice != nil && nav.sheet == nil }, set: { if !$0 { store.notice = nil } })) {
                Button("OK") { store.notice = nil }
            } message: { Text(store.notice ?? "") }
    }

    private func presentPendingNotification() {
        if let id = MacAppDelegate.pendingMeeting {
            MacAppDelegate.pendingMeeting = nil
            if store.meeting(id) != nil { nav.openMeeting(id) }
        }
        if let event = MacAppDelegate.pendingEvent {
            MacAppDelegate.pendingEvent = nil
            if let selected = store.agenda.first(where: { $0.id == event }) {
                nav.newNote(in: store, event: selected)
            }
        }
    }
}

private struct MacNotebookCommands: Commands {
    @FocusedObject private var store: NotesStore?
    @FocusedObject private var nav: MacNavigation?
    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Note") { if let store { nav?.newNote(in: store) } }
                .keyboardShortcut("n")
            Button("New Meeting Note") { if let store { nav?.newNote(in: store) } }
                .keyboardShortcut("n", modifiers: [.shift, .command])
            Button("Start Recording") { if let store { nav?.newNote(in: store, record: true) } }
                .keyboardShortcut("r", modifiers: [.option, .command])
            Button("Import Transcript…") { nav?.sheet = .importTranscript }
                .keyboardShortcut("i", modifiers: [.shift, .command])
            Button("New Folder…") { nav?.sheet = .newFolder }
        }
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { nav?.sheet = .settings }.keyboardShortcut(",")
        }
        CommandMenu("Notebook") {
            Button("Search…") { nav?.searchPresented = true }.keyboardShortcut("k")
            Button("Back") { nav?.back() }.keyboardShortcut("[")
            Button("Home") { nav?.show(.home) }.keyboardShortcut("1")
            Button("New Chat") { nav?.beginChat(scope: .all) }.keyboardShortcut("j")
            Button("Recipes") { nav?.show(.recipes) }.keyboardShortcut("r", modifiers: [.shift, .command])
            Button("Toggle Sidebar") { nav?.sidebarVisible.toggle() }.keyboardShortcut("s", modifiers: [.control, .command])
            Divider()
            Button("Devices & Sync…") { nav?.sheet = .sync }
            Button("Sync Now") {
                if let store { Task { await NotebookSync.shared.run(store) } }
            }.keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(store == nil || UserDefaults.standard.string(forKey: SyncPreferences.autoKey) != store?.gatewayURL)
        }
    }
}

@MainActor private final class MacRecordingIndicator: NSObject, ObservableObject {
    private var item: NSStatusItem?
    private var openNote: (() -> Void)?
    private weak var store: NotesStore?
    func update(id: UUID?, store: NotesStore, openNote: @escaping () -> Void) {
        if let item { NSStatusBar.system.removeStatusItem(item) }
        item = nil
        self.openNote = nil
        guard let id else { return }
        self.store = store
        self.openNote = openNote
        let indicator = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        indicator.button?.image = NSImage(systemSymbolName: "waveform.circle.fill", accessibilityDescription: "OpenNotes is recording")
        indicator.button?.contentTintColor = .systemRed
        indicator.button?.toolTip = "OpenNotes is recording"
        let menu = NSMenu()
        menu.addItem(withTitle: store.meeting(id)?.displayTitle ?? "Show recording", action: #selector(reveal), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Pause recording", action: #selector(pause), keyEquivalent: "").target = self
        menu.addItem(withTitle: "End and generate notes", action: #selector(finish), keyEquivalent: "").target = self
        indicator.menu = menu
        item = indicator
    }
    @objc private func reveal() { openNote?() }
    @objc private func pause() { store?.pauseCapture() }
    @objc private func finish() {
        guard let store, let id = store.activeID else { return }
        Task { await store.finish(id) }
    }
}

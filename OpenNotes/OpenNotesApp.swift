import SwiftUI
import UserNotifications
import EventKit

@MainActor final class NotificationRouter: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    static var pendingEvent: String?
    static var pendingMeeting: UUID?
    static var desktopRequested = false
    static let openEvent = Notification.Name("OpenNotesOpenEvent")
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        DeviceShortcutRouter.install()
        UNUserNotificationCenter.current().delegate = self
        return true
    }
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = DeviceShortcutSceneDelegate.self
        if let shortcut = options.shortcutItem { DeviceShortcutRouter.receive(shortcut) }
        return configuration
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        let data = response.notification.request.content.userInfo
        let event = data["eventID"] as? String
        let meeting = (data["completedMeeting"] as? String).flatMap(UUID.init(uuidString:))
        let desktop = data["openDesktopCompanion"] as? Bool == true
        DispatchQueue.main.async {
            defer { completionHandler() }
            guard event != nil || meeting != nil || desktop else { return }
            Self.pendingEvent = event
            Self.pendingMeeting = meeting
            Self.desktopRequested = desktop
            NotificationCenter.default.post(name: Self.openEvent, object: nil)
        }
    }
}

@main struct OpenNotesApp: App {
    @UIApplicationDelegateAdaptor(NotificationRouter.self) var appDelegate
    @StateObject private var store = NotesStore()
    @Environment(\.scenePhase) private var phase
    @AppStorage("opennotes.theme") private var theme = "auto"
    @AppStorage("opennotes.meetingNotifications") private var reminders = false
    @State private var shortcut: DeviceShortcutRouter.Target?
    @State private var desktop = false
    @State private var keyboardRequest: KeyboardRequest?
    @State private var presentedKeyboardID: UUID?
    private struct KeyboardRequest: Identifiable { let id: UUID }

    var body: some Scene {
        WindowGroup {
            HomeView().modifier(NotebookAutoSync()).environmentObject(store)
                .preferredColorScheme(theme == "light" ? .light : theme == "dark" ? .dark : nil)
                .onOpenURL(perform: open)
                .task {
                    await store.recoverInterruptedDurations()
                    await DeviceExperienceCoordinator.reconcileAfterLaunch(activeID: store.activeID)
                    WatchCaptureBridge.shared.start { url, title, date in
                        Task { @MainActor in
                            if await store.importWatchRecording(audioURL: url, title: title, startedAt: date) {
                                let inbox = WatchCaptureInbox()
                                if let item = inbox.items.first(where: { $0.fileName == url.lastPathComponent }) { inbox.remove(item) }
                            }
                        }
                    }
                    await refresh()
                }
                .onChange(of: phase) { _, newPhase in if newPhase == .active { Task { await refresh() } } }
                .onReceive(NotificationCenter.default.publisher(for: DeviceShortcutRouter.requested)) { _ in shortcut = DeviceShortcutRouter.consume() }
                .onReceive(NotificationCenter.default.publisher(for: StartOpenNotesCaptureIntent.requested)) { _ in startRequestedNote() }
                .onChange(of: reminders) { _, _ in Task { await store.refreshCalendar() } }
                .onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged)) { _ in Task { await store.refreshCalendar() } }
                .onReceive(NotificationCenter.default.publisher(for: NotificationRouter.openEvent)) { _ in Task { await refresh() } }
                .sheet(item: $shortcut) { target in
                    NavigationStack { SupportDiagnosticsView(focus: target).toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { shortcut = nil } } } }.environmentObject(store)
                }
                .sheet(isPresented: $desktop) {
                    NavigationStack { DesktopCompanionView().toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { desktop = false } } } }.environmentObject(store)
                }
                .sheet(item: $keyboardRequest) { req in KeyboardDictationView(requestID: req.id).environmentObject(store) }
                .alert("OpenNotes", isPresented: Binding(get: { store.notice != nil }, set: { if !$0 { store.notice = nil } })) {
                    Button("OK") { store.notice = nil }
                } message: { Text(store.notice ?? "") }
        }
    }

    @MainActor private func refresh() async {
        store.expireTrash()
        startRequestedNote()
        if let route = DeviceShortcutRouter.consume() { shortcut = route }
        if NotificationRouter.desktopRequested { NotificationRouter.desktopRequested = false; desktop = true }
        await store.refreshCalendar()
        if let id = NotificationRouter.pendingMeeting {
            NotificationRouter.pendingMeeting = nil
            if store.meeting(id) != nil { store.requestedMeeting = id }
        }
        if let id = NotificationRouter.pendingEvent {
            NotificationRouter.pendingEvent = nil
            let note = store.newDraft(event: store.agenda.first { $0.id == id })
            store.requestedCapture = note
        }
        if let id = VoiceTypingHandoff.pendingRequestID(), presentedKeyboardID != id {
            presentedKeyboardID = id; keyboardRequest = KeyboardRequest(id: id)
        }
    }
    @MainActor private func startRequestedNote() {
        guard StartOpenNotesCaptureIntent.consumeRequest() else { return }
        let id = store.newDraft()
        store.requestedCapture = id
        Task { await store.startCapture(id) }
    }
    @MainActor private func open(_ url: URL) {
        guard url.scheme?.lowercased() == "opennotes" else { return }
        let args = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        switch url.host {
        case "new":
            let id = store.newDraft()
            store.requestedCapture = id
            Task { await store.startCapture(id) }
        case "meeting":
            if let id = UUID(uuidString: url.lastPathComponent), store.meeting(id) != nil { store.requestedMeeting = id }
        case "recording":
            if let raw = args.first(where: { $0.name == "id" })?.value, let id = UUID(uuidString: raw), store.meeting(id) != nil { store.requestedCapture = id }
        case "dictate":
            if let raw = args.first(where: { $0.name == "requestID" })?.value, let id = UUID(uuidString: raw), VoiceTypingHandoff.pendingRequestID() == id {
                presentedKeyboardID = id; keyboardRequest = KeyboardRequest(id: id)
            }
        default: break
        }
    }
}

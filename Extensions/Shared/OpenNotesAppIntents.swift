import AppIntents
import Foundation

/// Spotlight and Siri entry point for the same ad-hoc capture route used by Quick Note.
public struct StartOpenNotesCaptureIntent: AppIntent {
    public static var title: LocalizedStringResource = "New note"
    public static var description = IntentDescription("Start a new OpenNotes recording.")
    public static var openAppWhenRun = true

    public init() {}

    public static let requested = Notification.Name("OpenNotesStartCaptureIntentRequested")
    private static let pendingKey = "opennotes.intent.capture"

    @MainActor public func perform() async throws -> some IntentResult {
        UserDefaults.standard.set(true, forKey: Self.pendingKey)
        NotificationCenter.default.post(name: Self.requested, object: nil)
        return .result()
    }

    @MainActor public static func consumeRequest() -> Bool {
        guard UserDefaults.standard.bool(forKey: pendingKey) else { return false }
        UserDefaults.standard.removeObject(forKey: pendingKey)
        return true
    }
}

public struct OpenNotesShortcuts: AppShortcutsProvider {
    public static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartOpenNotesCaptureIntent(),
            phrases: ["New note in \(.applicationName)", "Start recording in \(.applicationName)"],
            shortTitle: "New note",
            systemImageName: "plus"
        )
    }
}

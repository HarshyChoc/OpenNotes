import EventKit
import UserNotifications

@MainActor final class CalendarAccess {
    private let calendar = EKEventStore()
    var allowed: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }
    func request() async throws -> Bool { try await calendar.requestFullAccessToEvents() }
    func upcoming() -> [AgendaEvent] {
        guard allowed else { return [] }
        let start = Calendar.current.startOfDay(for: Date())
        guard let end = Calendar.current.date(byAdding: .day, value: 15, to: start) else { return [] }
        let predicate = calendar.predicateForEvents(withStart: start, end: end, calendars: nil)
        return calendar.events(matching: predicate).filter { !$0.isAllDay && $0.status != .canceled }.map {
            AgendaEvent(id: ($0.eventIdentifier ?? $0.calendarItemIdentifier) + String($0.startDate.timeIntervalSince1970),
                        title: $0.title ?? "Meeting", start: $0.startDate, end: $0.endDate,
                        attendees: $0.attendees?.compactMap { $0.name ?? $0.url.absoluteString.removingPercentEncoding?.replacingOccurrences(of: "mailto:", with: "") } ?? [])
        }.sorted { $0.start < $1.start }
    }

    func scheduleReminders(events: [AgendaEvent], enabled: Bool) async {
        let center = UNUserNotificationCenter.current()
        let existing = await center.pendingNotificationRequests().filter { $0.identifier.hasPrefix("calendar.") }.map(\.identifier)
        center.removePendingNotificationRequests(withIdentifiers: existing)
        guard enabled, await center.notificationSettings().authorizationStatus == .authorized else { return }
        for event in events.filter({ $0.start > Date() }).prefix(32) {
            let content = UNMutableNotificationContent()
            content.title = event.title
            content.body = "Open OpenNotes to start taking notes."
            content.userInfo = ["eventID": event.id]
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, event.start.timeIntervalSinceNow - 60), repeats: false)
            try? await center.add(UNNotificationRequest(identifier: "calendar." + event.id, content: content, trigger: trigger))
        }
    }
}

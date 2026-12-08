import ActivityKit
import Foundation

@MainActor public enum DeviceExperienceCoordinator {
    public static func startActivity(id: UUID, title: String, duration: Double = 0) async {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let matches = Activity<RecordingActivityAttributes>.activities.filter { $0.attributes.id == id }
        let state = RecordingActivityAttributes.ContentState(elapsedSeconds: Int(max(0, duration)), isPaused: false)
        let content = ActivityContent(state: state, staleDate: nil)
        if let first = matches.first {
            await first.update(content)
            for duplicate in matches.dropFirst() { await duplicate.end(nil, dismissalPolicy: .immediate) }
        } else {
            _ = try? Activity.request(attributes: RecordingActivityAttributes(id: id, title: title), content: content, pushType: nil)
        }
    }

    public static func updateActivity(id: UUID, duration: Double, paused: Bool) async {
        let state = RecordingActivityAttributes.ContentState(elapsedSeconds: Int(max(0, duration)), isPaused: paused)
        for activity in Activity<RecordingActivityAttributes>.activities where activity.attributes.id == id {
            await activity.update(ActivityContent(state: state, staleDate: nil))
        }
    }

    public static func endActivity(id: UUID) async {
        for activity in Activity<RecordingActivityAttributes>.activities where activity.attributes.id == id {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    public static func reconcileAfterLaunch(activeID: UUID?) async {
        for activity in Activity<RecordingActivityAttributes>.activities where activity.attributes.id != activeID {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }
}

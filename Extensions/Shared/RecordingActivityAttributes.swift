import ActivityKit
import Foundation

/// Shared by the iPhone app and WidgetKit extension so Lock Screen and Dynamic Island
/// states have the same Codable contract.
public struct RecordingActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        public var elapsedSeconds: Int
        public var isPaused: Bool
        public var startedAt: Date

        public init(elapsedSeconds: Int = 0, isPaused: Bool = false, startedAt: Date = .now) {
            self.elapsedSeconds = max(0, elapsedSeconds)
            self.isPaused = isPaused
            self.startedAt = startedAt
        }
    }

    public var id: UUID
    public var title: String

    public init(id: UUID, title: String) {
        self.id = id
        self.title = title
    }
}

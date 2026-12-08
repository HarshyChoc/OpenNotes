import ActivityKit
import SwiftUI
import WidgetKit

private let captureURL = URL(string: "opennotes://new")!
private let lime = Color(red: 0.706, green: 0.749, blue: 0.341)

struct QuickNoteEntry: TimelineEntry { let date: Date }

struct QuickNoteProvider: TimelineProvider {
    func placeholder(in context: Context) -> QuickNoteEntry { QuickNoteEntry(date: .now) }
    func getSnapshot(in context: Context, completion: @escaping (QuickNoteEntry) -> Void) {
        completion(QuickNoteEntry(date: .now))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<QuickNoteEntry>) -> Void) {
        completion(Timeline(entries: [QuickNoteEntry(date: .now)], policy: .never))
    }
}

struct QuickNoteWidgetView: View {
    @Environment(\.widgetFamily) private var family
    var body: some View {
        Group {
            switch family {
            case .accessoryInline: Label("New note", systemImage: "plus")
            case .accessoryCircular:
                ZStack { AccessoryWidgetBackground(); Image(systemName: "plus").font(.title2) }
            case .accessoryRectangular:
                Label("New note", systemImage: "plus.circle").font(.headline)
            default:
                VStack(alignment: .leading) {
                    Image(systemName: "plus").font(.system(size: 24)).foregroundStyle(.black)
                        .frame(width: 44, height: 44).background(lime, in: Circle())
                    Spacer(minLength: 6)
                    Text("New note").font(.system(.title2, design: .serif)).foregroundStyle(.white)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .containerBackground(Color(white: 0.13), for: .widget)
        .widgetURL(captureURL)
        .accessibilityLabel("New note")
    }
}

struct QuickNoteWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "OpenNotesQuickNote", provider: QuickNoteProvider()) { _ in QuickNoteWidgetView() }
            .configurationDisplayName("Quick Note")
            .description("Start recording a new note.")
            .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

@main struct OpenNotesWidgetBundle: WidgetBundle {
    var body: some Widget { QuickNoteWidget(); RecordingLiveActivityWidget() }
}

private struct RecordingClock: View {
    let state: RecordingActivityAttributes.ContentState
    var body: some View {
        Group {
            if state.isPaused {
                Text(Duration.seconds(state.elapsedSeconds).formatted(.time(pattern: .minuteSecond(padMinuteToLength: 1))))
            } else {
                Text(state.startedAt.addingTimeInterval(-Double(state.elapsedSeconds)), style: .timer)
            }
        }.monospacedDigit().lineLimit(1)
    }
}

struct RecordingLiveActivityWidget: Widget {
    private func recordingURL(_ id: UUID) -> URL { URL(string: "opennotes://recording?id=\(id.uuidString)")! }
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivityAttributes.self) { context in
            HStack(spacing: 14) {
                Image(systemName: context.state.isPaused ? "pause.fill" : "waveform").foregroundStyle(lime)
                VStack(alignment: .leading, spacing: 3) {
                    Text(context.attributes.title).font(.headline).lineLimit(1)
                    Text(context.state.isPaused ? "Paused" : "Recording").font(.caption)
                }
                Spacer(minLength: 6)
                RecordingClock(state: context.state).frame(width: 78, alignment: .trailing)
            }
            .padding(.horizontal).padding(.vertical, 10)
            .foregroundStyle(.white)
            .activityBackgroundTint(Color(white: 0.13))
            .activitySystemActionForegroundColor(.white)
            .widgetURL(recordingURL(context.attributes.id))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Image(systemName: context.state.isPaused ? "pause.fill" : "waveform").foregroundStyle(lime) }
                DynamicIslandExpandedRegion(.center) { Text(context.attributes.title).lineLimit(1) }
                DynamicIslandExpandedRegion(.trailing) { RecordingClock(state: context.state) }
                DynamicIslandExpandedRegion(.bottom) { Text(context.state.isPaused ? "Recording paused" : "Recording in progress").font(.caption) }
            } compactLeading: {
                Image(systemName: context.state.isPaused ? "pause.fill" : "waveform").foregroundStyle(lime)
            } compactTrailing: {
                RecordingClock(state: context.state).frame(maxWidth: 50)
            } minimal: {
                Image(systemName: context.state.isPaused ? "pause.fill" : "waveform")
            }
            .widgetURL(recordingURL(context.attributes.id))
            .keylineTint(lime)
        }
    }
}

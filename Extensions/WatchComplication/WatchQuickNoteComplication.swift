import SwiftUI
import WidgetKit

private struct WatchEntry: TimelineEntry { let date: Date }
private struct WatchProvider: TimelineProvider {
    func placeholder(in context: Context) -> WatchEntry { WatchEntry(date: .now) }
    func getSnapshot(in context: Context, completion: @escaping (WatchEntry) -> Void) { completion(WatchEntry(date: .now)) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<WatchEntry>) -> Void) {
        completion(Timeline(entries: [WatchEntry(date: .now)], policy: .never))
    }
}
@main struct WatchQuickNoteComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "OpenNotesWatchQuickNote", provider: WatchProvider()) { _ in WatchQuickNoteView() }
            .configurationDisplayName("New note")
            .description("Start a recording on your Watch.")
            .supportedFamilies([.accessoryCircular, .accessoryInline, .accessoryRectangular])
    }
}
private struct WatchQuickNoteView: View {
    @Environment(\.widgetFamily) private var family
    var body: some View {
        Group {
            if family == .accessoryCircular {
                ZStack { AccessoryWidgetBackground(); Image(systemName: "waveform.badge.plus").font(.title2) }
            } else {
                Label("New note", systemImage: "waveform.badge.plus")
            }
        }
        .containerBackground(.clear, for: .widget)
        .widgetURL(URL(string: "opennoteswatch://new"))
        .accessibilityLabel("Record a new note")
    }
}

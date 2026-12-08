import SwiftUI

struct MacComingUp: View {
    @EnvironmentObject private var store: NotesStore
    @State private var offset = 0
    @State private var expandedDays = Set<Date>()
    @State private var requesting = false
    let open: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 5) {
                Text("Coming up").font(.system(size: 26, design: .serif))
                Spacer()
                if store.calendarEnabled {
                    if offset > 0 {
                        Button("Today") { offset = 0 }.padding(.trailing, 8)
                    }
                    arrow("left", title: "Previous day", disabled: offset == 0) { offset -= 1 }
                    arrow("right", title: "Next day", disabled: offset == 13) { offset += 1 }
                }
            }.buttonStyle(.plain)
            VStack(spacing: 0) {
                if store.calendarEnabled {
                    TimelineView(.everyMinute) { context in
                        let start = Calendar.current.startOfDay(for: context.date)
                        day(start, offset: offset, now: context.date)
                        DottedRule()
                        day(start, offset: offset + 1, now: context.date)
                    }
                } else {
                    HStack(spacing: 14) {
                        Image(systemName: "calendar").font(.system(size: 20))
                            .foregroundStyle(.secondary).frame(width: 32)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("See your upcoming meetings").font(.system(size: 14, weight: .medium))
                            Text("Start a note with the event title and attendees.").font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Button("Connect calendar") {
                            requesting = true
                            Task { await store.requestCalendar(); requesting = false }
                        }
                        .buttonStyle(.bordered).controlSize(.large).disabled(requesting)
                        .accessibilityIdentifier("mac.calendar.connect")
                    }.padding(.vertical, 21)
                }
            }
            .padding(.horizontal, 18)
            .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(.primary.opacity(0.055)))
        }
    }

    private func arrow(_ symbol: String, title: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "chevron." + symbol).font(.system(size: 12, weight: .medium))
                .frame(width: 25, height: 25).contentShape(Rectangle())
        }.disabled(disabled).help(title).accessibilityLabel(title)
    }

    @ViewBuilder private func day(_ start: Date, offset: Int, now: Date) -> some View {
        if let date = Calendar.current.date(byAdding: .day, value: offset, to: start) {
            let events = store.events(on: date).filter { $0.end > now }
            let expanded = expandedDays.contains(date)
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(offset == 0 ? "Today" : offset == 1 ? "Tomorrow" : date.formatted(.dateTime.weekday(.wide)))
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(date.formatted(.dateTime.day())).font(.system(size: 27, design: .serif))
                        Text(date.formatted(.dateTime.month(.abbreviated))).font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                }.frame(width: 92, alignment: .leading).accessibilityElement(children: .combine)
                VStack(alignment: .leading, spacing: 5) {
                    if events.isEmpty {
                        Text(offset == 0 ? "No more meetings today" : "No meetings")
                            .foregroundStyle(.secondary).frame(minHeight: 40)
                    }
                    ForEach(events.prefix(expanded ? events.count : 3)) { event in
                        eventButton(event, now: now)
                    }
                    if events.count > 3 {
                        Button(expanded ? "Show less" : "Show \(events.count - 3) more") {
                            if expanded { expandedDays.remove(date) } else { expandedDays.insert(date) }
                        }.buttonStyle(.plain).foregroundStyle(.secondary).padding(.leading, 14)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.padding(.vertical, 12)
        }
    }

    private func eventButton(_ event: AgendaEvent, now: Date) -> some View {
        let colors: [Color] = [.mint, .orange, .indigo, .cyan, .pink]
        let color = colors[event.title.utf8.reduce(0) { ($0 + Int($1)) % colors.count }]
        return Button {
            if let existing = store.meetings.first(where: { $0.eventID == event.id }) {
                open(existing.id)
            } else if store.activeID != nil {
                store.notice = "Finish your current recording before starting another meeting."
            } else {
                open(store.newDraft(event: event))
            }
        } label: {
            HStack(spacing: 10) {
                Capsule().fill(color).frame(width: 3, height: 31)
                VStack(alignment: .leading, spacing: 3) {
                    Text(event.title).font(.system(size: 14, weight: .medium)).lineLimit(1)
                    HStack(spacing: 4) {
                        Text(event.start, style: .time)
                        Text("–")
                        Text(event.end, style: .time)
                        if !event.attendees.isEmpty { Text("·  " + event.attendees.joined(separator: ", ")).lineLimit(1) }
                    }.font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if event.start <= now {
                    Text("Now").font(.caption.weight(.medium)).foregroundStyle(.mint)
                }
            }.padding(.vertical, 5).contentShape(Rectangle())
        }.buttonStyle(.plain).help("Open meeting note")
    }
}

private struct DottedRule: View {
    var body: some View {
        GeometryReader { proxy in
            Path { path in
                path.move(to: .zero)
                path.addLine(to: CGPoint(x: proxy.size.width, y: 0))
            }.stroke(.primary.opacity(0.22), style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [1, 4]))
        }.frame(height: 1)
    }
}

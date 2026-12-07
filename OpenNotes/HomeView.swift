import SwiftUI

struct HomeView: View {
    @EnvironmentObject private var store: NotesStore
    @State private var selectedDay = Calendar.current.startOfDay(for: .now)
    @State private var openMeetingID: UUID?
    @State private var captureID: PresentedNote?
    @State private var showingDrawer = false
    @State private var showingChat = false
    @State private var expandedEvents = false
    @State private var renamingMeeting: Meeting?
    @State private var sharingMeeting: PresentedNote?
    @State private var filingMeeting: PresentedNote?
    @Environment(\.colorScheme) private var colorScheme

    private var ink: Color { OpenNotesStyle.canvas(colorScheme) }
    private var lime: Color { OpenNotesStyle.accent }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                ink.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        topBar
                        agenda
                        history
                    }
                    .padding(.horizontal, 22)
                    .padding(.top, 10)
                    .padding(.bottom, 110)
                }
                bottomActions
                if showingDrawer { folderDrawer.transition(.move(edge: .leading)) }
            }
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $showingChat) {
                NavigationStack { ChatView(scope: .all) }
                    .presentationDetents([.large]).presentationDragIndicator(.visible)
                    .presentationBackground(.ultraThinMaterial)
            }
            .sheet(item: $captureID) { CaptureView(id: $0.id) }
            .sheet(item: $sharingMeeting) { MeetingSharingView(meetingID: $0.id) }
            .sheet(item: $filingMeeting) { FileMeetingView(meetingID: $0.id) }
            .sheet(item: $renamingMeeting) { MeetingTitleEditor(original: $0) }
            .navigationDestination(item: $openMeetingID) { id in MeetingView(id: id) }
            .onChange(of: store.requestedMeeting, initial: true) { _, id in
                guard let id else { return }
                showingChat = false; captureID = nil; showingDrawer = false
                openMeetingID = id
                store.requestedMeeting = nil
            }
            .onChange(of: store.requestedCapture, initial: true) { _, value in
                guard let value else { return }
                captureID = PresentedNote(id: value)
                store.requestedCapture = nil
            }
        }
        .tint(OpenNotesStyle.accentText(colorScheme))
    }

    private struct PresentedNote: Identifiable { let id: UUID }

    private var topBar: some View {
        HStack {
            Button { withAnimation(.snappy) { showingDrawer = true } } label: {
                Image(systemName: "folder").font(.system(size: 18, weight: .medium))
                    .frame(width: 44, height: 44).background(OpenNotesStyle.primaryText(colorScheme).opacity(0.08), in: Circle())
            }.accessibilityLabel("Open folders").accessibilityIdentifier("home.openFolders")
            Spacer()
            HStack(spacing: 6) {
                NavigationLink { CallsView() } label: { Image(systemName: "phone").frame(width: 40, height: 40) }
                    .accessibilityLabel("Phone calls").accessibilityIdentifier("home.calls")
                NavigationLink { SearchView() } label: { Image(systemName: "magnifyingglass").frame(width: 40, height: 40) }
                    .accessibilityLabel("Search meetings").accessibilityIdentifier("home.search")
                NavigationLink { SettingsView() } label: { Image(systemName: "person.crop.circle").frame(width: 40, height: 40) }
                    .accessibilityLabel("Settings and profile").accessibilityIdentifier("home.settings")
            }
            .padding(.horizontal, 4).background(OpenNotesStyle.primaryText(colorScheme).opacity(0.08), in: Capsule())
        }.foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
    }

    private var agenda: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text(Calendar.current.isDateInToday(selectedDay) ? "Today" : selectedDay.formatted(.dateTime.weekday(.wide).month(.abbreviated).day()))
                    .font(OpenNotesStyle.editorial(Calendar.current.isDateInToday(selectedDay) ? 38 : 28))
                Spacer()
                ForEach([-1, 1], id: \.self) { direction in
                    Button { shiftDay(direction) } label: {
                        Image(systemName: direction < 0 ? "chevron.left" : "chevron.right")
                            .font(.footnote.weight(.semibold)).frame(width: 36, height: 36)
                            .background(OpenNotesStyle.raisedSurface(colorScheme), in: Circle())
                    }
                    .disabled(direction < 0 ? Calendar.current.isDateInToday(selectedDay) : Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: .now), to: selectedDay).day ?? 0 >= 14)
                    .accessibilityLabel(direction < 0 ? "Previous day" : "Next day")
                }
            }.foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
            let events = store.events(on: selectedDay)
            if events.isEmpty {
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 2).fill(lime.opacity(0.75)).frame(width: 3, height: 38)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("No meetings scheduled").font(.system(size: 15, weight: .medium)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.84))
                        Text("You can still start a note anytime").font(.system(size: 13)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.46))
                    }
                }.padding(.vertical, 4)
            } else {
                VStack(spacing: 14) {
                    ForEach(Array(events.prefix(expandedEvents ? events.count : 3))) { event in
                        HStack(spacing: 13) {
                            RoundedRectangle(cornerRadius: 2).fill(lime).frame(width: 3, height: 44)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(event.title).font(.system(size: 16, weight: .medium)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
                                    .lineLimit(1)
                                HStack(spacing: 8) {
                                    Text(event.start.formatted(date: .omitted, time: .shortened) + " – " + event.end.formatted(date: .omitted, time: .shortened))
                                    if !event.attendees.isEmpty { Text("·  \(event.attendees.count) people") }
                                }.font(.system(size: 12)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.48))
                            }
                            Spacer(minLength: 2)
                            if event.start <= .now && event.end >= .now {
                                Text("Start now").font(.caption.weight(.semibold)).foregroundStyle(.black)
                                    .padding(.horizontal, 12).padding(.vertical, 7).background(lime, in: Capsule())
                            } else {
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { open(event: event) }
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { open(event: event) }
                    }
                }
                if events.count > 3 {
                    Button(expandedEvents ? "Show less" : "\(events.count - 3) more events") {
                        withAnimation(.easeInOut(duration: 0.2)) { expandedEvents.toggle() }
                    }.font(.system(size: 13, weight: .medium)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.64))
                }
            }
        }
        .padding(.top, 12)
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 15) {
            Rectangle().fill(OpenNotesStyle.primaryText(colorScheme).opacity(0.12)).frame(height: 1)
            Text("Previous meetings").font(.system(size: 19, weight: .semibold, design: .serif)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.86))
            if store.meetings.isEmpty {
                Text("Your notes will appear here.").font(.system(size: 14)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.48)).padding(.vertical, 15)
            } else {
                ForEach(noteGroups) { group in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(dayLabel(group.day)).font(.system(size: 11, weight: .semibold)).tracking(0.7)
                            .foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.45)).padding(.top, 7)
                        ForEach(group.meetings) { meeting in meetingRow(meeting) }
                    }
                }
            }
        }
    }

    private func meetingRow(_ meeting: Meeting) -> some View {
        NavigationLink {
            if meeting.status == .draft || meeting.status == .paused || meeting.status == .recording {
                CaptureView(id: meeting.id)
            } else {
                MeetingView(id: meeting.id)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: meeting.status == .recording ? "waveform" : isDraft(meeting) ? "pencil" : "doc.text")
                    .font(.system(size: 14)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.58))
                    .frame(width: 35, height: 35).background(OpenNotesStyle.primaryText(colorScheme).opacity(0.08), in: RoundedRectangle(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        if isDraft(meeting) { Text(meeting.status == .recording ? "Recording ·" : "Draft ·").foregroundStyle(OpenNotesStyle.accentText(colorScheme)) }
                        Text(meeting.displayTitle).foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.92)).lineLimit(1)
                    }.font(.system(size: 15, weight: .medium))
                    HStack(spacing: 6) {
                        Text(meeting.createdAt.formatted(date: .omitted, time: .shortened))
                        switch meeting.status {
                        case .transcribing: Text("· Uploading…")
                        case .summarizing: Text("· Generating notes…")
                        case .failed: Text("· Needs attention")
                        default: EmptyView()
                        }
                    }
                        .font(.system(size: 12)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.45))
                }
                Spacer()
                if !meeting.attendees.isEmpty {
                    Text("\(meeting.attendees.count)").font(.system(size: 11)).foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.52))
                }
                Menu {
                    Button("Edit title", systemImage: "pencil") { renamingMeeting = meeting }
                    Button("Share notes", systemImage: "square.and.arrow.up") { sharingMeeting = PresentedNote(id: meeting.id) }
                    Button("Add to folder", systemImage: "folder.badge.plus") { filingMeeting = PresentedNote(id: meeting.id) }
                    Button("Move to trash", systemImage: "trash", role: .destructive) { store.trash(meeting.id) }
                } label: { Image(systemName: "ellipsis").foregroundStyle(OpenNotesStyle.primaryText(colorScheme).opacity(0.52)).frame(width: 30, height: 38) }
                .accessibilityLabel("More actions for \(meeting.displayTitle)")
            }
            .padding(.horizontal, isDraft(meeting) ? 11 : 2)
            .padding(.vertical, isDraft(meeting) ? 9 : 5)
            .background(isDraft(meeting) ? OpenNotesStyle.primaryText(colorScheme).opacity(0.025) : Color.clear, in: RoundedRectangle(cornerRadius: 14))
            .overlay { if isDraft(meeting) { RoundedRectangle(cornerRadius: 14).stroke(OpenNotesStyle.primaryText(colorScheme).opacity(0.15), lineWidth: 1) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("meeting.row.\(meeting.id.uuidString)")
        .contextMenu {
            Button("Edit title", systemImage: "pencil") { renamingMeeting = meeting }
            Button("Share notes", systemImage: "square.and.arrow.up") { sharingMeeting = PresentedNote(id: meeting.id) }
            Button("Add to folder", systemImage: "folder.badge.plus") { filingMeeting = PresentedNote(id: meeting.id) }
            Button("Move to trash", systemImage: "trash", role: .destructive) { store.trash(meeting.id) }
        }
    }

    private var bottomActions: some View {
        HStack(spacing: 10) {
            Button { showingChat = true } label: {
                HStack(spacing: 9) { Image(systemName: "sparkle"); Text("Ask anything").font(.system(size: 15, weight: .medium)) }
                    .frame(maxWidth: .infinity).frame(height: 54).background(OpenNotesStyle.primaryText(colorScheme).opacity(0.12), in: Capsule())
            }.accessibilityLabel("Ask anything about your meetings").accessibilityIdentifier("home.askAnything")
            Button { begin(event: nil) } label: {
                Image(systemName: "plus").font(.system(size: 21, weight: .medium)).foregroundStyle(.black)
                    .frame(width: 56, height: 54).background(lime, in: Capsule())
            }.accessibilityLabel("New note").accessibilityIdentifier("home.newNote")
            #if DEBUG
                .accessibilityValue(ProcessInfo.processInfo.arguments.contains("-ui-testing") && ProcessInfo.processInfo.arguments.contains("-synthetic-mic") ? "Synthetic test notebook" : "")
            #endif
        }
        .foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
        .padding(.horizontal, 22).padding(.bottom, 8)
        .background(LinearGradient(colors: [ink.opacity(0), ink.opacity(0.96), ink], startPoint: .top, endPoint: .bottom).ignoresSafeArea())
    }

    private var noteGroups: [MeetingDayGroup] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: store.meetings.sorted { $0.createdAt > $1.createdAt }) { calendar.startOfDay(for: $0.createdAt) }
        return grouped.keys.sorted(by: >).compactMap { day in grouped[day].map { MeetingDayGroup(day: day, meetings: $0) } }
    }

    private func dayLabel(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return "TODAY" }
        if Calendar.current.isDateInYesterday(date) { return "YESTERDAY" }
        return date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day()).uppercased()
    }

    private func isDraft(_ meeting: Meeting) -> Bool {
        meeting.status == .draft || meeting.status == .paused || meeting.status == .recording
    }

    private var folderDrawer: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Color.black.opacity(0.46).ignoresSafeArea().onTapGesture { withAnimation(.snappy) { showingDrawer = false } }
                FoldersView(onClose: { withAnimation(.snappy) { showingDrawer = false } }).frame(width: min(geometry.size.width * 0.82, 390), height: geometry.size.height)
                    .background(ink).shadow(color: .black.opacity(0.35), radius: 24, x: 8)
            }
        }.zIndex(4)
    }

    private func open(event: AgendaEvent) {
        let id = store.newDraft(event: event)
        captureID = PresentedNote(id: id)
        if event.start <= .now && event.end >= .now {
            Task { await store.startCapture(id) }
        }
    }

    private func begin(event: AgendaEvent?) {
        let id = store.newDraft(event: event)
        captureID = PresentedNote(id: id)
        Task { await store.startCapture(id) }
    }
    private func shiftDay(_ offset: Int) {
        selectedDay = Calendar.current.date(byAdding: .day, value: offset, to: selectedDay) ?? selectedDay
        expandedEvents = false
    }
}

private struct MeetingDayGroup: Identifiable {
    let day: Date
    let meetings: [Meeting]
    var id: Date { day }
}


/// Keep a local draft even if a paired device updates or removes the note
/// while the keyboard is open. Only the title participates in this comparison.
struct MeetingTitleEditor: View {
    @EnvironmentObject private var store: NotesStore
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var draft: String
    @State private var error = ""
    let original: Meeting

    init(original: Meeting) {
        self.original = original
        _draft = State(initialValue: original.title)
    }

    var body: some View {
        let current = store.meeting(original.id)
        let changed = current?.title != original.title && current?.title != draft
        NavigationStack {
            Form {
                Section("Your title") {
                    TextField("Meeting title", text: $draft, axis: .vertical)
                        .focused($focused).lineLimit(1...5).accessibilityIdentifier("meeting.rename.draft")
                }
                if let current, changed {
                    Section {
                        Text(current.displayTitle).textSelection(.enabled)
                            .accessibilityIdentifier("meeting.rename.synced")
                        Button("Keep synced title") { dismiss() }
                        Button("Use my title") { save(expected: current.title) }
                    } header: {
                        Text("Synced title")
                    } footer: {
                        Text("The title changed while you were editing. You can copy either version or combine them in the field above.")
                    }
                } else if current == nil {
                    Text("This note is no longer available. Copy your title above before closing.")
                }
                if !error.isEmpty { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("Edit title").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                if let current, !changed {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") { save(expected: current.title) }
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(draft != original.title)
        .onAppear { focused = true }
    }

    private func save(expected: String) {
        guard store.meeting(original.id)?.title == expected else {
            error = "The title changed again. Review the latest version and try again."
            return
        }
        guard store.update(original.id, { $0.title = draft }) else {
            error = "Couldn’t save the title. Your draft is still here."
            return
        }
        dismiss()
    }
}

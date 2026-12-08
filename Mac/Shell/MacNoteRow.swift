import SwiftUI

struct MacNoteRow: View {
    @EnvironmentObject private var store: NotesStore
    @EnvironmentObject private var nav: MacNavigation
    let note: Meeting
    let trashed: Bool
    let rename: () -> Void
    let toggle: (_ extend: Bool) -> Void
    @State private var hovered = false
    @AppStorage private var dismissedFolder: String

    init(note: Meeting, trashed: Bool, rename: @escaping () -> Void, toggle: @escaping (Bool) -> Void) {
        self.note = note
        self.trashed = trashed
        self.rename = rename
        self.toggle = toggle
        _dismissedFolder = AppStorage(wrappedValue: "", "mac.dismissedFolder." + note.id.uuidString)
    }

    private var selected: Bool { nav.selected.contains(note.id) }
    private var subtitle: String {
        if !note.attendees.isEmpty { return note.attendees.joined(separator: ", ") }
        let text = note.summary.isEmpty ? note.privateNotes : note.summary
        return String(text.prefix(120)).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "#*")))
    }
    private var status: String? {
        switch note.status {
        case .draft: return "Draft"
        case .paused: return "Paused"
        case .recording: return "Recording"
        case .transcribing: return "Transcribing"
        case .summarizing: return "Summarizing"
        case .failed: return "Needs attention"
        case .ready: return nil
        }
    }

    var body: some View {
        HStack(spacing: 11) {
            if !trashed && (hovered || !nav.selected.isEmpty) {
                Button { toggle(NSEvent.modifierFlags.contains(.shift)) } label: {
                    Image(systemName: selected ? "checkmark.square.fill" : "square")
                        .font(.system(size: 17)).foregroundStyle(selected ? Color.accentColor : .secondary)
                        .frame(width: 30, height: 30).contentShape(Rectangle())
                }.accessibilityLabel(selected ? "Deselect note" : "Select note")
            } else {
                Image(systemName: note.status == .recording ? "waveform" : "doc.text")
                    .font(.system(size: 15, weight: .light)).foregroundStyle(.secondary)
                    .frame(width: 30, height: 30).background(.primary.opacity(0.075), in: RoundedRectangle(cornerRadius: 7))
            }
            if trashed { label } else {
                Button(action: openOrSelect) { label }
                    .accessibilityIdentifier("mac.meeting.open." + note.id.uuidString)
            }
            if trashed {
                Button("Restore") { store.restore(note.id) }.buttonStyle(.bordered)
            } else {
                if let status {
                    Text(status).font(.caption).foregroundStyle(note.status == .failed ? Color.orange : .secondary).fixedSize()
                } else if hovered, let folder = MacLibraryIndex.suggestion(for: note, folders: store.folders),
                          dismissedFolder != folder.id.uuidString {
                    HStack(spacing: 5) {
                        Button {
                            store.update(note.id) { if !$0.folderIDs.contains(folder.id) { $0.folderIDs.append(folder.id) } }
                        } label: {
                            Label(folder.name, systemImage: "folder.badge.plus").lineLimit(1).font(.caption)
                                .frame(maxWidth: 118)
                        }.help("Add to " + folder.name)
                        Button { dismissedFolder = folder.id.uuidString } label: {
                            Image(systemName: "xmark").font(.system(size: 9, weight: .medium))
                                .frame(width: 18, height: 18).contentShape(Circle())
                        }.accessibilityLabel("Dismiss folder suggestion").help("Dismiss folder suggestion")
                    }.padding(.leading, 9).padding(.trailing, 4).frame(height: 25)
                        .background(.primary.opacity(0.055), in: Capsule())
                } else if let id = note.folderIDs.first, let folder = store.folders.first(where: { $0.id == id }) {
                    Button(folder.name) { nav.show(.folder(id)) }.lineLimit(1).font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: 104, alignment: .trailing)
                }
                if hovered {
                    Menu { actions } label: { Image(systemName: "ellipsis").frame(width: 52, height: 25) }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("Note actions")
                } else {
                    Text(note.createdAt, style: .time).font(.system(size: 12)).foregroundStyle(.secondary)
                        .fixedSize().frame(minWidth: 56, alignment: .trailing)
                }
            }
        }
        .buttonStyle(.plain).padding(.horizontal, 9).frame(height: 56)
        .background(.primary.opacity(selected ? 0.115 : hovered ? 0.055 : 0), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle()).onHover { hovered = $0 }
        .contextMenu {
            if trashed { Button("Restore") { store.restore(note.id) } }
            else { actions }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("mac.meeting." + note.id.uuidString)
        .accessibilityAction {
            if trashed { store.restore(note.id) } else { nav.openMeeting(note.id) }
        }
    }

    private var label: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(note.displayTitle).font(.system(size: 14, weight: .medium)).lineLimit(1)
            if !subtitle.isEmpty { Text(subtitle).lineLimit(1).font(.system(size: 12)).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func openOrSelect() {
        let modifiers = NSEvent.modifierFlags
        if modifiers.contains(.command) || modifiers.contains(.shift) || !nav.selected.isEmpty {
            toggle(modifiers.contains(.shift))
        } else { nav.openMeeting(note.id) }
    }

    @ViewBuilder private var actions: some View {
        Button("Open note") { nav.openMeeting(note.id) }
        Button("Rename…", action: rename)
        Button("Copy local link") { macCopyMeetingText("opennotes-mac://meeting/\(note.id.uuidString)") }
        Button("Ask about this note") { nav.beginChat(scope: .meeting(note.id)) }
        Button("Share…") { nav.sheet = .share(note.id) }
        Divider()
        Button(selected ? "Deselect" : "Select") { toggle(false) }
        Button("Organize…") { nav.sheet = .file([note.id]) }
        if let folder = MacLibraryIndex.suggestion(for: note, folders: store.folders) {
            if dismissedFolder == folder.id.uuidString {
                Button("Show folder suggestion again") { dismissedFolder = "" }
            } else {
                Button("Dismiss folder suggestion") { dismissedFolder = folder.id.uuidString }
            }
        }
        if case .folder(let id) = nav.page {
            Button("Remove from this folder") {
                store.update(note.id) { $0.folderIDs.removeAll { $0 == id } }
            }
        }
        Divider()
        Button("Move to Trash", role: .destructive) { store.trash(note.id) }
    }
}

struct MacLibraryTitleEditor: View {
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
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename note").font(.system(size: 24, design: .serif))
            TextField("Title", text: $draft).focused($focused)
            if let current, changed {
                Text("The title changed while you were editing. You can copy the synced title below and combine it with your draft.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text(current.displayTitle).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            } else if current == nil {
                Text("This note is unavailable. Copy your draft before closing.").foregroundStyle(.secondary)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button(changed && current != nil ? "Keep synced title" : "Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if let current {
                    Button(changed ? "Use my title" : "Save") {
                        guard store.meeting(original.id)?.title == current.title else {
                            error = "Review the latest title before saving."
                            return
                        }
                        if store.update(original.id, { $0.title = draft.trimmingCharacters(in: .whitespacesAndNewlines) }) {
                            dismiss()
                        } else { error = "Couldn’t save the title. Your draft is still here." }
                    }.keyboardShortcut(changed ? nil : .defaultAction)
                }
            }
        }.controlSize(.large).padding(24).frame(width: 430).onAppear { focused = true }
    }
}

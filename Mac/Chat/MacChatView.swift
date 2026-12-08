import SwiftUI

struct MacSourcePicker: View {
    @EnvironmentObject private var store: NotesStore
    @Environment(\.dismiss) private var dismiss
    let title: String
    let single: Bool
    @State var selected: Set<UUID>
    let apply: (Set<UUID>) -> Void
    @State private var search = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.system(size: 23, design: .serif)).lineLimit(2)
            TextField("Find a meeting", text: $search).textFieldStyle(.roundedBorder).controlSize(.large)
            let notes = store.meetings.filter { search.isEmpty || $0.displayTitle.localizedStandardContains(search) }
                .sorted { $0.createdAt > $1.createdAt }
            ScrollView {
                LazyVStack(spacing: 3) {
                    if notes.isEmpty {
                        ContentUnavailableView(store.meetings.isEmpty ? "No meetings yet" : "No matching notes",
                                               systemImage: "doc.text.magnifyingglass")
                    }
                    ForEach(notes) { note in
                        Button {
                            if single { selected = [note.id] }
                            else if !selected.insert(note.id).inserted { selected.remove(note.id) }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: selected.contains(note.id) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected.contains(note.id) ? Color.accentColor : .secondary)
                                Text(note.displayTitle).lineLimit(1)
                                Spacer()
                                Text(note.createdAt, style: .date).foregroundStyle(.secondary).font(.caption)
                            }.padding(9).contentShape(Rectangle())
                                .background(.primary.opacity(selected.contains(note.id) ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 7))
                        }.buttonStyle(.plain)
                    }
                }
            }
            HStack {
                if !single { Text("\(selected.count) selected").foregroundStyle(.secondary) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(single ? "Use meeting" : "Use selection") {
                    dismiss(); apply(selected)
                }.keyboardShortcut(.defaultAction).disabled(selected.isEmpty || !selected.isSubset(of: Set(store.meetings.map(\.id))))
            }
        }.padding(22).frame(width: 480, height: 460)
    }
}

struct MacChatView: View {
    @EnvironmentObject private var store: NotesStore
    @EnvironmentObject private var nav: MacNavigation
    @AppStorage("opennotes.profile.name") private var profileName = ""
    @ObservedObject private var requests = MacChatRequests.shared
    @State private var history = false
    @State private var query = ""
    @State private var deleting: ChatThread?
    @State private var copied: UUID?

    private var thread: ChatThread? { store.threads.first { $0.id == nav.selectedThreadID } }
    private var recent: [ChatThread] {
        store.threads.sorted {
            if $0.pinned != $1.pinned { return $0.pinned }
            return $0.updatedAt > $1.updatedAt
        }
    }
    private var greeting: String {
        switch nav.chatScope {
        case .meeting(let id): return store.meeting(id)?.displayTitle ?? "Meeting chat"
        case .folder(let id): return store.folders.first(where: { $0.id == id })?.name ?? "Folder chat"
        case .all:
            if !nav.chatSelection.isEmpty { return nav.chatSelection.count == 1 ? "Ask about this note" : "Ask about these notes" }
            guard let name = profileName.split(whereSeparator: { $0.isWhitespace }).first else { return "Ask anything" }
            return "Hi \(name), ask anything"
        }
    }

    var body: some View {
        Group {
            if let thread {
                VStack(spacing: 0) {
                    chatHeader(thread)
                    conversation(thread)
                    MacPromptField(scope: thread.scope, selection: Set(thread.selectedMeetingIDs ?? []),
                                   thread: thread, text: $nav.draftPrompt)
                        .padding(.horizontal, 26).padding(.vertical, 20)
                }
            } else if nav.selectedThreadID != nil {
                ContentUnavailableView {
                    Label("This chat is unavailable", systemImage: "bubble.left")
                } actions: { Button("New chat") { nav.beginChat(scope: .all) } }
            } else { welcome }
        }
        .id(nav.chatRequestID)
        .sheet(isPresented: $history, onDismiss: { query = "" }) { historySheet }
        .alert("Delete chat?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
               presenting: deleting) { item in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                store.deleteThread(item.id); requests.forget(item.id)
                if nav.selectedThreadID == item.id { nav.beginChat(scope: .all) }
            }
        } message: { item in Text("“\(item.title)” and its messages will be deleted. Your notes will stay in place.") }
    }

    private var welcome: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Text(greeting).font(.system(size: 34, weight: .regular, design: .serif))
                    .tracking(-0.5).lineLimit(2).padding(.leading, 2)
                MacPromptField(scope: nav.chatScope, selection: nav.chatSelection, text: $nav.draftPrompt)
                if !recent.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        section("Recent chats") { history = true }
                        ForEach(recent.prefix(3)) { item in threadRow(item) }
                    }.padding(.top, 4)
                }
                VStack(alignment: .leading, spacing: 3) {
                    section("Recipes") { nav.show(.recipes) }
                    ForEach(MacRecipe.suggestions(scope: nav.chatScope, selection: nav.chatSelection).prefix(4)) { recipe in
                        Button {
                            nav.draftPrompt += (nav.draftPrompt.isEmpty ? "" : "\n") + recipe.prompt
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: recipe.symbol).frame(width: 18).foregroundStyle(.secondary)
                                Text(recipe.name).lineLimit(1)
                                Spacer()
                                Image(systemName: "arrow.up.left").font(.system(size: 11)).foregroundStyle(.tertiary)
                            }.padding(.horizontal, 9).frame(height: 36).contentShape(Rectangle())
                        }.buttonStyle(MacChatRowStyle()).help(recipe.prompt)
                    }
                }
            }.font(.system(size: 14)).frame(maxWidth: 672).frame(maxWidth: .infinity)
                .padding(.horizontal, 32).padding(.top, 62).padding(.bottom, 32)
        }
    }

    private func section(_ title: String, action: @escaping () -> Void) -> some View {
        HStack {
            Text(title).font(.system(size: 13, weight: .medium))
            Spacer()
            Button("See all", action: action).buttonStyle(.plain).font(.system(size: 12)).accessibilityLabel("See all \(title)")
        }.foregroundStyle(.secondary).padding(.horizontal, 8).padding(.bottom, 5)
    }

    private func chatHeader(_ item: ChatThread) -> some View {
        HStack(spacing: 16) {
            Text(item.title).font(.system(size: 16, weight: .medium)).lineLimit(1).help(item.title)
            Spacer()
            Button { pin(item) } label: { Image(systemName: item.pinned ? "pin.fill" : "pin") }
                .help(item.pinned ? "Unpin chat" : "Pin chat")
            Button { history = true } label: { Image(systemName: "clock.arrow.circlepath") }.help("Chat history")
            Button { nav.beginChat(scope: item.scope, selection: Set(item.selectedMeetingIDs ?? [])) } label: {
                Image(systemName: "square.and.pencil")
            }.help("New chat with the same notes")
            Menu {
                Button("Copy chat") { copy(item.messages.map { "\($0.role == "user" ? "You" : "Luna")\n\(readable($0))" }.joined(separator: "\n\n")) }
                Button("Delete chat", role: .destructive) { deleting = item }.disabled(requests.pending.contains(item.id))
            } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }.buttonStyle(.plain).padding(.vertical, 10).frame(maxWidth: 672).padding(.horizontal, 26)
    }

    private func threadRow(_ item: ChatThread) -> some View {
        HStack(spacing: 8) {
            Button {
                history = false
                nav.beginChat(scope: item.scope, selection: Set(item.selectedMeetingIDs ?? []), threadID: item.id)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: item.pinned ? "pin.fill" : "bubble.left").frame(width: 18).foregroundStyle(.secondary)
                    Text(item.title).lineLimit(1)
                    Spacer()
                    Text(item.updatedAt, format: .relative(presentation: .numeric)).font(.caption).foregroundStyle(.secondary)
                }.padding(.horizontal, 9).frame(height: 36).contentShape(Rectangle())
            }.buttonStyle(MacChatRowStyle())
            Menu {
                Button(item.pinned ? "Unpin" : "Pin") { pin(item) }
                Button("Delete", role: .destructive) {
                    if history { history = false }
                    deleting = item
                }.disabled(requests.pending.contains(item.id))
            } label: { Image(systemName: "ellipsis").frame(width: 21, height: 22) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Chat options")
        }
    }

    private var historySheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Chat history").font(.system(size: 25, design: .serif))
            TextField("Search chats", text: $query).textFieldStyle(.roundedBorder).controlSize(.large)
            ScrollView {
                LazyVStack {
                    let results = recent.filter { item in
                        query.isEmpty || item.title.localizedStandardContains(query) ||
                        item.messages.contains { $0.text.localizedStandardContains(query) }
                    }
                    if results.isEmpty { ContentUnavailableView("No matching chats", systemImage: "bubble.left") }
                    ForEach(results) { item in threadRow(item) }
                }
            }
            HStack {
                Button("New chat") { history = false; nav.beginChat(scope: .all) }
                Spacer()
                Button("Done") { history = false }.keyboardShortcut(.cancelAction)
            }
        }.padding(22).frame(width: 530, height: 460)
    }

    private func conversation(_ item: ChatThread) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    ForEach(item.messages) { message in bubble(message) }
                    if requests.pending.contains(item.id) {
                        HStack { ProgressView().controlSize(.small); Text("Thinking…").foregroundStyle(.secondary) }
                    } else {
                        if let error = requests.errors[item.id] { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
                        if let question = item.messages.last, question.role == "user" {
                            HStack {
                                Button("Retry", systemImage: "arrow.clockwise") {
                                    requests.send(store: store, thread: item, question: question.text, images: question.images)
                                }.accessibilityIdentifier("chat.retry")
                                Button("Edit question") { nav.draftPrompt = question.text }
                            }
                        }
                    }
                    Color.clear.frame(height: 1).id("last")
                }.frame(maxWidth: 672, alignment: .leading).frame(maxWidth: .infinity)
                    .padding(.horizontal, 26).padding(.vertical, 14)
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .onChange(of: item.messages.count) { _, _ in proxy.scrollTo("last", anchor: .bottom) }
            .onChange(of: requests.pending.contains(item.id)) { _, _ in proxy.scrollTo("last", anchor: .bottom) }
        }
    }

    @ViewBuilder private func bubble(_ message: ChatMessage) -> some View {
        let fromUser = message.role == "user"
        let value = readable(message)
        VStack(alignment: fromUser ? .trailing : .leading, spacing: 9) {
            if !message.images.isEmpty { MacChatImageStrip(images: message.images) }
            if fromUser {
                Text(verbatim: value).textSelection(.enabled).padding(.horizontal, 15).padding(.vertical, 12)
                    .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 16))
                    .padding(.leading, 38)
            } else {
                let answer = try? AttributedString(markdown: value, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
                Text(answer ?? AttributedString(value)).textSelection(.enabled).lineSpacing(4).accessibilityIdentifier("chat.response")
                ForEach(Array(message.citations.enumerated()), id: \.offset) { _, source in
                    MacChatCitation(citation: source)
                }
            }
            Button {
                copy(value); copied = message.id
            } label: {
                Label(copied == message.id ? "Copied" : "Copy", systemImage: copied == message.id ? "checkmark" : "doc.on.doc")
                    .font(.caption).foregroundStyle(.secondary)
            }.buttonStyle(.plain)
        }.frame(maxWidth: .infinity, alignment: fromUser ? .trailing : .leading).font(.system(size: 15))
    }

    private func readable(_ message: ChatMessage) -> String {
        guard message.role == "assistant" else { return message.text }
        return message.text.replacingOccurrences(of: #"[ \t]*\[note:[^\]\n]+\]"#, with: "", options: .regularExpression)
    }

    private func pin(_ item: ChatThread) {
        var updated = item; updated.pinned.toggle(); store.saveThread(updated)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
    }
}

private struct MacChatRowStyle: ButtonStyle {
    @State private var hover = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background(.primary.opacity(configuration.isPressed ? 0.10 : (hover ? 0.055 : 0)),
                                       in: RoundedRectangle(cornerRadius: 8)).onHover { hover = $0 }
    }
}

/// A stored answer can outlive an edit, deletion, or transcript replacement.
/// Resolve again before opening it so a stale quote never jumps to unrelated text.
enum MacChatSource: Equatable {
    case transcript(UUID)
    case summary
    case privateNotes
    case title

    static func resolve(_ citation: Citation, in note: Meeting) -> MacChatSource? {
        guard note.id == citation.noteID else { return nil }
        let quote = citation.quote.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = citation.turnID {
            guard let turn = note.turns.first(where: { $0.id == id }),
                  quote.isEmpty || turn.text.localizedCaseInsensitiveContains(quote) else { return nil }
            return .transcript(id)
        }
        guard !quote.isEmpty else { return nil }
        if note.summary.localizedCaseInsensitiveContains(quote) { return .summary }
        if note.privateNotes.localizedCaseInsensitiveContains(quote) { return .privateNotes }
        if note.displayTitle.localizedCaseInsensitiveContains(quote) { return .title }
        return nil
    }
}

private struct MacChatCitation: View {
    @EnvironmentObject private var nav: MacNavigation
    @EnvironmentObject private var store: NotesStore
    let citation: Citation

    var body: some View {
        if let note = store.meeting(citation.noteID), let source = MacChatSource.resolve(citation, in: note) {
            Button {
                nav.openMeeting(note.id, turnID: citation.turnID)
                nav.focusPrivateNotes = source == .privateNotes
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: citation.turnID == nil ? "doc.text" : "quote.opening").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(note.displayTitle).fontWeight(.medium).lineLimit(1)
                            if source == .privateNotes { Text("My notes").font(.caption).foregroundStyle(.secondary) }
                            if source == .summary { Text("Summary").font(.caption).foregroundStyle(.secondary) }
                        }
                        if !citation.quote.isEmpty { Text(citation.quote).foregroundStyle(.secondary).lineLimit(3) }
                    }.multilineTextAlignment(.leading)
                    Spacer()
                    Image(systemName: "arrow.up.right").foregroundStyle(.secondary)
                }.padding(11).font(.system(size: 12)).background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
            }.buttonStyle(.plain).accessibilityIdentifier("chat.citation").help(citation.quote)
        } else {
            Label("Source changed or was removed", systemImage: "doc.badge.clock").font(.caption).foregroundStyle(.secondary)
        }
    }
}

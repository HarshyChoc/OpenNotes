import SwiftUI
import PhotosUI
import AVFoundation
import UIKit

struct ChatView: View {
    @EnvironmentObject private var store: NotesStore
    let scope: ChatScope

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("opennotes.autoSendDictation") private var autoSendDictation = false
    @AppStorage("opennotes.profile.name") private var profileName = ""
    @State private var threadID: UUID?
    private var activeThread: ChatThread? { store.threads.first { $0.id == threadID } }
    private var ink: Color { OpenNotesStyle.primaryText(colorScheme) }
    private var surface: Color { OpenNotesStyle.raisedSurface(colorScheme) }
    @State private var dictationTask: Task<Void, Never>?
    @State private var dictationBusy = false
    @State private var visible = false
    @State private var prompt = ""
    @State private var attachedImages: [Data] = []
    @State private var showHistory = false
    @State private var showActions = false
    @State private var historyQuery = ""
    @State private var isSending = false
    @StateObject private var recorder = MeetingRecorder()
    private var isRecording: Bool { recorder.isRecording }
    @State private var dictationURL: URL?
    @State private var errorMessage: String?
    @State private var copiedToast: String?
    @FocusState private var composerFocused: Bool

    private var threads: [ChatThread] {
        store.threads.filter { $0.scope == scope }.sorted { lhs, rhs in
            if lhs.pinned != rhs.pinned { return lhs.pinned }
            return lhs.updatedAt > rhs.updatedAt
        }
    }
    private var title: String {
        switch scope {
        case .all: return "Ask anything"
        case .meeting(let id): return store.meeting(id)?.displayTitle ?? store.meeting(id)?.title ?? "Note chat"
        case .folder(let id): return store.folders.first(where: { $0.id == id })?.name ?? "Folder chat"
        }
    }
    private var suggestions: [String] {
        switch scope {
        case .all: return ["What should I follow up on?", "Summarize my recent notes", "What decisions need attention?"]
        case .meeting: return ["List action items", "Write a follow-up email", "What questions were asked?"]
        case .folder: return ["What are the key takeaways?", "Which decisions were made?", "List open action items"]
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let thread = activeThread, !thread.messages.isEmpty {
                conversation(thread)
            } else {
                welcome
            }
            composer
        }
        .background(OpenNotesStyle.canvas(colorScheme))
        .foregroundStyle(ink)
        .navigationBarBackButtonHidden()
        .sheet(isPresented: $showActions) {
            ChatActionSheet(scope: scope, instruction: prompt) { message in prompt = ""; toast(message) }
        }
        .sheet(isPresented: $showHistory, onDismiss: { historyQuery = "" }) { historySheet }
        .alert("Something went wrong", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "Please try again.") }
        .overlay(alignment: .top) {
            if let copiedToast { Text(copiedToast).font(.caption.weight(.medium)).padding(.horizontal, 14).padding(.vertical, 9).background(.ultraThinMaterial, in: Capsule()).padding(.top, 8).transition(.move(edge: .top).combined(with: .opacity)) }
        }
        .onAppear { visible = true }
        .onDisappear { visible = false; dictationTask?.cancel(); stopDictationCapture(); dictationBusy = false }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Button { dismiss() } label: { Image(systemName: "chevron.left").font(.system(size: 15, weight: .semibold)).frame(width: 38, height: 38).background(ink.opacity(0.07), in: Circle()) }
                .accessibilityLabel("Back")
            VStack(alignment: .leading, spacing: 2) {
                Text(scopeTitle).font(.system(size: 11, weight: .medium)).foregroundStyle(ink.opacity(0.55))
                Text(title).font(.system(.headline, design: .serif)).lineLimit(1)
            }
            Spacer()
            Button { showActions = true } label: {
                Image(systemName: "square.and.pencil").frame(width: 38, height: 38).background(ink.opacity(0.07), in: Circle())
            }.accessibilityLabel("Edit with Luna").accessibilityIdentifier("chat.actions").disabled(isSending || isRecording || dictationBusy)
            Button { showHistory = true } label: { Image(systemName: "clock.arrow.circlepath").font(.system(size: 16, weight: .medium)).frame(width: 38, height: 38).background(ink.opacity(0.07), in: Circle()) }
                .accessibilityLabel("Chat history").disabled(isSending)
        }.padding(.horizontal, 18).padding(.vertical, 12)
    }

    private var scopeTitle: String {
        switch scope { case .all: return "ALL NOTES"; case .meeting: return "NOTE"; case .folder: return "FOLDER" }
    }

    private var welcome: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Spacer(minLength: 70)
                Text(welcomeTitle).font(.system(size: 32, weight: .regular, design: .serif)).tracking(-0.6)
                Text(welcomeSubtitle).font(.system(size: 15)).foregroundStyle(ink.opacity(0.62)).fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 9) {
                    ForEach(suggestions, id: \.self) { suggestion in
                        Button { prompt = suggestion; Task { await send() } } label: {
                            HStack(alignment: .center, spacing: 12) { Image(systemName: "sparkle").foregroundStyle(OpenNotesStyle.accentText(colorScheme)); Text(suggestion).foregroundStyle(ink.opacity(0.9)); Spacer(); Image(systemName: "arrow.up.left").font(.system(size: 11, weight: .semibold)).foregroundStyle(ink.opacity(0.45)) }
                                .font(.system(size: 14)).padding(14).background(ink.opacity(0.055), in: RoundedRectangle(cornerRadius: 15))
                        }.buttonStyle(.plain)
                    }
                }.padding(.top, 8)
            }.padding(.horizontal, 22).padding(.bottom, 24).frame(maxWidth: 640, alignment: .leading).frame(maxWidth: .infinity)
        }
    }

    private var welcomeTitle: String { switch scope { case .all: return profileName.isEmpty ? "What’s on your mind?" : "Hi, \(profileName.split(separator: " ").first.map(String.init) ?? profileName)."; case .meeting: return "Explore this note"; case .folder: return "Ask about this folder" } }
    private var welcomeSubtitle: String { switch scope { case .all: return "Ask across your notes. Luna will find the details and point you to the source."; case .meeting: return "Ask a question about this conversation, its decisions, or what to do next."; case .folder: return "Find themes, decisions, and follow-ups across the notes in this folder." } }

    private func conversation(_ thread: ChatThread) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    ForEach(thread.messages) { message in
                        messageView(message).id(message.id)
                    }
                    if thread.messages.last?.role == "user", !isSending, let unanswered = thread.messages.last {
                        Button("Retry response", systemImage: "arrow.clockwise") {
                            Task { await submit(unanswered.text, images: unanswered.images) }
                        }.buttonStyle(.bordered).accessibilityIdentifier("chat.retry")
                    }
                    if isSending { HStack(spacing: 9) { ProgressView().tint(OpenNotesStyle.accent); Text("Thinking…").font(.caption).foregroundStyle(ink.opacity(0.55)) }.padding(.leading, 4) }
                    Color.clear.frame(height: 1).id("bottom")
                }.padding(.horizontal, 18).padding(.vertical, 24).frame(maxWidth: 700).frame(maxWidth: .infinity)
            }.onChange(of: thread.messages.count) { _, _ in withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) } }
        }
    }

    @ViewBuilder private func messageView(_ message: ChatMessage) -> some View {
        if message.role == "user" {
            HStack { Spacer(minLength: 30); VStack(alignment: .trailing, spacing: 8) {
                if !message.images.isEmpty { imageStrip(message.images, height: 110) }
                Text(message.text).font(.system(size: 15)).foregroundStyle(ink).padding(.horizontal, 15).padding(.vertical, 12).background(surface, in: RoundedRectangle(cornerRadius: 18))
            } }.frame(maxWidth: .infinity)
        } else {
            let readable = message.text.replacingOccurrences(of: #"\s*\[note:[^\]\n]+\]"#, with: "", options: .regularExpression)
            VStack(alignment: .leading, spacing: 12) {
                NoteMarkdown(text: readable).accessibilityIdentifier("chat.response").font(.system(size: 15)).lineSpacing(4).textSelection(.enabled)
                if !message.images.isEmpty { imageStrip(message.images, height: 160) }
                if !message.citations.isEmpty {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("SOURCES").font(.system(size: 10, weight: .semibold)).tracking(1.1).foregroundStyle(ink.opacity(0.48))
                        ForEach(Array(message.citations.enumerated()), id: \.offset) { _, citation in citationLink(citation) }
                    }.padding(.top, 2)
                }
                HStack(spacing: 17) {
                    Button { UIPasteboard.general.string = readable; toast("Copied") } label: { Image(systemName: "doc.on.doc") }
                        .accessibilityLabel("Copy response")
                    Button { copyImage(readable) } label: { Image(systemName: "photo.on.rectangle.angled") }
                        .accessibilityLabel("Copy response as image")
                    Spacer()
                    feedbackButton(message, value: 1, icon: "hand.thumbsup")
                    feedbackButton(message, value: -1, icon: "hand.thumbsdown")
                }.font(.system(size: 14)).foregroundStyle(ink.opacity(0.5)).padding(.top, 2)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func citationLink(_ citation: Citation) -> some View {
        let note = store.meeting(citation.noteID)
        if let note {
            let verifiedTurnID = citation.turnID.flatMap { id in note.turns.first(where: { $0.id == id && (citation.quote.isEmpty || $0.text.localizedCaseInsensitiveContains(citation.quote)) })?.id }
            let privateMatch = verifiedTurnID == nil && !citation.quote.isEmpty && note.privateNotes.localizedCaseInsensitiveContains(citation.quote)
            NavigationLink { MeetingView(id: citation.noteID, turnID: verifiedTurnID, initiallyPrivate: privateMatch, citedQuote: citation.quote).environmentObject(store) } label: {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: verifiedTurnID == nil ? "doc.text" : "quote.opening").font(.system(size: 12)).foregroundStyle(OpenNotesStyle.accentText(colorScheme)).padding(.top, 2)
                    VStack(alignment: .leading, spacing: 4) { Text(note.displayTitle).font(.system(size: 13, weight: .medium)); if !citation.quote.isEmpty { Text("“\(citation.quote)”").font(.system(size: 12)).foregroundStyle(ink.opacity(0.58)).lineLimit(2) } }
                    Spacer(minLength: 0); Image(systemName: "arrow.up.right").font(.system(size: 10)).foregroundStyle(ink.opacity(0.4)).padding(.top, 3)
                }.padding(11).background(ink.opacity(0.055), in: RoundedRectangle(cornerRadius: 12))
            }.buttonStyle(.plain).accessibilityIdentifier("chat.citation")
        }
    }

    private func feedbackButton(_ message: ChatMessage, value: Int, icon: String) -> some View {
        Button { if var thread = activeThread, let index = thread.messages.firstIndex(where: { $0.id == message.id }) { thread.messages[index].feedback = thread.messages[index].feedback == value ? 0 : value; store.saveThread(thread) } } label: { Image(systemName: message.feedback == value ? icon + ".fill" : icon).foregroundStyle(message.feedback == value ? OpenNotesStyle.accent : ink.opacity(0.5)) }
            .accessibilityLabel(value > 0 ? "Helpful response" : "Unhelpful response")
    }

    private var composer: some View {
        VStack(spacing: 9) {
            if !attachedImages.isEmpty { imageStrip(attachedImages, height: 62, removable: true) }
            HStack(alignment: .bottom, spacing: 10) {
                PhotoAttachmentButton { image in
                    guard attachedImages.count < 4 else { errorMessage = "You can attach up to four photos."; return }
                    attachedImages.append(image)
                } onFailure: { errorMessage = $0 }
                Menu {
                    Label("GPT-6 Luna", systemImage: "checkmark")
                } label: {
                    Text("Luna").font(.caption.weight(.semibold)).padding(.vertical, 12)
                }.accessibilityLabel("Model: GPT-6 Luna")
                TextField(placeholder, text: $prompt, axis: .vertical)
                    .font(.system(size: 15)).lineLimit(1...5).focused($composerFocused).submitLabel(.send)
                    .onSubmit { Task { await send() } }.padding(.vertical, 11)
                    .accessibilityIdentifier("chat.composer")
                if dictationBusy {
                    ProgressView().frame(width: 38, height: 38).accessibilityLabel("Transcribing dictation")
                } else if isRecording || (prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachedImages.isEmpty) {
                    Button { toggleRecording() } label: { Image(systemName: isRecording ? "stop.fill" : "mic.fill").font(.system(size: 15, weight: .semibold)).foregroundStyle(isRecording ? .red : Color(red: 0.15, green: 0.15, blue: 0.15)).frame(width: 38, height: 38).background(isRecording ? .red.opacity(0.16) : OpenNotesStyle.accent, in: Circle()) }.accessibilityLabel(isRecording ? "Stop dictation" : "Dictate prompt")
                } else {
                    Button { Task { await send() } } label: { Image(systemName: "arrow.up").font(.system(size: 14, weight: .bold)).foregroundStyle(.black).frame(width: 38, height: 38).background(OpenNotesStyle.accent, in: Circle()) }.disabled(isSending).accessibilityLabel("Send").accessibilityIdentifier("chat.send")
                }
            }.padding(.horizontal, 8).padding(.leading, 3).background(surface, in: RoundedRectangle(cornerRadius: 21)).overlay(RoundedRectangle(cornerRadius: 21).stroke(ink.opacity(0.08), lineWidth: 1))
        }.padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 10).background(.ultraThinMaterial.opacity(0.45))
    }

    private var placeholder: String { switch scope { case .all: return "Ask across your notes…"; case .meeting: return "Ask about this note…"; case .folder: return "Ask about folder…" } }

    private func imageStrip(_ images: [Data], height: CGFloat, removable: Bool = false) -> some View {
        ScrollView(.horizontal, showsIndicators: false) { HStack(spacing: 8) { ForEach(Array(images.enumerated()), id: \.offset) { index, data in
            if let image = UIImage(data: data) { ZStack(alignment: .topTrailing) { Image(uiImage: image).resizable().scaledToFill().frame(width: height * 1.3, height: height).clipped().clipShape(RoundedRectangle(cornerRadius: 11)); if removable { Button { attachedImages.remove(at: index) } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(ink).padding(6).background(.black.opacity(0.65), in: Circle()) }.padding(4) } } }
        } } }.frame(height: height).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var historySheet: some View {
        NavigationStack {
            List {
                if filteredThreads.isEmpty { ContentUnavailableView(historyQuery.isEmpty ? "No chats yet" : "No matching chats", systemImage: "bubble.left.and.bubble.right", description: Text(historyQuery.isEmpty ? "Your conversations in this scope will appear here." : "Try another search.")) }
                let pinned = filteredThreads.filter(\.pinned)
                if !pinned.isEmpty { Section("Pinned") { ForEach(pinned) { historyRow($0) } } }
                let grouped = Dictionary(grouping: filteredThreads.filter { !$0.pinned }) { Calendar.current.startOfDay(for: $0.updatedAt) }
                ForEach(grouped.keys.sorted(by: >), id: \.self) { day in
                    Section(day.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())) {
                        ForEach(grouped[day] ?? []) { historyRow($0) }
                    }
                }
            }.searchable(text: $historyQuery, prompt: "Search conversations").scrollContentBackground(.hidden).background(OpenNotesStyle.canvas(colorScheme)).navigationTitle("Chat history").navigationBarTitleDisplayMode(.inline).toolbar { ToolbarItem(placement: .topBarTrailing) { Button("New chat") { threadID = nil; prompt = ""; attachedImages = []; showHistory = false } } }
        }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
    }

    private func historyRow(_ thread: ChatThread) -> some View {
        Button { threadID = thread.id; showHistory = false } label: {
            VStack(alignment: .leading, spacing: 5) {
                Text(thread.title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                Text(thread.messages.last?.text ?? "New conversation").font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }.padding(.vertical, 4)
        }
        .listRowBackground(surface)
        .contextMenu { pin(thread); delete(thread) }
        .swipeActions(edge: .leading) { pin(thread).tint(OpenNotesStyle.accentText(colorScheme)) }
        .swipeActions(edge: .trailing) { delete(thread) }
    }

    private func pin(_ thread: ChatThread) -> some View {
        Button {
            if var current = store.threads.first(where: { $0.id == thread.id }) {
                current.pinned.toggle(); store.saveThread(current)
            }
        } label: { Label(thread.pinned ? "Unpin" : "Pin", systemImage: thread.pinned ? "pin.slash" : "pin") }
    }

    private func delete(_ thread: ChatThread) -> some View {
        Button(role: .destructive) {
            if threadID == thread.id { threadID = nil }
            store.deleteThread(thread.id)
        } label: { Label("Delete", systemImage: "trash") }
    }

    private var filteredThreads: [ChatThread] {
        guard !historyQuery.isEmpty else { return threads }
        return threads.filter { thread in thread.title.localizedCaseInsensitiveContains(historyQuery) || thread.messages.contains { $0.text.localizedCaseInsensitiveContains(historyQuery) } }
    }

    @MainActor private func send() async {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isSending, !isRecording, !text.isEmpty || !attachedImages.isEmpty else { return }
        let images = attachedImages
        let question = text.isEmpty ? "What does this photo show in the context of my notes?" : text
        prompt = ""; attachedImages = []; composerFocused = false
        await submit(question, images: images)
    }

    @MainActor private func submit(_ question: String, images: [Data]) async {
        guard !isSending else { return }
        isSending = true
        defer { isSending = false }
        let thread = activeThread ?? ChatThread(scope: scope, title: String(question.prefix(72)))
        if activeThread == nil { store.saveThread(thread); threadID = thread.id }
        do { try await store.respond(threadID: thread.id, scope: scope, question: question, images: images) }
        catch {
            if activeThread?.messages.last?.role != "user" { prompt = question; attachedImages = images }
            errorMessage = error.localizedDescription
        }
    }

    private func stopDictationCapture() {
        recorder.pause()
        if let url = dictationURL { try? FileManager.default.removeItem(at: url); dictationURL = nil }
    }

    private func toggleRecording() {
        if isRecording, let url = dictationURL {
            recorder.pause()
            dictationURL = nil
            transcribeDictation(url)
            return
        }
        guard !dictationBusy, !isSending else { return }
        guard store.activeID == nil else { errorMessage = "Pause the meeting recording before dictating a question."; return }
        dictationBusy = true
        dictationTask = Task {
            defer { dictationBusy = false }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("dictation-\(UUID().uuidString).m4a")
            do {
                try await recorder.start(fileURL: url)
                dictationURL = url
                guard visible, !Task.isCancelled else { stopDictationCapture(); return }
                recorder.onInterruption = {
                    dictationURL = nil
                    transcribeDictation(url, autoSend: false)
                }
            } catch {
                try? FileManager.default.removeItem(at: url)
                if visible { errorMessage = error.localizedDescription }
            }
        }
    }

    private func transcribeDictation(_ url: URL, autoSend: Bool = true) {
        dictationBusy = true
        dictationTask = Task {
            defer { try? FileManager.default.removeItem(at: url); dictationBusy = false }
            do {
                let words = try await store.dictate(url)
                guard !Task.isCancelled, visible else { return }
                prompt += prompt.isEmpty ? words : " " + words
                if autoSend && autoSendDictation { await send() }
            } catch { if !Task.isCancelled { errorMessage = error.localizedDescription } }
        }
    }

    private func copyImage(_ text: String) {
        let paragraph = NSMutableParagraphStyle(); paragraph.lineSpacing = 7
        let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 31), .foregroundColor: UIColor.white, .paragraphStyle: paragraph]
        let measured = (text as NSString).boundingRect(with: CGSize(width: 784, height: 100_000), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attrs, context: nil)
        guard measured.height < 14000 else { errorMessage = "This response is too long for one image. Copy the text to keep the complete response."; return }
        let imageSize = CGSize(width: 900, height: max(180, ceil(measured.height) + 116))
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: imageSize, format: format)
        let image = renderer.image { ctx in
            UIColor(red: 0.13, green: 0.13, blue: 0.13, alpha: 1).setFill(); ctx.fill(CGRect(origin: .zero, size: imageSize))
            (text as NSString).draw(in: CGRect(x: 58, y: 58, width: 784, height: max(60, measured.height + 8)), withAttributes: attrs)
        }
        UIPasteboard.general.image = image; toast("Image copied")
    }

    private func toast(_ text: String) { withAnimation { copiedToast = text }; DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { withAnimation { copiedToast = nil } } }
    @Environment(\.dismiss) private var environmentDismiss
    private func dismiss() { environmentDismiss() }
}


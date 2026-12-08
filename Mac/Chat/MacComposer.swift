import SwiftUI
import AVFoundation

/// Keep a request alive across the transition from an embedded composer into Chat.
/// NotesStore owns the actual transcript and enforces one response per thread.
@MainActor final class MacChatRequests: ObservableObject {
    static let shared = MacChatRequests()
    @Published private(set) var pending: Set<UUID> = []
    @Published private(set) var errors: [UUID: String] = [:]

    func send(store: NotesStore, thread: ChatThread, question: String, images: [Data]) {
        let id = thread.id
        guard pending.insert(id).inserted else { return }
        errors[id] = nil
        Task {
            defer { pending.remove(id) }
            do {
                try await store.respond(threadID: id, scope: thread.scope, question: question,
                                        images: images, selection: Set(thread.selectedMeetingIDs ?? []))
            } catch {
                if store.threads.contains(where: { $0.id == id }) { errors[id] = error.localizedDescription }
            }
        }
    }

    func forget(_ id: UUID) { errors[id] = nil }
}

struct MacComposer: View {
    let scope: ChatScope
    var selection: Set<UUID> = []
    let suggestion: String
    @EnvironmentObject private var store: NotesStore

    var body: some View {
        Draft(scope: scope, selection: selection, suggestion: suggestion)
            .id(ComposerLocation(notebook: store.notebookDirectory, scope: scope, selection: selection))
    }

    private struct ComposerLocation: Hashable {
        let notebook: URL
        let scope: ChatScope
        let selection: Set<UUID>
    }

    private struct Draft: View {
        let scope: ChatScope
        let selection: Set<UUID>
        let suggestion: String
        @State private var text = ""
        var body: some View {
            MacPromptField(scope: scope, selection: selection, suggestion: suggestion, text: $text)
        }
    }
}

struct MacPromptField: View {
    let scope: ChatScope
    var selection: Set<UUID> = []
    var suggestion: String?
    var thread: ChatThread?
    @Binding var text: String
    @EnvironmentObject private var store: NotesStore
    @EnvironmentObject private var nav: MacNavigation
    @Environment(\.colorScheme) private var scheme
    @ObservedObject private var requests = MacChatRequests.shared
    @FocusState private var focused: Bool
    @State private var attachments: [Data] = []
    @State private var importer = false
    @State private var importing = false
    @State private var errorMessage: String?
    @State private var showSources = false
    @State private var recorder: AVAudioRecorder?
    @State private var dictating = false
    @State private var voiceTask: Task<Void, Never>?
    @State private var fileTask: Task<Void, Never>?

    private var isChat: Bool { suggestion == nil }
    private var isSending: Bool { thread.map { requests.pending.contains($0.id) } ?? false }
    private var hasInput: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty }
    private var recording: Bool { recorder != nil }
    private var busy: Bool { importing || dictating || recording || isSending }
    private var expanded: Bool { isChat || focused || hasInput || busy || errorMessage != nil }
    private var sourceName: String {
        if !selection.isEmpty { return selection.count == 1 ? "1 selected note" : "\(selection.count) selected notes" }
        switch scope {
        case .all: return "All notes"
        case .meeting(let id): return store.meeting(id)?.displayTitle ?? "Missing meeting"
        case .folder(let id): return store.folders.first(where: { $0.id == id })?.name ?? "Missing folder"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: expanded ? 11 : 0) {
            if !attachments.isEmpty {
                MacChatImageStrip(images: attachments) { index in attachments.remove(at: index) }
            }
            HStack(spacing: 9) {
                if !expanded { Image(systemName: "sparkle").foregroundStyle(.secondary).font(.system(size: 16)) }
                TextField("Ask anything", text: $text, axis: .vertical)
                    .textFieldStyle(.plain).font(.system(size: 15)).lineLimit(1...7)
                    .focused($focused).accessibilityIdentifier("chat.composer")
                    .onSubmit { submit() }
                    .onKeyPress(.return, phases: .down) { press in
                        if press.modifiers.contains(.shift) || press.modifiers.contains(.option) { return .ignored }
                        submit(); return .handled
                    }
                if !expanded, let suggestion {
                    Button {
                        let recipes = MacRecipe.catalog
                        text = recipes.first { $0.name.caseInsensitiveCompare(suggestion) == .orderedSame }?.prompt ?? suggestion
                        focused = true
                    } label: {
                        Label(suggestion, systemImage: "book.closed").lineLimit(1)
                            .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(.primary.opacity(0.055), in: Capsule())
                    }.buttonStyle(.plain).help("Use recipe and edit before sending")
                }
            }.frame(minHeight: expanded ? 24 : 32)
            if expanded { tools }
            if let errorMessage {
                HStack(alignment: .top) {
                    Text(errorMessage).foregroundStyle(.orange).textSelection(.enabled)
                    Spacer()
                    Button { self.errorMessage = nil } label: { Image(systemName: "xmark") }.help("Dismiss error")
                }.font(.caption).buttonStyle(.plain)
            }
        }
        .padding(.vertical, 12).padding(.horizontal, 15)
        .frame(maxWidth: 672, minHeight: 56)
        .background(scheme == .dark ? Color(white: 54 / 255) : Color(nsColor: .textBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(.primary.opacity(focused ? 0.25 : 0.13)) }
        .shadow(color: .black.opacity(scheme == .dark ? 0.14 : 0.07), radius: 10, y: 3)
        .fileImporter(isPresented: $importer, allowedContentTypes: MacChatFiles.supported, allowsMultipleSelection: true) { result in
            do { loadFiles(try result.get()) }
            catch { if (error as? CocoaError)?.code != .userCancelled { errorMessage = error.localizedDescription } }
        }
        .sheet(isPresented: $showSources) {
            MacSourcePicker(title: "Choose notes", single: false, selected: selection) { ids in
                changeScope(.all, selection: ids)
            }
        }
        .onAppear { if isChat { focused = true } }
        .onDisappear {
            voiceTask?.cancel(); fileTask?.cancel()
            discardRecording(); dictating = false; importing = false
        }
        .onChange(of: store.activeID) { _, id in
            if id != nil, recording {
                discardRecording()
                errorMessage = "Dictation stopped when the meeting recording started."
            }
        }
    }

    private var tools: some View {
        HStack(spacing: 13) {
            Button { importer = true } label: { Image(systemName: "plus").frame(width: 19, height: 24) }
                .disabled(importing || attachments.count >= MacChatFiles.capacity)
                .help("Attach images, PDF pages or text as images (up to four)").accessibilityLabel("Attach files")
            if isChat && thread == nil {
                Menu {
                    Button("All notes") { changeScope(.all) }
                    Button("Select notes…") { showSources = true }
                    if !store.folders.isEmpty {
                        Menu("Folders") {
                            ForEach(store.folders) { folder in Button(folder.name) { changeScope(.folder(folder.id)) } }
                        }
                    }
                } label: {
                    Label(sourceName, systemImage: "doc.text").lineLimit(1).truncationMode(.tail)
                }.menuStyle(.borderlessButton).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 200, alignment: .leading).disabled(busy)
            } else {
                Label(sourceName, systemImage: "doc.text").lineLimit(1).truncationMode(.tail).help(sourceName)
            }
            Spacer(minLength: 2)
            if importing || dictating {
                ProgressView().controlSize(.small)
                Text(importing ? "Preparing…" : "Transcribing…").lineLimit(1)
            } else {
                Text("Luna").fontWeight(.medium).help("Luna uses the AI server configured in Settings.")
            }
            if recording {
                Button { discardRecording() } label: { Image(systemName: "xmark.circle") }.help("Discard recording")
            }
            Button { toggleDictation() } label: {
                Image(systemName: recording ? "stop.circle.fill" : "mic").font(.system(size: recording ? 19 : 15))
                    .foregroundStyle(recording ? Color.red : Color.primary).frame(width: 20, height: 24)
            }.disabled(dictating || isSending).help(recording ? "Stop and transcribe" : "Dictate a prompt with Luna")
                .accessibilityLabel(recording ? "Stop and transcribe" : "Dictate a prompt")
            Button { submit() } label: {
                Image(systemName: "arrow.up").font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(scheme == .dark ? Color.black : Color.white)
                    .frame(width: 27, height: 27).background(Color.primary.opacity(hasInput && !busy ? 0.94 : 0.24), in: Circle())
            }.disabled(!hasInput || busy).accessibilityIdentifier("chat.send").accessibilityLabel("Send").help("Send (Return)")
        }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.secondary)
    }

    private func changeScope(_ target: ChatScope, selection ids: Set<UUID> = []) {
        // This menu is only available before the first send. Keep pending pages
        // and draft text in the same composer while the user adjusts its scope.
        nav.chatScope = target
        nav.chatSelection = ids
    }

    private func submit() {
        guard !busy, hasInput else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let question = trimmed.isEmpty ? "Describe the attached material and summarize the main points." : trimmed
        guard question.unicodeScalars.count <= 8000 else { errorMessage = "Use at most 8,000 characters."; return }
        let eligible = store.meetings.filter { note in
            if !selection.isEmpty && !selection.contains(note.id) { return false }
            switch scope {
            case .all: return true
            case .meeting(let id): return note.id == id
            case .folder(let id): return note.folderIDs.contains(id)
            }
        }
        guard selection.isEmpty || selection.count == eligible.count else {
            errorMessage = "One or more selected notes are unavailable. Start a new chat with the remaining notes."; return
        }
        guard !eligible.isEmpty || !attachments.isEmpty else {
            errorMessage = "Add a note or attach a file before asking Luna."; return
        }
        var target = thread ?? ChatThread(scope: scope, title: String(question.prefix(72)))
        if thread == nil {
            target.selectedMeetingIDs = selection.isEmpty ? nil : Array(selection)
            store.saveThread(target)
            guard store.threads.contains(where: { $0.id == target.id }) else {
                errorMessage = store.notice ?? "Couldn’t save this chat."; return
            }
        }
        let pages = attachments
        text = ""; attachments = []; errorMessage = nil
        if thread == nil { nav.beginChat(scope: scope, selection: selection, threadID: target.id) }
        requests.send(store: store, thread: target, question: question, images: pages)
        focused = true
    }

    private func loadFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        errorMessage = nil; importing = true
        let available = MacChatFiles.capacity - attachments.count
        fileTask = Task {
            defer { importing = false }
            do {
                let pages = try await Task.detached(priority: .userInitiated) {
                    try MacChatFiles.load(urls, available: available)
                }.value
                if !Task.isCancelled { attachments += pages; focused = true }
            } catch { if !Task.isCancelled { errorMessage = error.localizedDescription } }
        }
    }

    private func discardRecording() {
        guard let recorder else { return }
        recorder.stop()
        try? FileManager.default.removeItem(at: recorder.url)
        self.recorder = nil
    }

    private func toggleDictation() {
        errorMessage = nil
        if let recorder {
            recorder.stop(); self.recorder = nil
            let url = recorder.url
            dictating = true
            voiceTask = Task {
                defer { dictating = false; try? FileManager.default.removeItem(at: url) }
                do {
                    let words = try await store.dictate(url)
                    guard !Task.isCancelled else { return }
                    text += (text.isEmpty ? "" : " ") + words; focused = true
                } catch { if !Task.isCancelled { errorMessage = error.localizedDescription } }
            }
            return
        }
        guard store.activeID == nil else { errorMessage = "Pause your meeting recording before dictating."; return }
        dictating = true
        voiceTask = Task {
            defer { dictating = false }
            let allowed = await AVCaptureDevice.requestAccess(for: .audio)
            guard !Task.isCancelled else { return }
            guard allowed else { errorMessage = "Allow microphone access in System Settings → Privacy & Security → Microphone."; return }
            guard store.activeID == nil else { errorMessage = "Pause your meeting recording before dictating."; return }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("luna-\(UUID().uuidString).m4a")
            do {
                let audio = try AVAudioRecorder(url: url, settings: [
                    AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: 24_000, AVNumberOfChannelsKey: 1
                ])
                guard audio.record() else { throw NotebookError.message("Couldn’t start dictation. Check your input device.") }
                recorder = audio
            } catch { try? FileManager.default.removeItem(at: url); errorMessage = error.localizedDescription }
        }
    }
}

struct MacChatImageStrip: View {
    let images: [Data]
    var remove: ((Int) -> Void)?
    @State private var preview: NSImage?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(images.indices, id: \.self) { index in
                    if let image = NSImage(data: images[index]) {
                        Button { preview = image } label: {
                            Image(nsImage: image).resizable().scaledToFill().frame(width: 74, height: 66)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                        }.buttonStyle(.plain).help("Preview attachment \(index + 1)")
                            .overlay(alignment: .topTrailing) {
                                if let remove {
                                    Button { remove(index) } label: {
                                        Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                                            .foregroundStyle(.white, .black.opacity(0.8)).font(.system(size: 17))
                                    }.buttonStyle(.plain).padding(3).help("Remove attachment")
                                }
                            }
                    }
                }
            }
        }.frame(height: 68)
            .sheet(isPresented: Binding(get: { preview != nil }, set: { if !$0 { preview = nil } })) {
                VStack {
                    if let preview {
                        ScrollView([.horizontal, .vertical]) { Image(nsImage: preview) }.frame(width: 620, height: 490)
                    }
                    Button("Done") { preview = nil }.keyboardShortcut(.defaultAction)
                }.padding()
            }
    }
}

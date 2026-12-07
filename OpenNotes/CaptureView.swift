import SwiftUI
import PhotosUI
import AVFoundation
import UIKit

struct CaptureView: View {
    @EnvironmentObject private var store: NotesStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    @FocusState private var focused: Field?
    let id: UUID
    private enum Field { case title, notes }
    @State private var showImporter = false
    @State private var showEnd = false
    @State private var showDiscard = false
    @State private var showFolders = false
    @State private var showAttendees = false
    @State private var photoError: String?

    private var meeting: Meeting? { store.meeting(id) }
    private var recording: Bool { store.activeID == id }
    private var elapsed: Double { recording ? store.elapsed : meeting?.duration ?? 0 }
    private var clock: String { String(format: "%02d:%02d", Int(elapsed) / 60, Int(elapsed) % 60) }
    private var suggestion: AgendaEvent? {
        guard meeting?.eventID == nil else { return nil }
        return store.agenda.first { $0.start <= .now && $0.end >= .now && $0.id != meeting?.dismissedEventSuggestion }
    }
    private var processing: Bool { meeting?.status == .transcribing || meeting?.status == .summarizing }
    private var primary: Color { OpenNotesStyle.primaryText(scheme) }
    private var surface: Color { OpenNotesStyle.raisedSurface(scheme) }
    private func field(_ key: WritableKeyPath<Meeting, String>) -> Binding<String> {
        Binding(get: { meeting?[keyPath: key] ?? "" }, set: { value in if meeting?[keyPath: key] != value { store.update(id) { $0[keyPath: key] = value } } })
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 19) {
                    TextField("Untitled note", text: field(\.title), axis: .vertical)
                        .font(OpenNotesStyle.editorial(32)).focused($focused, equals: .title)
                        .accessibilityLabel("Note title").accessibilityIdentifier("capture.title")
                    if let event = suggestion {
                        HStack {
                            Text("Link to \(event.title)?").font(.subheadline)
                            Spacer()
                            Button { associate(event) } label: { Image(systemName: "checkmark.circle.fill") }.accessibilityLabel("Link calendar event")
                            Button { store.update(id) { $0.dismissedEventSuggestion = event.id } } label: { Image(systemName: "xmark.circle") }.accessibilityLabel("Dismiss suggestion")
                        }.padding(12).background(surface, in: RoundedRectangle(cornerRadius: 14))
                    }
                    if let meeting {
                        HStack {
                            Button { showAttendees = true } label: {
                                Label(meeting.createdAt.formatted(date: .abbreviated, time: .omitted), systemImage: "calendar")
                                if !meeting.attendees.isEmpty { Text("· \(meeting.attendees.count)"); Image(systemName: "person.2") }
                            }.accessibilityLabel("Meeting date and attendees")
                            Button { showFolders = true } label: { Image(systemName: "folder.badge.plus") }.accessibilityLabel("Add to folder")
                        }.font(.caption.weight(.medium)).buttonStyle(.bordered)
                    }
                    TextEditor(text: field(\.privateNotes)).focused($focused, equals: .notes)
                        .scrollContentBackground(.hidden).font(.body).frame(minHeight: 220)
                        .overlay(alignment: .topLeading) {
                            if meeting?.privateNotes.isEmpty != false {
                                Text("Add your own notes…").foregroundStyle(.secondary).padding(.top, 8).padding(.leading, 5)
                                    .allowsHitTesting(false).accessibilityHidden(true)
                            }
                        }
                        .accessibilityLabel("My notes").accessibilityIdentifier("capture.privateNotes")
                    if let photos = meeting?.photos, !photos.isEmpty {
                        ScrollView(.horizontal) { HStack { ForEach(Array(photos.enumerated()), id: \.offset) { index, data in
                            if let image = UIImage(data: data) {
                                Image(uiImage: image).resizable().scaledToFill().frame(width: 90, height: 90)
                                    .clipShape(RoundedRectangle(cornerRadius: 12)).accessibilityLabel("Attached photo \(index + 1)")
                            }
                        } } }
                    }
                    if let failure = meeting?.failure ?? store.notice {
                        Text(failure).font(.footnote).foregroundStyle(.secondary)
                        if AVAudioApplication.shared.recordPermission == .denied {
                            Button("Open microphone settings") {
                                if let settings = URL(string: UIApplication.openSettingsURLString) { openURL(settings) }
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(22)
            }.scrollDismissesKeyboard(.interactively)
            transport
        }
        .foregroundStyle(primary).background(OpenNotesStyle.canvas(scheme).ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showFolders) { FileMeetingView(meetingID: id) }
        .sheet(isPresented: $showAttendees) { MeetingAttendeesView(meetingID: id) }
        .confirmationDialog("Finish this note?", isPresented: $showEnd, titleVisibility: .visible) {
            Button("End and generate notes") { focused = nil; Task { await store.finish(id) } }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Discard this draft?", isPresented: $showDiscard, titleVisibility: .visible) {
            Button("Move to trash", role: .destructive) { store.trash(id); if store.meeting(id) == nil { dismiss() } }
            Button("Keep draft", role: .cancel) {}
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.audio]) { result in
            if case let .success(url) = result { Task { await store.importAudio(url, into: id) } }
        }
        .alert("Photo attachment", isPresented: Binding(get: { photoError != nil }, set: { if !$0 { photoError = nil } })) {
            Button("OK") { photoError = nil }
        } message: { Text(photoError ?? "") }
        .onChange(of: meeting?.status) { _, status in if status == .ready { dismiss() } }
    }

    private var header: some View {
        HStack {
            Button { dismiss() } label: { Image(systemName: "chevron.down").frame(width: 42, height: 42) }
                .accessibilityLabel("Collapse note").accessibilityIdentifier("capture.close")
            Spacer()
            PhotoAttachmentButton { data in store.update(id) { $0.photos.append(data) } } onFailure: { photoError = $0 }
            Menu {
                Button("Choose audio file", systemImage: "waveform") { showImporter = true }
                Button("Discard note", systemImage: "trash", role: .destructive) { showDiscard = true }
            } label: { Image(systemName: "ellipsis").frame(width: 42, height: 42) }
                .accessibilityLabel("More recording options").disabled(processing)
        }.padding(.horizontal, 15).padding(.top, 8)
    }

    @ViewBuilder private var transport: some View {
        if processing {
            HStack { ProgressView(); Text(meeting?.status == .transcribing ? "Uploading recording…" : "Generating notes…") }
                .frame(maxWidth: .infinity).padding(18).background(surface, in: Capsule()).padding()
        } else if focused != nil {
            HStack {
                Button {
                    if recording { store.pauseCapture() } else { Task { await store.startCapture(id) } }
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: recording ? "pause.fill" : "play.fill")
                        Text(clock).monospacedDigit()
                    }.font(.subheadline.weight(.semibold)).padding(.horizontal, 14).frame(height: 39)
                        .foregroundStyle(recording ? Color.black : primary)
                        .background(recording ? OpenNotesStyle.accent : surface, in: Capsule())
                }.accessibilityLabel(recording ? "Pause recording" : "Resume recording")
                    .accessibilityIdentifier(recording ? "capture.pause" : "capture.resume")
                Spacer()
                Button { focused = nil } label: {
                    Image(systemName: "keyboard.chevron.compact.down").frame(width: 44, height: 39).background(surface, in: Capsule())
                }.accessibilityLabel("Hide keyboard")
            }.padding(.horizontal, 16).padding(.bottom, 6)
        } else {
            HStack(spacing: 12) {
                Button { if recording { store.pauseCapture() } else { Task { await store.startCapture(id) } } } label: {
                    Image(systemName: recording ? "pause.fill" : "play.fill").frame(width: 40, height: 40)
                        .background((recording ? Color.black : primary).opacity(0.1), in: Circle())
                }.accessibilityLabel(recording ? "Pause recording" : "Resume recording")
                    .accessibilityIdentifier(recording ? "capture.pause" : "capture.resume")
                if recording {
                    HStack(spacing: 2) {
                        ForEach(0..<6) { index in
                            Capsule().frame(width: 3, height: 4 + CGFloat(store.level) * CGFloat([11, 22, 16, 24, 14, 8][index]))
                        }
                    }.accessibilityHidden(true)
                }
                Text(clock).font(.subheadline.weight(.semibold)).monospacedDigit()
                Spacer()
                Button(meeting?.status == .failed ? "Retry" : "End") {
                    if meeting?.status == .failed { Task { await store.retry(id) } } else { showEnd = true }
                }
                .font(.subheadline.weight(.semibold)).foregroundStyle(.black).padding(.horizontal, 19).frame(height: 39)
                .background(.white, in: Capsule())
                .disabled(meeting?.audioFiles.isEmpty != false && meeting?.turns.isEmpty != false)
                .accessibilityIdentifier("capture.finish")
            }.foregroundStyle(recording ? .black : primary)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(recording ? OpenNotesStyle.accent : surface, in: Capsule()).padding(.horizontal, 16).padding(.bottom, 8)
        }
    }

    private func associate(_ event: AgendaEvent) {
        store.update(id) {
            if $0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { $0.title = event.title }
            $0.eventID = event.id
            $0.attendees = Array(Set($0.attendees + event.attendees)).sorted()
        }
    }
}

struct MeetingAttendeesView: View {
    @EnvironmentObject private var store: NotesStore
    @Environment(\.dismiss) private var dismiss
    let meetingID: UUID
    @State private var name = ""
    var body: some View {
        NavigationStack {
            List {
                Section("Attendees") {
                    let attendees = store.meeting(meetingID)?.attendees ?? []
                    if attendees.isEmpty { Text("No attendees added").foregroundStyle(.secondary) }
                    ForEach(Array(attendees.enumerated()), id: \.offset) { _, attendee in Label(attendee, systemImage: "person.crop.circle") }
                }
                Section("Add attendee") {
                    TextField("Name or email", text: $name).textInputAutocapitalization(.words)
                    Button("Add") {
                        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        store.update(meetingID) { if !$0.attendees.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) { $0.attendees.append(value) } }
                        name = ""
                    }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.navigationTitle("Attendees").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }.presentationDetents([.medium, .large])
    }
}

struct PhotoAttachmentButton: View {
    var onPhoto: (Data) -> Void
    var onFailure: (String) -> Void
    @State private var showLibrary = false
    @State private var showCamera = false
    @State private var selection: PhotosPickerItem?
    var body: some View {
        Menu {
            Button("Photo library", systemImage: "photo.on.rectangle") { showLibrary = true }
            Button("Camera", systemImage: "camera") {
                guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
                    onFailure("This device has no available camera. Choose a photo from the library."); return
                }
                Task {
                    let permitted = await AVCaptureDevice.requestAccess(for: .video)
                    if permitted { showCamera = true }
                    else { onFailure("Allow camera access in iOS Settings to take a photo, or choose Photo library.") }
                }
            }
        } label: { Image(systemName: "paperclip").frame(width: 42, height: 42) }
        .accessibilityLabel("Attach photo")
        .photosPicker(isPresented: $showLibrary, selection: $selection, matching: .images)
        .sheet(isPresented: $showCamera) { CameraPicker { image in showCamera = false; if let image { attach(image) } } }
        .onChange(of: selection) { _, item in
            guard let item else { return }
            Task {
                do {
                    guard let bytes = try await item.loadTransferable(type: Data.self), let image = UIImage(data: bytes) else { throw CocoaError(.fileReadCorruptFile) }
                    attach(image)
                } catch { onFailure(error.localizedDescription) }
                selection = nil
            }
        }
    }

    private func attach(_ image: UIImage) {
        let longest = max(image.size.width, image.size.height)
        guard longest > 0 else { onFailure("This photo could not be opened."); return }
        let scale = min(1, 1400 / longest)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let data = renderer.jpegData(withCompressionQuality: 0.7) { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        guard data.count <= 1_500_000 else { onFailure("This photo is too large. Choose a smaller image."); return }
        onPhoto(data)
    }
}

private struct CameraPicker: UIViewControllerRepresentable {
    var completion: (UIImage?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(completion: completion) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let completion: (UIImage?) -> Void
        init(completion: @escaping (UIImage?) -> Void) { self.completion = completion }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { completion(nil) }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) { completion(info[.originalImage] as? UIImage) }
    }
}

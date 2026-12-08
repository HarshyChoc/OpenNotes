import AVFoundation
import SwiftUI
import WatchConnectivity
import WatchKit

@main
struct OpenNotesWatchApp: App {
    var body: some Scene { WindowGroup { WatchCaptureView() } }
}

struct WatchAgendaEvent: Identifiable {
    let id: String
    let title: String
    let start: Date
    let end: Date
}

@MainActor
final class WatchCaptureModel: NSObject, ObservableObject, AVAudioRecorderDelegate, WCSessionDelegate {
    @Published private(set) var isRecording = false
    @Published private(set) var starting = false
    @Published private(set) var pendingCount = 0
    @Published private(set) var status = "Ready to record offline"
    @Published private(set) var agenda: [WatchAgendaEvent] = []
    private var recorder: AVAudioRecorder?
    private var interruption: NSObjectProtocol?
    private let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

    override init() {
        super.init()
        interruption = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] notice in
            guard let raw = notice.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            Task { @MainActor in self?.finishRecording(interrupted: true) }
        }
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            WCSession.default.activate()
        }
        refreshPending()
    }

    deinit { if let interruption { NotificationCenter.default.removeObserver(interruption) } }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Task { @MainActor in
            if activationState == .activated {
                self.readAgenda(session.receivedApplicationContext)
                self.queuePending()
            }
            else if self.pendingCount > 0 { self.status = "Saved on Watch. Open the iPhone app, then retry." }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor in self.readAgenda(applicationContext) }
    }

    private func readAgenda(_ context: [String: Any]) {
        let rows = context["agenda"] as? [[String: Any]] ?? []
        agenda = rows.compactMap { row in
            guard let title = row["title"] as? String, let start = row["start"] as? Date,
                  let end = row["end"] as? Date, end > .now else { return nil }
            return WatchAgendaEvent(id: title + String(start.timeIntervalSince1970), title: title, start: start, end: end)
        }
    }

    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        Task { @MainActor in
            self.refreshPending()
            guard !self.isRecording, self.pendingCount > 0 else { return }
            self.status = error == nil ? "Sent. Waiting for your iPhone to save it." : "Transfer failed. Your recording is saved here."
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        guard let raw = userInfo["savedRecording"] as? String, let id = UUID(uuidString: raw) else { return }
        Task { @MainActor in
            let url = self.directory.appendingPathComponent(id.uuidString + ".m4a")
            if FileManager.default.fileExists(atPath: url.path) {
                do { try FileManager.default.removeItem(at: url) }
                catch { self.status = "iPhone received the recording. The Watch copy is still saved."; return }
            }
            UserDefaults.standard.removeObject(forKey: "watchTitle." + id.uuidString)
            self.refreshPending()
            if !self.isRecording { self.status = self.pendingCount == 0 ? "Received on iPhone" : "More recordings are waiting to send." }
        }
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor in
            if self.recorder === recorder { self.finishRecording(interrupted: !flag) }
        }
    }

    func quickNote() {
        guard !isRecording, !starting else { return }
        toggle()
    }

    func toggle() {
        if isRecording { finishRecording(interrupted: false) }
        else if !starting { Task { await startRecording() } }
    }

    func record(_ event: WatchAgendaEvent) {
        guard !isRecording, !starting else { return }
        Task { await startRecording(title: event.title) }
    }

    private func startRecording(title: String = "Watch recording") async {
        guard !starting, recorder == nil else { return }
        starting = true
        defer { starting = false }
        guard await AVAudioApplication.requestRecordPermission() else {
            status = "Enable Microphone for OpenNotes in Settings, then try again."
            return
        }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.record, mode: .default)
            try session.setActive(true)
            let url = directory.appendingPathComponent(UUID().uuidString + ".m4a")
            let settings: [String: Any] = [AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: 24_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 48_000]
            let capture = try AVAudioRecorder(url: url, settings: settings)
            capture.delegate = self
            guard capture.prepareToRecord(), capture.record() else {
                capture.deleteRecording()
                throw CocoaError(.fileWriteUnknown)
            }
            UserDefaults.standard.set(title, forKey: "watchTitle." + url.deletingPathExtension().lastPathComponent)
            recorder = capture
            isRecording = true
            status = "Recording on Watch"
            WKInterfaceDevice.current().play(.start)
        } catch {
            try? session.setActive(false)
            status = "Couldn’t start the microphone. Try again."
        }
    }

    private func finishRecording(interrupted: Bool) {
        guard let capture = recorder else { return }
        recorder = nil
        capture.stop()
        isRecording = false
        try? AVAudioSession.sharedInstance().setActive(false)
        WKInterfaceDevice.current().play(.stop)
        queuePending()
        if interrupted { status = "Recording interrupted. Captured audio is saved on Watch." }
    }

    private var pendingFiles: [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return files.filter { $0.pathExtension == "m4a" && $0 != recorder?.url }
    }

    private func refreshPending() { pendingCount = pendingFiles.count }

    func queuePending() {
        let pending = pendingFiles
        pendingCount = pending.count
        guard !pending.isEmpty else { return }
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else {
            if !isRecording { status = "Saved offline. Will send when connected." }
            return
        }
        let session = WCSession.default
        let sending = Set(session.outstandingFileTransfers.map { $0.file.fileURL.lastPathComponent })
        for url in pending where !sending.contains(url.lastPathComponent) {
            let date = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .now
            let id = url.deletingPathExtension().lastPathComponent
            let title = UserDefaults.standard.string(forKey: "watchTitle." + id) ?? "Watch recording"
            session.transferFile(url, metadata: ["id": id, "title": title, "startedAt": date])
        }
        if !isRecording { status = "Waiting to transfer to iPhone" }
    }
}

struct WatchCaptureView: View {
    @StateObject private var model = WatchCaptureModel()
    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                Image(systemName: model.isRecording ? "waveform" : "mic").font(.title2)
                Button(model.isRecording ? "End recording" : "Start note") { model.toggle() }
                    .buttonStyle(.borderedProminent).disabled(model.starting)
                Text(model.status).font(.caption2).multilineTextAlignment(.center)
                if !model.isRecording && !model.agenda.isEmpty {
                    Text("Upcoming").font(.caption).foregroundStyle(.secondary)
                    ForEach(model.agenda.filter { $0.end > .now }) { event in
                        Button {
                            model.record(event)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(event.title)
                                Text(event.start, style: .time).font(.caption2)
                            }
                        }.disabled(model.starting).accessibilityHint("Record a note for this meeting")
                    }
                }
                if model.pendingCount > 0 && !model.isRecording {
                    Button("Retry transfer (\(model.pendingCount))") { model.queuePending() }.font(.caption2)
                }
            }.padding(.horizontal, 6)
        }
        .onOpenURL { url in
            if url.scheme == "opennoteswatch" && url.host == "new" { model.quickNote() }
        }
    }
}

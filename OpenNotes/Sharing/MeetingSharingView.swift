import SwiftUI
import CoreImage.CIFilterBuiltins
#if os(iOS)
import UIKit
#else
import AppKit
#endif

struct MeetingSharingView: View {
    @EnvironmentObject private var store: NotesStore
    @Environment(\.dismiss) private var dismiss
    let meetingID: UUID
    @State private var summary = ""
    @State private var savedSummary = ""
    @State private var savedTitle = ""
    @State private var confirmDiscard = false
    @State private var confirmReload = false
    @State private var workspaceDomain: String?
    @State private var publishedDomain: String?
    @State private var workspaceActive = false
    @State private var version = 0
    @State private var linkActive = false
    @State private var link: ShareAddress?
    @State private var invitation: ShareAddress?
    @State private var recipients: [Recipient] = []
    @State private var email = ""
    @State private var role = "viewer"
    @State private var includeTranscript = false
    @State private var message = ""
    @State private var busy = false
    @State private var confirmStop = false
    @State private var confirmUseSummary = false
    private var client: CollabClient { CollabClient(base: store.gatewayURL) }
    private var meeting: Meeting? { store.meeting(meetingID) }
    private var mid: String { meetingID.uuidString }
    private var hasPublished: Bool { version > 0 }

    var body: some View {
        NavigationStack {
            Form {
                Section("Published summary") {
                    Text(meeting?.displayTitle ?? "Meeting").font(.headline)
                    Text("Recipients can read the meeting title and the text below. Choose what you want them to see.")
                        .font(.footnote).foregroundStyle(.secondary)
                    TextField("Write a shareable summary", text: $summary, axis: .vertical).lineLimit(3...12).accessibilityIdentifier("sharing.summaryDraft")
                    if !hasPublished, summary.isEmpty, let meeting, let draft = Self.suggestedDraft(meeting) {
                        Button("Use note summary as a draft") { summary = draft }
                    }
                    Button(hasPublished ? "Publish changes" : "Publish summary") {
                        run {
                            let data = try await client.post("publish", ["meeting_id":mid, "title":meeting?.displayTitle ?? "Meeting",
                                "published_summary":summary, "version":version])
                            apply(data); message = "Summary published."
                        }
                    }.disabled(summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || meeting == nil || (hasPublished && summary == savedSummary && meeting?.displayTitle == savedTitle))
                    if hasPublished {
                        Button("Reload published version") {
                            if summary == savedSummary { run { try await load() } }
                            else { confirmReload = true }
                        }
                        if savedSummary != meeting?.summary {
                            Button("Use published summary in my note") { confirmUseSummary = true }
                        }
                    }
                }
                if hasPublished {
                    if let domain = workspaceDomain {
                        Section("Workspace audience") {
                            Toggle("Share with " + domain, isOn:Binding(get:{ publishedDomain == domain && workspaceActive },set:{ wanted in
                                run {
                                    try await setWorkspaceAudience(wanted)
                                }
                            }))
                            Text("Verified workspace members can read the published title and summary in OpenNotes.").font(.footnote)
                        }
                    }
                    if let publishedDomain, workspaceDomain != publishedDomain || !workspaceActive {
                        Section("Saved workspace audience") {
                            Text(workspaceActive ? "This summary is available to verified members of " + publishedDomain + "." : "The gateway’s current policy disables this saved audience.")
                            Button("Remove workspace audience",role:.destructive) { run { try await setWorkspaceAudience(false) } }
                        }
                    }
                    Section("Summary link") {
                        Button(linkActive ? "Replace summary link" : "Create summary link") {
                            run {
                                let reply = try await client.post("link", ["meeting_id":mid])
                                link = nil; linkActive = true
                                link = try await ShareAddress.verified(reply)
                            }
                        }
                        if let link { ShareAddressView(address: link, email: nil) }
                        if linkActive {
                            Button("Revoke summary link", role: .destructive) {
                                run { try await revoke("link"); link = nil }
                            }
                        }
                    }
                    Section("Invitation links") {
                        TextField("Recipient’s email", text:$email)
                            #if os(iOS)
                            .keyboardType(.emailAddress)
                            .textInputAutocapitalization(.never)
                            #endif
                            .autocorrectionDisabled()
                        Picker("Access", selection:$role) { Text("Viewer").tag("viewer"); Text("Editor").tag("editor") }
                        Toggle("Include transcript", isOn:$includeTranscript).disabled(meeting?.turns.isEmpty != false)
                        Text("Anyone holding an invitation gets its permissions. Editors can change the published summary. You choose how to deliver the link.")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button("Create invitation") { run { try await invite() } }.disabled(email.trimmingCharacters(in: .whitespaces).isEmpty)
                        if let invitation { ShareAddressView(address: invitation, email: invitation.recipient) }
                        ForEach(recipients) { recipient in
                            VStack(alignment:.leading) {
                                Text(recipient.email)
                                Text(recipient.role.capitalized + (recipient.transcript ? " · Transcript included" : " · Summary only")).font(.caption)
                                Button("Revoke invitation", role:.destructive) { run { try await revoke(recipient.id); invitation = nil } }
                            }
                        }
                    }
                    Section { Button("Stop all sharing", role:.destructive) { confirmStop = true } }
                }
                if !message.isEmpty { Section { Text(message).font(.footnote) } }
            }
            .disabled(busy)
            .navigationTitle("Share meeting")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #else
            .formStyle(.grouped)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        if summary == savedSummary { dismiss() }
                        else { confirmDiscard = true }
                    }
                }
            }
            .interactiveDismissDisabled(summary != savedSummary)
            .confirmationDialog("Discard unpublished changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Discard changes", role: .destructive) { dismiss() }
                Button("Keep editing", role: .cancel) {}
            }
            .confirmationDialog("Replace your unpublished changes?", isPresented: $confirmReload, titleVisibility: .visible) {
                Button("Reload published version", role: .destructive) { run { try await load() } }
                Button("Keep editing", role: .cancel) {}
            }
            .task {
                busy = true
                defer { busy = false }
                do { try await load() } catch { message = error.localizedDescription }
            }
            .confirmationDialog("Revoke every link and remove the published summary?", isPresented:$confirmStop) {
                Button("Stop sharing", role:.destructive) { run { try await revoke("all"); link = nil; invitation = nil } }
            }
            .confirmationDialog("Replace your meeting summary with the published text?", isPresented:$confirmUseSummary) {
                Button("Use published summary") {
                    let saved = store.update(meetingID) { $0.summary = savedSummary }
                    message = saved ? "Meeting summary updated." : "Could not save the meeting summary."
                }
            }
        }
    }

    private static func suggestedDraft(_ m: Meeting) -> String? {
        // Old summaries sometimes contained appended private notes and the full transcript.
        // Only offer an import when source-private notes are absent. Trim old appendix headings.
        guard m.privateNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var lines = [String]()
        for line in m.summary.components(separatedBy:.newlines) {
            let heading = line.trimmingCharacters(in: CharacterSet(charactersIn:"#*:_ \t")).lowercased()
            if ["private notes","transcript","full transcript"].contains(heading) { break }
            lines.append(line)
        }
        let text = lines.joined(separator:"\n").trimmingCharacters(in:.whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if m.turns.contains(where: { !$0.text.isEmpty && text.contains($0.text) }) { return nil }
        return text
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true; message = ""
        Task { defer { busy = false }; do { try await action() } catch { message = error.localizedDescription } }
    }

    private func setWorkspaceAudience(_ enabled: Bool) async throws {
        let reply = try await client.post("workspace/publish",["meeting_id":mid,"enabled":enabled])
        applyWorkspace(reply)
    }

    private func applyWorkspace(_ data: [String:Any]) {
        workspaceActive = data["active"] as? Bool == true
        workspaceDomain = data["eligible"] as? Bool == true ? data["domain"] as? String : nil
        publishedDomain = data["published"] as? Bool == true ? data["published_domain"] as? String : nil
    }

    private func apply(_ data: [String:Any]) {
        applyWorkspace(data["workspace"] as? [String:Any] ?? [:])
        version = data["version"] as? Int ?? 0
        linkActive = data["link_active"] as? Bool ?? false
        savedTitle = data["title"] as? String ?? ""
        savedSummary = data["summary"] as? String ?? ""
        summary = savedSummary
        recipients = (data["invitations"] as? [[String:Any]] ?? []).compactMap(Recipient.init)
    }

    private func load(preservingDraft: Bool = false) async throws {
        let draft = preservingDraft && summary != savedSummary ? summary : nil
        let expectedVersion = version
        apply(try await client.post("manage", ["meeting_id":mid]))
        if let draft {
            summary = draft
            // An invitation or revocation must never silently accept another editor’s version.
            if hasPublished { version = expectedVersion }
        }
    }

    private func revoke(_ target: String) async throws {
        _ = try await client.post("revoke", ["meeting_id":mid, "target":target])
        try await load(preservingDraft: true)
        message = "Access revoked."
    }

    private func invite() async throws {
        let recipient = email.trimmingCharacters(in:.whitespacesAndNewlines)
        var values: [String:Any] = ["meeting_id":mid, "email":recipient, "role":role, "include_transcript":includeTranscript]
        if includeTranscript { values["transcript"] = meeting?.turns.map { "\($0.speaker): \($0.text)" }.joined(separator:"\n") ?? "" }
        let reply = try await client.post("invite", values)
        invitation = nil
        try await load(preservingDraft: true)
        invitation = try await ShareAddress.verified(reply,recipient:recipient)
        message = "Invitation created. Choose how to deliver it."
    }

    private struct Recipient: Identifiable {
        let id: String, email: String, role: String
        let transcript: Bool
        init?(_ obj: [String:Any]) {
            guard let id = obj["id"] as? String, let email = obj["email"] as? String, let role = obj["role"] as? String else { return nil }
            self.id = id; self.email = email; self.role = role
            transcript = (obj["transcript"] as? NSNumber)?.boolValue ?? false
        }
    }
}

private struct ShareAddress {
    let url: URL
    let local: Bool
    let recipient: String?
    static func verified(_ data: [String:Any], recipient: String? = nil) async throws -> ShareAddress {
        let address = try ShareAddress(data,recipient:recipient)
        guard var c = URLComponents(url:address.url,resolvingAgainstBaseURL:false), let key = c.fragment else { throw SharingError.noResponse }
        let route = c.path + "/read"
        c.path = ""; c.fragment = nil
        guard let base = c.string else { throw SharingError.noResponse }
        do {
            let result = try await CollaborationTransport.post(try CollaborationTransport.origin(base),route,body:Data("{}".utf8),
                                                                 headers:["Authorization":"Bearer " + key],timeout:10)
            let obj = try JSONSerialization.jsonObject(with:result) as? [String:Any]
            guard obj?["summary"] is String, obj?["role"] is String else { throw SharingError.noResponse }
        } catch {
            throw SharingError.gateway("The gateway created the grant, but its link could not be opened from this device. Check the public gateway address or revoke access below.")
        }
        return address
    }
    private init(_ data: [String:Any], recipient: String?) throws {
        guard let text = data["url"] as? String, let url = URL(string:text), let host = url.host, url.fragment?.isEmpty == false, url.user == nil, url.password == nil, url.query == nil,
              url.path.range(of:"^/share/[A-Za-z0-9_-]+$",options:.regularExpression) != nil,
              url.scheme == "https" || (url.scheme == "http" && ["127.0.0.1","::1","[::1]","localhost"].contains(host))
        else { throw SharingError.noResponse }
        self.url = url; self.recipient = recipient; local = data["hosting"] as? String == "loopback" || ["127.0.0.1","::1","[::1]","localhost"].contains(host.lowercased())
    }
}

private struct ShareAddressView: View {
    let address: ShareAddress
    let email: String?
    private var mail: URL? {
        guard let email else { return nil }
        var c = URLComponents(); c.scheme = "mailto"; c.path = email
        c.queryItems = [.init(name:"subject",value:"OpenNotes meeting invitation"),
                        .init(name:"body",value:"Open the shared meeting:\n\n" + address.url.absoluteString)]
        return c.url
    }
    var body: some View {
        if address.local {
            Link("Preview on this device", destination:address.url)
            Text("This gateway uses loopback. Configure a reachable HTTPS gateway to invite someone on another device.").font(.footnote)
        } else {
            Link("Open shared meeting", destination:address.url)
            ShareLink(item:address.url) { Label("Share link…",systemImage:"square.and.arrow.up") }
            if let mail { Link("Open email draft",destination:mail) }
            #if os(macOS)
            Button("Copy link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(address.url.absoluteString, forType: .string)
            }
            #else
            if let image = qrImage {
                Image(uiImage:image).interpolation(.none).resizable().frame(width:100,height:100)
                    .accessibilityLabel("Invitation QR code")
            }
            #endif
            Text("Recipients need access to \(address.url.host ?? "this gateway").").font(.footnote)
        }
    }
    #if os(iOS)
    private var qrImage: UIImage? {
        let filter = CIFilter.qrCodeGenerator(); filter.message = Data(address.url.absoluteString.utf8)
        guard let output = filter.outputImage, let cg = CIContext().createCGImage(output.transformed(by:.init(scaleX:6,y:6)),from:output.extent.applying(.init(scaleX:6,y:6))) else { return nil }
        return UIImage(cgImage:cg)
    }
    #endif
}

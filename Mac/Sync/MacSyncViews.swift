import SwiftUI

struct MacSyncView: View {
    @EnvironmentObject private var store: NotesStore
    @Environment(\.dismiss) private var dismiss
    var asSheet = false

    var body: some View {
        VStack(spacing: 0) {
            NavigationStack {
                DeviceSyncSettingsView()
                    .id(store.gatewayURL)
            }
            .formStyle(.grouped)
            if asSheet {
                Divider()
                HStack {
                    Spacer()
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }.padding()
            }
        }
        .frame(minWidth: asSheet ? 500 : nil, idealWidth: asSheet ? 600 : nil,
               minHeight: asSheet ? 440 : nil, idealHeight: asSheet ? 620 : nil)
    }
}

struct MacSharedView: View {
    @EnvironmentObject private var store: NotesStore

    var body: some View {
        NavigationStack {
            SharedFoldersView()
                .id(store.gatewayURL)
        }
        .formStyle(.grouped)
    }
}

struct MacShareView: View {
    @EnvironmentObject private var store: NotesStore
    let meetingID: UUID

    var body: some View {
        MeetingSharingView(meetingID: meetingID)
            .id(store.gatewayURL)
            .frame(minWidth: 480, idealWidth: 560, minHeight: 450, idealHeight: 610)
    }
}

struct MacSyncGatewaySection: View {
    @EnvironmentObject private var store: NotesStore
    @ObservedObject private var sync = NotebookSync.shared
    @State private var address = ""
    @State private var checking = false
    @State private var error = ""

    var body: some View {
        Section("Gateway") {
            TextField("Gateway address", text: $address).textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("sync.gateway")
            Text("For a physical iPhone, enter the same reachable HTTPS address on both devices. Localhost works only with an iPhone Simulator on this Mac.")
                .font(.footnote).foregroundStyle(.secondary)
            HStack {
                Button(address == store.gatewayURL ? "Retry connection" : "Save and check connection") {
                    do {
                        let base = try CollaborationTransport.origin(address)
                        if base != store.gatewayURL {
                            guard store.isDeviceNotebook, store.canSwitchNotebook else {
                                throw SharingError.gateway("Return to the device notebook and finish any recording or processing first.")
                            }
                            UserDefaults.standard.removeObject(forKey: SyncPreferences.autoKey)
                            sync.clearPresentation()
                            store.gatewayURL = base
                        }
                        address = base
                        checking = true; error = ""
                        Task { await store.checkConnection(); checking = false }
                    } catch { self.error = error.localizedDescription }
                }.disabled(checking || sync.busy).accessibilityIdentifier("sync.checkGateway")
                if checking { ProgressView().controlSize(.small) }
            }
            Text(error.isEmpty ? store.gatewayStatus : error).font(.footnote).textSelection(.enabled)
        }.onAppear { address = store.gatewayURL }
    }
}

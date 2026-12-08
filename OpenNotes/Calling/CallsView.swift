import SwiftUI
import ContactsUI

/// Optional calls surface. The server owns provider configuration and authentication;
/// the system contact picker returns only the number selected by the user.
struct CallsView: View {
    @AppStorage("opennotes.calls.recents") private var recentNumbers = "[]"
    @EnvironmentObject private var store: NotesStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var ownNumber = "+1"
    @State private var destination = "+1"
    @State private var code = ""
    @State private var configured = false
    @State private var loaded = false
    @State private var unavailable = false
    @State private var picker: NumberPicker?
    @State private var pickingContact = false
    @State private var calls: [RecordedCall] = []
    @State private var attempt = UUID().uuidString
    @State private var serviceNumber: String?
    @State private var offlineFixture = false
    @State private var importing: Set<String> = []
    @State private var verified = false
    @State private var sentCode = false
    @State private var callConsent = false
    @State private var recordingConsent = false
    @State private var busy = false
    @State private var message: String?

    private var bridge: CallsBridge? {
        CallsBridge(address: store.gatewayURL)
    }
    private var recents: [String] { (try? JSONDecoder().decode([String].self, from: Data(recentNumbers.utf8))) ?? [] }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Text("Calls").font(.system(size: 32, weight: .regular, design: .serif))
                Text("Call someone and save the conversation as a note. Your number must be verified first.")
                    .font(.system(size: 15)).foregroundStyle(.secondary)
                if !loaded {
                    ProgressView()
                } else if unavailable {
                    Button("Retry connection") { Task { await loadStatus() } }
                } else if !configured {
                    Label("Calls are unavailable until the server operator configures a telephony provider.", systemImage: "phone.badge.waveform")
                        .font(.system(size: 14)).padding(14).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
                } else {
                    if offlineFixture {
                        Label("Offline call fixture", systemImage: "testtube.2").font(.footnote)
                    }
                    if verified {
                        Label(ownNumber, systemImage: "checkmark.seal")
                        Button("Verify a different number") { verified = false; sentCode = false; code = ""; ownNumber = "+1" }
                    } else {
                        numberField("Your phone number", text: $ownNumber)
                    }
                    if !verified {
                        if sentCode {
                            HStack(spacing: 10) {
                                TextField("Verification code", text: $code).keyboardType(.numberPad).textFieldStyle(.roundedBorder)
                                Button("Verify") { Task { await verify() } }.buttonStyle(OpenNotesQuietButtonStyle()).disabled(busy || code.isEmpty)
                            }
                        } else {
                            Button("Text me a verification code") { Task { await sendCode() } }
                                .buttonStyle(OpenNotesQuietButtonStyle()).disabled(busy || !validPhone(ownNumber))
                        }
                    } else {
                        numberField("Call this number", text: $destination)
                        Button { pickingContact = true } label: { Label("Choose a contact", systemImage: "person.crop.circle") }
                        if !recents.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack { ForEach(recents, id: \.self) { number in
                                    Button(number) { destination = number }.font(.system(size: 12)).padding(8)
                                        .background(Color.secondary.opacity(0.12), in: Capsule())
                                }}
                            }
                        }
                        if let serviceNumber {
                            Text("OpenNotes calls your verified phone first. The recipient sees your number when Twilio has approved it for caller ID, or \(serviceNumber) otherwise.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Toggle("I want to place this call.", isOn: $callConsent)
                        Toggle("Everyone on this call has already agreed to be recorded.", isOn: $recordingConsent)
                            .font(.system(size: 14))
                        Button { Task { await call() } } label: {
                            HStack { if busy { ProgressView().tint(.black) }; Text("Call") }
                                .frame(maxWidth: .infinity, minHeight: 46)
                        }
                        .buttonStyle(OpenNotesQuietButtonStyle())
                        .disabled(busy || !validPhone(destination) || destination == ownNumber || !callConsent || !recordingConsent)
                    }
                    if !calls.isEmpty {
                        Text("Recent calls").font(.headline)
                        ForEach(calls) { call in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(call.title)
                                    Text(Date(timeIntervalSince1970: call.started_at).formatted()).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(callLabel(call)).font(.caption)
                            }
                        }
                    }
                    Button("Refresh calls") { Task { await refresh() } }.disabled(busy)
                }
                if let message { Text(message).font(.system(size: 14)).foregroundStyle(.secondary).textSelection(.enabled) }
                Text("Calls and recordings may incur provider and transcription charges. Use only where recording is lawful and all participants agree. Completed recordings appear in your notes when you open Calls.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .padding(22)
        }
        .background(OpenNotesStyle.background(colorScheme).ignoresSafeArea())
        .onChange(of: destination) { _, _ in
            attempt = UUID().uuidString
            callConsent = false
            recordingConsent = false
        }
        .sheet(item: $picker) { field in
            CountryCodePicker { prefix in
                if field == .callback { ownNumber = prefix } else { destination = prefix }
                picker = nil
            }
        }
        .sheet(isPresented: $pickingContact) {
            SelectedPhonePicker { selected in
                pickingContact = false
                guard let selected else { return }
                let compact = selected.filter { $0.isNumber || $0 == "+" }
                if compact.first == "+" { destination = compact }
                else {
                    destination = compact
                    message = "Add the country calling code to this contact's number before dialing."
                }
            }
        }
        .task(id: store.gatewayURL) {
            await loadStatus()
            while configured && !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(for: .seconds(15)) } catch { break }
            }
        }
        .navigationTitle("Calls")
    }

    private func numberField(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
            HStack {
                Button { picker = title == "Your phone number" ? .callback : .destination } label: {
                    Image(systemName: "globe").frame(width: 32, height: 40)
                }.accessibilityLabel("Choose a country calling code")
                TextField("+14155550123", text: text).keyboardType(.phonePad).textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never).accessibilityHint("Enter full international number beginning with plus")
            }
        }
    }

    private func validPhone(_ number: String) -> Bool {
        number.range(of: "^\\+[1-9][0-9]{7,14}$", options: .regularExpression) != nil
    }
    @MainActor private func loadStatus() async {
        unavailable = false
        defer { loaded = true }
        guard let bridge else { unavailable = true; message = "Set a trusted HTTPS or local gateway address in Settings."; return }
        do {
            let status = try await bridge.status()
            configured = status.configured
            if let phone = status.verified_phone { ownNumber = phone; verified = true }
            serviceNumber = status.service_number
            offlineFixture = status.fixture == true
        } catch { configured = false; unavailable = true; message = error.localizedDescription }
    }
    private func saved(_ id: String) -> Bool {
        (store.meetings + store.trashItems).contains { $0.eventID == "call-" + id }
    }
    private func callLabel(_ call: RecordedCall) -> String {
        if importing.contains(call.id) { return "Importing…" }
        if saved(call.id) { return "Saved to notes" }
        switch call.status {
        case "ready": return "Ready to import"
        case "failed": return "No recording"
        default: return "Waiting for recording"
        }
    }
    @MainActor private func refresh() async {
        guard let bridge else { return }
        do {
            calls = try await bridge.list()
            for call in calls where call.status == "ready" && !saved(call.id) && importing.insert(call.id).inserted {
                defer { importing.remove(call.id) }
                let file = try await bridge.recording(call)
                defer { try? FileManager.default.removeItem(at: file) }
                // Let the saved note finish processing if the user leaves the Calls screen.
                let processing = Task { @MainActor in
                    await store.importCallRecording(audioURL: file, title: call.title,
                        startedAt: Date(timeIntervalSince1970: call.started_at), callID: call.id)
                }
                let ok = await processing.value
                if !ok { message = "The recording could not be saved. Refresh to try again." }
            }
        } catch { if !Task.isCancelled { message = error.localizedDescription } }
    }
    @MainActor private func sendCode() async {
        guard let bridge else { return }; busy = true; defer { busy = false }
        do { try await bridge.startVerification(phone: ownNumber); sentCode = true; message = "Code sent." }
        catch { message = error.localizedDescription }
    }
    @MainActor private func verify() async {
        guard let bridge else { return }; busy = true; defer { busy = false }
        do {
            verified = try await bridge.checkVerification(phone: ownNumber, code: code).verified
            message = verified ? "Your number is verified." : "That code was not approved. Try again."
        } catch { message = error.localizedDescription }
    }
    @MainActor private func call() async {
        guard let bridge else { return }; busy = true; defer { busy = false }
        do {
            let result = try await bridge.startCall(destination: destination, callConsent: callConsent, recordingConsent: recordingConsent, attempt: attempt)
            message = "Call request accepted (\(result.status)). Wait for your phone to ring."
            var values = [destination] + recents.filter { $0 != destination }
            if values.count > 5 { values = Array(values.prefix(5)) }
            recentNumbers = String(data: try JSONEncoder().encode(values), encoding: .utf8) ?? "[]"
            attempt = UUID().uuidString
            callConsent = false; recordingConsent = false
            await refresh()
        } catch { message = error.localizedDescription }
    }
}


private enum NumberPicker: String, Identifiable {
    case callback, destination
    var id: String { rawValue }
}

private struct DialingRegion: Identifiable {
    let id: String
    let code: String
    var name: String { Locale.current.localizedString(forRegionCode: id) ?? id }

    // E.164 country calling codes from the libphonenumber territory metadata.
    // https://github.com/google/libphonenumber/blob/master/resources/PhoneNumberMetadata.xml
    static let regions: [DialingRegion] = """
    AC=247 AD=376 AE=971 AF=93 AG=1 AI=1 AL=355 AM=374 AO=244 AR=54 AS=1 AT=43
    AU=61 AW=297 AX=358 AZ=994 BA=387 BB=1 BD=880 BE=32 BF=226 BG=359 BH=973 BI=257
    BJ=229 BL=590 BM=1 BN=673 BO=591 BQ=599 BR=55 BS=1 BT=975 BW=267 BY=375 BZ=501
    CA=1 CC=61 CD=243 CF=236 CG=242 CH=41 CI=225 CK=682 CL=56 CM=237 CN=86 CO=57
    CR=506 CU=53 CV=238 CW=599 CX=61 CY=357 CZ=420 DE=49 DJ=253 DK=45 DM=1 DO=1
    DZ=213 EC=593 EE=372 EG=20 EH=212 ER=291 ES=34 ET=251 FI=358 FJ=679 FK=500 FM=691
    FO=298 FR=33 GA=241 GB=44 GD=1 GE=995 GF=594 GG=44 GH=233 GI=350 GL=299 GM=220
    GN=224 GP=590 GQ=240 GR=30 GT=502 GU=1 GW=245 GY=592 HK=852 HN=504 HR=385 HT=509
    HU=36 ID=62 IE=353 IL=972 IM=44 IN=91 IO=246 IQ=964 IR=98 IS=354 IT=39 JE=44
    JM=1 JO=962 JP=81 KE=254 KG=996 KH=855 KI=686 KM=269 KN=1 KP=850 KR=82 KW=965
    KY=1 KZ=7 LA=856 LB=961 LC=1 LI=423 LK=94 LR=231 LS=266 LT=370 LU=352 LV=371
    LY=218 MA=212 MC=377 MD=373 ME=382 MF=590 MG=261 MH=692 MK=389 ML=223 MM=95 MN=976
    MO=853 MP=1 MQ=596 MR=222 MS=1 MT=356 MU=230 MV=960 MW=265 MX=52 MY=60 MZ=258
    NA=264 NC=687 NE=227 NF=672 NG=234 NI=505 NL=31 NO=47 NP=977 NR=674 NU=683 NZ=64
    OM=968 PA=507 PE=51 PF=689 PG=675 PH=63 PK=92 PL=48 PM=508 PR=1 PS=970 PT=351
    PW=680 PY=595 QA=974 RE=262 RO=40 RS=381 RU=7 RW=250 SA=966 SB=677 SC=248 SD=249
    SE=46 SG=65 SH=290 SI=386 SJ=47 SK=421 SL=232 SM=378 SN=221 SO=252 SR=597 SS=211
    ST=239 SV=503 SX=1 SY=963 SZ=268 TA=290 TC=1 TD=235 TG=228 TH=66 TJ=992 TK=690
    TL=670 TM=993 TN=216 TO=676 TR=90 TT=1 TV=688 TW=886 TZ=255 UA=380 UG=256 US=1
    UY=598 UZ=998 VA=39 VC=1 VE=58 VG=1 VI=1 VN=84 VU=678 WF=681 WS=685 XK=383
    YE=967 YT=262 ZA=27 ZM=260 ZW=263
    """.split(whereSeparator: \.isWhitespace).compactMap { token in
        let fields = token.split(separator: "=")
        guard fields.count == 2 else { return nil }
        return DialingRegion(id: String(fields[0]), code: "+" + fields[1])
    }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
}

private struct CountryCodePicker: View {
    let select: (String) -> Void
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(DialingRegion.regions.filter {
                query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)
                    || $0.code.contains(query) || $0.id.localizedCaseInsensitiveContains(query)
            }) { region in
                Button { select(region.code) } label: {
                    HStack { Text(region.name); Spacer(); Text(region.code).foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("Country calling code")
            .searchable(text: $query, prompt: "Country or calling code")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}

private struct SelectedPhonePicker: UIViewControllerRepresentable {
    let select: (String?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(select: select) }
    func makeUIViewController(context: Context) -> CNContactPickerViewController {
        let picker = CNContactPickerViewController()
        picker.displayedPropertyKeys = [CNContactPhoneNumbersKey]
        picker.predicateForEnablingContact = NSPredicate(format: "phoneNumbers.@count > 0")
        picker.predicateForSelectionOfContact = NSPredicate(value: false)
        picker.predicateForSelectionOfProperty = NSPredicate(format: "key == %@", CNContactPhoneNumbersKey)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ viewController: CNContactPickerViewController, context: Context) {}
    final class Coordinator: NSObject, CNContactPickerDelegate {
        let select: (String?) -> Void
        init(select: @escaping (String?) -> Void) { self.select = select }
        func contactPickerDidCancel(_ picker: CNContactPickerViewController) { select(nil) }
        func contactPicker(_ picker: CNContactPickerViewController, didSelect property: CNContactProperty) {
            select((property.value as? CNPhoneNumber)?.stringValue)
        }
    }
}

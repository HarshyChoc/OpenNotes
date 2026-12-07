import AuthenticationServices
import CryptoKit
import Security
import SwiftUI

private struct AccountStatus: Decodable {
    struct Provider: Identifiable, Decodable { let id: String; let label: String }
    struct Identity: Decodable { let principal_id: String; let name: String; let linked: Bool }
    let configured: Bool
    let message: String?
    let providers: [Provider]
    let account: Identity?
}

@MainActor private final class SignInBrowser: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private var pending: CheckedContinuation<URL, Error>?
    private var requestID: UUID?
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        #if os(macOS)
        NSApp.keyWindow ?? NSApp.mainWindow ?? ASPresentationAnchor()
        #else
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
        #endif
    }

    private func finish(_ result: Result<URL, Error>, id: UUID) {
        guard id == requestID, let continuation = pending else { return }
        pending = nil; session = nil; requestID = nil
        continuation.resume(with: result)
    }

    func cancel() {
        guard let id = requestID else { return }
        session?.cancel()
        finish(.failure(CancellationError()), id: id)
    }

    func signIn(url: URL) async throws -> URL {
        guard pending == nil else { throw SharingError.gateway("A sign-in window is already open.") }
        return try await withCheckedThrowingContinuation { continuation in
            let id = UUID()
            pending = continuation; requestID = id
            let auth = ASWebAuthenticationSession(url: url, callbackURLScheme: "opennotes") { [weak self] url, error in
                Task { @MainActor in
                    if let url { self?.finish(.success(url), id: id) }
                    else { self?.finish(.failure(error ?? SharingError.noResponse), id: id) }
                }
            }
            auth.presentationContextProvider = self
            auth.prefersEphemeralWebBrowserSession = true
            session = auth
            if !auth.start() { finish(.failure(SharingError.gateway("The system sign-in browser could not start.")), id: id) }
        }
    }
}

struct AccountSettingsView: View {
    @EnvironmentObject private var store: NotesStore
    @StateObject private var browser = SignInBrowser()
    @State private var status: AccountStatus?
    @State private var error: String?
    @State private var busy = false
    @State private var confirmDelete = false
    @State private var confirmSignOut = false
    @State private var originOfStatus: String?
    @State private var credentialOfStatus = ""
    @State private var visible = false
    @State private var cleanup: LocalCompletion?
    private struct LocalCompletion: Codable {
        let origin: String
        let principal: String
        let revokedCredential: String
        let erase: Bool
    }
    private func completionKey(for origin: String) -> String {
        "opennotes.account.completedGatewayOperation." + encoded(Data(SHA256.hash(data: Data(origin.utf8)))) + SyncPreferences.scope
    }

    private var identity: AccountStatus.Identity? {
        guard let account = status?.account, account.linked else { return nil }
        return account
    }

    var body: some View {
        Form {
            if let cleanup {
                Section("Finish account change") {
                    Text(cleanup.erase ? "The gateway deleted your account. Finish removing this account notebook from this device." : "The gateway revoked this device session. Return to your device notebook.")
                    Button("Finish on this device") { Task { await finishLocally(cleanup) } }
                }
            } else if let identity {
                Section("Signed in") {
                    Label(identity.name, systemImage: "person.crop.circle")
                    if let originOfStatus, !store.isActiveAccount(origin: originOfStatus, principal: identity.principal_id) {
                        Button("Open account notebook") { Task { await openLinkedNotebook(identity) } }
                    }
                    Button("Sign out of this device") { confirmSignOut = true }.accessibilityIdentifier("account.signout")
                }
                Section {
                    Button("Delete account", role: .destructive) { confirmDelete = true }.accessibilityIdentifier("account.delete")
                } footer: {
                    Text("Deletion removes this account’s synced records, shared links, local gateway call history and this device’s account notebook. Other devices’ local copies, exported files, backups and provider records may remain.")
                }
            } else if let status {
                if !store.isDeviceNotebook && status.account?.linked != true {
                    Section("Device session ended") {
                        Text("Your account notebook is still on this device. Return to your device notebook to sign in again.")
                        Button("Return to device notebook") { Task { await returnAfterRevocation() } }
                    }
                } else if status.configured {
                    Section {
                        ForEach(status.providers) { provider in
                            Button("Continue with " + provider.label) { Task { await signIn(provider.id) } }.accessibilityIdentifier("account.provider." + provider.id)
                        }
                    } header: { Text("Sign in") } footer: {
                        Text("Sign-in opens a separate account notebook. Your device-only notes stay in their current notebook.")
                    }
                } else {
                    Section("Device notebook") {
                        Label("Sign-in unavailable", systemImage: "person.crop.circle")
                        Text(status.message ?? "The operator has not configured sign-in.").foregroundStyle(.secondary)
                    }
                }
            } else if error == nil { ProgressView() }
            if let error { Text(error).foregroundStyle(.secondary).accessibilityIdentifier("account.error") }
            if busy { ProgressView("Updating account…") }
            Button("Refresh account status") { Task { await load() } }
        }
        .disabled(busy)
        .navigationTitle("Account")
        #if os(iOS)
        .navigationBarBackButtonHidden(busy)
        #endif
        .onAppear { visible = true }
        .onDisappear { visible = false; browser.cancel() }
        .task(id: store.gatewayURL) {
            status = nil; originOfStatus = nil; cleanup = nil
            if let base = try? CollaborationTransport.origin(store.gatewayURL),
               let bytes = UserDefaults.standard.data(forKey: completionKey(for: base)) {
                cleanup = try? JSONDecoder().decode(LocalCompletion.self, from: bytes)
            }
            await load()
        }
        .confirmationDialog("Sign out of this device?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) { Task { await signOut(delete: false) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("The gateway revokes this device session. Your account notebook stays on this device for the next time you sign in.") }
        .confirmationDialog("Delete this account and its notebook on this device?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete account and local copy", role: .destructive) { Task { await signOut(delete: true) } }
            Button("Cancel", role: .cancel) {}
        }
    }

    @MainActor private func load() async {
        do {
            let base = try CollaborationTransport.origin(store.gatewayURL)
            guard let url = URL(string: base + "/v1/account/status") else { throw SharingError.invalidGatewayURL }
            var req = URLRequest(url: url)
            req.timeoutInterval = 12
            let headers = try await SharingSession.shared.currentAuthorizationHeaders(base: base)
            for (k,v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            let (data,response) = try await CollaborationTransport.session.data(for: req)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw SharingError.noResponse }
            guard !Task.isCancelled, try CollaborationTransport.origin(store.gatewayURL) == base,
                  try await SharingSession.shared.currentAuthorizationHeaders(base: base) == headers else { return }
            status = try JSONDecoder().decode(AccountStatus.self, from: data)
            originOfStatus = base
            credentialOfStatus = credentialID(headers)
            error = nil
        } catch {
            if !Task.isCancelled { status = nil; originOfStatus = nil; self.error = error.localizedDescription }
        }
    }

    @MainActor private func signIn(_ provider: String) async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            guard store.canSwitchNotebook, store.isDeviceNotebook else { throw SharingError.gateway("Return to the device notebook and finish any active recording before signing in.") }
            let base = try CollaborationTransport.origin(store.gatewayURL)
            guard base.hasPrefix("https://") else { throw SharingError.gateway("Sign-in requires a hosted HTTPS gateway.") }
            let device = try await SharingSession.shared.currentAuthorizationHeaders(base: base)
            guard originOfStatus == base, credentialID(device) == credentialOfStatus,
                  status?.providers.contains(where: { $0.id == provider }) == true else {
                throw SharingError.gateway("Account settings changed. Refresh and select the provider again.")
            }
            let enroll = try await SharingSession.shared.enrollmentHeaders(base: base)
            var random = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else { throw SharingError.credentialStorage }
            let verifier = encoded(Data(random))
            let hash = encoded(Data(SHA256.hash(data: Data(verifier.utf8))))
            let start = try await post(base, "start", ["provider":provider, "app_challenge":hash], device.merging(enroll) { a,_ in a })
            guard let address = start["authorization_url"] as? String, let url = URL(string: address),
                  url.scheme == "https", url.host != nil, url.user == nil, url.password == nil, url.fragment == nil, visible else { throw SharingError.noResponse }
            let callback = try await browser.signIn(url: url)
            guard let c = URLComponents(url: callback, resolvingAgainstBaseURL: false), c.scheme == "opennotes",
                  c.host == "account", c.path == "/complete", c.user == nil, c.password == nil, c.port == nil, c.fragment == nil,
                  c.queryItems?.count == 1, let ticket = c.queryItems?.first(where: { $0.name == "ticket" })?.value,
                  ticket.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil, visible, store.canSwitchNotebook,
                  try await SharingSession.shared.currentAuthorizationHeaders(base: base) == device,
                  try CollaborationTransport.origin(store.gatewayURL) == base else { throw SharingError.gateway("This sign-in session has changed. Start again.") }
            let result = try await post(base, "exchange", ["ticket":ticket,"app_verifier":verifier],device)
            guard let token = result["device_token"] as? String, !token.isEmpty, let principal = result["principal_id"] as? String, !principal.isEmpty else { throw SharingError.noResponse }
            do {
                guard try CollaborationTransport.origin(store.gatewayURL) == base, store.canSwitchNotebook,
                      try await SharingSession.shared.currentAuthorizationHeaders(base: base) == device else {
                    throw SharingError.gateway("The notebook or device session changed during sign-in. Start again.")
                }
                try store.activateAccount(origin: base, principal: principal)
                try await SharingSession.shared.acceptAccountToken(token, base: base, expectedHeaders: device)
            } catch {
                if store.isActiveAccount(origin: base, principal: principal) { try? store.returnToDeviceNotebook() }
                _ = try? await post(base,"signout",[:],["Authorization":"Bearer "+token])
                throw error
            }
            await load()
        } catch {
            if (error as? ASWebAuthenticationSessionError)?.code != .canceledLogin && !(error is CancellationError) {
                self.error = error.localizedDescription
            }
        }
    }

    private func credentialID(_ headers: [String: String]) -> String {
        encoded(Data(SHA256.hash(data: Data((headers["Authorization"] ?? "").utf8))))
    }

    @MainActor private func openLinkedNotebook(_ account: AccountStatus.Identity) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let base = try CollaborationTransport.origin(store.gatewayURL)
            let current = try await SharingSession.shared.currentAuthorizationHeaders(base: base)
            guard base == originOfStatus, credentialID(current) == credentialOfStatus, current["Authorization"] != nil,
                  identity?.principal_id == account.principal_id else { throw SharingError.gateway("Refresh the account before switching notebooks.") }
            try store.activateAccount(origin: base, principal: account.principal_id)
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    @MainActor private func signOut(delete: Bool) async {
        guard !busy, let identity else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            guard store.canSwitchNotebook else { throw SharingError.gateway("Finish recording or processing first.") }
            let base = try CollaborationTransport.origin(store.gatewayURL)
            let headers = try await SharingSession.shared.currentAuthorizationHeaders(base: base)
            guard base == originOfStatus, store.isDeviceNotebook || store.isActiveAccount(origin: base, principal: identity.principal_id), headers["Authorization"] != nil, credentialID(headers) == credentialOfStatus else {
                throw SharingError.gateway("The signed-in device changed. Refresh the account before continuing.")
            }
            let result = try await post(base, delete ? "delete" : "signout", delete ? ["confirm":"DELETE"] : [:], headers)
            guard result[delete ? "deleted" : "signed_out"] as? Bool == true else { throw SharingError.noResponse }
            let completion = LocalCompletion(origin: base, principal: identity.principal_id, revokedCredential: credentialID(headers), erase: delete)
            UserDefaults.standard.set(try JSONEncoder().encode(completion), forKey: completionKey(for: base))
            cleanup = completion
            try await complete(completion)
            await load()
        } catch { self.error = error.localizedDescription }
    }

    @MainActor private func finishLocally(_ completion: LocalCompletion) async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do { try await complete(completion); await load() }
        catch { self.error = error.localizedDescription }
    }

    @MainActor private func complete(_ receipt: LocalCompletion) async throws {
        let base = try CollaborationTransport.origin(store.gatewayURL)
        guard base == receipt.origin, store.canSwitchNotebook,
              store.isDeviceNotebook || store.isActiveAccount(origin: base, principal: receipt.principal) else {
            throw SharingError.gateway("Finish any active recording and use the original account gateway to complete this change.")
        }
        let headers = try await SharingSession.shared.currentAuthorizationHeaders(base: base)
        if !headers.isEmpty {
            guard credentialID(headers) == receipt.revokedCredential else {
                throw SharingError.gateway("A different session is active. Return to the original account before finishing this change.")
            }
            try await SharingSession.shared.clearAccountToken(base: base, expectedHeaders: headers)
        }
        if receipt.erase {
            try store.activateAccount(origin: base, principal: receipt.principal)
            try store.eraseLocalNotebook()
        }
        try store.returnToDeviceNotebook()
        cleanup = nil
        UserDefaults.standard.removeObject(forKey: completionKey(for: base))
    }

    @MainActor private func returnAfterRevocation() async {
        guard !busy, !store.isDeviceNotebook, status != nil, status?.account?.linked != true else { return }
        busy = true
        defer { busy = false }
        do {
            let base = try CollaborationTransport.origin(store.gatewayURL)
            let current = try await SharingSession.shared.currentAuthorizationHeaders(base: base)
            guard store.canSwitchNotebook, originOfStatus == base, credentialID(current) == credentialOfStatus else {
                throw SharingError.gateway("The session changed. Refresh account status and try again.")
            }
            // A valid unlinked paired identity can continue with the device notebook.
            if status?.account == nil { try await SharingSession.shared.clearAccountToken(base: base, expectedHeaders: current) }
            try store.returnToDeviceNotebook()
            await load()
        } catch { self.error = error.localizedDescription }
    }

    private func encoded(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private func post(_ base: String, _ operation: String, _ values: [String:String], _ headers: [String:String]) async throws -> [String:Any] {
        let data = try await CollaborationTransport.post(base, "/v1/account/" + operation,
            body: JSONEncoder().encode(values), headers: headers)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String:Any] else { throw SharingError.noResponse }
        return object
    }
}

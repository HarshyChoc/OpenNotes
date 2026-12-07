import Foundation
import Security
import CryptoKit
#if os(iOS)
import UIKit
#endif

enum SharingError: LocalizedError {
    case invalidGatewayURL, noResponse, credentialStorage, payloadTooLarge
    case unauthorized(String)
    case gateway(String)

    var errorDescription: String? {
        switch self {
        case .invalidGatewayURL: return "Use an HTTPS gateway address or HTTP on localhost."
        case .payloadTooLarge: return "This meeting exceeds the gateway upload limit."
        case .noResponse: return "The gateway returned an unreadable response."
        case .credentialStorage: return "Could not access this device's Keychain."
        case .gateway(let message), .unauthorized(let message): return message
        }
    }
}

enum CollaborationTransport {
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
    static let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)

    static func origin(_ raw: String) throws -> String {
        guard var c = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = c.host?.lowercased(), !host.isEmpty, c.user == nil, c.password == nil,
              c.query == nil, c.fragment == nil, ["", "/"].contains(c.path),
              c.scheme == "https" || (c.scheme == "http" && ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host))
        else { throw SharingError.invalidGatewayURL }
        c.path = ""; c.host = host
        guard let origin = c.string else { throw SharingError.invalidGatewayURL }
        return origin
    }

    static func canIssueCode(_ raw: String) throws -> Bool {
        #if os(macOS) || targetEnvironment(simulator)
        _ = try origin(raw)
        // A Simulator and its host Mac can reach the same loopback gateway.
        return true
        #else
        return try origin(raw).hasPrefix("https://")
        #endif
    }

    static func post(_ origin: String, _ route: String, body: Data, headers: [String:String], timeout: TimeInterval = 45) async throws -> Data {
        guard let url = URL(string: origin + route) else { throw SharingError.invalidGatewayURL }
        var r = URLRequest(url: url)
        r.httpMethod = "POST"; r.httpBody = body; r.timeoutInterval = timeout
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (key,value) in headers { r.setValue(value, forHTTPHeaderField: key) }
        let (data,response) = try await session.data(for: r)
        guard let http = response as? HTTPURLResponse else { throw SharingError.noResponse }
        if http.statusCode == 413 { throw SharingError.payloadTooLarge }
        guard (200..<300).contains(http.statusCode) else {
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String:Any]
            let msg = (obj?["error"] as? [String:Any])?["message"] as? String
            if http.statusCode == 401 { throw SharingError.unauthorized(msg ?? "Device access ended. Pair this device again.") }
            throw SharingError.gateway(msg ?? "The gateway returned HTTP \(http.statusCode).")
        }
        return data
    }
}

enum SyncPreferences {
    static var scope: String {
        #if DEBUG
        let process = ProcessInfo.processInfo
        #if os(macOS)
        let syncTest = process.environment["OPENNOTES_MAC_SYNC_TEST"] == "1"
        #else
        let syncTest = false
        #endif
        if process.arguments.contains("-ui-testing") || syncTest {
            let run = process.environment["OPENNOTES_QA_SYNC_RUN"].flatMap(UUID.init(uuidString:))
            return ".qa." + (run?.uuidString ?? "default")
        }
        #endif
        return ""
    }
    static var autoKey: String { "opennotes.sync.enabledOrigin" + scope }
}

actor SharingSession {
    static let shared = SharingSession()
    private let service = "OpenNotes.Collaboration" + SyncPreferences.scope
    private var changingAccounts = Set<String>()
    private var credentialVersions = [String:Int]()
    private var pairings: [String:Task<String, Error>] = [:]
    private var registrations: [String:Task<String, Error>] = [:]

    func authorizationHeaders(base: String) async throws -> [String:String] {
        ["Authorization": "Bearer \(try await deviceToken(base: base))"]
    }

    func currentAuthorizationHeaders(base raw: String) throws -> [String:String] {
        let base = try CollaborationTransport.origin(raw)
        guard !changingAccounts.contains(base) else { throw CancellationError() }
        guard let token = try read("device.token." + base) ?? read("collab.token." + base) else { return [:] }
        return ["Authorization":"Bearer " + token]
    }

    func enrollmentHeaders(base raw: String) throws -> [String:String] {
        let base = try CollaborationTransport.origin(raw)
        guard let value = try read("enrollment." + base), !value.isEmpty else { return [:] }
        return ["X-OpenNotes-Enrollment":value]
    }

    func acceptAccountToken(_ token: String, base raw: String, expectedHeaders: [String:String]? = nil) async throws {
        let base = try CollaborationTransport.origin(raw)
        guard !token.isEmpty else { throw SharingError.credentialStorage }
        try beginAccountChange(base,expectedHeaders:expectedHeaders)
        defer { changingAccounts.remove(base) }
        await MainActor.run { NotebookSync.shared.accountChanged(origin:base) }
        try removeKey("collab.token." + base)
        try save(token,key:"device.token." + base)
    }

    func clearAccountToken(base raw: String, expectedHeaders: [String:String]? = nil) async throws {
        let base = try CollaborationTransport.origin(raw)
        try beginAccountChange(base,expectedHeaders:expectedHeaders)
        defer { changingAccounts.remove(base) }
        await MainActor.run { NotebookSync.shared.accountChanged(origin:base) }
        for key in ["collab.token.","device.token.","enrollment."] { try removeKey(key + base) }
    }

    func disconnect(base raw: String) async throws {
        let base = try CollaborationTransport.origin(raw)
        let headers = try currentAuthorizationHeaders(base: base)
        guard !headers.isEmpty else { return }
        do {
            let response = try await CollaborationTransport.post(base, "/v1/account/signout", body: Data("{}".utf8), headers: headers)
            guard let receipt = try JSONSerialization.jsonObject(with: response) as? [String: Any],
                  receipt["signed_out"] as? Bool == true else { throw SharingError.noResponse }
        } catch SharingError.unauthorized {
            // Another paired device already revoked this session.
        }
        try await clearAccountToken(base: base, expectedHeaders: headers)
    }

    private func beginAccountChange(_ base: String, expectedHeaders: [String:String]?) throws {
        if let expectedHeaders, try currentAuthorizationHeaders(base:base) != expectedHeaders {
            throw SharingError.gateway("This device’s account changed while the request was in progress.")
        }
        guard changingAccounts.insert(base).inserted else { throw SharingError.gateway("Account change is already in progress.") }
        credentialVersions[base,default:0] += 1
        registrations[base]?.cancel()
        pairings[base]?.cancel()
        UserDefaults.standard.removeObject(forKey:SyncPreferences.autoKey)
    }

    private func removeKey(_ key: String) throws {
        #if os(macOS)
        if MacDevelopmentCredentials.needed { return try MacDevelopmentCredentials.remove(key) }
        #endif
        let status = SecItemDelete(keychainItem(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw SharingError.credentialStorage }
    }

    func saveEnrollment(_ value: String, base: String) throws {
        try save(value, key: "enrollment." + CollaborationTransport.origin(base))
    }

    func deviceToken(base: String) async throws -> String {
        let base = try CollaborationTransport.origin(base)
        if let pairing = pairings[base] { return try await pairing.value }
        guard !changingAccounts.contains(base) else { throw CancellationError() }
        let key = "device.token." + base
        if let cached = try read(key) { return cached }
        if let legacy = try read("collab.token." + base) {
            try save(legacy, key: key)
            return legacy
        }
        if let registration = registrations[base] { return try await registration.value }
        let enrollment = try read("enrollment." + base)
        let version = credentialVersions[base,default:0]
        let registration = Task<String, Error> {
            var headers = [String:String]()
            if let enrollment, !enrollment.isEmpty { headers["X-OpenNotes-Enrollment"] = enrollment }
            let data = try await Self.requestIdentity(base, route: "/v1/collab/identity", values: [:], headers: headers)
            guard !Task.isCancelled, credentialVersions[base,default:0] == version else { throw CancellationError() }
            try save(data.device_token, key: key)
            return data.device_token
        }
        registrations[base] = registration
        defer { registrations.removeValue(forKey: base) }
        return try await registration.value
    }

    private struct Identity: Decodable {
        let principal_id: String
        let device_id: String
        let device_token: String
    }
    private static func requestIdentity(_ base: String, route: String, values: [String:String], headers: [String:String]) async throws -> Identity {
        var values = values
        #if os(macOS)
        values["device_label"] = "Mac"
        #else
        values["device_label"] = await MainActor.run { UIDevice.current.name }
        #endif
        let body = try JSONEncoder().encode(values)
        let raw = try await CollaborationTransport.post(base, route, body: body, headers: headers)
        return try JSONDecoder().decode(Identity.self, from: raw)
    }

    func join(base raw: String, code: String) async throws {
        let base = try CollaborationTransport.origin(raw)
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard code.count == 43 else { throw SharingError.gateway("Paste the complete pairing code.") }
        guard !changingAccounts.contains(base) else { throw CancellationError() }
        guard pairings[base] == nil else { throw SharingError.gateway("A pairing request is already running.") }
        let operation = Task { try await redeem(base:base,code:code) }
        pairings[base] = operation
        defer { pairings.removeValue(forKey:base) }
        _ = try await operation.value
    }

    private func redeem(base:String, code:String) async throws -> String {
        if let pending = registrations[base] { _ = try await pending.value }
        let pendingKey = "pending." + base + "." + SHA256.hash(data: Data(code.utf8)).map { String(format: "%02x", $0) }.joined()
        let token: String
        if let cached = try read(pendingKey) {
            token = cached
        } else {
            var bytes = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw SharingError.credentialStorage }
            token = Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            try save(token, key: pendingKey)
        }
        var headers = [String:String]()
        if let old = try read("device.token." + base) ?? read("collab.token." + base) { headers["Authorization"] = "Bearer " + old }
        let version = credentialVersions[base,default:0]
        let result = try await Self.requestIdentity(base, route: "/v1/collab/pair/redeem",
                                                   values: ["code": code, "device_token": token], headers: headers)
        guard !Task.isCancelled, credentialVersions[base,default:0] == version else { throw CancellationError() }
        try save(result.device_token, key: "device.token." + base)
        try? removeKey(pendingKey)
        return result.device_token
    }

    private func keychainItem(_ key: String) -> [String:Any] {
        [kSecClass as String:kSecClassGenericPassword, kSecAttrService as String:service, kSecAttrAccount as String:key]
    }
    private func read(_ key: String) throws -> String? {
        #if os(macOS)
        if MacDevelopmentCredentials.needed { return try MacDevelopmentCredentials.read(key) }
        #endif
        var query = keychainItem(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, let value = String(data: data, encoding: .utf8)
        else { throw SharingError.credentialStorage }
        return value
    }
    private func save(_ value: String, key: String) throws {
        #if os(macOS)
        if MacDevelopmentCredentials.needed { return try MacDevelopmentCredentials.save(value, key: key) }
        #endif
        let query = keychainItem(key)
        let updates = [kSecValueData as String: Data(value.utf8)]
        let status = SecItemUpdate(query as CFDictionary, updates as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw SharingError.credentialStorage }
        var item = query
        item[kSecValueData as String] = Data(value.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw SharingError.credentialStorage }
    }
}

@MainActor struct CollabClient {
    let base: String
    var token: String? = nil
    func post(_ route: String, _ values: [String:Any] = [:]) async throws -> [String:Any] {
        let origin = try CollaborationTransport.origin(base)
        let body = try JSONSerialization.data(withJSONObject: values)
        let headers: [String:String]
        if let token {
            headers = try await SharingSession.shared.currentAuthorizationHeaders(base:origin)
            guard headers["Authorization"] == "Bearer " + token else { throw CancellationError() }
        }
        else { headers = try await SharingSession.shared.authorizationHeaders(base:origin) }
        let data = try await CollaborationTransport.post(origin, "/v1/collab/" + route, body: body, headers: headers)
        let current = try await SharingSession.shared.currentAuthorizationHeaders(base:origin)
        guard headers == current else { throw CancellationError() }
        guard let result = try JSONSerialization.jsonObject(with: data) as? [String:Any] else { throw SharingError.noResponse }
        return result
    }
}

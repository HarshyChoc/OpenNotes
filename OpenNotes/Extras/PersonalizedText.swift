import CryptoKit
import Foundation

/// Uses the same gateway credentials as the rest of the notebook. The hash
/// makes retries of a completed request reuse its gateway receipt.
enum PersonalizedText {
    static func request(base: String, route: String, values: [String:Any]) async throws -> String {
        let origin = try CollaborationTransport.origin(base)
        var headers: [String:String] = [:]
        if URL(string: origin)?.scheme == "https" {
            headers = try await SharingSession.shared.authorizationHeaders(base: origin)
        }
        let data = try JSONSerialization.data(withJSONObject: values, options: .sortedKeys)
        headers["Idempotency-Key"] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let response = try await CollaborationTransport.post(origin, route, body: data, headers: headers)
        struct Output: Decodable { let text: String }
        let text = try JSONDecoder().decode(Output.self, from: response).text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw SharingError.gateway("No text came back from the gateway. Try again.") }
        return text
    }
}

struct SavedDictation: Identifiable, Codable {
    var id: UUID
    var date: Date
    var text: String

    /// File existence records opt-in. Emptying the list and disabling storage
    /// are separate actions. This file lives in the active notebook's sandbox.
    static func load(from file: URL) throws -> [Self]? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try JSONDecoder().decode([Self].self, from: Data(contentsOf: file))
    }

    static func save(_ items: [Self], to file: URL) throws {
        try JSONEncoder().encode(Array(items.prefix(25))).write(to: file, options: [.atomic, .completeFileProtection])
    }

    static func add(_ text: String, request: UUID, to file: URL) throws {
        guard let stored = try load(from: file) else { return }
        try save([Self(id: request, date: Date(), text: text)] + stored.filter { $0.id != request }, to: file)
    }

    static func disable(_ file: URL) throws {
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
    }

    static func migrateDeviceHistory(to file: URL) throws {
        let defaults = UserDefaults.standard
        let flag = "opennotes.voice.keepHistory", key = "opennotes.voice.history"
        guard defaults.bool(forKey: flag) else { return }
        if !FileManager.default.fileExists(atPath: file.path) {
            let legacy = try defaults.data(forKey: key).map { try JSONDecoder().decode([Self].self, from: $0) } ?? []
            try save(legacy, to: file)
        }
        defaults.removeObject(forKey: key)
        defaults.removeObject(forKey: flag)
    }
}

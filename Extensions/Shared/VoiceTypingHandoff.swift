import Foundation

/// A single pending request. A completed result can be inserted only by the
/// keyboard, and only after the person explicitly chooses the focused field.
public enum VoiceTypingHandoff {
    public static let appGroup = "group.build.opennotes.shared"
    private static let pendingKey = "keyboardPendingRequest"
    private static let resultPrefix = "keyboardResult."
    private static var defaults: UserDefaults? { UserDefaults(suiteName: appGroup) }

    public static func currentID() -> UUID? {
        defaults?.string(forKey: pendingKey).flatMap(UUID.init(uuidString:))
    }

    /// The host should present its recorder only for unfinished requests.
    public static func pendingRequestID() -> UUID? {
        guard let id = currentID(), result(for: id) == nil else { return nil }
        return id
    }

    @discardableResult public static func begin() -> UUID {
        if let id = currentID() { return id }
        let id = UUID()
        defaults?.set(id.uuidString, forKey: pendingKey)
        return id
    }

    public static func result(for id: UUID) -> String? {
        defaults?.string(forKey: resultPrefix + id.uuidString)
    }

    @discardableResult public static func complete(requestID: UUID, text: String) -> Bool {
        guard currentID() == requestID, let defaults, !text.isEmpty else { return false }
        defaults.set(text, forKey: resultPrefix + requestID.uuidString)
        return true
    }

    public static func clear(_ id: UUID) {
        guard currentID() == id else { return }
        defaults?.removeObject(forKey: "voice.requestStyle." + id.uuidString)
        defaults?.removeObject(forKey: resultPrefix + id.uuidString)
        defaults?.removeObject(forKey: pendingKey)
    }
}

public enum DictationStyle: String, CaseIterable, Codable, Identifiable {
    case raw, plain, concise, professional, casual
    public var id: String { rawValue }
    public var title: String { self == .raw ? "Verbatim" : rawValue.capitalized }
}

public struct WritingPreset: Identifiable, Codable, Equatable {
    public var id = UUID()
    public var name: String
    public var style: DictationStyle
}

public enum VoiceTypingPreferences {
    public static var shared: UserDefaults { UserDefaults(suiteName: VoiceTypingHandoff.appGroup)! }
    public static let languageKey = "voice.language"
    public static let styleKey = "voice.style"
    public static let dictionaryKey = "voice.dictionary"
    public static let presetsKey = "voice.presets"
    public static var language: String? {
        let value = shared.string(forKey: languageKey) ?? ""
        return value.count == 2 ? value : nil
    }
    public static var dictionary: [String] {
        Array((shared.string(forKey: dictionaryKey) ?? "").components(separatedBy: .newlines)
            .map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80)) }
            .filter { !$0.isEmpty }.prefix(100))
    }
    public static var defaultStyle: DictationStyle {
        shared.string(forKey: styleKey).flatMap(DictationStyle.init) ?? .raw
    }
    public static var presets: [WritingPreset] {
        get { (try? JSONDecoder().decode([WritingPreset].self, from: shared.data(forKey: presetsKey) ?? Data())) ?? [] }
        set { shared.set(try? JSONEncoder().encode(newValue), forKey: presetsKey) }
    }
    public static func requestStyle(_ id: UUID) -> DictationStyle {
        shared.string(forKey: "voice.requestStyle." + id.uuidString).flatMap(DictationStyle.init) ?? defaultStyle
    }
    public static func setRequestStyle(_ style: DictationStyle, id: UUID) {
        shared.set(style.rawValue, forKey: "voice.requestStyle." + id.uuidString)
    }
}

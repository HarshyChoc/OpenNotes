import SwiftUI
import UIKit

struct VoiceTypingPreferencesView: View {
    @AppStorage(VoiceTypingPreferences.languageKey, store: VoiceTypingPreferences.shared) private var language = ""
    @AppStorage(VoiceTypingPreferences.styleKey, store: VoiceTypingPreferences.shared) private var style = "raw"
    @AppStorage(VoiceTypingPreferences.dictionaryKey, store: VoiceTypingPreferences.shared) private var dictionary = ""
    @EnvironmentObject private var store: NotesStore
    @State private var keepHistory = false
    @State private var history = [SavedDictation]()
    @State private var historyError: String?
    @State private var presets = VoiceTypingPreferences.presets
    @State private var presetName = ""
    @State private var presetStyle = DictationStyle.professional
    @State private var confirmClear = false
    @State private var copied: UUID?
    private let languages = ["ar","bg","ca","cs","da","de","el","en","es","et","fa","fi","fr","he","hi","hr","hu","id","it","ja","ko","lt","lv","ms","nl","no","pl","pt","ro","ru","sk","sl","sv","ta","te","th","tr","uk","ur","vi","zh"]

    var body: some View {
        Form {
            Section("Dictation") {
                Picker("Spoken language", selection: $language) {
                    Text("Detect automatically").tag("")
                    ForEach(languages.sorted { label($0) < label($1) }, id: \.self) { Text(label($0)).tag($0) }
                }
                Picker("Default writing style", selection: $style) {
                    ForEach(DictationStyle.allCases) { Text($0.title).tag($0.rawValue) }
                }
                Text("Verbatim inserts the transcript directly. Other styles send it to Luna for editing. You can change style from the keyboard.").font(.footnote).foregroundStyle(.secondary)
            }
            Section("App presets") {
                ForEach(presets) { preset in
                    HStack { Text(preset.name); Spacer(); Text(preset.style.title).foregroundStyle(.secondary) }
                }.onDelete { offsets in presets.remove(atOffsets: offsets); VoiceTypingPreferences.presets = presets }
                TextField("App or context, e.g. Mail", text: $presetName)
                Picker("Preset style", selection: $presetStyle) { ForEach(DictationStyle.allCases) { Text($0.title).tag($0) } }
                Button("Save preset") {
                    let name = String(presetName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
                    presets.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
                    presets.append(WritingPreset(name: name, style: presetStyle))
                    VoiceTypingPreferences.presets = presets; presetName = ""
                }.disabled(presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || presets.count >= 20)
                Text("Select a preset from the keyboard’s style menu when you switch apps. OpenNotes remembers the style for the current text document.").font(.footnote).foregroundStyle(.secondary)
            }
            Section("Personal dictionary") {
                TextField("Names and terms, one per line", text: $dictionary, axis: .vertical)
                    .lineLimit(3...8).autocorrectionDisabled()
                Text("Up to 100 terms, 80 characters each, are sent with styled dictations to preserve spelling.").font(.footnote).foregroundStyle(.secondary)
            }
            Section("Local history") {
                Toggle("Keep the last 25 dictations", isOn: Binding(get: { keepHistory }, set: changeHistory))
                Text("Saved only in this notebook on this iPhone. Turning history off deletes the saved texts.").font(.footnote).foregroundStyle(.secondary)
                if let historyError { Text(historyError).font(.footnote).foregroundStyle(.secondary) }
                if history.isEmpty { Text("No saved dictations").foregroundStyle(.secondary) }
                ForEach(history) { item in
                    VStack(alignment: .leading, spacing: 7) {
                        Text(item.date.formatted()).font(.caption).foregroundStyle(.secondary)
                        Text(item.text).lineLimit(5).textSelection(.enabled)
                        Button(copied == item.id ? "Copied" : "Copy") { UIPasteboard.general.string = item.text; copied = item.id }
                    }
                }
                if !history.isEmpty { Button("Clear dictation history", role: .destructive) { confirmClear = true } }
            }
        }
        .navigationTitle("Voice preferences")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { presets = VoiceTypingPreferences.presets }
        .onChange(of: store.dictationHistoryURL, initial: true) { _, _ in refreshHistory() }
        .confirmationDialog("Clear this notebook’s saved dictations?", isPresented: $confirmClear) {
            Button("Clear history", role: .destructive) { changeHistory(true) }
        }
    }
    private func refreshHistory() {
        do {
            let file = store.dictationHistoryURL
            if store.isDeviceNotebook { try SavedDictation.migrateDeviceHistory(to: file) }
            let saved = try SavedDictation.load(from: file)
            keepHistory = saved != nil; history = saved ?? []; historyError = nil
        } catch { history = []; historyError = error.localizedDescription }
    }

    private func changeHistory(_ enabled: Bool) {
        do {
            if enabled { try SavedDictation.save([], to: store.dictationHistoryURL) }
            else { try SavedDictation.disable(store.dictationHistoryURL) }
            refreshHistory()
        } catch { historyError = error.localizedDescription }
    }

    private func label(_ code: String) -> String {
        Locale.current.localizedString(forLanguageCode: code)?.localizedCapitalized ?? code
    }
}

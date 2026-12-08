import UIKit

final class VoiceTypingKeyboardViewController: UIInputViewController {
    private let status = UILabel()
    private let action = UIButton(type: .system)
    private let cancel = UIButton(type: .system)
    private let styleButton = UIButton(type: .system)
    private var selectedStyle: DictationStyle?
    private var selectedDocument: UUID?
    private var settingsSignature = ""
    private var refreshTimer: Timer?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .secondarySystemBackground
        status.font = .preferredFont(forTextStyle: .footnote)
        status.adjustsFontForContentSizeCategory = true
        status.textColor = .secondaryLabel
        status.numberOfLines = 0
        status.textAlignment = .center

        action.configuration = .filled()
        action.configuration?.cornerStyle = .capsule
        action.configuration?.baseBackgroundColor = UIColor(red: 0.71, green: 0.75, blue: 0.34, alpha: 1)
        action.configuration?.baseForegroundColor = .black
        action.addTarget(self, action: #selector(primaryAction), for: .touchUpInside)
        let globe = UIButton(type: .system)
        globe.setImage(UIImage(systemName: "globe"), for: .normal)
        globe.accessibilityLabel = "Next keyboard"
        globe.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        cancel.setTitle("Discard dictation", for: .normal)
        cancel.addTarget(self, action: #selector(discard), for: .touchUpInside)
        let close = UIButton(type: .system)
        close.setImage(UIImage(systemName: "keyboard.chevron.compact.down"), for: .normal)
        close.accessibilityLabel = "Hide keyboard"
        close.addTarget(self, action: #selector(closeKeyboard), for: .touchUpInside)
        styleButton.showsMenuAsPrimaryAction = true
        styleButton.titleLabel?.font = .preferredFont(forTextStyle: .caption1)
        styleButton.accessibilityLabel = "Writing style"
        let footer = UIStackView(arrangedSubviews: [globe, styleButton, UIView(), cancel, UIView(), close])
        let root = UIStackView(arrangedSubviews: [status, action, footer])
        root.axis = .vertical
        root.spacing = 10
        root.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            root.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            root.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
            root.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -6),
            action.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            globe.widthAnchor.constraint(equalToConstant: 44),
            close.widthAnchor.constraint(equalToConstant: 44),
            footer.heightAnchor.constraint(equalToConstant: 44)
        ])
        refresh()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        refresh()
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    private func refresh() {
        let id = hasFullAccess ? VoiceTypingHandoff.currentID() : nil
        let ready = id.flatMap(VoiceTypingHandoff.result(for:)) != nil
        cancel.isHidden = id == nil
        styleButton.isHidden = !hasFullAccess || id != nil
        if hasFullAccess { updateStyles() }
        action.isEnabled = hasFullAccess
        action.configuration?.title = ready ? "Insert dictation" : id == nil ? "Start dictation" : "Open OpenNotes"
        status.text = !hasFullAccess ? "In Settings, enable Allow Full Access for the OpenNotes keyboard." :
            ready ? "Choose a text field, then insert your dictation." :
            id == nil ? "Dictate with OpenNotes" : "Switch to the OpenNotes app to record. Then return to this keyboard."
    }

    private func updateStyles() {
        // UIKit can briefly return nil while the remote keyboard is attaching.
        // Swift imports this Objective-C property as nonoptional UUID. Read its
        // public getter as an object so that a missing document is safe.
        let getter = #selector(getter: UITextDocumentProxy.documentIdentifier)
        let proxy = textDocumentProxy as NSObjectProtocol
        let document = proxy.responds(to: getter) ? proxy.perform(getter)?.takeUnretainedValue() as? UUID : nil
        let defaults = VoiceTypingPreferences.shared
        if selectedDocument != document {
            selectedDocument = document
            let map = defaults.dictionary(forKey: "voice.documentStyles") as? [String:String] ?? [:]
            selectedStyle = document.flatMap { map[$0.uuidString] }.flatMap(DictationStyle.init)
        }
        let style = selectedStyle ?? VoiceTypingPreferences.defaultStyle
        let presets = VoiceTypingPreferences.presets
        let signature = style.rawValue + presets.map { $0.name + $0.style.rawValue }.joined()
        guard signature != settingsSignature else { return }
        settingsSignature = signature
        styleButton.setTitle(style.title + " ▾", for: .normal)
        var actions = DictationStyle.allCases.map { candidate in
            UIAction(title: candidate.title, state: style == candidate ? .on : .off) { [weak self] _ in self?.choose(candidate) }
        }
        actions += presets.map { preset in UIAction(title: preset.name + " · " + preset.style.title) { [weak self] _ in self?.choose(preset.style) } }
        styleButton.menu = UIMenu(title: "Writing style", children: actions)
    }

    private func choose(_ style: DictationStyle) {
        selectedStyle = style
        if let selectedDocument {
            var map = VoiceTypingPreferences.shared.dictionary(forKey: "voice.documentStyles") as? [String:String] ?? [:]
            if map.count >= 40, let old = map.keys.sorted().first { map.removeValue(forKey: old) }
            map[selectedDocument.uuidString] = style.rawValue
            VoiceTypingPreferences.shared.set(map, forKey: "voice.documentStyles")
        }
        updateStyles()
    }

    @objc private func primaryAction() {
        guard hasFullAccess else { return }
        let existing = VoiceTypingHandoff.currentID()
        let id = VoiceTypingHandoff.begin()
        if existing == nil { VoiceTypingPreferences.setRequestStyle(selectedStyle ?? VoiceTypingPreferences.defaultStyle, id: id) }
        if let text = VoiceTypingHandoff.result(for: id) {
            textDocumentProxy.insertText(text)
            VoiceTypingHandoff.clear(id)
        } else if let url = URL(string: "opennotes://dictate?requestID=\(id.uuidString)") {
            // Keyboard extensions cannot depend on iOS permitting this launch.
            // The pending request also opens on the next manual host activation.
            extensionContext?.open(url)
        }
        refresh()
    }

    @objc private func discard() {
        if let id = VoiceTypingHandoff.currentID() { VoiceTypingHandoff.clear(id) }
        refresh()
    }
    @objc private func closeKeyboard() { dismissKeyboard() }
}

import Foundation

/// A person is the attendee string supplied by the calendar or note. Never infer
/// an employer from a person's name, or treat a mailbox provider as a company.
struct MacLibraryIndex {
    struct Entry: Identifiable {
        let id: String
        let label: String
        var notes: Set<UUID>
    }

    private static let personalDomains: Set<String> = [
        "gmail.com", "googlemail.com", "hotmail.com", "outlook.com", "live.com",
        "icloud.com", "me.com", "mac.com", "yahoo.com", "aol.com", "pm.me",
        "proton.me", "protonmail.com", "msn.com", "fastmail.com", "hey.com"
    ]

    let people: [Entry]
    let companies: [Entry]
    let customerCalls: Set<UUID>

    init(_ notes: [Meeting] = []) {
        var contacts = [String: Entry]()
        var domains = [String: Entry]()
        var calls = Set<UUID>()
        for note in notes {
            for raw in note.attendees {
                let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                let key = name.lowercased()
                contacts[key, default: Entry(id: key, label: name, notes: [])].notes.insert(note.id)
                if let domain = Self.domain(in: name) {
                    domains[domain, default: Entry(id: domain, label: domain, notes: [])].notes.insert(note.id)
                }
            }
            let words = note.title.lowercased().split { !$0.isLetter }
            if !Set(words).isDisjoint(with: ["customer", "customers", "client", "clients", "demo", "discovery", "prospect", "sales"]) {
                calls.insert(note.id)
            }
        }
        func sorted(_ entries: [String: Entry]) -> [Entry] {
            entries.values.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
        }
        people = sorted(contacts)
        companies = sorted(domains)
        customerCalls = calls
    }

    private static func domain(in name: String) -> String? {
        guard let at = name.lastIndex(of: "@"), at != name.startIndex else { return nil }
        let domain = name[name.index(after: at)...].prefix { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." }.lowercased()
        let segments = domain.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 2, segments.allSatisfy({ !$0.isEmpty }),
              !personalDomains.contains(domain) else { return nil }
        return domain
    }

    static func match(_ note: Meeting, query: String) -> String? {
        if query.isEmpty || note.displayTitle.localizedStandardContains(query) { return "Note" }
        if note.attendees.contains(where: { $0.localizedStandardContains(query) }) { return "Attendee" }
        if note.privateNotes.localizedStandardContains(query) { return "My notes" }
        if note.summary.localizedStandardContains(query) { return "Summary" }
        if note.turns.contains(where: { $0.text.localizedStandardContains(query) || $0.speaker.localizedStandardContains(query) }) { return "Transcript" }
        return nil
    }

    static func suggestion(for note: Meeting, folders: [Folder]) -> Folder? {
        guard note.folderIDs.isEmpty else { return nil }
        return folders.filter { $0.name.count >= 3 && note.title.localizedStandardContains($0.name) }
            .max { $0.name.count < $1.name.count }
    }
}

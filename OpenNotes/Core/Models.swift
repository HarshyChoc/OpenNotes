import Foundation

enum MeetingStatus: String, Codable, CaseIterable { case draft, recording, paused, transcribing, summarizing, ready, failed }

struct TranscriptTurn: Identifiable, Codable, Hashable {
    var id = UUID()
    var speaker: String
    var text: String
    var start: Double? = nil
    var end: Double? = nil
}

struct Meeting: Identifiable, Codable, Equatable {
    var id = UUID()
    var title = ""
    var createdAt = Date()
    var privateNotes = ""
    var summary = ""
    var turns: [TranscriptTurn] = []
    var status: MeetingStatus = .draft
    var attendees: [String] = []
    var folderIDs: [UUID] = []
    var photos: [Data] = []
    var failure: String?
    var duration: Double = 0
    var eventID: String?
    // Paths are relative to this meeting's sandbox directory.
    var audioFiles: [String] = []
    var completedAudio: [String] = []
    var localRevision: Int64 = 1
    var dismissedEventSuggestion: String?
    var deletedAt: Date?
    var displayTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Untitled note" : title }
}

struct Folder: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var description = ""
    var icon = "📁"
    var isPublic = false
    var isFavorite = false
}

struct AgendaEvent: Identifiable, Hashable {
    var id: String
    var title: String
    var start: Date
    var end: Date
    var attendees: [String]
}

enum ChatScope: Codable, Hashable { case all, meeting(UUID), folder(UUID) }

struct Citation: Codable, Hashable, Identifiable {
    var noteID: UUID
    var turnID: UUID?
    var quote: String
    var id: String { [noteID.uuidString, turnID?.uuidString ?? "", quote].joined(separator: "/") }
}

struct ChatMessage: Codable, Equatable, Identifiable {
    var id = UUID()
    var role: String
    var text: String
    var citations: [Citation] = []
    var images: [Data] = []
    var feedback = 0
}

struct ChatThread: Codable, Equatable, Identifiable {
    var id = UUID()
    var scope: ChatScope
    var title: String
    var messages: [ChatMessage] = []
    var pinned = false
    var updatedAt = Date()
    var selectedMeetingIDs: [UUID]?
}

struct Notebook: Codable {
    var version = 1
    var meetings: [Meeting] = []
    var folders: [Folder] = []
    var threads: [ChatThread] = []
    var trash: [Meeting] = []
    // Only the meeting ID, revision and deletion date survive expiry for paired devices.
    var tombstones: [Meeting] = []
    var deletedThreadIDs: Set<UUID> = []
    var syncGeneration: UUID?
}
extension Notebook {
    init(from decoder: Decoder) throws {
        let f = try decoder.container(keyedBy: CodingKeys.self)
        version = try f.decode(Int.self, forKey: .version)
        meetings = try f.decode([Meeting].self, forKey: .meetings)
        folders = try f.decodeIfPresent([Folder].self, forKey: .folders) ?? []
        threads = try f.decodeIfPresent([ChatThread].self, forKey: .threads) ?? []
        trash = try f.decodeIfPresent([Meeting].self, forKey: .trash) ?? []
        tombstones = try f.decodeIfPresent([Meeting].self, forKey: .tombstones) ?? []
        deletedThreadIDs = try f.decodeIfPresent(Set<UUID>.self, forKey: .deletedThreadIDs) ?? []
        syncGeneration = try f.decodeIfPresent(UUID.self, forKey: .syncGeneration)
    }
}

enum NotebookError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

enum SyncApplyResult { case applied, conflict, unavailable }

// A notebook created before pairing/sync has no revision yet.
extension Meeting {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(UUID.self, forKey: .id)
        title = try fields.decode(String.self, forKey: .title)
        createdAt = try fields.decode(Date.self, forKey: .createdAt)
        privateNotes = try fields.decode(String.self, forKey: .privateNotes)
        summary = try fields.decode(String.self, forKey: .summary)
        turns = try fields.decode([TranscriptTurn].self, forKey: .turns)
        status = try fields.decode(MeetingStatus.self, forKey: .status)
        attendees = try fields.decodeIfPresent([String].self, forKey: .attendees) ?? []
        folderIDs = try fields.decodeIfPresent([UUID].self, forKey: .folderIDs) ?? []
        photos = try fields.decodeIfPresent([Data].self, forKey: .photos) ?? []
        failure = try fields.decodeIfPresent(String.self, forKey: .failure)
        duration = try fields.decodeIfPresent(Double.self, forKey: .duration) ?? 0
        eventID = try fields.decodeIfPresent(String.self, forKey: .eventID)
        audioFiles = try fields.decodeIfPresent([String].self, forKey: .audioFiles) ?? []
        completedAudio = try fields.decodeIfPresent([String].self, forKey: .completedAudio) ?? []
        localRevision = try fields.decodeIfPresent(Int64.self, forKey: .localRevision) ?? 1
        dismissedEventSuggestion = try fields.decodeIfPresent(String.self, forKey: .dismissedEventSuggestion)
        deletedAt = try fields.decodeIfPresent(Date.self, forKey: .deletedAt)
    }
}

struct ChatEditAction: Decodable {
    enum Kind: String, Decodable {
        case renameNote = "rename_note"
        case replaceSummary = "replace_summary"
        case updatePrivateNotes = "update_private_notes"
        case createFolder = "create_folder"
        case renameFolder = "rename_folder"
        case addToFolder = "add_to_folder"
        case removeFromFolder = "remove_from_folder"
    }
    let kind: Kind
    let noteID: UUID?
    let folderID: UUID?
    let text: String?
    enum CodingKeys: String, CodingKey { case kind, noteID = "note_id", folderID = "folder_id", text }
}

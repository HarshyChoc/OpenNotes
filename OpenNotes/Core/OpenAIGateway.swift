import Foundation
import CryptoKit

/// Small async HTTP client for the local OpenNotes AI service. API keys stay on the server.
struct OpenAIGateway {
    let baseURL: URL
    var session: URLSession
    var diarizationEnabled: Bool

    init(baseURL: String, session: URLSession = CollaborationTransport.session, diarizationEnabled: Bool = UserDefaults.standard.bool(forKey: "opennotes.diarization")) throws {
        guard let origin = try? CollaborationTransport.origin(baseURL), let url = URL(string: origin) else { throw GatewayError.untrustedEndpoint }
        self.baseURL = url
        self.session = session
        self.diarizationEnabled = diarizationEnabled
    }

    func status() async throws -> String {
        let (data, response) = try await session.data(from: endpoint("/v1/status"))
        try Self.validate(response, data: data)
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let configured = object["configured"] as? Bool {
                if configured { return "Connected · " + (object["agent_model"] as? String ?? "OpenAI") }
                return object["message"] as? String ?? "Gateway connected. An OpenAI API key is required on the server."
            }
        }
        return String(data: data, encoding: .utf8) ?? "OK"
    }

    func transcribe(file: URL, identifySpeakers: Bool? = nil, language: String? = nil) async throws -> [TranscriptTurn] {
        let boundary = "OpenNotes-\(UUID().uuidString)"
        var request = URLRequest(url: endpoint("/v1/transcribe"))
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data()
        let filename = "recording." + file.pathExtension.lowercased().filter { $0.isLetter || $0.isNumber }
        let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
        let model = (identifySpeakers ?? diarizationEnabled) ? "gpt-4o-transcribe-diarize" : "gpt-4o-mini-transcribe"
        let languageCode = language?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if let languageCode, languageCode.range(of: "^[a-z]{2}$", options: .regularExpression) == nil {
            throw GatewayError.invalidResponse("Choose a two-letter dictation language code.")
        }
        var signature = SHA256()
        signature.update(data: Data(model.utf8))
        if let languageCode { signature.update(data: Data((":" + languageCode).utf8)) }
        signature.update(data: bytes)
        request.setValue(signature.finalize().map { String(format: "%02x", $0) }.joined(), forHTTPHeaderField: "Idempotency-Key")
        try await authorize(&request)
        request.timeoutInterval = 240
        let mime = file.pathExtension.lowercased() == "m4a" ? "audio/mp4" : "application/octet-stream"
        body.appendUTF8("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\nContent-Type: \(mime)\r\n\r\n")
        body.append(bytes)
        body.appendUTF8("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\n\(model)")
        if let languageCode {
            body.appendUTF8("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\n\(languageCode)")
        }
        let seconds = await AudioChunks.duration(of: file)
        body.appendUTF8("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"duration_seconds\"\r\n\r\n\(seconds)")
        body.appendUTF8("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"offset_seconds\"\r\n\r\n0\r\n--\(boundary)--\r\n")
        request.httpBody = body
        let (data, response) = try await session.data(for: request)
        try Self.validate(response, data: data)
        if let envelope = try? JSONDecoder().decode(TranscriptionEnvelope.self, from: data) {
            return envelope.segments.map { TranscriptTurn(speaker: $0.speakerID ?? "Speaker", text: $0.text, start: $0.start, end: $0.end) }
        }
        if let envelope = try? JSONDecoder().decode(TurnEnvelope.self, from: data) { return envelope.turns }
        if let direct = try? JSONDecoder().decode([TranscriptTurn].self, from: data) { return direct }
        throw GatewayError.invalidResponse("Transcription response did not contain transcript turns.")
    }

    /// Uploads chunks in order and converts chunk-relative timestamps into recording time.
    func transcribe(chunks: [AudioChunk]) async throws -> [TranscriptTurn] {
        var result: [TranscriptTurn] = []
        for chunk in chunks.sorted(by: { $0.startOffset < $1.startOffset }) {
            let turns = try await transcribe(file: chunk.url)
            result.append(contentsOf: turns.map { turn in
                TranscriptTurn(id: turn.id, speaker: turn.speaker, text: turn.text,
                               start: turn.start.map { $0 + chunk.startOffset },
                               end: turn.end.map { $0 + chunk.startOffset })
            })
        }
        return result
    }

    func summarize(meeting: Meeting, template: String? = nil) async throws -> String {
        let transcript = meeting.turns.map { "\($0.speaker): \($0.text)" }.joined(separator: "\n")
        let profileKeys = ["name", "job", "company", "description", "role"]
        let profile = profileKeys.reduce(into: [String: String]()) { values, key in
            if let value = UserDefaults.standard.string(forKey: "opennotes.profile." + key), !value.isEmpty {
                values[key] = String(value.prefix(1200))
            }
        }
        var payload: [String: Any] = ["note_id": meeting.id.uuidString, "title": String(meeting.title.prefix(800)),
                                       "transcript": transcript, "private_notes": meeting.privateNotes, "profile": profile]
        if let template { payload["template"] = template }
        let data = try await postJSON(path: "/v1/summary", payload: payload)
        return try Self.string(in: data, keys: ["markdown", "summary", "text", "content"])
    }

    func chat(question: String, history: [ChatMessage], notes: [Meeting], images: [Data]) async throws -> (String, [Citation]) {
        let context = Self.retrievalContext(question: question, history: history, notes: notes)
        let payload: [String: Any] = [
            "question": question,
            "history": history.suffix(12).map { ["role": $0.role, "text": String($0.text.prefix(4000))] },
            "notes": context.notes,
            "images": images.map { $0.base64EncodedString() }
        ]
        let data = try await postJSON(path: "/v1/chat", payload: payload)
        let answer = try Self.string(in: data, keys: ["answer", "text", "message", "content"])
        let citations: [Citation]
        if let envelope = try? JSONDecoder().decode(CitationEnvelope.self, from: data) {
            citations = envelope.citations.compactMap { item in
                guard let note = UUID(uuidString: item.noteID) else { return nil }
                return Citation(noteID: note, turnID: item.turnID.flatMap(UUID.init(uuidString:)), quote: item.quote)
            }
        }
        else { citations = [] }
        return (context.coverage.map { answer + "\n\n_" + $0 + "_" } ?? answer, citations)
    }

    // Search the entire caller-selected scope locally before sending a bounded working set.
    // Excerpts stay verbatim so returned citations still resolve against the full local document.
    static func retrievalContext(question: String, history: [ChatMessage], notes: [Meeting]) -> (notes: [[String: Any]], coverage: String?) {
        let stopWords: Set<String> = ["the","and","what","where","when","which","who","with","for","that","did","can","from","this","meeting","notes","was","were","about","any","our"]
        let query = [question, history.last(where: { $0.role == "user" })?.text ?? ""].joined(separator: " ")
        let terms = Set(query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init).filter { $0.count > 1 && !stopWords.contains($0) })
        func score(_ text: String) -> Int {
            let folded = text.lowercased()
            return terms.reduce(0) { sum, word in sum + (folded.contains(word) ? 1 : 0) }
        }
        func excerpt(_ text: String, limit: Int) -> String {
            guard text.utf8.count > limit, text.count > limit else { return text }
            let match = terms.sorted().compactMap { word in text.range(of: word, options: .caseInsensitive)?.lowerBound }.min()
            let index = match.map { text.index($0, offsetBy: -limit / 3, limitedBy: text.startIndex) ?? text.startIndex } ?? text.startIndex
            return String(text[index...].prefix(limit))
        }
        var ranked: [(note: Meeting, rank: Int)] = []
        for note in notes {
            let metadata = score(note.displayTitle) * 4 + max(score(note.summary), score(note.privateNotes))
            let strongest = note.turns.reduce(0) { max($0, score($1.text)) }
            ranked.append((note, metadata + strongest))
        }
        ranked.sort { left, right in
            if left.rank == right.rank { return left.note.createdAt > right.note.createdAt }
            return left.rank > right.rank
        }
        let selected = ranked.prefix(24)
        let perNote = max(20, 360 / max(1, selected.count))
        var limited = selected.count < notes.count
        var payload: [[String: Any]] = []
        for item in selected {
            let note = item.note
            var turnScores: [(index: Int, rank: Int)] = []
            for (index, turn) in note.turns.enumerated() { turnScores.append((index, score(turn.text))) }
            turnScores.sort { left, right in
                if left.rank == right.rank { return left.index < right.index }
                return left.rank > right.rank
            }
            let selectedIndices: [Int] = turnScores.prefix(perNote).map(\.index).sorted()
            let count = selected.count * max(1, selectedIndices.count)
            let turnLimit = max(600, min(40_000, 650_000 / max(1, count)))
            if selectedIndices.count < note.turns.count || note.privateNotes.count > 2200 || note.summary.count > 2200 { limited = true }
            var turns: [[String: String]] = []
            for index in selectedIndices {
                let turn = note.turns[index]
                if turn.text.count > turnLimit { limited = true }
                turns.append(["id": turn.id.uuidString, "speaker": String(turn.speaker.prefix(200)), "text": excerpt(turn.text, limit: turnLimit)])
            }
            var entry: [String: Any] = ["id": note.id.uuidString, "title": String(note.displayTitle.prefix(800))]
            entry["private_notes"] = excerpt(note.privateNotes, limit: 2200)
            entry["summary"] = excerpt(note.summary, limit: 2200)
            entry["turns"] = turns
            payload.append(entry)
        }
        let coverage = limited ? "This answer used selected passages from \(selected.count) of \(notes.count) notes in this scope." : nil
        return (payload, coverage)
    }

    func proposeEdit(instruction: String, notes: [Meeting], folders: [Folder]) async throws -> ChatEditAction {
        guard instruction.count <= 6000 else { throw NotebookError.message("Use a request of 6,000 characters or fewer.") }
        let metadata = notes.map { note in
            ["id": note.id.uuidString, "title": note.displayTitle, "summary": note.summary, "private_notes": note.privateNotes]
        }
        let folderRows = folders.map { ["id": $0.id.uuidString, "name": $0.name] }
        let documentBytes = notes.reduce(0) { $0 + $1.displayTitle.utf8.count + $1.summary.utf8.count + $1.privateNotes.utf8.count }
        guard notes.count <= 300, folders.count <= 500, documentBytes < 145_000 else {
            throw NotebookError.message("Open this action from a specific meeting or a smaller folder so Luna can review the complete editable text.")
        }
        let data = try await postJSON(path: "/v1/actions", payload: ["instruction": instruction, "notes": metadata, "folders": folderRows])
        struct Response: Decodable { let action: ChatEditAction }
        return try JSONDecoder().decode(Response.self, from: data).action
    }

    private func postJSON(path: String, payload: [String: Any]) async throws -> Data {
        var request = URLRequest(url: endpoint(path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        request.httpBody = body
        request.setValue(SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined(), forHTTPHeaderField: "Idempotency-Key")
        request.timeoutInterval = 240
        try await authorize(&request)
        let (data, response) = try await session.data(for: request)
        try Self.validate(response, data: data)
        return data
    }

    private func authorize(_ request: inout URLRequest) async throws {
        guard baseURL.scheme?.lowercased() == "https" else { return }
        let base = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let headers = try await SharingSession.shared.authorizationHeaders(base: base)
        for (header, value) in headers { request.setValue(value, forHTTPHeaderField: header) }
    }

    private func endpoint(_ path: String) -> URL {
        let root = baseURL.absoluteString.hasSuffix("/") ? String(baseURL.absoluteString.dropLast()) : baseURL.absoluteString
        return URL(string: root + path)!
    }

    private static func validate(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { throw GatewayError.invalidResponse("The server returned a non-HTTP response.") }
        guard (200..<300).contains(http.statusCode) else {
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let detail = (object?["error"] as? [String: Any])?["message"] as? String ?? object?["detail"] as? String
            throw GatewayError.server(status: http.statusCode, message: detail ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode))
        }
    }

    private static func string(in data: Data, keys: [String]) throws -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw GatewayError.invalidResponse("The server returned invalid JSON.") }
        for key in keys { if let value = object[key] as? String { return value } }
        throw GatewayError.invalidResponse("Response did not include \(keys.joined(separator: ", ")).")
    }
}

private struct TranscriptionEnvelope: Decodable {
    struct Segment: Decodable {
        let start: Double?
        let end: Double?
        let text: String
        let speakerID: String?
        enum CodingKeys: String, CodingKey { case start, end, text, speakerID = "speaker_id" }
    }
    let segments: [Segment]
}

private struct TurnEnvelope: Decodable {
    let turns: [TranscriptTurn]
    enum CodingKeys: String, CodingKey { case turns, segments, transcript }
    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        if let value = try box.decodeIfPresent([TranscriptTurn].self, forKey: .turns) { turns = value }
        else if let value = try box.decodeIfPresent([TranscriptTurn].self, forKey: .segments) { turns = value }
        else { turns = try box.decode([TranscriptTurn].self, forKey: .transcript) }
    }
}

private struct CitationEnvelope: Decodable {
    struct Item: Decodable {
        let noteID: String
        let turnID: String?
        let quote: String
        enum CodingKeys: String, CodingKey { case noteID = "note_id", turnID = "turn_id", quote }
    }
    let citations: [Item]
    enum CodingKeys: String, CodingKey { case citations }
    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        citations = try box.decodeIfPresent([Item].self, forKey: .citations) ?? []
    }
}

enum GatewayError: LocalizedError {
    case untrustedEndpoint
    case invalidResponse(String)
    case server(status: Int, message: String)
    var errorDescription: String? {
        switch self {
        case .untrustedEndpoint: return "Use an HTTPS AI server or a localhost development server."
        case .invalidResponse(let message): return message
        case .server(let status, let message): return "AI server error (\(status)): \(message)"
        }
    }
}

private extension Data {
    mutating func appendUTF8(_ string: String) { append(Data(string.utf8)) }
}

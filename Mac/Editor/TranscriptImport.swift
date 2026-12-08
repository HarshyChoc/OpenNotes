import Foundation

/// Converts timed captions and speaker-labelled plain text into the same turns used by recording.
enum MacTranscriptImport {
    static func readSource(_ url: URL) throws -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
        let utf16 = bytes.starts(with: [0xff, 0xfe]) || bytes.starts(with: [0xfe, 0xff])
        guard let source = String(data: bytes, encoding: utf16 ? .utf16 : .utf8) else {
            throw NotebookError.message("Save the transcript as UTF-8 or UTF-16 and try again.")
        }
        return source
    }

    static func parse(_ source: String, fileExtension: String) throws -> [TranscriptTurn] {
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}"))
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        var turns = [TranscriptTurn]()
        if ["srt", "vtt"].contains(fileExtension.lowercased()) {
            for block in lines.split(separator: "") {
                guard let first = block.first,
                      !first.hasPrefix("WEBVTT"), first != "STYLE", first != "REGION",
                      first != "NOTE", !first.hasPrefix("NOTE ") else { continue }
                guard let timing = block.firstIndex(where: { $0.contains("-->") }) else {
                    throw NotebookError.message("Missing caption times on line \(block.startIndex + 1). Check the format or choose Plain text.")
                }
                let pair = block[timing].components(separatedBy: "-->")
                guard pair.count == 2, let start = time(pair[0]), let end = time(pair[1]), end >= start else {
                    throw NotebookError.message("Check the caption times on line \(timing + 1).")
                }
                let cue = block.dropFirst(timing - block.startIndex + 1).joined(separator: " ")
                let label = cue.hasPrefix("<v ") ? cue.dropFirst(3).prefix(while: { $0 != ">" }) : ""
                let stripped = cue.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                    .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
                    .replacingOccurrences(of: "&amp;", with: "&").trimmingCharacters(in: .whitespaces)
                if !stripped.isEmpty {
                    var turn = label.isEmpty ? plainTurn(stripped) : TranscriptTurn(speaker: String(label), text: stripped)
                    turn.start = start
                    turn.end = end
                    turns.append(turn)
                }
            }
        } else {
            turns = lines.filter { !$0.isEmpty }.map(plainTurn)
        }
        guard !turns.isEmpty else {
            throw NotebookError.message("No transcript text found. Choose a TXT file or a caption file with timed cues.")
        }
        return turns
    }

    private static func plainTurn(_ line: String) -> TranscriptTurn {
        let parts = line.components(separatedBy: ": ")
        if parts.count > 1, let name = parts.first, !name.isEmpty, name.count <= 60,
           name.split(separator: " ").count <= 6, !name.contains("://") {
            return TranscriptTurn(speaker: name, text: String(line.dropFirst(name.count + 2)))
        }
        return TranscriptTurn(speaker: "Speaker", text: line)
    }

    private static func time(_ value: String) -> Double? {
        guard let token = value.split(whereSeparator: \.isWhitespace).first else { return nil }
        let parts = token.replacingOccurrences(of: ",", with: ".").components(separatedBy: ":")
        let numbers = parts.compactMap(Double.init)
        guard (2...3).contains(parts.count), numbers.count == parts.count,
              numbers.allSatisfy({ $0.isFinite && $0 >= 0 }), numbers.suffix(2).allSatisfy({ $0 < 60 }) else { return nil }
        let result = numbers.reduce(0) { $0 * 60 + $1 }
        return result < Double(Int.max) ? result : nil
    }
}

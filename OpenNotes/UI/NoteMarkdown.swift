import SwiftUI

struct NoteMarkdown: View {
    let text: String
    private var lines: [String] { text.components(separatedBy: .newlines) }
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { Color.clear.frame(height: 4) }
                else if trimmed.hasPrefix("#") {
                    let heading = String(trimmed.drop(while: { $0 == "#" || $0 == " " }))
                    Text(inline(heading)).font(.system(.title3, design: .default, weight: .semibold)).padding(.top, 6)
                } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(line.first?.isWhitespace == true ? "◦" : "•").foregroundStyle(.secondary)
                        Text(inline(String(trimmed.dropFirst(2))))
                    }.padding(.leading, line.first?.isWhitespace == true ? 18 : 2)
                } else { Text(inline(line)) }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
    }
    private func inline(_ source: String) -> AttributedString {
        (try? AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(source)
    }
}

import AppKit
import SwiftUI

/// The backing string is always plain Markdown. Styling is local to TextKit, so editing,
/// undo, clipboard operations and iPhone sync all use the same source offsets.
struct MacMarkdownEditor: NSViewRepresentable {
    @Binding var text: String
    let label: String
    let identifier: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> MacWritingView {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 580, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        let view = MacWritingView(frame: .zero, textContainer: container)
        view.drawsBackground = false
        view.textContainerInset = NSSize(width: 0, height: 3)
        view.isRichText = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.allowsUndo = true
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.setAccessibilityLabel(label)
        view.setAccessibilityIdentifier(identifier)
        view.string = text
        view.delegate = context.coordinator
        view.restyle()
        return view
    }

    func updateNSView(_ view: MacWritingView, context: Context) {
        // Keep the pre-composition baseline until an IME commits its text.
        guard !view.hasMarkedText() else { return }
        context.coordinator.parent = self
        guard view.string != text else { return }
        let caret = view.selectedRange().location
        view.string = text
        view.setSelectedRange(NSRange(location: min(caret, (text as NSString).length), length: 0))
        view.restyle()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MacWritingView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0,
              let layout = nsView.layoutManager, let container = nsView.textContainer else { return nil }
        if container.containerSize.width != width {
            container.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        }
        layout.ensureLayout(for: container)
        let height = max(layout.usedRect(for: container).maxY, layout.extraLineFragmentRect.maxY)
        return CGSize(width: width, height: max(240, ceil(height) + 24))
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MacMarkdownEditor
        init(_ parent: MacMarkdownEditor) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? MacWritingView, !view.hasMarkedText() else { return }
            parent.text = view.string
            view.restyle()
        }
        func textDidBeginEditing(_ notification: Notification) {
            (notification.object as? MacWritingView)?.restyle()
        }
        func textDidEndEditing(_ notification: Notification) {
            (notification.object as? MacWritingView)?.restyle(forcePreview: true)
        }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? MacWritingView, !view.hasMarkedText(),
                  view.currentLine != view.styledLine else { return }
            view.restyle()
        }
    }
}

final class MacWritingView: NSTextView {
    private static let prefix = try! NSRegularExpression(pattern: #"^([ \t]*)(#{1,6}|[-*+]|[0-9]+[.)])([ \t]+)"#)
    private static let inline = try! NSRegularExpression(pattern: #"(\*\*|__|\x60|~~|\*|_)(.+?)\1"#)
    private var bullets = [(position: Int, inset: CGFloat, nested: Bool)]()
    private var styling = false
    private(set) var styledLine = NSRange(location: NSNotFound, length: 0)
    var currentLine: NSRange {
        guard window?.firstResponder === self else { return NSRange(location: NSNotFound, length: 0) }
        let source = string as NSString
        return source.lineRange(for: NSRange(location: min(source.length, selectedRange().location), length: 0))
    }

    func restyle(forcePreview: Bool = false) {
        guard !styling, let storage = textStorage else { return }
        styling = true
        defer { styling = false }
        let source = string as NSString
        styledLine = forcePreview ? NSRange(location: NSNotFound, length: 0) : currentLine
        bullets.removeAll(keepingCapacity: true)
        let font = NSFont.systemFont(ofSize: 15)
        let base = NSMutableParagraphStyle()
        base.lineSpacing = 4
        base.paragraphSpacing = 6
        let normal: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: base]
        let marker: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 0.1), .foregroundColor: NSColor.clear]
        storage.beginEditing()
        storage.setAttributes(normal, range: NSRange(location: 0, length: source.length))
        var start = 0
        while start < source.length {
            let line = source.lineRange(for: NSRange(location: start, length: 0))
            start = NSMaxRange(line)
            let editing = line.location == styledLine.location
            let paragraph = base.mutableCopy() as! NSMutableParagraphStyle
            var content = line
            if let match = Self.prefix.firstMatch(in: string, options: .withTransparentBounds, range: line) {
                let token = source.substring(with: match.range(at: 2))
                content = NSRange(location: NSMaxRange(match.range), length: line.length - match.range.length)
                if token.hasPrefix("#") {
                    paragraph.paragraphSpacingBefore = line.location == 0 ? 0 : 9
                    paragraph.paragraphSpacing = 8
                    storage.addAttribute(.font, value: NSFont.systemFont(ofSize: token.count == 1 ? 20 : 17, weight: .semibold), range: line)
                    if !editing { storage.addAttributes(marker, range: match.range) }
                } else {
                    let spaces = source.substring(with: match.range(at: 1)).replacingOccurrences(of: "\t", with: "  ").count
                    let inset = CGFloat(min(8, (spaces + 1) / 2)) * 21
                    let number = token.first?.isNumber == true
                    paragraph.headIndent = inset + (number ? 24 : 19)
                    if !editing && !number {
                        paragraph.firstLineHeadIndent = paragraph.headIndent
                        storage.addAttributes(marker, range: match.range)
                        bullets.append((line.location, inset + 3, spaces > 0))
                    }
                }
                storage.addAttribute(.paragraphStyle, value: paragraph, range: line)
            }
            for match in Self.inline.matches(in: string, range: content) {
                let token = source.substring(with: match.range(at: 1))
                let body = match.range(at: 2)
                switch token {
                case "~~": storage.addAttribute(.strikethroughStyle, value: 1, range: body)
                case "`": storage.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular), range: body)
                case "*", "_": storage.addAttribute(.font, value: NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask), range: body)
                default: storage.addAttribute(.font, value: NSFont.systemFont(ofSize: 15, weight: .semibold), range: body)
                }
                if !editing {
                    storage.addAttributes(marker, range: match.range(at: 1))
                    storage.addAttributes(marker, range: NSRange(location: NSMaxRange(body), length: match.range(at: 1).length))
                }
            }
        }
        storage.endEditing()
        typingAttributes = normal
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let layout = layoutManager else { return }
        NSColor.secondaryLabelColor.set()
        for bullet in bullets where bullet.position < (string as NSString).length {
            let glyph = layout.glyphIndexForCharacter(at: bullet.position)
            let line = layout.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
            let dot = NSRect(x: textContainerOrigin.x + bullet.inset, y: textContainerOrigin.y + line.midY - 2, width: 4, height: 4)
            guard dirtyRect.intersects(dot) else { continue }
            let path = NSBezierPath(ovalIn: dot)
            if bullet.nested { path.stroke() } else { path.fill() }
        }
    }
}

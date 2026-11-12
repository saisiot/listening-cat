import AppKit
import RecorderCore

/// Display-only pagination. The original segment and its revisions remain untouched.
/// Each new utterance starts a page; a growing utterance advances every three measured lines.
@MainActor enum CaptionPageLayout {
    static let font = NSFont.systemFont(ofSize: 24, weight: .medium)
    static let linesPerPage = 3

    static func latestSegment(in segments: [TranscriptSegment]) -> TranscriptSegment? {
        segments.last { $0.state != .retracted && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    static func lines(in text: String, width: CGFloat) -> [String] {
        guard width.isFinite, width > 0 else { return [] }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return [] }
        let storage = NSTextStorage(string: value, attributes: [.font: font])
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.lineBreakMode = .byWordWrapping
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        var result: [String] = []
        let source = value as NSString
        layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: container)) { _, _, _, glyphs, _ in
            let characters = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            result.append(source.substring(with: characters).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return result
    }

    static func latestPage(in text: String, width: CGFloat) -> [String] {
        let measured = lines(in: text, width: width)
        guard !measured.isEmpty else { return [] }
        let first = ((measured.count - 1) / linesPerPage) * linesPerPage
        return Array(measured[first...])
    }
}

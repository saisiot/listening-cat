import AppKit
import SwiftUI
import RecorderCore

/// Immutable display snapshot: recognition revisions never change text under a selection.
struct TranscriptCopyDocument: Equatable {
    struct Entry: Equatable {
        let range: NSRange
        let startMS: Int64
        let displayStartMS: Int64
        let absoluteTime: String?
    }
    let id = UUID()
    let text: String
    let entries: [Entry]

    init(segments: [TranscriptSegment], absoluteTimeLabel: (Int64) -> String?, elapsedPosition: (Int64) -> Int64 = { $0 }) {
        var text = ""
        var entries: [Entry] = []
        for segment in segments where segment.state != .retracted && !segment.text.isEmpty {
            if !text.isEmpty { text += "\n\n" }
            let start = (text as NSString).length
            text += segment.text
            entries.append(Entry(range: NSRange(location: start, length: (segment.text as NSString).length),
                                 startMS: segment.startMS, displayStartMS: elapsedPosition(segment.startMS), absoluteTime: absoluteTimeLabel(segment.startMS)))
        }
        self.text = text
        self.entries = entries
    }

    func selectedText(in range: NSRange, includingTimes: Bool) -> String? {
        let source = text as NSString
        guard range.location != NSNotFound, range.location >= 0, range.length > 0,
              range.location <= source.length, range.length <= source.length - range.location,
              source.rangeOfComposedCharacterSequences(for: range) == range else { return nil }
        if !includingTimes { return source.substring(with: range) }
        let fragments = entries.compactMap { entry -> String? in
            let intersection = NSIntersectionRange(range, entry.range)
            guard intersection.length > 0 else { return nil }
            let seconds = max(0, entry.displayStartMS) / 1_000
            let elapsed = String(format: "%02lld:%02lld:%02lld", seconds / 3_600, (seconds / 60) % 60, seconds % 60)
            return "[구간 시작 \(elapsed) · \(entry.absoluteTime ?? "절대 시각 미확인")]\n\(source.substring(with: intersection))"
        }
        return fragments.isEmpty ? nil : fragments.joined(separator: "\n\n")
    }
}

@MainActor final class TranscriptCopySession: ObservableObject {
    @Published private(set) var document: TranscriptCopyDocument?
    @Published var selectedRange = NSRange(location: 0, length: 0)
    @Published private(set) var status: String?
    var isActive: Bool { document != nil }
    var hasSelection: Bool { selectedText(includingTimes: false) != nil }

    func begin(segments: [TranscriptSegment], absoluteTimeLabel: (Int64) -> String?, elapsedPosition: (Int64) -> Int64 = { $0 }) {
        document = TranscriptCopyDocument(segments: segments, absoluteTimeLabel: absoluteTimeLabel, elapsedPosition: elapsedPosition)
        selectedRange = NSRange(location: 0, length: 0)
        status = nil
    }
    func end() {
        document = nil
        selectedRange = NSRange(location: 0, length: 0)
        status = nil
    }
    func selectedText(includingTimes: Bool) -> String? {
        document?.selectedText(in: selectedRange, includingTimes: includingTimes)
    }
    @discardableResult func copySelection(includingTimes: Bool, to pasteboard: NSPasteboard) -> Bool {
        guard let value = selectedText(includingTimes: includingTimes) else { return false }
        return write(value, to: pasteboard)
    }
    @discardableResult func copyAll(to pasteboard: NSPasteboard) -> Bool {
        guard let document, !document.text.isEmpty else { return false }
        return write(document.text, to: pasteboard)
    }
    private func write(_ value: String, to pasteboard: NSPasteboard) -> Bool {
        pasteboard.clearContents()
        let success = pasteboard.setString(value, forType: .string)
        status = success ? "복사했습니다." : "클립보드에 복사하지 못했습니다."
        return success
    }
}

@MainActor final class TranscriptCopyTextView: NSTextView {
    weak var copySession: TranscriptCopySession?
    var documentID: UUID?
    override func copy(_ sender: Any?) { copySession?.copySelection(includingTimes: false, to: .general) }
    @objc func copyWithTimes(_ sender: Any?) { copySession?.copySelection(includingTimes: true, to: .general) }
    @objc func copyWholeTranscript(_ sender: Any?) { copySession?.copyAll(to: .general) }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (title, action, enabled) in [
            ("선택 내용 복사", #selector(copy(_:)), copySession?.hasSelection == true),
            ("시간 포함 복사", #selector(copyWithTimes(_:)), copySession?.selectedText(includingTimes: true) != nil),
            ("전체 본문 복사", #selector(copyWholeTranscript(_:)), copySession?.document?.text.isEmpty == false)
        ] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = enabled
            menu.addItem(item)
        }
        return menu
    }
}

@MainActor struct TranscriptCopyTextArea: NSViewRepresentable {
    @ObservedObject var session: TranscriptCopySession
    func makeCoordinator() -> Coordinator { Coordinator(session: session) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        let text = TranscriptCopyTextView(frame: .zero)
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.allowsUndo = false
        text.drawsBackground = false
        text.font = .systemFont(ofSize: 14)
        text.textColor = .labelColor
        text.textContainerInset = NSSize(width: 12, height: 12)
        text.minSize = .zero
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        text.setAccessibilityLabel("부분 복사용 전사 본문")
        text.setAccessibilityIdentifier("transcript-copy-text")
        scroll.documentView = text
        applyDocument(to: text, coordinator: context.coordinator)
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? TranscriptCopyTextView else { return }
        applyDocument(to: text, coordinator: context.coordinator)
    }
    private func applyDocument(to text: TranscriptCopyTextView, coordinator: Coordinator) {
        text.copySession = session
        guard text.documentID != session.document?.id else { return }
        text.delegate = nil
        text.string = session.document?.text ?? ""
        text.documentID = session.document?.id
        text.setSelectedRange(NSRange(location: 0, length: 0))
        text.delegate = coordinator
    }
    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        let session: TranscriptCopySession
        init(session: TranscriptCopySession) { self.session = session }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard let text = notification.object as? TranscriptCopyTextView,
                  session.selectedRange != text.selectedRange() else { return }
            session.selectedRange = text.selectedRange()
        }
    }
}

@MainActor struct TranscriptCopyPane: View {
    @ObservedObject var session: TranscriptCopySession
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("복사할 내용을 드래그해 선택하세요. 여러 문장에 걸쳐 선택할 수 있습니다.")
                .font(.caption).foregroundStyle(.secondary)
            TranscriptCopyTextArea(session: session)
                .frame(height: 300)
                .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.25)))
            HStack {
                Button("선택 복사") { session.copySelection(includingTimes: false, to: .general) }.disabled(!session.hasSelection)
                Button("시간 포함 복사") { session.copySelection(includingTimes: true, to: .general) }
                    .disabled(session.selectedText(includingTimes: true) == nil)
                Button("전체 본문 복사") { session.copyAll(to: .general) }.disabled(session.document?.text.isEmpty != false)
                if let status = session.status { Text(status).font(.caption).foregroundStyle(.secondary) }
            }
            Text("선택이 바뀌지 않도록 복사 화면만 고정했습니다. 녹음 중이라면 녹음·전사는 계속됩니다. ‘복사 닫기’를 누르면 전사로 돌아갑니다.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

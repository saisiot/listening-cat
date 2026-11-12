import AppKit
import SwiftUI
import XCTest
import RecorderCore
import RecorderCapture
@testable import RecorderApp

@MainActor private final class CopyFixture: ObservableObject {
    @Published var segments: [TranscriptSegment]
    init(segments: [TranscriptSegment]) { self.segments = segments }
}
@MainActor private struct CopyHostingView: View {
    @ObservedObject var fixture: CopyFixture
    let session: TranscriptCopySession
    let playback: RecordingPlaybackController
    var body: some View {
        TranscriptPanel(segments: fixture.segments, playback: playback, canUsePlayback: false, copySession: session)
            .padding(12)
    }
}

final class TranscriptCopyTests: XCTestCase {
    private func segment(_ text: String, at: Int64 = 0, sessionID: UUID = UUID(), state: TranscriptState = .partial) -> TranscriptSegment {
        TranscriptSegment(id: UUID(), sessionID: sessionID, sourceRunID: UUID(), revision: 1,
                          orderKey: at, startMS: at, endMS: at + 1_000, text: text, state: state)
    }

    func testUnicodeSelectionAcrossSentencesCopiesExactlyTheSelectedBody() throws {
        let document = TranscriptCopyDocument(segments: [segment("안녕 👨‍👩‍👧‍👦 가족입니다."), segment("다음 문장 café입니다.", at: 1_000)], absoluteTimeLabel: { _ in nil })
        let selected = "👨‍👩‍👧‍👦 가족입니다.\n\n다음 문장 café"
        let range = (document.text as NSString).range(of: selected)
        XCTAssertEqual(document.selectedText(in: range, includingTimes: false), selected)
        let timed = try XCTUnwrap(document.selectedText(in: range, includingTimes: true))
        XCTAssertTrue(timed.contains("[구간 시작 00:00:00 · 절대 시각 미확인]\n👨‍👩‍👧‍👦 가족입니다."))
        XCTAssertTrue(timed.contains("[구간 시작 00:00:01 · 절대 시각 미확인]\n다음 문장 café"))
        XCTAssertFalse(timed.contains("안녕"))
        XCTAssertFalse(timed.hasSuffix("입니다."), "Timed copying must not expand a partial selection to the entire sentence")
    }

    func testCopyTimeLabelsAreFrozenAndNotInventedForUnknownDates() throws {
        var label = "2026-10-29 23:59:59 +09:00"
        let document = TranscriptCopyDocument(segments: [segment("첫째", at: 1_000), segment("둘째", at: 2_000)], absoluteTimeLabel: { ms in ms == 1_000 ? label : nil })
        label = "changed-after-selection"
        let value = try XCTUnwrap(document.selectedText(in: NSRange(location: 0, length: (document.text as NSString).length), includingTimes: true))
        XCTAssertTrue(value.contains("2026-10-29 23:59:59 +09:00"))
        XCTAssertTrue(value.contains("절대 시각 미확인"))
        XCTAssertFalse(value.contains("changed-after-selection"))
    }

    func testInvalidRangesAndRetractedTextCannotLeakIntoCopiedOutput() {
        let document = TranscriptCopyDocument(segments: [segment("😃 한글"), segment("철회된 내용", state: .retracted)], absoluteTimeLabel: { _ in nil })
        XCTAssertFalse(document.text.contains("철회"))
        for range in [NSRange(location: NSNotFound, length: 1), NSRange(location: Int.max, length: Int.max),
                      NSRange(location: 0, length: 0), NSRange(location: 0, length: Int.max), NSRange(location: 1, length: 1)] {
            XCTAssertNil(document.selectedText(in: range, includingTimes: false))
            XCTAssertNil(document.selectedText(in: range, includingTimes: true))
        }
    }

    func testTimeIncludedCopyProjectsElapsedButKeepsOriginalDateAndRawPosition() throws {
        var excludedWait: Int64 = 86_400_000
        let raw: Int64 = 86_402_000
        var absoluteRequest: Int64?
        let document = TranscriptCopyDocument(segments: [segment("다음 날 녹음", at: raw)],
            absoluteTimeLabel: { absoluteRequest = $0; return "2026-10-30 10:00:02 +09:00" },
            elapsedPosition: { $0 - excludedWait })
        excludedWait = 0
        XCTAssertEqual(absoluteRequest, raw, "Absolute time lookup uses the original coordinate")
        XCTAssertEqual(document.entries.first?.startMS, raw)
        XCTAssertEqual(document.entries.first?.displayStartMS, 2_000)
        let text = try XCTUnwrap(document.selectedText(in: NSRange(location: 0, length: (document.text as NSString).length), includingTimes: true))
        XCTAssertEqual(text, "[구간 시작 00:00:02 · 2026-10-30 10:00:02 +09:00]\n다음 날 녹음")
    }

    @MainActor func testNoSelectionPreservesDedicatedClipboardAndCopyAllHasNoMetadata() throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("recorder-test-\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("keep until explicit valid copy", forType: .string)
        let session = TranscriptCopySession()
        session.begin(segments: [segment("첫째"), segment("둘째", at: 1_000)], absoluteTimeLabel: { _ in "2026-10-29 10:00:00 +09:00" })
        XCTAssertFalse(session.copySelection(includingTimes: false, to: pasteboard))
        XCTAssertEqual(pasteboard.string(forType: .string), "keep until explicit valid copy")
        XCTAssertTrue(session.copyAll(to: pasteboard))
        XCTAssertEqual(pasteboard.string(forType: .string), "첫째\n\n둘째")
        session.selectedRange = NSRange(location: 0, length: 1)
        XCTAssertTrue(session.copySelection(includingTimes: true, to: pasteboard))
        XCTAssertTrue(try XCTUnwrap(pasteboard.string(forType: .string)).hasSuffix("\n첫"))
        session.end()
        XCTAssertNil(session.document)
        XCTAssertFalse(session.hasSelection)
    }

    @MainActor func testContextMenuOnlyEnablesSelectedCopyForValidSelection() throws {
        let session = TranscriptCopySession()
        session.begin(segments: [segment("메뉴 확인")], absoluteTimeLabel: { _ in nil })
        let text = TranscriptCopyTextView(frame: .zero)
        text.copySession = session
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let emptyMenu = try XCTUnwrap(text.menu(for: event))
        XCTAssertFalse(emptyMenu.items[0].isEnabled)
        XCTAssertFalse(emptyMenu.items[1].isEnabled)
        XCTAssertTrue(emptyMenu.items[2].isEnabled)
        session.selectedRange = NSRange(location: 0, length: 2)
        let selectedMenu = try XCTUnwrap(text.menu(for: event))
        XCTAssertTrue(selectedMenu.items[0].isEnabled)
        XCTAssertTrue(selectedMenu.items[1].isEnabled)
    }

    @MainActor func testNativeTextSelectionSurvivesRecognitionRevisionAndReturnsToLiveView() async throws {
        _ = NSApplication.shared
        let id = UUID()
        let first = segment("앞부분 한글 😃 뒷부분", sessionID: id)
        let second = segment("두 번째 발화", at: 1_000, sessionID: id)
        let fixture = CopyFixture(segments: [first, second])
        let session = TranscriptCopySession()
        session.begin(segments: fixture.segments, absoluteTimeLabel: { _ in nil })
        let playback = RecordingPlaybackController()
        let host = NSHostingView(rootView: CopyHostingView(fixture: fixture, session: session, playback: playback))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 470),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        await settle(host)
        let text = try XCTUnwrap(findText(in: host))
        XCTAssertFalse(text.isEditable)
        XCTAssertTrue(text.isSelectable)
        XCTAssertGreaterThan(text.frame.width, 200)
        let container = try XCTUnwrap(text.textContainer)
        text.layoutManager?.ensureLayout(for: container)
        XCTAssertGreaterThan(text.layoutManager?.usedRect(for: container).height ?? 0, 0)
        let selection = (text.string as NSString).range(of: "한글 😃 뒷부분\n\n두 번째")
        text.setSelectedRange(selection)
        await settle(host)
        XCTAssertEqual(session.selectedText(includingTimes: false), "한글 😃 뒷부분\n\n두 번째")
        let original = text.string
        fixture.segments = [segment("인식 엔진이 고친 새로운 내용", sessionID: id), second, segment("추가 발화", at: 2_000, sessionID: id)]
        await settle(host)
        XCTAssertEqual(text.string, original)
        XCTAssertEqual(text.selectedRange(), selection)
        XCTAssertTrue(session.hasSelection)
        XCTAssertFalse(playback.isPlaying)
        session.end()
        await settle(host)
        XCTAssertNil(findText(in: host), "Latest must remove the frozen copy view")
        XCTAssertEqual(fixture.segments.count, 3)
        session.begin(segments: fixture.segments, absoluteTimeLabel: { _ in nil })
        await settle(host)
        let refreshed = try XCTUnwrap(findText(in: host))
        XCTAssertTrue(refreshed.string.contains("인식 엔진이 고친 새로운 내용"))
        XCTAssertEqual(refreshed.selectedRange().length, 0)
    }

    @MainActor func testBeginningDifferentSessionResetsFrozenDocumentAndSelection() {
        let session = TranscriptCopySession()
        session.begin(segments: [segment("기록 A")], absoluteTimeLabel: { _ in nil })
        session.selectedRange = NSRange(location: 0, length: 2)
        session.begin(segments: [segment("기록 B")], absoluteTimeLabel: { _ in nil })
        XCTAssertEqual(session.document?.text, "기록 B")
        XCTAssertFalse(session.hasSelection)
    }

    @MainActor private func settle(_ host: NSView) async {
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
    @MainActor private func findText(in view: NSView) -> TranscriptCopyTextView? {
        if let text = view as? TranscriptCopyTextView { return text }
        return view.subviews.lazy.compactMap { self.findText(in: $0) }.first
    }
}

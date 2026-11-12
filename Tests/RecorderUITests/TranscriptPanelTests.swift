import AppKit
import SwiftUI
import XCTest
import RecorderCore
import RecorderCapture
@testable import RecorderApp

@MainActor private final class PanelFixture: ObservableObject {
    @Published var segments: [TranscriptSegment] = []
    let sessionID = UUID()
    let runID = UUID()
    func segment(index: Int, revision: Int = 1, text: String? = nil) -> TranscriptSegment {
        TranscriptSegment(id: UUID(), sessionID: sessionID, sourceRunID: runID,
            revision: revision, orderKey: Int64(index), startMS: Int64(index * 1_000),
            endMS: Int64((index + 1) * 1_000), text: text ?? "합성 전사 문장 \(index)입니다.", state: .partial)
    }
}

@MainActor private struct HostedTranscriptPanel: View {
    @ObservedObject var fixture: PanelFixture
    let playback: RecordingPlaybackController
    let follow: TranscriptFollowState
    var body: some View {
        TranscriptPanel(segments: fixture.segments, playback: playback, canUsePlayback: false, follow: follow)
            .padding(16)
    }
}

final class TranscriptPanelTests: XCTestCase {
    @MainActor func testFollowingDoesNotMistakeLayoutOrProgrammaticMovementForUserScroll() {
        let follow = TranscriptFollowState()
        follow.scrollChanged(to: .animating, atBottom: false)
        follow.scrollChanged(to: .idle, atBottom: false)
        XCTAssertTrue(follow.followsLatest)
        follow.scrollChanged(to: .interacting, atBottom: true)
        XCTAssertFalse(follow.followsLatest)
        follow.scrollChanged(to: .decelerating, atBottom: false)
        follow.scrollChanged(to: .idle, atBottom: false)
        XCTAssertFalse(follow.followsLatest)
        follow.scrollChanged(to: .interacting, atBottom: false)
        follow.scrollChanged(to: .idle, atBottom: true)
        XCTAssertTrue(follow.followsLatest)
    }

    @MainActor func testActualScrollFollowsNewRowsAndPartialGrowthButKeepsReadingPosition() async throws {
        _ = NSApplication.shared
        let fixture = PanelFixture()
        let follow = TranscriptFollowState()
        let playback = RecordingPlaybackController()
        let host = NSHostingView(rootView: HostedTranscriptPanel(fixture: fixture, playback: playback, follow: follow))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        fixture.segments = (0..<30).map { fixture.segment(index: $0) }
        await settle(host)
        let scroll = try XCTUnwrap(findScroll(in: host))
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0)
        XCTAssertTrue(atBottom(scroll), "New rows must scroll the actual transcript viewport to the bottom")
        let oldPosition = scroll.contentView.bounds.minY
        let last = try XCTUnwrap(fixture.segments.last)
        fixture.segments[29] = TranscriptSegment(id: last.id, sessionID: last.sessionID,
            sourceRunID: last.sourceRunID, revision: 2, orderKey: last.orderKey,
            startMS: last.startMS, endMS: last.endMS,
            text: String(repeating: "같은 임시 문장의 뒤쪽이 계속 길어집니다. ", count: 40), state: .partial)
        await settle(host)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, oldPosition)
        XCTAssertTrue(atBottom(scroll), "A growing partial must follow even without a new segment ID")

        follow.scrollChanged(to: .interacting, atBottom: false)
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        follow.scrollChanged(to: .idle, atBottom: false)
        await settle(host)
        let readingPosition = scroll.contentView.bounds.minY
        fixture.segments.append(fixture.segment(index: 30))
        await settle(host)
        XCTAssertEqual(scroll.contentView.bounds.minY, readingPosition, accuracy: 2)
        follow.followsLatest = true
        await settle(host)
        XCTAssertTrue(atBottom(scroll), "Latest button must restore following")
        XCTAssertFalse(playback.isPlaying)
        XCTAssertEqual(fixture.segments.count, 31, "Presentation must not discard the saved transcript")
    }

    @MainActor private func settle(_ host: NSView) async {
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            try? await Task.sleep(for: .milliseconds(25))
        }
    }
    @MainActor private func findScroll(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap { self.findScroll(in: $0) }.first
    }
    @MainActor private func atBottom(_ scroll: NSScrollView) -> Bool {
        guard let document = scroll.documentView else { return false }
        return scroll.contentView.bounds.maxY >= document.bounds.maxY - 24
    }
}

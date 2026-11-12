import AppKit
import SwiftUI
import XCTest
import RecorderCore
import RecorderCapture
@testable import RecorderApp

@MainActor private final class LayoutCounter {
    var positions: Set<Int64> = []
    func position(_ value: Int64) -> Int64 { positions.insert(value); return value }
}

final class LongTranscriptLayoutTests: XCTestCase {
    @MainActor func testLongSavedRecordingDoesNotLayOutEveryTranscriptRow() async throws {
        try await assertBoundedLayout(live: false)
    }

    @MainActor func testLongLiveRecordingFollowsBottomWithoutLayingOutEveryRow() async throws {
        try await assertBoundedLayout(live: true)
    }

    @MainActor private func assertBoundedLayout(live: Bool) async throws {
        _ = NSApplication.shared
        let sessionID = UUID(), runID = UUID()
        // Two hours at one sentence per three seconds, with no microphone or data-store access.
        var segments: [TranscriptSegment] = []
        for index in 0..<2_400 {
            let start = Int64(index) * 3_000
            let segment = TranscriptSegment(id: UUID(), sessionID: sessionID, sourceRunID: runID,
                revision: 1, orderKey: Int64(index), startMS: start,
                endMS: start + 3_000, text: "긴 녹음의 합성 문장 \(index)입니다.", state: .final)
            segments.append(segment)
        }
        let counter = LayoutCounter()
        let playback = RecordingPlaybackController()
        let host = NSHostingView(rootView: TranscriptPanel(segments: segments, playback: playback,
            canUsePlayback: false, isLiveTranscript: live,
            elapsedPosition: { counter.position($0) }, revision: 1).padding(16))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        print("Long transcript layout: live=\(live), measured rows=\(counter.positions.count)/\(segments.count)")
        if live {
            XCTAssertTrue(counter.positions.contains(7_197_000), "Live following must render the final sentence")
        }
        XCTAssertFalse(counter.positions.isEmpty, "The hosted transcript must actually render")
        XCTAssertLessThan(counter.positions.count, 240, "Layout must be limited to the viewport, not all 2,400 sentences")
        XCTAssertEqual(segments.count, 2_400, "Virtualization must retain the full transcript for review and copying")
        XCTAssertFalse(playback.isPlaying)
    }
}

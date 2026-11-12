import Foundation
import XCTest
import RecorderCore
@testable import RecorderCapture

final class ElapsedControllerTests: XCTestCase {
    private var root: URL!
    private let dayMS: Int64 = 86_400_000

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("elapsed-controller-\(UUID())")
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    @MainActor private func model(_ store: RecorderStore, sessionID: UUID, rawMS: Int64) throws -> CaptureSessionController {
        #if RECORDER_UI_TESTING
        let result = CaptureSessionController(root: root)
        try result.useSyntheticStore(store, sessionID: sessionID, elapsedMS: rawMS)
        return result
        #else
        throw XCTSkip("Synthetic controller fixture requires RECORDER_UI_TESTING")
        #endif
    }

    @discardableResult private func audio(_ store: RecorderStore, sessionID: UUID,
                                          startMS: Int64, durationMS: Int64, date: Date) throws -> AudioChunk {
        let run = UUID()
        try store.recordCaptureRun(sessionID: sessionID, runID: run, deviceID: "synthetic",
            sampleRate: 16_000, offsetMS: startMS, wallClockStart: date)
        return try store.appendAudio(sessionID: sessionID, captureRunID: run, sampleStart: 0,
            sessionStartMS: startMS, samples: [Int16](repeating: 0, count: Int(durationMS * 16)), recordedAt: date)
    }

    /// Two seconds of audio, one day intentionally paused, then one second of audio.
    private func continuedRecord(_ store: RecorderStore, endedThenResumed: Bool = false) throws -> Session {
        let session = try store.createSession(title: "Synthetic next-day continuation")
        let date = Date(timeIntervalSince1970: 1_800_000_000.125)
        try audio(store, sessionID: session.id, startMS: 0, durationMS: 2_000, date: date)
        try store.transition(session.id, to: endedThenResumed ? .ended : .paused, atMS: 2_000)
        let restart = dayMS + 2_000
        if endedThenResumed { try store.reopenSession(session.id, atMS: restart) }
        else { try store.transition(session.id, to: .recording, atMS: restart) }
        try audio(store, sessionID: session.id, startMS: restart, durationMS: 1_000,
            date: date.addingTimeInterval(Double(restart) / 1_000))
        _ = try store.addBookmark(sessionID: session.id, positionMS: restart + 500, label: "Second run")
        try store.transition(session.id, to: .ended, atMS: restart + 1_000)
        return try store.session(session.id)
    }

    @MainActor func testPausedClockAndFinishingAfterDayOfWaitingStayAtTwoRecordedSeconds() async throws {
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "Synthetic paused clock")
        try audio(store, sessionID: session.id, startMS: 0, durationMS: 2_000,
            date: Date(timeIntervalSince1970: 1_800_000_000))
        try store.transition(session.id, to: .paused, atMS: 2_000)
        let controller = try model(store, sessionID: session.id, rawMS: dayMS + 2_000)
        defer { controller.playback.clear() }
        XCTAssertEqual(controller.captureState, .paused)
        XCTAssertEqual(controller.elapsedMS, dayMS + 2_000)
        XCTAssertEqual(controller.displayedElapsedMS, 2_000)
        XCTAssertEqual(controller.displayedPositionMS(controller.elapsedMS), 2_000)
        await controller.finish()
        XCTAssertEqual(controller.captureState, .ended)
        XCTAssertEqual(controller.displayedElapsedMS, 2_000)
        XCTAssertEqual(controller.durableMS, 2_000)
        XCTAssertGreaterThanOrEqual(controller.elapsedMS, dayMS + 2_000)
        XCTAssertEqual(controller.selectedSnapshot?.gaps.first?.startMS, 2_000)
        XCTAssertNotNil(controller.selectedSnapshot?.gaps.first?.endMS)
        XCTAssertFalse(controller.playback.isPlaying)
        XCTAssertNil(controller.errorMessage)
    }

    @MainActor func testLiveResumedClockExtendsCachedProjectionAndBookmarkKeepsRawPosition() async throws {
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "Synthetic live resumed clock")
        try audio(store, sessionID: session.id, startMS: 0, durationMS: 2_000,
            date: Date(timeIntervalSince1970: 1_800_000_000))
        try store.transition(session.id, to: .paused, atMS: 2_000)
        let restart = dayMS + 2_000
        try store.transition(session.id, to: .recording, atMS: restart)
        let controller = try model(store, sessionID: session.id, rawMS: restart + 500)
        defer { controller.playback.clear() }
        XCTAssertEqual(controller.elapsedTimeline?.durationMS, 2_000)
        XCTAssertEqual(controller.displayedElapsedMS, 2_500)
        XCTAssertEqual(controller.displayedPositionMS(restart + 1_500), 3_500)
        XCTAssertEqual(controller.sessionPositionMS(3_500), restart + 1_500)
        await controller.addBookmark(label: "Live original position")
        let bookmark = try XCTUnwrap(controller.bookmarks.first)
        XCTAssertGreaterThanOrEqual(bookmark.positionMS, restart + 500)
        XCTAssertLessThan(bookmark.positionMS, restart + 5_500)
        XCTAssertEqual(controller.displayedPositionMS(bookmark.positionMS), bookmark.positionMS - dayMS)
        XCTAssertEqual(controller.captureState, .recording)
        XCTAssertEqual(try store.snapshot(session.id).recordedDurationMS, 2_000)
        XCTAssertFalse(controller.playback.isPlaying)
        try store.transition(session.id, to: .ended, atMS: bookmark.positionMS)
    }

    @MainActor func testEndedThenResumedRecordDisplaysThreeSecondsAndSeeksOriginalAudioCoordinates() throws {
        let store = try RecorderStore(root: root)
        let session = try continuedRecord(store, endedThenResumed: true)
        let snapshot = try store.snapshot(session.id)
        let controller = try model(store, sessionID: session.id, rawMS: dayMS + 3_000)
        defer { controller.playback.clear() }
        XCTAssertEqual(controller.displayedElapsedMS, 3_000)
        XCTAssertEqual(controller.playback.durationMS, dayMS + 3_000)
        XCTAssertEqual(controller.displayedPositionMS(controller.playback.durationMS), 3_000)
        XCTAssertEqual(controller.sessionPositionMS(2_000), dayMS + 2_000)
        controller.playback.seek(toMS: controller.sessionPositionMS(2_500))
        XCTAssertEqual(controller.playback.positionMS, dayMS + 2_500)
        XCTAssertEqual(controller.displayedPositionMS(controller.playback.positionMS), 2_500)
        XCTAssertEqual(controller.bookmarks.first?.positionMS, dayMS + 2_500)
        XCTAssertTrue(snapshot.gaps.contains { $0.reason == "user_resume_after_end" })
        XCTAssertEqual(controller.selectedSnapshot?.audio, snapshot.audio)
        XCTAssertEqual(controller.selectedSnapshot?.timeContext, snapshot.timeContext)
        XCTAssertFalse(controller.playback.isPlaying)
    }

    @MainActor func testMergeAndRemergeKeepRepeatedOriginalsAndTranslateEachPlaybackOccurrence() async throws {
        let store = try RecorderStore(root: root)
        let first = try continuedRecord(store)
        let firstBefore = try store.snapshot(first.id)
        let second = try store.createSession(title: "Synthetic other original")
        try audio(store, sessionID: second.id, startMS: 0, durationMS: 1_000,
            date: Date(timeIntervalSince1970: 1_700_000_000))
        try store.transition(second.id, to: .ended, atMS: 1_000)
        let secondBefore = try store.snapshot(second.id)
        let controller = try model(store, sessionID: first.id, rawMS: dayMS + 3_000)
        defer { controller.playback.clear() }
        await controller.mergeRecords([first.id, second.id], title: "Synthetic combined")
        let mergedID = try XCTUnwrap(controller.selectedSessionID)
        XCTAssertNotEqual(mergedID, first.id)
        XCTAssertEqual(controller.displayedElapsedMS, 4_000)
        XCTAssertEqual(controller.playback.durationMS, dayMS + 4_000)
        XCTAssertEqual(controller.sessionPositionMS(3_000), dayMS + 3_000)
        await controller.mergeRecords([mergedID, first.id], title: "Synthetic repeated source")
        XCTAssertNotEqual(controller.selectedSessionID, mergedID)
        XCTAssertEqual(controller.displayedElapsedMS, 7_000)
        XCTAssertEqual(controller.playback.durationMS, 2 * dayMS + 7_000)
        XCTAssertEqual(controller.sessionPositionMS(4_500), dayMS + 4_500)
        XCTAssertEqual(controller.sessionPositionMS(6_000), 2 * dayMS + 6_000)
        controller.playback.seek(toMS: controller.sessionPositionMS(6_500))
        XCTAssertEqual(controller.playback.positionMS, 2 * dayMS + 6_500)
        XCTAssertEqual(controller.displayedPositionMS(controller.playback.positionMS), 6_500)
        let combinedAudio = try XCTUnwrap(controller.selectedSnapshot?.audio)
        XCTAssertEqual(combinedAudio.count, 5)
        XCTAssertEqual(combinedAudio[0].source, combinedAudio[3].source)
        XCTAssertEqual(combinedAudio[1].source, combinedAudio[4].source)
        XCTAssertEqual(try store.snapshot(first.id).audio, firstBefore.audio)
        XCTAssertEqual(try store.snapshot(second.id).audio, secondBefore.audio)
        XCTAssertFalse(controller.playback.isPlaying)
        XCTAssertNil(controller.errorMessage)
    }

    @MainActor func testMissingAudioIntervalRemainsVisibleAndSeekStillUsesRawCoordinates() throws {
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "Synthetic missing audio")
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        try audio(store, sessionID: session.id, startMS: 0, durationMS: 1_000, date: date)
        try audio(store, sessionID: session.id, startMS: 4_000, durationMS: 1_000,
            date: date.addingTimeInterval(4))
        try store.transition(session.id, to: .ended, atMS: 5_000)
        let controller = try model(store, sessionID: session.id, rawMS: 5_000)
        defer { controller.playback.clear() }
        XCTAssertEqual(controller.durableMS, 2_000)
        XCTAssertEqual(controller.displayedElapsedMS, 5_000)
        XCTAssertEqual(controller.sessionPositionMS(2_000), 2_000)
        controller.playback.seek(toMS: controller.sessionPositionMS(2_000))
        XCTAssertEqual(controller.playback.positionMS, 4_000)
        XCTAssertEqual(controller.displayedPositionMS(controller.playback.positionMS), 4_000)
        XCTAssertTrue(controller.playback.skipNotice?.contains("음원이 없는 구간") == true)
        XCTAssertFalse(controller.playback.isPlaying)
    }
}

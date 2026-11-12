import Foundation
import XCTest
import RecorderCore
@testable import RecorderCapture

final class BookmarkControllerTests: XCTestCase {
    @MainActor func testBookmarksAtPlaybackPositionPersistWithoutChangingMediaAndExport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bookmark-controller-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try fixture(root: root)
        let model = CaptureSessionController(root: root)
        await model.initialize()
        XCTAssertFalse(model.canMarkBookmark)
        await model.selectSession(session)
        XCTAssertTrue(model.canMarkBookmark)
        let originalSegments = model.segments
        let originalAudio = model.selectedSnapshot?.audio
        model.playback.seek(toMS: 500)
        await model.addBookmark(label: "검토할 숫자")
        XCTAssertEqual(model.bookmarks.count, 1)
        let mark = try XCTUnwrap(model.bookmarks.first)
        XCTAssertEqual(mark.positionMS, 500)
        XCTAssertEqual(mark.label, "검토할 숫자")
        XCTAssertEqual(model.selectedSnapshot?.bookmarks.count, 1)
        XCTAssertEqual(model.segments, originalSegments)
        XCTAssertEqual(model.selectedSnapshot?.audio, originalAudio)
        XCTAssertFalse(model.playback.isPlaying)
        XCTAssertEqual(model.playback.positionMS, 500)
        XCTAssertEqual(model.captureState, .ended)
        XCTAssertFalse(model.bookmarkBusy)
        let pointer = root.appendingPathComponent("read/\(session.id.uuidString)/current.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: pointer.path))
        await model.addBookmark(label: "범위 밖", atMS: 9_999)
        XCTAssertEqual(model.bookmarks.count, 1)
        XCTAssertTrue(model.bookmarkMessage?.contains("실패") == true)
        await model.removeBookmark(mark.id)
        XCTAssertEqual(model.bookmarkMessage, "중요 지점을 제거했습니다.")
        XCTAssertTrue(model.bookmarks.isEmpty)
        XCTAssertEqual(model.playback.positionMS, 500)
        model.prepareNewRecording()
        XCTAssertTrue(model.bookmarks.isEmpty)
        XCTAssertNil(model.timeContext)
        XCTAssertNil(model.bookmarkMessage)
        XCTAssertFalse(model.canMarkBookmark)
        await model.shutdown()
    }

    @MainActor func testExportFailureDoesNotLoseSavedBookmark() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bookmark-export-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try fixture(root: root)
        let model = CaptureSessionController(root: root)
        await model.initialize()
        await model.selectSession(session)
        try Data("blocked".utf8).write(to: root.appendingPathComponent("read"))
        await model.addBookmark(atMS: 500)
        XCTAssertEqual(model.bookmarks.count, 1)
        XCTAssertTrue(model.bookmarkMessage?.contains("저장됐지만") == true)
        XCTAssertFalse(model.bookmarkBusy)
        XCTAssertEqual(model.captureState, .ended)
        await model.shutdown()
    }

    @MainActor func testLiveQuickBookmarkKeepsCaptureRunningAndPersistsBeyondDurableTail() async throws {
        #if RECORDER_UI_TESTING
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("live-bookmark-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "합성 진행 중 녹음")
        let run = UUID()
        try store.recordCaptureRun(sessionID: session.id, runID: run, deviceID: "synthetic", sampleRate: 16_000,
            offsetMS: 0, wallClockStart: Date(timeIntervalSince1970: 1_700_000_000))
        _ = try store.appendAudio(sessionID: session.id, captureRunID: run, sampleStart: 0,
            sessionStartMS: 0, samples: [Int16](repeating: 0, count: 16_000))
        let model = CaptureSessionController(root: root)
        try model.useSyntheticStore(store, sessionID: session.id, elapsedMS: 4_000)
        XCTAssertTrue(model.canMarkBookmark)
        await model.addBookmark()
        let mark = try XCTUnwrap(model.bookmarks.first)
        XCTAssertGreaterThanOrEqual(mark.positionMS, 4_000)
        XCTAssertEqual(mark.label, "중요 지점")
        XCTAssertEqual(model.captureState, .recording)
        XCTAssertFalse(model.busy)
        XCTAssertFalse(model.bookmarkBusy)
        XCTAssertEqual(try store.bookmarks(sessionID: session.id).map(\.id), [mark.id])
        XCTAssertEqual(try store.snapshot(session.id).recordedDurationMS, 1_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("read").path),
                       "A live marker must not force a full export while audio is arriving")
        try store.transition(session.id, to: .ended, atMS: 4_100)
        #else
        throw XCTSkip("Synthetic store fixture requires RECORDER_UI_TESTING")
        #endif
    }

    private func fixture(root: URL) throws -> Session {
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "합성 중요지점")
        _ = try store.appendAudio(sessionID: session.id, captureRunID: UUID(), sampleStart: 0,
            sessionStartMS: 0, samples: [Int16](repeating: 0, count: 16_000))
        _ = try store.applyTranscript(TranscriptSegment(id: UUID(), sessionID: session.id, sourceRunID: UUID(),
            revision: 1, orderKey: 0, startMS: 0, endMS: 1_000, text: "합성 전사", state: .final))
        try store.transition(session.id, to: .ended, atMS: 1_000)
        return try store.session(session.id)
    }
}

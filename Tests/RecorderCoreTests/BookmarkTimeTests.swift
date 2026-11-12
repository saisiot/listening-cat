import XCTest
@testable import RecorderCore

final class BookmarkTimeTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws { root = FileManager.default.temporaryDirectory.appendingPathComponent("bookmark-time-\(UUID())") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }
    private func stamp(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
    @discardableResult private func audio(_ store: RecorderStore, _ session: Session, run: UUID, offset: Int64 = 0) throws -> AudioChunk {
        try store.appendAudio(sessionID: session.id, captureRunID: run, sampleStart: 0, sessionStartMS: offset,
                              samples: [Int16](repeating: 0, count: 32_000))
    }

    func testBookmarkRestartRemovalHistoryAndTrashRestorePreserveOriginals() throws {
        var store: RecorderStore? = try RecorderStore(root: root)
        let session = try store!.createSession(title: "합성 중요 지점")
        let chunk = try audio(store!, session, run: UUID())
        let mark = try store!.addBookmark(sessionID: session.id, positionMS: 1_250, label: "  중요한 부분  ")
        XCTAssertEqual(mark.label, "중요한 부분")
        try store!.transition(session.id, to: .ended, atMS: 2_000)
        let before = try Data(contentsOf: root.appendingPathComponent(chunk.relativePath))
        store = nil
        store = try RecorderStore(root: root)
        XCTAssertEqual(try store!.bookmarks(sessionID: session.id).map(\.id), [mark.id])
        try store!.trashSessions([session.id])
        XCTAssertThrowsError(try store!.addBookmark(sessionID: session.id, positionMS: 0))
        XCTAssertThrowsError(try store!.removeBookmark(sessionID: session.id, bookmarkID: mark.id))
        try store!.restoreSessions([session.id])
        XCTAssertEqual(try store!.bookmarks(sessionID: session.id).map(\.id), [mark.id])
        try store!.removeBookmark(sessionID: session.id, bookmarkID: mark.id)
        let removed = try store!.snapshot(session.id)
        XCTAssertTrue(removed.bookmarks.isEmpty)
        XCTAssertEqual(removed.events.filter { $0.kind.hasPrefix("bookmark.") }.map(\.kind), ["bookmark.added", "bookmark.removed"])
        try store!.removeBookmark(sessionID: session.id, bookmarkID: mark.id)
        XCTAssertEqual(try store!.snapshot(session.id).cursor, removed.cursor)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(chunk.relativePath)), before)
    }

    func testLiveTailUsesExplicitClickClockAndStoppedBoundsAreEnforced() throws {
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "합성 녹음 꼬리")
        XCTAssertThrowsError(try store.addBookmark(sessionID: session.id, positionMS: 500))
        XCTAssertThrowsError(try store.addBookmark(sessionID: session.id, positionMS: 501, observedElapsedMS: 500))
        XCTAssertThrowsError(try store.addBookmark(sessionID: session.id, positionMS: -1, observedElapsedMS: 500))
        XCTAssertThrowsError(try store.addBookmark(sessionID: session.id, positionMS: 0, label: " \n "))
        XCTAssertThrowsError(try store.addBookmark(sessionID: session.id, positionMS: 0, label: String(repeating: "가", count: 501)))
        let item = try store.addBookmark(sessionID: session.id, positionMS: 500, observedElapsedMS: 500)
        XCTAssertEqual(try store.snapshot(session.id).lastCaptureBoundaryMS, 500)
        try store.transition(session.id, to: .ended, atMS: 500)
        XCTAssertThrowsError(try store.addBookmark(sessionID: session.id, positionMS: 501, observedElapsedMS: 10_000))
        XCTAssertEqual(PlaybackTimeline(snapshot: try store.snapshot(session.id)).durationMS, item.positionMS)
        XCTAssertThrowsError(try store.reopenSession(session.id, atMS: 499))
    }

    func testBookmarkEventAndOutboxRollbackTogetherOnDatabaseFailure() throws {
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "합성 쓰기 실패")
        let original = try store.snapshot(session.id)
        let pending = try store.pendingEventCount()
        let db = try Database(url: root.appendingPathComponent("recorder.sqlite"))
        try db.execute("CREATE TRIGGER fail_bookmark BEFORE INSERT ON outbox BEGIN SELECT RAISE(ABORT, 'synthetic'); END")
        XCTAssertThrowsError(try store.addBookmark(sessionID: session.id, positionMS: 0))
        XCTAssertEqual(try store.snapshot(session.id).cursor, original.cursor)
        XCTAssertEqual(try store.pendingEventCount(), pending)
        XCTAssertTrue(try store.bookmarks(sessionID: session.id).isEmpty)
        try db.execute("DROP TRIGGER fail_bookmark")
        XCTAssertNoThrow(try store.addBookmark(sessionID: session.id, positionMS: 0))
    }

    func testFirstFrameAnchorPrecisionResumeGapAndBackwardWallClock() throws {
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "합성 앵커")
        let firstRun = UUID(), secondRun = UUID()
        let firstDate = stamp("2026-10-29T01:00:00Z").addingTimeInterval(0.125)
        try store.recordCaptureRun(sessionID: session.id, runID: firstRun, deviceID: "fixture", sampleRate: 16_000, offsetMS: 0, wallClockStart: firstDate)
        try audio(store, session, run: firstRun)
        XCTAssertEqual(try XCTUnwrap(store.timeContext(sessionID: session.id).date(atMS: 1_000)).timeIntervalSince1970, firstDate.timeIntervalSince1970 + 1, accuracy: 0.0001)
        try store.transition(session.id, to: .paused, atMS: 2_000)
        XCTAssertNil(try store.timeContext(sessionID: session.id).date(atMS: 3_000))
        try store.transition(session.id, to: .recording, atMS: 5_000)
        let secondDate = firstDate.addingTimeInterval(-3_600)
        try store.recordCaptureRun(sessionID: session.id, runID: secondRun, deviceID: "fixture", sampleRate: 16_000, offsetMS: 5_000, wallClockStart: secondDate)
        try audio(store, session, run: secondRun, offset: 5_000)
        try store.transition(session.id, to: .ended, atMS: 7_000)
        let context = try store.timeContext(sessionID: session.id)
        XCTAssertNil(context.date(atMS: 3_000))
        XCTAssertEqual(context.date(atMS: 6_000), secondDate.addingTimeInterval(1))
        XCTAssertTrue(context.label(atMS: 6_000).hasSuffix("+09:00"))
        XCTAssertEqual(context.label(atMS: 8_000), "절대 시각 미확인")
    }

    func testResumeBeforeFirstFrameAndUnknownClockRunNeverReviveOldAnchor() throws {
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "새 수집 대기")
        let firstRun = UUID()
        try store.recordCaptureRun(sessionID: session.id, runID: firstRun, deviceID: "fixture", sampleRate: 16_000, offsetMS: 0, wallClockStart: stamp("2026-10-29T00:00:00Z"))
        try audio(store, session, run: firstRun)
        try store.transition(session.id, to: .paused, atMS: 2_000)
        try store.transition(session.id, to: .recording, atMS: 5_000)
        XCTAssertNil(try store.timeContext(sessionID: session.id).date(atMS: 5_000))
        let unknownRun = UUID()
        try store.recordCaptureRun(sessionID: session.id, runID: unknownRun, deviceID: "fixture", sampleRate: 16_000, offsetMS: 5_000)
        try audio(store, session, run: unknownRun, offset: 5_000)
        XCTAssertNil(try store.timeContext(sessionID: session.id).date(atMS: 6_000))
        XCTAssertNotNil(try store.timeContext(sessionID: session.id).date(atMS: 1_000))
        try store.transition(session.id, to: .ended, atMS: 7_000)
        try store.reopenSession(session.id, atMS: 10_000)
        XCTAssertNil(try store.timeContext(sessionID: session.id).date(atMS: 10_000))
    }

    func testLegacyAndMergedLegacyNeverInventWallClockFromSessionCreation() throws {
        let store = try RecorderStore(root: root)
        let first = try store.createSession(title: "옛 기록")
        try audio(store, first, run: UUID())
        try store.transition(first.id, to: .ended, atMS: 2_000)
        let second = try store.createSession(title: "다른 옛 기록")
        try audio(store, second, run: UUID())
        try store.transition(second.id, to: .ended, atMS: 2_000)
        let merged = try store.mergeSessions([first.id, second.id], title: "옛 기록 합치기")
        XCTAssertEqual(try store.timeContext(sessionID: merged.id).label(atMS: 2_500), "절대 시각 미확인")
        XCTAssertTrue(try store.timeContext(sessionID: first.id).anchors.isEmpty)
    }

    func testMergeOffsetsBookmarksAndPreservesEachOriginalWallClockAcrossNestedMerge() throws {
        let store = try RecorderStore(root: root)
        let first = try store.createSession(title: "첫 날")
        let firstRun = UUID(), secondRun = UUID()
        let firstDate = stamp("2026-10-28T01:00:00Z"), secondDate = stamp("2026-10-29T04:00:00Z")
        try store.recordCaptureRun(sessionID: first.id, runID: firstRun, deviceID: "fixture", sampleRate: 16_000, offsetMS: 0, wallClockStart: firstDate)
        try audio(store, first, run: firstRun)
        let firstBookmark = try store.addBookmark(sessionID: first.id, positionMS: 500, label: "첫 표시")
        try store.transition(first.id, to: .ended, atMS: 2_000)
        let second = try store.createSession(title: "둘째 날")
        try store.recordCaptureRun(sessionID: second.id, runID: secondRun, deviceID: "fixture", sampleRate: 16_000, offsetMS: 0, wallClockStart: secondDate)
        try audio(store, second, run: secondRun)
        let secondBookmark = try store.addBookmark(sessionID: second.id, positionMS: 1_000, label: "둘째 표시")
        try store.transition(second.id, to: .ended, atMS: 2_000)
        let firstBefore = try store.snapshot(first.id)
        let merged = try store.mergeSessions([second.id, first.id], title: "역순")
        let value = try store.snapshot(merged.id)
        XCTAssertEqual(value.bookmarks.map(\.positionMS), [1_000, 2_500])
        XCTAssertEqual(value.bookmarks.map(\.sourceBookmarkID), [secondBookmark.id, firstBookmark.id])
        XCTAssertEqual(value.timeContext.date(atMS: 1_000), secondDate.addingTimeInterval(1))
        XCTAssertEqual(value.timeContext.date(atMS: 2_500), firstDate.addingTimeInterval(0.5))
        XCTAssertEqual(try store.snapshot(first.id).cursor, firstBefore.cursor)
        let nested = try store.mergeSessions([merged.id, second.id], title: "다시 합치기")
        let again = try store.snapshot(nested.id)
        XCTAssertEqual(again.timeContext.date(atMS: 2_500), firstDate.addingTimeInterval(0.5))
        XCTAssertEqual(again.timeContext.date(atMS: 5_000), secondDate.addingTimeInterval(1))
        XCTAssertEqual(again.bookmarks[1].sourceBookmarkID, firstBookmark.id)
    }

    func testKnownClockNeverLeaksIntoUnknownSourceAtExactMergeBoundary() throws {
        let store = try RecorderStore(root: root)
        let first = try store.createSession(title: "알려진 시각")
        let run = UUID()
        try store.recordCaptureRun(sessionID: first.id, runID: run, deviceID: "fixture", sampleRate: 16_000, offsetMS: 0, wallClockStart: stamp("2026-10-29T00:00:00Z"))
        try audio(store, first, run: run)
        try store.transition(first.id, to: .ended, atMS: 2_000)
        let unknown = try store.createSession(title: "시각 미확인")
        try audio(store, unknown, run: UUID())
        try store.transition(unknown.id, to: .ended, atMS: 2_000)
        let merged = try store.mergeSessions([first.id, unknown.id], title: "경계 시각")
        let context = try store.timeContext(sessionID: merged.id)
        XCTAssertNotNil(context.date(atMS: 1_999))
        XCTAssertNil(context.date(atMS: 2_000))
        XCTAssertNil(context.date(atMS: 2_001))
        XCTAssertNil(try store.timeContext(sessionID: first.id).date(atMS: 2_000), "The exclusive media end has no recorded sample")
    }

    func testBookmarkOnlySourceDoesNotOverlapNextMergedRecording() throws {
        let store = try RecorderStore(root: root)
        let first = try store.createSession(title: "표시만 저장됨")
        _ = try store.addBookmark(sessionID: first.id, positionMS: 5_000, observedElapsedMS: 5_000)
        try store.transition(first.id, to: .interrupted, atMS: 0)
        let second = try store.createSession(title: "음원")
        try audio(store, second, run: UUID())
        try store.transition(second.id, to: .ended, atMS: 2_000)
        let merged = try store.mergeSessions([first.id, second.id], title: "꼬리 포함")
        let value = try store.snapshot(merged.id)
        XCTAssertEqual(value.bookmarks.first?.positionMS, 5_000)
        XCTAssertEqual(value.audio.first?.sessionStartMS, 5_000)
        XCTAssertEqual(value.lastCaptureBoundaryMS, 7_000)
    }

    func testTimeLabelUsesOffsetAtInstantIncludingDSTAndRejectsInvalidAnchors() throws {
        let id = UUID()
        let context = RecordingTimeContext(sessionID: id, anchors: [RecordingTimeAnchor(sessionID: id, sourceSessionID: id, runID: UUID(), startMS: 0, endMS: 5_000,
            wallClockStart: stamp("2026-11-01T08:59:59Z"), timezone: "America/Los_Angeles")])
        XCTAssertEqual(context.label(atMS: 0), "2026-11-01 01:59:59 -07:00")
        XCTAssertEqual(context.label(atMS: 2_000), "2026-11-01 01:00:01 -08:00")
        XCTAssertNil(context.date(atMS: -1))
        XCTAssertNil(context.date(atMS: Int64.max))
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "오류 시간")
        let before = try store.snapshot(session.id)
        XCTAssertThrowsError(try store.recordCaptureRun(sessionID: session.id, runID: UUID(), deviceID: "fixture", sampleRate: 16_000, offsetMS: -1, wallClockStart: Date()))
        XCTAssertThrowsError(try store.recordCaptureRun(sessionID: session.id, runID: UUID(), deviceID: "fixture", sampleRate: 16_000, offsetMS: 0, wallClockStart: Date(timeIntervalSince1970: .infinity)))
        XCTAssertEqual(try store.snapshot(session.id).cursor, before.cursor)
    }

    func testJSONExportIncludesAnnotationsAndLegacySnapshotStillDecodes() throws {
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "내보내기")
        let run = UUID()
        try store.recordCaptureRun(sessionID: session.id, runID: run, deviceID: "fixture", sampleRate: 16_000, offsetMS: 0, wallClockStart: stamp("2026-10-29T00:00:00Z"))
        try audio(store, session, run: run)
        _ = try store.addBookmark(sessionID: session.id, positionMS: 1_000, label: "<중요> #표시")
        _ = try store.applyTranscript(TranscriptSegment(id: UUID(), sessionID: session.id, sourceRunID: UUID(), revision: 1, orderKey: 0, startMS: 0, endMS: 1_000, text: "합성 문장", state: .final))
        try store.transition(session.id, to: .ended, atMS: 2_000)
        let original = try store.snapshot(session.id)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONCodec.encode(original)) as? [String: Any])
        XCTAssertNotNil(object["bookmarks"]); XCTAssertNotNil(object["timeContext"])
        object.removeValue(forKey: "bookmarks"); object.removeValue(forKey: "timeContext")
        let legacy = try JSONCodec.decode(Snapshot.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(legacy.bookmarks.map(\.id), original.bookmarks.map(\.id))
        XCTAssertEqual(legacy.timeContext, original.timeContext)
        let pointerURL = try store.exportSnapshot(session.id)
        let pointer = try JSONCodec.decode(SnapshotPointer.self, from: Data(contentsOf: pointerURL))
        let directory = pointerURL.deletingLastPathComponent().appendingPathComponent(pointer.directory)
        let markdown = try String(contentsOf: directory.appendingPathComponent("transcript.md"), encoding: .utf8)
        XCTAssertTrue(markdown.contains("## 중요 지점"))
        XCTAssertTrue(markdown.contains("2026-10-29 09:00:01 +09:00"))
        XCTAssertTrue(markdown.contains("&lt;중요&gt; \\#표시"))
        for (file, hash) in pointer.sha256 {
            XCTAssertEqual(WaveFile.sha256(try Data(contentsOf: directory.appendingPathComponent(file))), hash)
        }
        XCTAssertNotNil(pointer.sha256["bookmarks.json"]); XCTAssertNotNil(pointer.sha256["time-anchors.json"])
    }
}

import XCTest
@testable import RecorderCore

final class BookmarkMarkdownTests: XCTestCase {
    func testExportMatchesBookmarksInElapsedTimeAndIncludesOverlappingSentences() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bookmark-markdown-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try RecorderStore(root: directory.appendingPathComponent("library"))
        let id = try store.createSession(title: "합성 녹음 <테스트>").id
        let run = UUID()
        try store.transition(id, to: .paused, atMS: 60_000)
        try store.transition(id, to: .recording, atMS: 120_000)
        try store.transition(id, to: .ended, atMS: 360_000)

        let samples: [(Int64, Int64, String, TranscriptState)] = [
            (5_000, 6_000, "녹음 시작 부분", .final),
            (20_000, 40_000, "왼쪽 경계에서 끝나는 문장", .final),
            (39_000, 42_000, "왼쪽 경계에 걸친 문장", .final),
            (65_000, 66_000, "정지 중 전사", .final),
            (127_000, 131_000, "이어 녹음 후 전사", .final),
            (150_000, 156_000, "철회된 문장", .retracted),
            (219_000, 232_000, "두 중요 지점에 포함된 문장", .final),
            (279_000, 280_500, "오른쪽 경계에 걸친 문장", .partial),
            (280_000, 283_000, "오른쪽 경계에서 시작하는 문장", .final),
            (355_000, 359_000, "끝부분 문장", .final),
        ]
        for (index, sample) in samples.enumerated() {
            let segment = TranscriptSegment(id: UUID(), sessionID: id, sourceRunID: run, revision: 1,
                                             orderKey: Int64(index), startMS: sample.0, endMS: sample.1,
                                             text: sample.2, state: sample.3)
            XCTAssertTrue(try store.applyTranscript(segment))
        }
        try store.addBookmark(sessionID: id, positionMS: 350_000, label: "마지막")
        try store.addBookmark(sessionID: id, positionMS: 220_000, label: "# 결론\n다음")
        try store.addBookmark(sessionID: id, positionMS: 250_000, label: "추가 의견")
        try store.addBookmark(sessionID: id, positionMS: 15_000, label: "처음")
        let removed = try store.addBookmark(sessionID: id, positionMS: 75_000, label: "제거된 메모")
        try store.removeBookmark(sessionID: id, bookmarkID: removed.id)

        let doc = try store.bookmarkMarkdown(id)
        let sections = doc.components(separatedBy: "\n## ")
        XCTAssertEqual(sections.count, 5)
        XCTAssertTrue(sections[0].contains("합성 녹음 &lt;테스트&gt;"))
        XCTAssertTrue(sections[1].hasPrefix("00:00:15.000 · 처음"))
        XCTAssertTrue(sections[1].contains("00:00:00.000–00:01:15.000"))
        XCTAssertTrue(sections[1].contains("녹음 시작 부분"))

        let center = sections[2]
        XCTAssertTrue(center.hasPrefix("00:02:40.000 · \\# 결론 다음"))
        XCTAssertTrue(center.contains("00:00:40.000–00:03:40.000"))
        XCTAssertTrue(center.contains("왼쪽 경계에 걸친 문장"))
        XCTAssertTrue(center.contains("00:01:07.000–00:01:11.000** 이어 녹음 후 전사"))
        XCTAssertTrue(center.contains("두 중요 지점에 포함된 문장"))
        XCTAssertTrue(center.contains("** (임시) 오른쪽 경계에 걸친 문장"))
        XCTAssertFalse(center.contains("왼쪽 경계에서 끝나는 문장"))
        XCTAssertFalse(center.contains("오른쪽 경계에서 시작하는 문장"))
        XCTAssertTrue(sections[3].contains("두 중요 지점에 포함된 문장"))
        XCTAssertTrue(sections[4].contains("00:02:50.000–00:05:00.000"))
        XCTAssertTrue(sections[4].contains("끝부분 문장"))
        for excluded in ["정지 중 전사", "철회된 문장", "제거된 메모"] {
            XCTAssertFalse(doc.contains(excluded))
        }

        let destination = directory.appendingPathComponent("중요 지점.md")
        try store.exportBookmarkMarkdown(id, to: destination)
        XCTAssertEqual(try Data(contentsOf: destination), Data(doc.utf8))
        XCTAssertThrowsError(try store.exportBookmarkMarkdown(id, to: store.root.appendingPathComponent("blocked.md")))
    }

    func testExportKeepsBookmarkWithNoTranscriptAndRejectsNoBookmarks() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("empty-bookmark-markdown-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try RecorderStore(root: directory)
        let id = try store.createSession(title: "합성 메모").id
        XCTAssertThrowsError(try store.bookmarkMarkdown(id))
        try store.addBookmark(sessionID: id, positionMS: 500, label: "메모만 있음", observedElapsedMS: 1_000)
        let doc = try store.bookmarkMarkdown(id)
        XCTAssertTrue(doc.contains("00:00:00.500 · 메모만 있음"))
        XCTAssertTrue(doc.contains("이 범위에 저장된 전사문이 없습니다."))
        try store.transition(id, to: .ended, atMS: 1_000)
        try store.trashSessions([id])
        XCTAssertThrowsError(try store.bookmarkMarkdown(id))
    }
}

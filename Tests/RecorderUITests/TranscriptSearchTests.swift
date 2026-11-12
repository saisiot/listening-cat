import XCTest
import RecorderCore
@testable import RecorderApp

final class TranscriptSearchTests: XCTestCase {
    private func segment(_ text: String, id: UUID = UUID(), revision: Int = 1,
                         startMS: Int64 = 0, state: TranscriptState = .final) -> TranscriptSegment {
        TranscriptSegment(id: id, sessionID: UUID(), sourceRunID: UUID(), revision: revision,
            orderKey: startMS, startMS: startMS, endMS: startMS + 1_000, text: text, state: state)
    }

    @MainActor func testSearchKeepsSourceOrderCoordinatesAndExcludesRetractedText() {
        let source = [segment("회의 전에 준비한 자료", startMS: 120_000),
                      segment("관계없는 문장", startMS: 150_000),
                      segment("회의 뒤에 확인할 자료", startMS: 180_000),
                      segment("회의에서 철회된 문장", startMS: 210_000, state: .retracted)]
        let results = TranscriptSearchResults()
        results.refresh(segments: source, query: " 회의 \n", revision: 4)
        XCTAssertEqual(results.matches.map(\.id), [source[0].id, source[2].id])
        XCTAssertEqual(results.matches.map(\.startMS), [120_000, 180_000])
        XCTAssertEqual(source.count, 4, "Search is a presentation filter; it must not discard source records")
    }

    @MainActor func testRevisionUpdatesPartialSearchWhileUnrelatedRefreshReusesCache() {
        let id = UUID()
        let original = segment("Whisper 모델을 검토", id: id, state: .partial)
        let revised = segment("회의 결과를 확정", id: id, revision: 2)
        let results = TranscriptSearchResults()
        results.refresh(segments: [original], query: "whisper", revision: 1)
        XCTAssertEqual(results.matches.map(\.id), [id], "Latin text search is case-insensitive")
        let count = results.refreshCount
        for _ in 0..<20 { results.refresh(segments: [original], query: "whisper", revision: 1) }
        XCTAssertEqual(results.refreshCount, count, "Meter/follow updates must not rescan a long transcript")
        results.refresh(segments: [revised], query: "whisper", revision: 2)
        XCTAssertTrue(results.matches.isEmpty, "A changed recognition result must invalidate matches")
        results.refresh(segments: [revised], query: "확정", revision: 2)
        XCTAssertEqual(results.matches.first?.text, revised.text)
        results.refresh(segments: [revised], query: "   ", revision: 2)
        XCTAssertTrue(results.matches.isEmpty)
    }

    @MainActor func testStandalonePanelsWithoutRevisionStillRefreshChangedContents() {
        let results = TranscriptSearchResults()
        results.refresh(segments: [segment("첫 번째 내용")], query: "내용", revision: nil)
        XCTAssertEqual(results.matches.count, 1)
        results.refresh(segments: [segment("다른 문장")], query: "내용", revision: nil)
        XCTAssertTrue(results.matches.isEmpty)
    }
}

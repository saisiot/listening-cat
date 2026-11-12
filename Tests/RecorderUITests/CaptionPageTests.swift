import AppKit
import SwiftUI
import XCTest
import RecorderCore
@testable import RecorderApp

final class CaptionPageTests: XCTestCase {
    @MainActor func testThirdLineStaysUntilFourthLineStartsNextPage() {
        XCTAssertEqual(CaptionPageLayout.latestPage(in: "첫 줄\n둘째 줄\n셋째 줄", width: 700), ["첫 줄", "둘째 줄", "셋째 줄"])
        XCTAssertEqual(CaptionPageLayout.latestPage(in: "첫 줄\n둘째 줄\n셋째 줄\n새 페이지", width: 700), ["새 페이지"])
        XCTAssertEqual(CaptionPageLayout.latestPage(in: "1\n2\n3\n4\n5\n6\n7", width: 700), ["7"])
    }

    @MainActor func testLongKoreanKeepsNewestMeasuredTextWithoutEllipsis() {
        let text = String(repeating: "화면 아래에서 한국어 자막이 계속 이어집니다. ", count: 20) + "마지막 단어"
        let all = CaptionPageLayout.lines(in: text, width: 708)
        let latest = CaptionPageLayout.latestPage(in: text, width: 708)
        XCTAssertGreaterThan(all.count, 3)
        XCTAssertTrue((1...3).contains(latest.count))
        XCTAssertTrue(latest.joined().hasSuffix("마지막 단어"))
        XCTAssertFalse(latest.joined().contains("…"))
        // Every source character remains in the measured lines, modulo wrapping whitespace.
        XCTAssertEqual(all.joined().filter { !$0.isWhitespace }, text.filter { !$0.isWhitespace })
        for line in all {
            let measured = (line as NSString).size(withAttributes: [.font: CaptionPageLayout.font]).width
            XCTAssertLessThanOrEqual(measured, 709)
        }
    }

    @MainActor func testNarrowMixedLanguageAndEmojiDoNotLoseLatestText() {
        for width: CGFloat in [100, 180, 340, 708] {
            let text = "한국어 English 👨‍👩‍👧‍👦 숫자 1234567890 길게이어지는문장 Supercalifragilisticexpialidocious 마지막"
            let all = CaptionPageLayout.lines(in: text, width: width)
            let latest = CaptionPageLayout.latestPage(in: text, width: width)
            XCTAssertTrue((1...3).contains(latest.count))
            XCTAssertEqual(all.joined().filter { !$0.isWhitespace }, text.filter { !$0.isWhitespace })
            XCTAssertTrue(latest.joined().hasSuffix("마지막"))
        }
    }

    @MainActor func testRevisionShorteningAndNewUtteranceCannotLeaveStalePage() {
        let session = UUID(), id = UUID()
        func segment(_ text: String, revision: Int, state: TranscriptState = .partial) -> TranscriptSegment {
            TranscriptSegment(id: id, sessionID: session, sourceRunID: UUID(), revision: revision,
                              orderKey: 0, startMS: 0, endMS: 1_000, text: text, state: state)
        }
        let partial = segment("앞\n앞\n앞\n오래된 뒷부분", revision: 1)
        let corrected = segment("수정된 짧은 문장", revision: 2)
        let final = segment("수정된 짧은 문장", revision: 3, state: .final)
        for (value, expected) in [(partial, "오래된 뒷부분"), (corrected, "수정된 짧은 문장"), (final, "수정된 짧은 문장")] {
            let latest = CaptionPageLayout.latestSegment(in: [value])
            XCTAssertEqual(CaptionPageLayout.latestPage(in: latest?.text ?? "", width: 700), [expected])
        }
        let next = TranscriptSegment(id: UUID(), sessionID: UUID(), sourceRunID: UUID(), revision: 1,
                                     orderKey: 0, startMS: 0, endMS: 1_000, text: "다른 기록의 발화", state: .partial)
        XCTAssertEqual(CaptionPageLayout.latestSegment(in: [next])?.text, "다른 기록의 발화")
        XCTAssertNil(CaptionPageLayout.latestSegment(in: []))
    }

    @MainActor func testNewestVisibleUtteranceIgnoresEmptyAndRetractedSegments() {
        let session = UUID()
        func segment(_ text: String, state: TranscriptState) -> TranscriptSegment {
            TranscriptSegment(id: UUID(), sessionID: session, sourceRunID: UUID(), revision: 1,
                              orderKey: 0, startMS: 0, endMS: 1_000, text: text, state: state)
        }
        let values = [segment("예전 발화", state: .final), segment("최신 발화", state: .partial),
                      segment("철회됨", state: .retracted), segment(" \n", state: .partial)]
        XCTAssertEqual(CaptionPageLayout.latestSegment(in: values)?.text, "최신 발화")
        XCTAssertEqual(values[0].text, "예전 발화", "Pagination must never edit saved transcript text")
        XCTAssertTrue(CaptionPageLayout.latestPage(in: " \n", width: 700).isEmpty)
        XCTAssertTrue(CaptionPageLayout.latestPage(in: "글자", width: 0).isEmpty)
        XCTAssertTrue(CaptionPageLayout.latestPage(in: "글자", width: .infinity).isEmpty)
    }

    @MainActor func testHostedCaptionFitsThreeLinesAtOverlaySize() {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: CaptionPageView(text: "첫 줄\n둘째 줄\n셋째 줄", isPartial: true))
        host.frame = NSRect(x: 0, y: 0, width: 760, height: 140)
        host.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(host.fittingSize.height, 140)
        XCTAssertGreaterThan(host.fittingSize.width, 0)
        host.rootView = CaptionPageView(text: "첫 줄\n둘째 줄\n셋째 줄\n최신 줄", isPartial: false)
        host.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(host.fittingSize.height, 140)
    }
}

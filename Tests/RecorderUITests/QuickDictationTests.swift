import AppKit
import XCTest
import RecorderCapture
@testable import RecorderApp

final class QuickDictationTests: XCTestCase {
    @MainActor func testClipboardKeepsCompletedTextAndEmptyInputPreservesPriorContent() {
        let pasteboard = NSPasteboard(name: .init("dictation-test-\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("이전 내용", forType: .string)
        XCTAssertFalse(QuickDictation.copy("  \n", to: pasteboard))
        XCTAssertEqual(pasteboard.string(forType: .string), "이전 내용")
        XCTAssertTrue(QuickDictation.copy("한국어와 English 👋", to: pasteboard))
        XCTAssertEqual(pasteboard.string(forType: .string), "한국어와 English 👋")
    }
    @MainActor func testReservationBlocksRecordingAndImportUntilReleased() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dictation-lock-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = CaptureSessionController(root: root)
        await recorder.initialize()
        XCTAssertTrue(recorder.acquireDictationInput())
        XCTAssertFalse(recorder.canStart)
        XCTAssertFalse(recorder.canImportAudio)
        XCTAssertFalse(recorder.acquireDictationInput())
        recorder.releaseDictationInput()
        XCTAssertTrue(recorder.canStart)
        await recorder.shutdown()
    }
}

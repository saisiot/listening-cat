import AppKit
import ApplicationServices
import XCTest
import RecorderCapture
@testable import RecorderApp

final class DictationDeliverySafetyTests: XCTestCase {
    @MainActor func testMenuNeverGuessesAnExternalTargetWhenRecorderIsFrontmost() {
        XCTAssertEqual(QuickDictation.pasteTarget(frontmostPID: 20, ownPID: 10), 20)
        XCTAssertNil(QuickDictation.pasteTarget(frontmostPID: 10, ownPID: 10),
                     "Menu initiation inside the recorder must remain clipboard-only")
        XCTAssertNil(QuickDictation.pasteTarget(frontmostPID: nil, ownPID: 10))
    }

    @MainActor func testPendingMenuStartCanBeCancelledBeforeOpeningMicrophone() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dictation-pending-\(UUID())")
        let model = CaptureSessionController(root: root)
        let dictation = QuickDictation(recorder: model)
        dictation.toggleFromMenu()
        XCTAssertTrue(dictation.pendingStart)
        XCTAssertTrue(dictation.active, "App shutdown must see a delayed start as active")
        await dictation.cancel()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(dictation.pendingStart)
        XCTAssertFalse(dictation.active)
        XCTAssertEqual(dictation.delivery, .cancelled)
        XCTAssertEqual(dictation.message, "받아쓰기를 취소했습니다.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    @MainActor func testCopyLastWithoutResultKeepsClipboardAndDoesNotReserveInput() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dictation-ui-no-capture-\(UUID())")
        let model = CaptureSessionController(root: root)
        let dictation = QuickDictation(recorder: model)
        let pasteboard = NSPasteboard(name: .init("dictation-ui-copy-\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("기존 내용", forType: .string)
        XCTAssertFalse(dictation.copyLastResult(to: pasteboard))
        XCTAssertEqual(pasteboard.string(forType: .string), "기존 내용")
        XCTAssertFalse(dictation.active)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }
}

import AppKit
import XCTest
import RecorderCapture
@testable import RecorderApp

final class CompactDictationOverlayTests: XCTestCase {
    @MainActor func testCompactPanelCannotBecomeKeyboardTargetOrEnterWindowCycle() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("compact-dictation-\(UUID())")
        let model = CaptureSessionController(root: root)
        let dictation = QuickDictation(recorder: model)
        let panel = dictation.makeOverlayPanel()
        defer { panel.close() }
        XCTAssertEqual(panel.frame.size, NSSize(width: 176, height: 48))
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(panel.isFloatingPanel)
        XCTAssertTrue(panel.collectionBehavior.contains(.ignoresCycle))
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        let host = try XCTUnwrap(panel.contentView as? DictationOverlayHostingView)
        XCTAssertFalse(host.acceptsFirstResponder)
        XCTAssertTrue(host.acceptsFirstMouse(for: nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    @MainActor func testShowingAndUpdatingCompactPanelLeavesCurrentApplicationAndKeyWindowAlone() async throws {
        #if RECORDER_UI_TESTING
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("compact-dictation-focus-\(UUID())")
        let model = CaptureSessionController(root: root)
        let dictation = QuickDictation(recorder: model)
        dictation.showInterfacePreview(.listening)
        let panel = dictation.makeOverlayPanel()
        defer { panel.orderOut(nil); panel.close() }
        let keyWindow = NSApp.keyWindow
        let foregroundPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        panel.orderFrontRegardless()
        for phase in [QuickDictation.Phase.listening, .finishing, .idle] {
            dictation.showInterfacePreview(phase)
            panel.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertFalse(panel.isKeyWindow)
            XCTAssertFalse(panel.isMainWindow)
            XCTAssertTrue(NSApp.keyWindow === keyWindow)
            XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, foregroundPID)
            XCTAssertEqual(panel.frame.size, DictationOverlayLayout.size)
        }
        dictation.showInterfacePreview(.idle, accessibilityRequired: true)
        panel.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.frame.size, DictationOverlayLayout.size, "Permission guidance must remain compact")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        #else
        throw XCTSkip("Synthetic presentation states require RECORDER_UI_TESTING")
        #endif
    }
}

import AppKit
import XCTest
@testable import RecorderApp
@testable import RecorderCapture

final class CaptionOverlayTests: XCTestCase {
    @MainActor func testDragSurfacePreservesCloseButtonAndPositionAcrossReopening() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("caption-drag-\(UUID())")
        let model = CaptureSessionController(root: root)
        let overlay = TranscriptOverlay(model: model)
        defer { overlay.setVisible(false) }
        overlay.setVisible(true)
        overlay.content.layoutSubtreeIfNeeded()
        XCTAssertTrue(overlay.panel.isMovable)
        XCTAssertTrue(overlay.content.acceptsFirstMouse(for: nil))
        XCTAssertTrue(overlay.content.hitTest(NSPoint(x: 100, y: 60)) === overlay.content,
                      "Caption text must route clicks to the window-drag handler")
        overlay.content.setHovered(true)
        let close = overlay.content.closeButton
        XCTAssertTrue(overlay.content.hitTest(NSPoint(x: close.frame.midX, y: close.frame.midY)) === close,
                      "Dragging must not swallow the close button")
        let screen = try XCTUnwrap(overlay.panel.screen).visibleFrame
        let destination = NSPoint(x: screen.midX - overlay.panel.frame.width / 2,
                                  y: screen.midY - overlay.panel.frame.height / 2)
        let start = overlay.panel.frame.origin
        func event(_ type: NSEvent.EventType, _ location: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                windowNumber: overlay.panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        overlay.content.mouseDown(with: try event(.leftMouseDown, NSPoint(x: 120, y: 60)))
        XCTAssertEqual(overlay.panel.frame.origin, start, "Clicking alone must not jump the caption")
        overlay.content.mouseDragged(with: try event(.leftMouseDragged,
            NSPoint(x: 120 + destination.x - start.x, y: 60 + destination.y - start.y)))
        overlay.content.mouseUp(with: try event(.leftMouseUp, NSPoint(x: 120, y: 60)))
        overlay.content.mouseDragged(with: try event(.leftMouseDragged, NSPoint(x: 300, y: 90)))
        XCTAssertEqual(overlay.panel.frame.origin.x, destination.x, accuracy: 1)
        XCTAssertEqual(overlay.panel.frame.origin.y, destination.y, accuracy: 1)
        overlay.setVisible(false)
        overlay.setVisible(true)
        XCTAssertEqual(overlay.panel.frame.origin.x, destination.x, accuracy: 1)
        XCTAssertEqual(overlay.panel.frame.origin.y, destination.y, accuracy: 1)
        XCTAssertFalse(overlay.panel.isKeyWindow)
        XCTAssertNil(model.captureState)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    @MainActor func testCaptionStaysOnItsDisplayAndRecoversAfterDisplayRemoval() throws {
        let primary = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let secondary = NSRect(x: -1280, y: 50, width: 1280, height: 720)
        let moved = NSRect(x: -1000, y: 320, width: 760, height: 140)
        XCTAssertEqual(TranscriptOverlay.fittedFrame(moved, visibleFrames: [primary, secondary]), moved)
        let recovered = try XCTUnwrap(TranscriptOverlay.fittedFrame(moved, visibleFrames: [primary]))
        XCTAssertTrue(primary.contains(recovered))
        let offscreen = NSRect(x: 1350, y: 850, width: 760, height: 140)
        let fitted = try XCTUnwrap(TranscriptOverlay.fittedFrame(offscreen, visibleFrames: [primary]))
        XCTAssertTrue(primary.contains(fitted))
        XCTAssertNil(TranscriptOverlay.fittedFrame(moved, visibleFrames: []))
    }

    @MainActor func testInactiveHoverCloseSynchronizesToggleAndCanReopenWithoutStartingCapture() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("caption-close-\(UUID())")
        let model = CaptureSessionController(root: root)
        let overlay = TranscriptOverlay(model: model)
        defer { overlay.setVisible(false) }
        XCTAssertFalse(overlay.panel.canBecomeKey)
        XCTAssertFalse(overlay.panel.canBecomeMain)
        XCTAssertFalse(overlay.panel.ignoresMouseEvents)
        XCTAssertTrue(overlay.content.closeButton.acceptsFirstMouse(for: nil))
        overlay.content.updateTrackingAreas()
        XCTAssertTrue(overlay.content.trackingAreas.contains { $0.options.contains(.activeAlways) })
        model.overlayVisible = true
        overlay.setVisible(true)
        XCTAssertTrue(overlay.panel.isVisible)
        XCTAssertTrue(overlay.content.closeButton.isHidden)
        overlay.content.setHovered(true)
        XCTAssertFalse(overlay.content.closeButton.isHidden)
        overlay.content.setHovered(false)
        XCTAssertTrue(overlay.content.closeButton.isHidden)
        overlay.content.setHovered(true)
        overlay.content.closeButton.performClick(nil)
        XCTAssertFalse(model.overlayVisible)
        XCTAssertFalse(overlay.panel.isVisible)
        XCTAssertNil(model.captureState)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        model.overlayVisible = true
        overlay.setVisible(true)
        XCTAssertTrue(overlay.panel.isVisible)
        XCTAssertTrue(overlay.content.closeButton.isHidden)
        XCTAssertFalse(overlay.panel.isKeyWindow)
    }

    @MainActor func testClosingCaptionLeavesSyntheticRecordingStateAndTranscriptUntouched() throws {
        #if RECORDER_UI_TESTING
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("caption-active-\(UUID())")
        let model = CaptureSessionController(root: root)
        model.showSyntheticUIState(.recording, tick: 2)
        let segments = model.segments
        let overlay = TranscriptOverlay(model: model)
        overlay.content.closeButton.performClick(nil)
        XCTAssertFalse(model.overlayVisible)
        XCTAssertEqual(model.captureState, .recording)
        XCTAssertEqual(model.segments, segments)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        #else
        throw XCTSkip("Presentation fixture requires RECORDER_UI_TESTING")
        #endif
    }
}

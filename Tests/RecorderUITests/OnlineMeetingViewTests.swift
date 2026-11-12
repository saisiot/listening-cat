import AppKit
import SwiftUI
import XCTest
import RecorderCore
@testable import RecorderApp
@testable import RecorderCapture

final class OnlineMeetingViewTests: XCTestCase {
    @MainActor func testOnlineModeRendersSetupRecordingAndStoppedStatesWithoutCapture() async throws {
        #if RECORDER_UI_TESTING
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("online-ui-\(UUID())")
        let model = CaptureSessionController(root: root)
        let host = NSHostingView(rootView: RecorderView(model: model, setOverlayVisible: { _ in })
            .background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 950),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for state: CaptureState? in [nil, .recording, .paused, .interrupted, .ended] {
            model.showSyntheticUIState(state, tick: 1)
            model.recordingMode = .onlineMeeting
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async {
                    host.layoutSubtreeIfNeeded()
                    host.displayIfNeeded()
                    continuation.resume()
                }
            }
            XCTAssertGreaterThan(host.fittingSize.width, 0)
            if state == nil, let path = ProcessInfo.processInfo.environment["RECORDER_UI_SNAPSHOT_PATH"] {
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: path))
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        #else
        throw XCTSkip("Enable RECORDER_UI_TESTING to render synthetic online meeting states")
        #endif
    }
}

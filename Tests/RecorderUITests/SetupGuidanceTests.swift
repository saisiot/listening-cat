import AppKit
import SwiftUI
import XCTest
@testable import RecorderApp
@testable import RecorderCapture

final class SetupGuidanceTests: XCTestCase {
    @MainActor func testMissingMicrophoneBubbleOnSavedRecordAndDismissal() async throws {
        #if RECORDER_UI_TESTING
        _ = NSApplication.shared
        let suite = "setup-guidance-\(UUID())"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let model = CaptureSessionController(root: root, preferences: preferences)
        model.showInterfacePreview(.ended)
        let device = try XCTUnwrap(model.devices.first)
        model.selectedDeviceID = ""
        let host = NSHostingView(rootView: MicrophoneSelectionHint(model: model))
        host.setFrameSize(NSSize(width: 700, height: 155))
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 0)
        if let path = ProcessInfo.processInfo.environment["RECORDER_SETUP_SNAPSHOT_PATH"] {
            let page = NSHostingView(rootView: RecorderView(model: model, setOverlayVisible: { _ in }).environment(\.colorScheme, .light))
            page.setFrameSize(NSSize(width: 1100, height: 780))
            let window = NSWindow(contentRect: page.bounds, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = page
            defer { window.close() }
            for _ in 0..<5 {
                page.layoutSubtreeIfNeeded(); page.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
            }
            let bitmap = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
            page.cacheDisplay(in: page.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
        }
        model.selectInputDevice(device.id)
        for _ in 0..<3 {
            try await Task.sleep(for: .milliseconds(30))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(host.fittingSize.height, 0)
        XCTAssertEqual(preferences.string(forKey: "preferredMicrophoneDeviceID"), device.id)
        XCTAssertFalse(model.previewing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        #else
        throw XCTSkip("Synthetic recorder states require RECORDER_UI_TESTING")
        #endif
    }
}

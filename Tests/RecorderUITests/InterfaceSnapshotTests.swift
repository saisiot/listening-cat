import AppKit
import SwiftUI
import XCTest
import RecorderCore
@testable import RecorderApp
@testable import RecorderCapture

final class InterfaceSnapshotTests: XCTestCase {
    @MainActor func testMainWorkspaceAtCompactAndNormalSizesWithNoCapture() async throws {
        #if RECORDER_UI_TESTING
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("interface-preview-\(UUID())")
        let model = CaptureSessionController(root: root)
        for (name, width, height, scheme, preview) in [("recording", 1100, 780, ColorScheme.light, false),
                                              ("recording-compact", 860, 640, .light, false),
                                              ("recording-dark", 1100, 780, .dark, false),
                                              ("microphone-preview", 860, 640, .light, true)] {
            model.showInterfacePreview(preview ? .ended : .recording, preview: preview)
            let host = NSHostingView(rootView: RecorderView(model: model, setOverlayVisible: { _ in })
                .environment(\.colorScheme, scheme))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
            host.appearance = window.appearance
            window.contentView = host
            defer { window.close() }
            for _ in 0..<5 {
                host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
            }
            XCTAssertEqual(host.bounds.width, CGFloat(width), accuracy: 1)
            XCTAssertEqual(host.bounds.height, CGFloat(height), accuracy: 1)
            XCTAssertFalse(model.playback.isPlaying)
            XCTAssertEqual(model.segments.count, 4)
            if let path = ProcessInfo.processInfo.environment["RECORDER_INTERFACE_SNAPSHOTS"] {
                let directory = URL(fileURLWithPath: path, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: directory.appendingPathComponent("\(name).png"))
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), "Rendering never opens the recording store")
        #else
        throw XCTSkip("Synthetic presentation fixtures need RECORDER_UI_TESTING")
        #endif
    }
}

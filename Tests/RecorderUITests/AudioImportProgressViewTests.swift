import AppKit
import SwiftUI
import XCTest
@testable import RecorderCapture
@testable import RecorderApp

final class AudioImportProgressViewTests: XCTestCase {
    @MainActor func testImportProgressStaysInFullWorkspace() async throws {
        #if RECORDER_UI_TESTING
        _ = NSApplication.shared
        let model = CaptureSessionController(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        model.showSyntheticUIState(nil, tick: 1)
        model.showSyntheticImportStatus(.init(filename: "강의 녹음.m4a", message: "한국어 전사 중", fraction: 0.42, isRunning: true))
        let host = NSHostingView(rootView: RecorderView(model: model, setOverlayVisible: { _ in })
            .background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 760),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { host.layoutSubtreeIfNeeded(); host.displayIfNeeded(); continuation.resume() }
        }
        if let path = ProcessInfo.processInfo.environment["RECORDER_IMPORT_WORKSPACE_SNAPSHOT_PATH"] {
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
        }
        #else
        throw XCTSkip("Enable RECORDER_UI_TESTING for full workspace rendering")
        #endif
    }
    @MainActor func testBottomProgressRendersLongFilenameAndCompletion() throws {
        _ = NSApplication.shared
        for fraction in [0.0, 0.42, 1.0] {
            let status = AudioImportStatus(filename: "2026년 11월 강의와 컨설팅 회의 음성 파일 긴 이름.m4a",
                message: fraction == 1 ? "전사 완료 · 저장됨" : "한국어 전사 중", fraction: fraction, isRunning: fraction < 1)
            let host = NSHostingView(rootView: AudioImportProgressView(status: status, cancel: {}))
            host.frame = NSRect(x: 0, y: 0, width: 620, height: 100)
            host.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(host.fittingSize.height, 100)
            if fraction == 0.42, let path = ProcessInfo.processInfo.environment["RECORDER_IMPORT_SNAPSHOT_PATH"] {
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
            }
        }
    }
}

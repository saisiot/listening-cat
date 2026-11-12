import AppKit
import SwiftUI
import XCTest
@testable import RecorderApp
@testable import RecorderCapture

final class SettingsSnapshotTests: XCTestCase {
    @MainActor func testSettingsTabsAndDictationPillWithoutCaptureOrStorage() async throws {
        #if RECORDER_UI_TESTING
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("settings-preview-\(UUID())")
        let suite = "settings-preview-\(UUID())"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = CaptureSessionController(root: root, preferences: preferences)
        model.showInterfacePreview(.ended)
        let dictation = QuickDictation(recorder: model, preferences: preferences)
        dictation.showInterfacePreview(.idle)
        let navigation = RecorderSettingsNavigation()
        let before = UserDefaults.standard.dictionaryRepresentation()
        for tab in RecorderSettingsTab.allCases {
            navigation.tab = tab
            let name: String
            switch tab {
            case .general: name = "settings-general"
            case .dictation: name = "settings-dictation"
            case .models: name = "settings-models"
            }
            try await render(RecorderSettingsView(model: model, dictation: dictation,
                setOverlayVisible: { _ in XCTFail("Rendering must not change overlay state") }, navigation: navigation),
                name: name, width: 600, height: 565)
            XCTAssertEqual(navigation.tab, tab)
        }
        for (name, phase) in [("dictation-listening", QuickDictation.Phase.listening),
                               ("dictation-processing", .finishing), ("dictation-copied", .idle)] {
            dictation.showInterfacePreview(phase)
            try await render(DictationOverlayView(dictation: dictation), name: name, width: Int(DictationOverlayLayout.size.width), height: Int(DictationOverlayLayout.size.height))
        }
        dictation.showInterfacePreview(.idle, accessibilityRequired: true)
        try await render(DictationOverlayView(dictation: dictation),
            name: "dictation-permission-required", width: Int(DictationOverlayLayout.size.width), height: Int(DictationOverlayLayout.size.height))
        navigation.tab = .models
        try await render(RecorderSettingsView(model: model, dictation: dictation,
            setOverlayVisible: { _ in XCTFail("Rendering must not change overlay state") }, navigation: navigation),
            name: "settings-models-dark", width: 600, height: 565, scheme: .dark)
        model.selectTranscriptionEngine(.appleSpeech)
        for scheme in [ColorScheme.light, .dark] {
            try await render(RecorderSettingsView(model: model, dictation: dictation,
                setOverlayVisible: { _ in XCTFail("Rendering must not change overlay state") }, navigation: navigation),
                name: scheme == .light ? "settings-apple-models" : "settings-apple-models-dark",
                width: 600, height: 565, scheme: scheme)
        }
        XCTAssertFalse(model.playback.isPlaying)
        XCTAssertFalse(dictation.active)
        XCTAssertFalse(model.previewing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), "Rendering must never open a recording store")
        // Compare only app-owned keys; NSApplication/SwiftUI may maintain unrelated system defaults.
        for key in ["dictationEnabled", "dictationAutomaticallyRequestPermission", "preferredMicrophoneDeviceID", "whisperModel", "transcriptionEngine"] {
            XCTAssertEqual(before[key] as? String, UserDefaults.standard.dictionaryRepresentation()[key] as? String)
            XCTAssertEqual(before[key] as? Bool, UserDefaults.standard.dictionaryRepresentation()[key] as? Bool)
        }
        #else
        throw XCTSkip("Synthetic presentation fixtures need RECORDER_UI_TESTING")
        #endif
    }

    @MainActor private func render<Content: View>(_ view: Content, name: String,
        width: Int, height: Int, scheme: ColorScheme = .light) async throws {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, scheme))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.titled], backing: .buffered, defer: false)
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
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 1_000, "The real SwiftUI surface must render")
        if let path = ProcessInfo.processInfo.environment["RECORDER_INTERFACE_SNAPSHOTS"] {
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try png.write(to: directory.appendingPathComponent("\(name).png"))
        }
    }
}

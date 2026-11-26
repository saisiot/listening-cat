import AppKit
import SwiftUI
import XCTest
@testable import RecorderApp
@testable import RecorderCapture
import RecorderCore

final class RecorderViewTests: XCTestCase {
    @MainActor func testHostedSavedReviewAcrossTrashRestoreMergeAndEmptyAudio() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("recorder-review-ui-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let (audio, textOnly) = try makeReviewRecords(root: root)
        let model = CaptureSessionController(root: root)
        await model.initialize()
        XCTAssertEqual(model.recordedDuration(for: audio.id), 1_000)
        XCTAssertEqual(model.recordedDuration(for: textOnly.id), 0)
        XCTAssertFalse(model.canExportTranscript)
        let host = NSHostingView(rootView: RecorderView(model: model, setOverlayVisible: { _ in }))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 760),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }

        // Unlike the presentation-only fixture, these snapshots exercise PlaybackControls,
        // the gap disclosure, merged provenance, and the no-playable-audio error branch.
        await model.selectSession(audio)
        await render(host)
        XCTAssertFalse(try XCTUnwrap(model.selectedSnapshot).gaps.isEmpty)
        XCTAssertTrue(model.playback.canPlay)
        XCTAssertFalse(model.playback.isPlaying, "Rendering a saved recording must not autoplay")
        XCTAssertTrue(model.canCompressAudio)
        if let path = ProcessInfo.processInfo.environment["RECORDER_LIBRARY_AUDIO_SNAPSHOT_PATH"] {
            try writeSnapshot(host, to: path)
        }

        await model.selectSession(textOnly)
        await render(host)
        XCTAssertFalse(model.playback.canPlay)
        XCTAssertNotNil(model.playback.errorMessage)
        XCTAssertFalse(model.hasCompressibleAudio)
        XCTAssertEqual(model.segments.map(\.text), ["합성 전사만 있는 기록"])
        XCTAssertTrue(model.canExportTranscript)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("export-ui-\(UUID()).md")
        defer { try? FileManager.default.removeItem(at: output) }
        let exported = await model.exportTranscript(sessionID: textOnly.id, to: output)
        XCTAssertTrue(exported)
        XCTAssertTrue(try String(contentsOf: output, encoding: .utf8).contains("합성 전사만 있는 기록"))
        XCTAssertFalse(model.exportingTranscript)
        if let path = ProcessInfo.processInfo.environment["RECORDER_LIBRARY_SNAPSHOT_PATH"] {
            await render(host)
            try writeSnapshot(host, to: path)
        }

        await model.trashRecords([textOnly.id])
        await render(host)
        XCTAssertNil(model.selectedSnapshot)
        XCTAssertFalse(model.playback.isLoaded)
        XCTAssertEqual(model.trashedSessions.map(\.id), [textOnly.id])
        await model.restoreRecords([textOnly.id])
        await render(host)
        XCTAssertTrue(model.trashedSessions.isEmpty)

        await model.mergeRecords([audio.id, textOnly.id], title: "합친 화면 시험")
        await render(host)
        XCTAssertEqual(model.selectedSnapshot?.session.sourceSessionIDs, [audio.id, textOnly.id])
        XCTAssertEqual(model.recordedDuration(for: try XCTUnwrap(model.selectedSessionID)), 1_000)
        XCTAssertTrue(model.playback.canPlay)
        XCTAssertFalse(model.playback.isPlaying)
        XCTAssertNil(model.errorMessage)
        model.prepareNewRecording()
        await render(host)
        XCTAssertNil(model.selectedSnapshot)
        XCTAssertTrue(model.segments.isEmpty)
        XCTAssertFalse(model.canExportTranscript)
        await model.shutdown()
    }

    private func makeReviewRecords(root: URL) throws -> (Session, Session) {
        let store = try RecorderStore(root: root)
        let audio = try store.createSession(title: "합성 음원과 일시정지")
        _ = try store.appendAudio(sessionID: audio.id, captureRunID: UUID(), sampleStart: 0,
                                  sessionStartMS: 0, samples: [Int16](repeating: 0, count: 16_000))
        try store.transition(audio.id, to: .paused, atMS: 1_000)
        try store.transition(audio.id, to: .ended, atMS: 3_000)
        let textOnly = try store.createSession(title: "음원 없는 전사")
        _ = try store.applyTranscript(TranscriptSegment(id: UUID(), sessionID: textOnly.id, sourceRunID: UUID(),
            revision: 1, orderKey: 0, startMS: 0, endMS: 2_000, text: "합성 전사만 있는 기록", state: .final))
        try store.transition(textOnly.id, to: .ended, atMS: 2_000)
        return (try store.session(audio.id), try store.session(textOnly.id))
    }

    @MainActor private func render(_ host: NSHostingView<RecorderView>) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                host.layoutSubtreeIfNeeded()
                host.displayIfNeeded()
                continuation.resume()
            }
        }
        XCTAssertGreaterThan(host.fittingSize.width, 0)
    }

    @MainActor private func writeSnapshot(_ host: NSHostingView<RecorderView>, to path: String) throws {
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
    }

    @MainActor func testResumeNeedsExistingRecordAndSelectedDevice() throws {
        #if RECORDER_UI_TESTING
        let model = CaptureSessionController(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        model.showSyntheticUIState(.paused, tick: 1)
        XCTAssertFalse(model.canResume)
        model.selectedDeviceID = "synthetic-test-device"
        XCTAssertTrue(model.canResume)
        model.showSyntheticUIState(.interrupted, tick: 1)
        XCTAssertTrue(model.canResume)
        model.showSyntheticUIState(.ended, tick: 1)
        XCTAssertTrue(model.canResume)
        XCTAssertFalse(model.canStart, "Starting a separate record requires a new draft")
        model.prepareNewRecording()
        XCTAssertNil(model.captureState)
        XCTAssertTrue(model.segments.isEmpty)
        XCTAssertEqual(model.title, "새 녹음")
        XCTAssertTrue(model.canStart)
        XCTAssertFalse(model.canResume, "A new draft has no existing session to resume")
        model.showSyntheticUIState(.recording, tick: 1)
        XCTAssertFalse(model.canResume)
        #else
        throw XCTSkip("Enable RECORDER_UI_TESTING for presentation fixtures")
        #endif
    }

    @MainActor func testHostedRecordingStateChanges() async throws {
        #if RECORDER_UI_TESTING
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("recorder-ui-\(UUID())")
        let model = CaptureSessionController(root: root)
        var overlayChanges = 0
        let host = NSHostingView(rootView: RecorderView(model: model, setOverlayVisible: { _ in overlayChanges += 1 }))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 760),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        // AppKit rendering after an async suspension exercises the crash report's entry path.
        // Force layout in each state instead of just constructing an unevaluated View value.
        let states: [CaptureState?] = [nil, .recording, .paused, .recording, .interrupted, .ended]
        for tick in 0..<120 {
            model.showSyntheticUIState(states[(tick / 2) % states.count], tick: tick)
            try await Task.sleep(for: .milliseconds(10))
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async {
                    // Render from an AppKit/main-queue callback, outside the test's Swift task.
                    host.layoutSubtreeIfNeeded()
                    host.displayIfNeeded()
                    continuation.resume()
                }
            }
            XCTAssertEqual(model.captureState, states[(tick / 2) % states.count])
            XCTAssertGreaterThan(host.fittingSize.width, 0)
        }
        XCTAssertGreaterThan(overlayChanges, 50, "The hosted view must actually observe state changes")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), "UI test must not open a recording store")
        #else
        throw XCTSkip("Run with -Xswiftc -DRECORDER_UI_TESTING to exercise synthetic hosted UI states without microphone access")
        #endif
    }
}

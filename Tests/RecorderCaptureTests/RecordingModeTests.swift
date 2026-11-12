import Foundation
import XCTest
import RecorderCore
@testable import RecorderCapture

final class RecordingModeTests: XCTestCase {
    @MainActor func testReloadSelectsLastCaptureModeWithoutStartingCapture() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("recording-mode-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let session: Session
        do {
            let store = try RecorderStore(root: root)
            let first = try store.createSession(title: "합성 온라인 회의")
            try store.recordCaptureRun(sessionID: first.id, runID: UUID(), deviceID: "old-mic", sampleRate: 48_000, offsetMS: 0)
            try store.recordCaptureRun(sessionID: first.id, runID: UUID(),
                deviceID: RecordingMode.onlineMeeting.sourceID(microphoneID: "test-mic"), sampleRate: 48_000, offsetMS: 100)
            try store.transition(first.id, to: .ended, atMS: 200)
            session = try store.session(first.id)
        }
        let model = CaptureSessionController(root: root)
        await model.initialize()
        XCTAssertEqual(model.recordingMode, .microphone)
        await model.selectSession(session)
        XCTAssertEqual(model.recordingMode, .onlineMeeting)
        XCTAssertFalse(model.isActive)
        XCTAssertEqual(model.systemLevel, 0)
        XCTAssertEqual(model.microphoneLevel, 0)
        XCTAssertEqual(model.captureState, .ended)
        XCTAssertFalse(model.canResume, "Selection must not pick or open a microphone automatically")
        await model.shutdown()
    }

    func testLatestMicrophoneRunAndLegacyRecordsRestoreMicrophoneMode() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("legacy-mode-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "합성 대면 기록")
        XCTAssertEqual(RecordingMode.restored(from: try store.snapshot(session.id)), .microphone)
        try store.recordCaptureRun(sessionID: session.id, runID: UUID(), deviceID: "online-meeting:test-mic", sampleRate: 48_000, offsetMS: 0)
        try store.recordCaptureRun(sessionID: session.id, runID: UUID(), deviceID: "test-mic", sampleRate: 44_100, offsetMS: 100)
        XCTAssertEqual(RecordingMode.restored(from: try store.snapshot(session.id)), .microphone)
    }
}

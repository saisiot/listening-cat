import Foundation
import RecorderCore
import XCTest
@testable import RecorderCapture

final class TranscriptionEngineTests: XCTestCase {
    @MainActor func testEngineChoicePersistsAndKeepsPreviousWhisperModel() throws {
        #if RECORDER_UI_TESTING
        let suite = "engine-choice-\(UUID())"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let model = CaptureSessionController(root: root, preferences: preferences)
        XCTAssertEqual(model.transcriptionEngine, .whisper)
        model.showSyntheticUIState(nil, tick: 1)
        model.selectWhisperModel(.largeV3Q5)
        model.selectTranscriptionEngine(.appleSpeech)
        XCTAssertEqual(model.transcriptionDisplayName, "Apple SpeechAnalyzer")
        let reopened = CaptureSessionController(root: root, preferences: preferences)
        XCTAssertEqual(reopened.transcriptionEngine, .appleSpeech)
        XCTAssertEqual(reopened.whisperModel, .largeV3Q5)
        reopened.showSyntheticUIState(nil, tick: 1)
        reopened.selectTranscriptionEngine(.whisper)
        XCTAssertEqual(reopened.transcriptionDisplayName, WhisperModel.largeV3Q5.name)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        #else
        throw XCTSkip("Presentation fixtures require RECORDER_UI_TESTING")
        #endif
    }

    @MainActor func testEngineAndModelCannotChangeDuringRecordingPauseOrDictation() throws {
        #if RECORDER_UI_TESTING
        let suite = "engine-lock-\(UUID())"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = CaptureSessionController(root: FileManager.default.temporaryDirectory.appendingPathComponent(suite), preferences: preferences)
        for state in [CaptureState.recording, .paused] {
            model.showSyntheticUIState(state, tick: 1)
            model.selectTranscriptionEngine(.appleSpeech)
            model.selectWhisperModel(.small)
            XCTAssertEqual(model.transcriptionEngine, .whisper)
            XCTAssertEqual(model.whisperModel, .turboQ8)
        }
        model.showSyntheticUIState(nil, tick: 1)
        XCTAssertTrue(model.acquireDictationInput())
        model.selectTranscriptionEngine(.appleSpeech)
        XCTAssertEqual(model.transcriptionEngine, .whisper)
        model.releaseDictationInput()
        model.selectTranscriptionEngine(.appleSpeech)
        XCTAssertEqual(model.transcriptionEngine, .appleSpeech)
        #else
        throw XCTSkip("Presentation fixtures require RECORDER_UI_TESTING")
        #endif
    }

    func testAppleRecordingMetadataDoesNotClaimWhisperOrAnInventedModelHash() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("apple-metadata-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "합성 Apple 엔진 메타데이터")
        let writer = RecordingWriter(store: store, sessionID: session.id, deviceID: "synthetic",
            originHostSeconds: 100, transcriptionEngine: .appleSpeech)
        XCTAssertTrue(writer.offer(.init(samples: [Float](repeating: 0, count: 8_000),
                                        sampleRate: 16_000, hostTimeSeconds: 100)))
        try await writer.finishAudio(atMS: 500, to: .ended)
        try await writer.finishTranscription(processed: true)
        let event = try XCTUnwrap(store.snapshot(session.id).events.first { $0.kind == "transcription.model" })
        let metadata = try JSONDecoder().decode([String: String].self, from: Data(event.payloadJSON.utf8))
        XCTAssertEqual(metadata["engine"], "apple-speech-analyzer")
        XCTAssertEqual(metadata["modelID"], "ko-KR")
        XCTAssertNil(metadata["modelSHA256"])
    }
}

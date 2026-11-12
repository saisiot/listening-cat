import XCTest
import RecorderCore
@testable import RecorderCapture

final class AudioImportControllerTests: XCTestCase {
    @MainActor func testImportNeedsNoMicrophoneAndLoadsSavedTranscript() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("import-controller-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = CaptureSessionController(root: root)
        await model.initialize()
        model.selectedDeviceID = ""
        let source = root.appendingPathComponent("테스트 음성.wav")
        try WaveFile.encode(samples: .init(repeating: 0, count: 16_000), sampleRate: 16_000, channels: 1).write(to: source)
        XCTAssertTrue(model.canImportAudio)
        await model.importAudio(from: source, using: { url, store, company, project, update in
            try await AudioFileImport.run(url: url, store: store, companyID: company, projectID: project, onUpdate: update,
                transcribe: { _, result, progress in
                    progress(0.42)
                    result(.init(startMS: 0, endMS: 1_000, text: "합성 전사", isFinal: true))
                })
        })
        XCTAssertEqual(model.importStatus?.percent, 100)
        XCTAssertEqual(model.importStatus?.isRunning, false)
        XCTAssertEqual(model.title, "테스트 음성")
        XCTAssertEqual(model.segments.map(\.text), ["합성 전사"])
        XCTAssertEqual(model.sessions.count, 1)
        XCTAssertTrue(model.playback.canPlay)
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.errorMessage)
        model.prepareNewRecording()
        XCTAssertNil(model.importStatus)
        await model.shutdown()
    }

    @MainActor func testCancellationRetainsAudioAndUnlocksControls() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cancel-controller-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = CaptureSessionController(root: root)
        await model.initialize()
        let source = root.appendingPathComponent("취소 시험.wav")
        try WaveFile.encode(samples: .init(repeating: 0, count: 16_000), sampleRate: 16_000, channels: 1).write(to: source)
        let entered = expectation(description: "Transcription started")
        let task = Task { @MainActor in
            await model.importAudio(from: source, using: { url, store, company, project, update in
                try await AudioFileImport.run(url: url, store: store, companyID: company, projectID: project, onUpdate: update,
                    transcribe: { _, _, progress in
                        progress(0.42); entered.fulfill()
                        try await Task.sleep(for: .seconds(60))
                    })
            })
        }
        await fulfillment(of: [entered], timeout: 5)
        XCTAssertFalse(model.canImportAudio)
        XCTAssertFalse(model.canStart)
        model.cancelAudioImport()
        await task.value
        XCTAssertEqual(model.importStatus?.isRunning, false)
        XCTAssertLessThan(model.importStatus?.percent ?? 100, 100)
        XCTAssertEqual(model.sessions.count, 1)
        XCTAssertEqual(model.selectedSnapshot?.session.transcriptionState, "failed")
        XCTAssertTrue(model.playback.canPlay)
        XCTAssertTrue(model.canImportAudio)
        XCTAssertNil(model.errorMessage)
        await model.shutdown()
    }
}

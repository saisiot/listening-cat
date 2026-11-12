import XCTest
import AVFoundation
import Foundation
import RecorderCore
@testable import RecorderCapture

/// Opt-in, installed-model-only test. Default swift test never requests microphone or downloads assets.
final class LocalSpeechIntegrationTests: XCTestCase, @unchecked Sendable {
    func testExplicitSyntheticFileThroughWriterSpeechAndStore() async throws {
        guard let path = ProcessInfo.processInfo.environment["RECORDER_SYNTHETIC_FIXTURE"] else {
            throw XCTSkip("Set RECORDER_SYNTHETIC_FIXTURE to an explicitly prepared synthetic AIFF/WAV for the local-model integration test")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath:path))
        // Whitelist the generated fixture measured in the repository evidence; don't inadvertently read real recordings.
        guard WaveFile.sha256(data) == "1bf98f1c929231c57afdd7a201d255b93dfa38e08a2bfcc97a5ccb5dde2fc507" else {
            throw XCTSkip("Fixture hash differs from the explicitly reviewed synthetic voice fixture")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("speech-integration-\(UUID())")
        defer { try? FileManager.default.removeItem(at:root) }
        let store = try RecorderStore(root:root)
        let session = try store.createSession(title:"합성 음성 통합 시험")
        let file = try AVAudioFile(forReading:URL(fileURLWithPath:path))
        let rate = file.processingFormat.sampleRate
        XCTAssertEqual(file.processingFormat.channelCount,1)
        let writer = RecordingWriter(store:store,sessionID:session.id,deviceID:"synthetic-fixture",originHostSeconds:100,
            transcriptionEngine: .appleSpeech,
            onStorageFailure:{ XCTFail($0) },onTranscriptFailure:{ XCTFail($0) })
        let speech = RecordingSpeechStream(engine: .appleSpeech, model: .turboQ8)
        try await speech.start(sampleRate:rate,onResult:{ writer.receiveTranscript($0) },onFailure:{ XCTFail($0) })
        let clock = ContinuousClock(); let began = clock.now
        var position: Int64 = 0
        do {
            while file.framePosition < file.length {
                let count = AVAudioFrameCount(min(1024,file.length - file.framePosition))
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:count))
                try file.read(into:buffer,frameCount:count)
                let channel = try XCTUnwrap(buffer.floatChannelData?[0])
                let samples = Array(UnsafeBufferPointer(start:channel,count:Int(buffer.frameLength)))
                let frame = CapturedAudioFrame(samples:samples,sampleRate:rate,hostTimeSeconds:100 + Double(position)/rate)
                position += Int64(buffer.frameLength)
                try await clock.sleep(until:began.advanced(by:.seconds(Double(position)/rate)))
                XCTAssertTrue(writer.offer(frame)); XCTAssertTrue(speech.offer(samples:samples))
            }
            try await writer.finishAudio(atMS:Int64(Double(position)*1000/rate),to:.ended)
            try await speech.finish()
            try await writer.finishTranscription(processed:true)
        } catch { await speech.cancel(); throw error }
        let snapshot = try store.snapshot(session.id)
        XCTAssertEqual(snapshot.audio.reduce(0) { $0 + $1.sampleCount },file.length)
        XCTAssertEqual(snapshot.audio.count,17)
        XCTAssertEqual(snapshot.session.captureState,.ended)
        XCTAssertEqual(snapshot.session.transcriptionState,"processed")
        XCTAssertFalse(snapshot.segments.isEmpty)
        XCTAssertTrue(snapshot.segments.allSatisfy { $0.state == .final })
        XCTAssertEqual(snapshot.segments.first?.startMS,0)
        XCTAssertEqual(snapshot.segments.last?.endMS,32_492)
        XCTAssertGreaterThan(snapshot.events.filter { $0.kind == "transcript.upsert" }.count,10)
        for chunk in snapshot.audio {
            XCTAssertEqual(WaveFile.sha256(try Data(contentsOf:root.appendingPathComponent(chunk.relativePath))),chunk.sha256)
        }
    }
}

import AVFoundation
import Foundation
import XCTest
import RecorderCore
@testable import RecorderCapture

/// Uses only the existing whitelisted synthetic speech; never opens microphone or system capture.
final class OnlineSpeechIntegrationTests: XCTestCase, @unchecked Sendable {
    func testAlternatingMicrophoneAndSystemSpeechThroughMixerWriterAndLocalModel() async throws {
        guard let path = ProcessInfo.processInfo.environment["RECORDER_SYNTHETIC_FIXTURE"] else {
            throw XCTSkip("Set RECORDER_SYNTHETIC_FIXTURE to the approved synthetic speech fixture")
        }
        let url = URL(fileURLWithPath: path)
        guard WaveFile.sha256(try Data(contentsOf: url)) == "1bf98f1c929231c57afdd7a201d255b93dfa38e08a2bfcc97a5ccb5dde2fc507" else {
            throw XCTSkip("Only the approved synthetic speech fixture is allowed")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("online-speech-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "합성 양쪽 음성 전사")
        let file = try AVAudioFile(forReading: url)
        let sourceRate = file.processingFormat.sampleRate
        let writer = RecordingWriter(store: store, sessionID: session.id, deviceID: "online-meeting:synthetic",
            originHostSeconds: 100, fileFormat: .opus, onStorageFailure: { XCTFail($0) }, onTranscriptFailure: { XCTFail($0) })
        let speech = LocalSpeechStream()
        try await speech.start(sampleRate: AlignedAudioMixer.sampleRate,
            onResult: { writer.receiveTranscript($0) }, onFailure: { XCTFail($0) })
        let mixer = AlignedAudioMixer(output: { frame in
            XCTAssertTrue(writer.offer(frame))
            XCTAssertTrue(speech.offer(samples: frame.samples))
        }, failure: { XCTFail($0) })
        let clock = ContinuousClock(), began = ContinuousClock.now
        var position: Int64 = 0
        do {
            while file.framePosition < file.length {
                let count = AVAudioFrameCount(min(1_024, file.length - file.framePosition))
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count))
                try file.read(into: buffer, frameCount: count)
                let data = try XCTUnwrap(buffer.floatChannelData?[0])
                let samples = Array(UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
                let silence = [Float](repeating: 0, count: samples.count)
                let time = 100 + Double(position) / sourceRate
                // Move the same utterance between inputs every four seconds. Combined waveform
                // stays intact, while transcription must include speech carried by both sources.
                let microphoneSpeaking = (Int(Double(position) / sourceRate) / 4).isMultiple(of: 2)
                let mic = CapturedAudioFrame(samples: microphoneSpeaking ? samples : silence, sampleRate: sourceRate, hostTimeSeconds: time)
                let system = CapturedAudioFrame(samples: microphoneSpeaking ? silence : samples, sampleRate: sourceRate, hostTimeSeconds: time)
                position += Int64(buffer.frameLength)
                try await clock.sleep(until: began.advanced(by: .seconds(Double(position) / sourceRate)))
                // Exercise both arrival orders under the alignment look-ahead.
                if microphoneSpeaking { mixer.acceptMicrophone(mic); mixer.acceptSystem(system) }
                else { mixer.acceptSystem(system); mixer.acceptMicrophone(mic) }
            }
            mixer.finish()
            let durationMS = Int64(Double(position) * 1_000 / sourceRate)
            try await writer.finishAudio(atMS: durationMS, to: .ended)
            try await speech.finish()
            try await writer.finishTranscription(processed: true)
        } catch { await speech.cancel(); throw error }
        let snapshot = try store.snapshot(session.id)
        let expectedFrames = Int64((Double(file.length) * AlignedAudioMixer.sampleRate / sourceRate).rounded(.up))
        XCTAssertEqual(snapshot.audio.reduce(0) { $0 + $1.sampleCount }, expectedFrames)
        XCTAssertTrue(snapshot.audio.allSatisfy { $0.sampleRate == 48_000 && $0.verifiedAudioFormat == .opus })
        XCTAssertEqual(snapshot.session.captureState, .ended)
        XCTAssertEqual(snapshot.session.transcriptionState, "processed")
        XCTAssertFalse(snapshot.segments.isEmpty)
        XCTAssertTrue(snapshot.segments.allSatisfy { $0.state == .final })
        XCTAssertGreaterThan(snapshot.segments.last?.endMS ?? 0, 28_000)
        XCTAssertEqual(snapshot.recordedDurationMS, 32_492, accuracy: 2)
    }
}

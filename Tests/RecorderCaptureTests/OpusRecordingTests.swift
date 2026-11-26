import AVFoundation
import XCTest
import RecorderCapture
import RecorderCore

final class OpusRecordingTests: XCTestCase, @unchecked Sendable {
    func testQueuedNativeRateAudioWritesDecodableOpusAndPreservesShortTail() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecorderStore(root: root)

        for rate in [44_100, 48_000] {
            let session = try store.createSession(title: "Synthetic \(rate) Hz", recordingFileFormat: .opus)
            let writer = RecordingWriter(store: store, sessionID: session.id, deviceID: "synthetic",
                                         originHostSeconds: 100, fileFormat: .opus)
            let tailFrames = rate * 37 / 1_000
            offerTone(to: writer, rate: rate, frameCount: rate * 6 + tailFrames, startHostSeconds: 100)
            try await writer.finishAudio(atMS: 6_037, to: .ended)

            let snapshot = try store.snapshot(session.id)
            XCTAssertEqual(snapshot.audio.map(\.sampleRate), [rate, rate, rate, rate])
            XCTAssertEqual(snapshot.audio.map(\.sampleCount), Array(repeating: Int64(rate * 2), count: 3) + [Int64(tailFrames)])
            XCTAssertEqual(snapshot.audio.map(\.sessionStartMS), [0, 2_000, 4_000, 6_000])
            XCTAssertEqual(snapshot.recordedDurationMS, 6_000 + Int64(tailFrames * 1_000 / rate))

            for chunk in snapshot.audio {
                let audio = try openOpus(chunk, at: root)
                let expectedFrames = (chunk.sampleCount * 48_000 + Int64(rate / 2)) / Int64(rate)
                XCTAssertEqual(audio.length, expectedFrames)
            }
            let tail = try openOpus(XCTUnwrap(snapshot.audio.last), at: root)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: tail.processingFormat,
                                                       frameCapacity: AVAudioFrameCount(tail.length)))
            try tail.read(into: buffer)
            XCTAssertEqual(Int64(buffer.frameLength), tail.length)
            let samples = try XCTUnwrap(buffer.floatChannelData?[0])
            let decoded = UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength))
            let lastTenMS = decoded.suffix(480)
            let power = lastTenMS.reduce(0.0) { $0 + Double($1) * Double($1) } / 480
            XCTAssertGreaterThan(power.squareRoot(), 0.05, "The end of the \(rate) Hz tail must contain the tone")
        }
    }

    func testOneFrameThatCannotBeResampledNotifiesAndSavesWAV() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "Synthetic encoder fallback")
        let fallback = expectation(description: "WAV fallback")
        let writer = RecordingWriter(store: store, sessionID: session.id, deviceID: "synthetic",
                                     originHostSeconds: 100, fileFormat: .opus, onOpusFallback: { fallback.fulfill() })
        XCTAssertTrue(writer.offer(CapturedAudioFrame(samples: [0.1], sampleRate: 192_000, hostTimeSeconds: 100)))
        try await writer.finishAudio(atMS: 0, to: .ended)
        await fulfillment(of: [fallback], timeout: 1)
        let snapshot = try store.snapshot(session.id)
        XCTAssertEqual(snapshot.session.captureState, .ended)
        XCTAssertEqual(snapshot.audio.map(\.verifiedAudioFormat), [.wav])
        XCTAssertEqual(snapshot.audio.map(\.sampleCount), [1])
    }

    func testPauseAndResumeKeepSessionOpusPreference() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "Synthetic pause and resume", recordingFileFormat: .opus)
        let first = RecordingWriter(store: store, sessionID: session.id, deviceID: "synthetic",
                                    originHostSeconds: 100, fileFormat: .opus)
        offerTone(to: first, rate: 44_100, frameCount: 4_410, startHostSeconds: 100)
        try await first.finishAudio(atMS: 100, to: .paused)
        let paused = try store.session(session.id)
        XCTAssertEqual(paused.captureState, .paused)
        XCTAssertEqual(paused.recordingFileFormat, .opus)

        try store.transition(session.id, to: .recording, atMS: 1_000)
        let resumed = RecordingWriter(store: store, sessionID: session.id, deviceID: "synthetic",
                                      originHostSeconds: 100, minimumOffsetMS: 1_000,
                                      fileFormat: try XCTUnwrap(paused.recordingFileFormat))
        offerTone(to: resumed, rate: 48_000, frameCount: 4_800, startHostSeconds: 101)
        try await resumed.finishAudio(atMS: 1_100, to: .ended)

        let snapshot = try store.snapshot(session.id)
        XCTAssertEqual(snapshot.session.recordingFileFormat, .opus)
        XCTAssertEqual(snapshot.session.captureState, .ended)
        XCTAssertEqual(snapshot.audio.map(\.sessionStartMS), [0, 1_000])
        XCTAssertEqual(Set(snapshot.audio.map(\.captureRunID)).count, 2)
        XCTAssertEqual(snapshot.recordedDurationMS, 200)
        XCTAssertTrue(snapshot.gaps.contains { $0.kind == "pause" && $0.startMS == 100 && $0.endMS == 1_000 })
        for chunk in snapshot.audio {
            XCTAssertEqual(try openOpus(chunk, at: root).length, 4_800)
        }
    }

    @MainActor func testRecordingFormatDefaultsToOpusAndChoicePersists() async throws {
        let suite = "opus-recording-tests-\(UUID())"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = CaptureSessionController(root: root, preferences: preferences)
        XCTAssertEqual(model.recordingFileFormat, .opus)
        await model.initialize()
        XCTAssertTrue(model.canChangeRecordingFileFormat)
        model.selectRecordingFileFormat(.wav)
        XCTAssertEqual(model.recordingFileFormat, .wav)
        await model.shutdown()

        let reopened = CaptureSessionController(root: root, preferences: preferences)
        XCTAssertEqual(reopened.recordingFileFormat, .wav)
        await reopened.initialize()
        reopened.selectRecordingFileFormat(.opus)
        await reopened.shutdown()
        XCTAssertEqual(CaptureSessionController(root: root, preferences: preferences).recordingFileFormat, .opus)
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("opus-recording-tests-\(UUID())")
    }

    private func offerTone(to writer: RecordingWriter, rate: Int, frameCount: Int, startHostSeconds: Double) {
        for start in stride(from: 0, to: frameCount, by: 8_192) {
            let samples = (start..<min(start + 8_192, frameCount)).map {
                0.25 * Float(sin(2 * .pi * 440 * Double($0) / Double(rate)))
            }
            XCTAssertTrue(writer.offer(CapturedAudioFrame(samples: samples, sampleRate: Double(rate),
                                                           hostTimeSeconds: startHostSeconds + Double(start) / Double(rate))))
        }
    }

    private func openOpus(_ chunk: AudioChunk, at root: URL) throws -> AVAudioFile {
        let url = root.appendingPathComponent(chunk.relativePath)
        XCTAssertEqual(url.pathExtension, "caf")
        XCTAssertEqual(chunk.verifiedAudioFormat, .opus)
        let audio = try AVAudioFile(forReading: url)
        XCTAssertEqual(audio.fileFormat.streamDescription.pointee.mFormatID, kAudioFormatOpus)
        XCTAssertEqual(audio.processingFormat.sampleRate, 48_000)
        return audio
    }
}

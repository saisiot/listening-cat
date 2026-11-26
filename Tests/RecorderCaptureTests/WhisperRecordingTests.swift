import AVFoundation
import Foundation
import RecorderCore
import XCTest
@testable import RecorderCapture

private final class WhisperUpdates: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [LocalSpeechUpdate] = []
    var results: [LocalSpeechUpdate] { lock.withLock { values } }
    func append(_ value: LocalSpeechUpdate) { lock.withLock { values.append(value) } }
}
final class WhisperRecordingTests: XCTestCase {
    func testChunkerKeepsEverySampleAcrossContinuousSpeechAndFinalTail() throws {
        var chunker = WhisperAudioChunker(sampleRate: 16_000)
        let total = 16_000 * 67 + 311
        var inputCount = 0, outputCount = 0
        while inputCount < total {
            let count = min(4096, total - inputCount)
            try chunker.append([Float](repeating: 0.1, count: count)); inputCount += count
            while let chunk = chunker.next(final: false) {
                XCTAssertEqual(chunk.offset, Int64(outputCount)); XCTAssertLessThanOrEqual(chunk.samples.count, 400_000)
                XCTAssertTrue(chunk.samples.allSatisfy { $0 == 0.1 }); outputCount += chunk.samples.count
            }
        }
        while let chunk = chunker.next(final: true) { XCTAssertEqual(chunk.offset, Int64(outputCount)); outputCount += chunk.samples.count }
        XCTAssertEqual(outputCount, total)
        XCTAssertNil(chunker.next(final: true))
    }
    func testChunkerCutsAtQuietTailInsteadOfWaitingForMaximum() throws {
        var chunker = WhisperAudioChunker(sampleRate: 16_000)
        try chunker.append([Float](repeating: 0.1, count: 16_000 * 6))
        XCTAssertNil(chunker.next(final: false))
        try chunker.append([Float](repeating: 0, count: 8_000))
        let chunk = try XCTUnwrap(chunker.next(final: false))
        XCTAssertEqual(chunk.samples.count, 104_000)
        XCTAssertNil(chunker.next(final: true))
    }
    func testChunkerHasBoundedWindowsAcrossAnHourOfSilentAudio() throws {
        var chunker = WhisperAudioChunker(sampleRate: 8_000)
        var count = 0
        for _ in 0..<3600 {
            try chunker.append([Float](repeating: 0, count: 8_000))
            while let chunk = chunker.next(final: false) { XCTAssertEqual(chunk.offset, Int64(count)); count += chunk.samples.count }
        }
        while let chunk = chunker.next(final: true) { count += chunk.samples.count }
        XCTAssertEqual(count, 3600 * 8_000)
    }
    func testNativeTimestampsRemainOnOriginalTimelineIncludingSilence() throws {
        let decoded = WhisperDecodedChunk(text: "확인", segments: [.init(startMS: 2400, endMS: 4000, text: "확인")])
        let result = try decoded.updates(offsetMS: 25_000, durationMS: 6000)
        XCTAssertEqual(result[0].startMS, 27_400); XCTAssertEqual(result[0].endMS, 29_000)
        XCTAssertTrue(result[0].isFinal)
        XCTAssertThrowsError(try WhisperDecodedChunk(text: "잘못된 시각", segments: [.init(startMS: 0, endMS: 99999, text: "오류")]).updates(offsetMS: 0, durationMS: 1000))
    }
    private func fakeWorker(delay: Bool = false) throws -> (URL, WhisperWorker) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("whisper-stream-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let helper = root.appendingPathComponent("helper")
        let script = """
        #!/usr/bin/python3
        import json,struct,sys,time
        def reply(value):
            data=json.dumps(value).encode(); sys.stdout.buffer.write(struct.pack('<I',len(data))+data); sys.stdout.buffer.flush()
        reply({'ready':True})
        n=0
        while True:
            size=sys.stdin.buffer.read(4)
            if not size: break
            count=struct.unpack('<I',size)[0]
            data=sys.stdin.buffer.read(count)
            if len(data)!=count: sys.exit(1)
            \(delay ? "time.sleep(30)" : "pass")
            n+=1
            reply({'text':str(n),'segments':[{'startMS':0,'endMS':count//64,'text':str(n)}]})
        """
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let model = root.appendingPathComponent("model"); try Data([0]).write(to: model)
        return (root, WhisperWorker(model: model, helper: helper))
    }
    func testResidentWorkerAndStreamDrainSeveralChunksAndShortTail() async throws {
        let (root, worker) = try fakeWorker(); defer { try? FileManager.default.removeItem(at: root) }
        let updates = WhisperUpdates(), stream = WhisperSpeechStream(worker: worker)
        try await stream.start(sampleRate: 16_000, onResult: { updates.append($0) }, onFailure: { _ in XCTFail("Unexpected failure") })
        for _ in 0..<52 { XCTAssertTrue(stream.offer(samples: [Float](repeating: 0.1, count: 16_000))) }
        try await stream.finish()
        XCTAssertEqual(updates.results.map(\.text), ["1", "2", "3"], "A resident helper must not restart its request counter")
        XCTAssertEqual(updates.results.map(\.startMS), [0, 25_000, 50_000])
        XCTAssertEqual(updates.results.last?.endMS, 52_000)
        XCTAssertEqual(stream.pendingMS, 0)
        XCTAssertFalse(stream.offer(samples: [0]))
    }
    func testBacklogIsBoundedAndCancellationUnblocksInference() async throws {
        let (root, worker) = try fakeWorker(delay: true); defer { try? FileManager.default.removeItem(at: root) }
        let updates = WhisperUpdates(), stream = WhisperSpeechStream(worker: worker)
        try await stream.start(sampleRate: 16_000, onResult: { updates.append($0) }, onFailure: { _ in })
        var rejected = false
        for _ in 0..<110 {
            if !stream.offer(samples: [Float](repeating: 0.1, count: 16_000)) { rejected = true; break }
        }
        XCTAssertTrue(rejected)
        await stream.cancel()
        do { try await stream.finish(); XCTFail("Backlog/cancellation must not report success") } catch { }
        XCTAssertTrue(updates.results.isEmpty)
    }
    @MainActor func testModelSelectionPersistsButCannotChangeDuringActiveInput() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("whisper-selection-\(UUID())")
        let suite = "whisper-selection-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let model = CaptureSessionController(root: root, preferences: defaults)
        await model.initialize()
        XCTAssertEqual(model.whisperModel, .turboQ8)
        model.selectWhisperModel(.largeV3)
        XCTAssertEqual(defaults.string(forKey: "whisperModel"), "largeV3")
        XCTAssertTrue(model.acquireDictationInput())
        model.selectWhisperModel(.small)
        XCTAssertEqual(model.whisperModel, .largeV3)
        model.releaseDictationInput()
        model.selectWhisperModel(.turboQ8)
        await model.shutdown()
    }
    func testModelProvenanceIsRetainedWithTranscriptSourceRun() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("whisper-model-event-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecorderStore(root: root), id = try store.createSession(title: "모델 기록").id, run = UUID()
        try store.recordTranscriptionModel(sessionID: id, sourceRunID: run, modelID: WhisperModel.turboQ8.rawValue, modelSHA256: WhisperModel.turboQ8.sha256, offsetMS: 1000)
        let event = try XCTUnwrap(store.snapshot(id).events.first { $0.kind == "transcription.model" })
        XCTAssertEqual(event.entityID, run.uuidString)
        XCTAssertTrue(event.payloadJSON.contains(WhisperModel.turboQ8.sha256))
    }
    func testInstalledWhisperStreamAndFileOnSyntheticFixture() async throws {
        guard let helperPath = ProcessInfo.processInfo.environment["RECORDER_WHISPER_HELPER"],
              let fixturePath = ProcessInfo.processInfo.environment["RECORDER_WHISPER_FIXTURE"] else { throw XCTSkip("Opt-in synthetic Whisper integration") }
        let helper = URL(fileURLWithPath: helperPath), url = URL(fileURLWithPath: fixturePath)
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        let streamResults = WhisperUpdates(), fileResults = WhisperUpdates()
        let stream = WhisperSpeechStream(model: .turboQ8, helper: helper)
        try await stream.start(sampleRate: file.processingFormat.sampleRate, onResult: { streamResults.append($0) }, onFailure: { _ in XCTFail("Native stream failed") })
        for start in stride(from: 0, to: samples.count, by: 4096) { XCTAssertTrue(stream.offer(samples: Array(samples[start..<min(start+4096,samples.count)]))) }
        try await stream.finish()
        try await AudioFileTranscriber.transcribe(url: url, model: .turboQ8, helper: helper, onResult: { fileResults.append($0) }, onProgress: { _ in })
        XCTAssertTrue(streamResults.results.map(\.text).joined().contains("화요일"))
        XCTAssertEqual(streamResults.results.map(\.text), fileResults.results.map(\.text))
        XCTAssertTrue(streamResults.results.allSatisfy { $0.startMS >= 0 && $0.endMS <= Int64(Double(samples.count) / file.processingFormat.sampleRate * 1000) })

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("opus-file-speech-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "Synthetic Opus speech")
        let pcm = samples.map { Int16((max(-1, min(1, $0)) * 32_767).rounded()) }
        let chunk = try store.appendAudio(sessionID: session.id, captureRunID: UUID(), sampleStart: 0,
            sessionStartMS: 0, samples: pcm, sampleRate: Int(file.processingFormat.sampleRate), format: .opus)
        XCTAssertEqual(chunk.verifiedAudioFormat, .opus)
        let opusResults = WhisperUpdates()
        try await AudioFileTranscriber.transcribe(url: root.appendingPathComponent(chunk.relativePath),
            model: .turboQ8, helper: helper, onResult: { opusResults.append($0) }, onProgress: { _ in })
        XCTAssertTrue(opusResults.results.map(\.text).joined().contains("화요일"))
        XCTAssertTrue(opusResults.results.allSatisfy { $0.startMS >= 0 && $0.endMS <= chunk.durationMS })
    }
}

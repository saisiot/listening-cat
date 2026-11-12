import Foundation
import AVFoundation
import RecorderCore
import XCTest
@testable import RecorderCapture

final class DictationSessionTests: XCTestCase {
    /// Installed Apple assets only. The opt-in hash gate excludes real recordings;
    /// this feeds decoded samples without a microphone, playback, store or clipboard.
    func testExplicitSyntheticFileThroughAppleDictation() async throws {
        guard let path = ProcessInfo.processInfo.environment["RECORDER_APPLE_DICTATION_FIXTURE"] else {
            throw XCTSkip("Set RECORDER_APPLE_DICTATION_FIXTURE to the approved synthetic Korean AIFF")
        }
        let url = URL(fileURLWithPath: path)
        guard WaveFile.sha256(try Data(contentsOf: url)) == "1bf98f1c929231c57afdd7a201d255b93dfa38e08a2bfcc97a5ccb5dde2fc507" else {
            throw XCTSkip("Only the reviewed synthetic voice fixture is allowed")
        }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let rate = file.processingFormat.sampleRate
        XCTAssertEqual(file.processingFormat.channelCount, 1)
        let session = try DictationSession(engine: .appleSpeech, model: .turboQ8, sampleRate: rate)
        defer { session.cancel() }
        try await session.start(onFailure: { XCTFail($0) })
        let clock = ContinuousClock(), began = ContinuousClock.now
        var position: Int64 = 0
        while file.framePosition < file.length {
            let count = AVAudioFrameCount(min(1_024, file.length - file.framePosition))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count))
            try file.read(into: buffer, frameCount: count)
            let channel = try XCTUnwrap(buffer.floatChannelData?[0])
            let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            let frame = CapturedAudioFrame(samples: samples, sampleRate: rate,
                                          hostTimeSeconds: 100 + Double(position) / rate)
            position += Int64(buffer.frameLength)
            try await clock.sleep(until: began.advanced(by: .seconds(Double(position) / rate)))
            guard session.offer(frame) else {
                XCTFail("Apple dictation rejected real-time synthetic PCM")
                throw DictationSessionError.input
            }
        }
        let text = try await session.finish()
        XCTAssertEqual(position, file.length)
        XCTAssertEqual(session.duration, Double(file.length) / rate, accuracy: 0.001)
        XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertTrue(text.contains("녹음"), "The approved fixture contains several references to recording")
        XCTAssertTrue(text.contains("음성"), "Final Apple dictation should retain the Korean speech content")
    }

    func testAppleFinalResultReplacesVolatileRangesWithoutDuplicatingWords() async throws {
        let stream = FakeAppleDictationStream()
        let session = try DictationSession(sampleRate: 16_000, appleStream: stream)
        try await session.start(onFailure: { _ in XCTFail("Unexpected failure") })
        XCTAssertTrue(session.offer(.init(samples: [Float](repeating: 0, count: 16_000), sampleRate: 16_000, hostTimeSeconds: 0)))
        XCTAssertEqual(session.duration, 1)
        stream.send(0, 400, "오늘 회", final: false)
        stream.send(0, 500, "오늘 회의", final: false)
        stream.send(0, 500, "오늘 회의", final: true)
        stream.send(500, 800, "내용을", final: false)
        stream.send(500, 1_000, "내용을 확인합니다.", final: true)
        // A stale volatile result must not duplicate or overwrite committed text.
        stream.send(0, 500, "오늘 외이", final: false)
        let result = try await session.finish()
        XCTAssertEqual(result, "오늘 회의 내용을 확인합니다.")
        XCTAssertFalse(session.offer(.init(samples: [0], sampleRate: 16_000, hostTimeSeconds: 1)))
    }

    func testAppleIncompleteOrFailedRecognitionNeverReturnsPartialText() async throws {
        let stream = FakeAppleDictationStream()
        let session = try DictationSession(sampleRate: 16_000, appleStream: stream)
        try await session.start(onFailure: { _ in })
        stream.send(0, 500, "확정 안 된 문장", final: false)
        do { _ = try await session.finish(); XCTFail("Incomplete speech must not be delivered") }
        catch let error as DictationSessionError { XCTAssertEqual(error, .incomplete) }

        let failedStream = FakeAppleDictationStream()
        let failed = try DictationSession(sampleRate: 16_000, appleStream: failedStream)
        try await failed.start(onFailure: { _ in })
        failedStream.send(0, 500, "일부 결과", final: true)
        failedStream.fail()
        do { _ = try await failed.finish(); XCTFail("Engine failure must not deliver truncated text") }
        catch { }
    }

    func testAppleSilenceProducesNoTextAndCancellationRejectsLateResults() async throws {
        let emptyStream = FakeAppleDictationStream()
        let empty = try DictationSession(sampleRate: 16_000, appleStream: emptyStream)
        try await empty.start(onFailure: { _ in })
        let silence = try await empty.finish()
        XCTAssertEqual(silence, "")

        let stream = FakeAppleDictationStream()
        let session = try DictationSession(sampleRate: 16_000, appleStream: stream)
        try await session.start(onFailure: { _ in XCTFail("Cancelled stream must ignore callbacks") })
        session.cancel()
        stream.send(0, 500, "늦게 도착한 결과", final: true)
        stream.fail()
        do { _ = try await session.finish(); XCTFail("Cancelled results must not reach clipboard") }
        catch { }
        XCTAssertFalse(session.offer(.init(samples: [0], sampleRate: 16_000, hostTimeSeconds: 0)))
    }

    func testAppleFiveMinuteLimitRejectsExtraAudioWithoutDeliveringTruncatedResult() async throws {
        let stream = FakeAppleDictationStream()
        let session = try DictationSession(sampleRate: 8_000, appleStream: stream)
        try await session.start(onFailure: { _ in })
        for second in 0..<300 {
            XCTAssertTrue(session.offer(.init(samples: [Float](repeating: 0, count: 8_000), sampleRate: 8_000, hostTimeSeconds: Double(second))))
        }
        XCTAssertEqual(session.duration, 300)
        XCTAssertFalse(session.offer(.init(samples: [0], sampleRate: 8_000, hostTimeSeconds: 300)))
        do { _ = try await session.finish(); XCTFail("Overlong dictation must not appear complete") }
        catch { }
    }

    func testCancellationDuringApplePreparationCannotStartInputAfterwards() async throws {
        let gate = DictationTestGate()
        let stream = FakeAppleDictationStream(startGate: gate)
        let session = try DictationSession(sampleRate: 16_000, appleStream: stream)
        let start = Task { try await session.start(onFailure: { _ in }) }
        for await _ in stream.started { break }
        session.cancel()
        await gate.open()
        do { try await start.value; XCTFail("Late engine preparation must remain cancelled") }
        catch is CancellationError { }
        XCTAssertFalse(session.offer(.init(samples: [0], sampleRate: 16_000, hostTimeSeconds: 0)))
    }
}

private actor DictationTestGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false
    func wait() async {
        guard !opened else { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() { opened = true; continuation?.resume(); continuation = nil }
}

private final class FakeAppleDictationStream: AppleDictationStreaming, @unchecked Sendable {
    private let lock = NSLock()
    private var result: (@Sendable (LocalSpeechUpdate) -> Void)?
    private var failure: (@Sendable (String) -> Void)?
    private let startGate: DictationTestGate?
    let started: AsyncStream<Void>
    private let startSignal: AsyncStream<Void>.Continuation
    init(startGate: DictationTestGate? = nil) {
        self.startGate = startGate
        (started, startSignal) = AsyncStream<Void>.makeStream()
    }
    func start(sampleRate: Double, onResult: @escaping @Sendable (LocalSpeechUpdate) -> Void,
               onFailure: @escaping @Sendable (String) -> Void) async throws {
        lock.withLock { result = onResult; failure = onFailure }
        startSignal.yield(()); startSignal.finish()
        await startGate?.wait()
    }
    func offer(samples: [Float]) -> Bool { true }
    func finish() async throws {}
    func cancel() async {}
    func send(_ start: Int64, _ end: Int64, _ text: String, final: Bool) {
        let callback = lock.withLock { result }
        callback?(.init(startMS: start, endMS: end, text: text, isFinal: final))
    }
    func fail() { lock.withLock { failure }?("synthetic_error") }
}

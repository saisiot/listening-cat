import Foundation
import XCTest
@testable import RecorderCapture

final class AppleDictationRecoveryTests: XCTestCase {
    func testTransientFailureUsesFreshStreamOnceAndRejectsOldCallbacks() async throws {
        let first = RecoveryFakeStream(startError: .serviceUnavailable)
        let second = RecoveryFakeStream()
        let factory = RecoveryStreamFactory([first, second])
        let events = RecoveryEvents()
        let stream = RecoveringAppleDictationStream(retryDelay: .zero, makeStream: { factory.make() })
        try await stream.start(sampleRate: 16_000, onResult: { events.result($0.text) },
            onFailure: { _ in events.failure() }, onRetry: { events.retry() })
        first.send("stale")
        first.fail()
        second.send("current")
        XCTAssertEqual(factory.count, 2)
        XCTAssertEqual(events.retries, 1)
        XCTAssertEqual(first.cancellations, 1)
        XCTAssertEqual(events.results, ["current"])
        XCTAssertEqual(events.failures, 0)
        XCTAssertTrue(stream.offer(samples: [0]))
        XCTAssertEqual(first.offers, 0)
        XCTAssertEqual(second.offers, 1)
        await stream.cancel()
    }

    func testRepeatedTransientFailureStopsAfterTwoAttempts() async throws {
        let factory = RecoveryStreamFactory([
            RecoveryFakeStream(startError: .serviceUnavailable),
            RecoveryFakeStream(startError: .serviceUnavailable),
        ])
        let events = RecoveryEvents()
        let stream = RecoveringAppleDictationStream(retryDelay: .zero, makeStream: { factory.make() })
        do {
            try await stream.start(sampleRate: 16_000, onResult: { _ in XCTFail("No input was supplied") },
                onFailure: { _ in XCTFail("Preparation errors should be thrown") }, onRetry: { events.retry() })
            XCTFail("The second failed attempt must terminate preparation")
        } catch let failure as AppleSpeechFailure {
            XCTAssertEqual(failure, .serviceUnavailable)
        }
        XCTAssertEqual(factory.count, 2)
        XCTAssertEqual(events.retries, 1)
        XCTAssertFalse(stream.offer(samples: [0]))
    }

    func testUnsupportedPermissionAndGenericFailuresDoNotRetry() async throws {
        for failure in [AppleSpeechFailure.unsupported, .permissionDenied, .preparationFailed] {
            let factory = RecoveryStreamFactory([RecoveryFakeStream(startError: failure)])
            let stream = RecoveringAppleDictationStream(retryDelay: .zero, makeStream: { factory.make() })
            do {
                try await stream.start(sampleRate: 16_000, onResult: { _ in }, onFailure: { _ in },
                    onRetry: { XCTFail("Permanent or unclassified failures must not retry") })
                XCTFail("Preparation must report its failure")
            } catch let reported as AppleSpeechFailure {
                XCTAssertEqual(reported, failure)
            }
            XCTAssertEqual(factory.count, 1)
        }
    }

    func testCancellationDuringPreparationRejectsInputAndDoesNotRetry() async throws {
        let gate = RecoveryGate()
        let first = RecoveryFakeStream(gate: gate)
        let factory = RecoveryStreamFactory([first, RecoveryFakeStream()])
        let stream = RecoveringAppleDictationStream(retryDelay: .zero, makeStream: { factory.make() })
        let task = Task {
            try await stream.start(sampleRate: 16_000, onResult: { _ in XCTFail("Cancelled result") },
                onFailure: { _ in XCTFail("Cancelled failure") }, onRetry: { XCTFail("Cancellation must not retry") })
        }
        for await _ in first.started { break }
        XCTAssertFalse(stream.offer(samples: [0]), "Audio must not enter an unprepared engine")
        task.cancel()
        await gate.open()
        do { try await task.value; XCTFail("Cancelled preparation must fail") }
        catch is CancellationError {}
        for _ in 0..<100 {
            if first.cancellations > 0 { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertGreaterThanOrEqual(first.cancellations, 1, "Cancellation must reach the underlying engine even when the caller is cancelled")
        first.send("late")
        first.fail()
        XCTAssertEqual(factory.count, 1)
        XCTAssertEqual(first.offers, 0)
        XCTAssertFalse(stream.offer(samples: [0]))
    }

    func testCancellationDuringRetryDelayDoesNotCreateSecondStream() async throws {
        let factory = RecoveryStreamFactory([RecoveryFakeStream(startError: .serviceUnavailable), RecoveryFakeStream()])
        let (retries, signal) = AsyncStream<Void>.makeStream()
        let stream = RecoveringAppleDictationStream(retryDelay: .seconds(5), makeStream: { factory.make() })
        let task = Task {
            try await stream.start(sampleRate: 16_000, onResult: { _ in }, onFailure: { _ in },
                onRetry: { signal.yield(()); signal.finish() })
        }
        for await _ in retries { break }
        task.cancel()
        do { try await task.value; XCTFail("Cancelled delay must stop recovery") }
        catch is CancellationError {}
        XCTAssertEqual(factory.count, 1)
        XCTAssertFalse(stream.offer(samples: [0]))
    }

    func testTimeoutRecoversOnceAndLateTimedOutStreamCannotPublish() async throws {
        let gate = RecoveryGate()
        let first = RecoveryFakeStream(gate: gate)
        let second = RecoveryFakeStream()
        let factory = RecoveryStreamFactory([first, second])
        let events = RecoveryEvents()
        let stream = RecoveringAppleDictationStream(retryDelay: .zero, preparationTimeout: .milliseconds(40),
                                                    makeStream: { factory.make() })
        try await stream.start(sampleRate: 16_000, onResult: { events.result($0.text) },
            onFailure: { _ in events.failure() }, onRetry: { events.retry() })
        first.send("late while start is pending")
        first.fail()
        await gate.open()
        first.send("late after start returned")
        first.fail()
        second.send("recovered")
        XCTAssertEqual(events.results, ["recovered"])
        XCTAssertEqual(events.failures, 0)
        XCTAssertEqual(events.retries, 1)
        XCTAssertEqual(factory.count, 2)
        XCTAssertTrue(stream.offer(samples: [0]))
        await stream.cancel()
    }

    func testRuntimeFailureNeverRestartsAnUtterance() async throws {
        let first = RecoveryFakeStream()
        let factory = RecoveryStreamFactory([first, RecoveryFakeStream()])
        let events = RecoveryEvents()
        let stream = RecoveringAppleDictationStream(retryDelay: .zero, makeStream: { factory.make() })
        try await stream.start(sampleRate: 16_000, onResult: { events.result($0.text) },
            onFailure: { _ in events.failure() }, onRetry: { XCTFail("An utterance must not restart") })
        XCTAssertTrue(stream.offer(samples: [0]))
        first.fail()
        first.fail()
        first.send("after failure")
        XCTAssertEqual(events.failures, 1)
        XCTAssertTrue(events.results.isEmpty)
        XCTAssertEqual(factory.count, 1)
        XCTAssertFalse(stream.offer(samples: [0]))
        await stream.cancel()
    }

    func testFinishFailureDoesNotRetryOrReplayAudio() async throws {
        let first = RecoveryFakeStream(finishError: .serviceUnavailable)
        let factory = RecoveryStreamFactory([first, RecoveryFakeStream()])
        let stream = RecoveringAppleDictationStream(retryDelay: .zero, makeStream: { factory.make() })
        try await stream.start(sampleRate: 16_000, onResult: { _ in }, onFailure: { _ in },
            onRetry: { XCTFail("Finalization must not retry") })
        XCTAssertTrue(stream.offer(samples: [0]))
        do { try await stream.finish(); XCTFail("Finish must report its failure") }
        catch let failure as AppleSpeechFailure { XCTAssertEqual(failure, .serviceUnavailable) }
        XCTAssertEqual(factory.count, 1)
        XCTAssertEqual(first.offers, 1)
        XCTAssertFalse(stream.offer(samples: [0]))
        await stream.cancel()
    }

    func testDictationSessionPreservesTypedPreparationFailure() async throws {
        let session = try DictationSession(sampleRate: 16_000,
                                          appleStream: RecoveryFakeStream(startError: .permissionDenied))
        do { try await session.start(onFailure: { _ in }); XCTFail("Preparation must fail") }
        catch let failure as AppleSpeechFailure { XCTAssertEqual(failure, .permissionDenied) }
        XCTAssertFalse(session.offer(.init(samples: [0], sampleRate: 16_000, hostTimeSeconds: 0)))
    }
}

private actor RecoveryGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false
    func wait() async {
        guard !opened else { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() { opened = true; continuation?.resume(); continuation = nil }
}

private final class RecoveryStreamFactory: @unchecked Sendable {
    private let lock = NSLock()
    private let streams: [RecoveryFakeStream]
    private var made = 0
    init(_ streams: [RecoveryFakeStream]) { self.streams = streams }
    var count: Int { lock.withLock { made } }
    func make() -> any AppleDictationStreaming {
        lock.withLock {
            let index = made
            made += 1
            return streams[min(index, streams.count - 1)]
        }
    }
}

private final class RecoveryEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    private var failed = 0
    private var retried = 0
    var results: [String] { lock.withLock { values } }
    var failures: Int { lock.withLock { failed } }
    var retries: Int { lock.withLock { retried } }
    func result(_ text: String) { lock.withLock { values.append(text) } }
    func failure() { lock.withLock { failed += 1 } }
    func retry() { lock.withLock { retried += 1 } }
}

private final class RecoveryFakeStream: AppleDictationStreaming, @unchecked Sendable {
    private let lock = NSLock()
    private let startError: AppleSpeechFailure?
    private let finishError: AppleSpeechFailure?
    private let gate: RecoveryGate?
    private var result: (@Sendable (LocalSpeechUpdate) -> Void)?
    private var failure: (@Sendable (String) -> Void)?
    private var cancelled = 0
    private var offered = 0
    let started: AsyncStream<Void>
    private let signal: AsyncStream<Void>.Continuation
    init(startError: AppleSpeechFailure? = nil, finishError: AppleSpeechFailure? = nil, gate: RecoveryGate? = nil) {
        self.startError = startError; self.finishError = finishError; self.gate = gate
        (started, signal) = AsyncStream<Void>.makeStream()
    }
    var cancellations: Int { lock.withLock { cancelled } }
    var offers: Int { lock.withLock { offered } }
    func start(sampleRate: Double, onResult: @escaping @Sendable (LocalSpeechUpdate) -> Void,
               onFailure: @escaping @Sendable (String) -> Void) async throws {
        lock.withLock { result = onResult; failure = onFailure }
        signal.yield(()); signal.finish()
        await gate?.wait() // Deliberately ignores cancellation to exercise stale SDK replies.
        if let startError { throw startError }
    }
    func offer(samples: [Float]) -> Bool { lock.withLock { offered += 1 }; return true }
    func finish() async throws { if let finishError { throw finishError } }
    func cancel() async { lock.withLock { cancelled += 1 } }
    func send(_ text: String) { lock.withLock { result }?(.init(startMS: 0, endMS: 500, text: text, isFinal: true)) }
    func fail() { lock.withLock { failure }?("synthetic_failure") }
}

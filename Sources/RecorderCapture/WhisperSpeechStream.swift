import Foundation

/// A bounded independent transcription lane. Native inference never runs on
/// audio callbacks or MainActor. Failed/backlogged transcription cannot stop
/// the separate RecordingWriter audio lane.
public final class WhisperSpeechStream: @unchecked Sendable {
    public let model: WhisperModel
    private let worker: WhisperWorker
    private let gate = NSLock()
    private let queue = DispatchQueue(label: "recorder.whisper.stream", qos: .userInitiated)
    private var accepting = false
    private var cancelled = false
    private var failed = false
    private var started = false
    private var rate: Double = 0
    private var queuedSamples = 0
    private var acceptedSamples: Int64 = 0
    private var completedSamples: Int64 = 0
    private var chunker: WhisperAudioChunker? // queue only
    private var onResult: (@Sendable (LocalSpeechUpdate) -> Void)?
    private var onFailure: (@Sendable (String) -> Void)?
    public var pendingMS: Int64 { gate.withLock { rate > 0 ? Int64(Double(max(0, acceptedSamples - completedSamples)) * 1000 / rate) : 0 } }

    public init(model: WhisperModel = .preferred, helper: URL? = nil) {
        self.model = model; worker = WhisperWorker(model: model.location, helper: helper)
    }
    internal init(model: WhisperModel = .turboQ8, worker: WhisperWorker) { self.model = model; self.worker = worker }
    public func start(sampleRate: Double, onResult: @escaping @Sendable (LocalSpeechUpdate) -> Void,
                      onFailure: @escaping @Sendable (String) -> Void) async throws {
        try Task.checkCancellation()
        try gate.withLock {
            guard !started, !cancelled, sampleRate.isFinite, (8_000...192_000).contains(sampleRate) else { throw WhisperDictationError.input }
            started = true; rate = sampleRate; self.onResult = onResult; self.onFailure = onFailure
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async { [self] in
                    do {
                        try worker.start()
                        try gate.withLock {
                            guard !cancelled else { throw CancellationError() }
                            chunker = WhisperAudioChunker(sampleRate: sampleRate); accepting = true
                        }
                        continuation.resume()
                    } catch { worker.cancel(); continuation.resume(throwing: error) }
                }
            }
        } onCancel: { self.cancelNow() }
    }
    @discardableResult public func offer(samples: [Float]) -> Bool {
        gate.lock(); defer { gate.unlock() }
        guard accepting, !cancelled, !failed else { return false }
        // At most a minute of native-rate backlog. The source WAV remains the
        // recovery path if transcription is slower than capture for too long.
        guard !samples.isEmpty, samples.count <= 65_536,
              queuedSamples + samples.count <= Int(rate * 60) else { accepting = false; failed = true; return false }
        queuedSamples += samples.count; acceptedSamples += Int64(samples.count)
        queue.async { [self] in
            defer { gate.withLock { queuedSamples -= samples.count } }
            guard !gate.withLock({ cancelled || failed }) else { return }
            do { try chunker?.append(samples); try drain(final: false) }
            catch { fail() }
        }
        return true
    }
    private func drain(final: Bool) throws {
        while let chunk = chunker?.next(final: final) {
            guard !gate.withLock({ cancelled }) else { throw CancellationError() }
            let pcm = try WhisperDictationSession.resample(chunk.samples, from: rate)
            let decoded = try worker.decode(pcm)
            let start = Int64(Double(chunk.offset) * 1000 / rate)
            let end = Int64(Double(chunk.offset + Int64(chunk.samples.count)) * 1000 / rate)
            let updates = try decoded.updates(offsetMS: start, durationMS: end - start)
            gate.withLock {
                guard !cancelled, !failed else { return }
                for update in updates { onResult?(update) }
                completedSamples = chunk.offset + Int64(chunk.samples.count)
            }
        }
    }
    private func fail() {
        gate.withLock {
            guard !cancelled, !failed else { return }
            failed = true; accepting = false
            onFailure?("Whisper 전사가 중단됐습니다. 저장된 음원은 유지됩니다.")
        }
        worker.cancel()
    }
    public func finish() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                gate.lock(); accepting = false
                queue.async { [self] in
                    defer { worker.cancel() }
                    do {
                        guard !gate.withLock({ cancelled || failed }) else { throw WhisperDictationError.failed }
                        try drain(final: true)
                        continuation.resume()
                    } catch { fail(); continuation.resume(throwing: error) }
                }
                gate.unlock()
            }
        } onCancel: { self.cancelNow() }
    }
    public func cancel() async { cancelNow() }
    private func cancelNow() {
        gate.withLock { cancelled = true; accepting = false; onResult = nil; onFailure = nil }
        worker.cancel()
    }
}

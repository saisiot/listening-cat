import Foundation

/// Retries preparation only: no microphone input, model download, or completed
/// text is replayed. Each attempt owns a new stream and a distinct callback token.
internal final class RecoveringAppleDictationStream: AppleDictationStreaming, @unchecked Sendable {
    private enum State { case idle, preparing, listening, finishing, failed, cancelled }
    private let lock = NSLock()
    private let makeStream: @Sendable () -> any AppleDictationStreaming
    private let retryDelay: Duration
    private let preparationTimeout: Duration
    private var state: State = .idle
    private var current: (token: UUID, stream: any AppleDictationStreaming)?
    private var startupCallbackFailed = false

    init(retryDelay: Duration = .milliseconds(350), preparationTimeout: Duration = .seconds(8),
         makeStream: @escaping @Sendable () -> any AppleDictationStreaming = { LocalSpeechStream() }) {
        self.retryDelay = retryDelay
        self.preparationTimeout = preparationTimeout
        self.makeStream = makeStream
    }

    func start(sampleRate: Double, onResult: @escaping @Sendable (LocalSpeechUpdate) -> Void,
               onFailure: @escaping @Sendable (String) -> Void) async throws {
        try await start(sampleRate: sampleRate, onResult: onResult, onFailure: onFailure, onRetry: {})
    }

    func start(sampleRate: Double, onResult: @escaping @Sendable (LocalSpeechUpdate) -> Void,
               onFailure: @escaping @Sendable (String) -> Void,
               onRetry: @escaping @Sendable () -> Void) async throws {
        try lock.withLock {
            guard state == .idle else { throw CancellationError() }
            state = .preparing
        }
        do {
            try await withTaskCancellationHandler {
                for attempt in 0..<2 {
                    try Task.checkCancellation()
                    let token = UUID()
                    let stream = try lock.withLock {
                        guard state == .preparing else { throw CancellationError() }
                        let stream = makeStream()
                        current = (token, stream)
                        startupCallbackFailed = false
                        return stream
                    }
                    do {
                        try await withAsyncDeadline(timeout: preparationTimeout) { [self] in
                            try await stream.start(sampleRate: sampleRate, onResult: { [weak self] update in
                                guard self?.acceptsResults(token) == true else { return }
                                onResult(update)
                            }, onFailure: { [weak self] code in
                                guard self?.acceptFailure(token) == true else { return }
                                onFailure(code)
                            })
                        }
                        try Task.checkCancellation()
                        try lock.withLock {
                            guard state == .preparing, current?.token == token else { throw CancellationError() }
                            guard !startupCallbackFailed else { throw AppleSpeechFailure.preparationFailed }
                            state = .listening
                        }
                        return
                    } catch {
                        // Invalidate before cleanup so a timed-out SDK callback is harmless.
                        lock.withLock { if current?.token == token { current = nil } }
                        await stop(stream)
                        try Task.checkCancellation()
                        guard lock.withLock({ state == .preparing }) else { throw CancellationError() }
                        if error is CancellationError { throw error }
                        let failure = error is AsyncDeadlineError ? AppleSpeechFailure.preparationTimedOut
                            : AppleSpeechFailure.classify(error: error, fallback: .preparationFailed)
                        guard attempt == 0, failure.canRetryPreparation else { throw failure }
                        onRetry()
                        try await Task.sleep(for: retryDelay)
                    }
                }
            } onCancel: {
                Task { await self.cancel() }
            }
        } catch {
            await cancel()
            throw error
        }
    }

    func offer(samples: [Float]) -> Bool {
        let stream = lock.withLock { state == .listening ? current?.stream : nil }
        return stream?.offer(samples: samples) ?? false
    }

    func finish() async throws {
        let stream = try lock.withLock {
            guard state == .listening, let current else { throw DictationSessionError.input }
            state = .finishing
            return current.stream
        }
        // Recognition/finalization failures must not restart or duplicate an utterance.
        try await stream.finish()
    }

    func cancel() async {
        let stream = lock.withLock {
            state = .cancelled
            defer { current = nil }
            return current?.stream
        }
        if let stream { await stop(stream) }
    }

    private func stop(_ stream: any AppleDictationStreaming) async {
        // An unresponsive framework must not make cancellation or recovery hang.
        // Cleanup must still start when the caller task is already cancelled.
        let cleanup = Task { await stream.cancel() }
        _ = try? await withAsyncDeadline(timeout: .seconds(1)) { await cleanup.value }
    }

    private func acceptsResults(_ token: UUID) -> Bool {
        lock.withLock { current?.token == token && (state == .listening || state == .finishing) }
    }

    private func acceptFailure(_ token: UUID) -> Bool {
        lock.withLock {
            guard current?.token == token else { return false }
            if state == .preparing { startupCallbackFailed = true; return false }
            guard state == .listening || state == .finishing else { return false }
            state = .failed
            return true
        }
    }
}

import Foundation

internal enum AsyncDeadlineError: Error, Sendable, Equatable {
    case timedOut
}

/// Bounds the caller's wait even when an operation does not cooperate with cancellation.
/// A timed-out operation is cancelled, but can remain alive until it actually returns.
internal func withAsyncDeadline<Value: Sendable>(
    timeout: Duration,
    operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    let race = AsyncDeadlineRace<Value>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            guard race.install(continuation) else { return }
            let worker = Task.detached {
                do {
                    try Task.checkCancellation()
                    race.resolve(.success(try await operation()))
                } catch {
                    race.resolve(.failure(error))
                }
            }
            let timer = Task.detached {
                do {
                    try await Task.sleep(for: timeout)
                    race.resolve(.failure(AsyncDeadlineError.timedOut))
                } catch {
                    // Only the worker, timeout, or caller cancellation resolves the race.
                }
            }
            race.install(worker: worker, timer: timer)
        }
    } onCancel: {
        race.resolve(.failure(CancellationError()))
    }
}

private final class AsyncDeadlineRace<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private var pendingResult: Result<Value, any Error>?
    private var continuation: CheckedContinuation<Value, any Error>?
    private var worker: Task<Void, Never>?
    private var timer: Task<Void, Never>?

    func install(_ continuation: CheckedContinuation<Value, any Error>) -> Bool {
        let earlyResult: Result<Value, any Error>? = lock.withLock {
            if completed {
                defer { pendingResult = nil }
                return pendingResult
            }
            self.continuation = continuation
            return nil
        }
        if let earlyResult {
            continuation.resume(with: earlyResult)
            return false
        }
        return true
    }

    func install(worker: Task<Void, Never>, timer: Task<Void, Never>) {
        let alreadyCompleted = lock.withLock {
            guard !completed else { return true }
            self.worker = worker
            self.timer = timer
            return false
        }
        // Completion can win before either newly created task is installed.
        if alreadyCompleted {
            worker.cancel()
            timer.cancel()
        }
    }

    func resolve(_ result: Result<Value, any Error>) {
        let completion: (CheckedContinuation<Value, any Error>?, Task<Void, Never>?, Task<Void, Never>?)? = lock.withLock {
            guard !completed else { return nil }
            completed = true
            let completion = (continuation, worker, timer)
            if continuation == nil { pendingResult = result }
            // Break task/state ownership cycles before cancelling or resuming anything.
            continuation = nil
            worker = nil
            timer = nil
            return completion
        }
        guard let completion else { return }
        completion.1?.cancel()
        completion.2?.cancel()
        completion.0?.resume(with: result)
    }
}

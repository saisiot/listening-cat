import Foundation
import XCTest
@testable import RecorderCapture

final class AsyncDeadlineTests: XCTestCase, @unchecked Sendable {
    private enum SampleError: Error { case failed }

    func testReturnsSuccessfulValue() async throws {
        let result = try await withAsyncDeadline(timeout: .seconds(2)) { 42 }
        XCTAssertEqual(result, 42)
    }

    func testPreservesOperationError() async {
        do {
            let _: Int = try await withAsyncDeadline(timeout: .seconds(2)) { throw SampleError.failed }
            XCTFail("Operation must throw")
        } catch SampleError.failed {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testTimeoutReturnsBeforeNoncooperativeOperationAndReleasesLateCompletion() async throws {
        let operation = SuspendedOperation()
        let released = expectation(description: "Worker captures released after late completion")
        var probe: LifetimeProbe? = LifetimeProbe { released.fulfill() }
        weak let weakProbe = probe
        let clock = ContinuousClock()
        let started = clock.now
        do {
            let _: Int = try await withAsyncDeadline(timeout: .milliseconds(50)) { [probe = probe!] in
                defer { withExtendedLifetime(probe) {} }
                return await operation.run()
            }
            XCTFail("Deadline must throw")
        } catch AsyncDeadlineError.timedOut {
        }
        XCTAssertLessThan(started.duration(to: clock.now), .seconds(1))
        XCTAssertTrue(operation.hasStarted)
        probe = nil
        XCTAssertNotNil(weakProbe, "Noncooperative worker owns its captures until it returns")
        operation.release()
        await fulfillment(of: [operation.finished, released], timeout: 2)
        XCTAssertTrue(operation.wasCancelled)
        XCTAssertNil(weakProbe)
    }

    func testCallerCancellationReturnsBeforeNoncooperativeOperationAndIgnoresLateResult() async throws {
        let operation = SuspendedOperation()
        let released = expectation(description: "Cancelled worker captures released after late completion")
        var probe: LifetimeProbe? = LifetimeProbe { released.fulfill() }
        weak let weakProbe = probe
        let caller = Task { [probe = probe!] in
            try await withAsyncDeadline(timeout: .seconds(30)) {
                defer { withExtendedLifetime(probe) {} }
                return await operation.run()
            }
        }
        await fulfillment(of: [operation.started], timeout: 2)
        probe = nil
        let clock = ContinuousClock()
        let cancelled = clock.now
        caller.cancel()
        do {
            _ = try await caller.value
            XCTFail("Caller cancellation must throw")
        } catch is CancellationError {
        }
        XCTAssertLessThan(cancelled.duration(to: clock.now), .seconds(1))
        XCTAssertNotNil(weakProbe)
        operation.release()
        await fulfillment(of: [operation.finished, released], timeout: 2)
        XCTAssertTrue(operation.wasCancelled)
        XCTAssertNil(weakProbe)
    }

    func testAlreadyCancelledCallerDoesNotStartOperation() async throws {
        let gate = SuspendedOperation()
        let notInvoked = expectation(description: "Already cancelled caller must not start its operation")
        notInvoked.isInverted = true
        let caller = Task {
            _ = await gate.run()
            return try await withAsyncDeadline(timeout: .seconds(30)) {
                notInvoked.fulfill()
                return 1
            }
        }
        await fulfillment(of: [gate.started], timeout: 2)
        caller.cancel()
        gate.release()
        do {
            _ = try await caller.value
            XCTFail("Already cancelled caller must throw")
        } catch is CancellationError {
        }
        await fulfillment(of: [notInvoked], timeout: 0.05)
    }
}

private final class LifetimeProbe: @unchecked Sendable {
    private let released: @Sendable () -> Void
    init(released: @escaping @Sendable () -> Void) { self.released = released }
    deinit { released() }
}

/// A checked continuation deliberately ignores Task cancellation until the test releases it.
private final class SuspendedOperation: @unchecked Sendable {
    let started = XCTestExpectation(description: "Noncooperative operation suspended")
    let finished = XCTestExpectation(description: "Noncooperative operation completed once")
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Int, Never>?
    private var didStart = false
    private var cancelled = false
    var hasStarted: Bool { lock.withLock { didStart } }
    var wasCancelled: Bool { lock.withLock { cancelled } }

    init() { finished.assertForOverFulfill = true }

    func run() async -> Int {
        let value = await withCheckedContinuation { continuation in
            lock.withLock {
                self.continuation = continuation
                didStart = true
            }
            started.fulfill()
        }
        lock.withLock { cancelled = Task.isCancelled }
        finished.fulfill()
        return value
    }

    func release() {
        let pending = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(returning: 7)
    }
}

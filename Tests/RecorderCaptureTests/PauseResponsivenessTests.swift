import XCTest
import Combine
@testable import RecorderCapture
@testable import RecorderCore

final class PauseResponsivenessTests: XCTestCase {
    @MainActor func testPausePublishesStoppedInputBeforeBlockedStorageDrains() async throws {
        #if RECORDER_UI_TESTING
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pause-responsive-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "합성 일시정지")
        let model = CaptureSessionController(root: root)
        try model.useSyntheticStore(store, sessionID: session.id, elapsedMS: 7_200_000)
        let writer = RecordingWriter(store: store, sessionID: session.id,
            deviceID: "synthetic", originHostSeconds: ProcessInfo.processInfo.systemUptime - 7_200)
        model.useSyntheticCapture(writer)
        // Hold the store independently of the UI, simulating a slow final disk write.
        let acquired = expectation(description: "store held")
        let release = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            store.locked {
                acquired.fulfill()
                _ = release.wait(timeout: .now() + 10)
            }
        }
        await fulfillment(of: [acquired], timeout: 2)
        let stopped = expectation(description: "input paused while storage is blocked")
        let observation = model.$captureState.dropFirst().filter { $0 == .paused }.prefix(1).sink { _ in stopped.fulfill() }
        let pausing = Task { await model.pause() }
        await fulfillment(of: [stopped], timeout: 2)
        XCTAssertEqual(model.captureState, .paused)
        XCTAssertTrue(model.finalizingCapture)
        XCTAssertTrue(model.busy)
        XCTAssertFalse(model.canResume, "Must not reuse the writer while it is draining")
        let frozen = model.displayedElapsedMS
        await Task.yield()
        XCTAssertEqual(model.displayedElapsedMS, frozen)
        XCTAssertGreaterThanOrEqual(frozen, 7_200_000)
        release.signal()
        await pausing.value
        withExtendedLifetime(observation) {}
        XCTAssertFalse(model.busy)
        XCTAssertFalse(model.finalizingCapture)
        XCTAssertEqual(try store.session(session.id).captureState, .paused)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("read/\(session.id.uuidString)/current.json").path))
        #else
        throw XCTSkip("Run with -Xswiftc -DRECORDER_UI_TESTING; synthetic storage only, no microphone")
        #endif
    }
}

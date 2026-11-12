import Foundation
import XCTest
@testable import RecorderCapture

final class PreparationTests: XCTestCase {
    @MainActor func testCancelReleasesBusyStateAndAllowsAnotherPreparation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("preparation-test-\(UUID())")
        let model = CaptureSessionController(root: root)
        let first = Task {
            await model.runPreparation {
                try? await withAsyncDeadline(timeout: .seconds(30)) {
                    try await Task.sleep(for: .seconds(30))
                }
            }
        }
        while !model.preparing { await Task.yield() }
        XCTAssertTrue(model.busy)
        XCTAssertTrue(model.isActive)
        model.cancelPreparation()
        try await withAsyncDeadline(timeout: .seconds(1)) { await first.value }
        XCTAssertFalse(model.busy)
        XCTAssertFalse(model.preparing)
        var ranAgain = false
        await model.runPreparation { ranAgain = true }
        XCTAssertTrue(ranAgain)
        XCTAssertFalse(model.busy)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    @MainActor func testShutdownCancelsPendingPreparation() async throws {
        let model = CaptureSessionController(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let first = Task {
            await model.runPreparation {
                try? await withAsyncDeadline(timeout: .seconds(30)) {
                    try await Task.sleep(for: .seconds(30))
                }
            }
        }
        while !model.preparing { await Task.yield() }
        try await withAsyncDeadline(timeout: .seconds(1)) { await model.shutdown() }
        await first.value
        XCTAssertFalse(model.preparing)
        XCTAssertFalse(model.busy)
    }
}

import XCTest
@testable import RecorderCapture

final class WhisperDictationTests: XCTestCase {
    func testResamplerKeepsDurationAndFlushesEndOfInput() throws {
        for rate in [8_000.0, 44_100, 48_000] {
            let samples = (0..<Int(rate)).map { Float(sin(Double($0) * 2 * .pi * 440 / rate) * 0.2) }
            let result = try WhisperDictationSession.resample(samples, from: rate)
            XCTAssertEqual(result.count, 16_000, accuracy: 2)
            XCTAssertTrue(result.allSatisfy { $0.isFinite })
            XCTAssertGreaterThan(result.map { abs($0) }.max() ?? 0, 0.1)
        }
    }
    func testInvalidAudioCannotEnterNativeEngine() throws {
        XCTAssertThrowsError(try WhisperDictationSession.resample([.nan], from: 16_000))
        XCTAssertThrowsError(try WhisperDictationSession.resample([0], from: .infinity))
    }
    private func fixture(_ script: String) throws -> (URL, URL, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("whisper-tests-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let helper = root.appendingPathComponent("helper")
        try ("#!/bin/sh\n" + script).write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let model = root.appendingPathComponent("model")
        try Data([0]).write(to: model)
        return (root, helper, model)
    }
    func testProcessAdapterReceivesPCMAndReturnsKorean() async throws {
        let (root, helper, model) = try fixture("cat >/dev/null\nprintf '{\"text\":\"한국어 확인\"}'")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try WhisperDictationSession(sampleRate: 48_000, helper: helper, model: model)
        XCTAssertTrue(session.offer(.init(samples: [Float](repeating: 0.1, count: 4800), sampleRate: 48_000, hostTimeSeconds: 0)))
        let text = try await session.finish()
        XCTAssertEqual(text, "한국어 확인")
    }
    func testEarlyHelperExitDoesNotCrashAppWithSIGPIPE() async throws {
        let (root, helper, model) = try fixture("exit 1")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try WhisperDictationSession(sampleRate: 16_000, helper: helper, model: model)
        XCTAssertTrue(session.offer(.init(samples: [Float](repeating: 0.1, count: 160_000), sampleRate: 16_000, hostTimeSeconds: 0)))
        do { _ = try await session.finish(); XCTFail("Failure expected") } catch { }
    }
    func testCancellationStopsHelperWithoutReturningText() async throws {
        let (root, helper, model) = try fixture("exec /bin/sleep 30")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try WhisperDictationSession(sampleRate: 16_000, helper: helper, model: model)
        _ = session.offer(.init(samples: [Float](repeating: 0.1, count: 1600), sampleRate: 16_000, hostTimeSeconds: 0))
        let task = Task { try await session.finish() }
        try await Task.sleep(for: .milliseconds(150))
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancellation expected") } catch { }
    }
    func testInputFailureCannotDeliverTruncatedDictation() async throws {
        let (root, helper, model) = try fixture("cat >/dev/null\nprintf '{\"text\":\"must not deliver\"}'")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try WhisperDictationSession(sampleRate: 16_000, helper: helper, model: model)
        XCTAssertFalse(session.offer(.init(samples: [0], sampleRate: 48_000, hostTimeSeconds: 0)))
        do { _ = try await session.finish(); XCTFail("Invalid input must fail") } catch { }
    }
}

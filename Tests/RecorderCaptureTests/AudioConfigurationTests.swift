import AVFoundation
import RecorderAudioBridge
import XCTest
@testable import RecorderCapture

final class AudioConfigurationTests: XCTestCase, @unchecked Sendable {
    @MainActor private func offlineEngine() throws -> AVAudioEngine {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let engine = AVAudioEngine()
        let source = AVAudioSourceNode(format: format) { @Sendable isSilence, _, _, buffers in
            isSilence.pointee = true
            for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
            return noErr
        }
        engine.attach(source); engine.connect(source, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1024)
        try MRRecorderAudioBridge.startEngine(engine)
        return engine
    }

    @MainActor func testBackgroundNotificationKeepsUnchangedOfflineEngineRunning() async throws {
        let engine = try offlineEngine()
        defer { engine.stop() }
        let inspected = expectation(description: "Configuration validated on main actor")
        var failures: [String] = []
        let observer = AudioConfigurationObserver(engine: engine, validateInput: {
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(engine.manualRenderingFormat.sampleRate, 48_000)
            inspected.fulfill()
            return nil
        }, onFailure: { failures.append($0) })
        defer { observer.invalidate() }
        let emitter = ConfigurationEmitter(engine: engine)
        await Task.detached { emitter.post() }.value
        await fulfillment(of: [inspected], timeout: 2)
        XCTAssertTrue(engine.isRunning)
        XCTAssertTrue(failures.isEmpty, "A late notification alone must not interrupt input")
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 1024))
        XCTAssertEqual(try engine.renderOffline(1024, to: buffer), .success)
        XCTAssertEqual(buffer.frameLength, 1024, "Audio still renders after the notification")
    }

    @MainActor func testStoppedEngineIsReportedOnceEvenWhenInputMatches() async throws {
        let engine = try offlineEngine(); engine.stop()
        let failed = expectation(description: "Stopped engine surfaced")
        var failures: [String] = []
        let observer = AudioConfigurationObserver(engine: engine, validateInput: { nil }, onFailure: {
            failures.append($0); failed.fulfill()
        })
        defer { observer.invalidate() }
        ConfigurationEmitter(engine: engine).post()
        ConfigurationEmitter(engine: engine).post()
        await fulfillment(of: [failed], timeout: 2)
        XCTAssertEqual(failures.count, 1)
        XCTAssertTrue(failures[0].contains("엔진"))
    }

    @MainActor func testInputMismatchIsPreservedEvenWhenEngineRuns() async throws {
        let engine = try offlineEngine()
        defer { engine.stop() }
        let failed = expectation(description: "Specific input failure surfaced")
        let reason = "마이크 입력 형식이 바뀌었습니다."
        var actual: String?
        let observer = AudioConfigurationObserver(engine: engine, validateInput: { reason }, onFailure: {
            actual = $0; failed.fulfill()
        })
        defer { observer.invalidate() }
        ConfigurationEmitter(engine: engine).post()
        await fulfillment(of: [failed], timeout: 2)
        XCTAssertEqual(actual, reason)
    }

    @MainActor func testInvalidatedObserverIgnoresQueuedNotificationFromPreviousRun() async throws {
        let engine = try offlineEngine()
        defer { engine.stop() }
        let stale = AudioConfigurationObserver(engine: engine, validateInput: {
            XCTFail("An invalidated run must not inspect the current input"); return "stale"
        }, onFailure: { _ in XCTFail("An old event must not stop a new run") })
        // Notification posts synchronously, but inspection is queued on MainActor.
        ConfigurationEmitter(engine: engine).post()
        stale.invalidate()
        let inspected = expectation(description: "New observer still works")
        let current = AudioConfigurationObserver(engine: engine, validateInput: {
            inspected.fulfill(); return nil
        }, onFailure: { _ in XCTFail("Current engine is healthy") })
        defer { current.invalidate() }
        ConfigurationEmitter(engine: engine).post()
        await fulfillment(of: [inspected], timeout: 2)
    }
}

/// Only uses the engine's identity as the notification object on the background queue.
private final class ConfigurationEmitter: @unchecked Sendable {
    let engine: AVAudioEngine
    init(engine: AVAudioEngine) { self.engine = engine }
    func post() { NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine) }
}

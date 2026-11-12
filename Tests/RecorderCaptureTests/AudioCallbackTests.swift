import AVFoundation
import Foundation
import RecorderAudioBridge
import XCTest

final class AudioCallbackTests: XCTestCase, @unchecked Sendable {
    @MainActor func testTapCreatedOnMainActorReceivesOfflinePCMOnBackgroundQueue() async throws {
        let delivered = expectation(description: "Offline software mixer tap delivered PCM")
        let probe = PCMCallbackProbe(delivered: delivered)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                                sampleRate: 48_000, channels: 2, interleaved: false))
        let engine = AVAudioEngine()
        let source = AVAudioSourceNode(format: format) { @Sendable isSilence, _, frameCount, buffers in
            isSilence.pointee = false
            for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
                guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                for index in 0..<(Int(frameCount) * Int(buffer.mNumberChannels)) { data[index] = 0.25 }
            }
            return noErr
        }
        let mixer = AVAudioMixerNode()
        engine.attach(source)
        engine.attach(mixer)
        engine.connect(source, to: mixer, format: format)
        engine.connect(mixer, to: engine.mainMixerNode, format: format)
        // This callback is deliberately created in a MainActor method. The bridge's
        // Sendable block contract must prevent inheriting that actor's executor guard.
        try MRRecorderAudioBridge.installInputTap(on: mixer, bufferSize: 1_024, format: format) { buffer, _ in
            probe.accept(buffer)
        }
        defer { try? MRRecorderAudioBridge.stopEngine(engine, node: mixer, tapInstalled: true) }
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1_024)
        XCTAssertEqual(engine.manualRenderingMode, .offline)
        // Starting an offline engine does not start a microphone or hardware I/O.
        try MRRecorderAudioBridge.startEngine(engine)
        let renderer = OfflineAudioRenderer(engine: engine)
        let renderedFrames = try await Task.detached { try renderer.render(frameCount: 16_384) }.value
        await fulfillment(of: [delivered], timeout: 3)
        let result = probe.read()
        XCTAssertEqual(renderedFrames, 16_384)
        XCTAssertGreaterThan(result.frames, 0)
        XCTAssertFalse(result.ranOnMainThread)
        XCTAssertGreaterThan(result.maximumMagnitude, 0.2)
        XCTAssertLessThan(result.maximumMagnitude, 0.3)
    }

    @MainActor func testWatchdogHandlerCreatedOnMainActorRunsOnItsBackgroundQueue() async {
        let delivered = expectation(description: "Watchdog ran off the main actor")
        let probe = BackgroundCallbackProbe(delivered: delivered)
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "recorder.test.watchdog"))
        timer.schedule(deadline: .now() + .milliseconds(10))
        timer.setEventHandler { @Sendable in probe.accept() }
        timer.resume()
        defer { timer.cancel() }
        await fulfillment(of: [delivered], timeout: 2)
        XCTAssertTrue(probe.didRun)
        XCTAssertFalse(probe.ranOnMainThread)
    }
}

/// Ownership stays on the detached renderer until its awaited task completes.
/// The test does not access or stop the engine concurrently with rendering.
private final class OfflineAudioRenderer: @unchecked Sendable {
    private let engine: AVAudioEngine
    init(engine: AVAudioEngine) { self.engine = engine }

    func render(frameCount: Int) throws -> Int {
        guard engine.manualRenderingMode == .offline,
              let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 1_024) else {
            throw OfflineRenderFailure.invalidConfiguration
        }
        var rendered = 0
        var attempts = 0
        while rendered < frameCount, attempts < 128 {
            attempts += 1
            switch try engine.renderOffline(AVAudioFrameCount(min(1_024, frameCount - rendered)), to: buffer) {
            case .success: rendered += Int(buffer.frameLength)
            case .cannotDoInCurrentContext: continue
            case .insufficientDataFromInputNode, .error: throw OfflineRenderFailure.renderFailed
            @unknown default: throw OfflineRenderFailure.renderFailed
            }
        }
        guard rendered == frameCount else { throw OfflineRenderFailure.renderFailed }
        return rendered
    }
}

private enum OfflineRenderFailure: Error { case invalidConfiguration, renderFailed }

private struct PCMCallbackResult {
    var frames = 0
    var ranOnMainThread = false
    var maximumMagnitude: Float = 0
}

private final class PCMCallbackProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let delivered: XCTestExpectation
    private var result = PCMCallbackResult()
    init(delivered: XCTestExpectation) { self.delivered = delivered }

    func accept(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else { return }
        var maximum: Float = 0
        for index in 0..<Int(buffer.frameLength) { maximum = max(maximum, abs(channel[index])) }
        let first = lock.withLock {
            let first = result.frames == 0
            result.frames += Int(buffer.frameLength)
            result.ranOnMainThread = result.ranOnMainThread || Thread.isMainThread
            result.maximumMagnitude = max(result.maximumMagnitude, maximum)
            return first
        }
        if first { delivered.fulfill() }
    }

    func read() -> PCMCallbackResult { lock.withLock { result } }
}

private final class BackgroundCallbackProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let delivered: XCTestExpectation
    private var invoked = false
    private var mainThread = false
    init(delivered: XCTestExpectation) { self.delivered = delivered }
    var didRun: Bool { lock.withLock { invoked } }
    var ranOnMainThread: Bool { lock.withLock { mainThread } }
    func accept() {
        let first = lock.withLock {
            guard !invoked else { return false }
            invoked = true
            mainThread = Thread.isMainThread
            return true
        }
        if first { delivered.fulfill() }
    }
}

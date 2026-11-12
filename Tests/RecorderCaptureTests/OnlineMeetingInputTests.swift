import XCTest
import AVFoundation
import CoreMedia
@testable import RecorderCapture

private final class MixedCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var storedFrames: [CapturedAudioFrame] = []
    private var storedErrors: [String] = []
    func append(_ frame: CapturedAudioFrame) { lock.withLock { storedFrames.append(frame) } }
    func fail(_ message: String) { lock.withLock { storedErrors.append(message) } }
    var frames: [CapturedAudioFrame] { lock.withLock { storedFrames } }
    var errors: [String] { lock.withLock { storedErrors } }
    var samples: [Float] { frames.flatMap(\.samples) }
}

final class OnlineMeetingInputTests: XCTestCase {
    private func frame(_ start: Double, count: Int, rate: Double = 48_000, value: Float) -> CapturedAudioFrame {
        CapturedAudioFrame(samples: Array(repeating: value, count: count), sampleRate: rate, hostTimeSeconds: start)
    }
    private func setupMixer() -> (AlignedAudioMixer, MixedCapture) {
        let result = MixedCapture()
        return (AlignedAudioMixer(output: { result.append($0) }, failure: { result.fail($0) }), result)
    }
    func testDifferentRatesMixByTimestampAndEmitContiguous48kAudio() {
        let (mixer, result) = setupMixer()
        // System queue may arrive first. Both represent exactly one second.
        mixer.acceptSystem(frame(100, count: 24_000, rate: 24_000, value: 0.4))
        mixer.acceptMicrophone(frame(100, count: 16_000, rate: 16_000, value: 0.2))
        mixer.finish()
        XCTAssertTrue(result.errors.isEmpty)
        XCTAssertEqual(result.samples.count, 48_000)
        XCTAssertTrue(result.samples.allSatisfy { abs($0 - 0.3) < 0.0001 })
        var position = 0
        for frame in result.frames {
            XCTAssertLessThanOrEqual(frame.samples.count, 8_192)
            XCTAssertEqual(frame.sampleRate, 48_000)
            XCTAssertEqual(frame.hostTimeSeconds, 100 + Double(position) / 48_000, accuracy: 0.000001)
            position += frame.samples.count
        }
    }
    func testDelayedSystemPacketWithinLookAheadAndShortStopTail() {
        let (mixer, result) = setupMixer()
        mixer.acceptMicrophone(frame(100, count: 12_000, value: 0.2))
        XCTAssertTrue(result.frames.isEmpty)
        mixer.acceptSystem(frame(100.125, count: 6_000, value: 0.6))
        mixer.finish()
        XCTAssertEqual(result.samples.count, 12_000)
        XCTAssertTrue(result.samples.prefix(6_000).allSatisfy { abs($0 - 0.1) < 0.0001 })
        XCTAssertTrue(result.samples.suffix(6_000).allSatisfy { abs($0 - 0.4) < 0.0001 })
        XCTAssertTrue(result.errors.isEmpty)
    }
    func testSilentSystemDoesNotPreventContinuousMicrophoneCapture() {
        let (mixer, result) = setupMixer()
        for i in 0..<20 { mixer.acceptMicrophone(frame(100 + Double(i) / 10, count: 4_800, value: 0.6)) }
        XCTAssertGreaterThan(result.frames.count, 0)
        mixer.finish()
        XCTAssertEqual(result.samples.count, 96_000)
        XCTAssertTrue(result.samples.allSatisfy { abs($0 - 0.3) < 0.0001 })
        XCTAssertTrue(result.errors.isEmpty)
    }
    func testSystemFramesBeforeMicrophoneStartAreTrimmed() {
        let (mixer, result) = setupMixer()
        mixer.acceptSystem(frame(99.9, count: 9_600, value: 0.4))
        mixer.acceptMicrophone(frame(100, count: 4_800, value: 0.2))
        mixer.finish()
        XCTAssertTrue(result.errors.isEmpty)
        XCTAssertEqual(result.samples.count, 4_800)
        XCTAssertTrue(result.samples.allSatisfy { abs($0 - 0.3) < 0.0001 })
    }
    func testLostMicrophoneFailsRatherThanPaddingAnUnboundedSilentGap() {
        let (mixer, result) = setupMixer()
        mixer.acceptMicrophone(frame(100, count: 4_800, value: 0.2))
        mixer.acceptMicrophone(frame(102, count: 4_800, value: 0.2))
        mixer.finish()
        XCTAssertEqual(result.errors.count, 1)
        XCTAssertEqual(result.samples.count, 4_800)
    }
    func testLateSystemAudioFailsRatherThanSilentlyDiscardingIt() {
        let (mixer, result) = setupMixer()
        mixer.acceptMicrophone(frame(100, count: 28_800, value: 0.2))
        mixer.acceptSystem(frame(100, count: 4_800, value: 0.4))
        XCTAssertEqual(result.errors.count, 1)
        mixer.finish()
        XCTAssertEqual(result.samples.count, 28_800)
    }
    func testOutOfOrderSystemPacketsInsidePendingWindowAreAligned() {
        let (mixer, result) = setupMixer()
        mixer.acceptMicrophone(frame(100, count: 9_600, value: 0.2))
        mixer.acceptSystem(frame(100.1, count: 4_800, value: 0.6))
        mixer.acceptSystem(frame(100, count: 4_800, value: 0.4))
        mixer.finish()
        XCTAssertTrue(result.errors.isEmpty)
        XCTAssertTrue(result.samples.prefix(4_800).allSatisfy { abs($0 - 0.3) < 0.0001 })
        XCTAssertTrue(result.samples.suffix(4_800).allSatisfy { abs($0 - 0.4) < 0.0001 })
    }
    func testFutureSystemClockAndInvalidSamplesFailWithBoundedMemory() {
        let (mixer, result) = setupMixer()
        mixer.acceptMicrophone(frame(100, count: 4_800, value: 0.2))
        mixer.acceptSystem(frame(150, count: 4_800, value: 0.4))
        XCTAssertEqual(result.errors.count, 1)
        let (invalidMixer, invalidResult) = setupMixer()
        invalidMixer.acceptSystem(frame(100, count: 10, value: .nan))
        XCTAssertEqual(invalidResult.errors.count, 1)
    }
    func testAfterFinishInputsAreIgnoredAndTailIsOnlyEmittedOnce() {
        let (mixer, result) = setupMixer()
        mixer.acceptMicrophone(frame(100, count: 1_234, value: 0.2))
        mixer.finish(); mixer.finish()
        mixer.acceptMicrophone(frame(101, count: 4_800, value: 0.6))
        mixer.acceptSystem(frame(100, count: 4_800, value: 0.6))
        XCTAssertEqual(result.samples.count, 1_234)
        XCTAssertTrue(result.errors.isEmpty)
    }
    func testLongCaptureWrapsRingWithoutLeakingEarlierSystemAudio() {
        let (mixer, result) = setupMixer()
        for index in 0..<100 {
            let start = 100 + Double(index) / 10
            if index < 10 { mixer.acceptSystem(frame(start, count: 4_800, value: 0.4)) }
            mixer.acceptMicrophone(frame(start, count: 4_800, value: 0.2))
        }
        mixer.finish()
        XCTAssertTrue(result.errors.isEmpty)
        XCTAssertEqual(result.samples.count, 480_000)
        XCTAssertTrue(result.samples.suffix(240_000).allSatisfy { abs($0 - 0.1) < 0.0001 })
    }
    func testScreenCapturePCMDecoderHandlesPlanarAndInterleavedStereo() throws {
        for interleaved in [false, true] {
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                                     channels: 2, interleaved: interleaved))
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4))
            pcm.frameLength = 4
            let pointers = try XCTUnwrap(pcm.floatChannelData)
            for frame in 0..<4 {
                if interleaved {
                    pointers[0][frame * 2] = 0.2; pointers[0][frame * 2 + 1] = 0.6
                } else { pointers[0][frame] = 0.2; pointers[1][frame] = 0.6 }
            }
            var description: CMAudioFormatDescription?
            XCTAssertEqual(CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault,
                asbd: format.streamDescription, layoutSize: 0, layout: nil, magicCookieSize: 0,
                magicCookie: nil, extensions: nil, formatDescriptionOut: &description), noErr)
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                presentationTimeStamp: CMTime(seconds: 100, preferredTimescale: 48_000), decodeTimeStamp: .invalid)
            var buffer: CMSampleBuffer?
            XCTAssertEqual(CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil,
                dataReady: false, makeDataReadyCallback: nil, refcon: nil, formatDescription: description,
                sampleCount: 4, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &buffer), noErr)
            let sampleBuffer = try XCTUnwrap(buffer)
            XCTAssertEqual(CMSampleBufferSetDataBufferFromAudioBufferList(sampleBuffer,
                blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
                flags: 0, bufferList: pcm.audioBufferList), noErr)
            XCTAssertEqual(CMSampleBufferSetDataReady(sampleBuffer), noErr)
            let decoded = try SystemAudioFrameDecoder.decode(sampleBuffer)
            XCTAssertEqual(decoded.samples.count, 4)
            XCTAssertEqual(decoded.sampleRate, 48_000)
            XCTAssertEqual(decoded.hostTimeSeconds, 100)
            XCTAssertTrue(decoded.samples.allSatisfy { abs($0 - 0.4) < 0.0001 })
        }
    }

}

import AVFoundation
import XCTest
@testable import RecorderCapture

final class MicrophoneFormatTests: XCTestCase {
    @MainActor func testPreviewRequestsTwentyMillisecondsAtEverySupportedRate() {
        for rate in [8_000.0, 16_000, 22_050, 44_100, 48_000, 96_000, 192_000] {
            let frames = MicrophoneInput.requestedBufferSize(sampleRate: rate, lowLatencyMetering: true)
            XCTAssertGreaterThan(frames, 0)
            XCTAssertLessThanOrEqual(frames, 4096)
            XCTAssertEqual(Double(frames) / rate, 0.020, accuracy: 1 / rate)
            XCTAssertEqual(MicrophoneInput.requestedBufferSize(sampleRate: rate, lowLatencyMetering: false), 4096,
                           "Recording and dictation retain their existing callback batching")
        }
    }

    @MainActor func testInvalidPreviewRateCannotProduceAnInvalidBufferRequest() {
        for rate in [Double.nan, .infinity, -1, 0, 1_000, 384_000] {
            XCTAssertEqual(MicrophoneInput.requestedBufferSize(sampleRate: rate, lowLatencyMetering: true), 4096)
        }
    }

    @MainActor func testTapUsesNativeDeviceRatesObservedInFailures() throws {
        // Both observed failing inputs differ from the old graph's 44,100 Hz.
        for rate in [16_000.0, 48_000.0] {
            let hardware = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16,
                                                       sampleRate: rate, channels: 2, interleaved: true))
            let tap = try MicrophoneInput.nativeCaptureFormat(hardware)
            XCTAssertEqual(tap.sampleRate, rate)
            XCTAssertEqual(tap.channelCount, 2)
            XCTAssertEqual(tap.commonFormat, .pcmFormatFloat32)
            XCTAssertFalse(tap.isInterleaved)
        }
    }

    @MainActor func testUnsupportedRateFailsBeforeInstallingTap() throws {
        let hardware = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 1_000, channels: 1))
        XCTAssertThrowsError(try MicrophoneInput.nativeCaptureFormat(hardware))
    }
}

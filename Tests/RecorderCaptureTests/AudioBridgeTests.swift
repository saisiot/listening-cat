import AVFoundation
import RecorderAudioBridge
import XCTest

final class AudioBridgeTests: XCTestCase {
    func testDuplicateSyntheticMixerTapBecomesSanitizedSwiftError() throws {
        // A software mixer attached to an engine, with no input node and no engine start.
        let engine = AVAudioEngine()
        let mixer = AVAudioMixerNode()
        engine.attach(mixer)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                                sampleRate: 48_000, channels: 2, interleaved: false))
        try MRRecorderAudioBridge.installInputTap(on: mixer, bufferSize: 64, format: format) { _, _ in }
        defer { try? MRRecorderAudioBridge.stopEngine(engine, node: mixer, tapInstalled: true) }

        XCTAssertThrowsError(try MRRecorderAudioBridge.installInputTap(on: mixer, bufferSize: 64, format: format) { _, _ in }) { error in
            let value = error as NSError
            XCTAssertEqual(value.domain, MRRecorderAudioBridgeErrorDomain)
            XCTAssertEqual(value.code, 1)
            XCTAssertEqual(value.localizedDescription, "audio_tap_install_exception")
            XCTAssertEqual(value.userInfo.count, 1)
        }
        XCTAssertFalse(engine.isRunning, "Synthetic tap validation must not start audio capture")
    }

    func testCleanupOfUnstartedSoftwareEngineAndTapIsSafe() throws {
        let engine = AVAudioEngine()
        let mixer = AVAudioMixerNode()
        engine.attach(mixer)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                                sampleRate: 48_000, channels: 2, interleaved: false))
        try MRRecorderAudioBridge.installInputTap(on: mixer, bufferSize: 64, format: format) { _, _ in }
        try MRRecorderAudioBridge.stopEngine(engine, node: mixer, tapInstalled: true)
        try MRRecorderAudioBridge.stopEngine(engine, node: mixer, tapInstalled: false)
        XCTAssertFalse(engine.isRunning)
    }
}

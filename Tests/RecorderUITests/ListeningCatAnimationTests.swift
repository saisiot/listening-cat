import AppKit
import XCTest
@testable import RecorderApp
@testable import RecorderCapture

final class ListeningCatAnimationTests: XCTestCase {
    @MainActor func testRecordingPulseKeepsItsCadenceAndStopsOnPauseOrEnd() async throws {
        #if RECORDER_UI_TESTING
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("headphone-pulse-\(UUID())")
        let model = CaptureSessionController(root: root)
        let dictation = QuickDictation(recorder: model)
        let animation = ListeningCatAnimation(model: model, dictation: dictation, reduceMotion: false)
        XCTAssertEqual(animation.state, .idle)
        XCTAssertFalse(animation.showsHeadphones)
        XCTAssertFalse(animation.isAnimating)
        XCTAssertEqual(ListeningCatAnimation.pulseInterval, 0.8)

        model.showSyntheticUIState(.recording, tick: 1)
        XCTAssertEqual(animation.state, .listening)
        XCTAssertTrue(animation.showsHeadphones)
        XCTAssertTrue(animation.redPhase, "Recording should start with a visible red indicator")
        XCTAssertTrue(animation.isAnimating)
        let clock = ContinuousClock()
        let start = clock.now
        let deadline = start.advanced(by: .seconds(2))
        while animation.redPhase && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(animation.redPhase, "The real timer must reach the default-color phase")
        XCTAssertGreaterThan(start.duration(to: clock.now), .milliseconds(650),
                             "The indicator must not flash faster than the readable 0.8-second phase")

        model.showSyntheticUIState(.recording, tick: 2)
        dictation.showInterfacePreview(.idle)
        animation.setReducedMotion(false)
        XCTAssertFalse(animation.redPhase, "Repeated source events must not restart the pulse at red")
        XCTAssertTrue(animation.isAnimating)

        model.showSyntheticUIState(.paused, tick: 3)
        XCTAssertEqual(animation.state, .paused)
        XCTAssertTrue(animation.showsHeadphones)
        XCTAssertFalse(animation.listening)
        XCTAssertFalse(animation.redPhase)
        XCTAssertFalse(animation.isAnimating)
        try await Task.sleep(for: .milliseconds(950))
        XCTAssertFalse(animation.redPhase, "Paused headphones must stay at their default color")
        XCTAssertEqual(animation.state, .paused)

        model.showSyntheticUIState(.recording, tick: 4)
        XCTAssertTrue(animation.redPhase, "Resuming starts a new red phase")
        XCTAssertTrue(animation.isAnimating)
        model.showSyntheticUIState(.ended, tick: 5)
        XCTAssertEqual(animation.state, .idle)
        XCTAssertFalse(animation.showsHeadphones)
        XCTAssertFalse(animation.redPhase)
        XCTAssertFalse(animation.isAnimating)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        #else
        throw XCTSkip("Synthetic fixtures require RECORDER_UI_TESTING")
        #endif
    }

    @MainActor func testDictationAndCaptureStatesOnlyShowActivityForLiveInput() throws {
        #if RECORDER_UI_TESTING
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("headphone-states-\(UUID())")
        let model = CaptureSessionController(root: root)
        let dictation = QuickDictation(recorder: model)
        let animation = ListeningCatAnimation(model: model, dictation: dictation, reduceMotion: false)
        dictation.showInterfacePreview(.preparing)
        XCTAssertEqual(animation.state, .idle)
        XCTAssertFalse(animation.showsHeadphones)
        dictation.showInterfacePreview(.listening)
        XCTAssertEqual(animation.state, .listening)
        XCTAssertTrue(animation.isAnimating)
        dictation.showInterfacePreview(.finishing)
        XCTAssertEqual(animation.state, .idle, "Speech processing is not live microphone input")
        XCTAssertFalse(animation.isAnimating)
        XCTAssertFalse(animation.showsHeadphones)

        model.showSyntheticUIState(.paused, tick: 1)
        XCTAssertEqual(animation.state, .paused)
        dictation.showInterfacePreview(.listening)
        XCTAssertEqual(animation.state, .listening, "Any active input takes priority over a paused recording")
        dictation.showInterfacePreview(.finishing)
        XCTAssertEqual(animation.state, .paused)
        XCTAssertFalse(animation.redPhase)
        model.showSyntheticUIState(.recording, tick: 2)
        XCTAssertEqual(animation.state, .listening, "Recording still counts while the other source is processing")
        model.showSyntheticUIState(.interrupted, tick: 3)
        XCTAssertEqual(animation.state, .idle)
        XCTAssertFalse(animation.isAnimating)
        XCTAssertFalse(animation.showsHeadphones)
        model.showSyntheticUIState(nil, tick: 2)
        XCTAssertTrue(model.previewing)
        XCTAssertEqual(animation.state, .idle, "Microphone preview must not look like a recording")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        #else
        throw XCTSkip("Synthetic fixtures require RECORDER_UI_TESTING")
        #endif
    }

    @MainActor func testReducedMotionKeepsRecordingRedWithoutStartingATimer() throws {
        #if RECORDER_UI_TESTING
        let model = CaptureSessionController(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let dictation = QuickDictation(recorder: model)
        let animation = ListeningCatAnimation(model: model, dictation: dictation, reduceMotion: true)
        model.showSyntheticUIState(.recording, tick: 1)
        XCTAssertTrue(animation.listening)
        XCTAssertTrue(animation.showsHeadphones)
        XCTAssertTrue(animation.redPhase)
        XCTAssertFalse(animation.isAnimating)
        animation.setReducedMotion(false)
        XCTAssertTrue(animation.isAnimating)
        animation.setReducedMotion(true)
        XCTAssertFalse(animation.isAnimating)
        XCTAssertTrue(animation.redPhase, "Reduced motion preserves a visible recording indicator")
        model.showSyntheticUIState(.paused, tick: 2)
        XCTAssertTrue(animation.showsHeadphones)
        XCTAssertFalse(animation.redPhase)
        animation.setReducedMotion(false)
        XCTAssertFalse(animation.isAnimating, "Changing the preference while paused must not restart a timer")
        model.showSyntheticUIState(.ended, tick: 3)
        XCTAssertFalse(animation.showsHeadphones)
        dictation.showInterfacePreview(.listening)
        animation.setReducedMotion(true)
        XCTAssertTrue(animation.redPhase)
        XCTAssertFalse(animation.isAnimating)
        dictation.showInterfacePreview(.idle)
        XCTAssertFalse(animation.redPhase)
        XCTAssertFalse(animation.showsHeadphones)
        #else
        throw XCTSkip("Synthetic fixtures require RECORDER_UI_TESTING")
        #endif
    }
}

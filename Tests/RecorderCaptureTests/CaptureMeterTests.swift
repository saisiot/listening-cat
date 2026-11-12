import XCTest
@testable import RecorderCapture

final class CaptureMeterTests: XCTestCase {
    func testSystemSilenceExpiresLastLevelWithoutLosingCapturedCount() {
        let meter = CaptureMeter()
        meter.accept([1, -1])
        XCTAssertEqual(meter.read().level, 1)
        let expired = meter.read(maxAge: 0)
        XCTAssertEqual(expired.level, 0)
        XCTAssertFalse(expired.clipped)
        XCTAssertEqual(expired.capturedFrames, 2)
        meter.accept([0.2, -0.2])
        XCTAssertEqual(meter.read(maxAge: 1).level, 0.2, accuracy: 0.001)
    }

    func testQuietSignalIsVisibleWithoutChangingMeasuredAmplitude() {
        let meter = CaptureMeter()
        meter.accept([Float](repeating: 0.05, count: 4096))
        let measured = meter.read()
        XCTAssertEqual(measured.level, 0.05, accuracy: 0.0001)
        XCTAssertEqual(InputLevelScale.decibels(measured.level), -26.0206, accuracy: 0.01)
        XCTAssertEqual(InputLevelScale.fraction(measured.level), 0.5663, accuracy: 0.001)
        XCTAssertFalse(measured.clipped)
    }

    func testSilenceFullScaleAndOverloadHaveHonestDisplayBounds() {
        XCTAssertEqual(InputLevelScale.fraction(0), 0)
        XCTAssertEqual(InputLevelScale.fraction(0.0001), 0)
        XCTAssertEqual(InputLevelScale.fraction(1), 1)
        XCTAssertEqual(InputLevelScale.fraction(1.2), 1)
        XCTAssertTrue(InputLevelScale.fraction(.nan).isFinite)
        let meter = CaptureMeter()
        meter.accept([1, -1])
        XCTAssertTrue(meter.read().clipped)
    }

    func testBriefSyllableAndClipSurviveUntilUIReadsThenRelease() {
        let meter = CaptureMeter()
        meter.accept([0.4, -0.4])
        meter.accept([0, 0])
        XCTAssertEqual(meter.read().level, 0.4, accuracy: 0.0001)
        XCTAssertEqual(meter.read().level, 0)
        meter.accept([1, -1])
        meter.accept([0, 0])
        let transient = meter.read()
        XCTAssertTrue(transient.clipped)
        XCTAssertEqual(transient.capturedFrames, 8)
        XCTAssertFalse(meter.read().clipped)
    }
}

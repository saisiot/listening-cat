import Foundation
import XCTest
@testable import RecorderCapture

final class MicrophoneSelectionTests: XCTestCase {
    private let builtIn = AudioInputDevice(id: "built-in", name: "Synthetic built-in", hardwareID: 1)
    private let usb = AudioInputDevice(id: "usb-stable-uid", name: "Synthetic USB", hardwareID: 2)

    @MainActor func testSelectionSurvivesEngineChangeAndRelaunchWithNewHardwareID() throws {
        #if RECORDER_UI_TESTING
        let suite = "microphone-selection-\(UUID())"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let model = CaptureSessionController(root: root, preferences: preferences)
        model.showSyntheticUIState(nil, tick: 1)
        model.updateAvailableDevices([builtIn, usb])
        model.selectInputDevice(usb.id)
        model.selectTranscriptionEngine(.appleSpeech)
        XCTAssertEqual(model.selectedDeviceID, usb.id)
        let reopened = CaptureSessionController(root: root, preferences: preferences)
        let reconnected = AudioInputDevice(id: usb.id, name: usb.name, hardwareID: 99)
        reopened.updateAvailableDevices([builtIn, reconnected])
        XCTAssertEqual(reopened.transcriptionEngine, .appleSpeech)
        XCTAssertEqual(reopened.selectedDeviceID, reconnected.id)
        XCTAssertEqual(reopened.devices.first { $0.id == reopened.selectedDeviceID }?.hardwareID, 99)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        #else
        throw XCTSkip("Synthetic controller states require RECORDER_UI_TESTING")
        #endif
    }

    @MainActor func testMissingDeviceDoesNotFallBackAndExplicitClearIsRemembered() throws {
        #if RECORDER_UI_TESTING
        let suite = "microphone-missing-\(UUID())"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set(usb.id, forKey: "preferredMicrophoneDeviceID")
        let model = CaptureSessionController(root: FileManager.default.temporaryDirectory.appendingPathComponent(suite), preferences: preferences)
        model.showSyntheticUIState(nil, tick: 1)
        model.updateAvailableDevices([builtIn])
        XCTAssertEqual(model.selectedDeviceID, "", "Do not silently switch microphones when the saved one is absent")
        XCTAssertEqual(preferences.string(forKey: "preferredMicrophoneDeviceID"), usb.id)
        model.updateAvailableDevices([builtIn, usb])
        XCTAssertEqual(model.selectedDeviceID, usb.id)
        model.selectInputDevice("")
        model.updateAvailableDevices([builtIn, usb])
        XCTAssertEqual(model.selectedDeviceID, "")
        XCTAssertEqual(preferences.string(forKey: "preferredMicrophoneDeviceID"), "")
        #else
        throw XCTSkip("Synthetic controller states require RECORDER_UI_TESTING")
        #endif
    }

    @MainActor func testActiveInputAndInvalidSelectionDoNotOverwritePreference() throws {
        #if RECORDER_UI_TESTING
        let suite = "microphone-lock-\(UUID())"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = CaptureSessionController(root: FileManager.default.temporaryDirectory.appendingPathComponent(suite), preferences: preferences)
        model.showSyntheticUIState(nil, tick: 1)
        model.updateAvailableDevices([builtIn, usb])
        model.selectInputDevice(usb.id)
        model.selectInputDevice("unavailable")
        XCTAssertEqual(model.selectedDeviceID, usb.id)
        model.showSyntheticUIState(.recording, tick: 1)
        model.selectInputDevice(builtIn.id)
        XCTAssertEqual(model.selectedDeviceID, usb.id)
        model.showSyntheticUIState(nil, tick: 2)
        model.selectInputDevice(builtIn.id)
        XCTAssertEqual(model.selectedDeviceID, usb.id)
        model.showSyntheticUIState(nil, tick: 1)
        XCTAssertTrue(model.acquireDictationInput())
        model.selectInputDevice(builtIn.id)
        XCTAssertEqual(preferences.string(forKey: "preferredMicrophoneDeviceID"), usb.id)
        model.releaseDictationInput()
        model.selectInputDevice(builtIn.id)
        XCTAssertEqual(preferences.string(forKey: "preferredMicrophoneDeviceID"), builtIn.id)
        #else
        throw XCTSkip("Synthetic controller states require RECORDER_UI_TESTING")
        #endif
    }
}

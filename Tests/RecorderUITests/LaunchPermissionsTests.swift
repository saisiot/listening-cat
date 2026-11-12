import AVFoundation
import XCTest
@testable import RecorderApp
@testable import RecorderCapture

final class LaunchPermissionsTests: XCTestCase {
    @MainActor private func fixture() throws -> (CaptureSessionController, UserDefaults) {
        #if RECORDER_UI_TESTING
        let suite = "launch-permissions-\(UUID())"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        addTeardownBlock {
            preferences.removePersistentDomain(forName: suite)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), "Permission checks must not open a recording store")
        }
        let model = CaptureSessionController(root: root, preferences: preferences)
        model.showSyntheticUIState(nil, tick: 1)
        return (model, preferences)
        #else
        throw XCTSkip("Synthetic recorder states require RECORDER_UI_TESTING")
        #endif
    }

    @MainActor func testGrantedPermissionsDoNotPromptOnLaunchOrReopen() async throws {
        let (model, preferences) = try fixture()
        let dictation = QuickDictation(recorder: model, preferences: preferences,
            isAccessibilityTrusted: { true }, promptForAccessibility: { XCTFail("Accessibility is already granted") })
        let permissions = LaunchPermissions(microphoneStatus: { .authorized },
            requestMicrophone: { XCTFail("Microphone is already granted"); return false },
            openMicrophoneSettings: { XCTFail("No settings should open") })
        await permissions.prepare(model: model, dictation: dictation)
        await permissions.prepare(model: model, dictation: dictation)
        XCTAssertTrue(permissions.checked)
        XCTAssertTrue(permissions.microphoneGranted)
        XCTAssertFalse(dictation.active)
        XCTAssertTrue(model.canManageRecords)
    }

    @MainActor func testMicrophonePromptCompletesBeforeAccessibilityAndRunsOnlyOnce() async throws {
        let (model, preferences) = try fixture()
        var status = AVAuthorizationStatus.notDetermined
        var events: [String] = []
        let dictation = QuickDictation(recorder: model, preferences: preferences,
            isAccessibilityTrusted: { false }, promptForAccessibility: { events.append("accessibility") })
        let permissions = LaunchPermissions(microphoneStatus: { status }, requestMicrophone: {
            events.append("microphone")
            status = .authorized
            return true
        }, openMicrophoneSettings: { XCTFail("The new permission prompt must run first") })
        await permissions.prepare(model: model, dictation: dictation)
        await permissions.prepare(model: model, dictation: dictation)
        XCTAssertEqual(events, ["microphone", "accessibility"])
        XCTAssertTrue(permissions.microphoneGranted)
        XCTAssertFalse(dictation.active)
    }

    @MainActor func testDeniedMicrophoneOpensSettingsOnceAndDefersAccessibilityUntilGranted() async throws {
        let (model, preferences) = try fixture()
        var status = AVAuthorizationStatus.denied
        var events: [String] = []
        let dictation = QuickDictation(recorder: model, preferences: preferences,
            isAccessibilityTrusted: { false }, promptForAccessibility: { events.append("accessibility") })
        let permissions = LaunchPermissions(microphoneStatus: { status },
            requestMicrophone: { XCTFail("Denied permission cannot be requested again"); return false },
            openMicrophoneSettings: { events.append("microphone-settings") })
        await permissions.prepare(model: model, dictation: dictation)
        await permissions.prepare(model: model, dictation: dictation)
        XCTAssertTrue(permissions.checked)
        XCTAssertFalse(permissions.microphoneGranted)
        XCTAssertEqual(events, ["microphone-settings"])
        status = .authorized
        await permissions.prepare(model: model, dictation: dictation)
        await permissions.prepare(model: model, dictation: dictation)
        XCTAssertTrue(permissions.microphoneGranted)
        XCTAssertEqual(events, ["microphone-settings", "accessibility"])
    }

    @MainActor func testDenyingNewMicrophonePromptDoesNotOpenAnotherPrivacyPane() async throws {
        let (model, preferences) = try fixture()
        var status = AVAuthorizationStatus.notDetermined
        var requests = 0
        let dictation = QuickDictation(recorder: model, preferences: preferences,
            isAccessibilityTrusted: { false }, promptForAccessibility: { XCTFail("Finish microphone setup first") })
        let permissions = LaunchPermissions(microphoneStatus: { status }, requestMicrophone: {
            requests += 1; status = .denied; return false
        }, openMicrophoneSettings: { XCTFail("Do not immediately redirect after the user denies the prompt") })
        await permissions.prepare(model: model, dictation: dictation)
        await permissions.prepare(model: model, dictation: dictation)
        XCTAssertEqual(requests, 1)
        XCTAssertFalse(permissions.microphoneGranted)
        XCTAssertTrue(permissions.checked)
    }

    @MainActor func testAutomaticAccessibilityOptOutAndDisabledDictationAreRespected() async throws {
        for disableDictation in [false, true] {
            let (model, preferences) = try fixture()
            preferences.set(!disableDictation, forKey: "dictationEnabled")
            preferences.set(disableDictation, forKey: "dictationAutomaticallyRequestPermission")
            let dictation = QuickDictation(recorder: model, preferences: preferences,
                isAccessibilityTrusted: { false }, promptForAccessibility: { XCTFail("Respect the saved dictation preference") })
            let permissions = LaunchPermissions(microphoneStatus: { .authorized },
                requestMicrophone: { XCTFail("Already authorized"); return false },
                openMicrophoneSettings: { XCTFail("Already authorized") })
            await permissions.prepare(model: model, dictation: dictation)
            XCTAssertTrue(permissions.checked)
            XCTAssertFalse(dictation.active)
        }
    }

    @MainActor func testActiveRecordingDefersAllPermissionActions() async throws {
        #if RECORDER_UI_TESTING
        let (model, preferences) = try fixture()
        model.showSyntheticUIState(.recording, tick: 1)
        let dictation = QuickDictation(recorder: model, preferences: preferences,
            isAccessibilityTrusted: { false }, promptForAccessibility: { XCTFail("Do not interrupt recording") })
        let permissions = LaunchPermissions(microphoneStatus: { XCTFail("Do not begin launch setup during recording"); return .notDetermined },
            requestMicrophone: { XCTFail("Do not interrupt recording"); return false },
            openMicrophoneSettings: { XCTFail("Do not interrupt recording") })
        await permissions.prepare(model: model, dictation: dictation)
        XCTAssertFalse(permissions.checked)
        XCTAssertEqual(model.captureState, .recording)
        #else
        throw XCTSkip("Synthetic recorder states require RECORDER_UI_TESTING")
        #endif
    }

    @MainActor func testOverlappingLaunchCallbacksCannotDuplicatePendingMicrophonePrompt() async throws {
        let (model, preferences) = try fixture()
        var status = AVAuthorizationStatus.notDetermined
        var microphoneRequests = 0
        var accessibilityRequests = 0
        var pendingReply: CheckedContinuation<Bool, Never>?
        let dictation = QuickDictation(recorder: model, preferences: preferences,
            isAccessibilityTrusted: { false }, promptForAccessibility: { accessibilityRequests += 1 })
        let permissions = LaunchPermissions(microphoneStatus: { status }, requestMicrophone: {
            microphoneRequests += 1
            return await withCheckedContinuation { pendingReply = $0 }
        }, openMicrophoneSettings: { XCTFail("The microphone prompt is already pending") })
        let first = Task { await permissions.prepare(model: model, dictation: dictation) }
        for _ in 0..<1_000 {
            if pendingReply != nil { break }
            await Task.yield()
        }
        guard let reply = pendingReply else {
            first.cancel()
            XCTFail("Launch setup did not reach the injected permission request")
            return
        }
        await permissions.prepare(model: model, dictation: dictation)
        XCTAssertEqual(microphoneRequests, 1)
        XCTAssertEqual(accessibilityRequests, 0)
        XCTAssertFalse(permissions.checked)
        status = .authorized
        reply.resume(returning: true)
        await first.value
        XCTAssertTrue(permissions.checked)
        XCTAssertEqual(microphoneRequests, 1)
        XCTAssertEqual(accessibilityRequests, 1)
    }
}

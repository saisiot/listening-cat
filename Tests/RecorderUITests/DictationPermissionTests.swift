import AppKit
import XCTest
@testable import RecorderApp
@testable import RecorderCapture

final class DictationPermissionTests: XCTestCase {
    @MainActor private func preferences() throws -> UserDefaults {
        let suite = "dictation-permissions-\(UUID())"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { preferences.removePersistentDomain(forName: suite) }
        return preferences
    }

    @MainActor func testDefaultsOnAndPersistsOptOutWithoutPromptingOnLaunch() throws {
        let preferences = try preferences()
        let model = CaptureSessionController(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let dictation = QuickDictation(recorder: model, preferences: preferences,
            isAccessibilityTrusted: { false }, promptForAccessibility: { XCTFail("Opening settings must be intentional") })
        XCTAssertTrue(dictation.automaticallyRequestPermission)
        dictation.automaticallyRequestPermission = false
        let relaunched = QuickDictation(recorder: model, preferences: preferences,
            isAccessibilityTrusted: { false }, promptForAccessibility: { XCTFail("Launch must not prompt") })
        XCTAssertFalse(relaunched.automaticallyRequestPermission)
        XCTAssertTrue(relaunched.prepareAutomaticInputPermission(), "Opt-out preserves clipboard-only dictation")
    }

    @MainActor func testPromptAlwaysRequiresANewStartEvenIfPermissionBecomesGranted() throws {
        var trusted = false
        var requests = 0
        let model = CaptureSessionController(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let dictation = QuickDictation(recorder: model, preferences: try preferences(),
            isAccessibilityTrusted: { trusted }, promptForAccessibility: { requests += 1; trusted = true })
        XCTAssertFalse(dictation.prepareAutomaticInputPermission(), "A system prompt may change the input target")
        XCTAssertEqual(requests, 1)
        XCTAssertFalse(dictation.active)
        XCTAssertTrue(dictation.accessibilityGranted)
        XCTAssertTrue(dictation.prepareAutomaticInputPermission())
        dictation.requestAccessibility()
        XCTAssertEqual(requests, 1, "Granted permission must not reopen System Settings")
        trusted = false
        XCTAssertFalse(dictation.prepareAutomaticInputPermission(), "Recheck revoked permission on the next start")
        XCTAssertEqual(requests, 2)
    }

    @MainActor func testManualRequestWorksWithAutomaticRequestDisabled() throws {
        var requests = 0
        let model = CaptureSessionController(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let dictation = QuickDictation(recorder: model, preferences: try preferences(),
            isAccessibilityTrusted: { false }, promptForAccessibility: { requests += 1 })
        dictation.automaticallyRequestPermission = false
        XCTAssertTrue(dictation.prepareAutomaticInputPermission())
        XCTAssertEqual(requests, 0)
        dictation.requestAccessibility()
        XCTAssertEqual(requests, 1)
        XCTAssertFalse(dictation.accessibilityGranted)
    }

    @MainActor func testMissingMicrophoneGuidancePrecedesPermissionsAndInputReservation() async throws {
        #if RECORDER_UI_TESTING
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("missing-mic-\(UUID())")
        let preferences = try preferences()
        let model = CaptureSessionController(root: root, preferences: preferences)
        model.showInterfacePreview(.ended)
        model.selectedDeviceID = ""
        let dictation = QuickDictation(recorder: model, preferences: preferences,
            isAccessibilityTrusted: { false }, promptForAccessibility: { XCTFail("Select a microphone before changing focus for permissions") })
        defer { dictation.dismissPanel() }
        let clipboardCount = NSPasteboard.general.changeCount
        dictation.toggleFromMenu()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(dictation.microphoneSelectionRequired)
        XCTAssertEqual(dictation.phase, .idle)
        XCTAssertTrue(model.canManageRecords)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        XCTAssertEqual(NSPasteboard.general.changeCount, clipboardCount)
        dictation.showInterfacePreview(.idle)
        let pasteboard = NSPasteboard(name: .init("missing-mic-copy-\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(dictation.copyLastResult(to: pasteboard))
        XCTAssertFalse(dictation.microphoneSelectionRequired)
        XCTAssertEqual(dictation.delivery, .copied)
        #else
        throw XCTSkip("Synthetic recorder states require RECORDER_UI_TESTING")
        #endif
    }

    @MainActor func testMenuStartRequestsBeforeReservingOrOpeningMicrophone() async throws {
        #if RECORDER_UI_TESTING
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("permission-gate-\(UUID())")
        let preferences = try preferences()
        let model = CaptureSessionController(root: root, preferences: preferences)
        model.showInterfacePreview(.ended)
        var requests = 0
        let dictation = QuickDictation(recorder: model, preferences: preferences,
            isAccessibilityTrusted: { false }, promptForAccessibility: { requests += 1 })
        defer { dictation.dismissPanel() }
        let clipboardCount = NSPasteboard.general.changeCount
        dictation.toggleFromMenu()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(dictation.phase, .idle)
        XCTAssertFalse(dictation.pendingStart)
        XCTAssertTrue(dictation.pasteBlockedByPermission)
        XCTAssertTrue(model.canManageRecords, "Permission prompting must not reserve the microphone")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        XCTAssertEqual(NSPasteboard.general.changeCount, clipboardCount)
        dictation.refreshAccessibility()
        XCTAssertEqual(requests, 1, "Refreshing settings must not prompt again")
        model.showInterfacePreview(.recording)
        dictation.toggleFromMenu()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(requests, 1, "An active recording must not be interrupted with permission prompts")
        #else
        throw XCTSkip("Synthetic recorder states require RECORDER_UI_TESTING")
        #endif
    }
}

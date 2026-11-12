import Foundation
import XCTest
@testable import RecorderCapture

final class AppleSpeechFailureTests: XCTestCase {
    func testXPCFailureIsRecognizedDirectlyAndThroughUnderlyingError() {
        for code in [NSXPCConnectionInterrupted, NSXPCConnectionInvalid] {
            let xpc = NSError(domain: NSCocoaErrorDomain, code: code,
                              userInfo: [NSLocalizedDescriptionKey: "private transcript /private/audio.wav"])
            XCTAssertEqual(AppleSpeechFailure.classify(error: xpc), .serviceUnavailable)
            let wrapped = NSError(domain: "SyntheticSpeechProvider", code: 1,
                                  userInfo: [NSUnderlyingErrorKey: xpc])
            XCTAssertEqual(AppleSpeechFailure.classify(error: wrapped), .serviceUnavailable)
        }
    }

    func testOnlyRecognizedErrorsPermitRecoveryAndDescriptionsNeverExposeProviderData() {
        let raw = NSError(domain: "SyntheticSpeechProvider", code: NSXPCConnectionInvalid,
                          userInfo: [NSLocalizedDescriptionKey: "private transcript /private/audio.wav"])
        let unknown = AppleSpeechFailure.classify(error: raw)
        XCTAssertEqual(unknown, .preparationFailed, "A matching numeric code in another domain is not XPC evidence")
        XCTAssertFalse(unknown.canRetryPreparation)
        XCTAssertFalse(unknown.localizedDescription.contains("private"))
        for failure in [AppleSpeechFailure.serviceUnavailable, .modelStateUnknown, .preparationTimedOut] {
            XCTAssertTrue(failure.canRetryPreparation)
            XCTAssertEqual(AppleSpeechFailure.classify(error: failure), failure)
        }
        for failure in [AppleSpeechFailure.unsupported, .permissionDenied, .preparationFailed] {
            XCTAssertFalse(failure.canRetryPreparation)
        }
        XCTAssertEqual(AppleSpeechFailure.classify(error: AsyncDeadlineError.timedOut), .preparationTimedOut)
    }

    func testKnownPermissionErrorsAreNotRetriedOrPresentedAsMissingModel() {
        for code in [CocoaError.fileReadNoPermission, CocoaError.fileWriteNoPermission] {
            let failure = AppleSpeechFailure.classify(error: NSError(domain: NSCocoaErrorDomain, code: code.rawValue))
            XCTAssertEqual(failure, .permissionDenied)
            XCTAssertFalse(failure.canRetryPreparation)
            XCTAssertTrue(failure.localizedDescription.contains("권한"))
            XCTAssertFalse(failure.localizedDescription.contains("설치"))
        }
    }

    func testAssetQueriesMustBothConfirmInstallationOtherwiseStateIsUncertain() {
        XCTAssertEqual(AppleSpeechAvailability.verified(localeInstalled: true, assetsInstalled: true), .ready)
        for (localeInstalled, assetsInstalled) in [(false, false), (false, true), (true, false)] {
            let state = AppleSpeechAvailability.verified(localeInstalled: localeInstalled, assetsInstalled: assetsInstalled)
            XCTAssertEqual(state, .needsVerification)
            XCTAssertFalse(state.description.contains("다운로드 필요"))
        }
    }

    func testCancelledStartDoesNotQueryAssetsOrBecomeRetryableFailure() async {
        let stream = LocalSpeechStream()
        let operation = Task {
            while !Task.isCancelled { await Task.yield() }
            try await stream.start(sampleRate: 16_000, onResult: { _ in XCTFail("Cancelled start must not produce results") },
                                   onFailure: { _ in XCTFail("Cancelled start must not report engine failure") })
        }
        operation.cancel()
        do { try await operation.value; XCTFail("Cancellation must be preserved") }
        catch is CancellationError { }
        catch { XCTFail("Unexpected replacement of CancellationError: \(error)") }
    }
}

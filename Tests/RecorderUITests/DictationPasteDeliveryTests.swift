import AppKit
import XCTest
@testable import RecorderApp

final class DictationPasteDeliveryTests: XCTestCase {
    @MainActor func testReleasedModifiersPostImmediatelyAndOnlyOnceToOriginalPID() async throws {
        let fixture = PasteDeliveryFixture()
        let outcome = try await fixture.deliver()
        XCTAssertEqual(outcome, .requested)
        XCTAssertEqual(fixture.postedPIDs, [20])
        XCTAssertEqual(fixture.waitCount, 0)
    }

    @MainActor func testCtrlHeldPastOld150msWindowWaitsUntilRelease() async throws {
        let fixture = PasteDeliveryFixture()
        fixture.modifiers = .maskControl
        fixture.onWait = { if fixture.waitCount == 12 { fixture.modifiers = [] } }
        let outcome = try await fixture.deliver()
        XCTAssertEqual(outcome, .requested)
        XCTAssertEqual(fixture.waitCount, 12, "Simulates releasing Ctrl after 600ms")
        XCTAssertEqual(fixture.postedPIDs, [20])
    }

    @MainActor func testEveryHeldShortcutModifierHasABoundedWait() async throws {
        let modifiers: [CGEventFlags] = [.maskControl, .maskAlternate, .maskShift, .maskCommand]
        for modifier in modifiers {
            let fixture = PasteDeliveryFixture()
            fixture.modifiers = modifier
            let outcome = try await fixture.deliver()
            XCTAssertEqual(outcome, .modifiersHeld)
            XCTAssertEqual(fixture.waitCount, 30)
            XCTAssertTrue(fixture.postedPIDs.isEmpty)
        }
    }

    @MainActor func testForegroundChangeWhileWaitingNeverPastesIntoNewApp() async throws {
        let fixture = PasteDeliveryFixture()
        fixture.modifiers = .maskControl
        fixture.onWait = { fixture.frontmostPID = 30; fixture.modifiers = [] }
        let outcome = try await fixture.deliver()
        XCTAssertEqual(outcome, .targetChanged)
        XCTAssertTrue(fixture.postedPIDs.isEmpty)
        XCTAssertEqual(fixture.waitCount, 1)
    }

    @MainActor func testClipboardChangeWhileWaitingNeverPastesUnrelatedText() async throws {
        let fixture = PasteDeliveryFixture()
        fixture.modifiers = .maskControl
        fixture.onWait = { fixture.changeCount += 1; fixture.modifiers = [] }
        let outcome = try await fixture.deliver()
        XCTAssertEqual(outcome, .clipboardChanged)
        XCTAssertTrue(fixture.postedPIDs.isEmpty)
    }

    @MainActor func testReplacedOrCancelledSessionCannotDeliverLateResult() async throws {
        let fixture = PasteDeliveryFixture()
        fixture.modifiers = .maskControl
        fixture.onWait = { fixture.current = false; fixture.modifiers = [] }
        let outcome = try await fixture.deliver()
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertTrue(fixture.postedPIDs.isEmpty)
    }

    @MainActor func testCancellationDuringWaitReturnsWithoutPosting() async throws {
        let fixture = PasteDeliveryFixture()
        fixture.modifiers = .maskControl
        fixture.onWait = { throw CancellationError() }
        let outcome = try await fixture.deliver()
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertTrue(fixture.postedPIDs.isEmpty)
    }

    @MainActor func testDeniedAccessibilityIsActionableAndDoesNotWait() async throws {
        let fixture = PasteDeliveryFixture()
        fixture.trusted = false
        let outcome = try await fixture.deliver()
        XCTAssertEqual(outcome, .needsAccessibility)
        XCTAssertTrue(outcome.message.contains("손쉬운 사용"))
        XCTAssertEqual(fixture.waitCount, 0)
        XCTAssertTrue(fixture.postedPIDs.isEmpty)
    }

    @MainActor func testPermissionRevocationDuringWaitPreventsPaste() async throws {
        let fixture = PasteDeliveryFixture()
        fixture.modifiers = .maskControl
        fixture.onWait = { fixture.trusted = false; fixture.modifiers = [] }
        let outcome = try await fixture.deliver()
        XCTAssertEqual(outcome, .needsAccessibility)
        XCTAssertTrue(fixture.postedPIDs.isEmpty)
    }

    @MainActor func testMissingOrOwnAppTargetNeverReceivesPaste() async throws {
        let targets: [pid_t?] = [nil, 10]
        for target in targets {
            let fixture = PasteDeliveryFixture()
            let outcome = try await fixture.deliver(targetPID: target)
            XCTAssertEqual(outcome, .noTarget)
            XCTAssertEqual(fixture.waitCount, 0)
            XCTAssertTrue(fixture.postedPIDs.isEmpty)
        }
    }

    @MainActor func testEventCreationFailureIsNotReportedAsRequested() async throws {
        let fixture = PasteDeliveryFixture()
        fixture.postSucceeds = false
        let outcome = try await fixture.deliver()
        XCTAssertEqual(outcome, .eventCreationFailed)
        XCTAssertEqual(fixture.postedPIDs, [20])
        XCTAssertEqual(fixture.waitCount, 0)
    }
}

/// Pure state changes model asynchronous events; no microphone, clipboard, keys,
/// accessibility queries, timer delays or real application focus are used.
@MainActor private final class PasteDeliveryFixture {
    var trusted = true
    var frontmostPID: pid_t? = 20
    var modifiers: CGEventFlags = []
    var changeCount = 7
    var current = true
    var postSucceeds = true
    var postedPIDs: [pid_t] = []
    var waitCount = 0
    var onWait: (() throws -> Void)?

    func deliver(targetPID: pid_t? = 20) async throws -> DictationPasteDelivery.Outcome {
        try await DictationPasteDelivery.deliver(targetPID: targetPID, ownPID: 10, expectedChangeCount: 7,
            environment: .init(trusted: { self.trusted }, frontmostPID: { self.frontmostPID },
                modifiers: { self.modifiers }, clipboardChangeCount: { self.changeCount },
                isCurrent: { self.current }, postPaste: { pid in
                    self.postedPIDs.append(pid)
                    return self.postSucceeds
                }, wait: {
                    self.waitCount += 1
                    try self.onWait?()
                }))
    }
}

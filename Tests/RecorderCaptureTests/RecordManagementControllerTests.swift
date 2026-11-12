import XCTest
import RecorderCore
@testable import RecorderCapture

final class RecordManagementControllerTests: XCTestCase {
    @MainActor func testReviewTrashRestoreAndMergeReloadWithoutPlaying() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("review-controller-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let originals = try makeRecords(root: root)
        let model = CaptureSessionController(root: root)
        await model.initialize()
        XCTAssertTrue(model.canManageRecords)
        await model.selectSession(originals[0])
        XCTAssertEqual(model.selectedSessionID, originals[0].id)
        XCTAssertTrue(model.canUsePlayback)
        XCTAssertTrue(model.playback.canPlay)
        XCTAssertFalse(model.playback.isPlaying)
        await model.trashRecords([originals[0].id])
        XCTAssertNil(model.selectedSessionID)
        XCTAssertTrue(model.segments.isEmpty)
        XCTAssertFalse(model.playback.isLoaded)
        XCTAssertTrue(model.canStart)
        XCTAssertEqual(model.trashedSessions.map(\.id), [originals[0].id])
        await model.restoreRecords([originals[0].id])
        XCTAssertTrue(model.trashedSessions.isEmpty)
        XCTAssertEqual(model.sessions.count, 2)
        await model.mergeRecords(originals.map(\.id), title: "통합 화면 시험")
        XCTAssertEqual(model.title, "통합 화면 시험")
        XCTAssertEqual(model.sessions.count, 3)
        XCTAssertEqual(model.selectedSnapshot?.session.sourceSessionIDs, originals.map(\.id))
        XCTAssertEqual(model.segments.map(\.text), ["가상 문장 0", "가상 문장 1"])
        XCTAssertEqual(model.playback.durationMS, 2_000)
        XCTAssertFalse(model.playback.isPlaying)
        XCTAssertNil(model.errorMessage)
        // Export pointer follows the newly selected merged record, without altering originals.
        let id = try XCTUnwrap(model.selectedSessionID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("read/\(id.uuidString)/current.json").path))
        XCTAssertNotNil(model.managementMessage)
        model.prepareNewRecording()
        XCTAssertNil(model.managementMessage)
        XCTAssertFalse(model.playback.isLoaded)
        XCTAssertNil(model.selectedSnapshot)
        await model.shutdown()
    }

    @MainActor func testRejectedManagementRequestsPreserveSelectionAndLibrary() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("review-rejection-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let originals = try makeRecords(root: root)
        let model = CaptureSessionController(root: root)
        await model.initialize()
        await model.selectSession(originals[0])
        await model.trashRecords([originals[0].id, UUID()])
        XCTAssertNotNil(model.errorMessage)
        XCTAssertNil(model.managementMessage)
        XCTAssertEqual(model.selectedSessionID, originals[0].id)
        XCTAssertEqual(Set(model.sessions.map(\.id)), Set(originals.map(\.id)))
        XCTAssertTrue(model.trashedSessions.isEmpty)
        XCTAssertFalse(model.busy)
        XCTAssertTrue(model.canManageRecords)
        await model.mergeRecords([originals[0].id, originals[0].id], title: "Invalid duplicate")
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.selectedSessionID, originals[0].id)
        XCTAssertEqual(model.sessions.count, 2)
        XCTAssertTrue(model.playback.isLoaded)
        XCTAssertFalse(model.playback.isPlaying)
        await model.shutdown()
    }

    @MainActor func testExportFailureStillReflectsCommittedTrashAndRestore() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("review-export-failure-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let originals = try makeRecords(root: root)
        let model = CaptureSessionController(root: root)
        await model.initialize()
        await model.selectSession(originals[0])
        // A file at the export directory path deterministically fails export without harming the DB.
        try Data("export blocked".utf8).write(to: root.appendingPathComponent("read"))
        await model.trashRecords([originals[0].id])
        XCTAssertNil(model.selectedSessionID)
        XCTAssertEqual(model.trashedSessions.map(\.id), [originals[0].id])
        XCTAssertTrue(model.errorMessage?.contains("변경은 저장됐지만") == true)
        XCTAssertNotNil(model.managementMessage)
        XCTAssertFalse(model.playback.isLoaded)
        XCTAssertFalse(model.busy)
        await model.restoreRecords([originals[0].id])
        XCTAssertEqual(model.sessions.count, 2)
        XCTAssertTrue(model.trashedSessions.isEmpty)
        XCTAssertTrue(model.errorMessage?.contains("변경은 저장됐지만") == true)
        try FileManager.default.removeItem(at: root.appendingPathComponent("read"))
        await model.trashRecords([originals[0].id])
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("read/\(originals[0].id.uuidString)/current.json").path))
        await model.shutdown()
    }

    @MainActor func testRenameRefreshesSelectedAndOtherRecordsWithoutResettingPlayback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rename-controller-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let originals = try makeRecords(root: root)
        let model = CaptureSessionController(root: root)
        await model.initialize()
        await model.selectSession(originals[0])
        model.playback.seek(toMS: 500)
        let segments = model.segments
        let renamed = await model.renameRecord(originals[0].id, title: "  새 이름  ")
        XCTAssertTrue(renamed)
        XCTAssertEqual(model.title, "새 이름")
        XCTAssertEqual(model.selectedSnapshot?.session.title, "새 이름")
        XCTAssertEqual(model.sessions.first?.title, "새 이름")
        XCTAssertEqual(model.playback.positionMS, 500)
        XCTAssertEqual(model.segments, segments)
        let otherRenamed = await model.renameRecord(originals[1].id, title: "다른 기록")
        XCTAssertTrue(otherRenamed)
        XCTAssertEqual(model.title, "새 이름")
        XCTAssertEqual(model.selectedSessionID, originals[0].id)
        XCTAssertEqual(model.playback.positionMS, 500)
        XCTAssertEqual(model.sessions.last?.title, "다른 기록")
        let rejected = await model.renameRecord(originals[0].id, title: "  ")
        XCTAssertFalse(rejected)
        XCTAssertEqual(model.title, "새 이름")
        XCTAssertNotNil(model.errorMessage)
        await model.shutdown()
    }

    @MainActor func testRenameReportsCommittedChangeWhenExportFails() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rename-export-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let originals = try makeRecords(root: root)
        let model = CaptureSessionController(root: root)
        await model.initialize()
        await model.selectSession(originals[0])
        try Data("blocked".utf8).write(to: root.appendingPathComponent("read"))
        let renamed = await model.renameRecord(originals[0].id, title: "저장된 이름")
        XCTAssertTrue(renamed)
        XCTAssertEqual(model.title, "저장된 이름")
        XCTAssertTrue(model.errorMessage?.contains("변경은 저장됐지만") == true)
        XCTAssertFalse(model.busy)
        await model.shutdown()
    }

    @MainActor func testInterruptedRecordCanStartNewDraft() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("interrupted-new-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let store = try RecorderStore(root: root)
            let record = try store.createSession(title: "중단된 기록")
            try store.transition(record.id, to: .interrupted, atMS: 0)
        }
        let model = CaptureSessionController(root: root)
        await model.initialize()
        await model.selectSession(try XCTUnwrap(model.sessions.first))
        XCTAssertEqual(model.captureState, .interrupted)
        model.prepareNewRecording()
        XCTAssertNil(model.captureState)
        XCTAssertNil(model.selectedSessionID)
        XCTAssertEqual(model.title, "새 녹음")
        XCTAssertEqual(model.sessions.count, 1)
        await model.shutdown()
    }

    private func makeRecords(root: URL) throws -> [Session] {
        let store = try RecorderStore(root: root)
        return try (0..<2).map { index in
            let session = try store.createSession(title: "가상 기록 \(index)")
            _ = try store.appendAudio(sessionID: session.id, captureRunID: UUID(), sampleStart: 0, sessionStartMS: 0,
                                      samples: [Int16](repeating: 0, count: 16_000))
            _ = try store.applyTranscript(TranscriptSegment(id: UUID(), sessionID: session.id, sourceRunID: UUID(), revision: 1,
                orderKey: 0, startMS: 0, endMS: 1_000, text: "가상 문장 \(index)", state: .final))
            try store.transition(session.id, to: .ended, atMS: 1_000)
            return try store.session(session.id)
        }
    }
}

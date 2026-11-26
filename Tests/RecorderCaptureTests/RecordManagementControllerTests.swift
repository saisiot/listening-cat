import XCTest
import RecorderCore
@testable import RecorderCapture

final class RecordManagementControllerTests: XCTestCase {
    @MainActor func testConcurrentStartupShowsLibraryBeforeClosedAudioReviewAndRefreshesSelection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("startup-review-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let completed: Session
        let unfinished: Session
        do {
            let store = try RecorderStore(root: root)
            completed = try store.createSession(title: "완료 기록")
            let chunk = try store.appendAudio(sessionID: completed.id, captureRunID: UUID(), sampleStart: 0,
                                              sessionStartMS: 0, samples: [Int16](repeating: 0, count: 16_000))
            try store.transition(completed.id, to: .ended, atMS: 1_000)
            unfinished = try store.createSession(title: "중단 전 기록")
            let changed = try WaveFile.encode(samples: [Int16](repeating: 1, count: 16_000), sampleRate: 16_000, channels: 1)
            try changed.write(to: root.appendingPathComponent(chunk.relativePath))
        }

        let model = CaptureSessionController(root: root)
        async let first: Void = model.initialize()
        async let second: Void = model.initialize()
        _ = await (first, second)
        XCTAssertTrue(model.ready)
        XCTAssertFalse(model.busy)
        XCTAssertTrue(model.canManageRecords)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.title, "새 녹음")
        XCTAssertNil(model.selectedSessionID)
        XCTAssertNil(model.selectedSnapshot)
        let entry = try XCTUnwrap(model.sessions.first { $0.id == completed.id })
        XCTAssertEqual(model.sessions.first { $0.id == unfinished.id }?.captureState, .interrupted)
        XCTAssertEqual(model.recordedDuration(for: completed.id), 1_000)
        XCTAssertEqual(model.recordingAudioFormats, [completed.id: .wav])

        await model.selectSession(entry)
        XCTAssertEqual(model.selectedSessionID, completed.id)
        try await withAsyncDeadline(timeout: .seconds(10)) { @MainActor in
            while model.recordedDuration(for: completed.id) != 0 || model.selectedSnapshot?.audio.first?.integrity != "damaged" {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        XCTAssertEqual(model.title, "완료 기록")
        XCTAssertEqual(model.selectedSessionID, completed.id)
        XCTAssertEqual(model.selectedSnapshot?.recordedDurationMS, 0)
        XCTAssertNil(model.recordingAudioFormats[completed.id])
        XCTAssertTrue(model.selectedSnapshot?.gaps.contains { $0.kind == "audio_damaged" } == true)
        await model.shutdown()
    }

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

    @MainActor func testCompressAudioRefreshesSelectedRecordingAndPreservesPlaybackPosition() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("compress-controller-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let originals = try makeRecords(root: root, durationSeconds: 2)
        let model = CaptureSessionController(root: root)
        await model.initialize()
        XCTAssertTrue(model.compressedAudioSessionIDs.isEmpty)
        XCTAssertEqual(model.recordingAudioFormats, [originals[0].id: .wav, originals[1].id: .wav])
        XCTAssertFalse(model.hasCompressibleAudio)
        await model.selectSession(originals[0])
        XCTAssertTrue(model.canCompressAudio)
        model.playback.seek(toMS: 500)
        let segments = model.segments

        await model.compressAudio(sessionID: originals[1].id)
        XCTAssertTrue(model.compressedAudioSessionIDs.isEmpty)
        XCTAssertTrue(model.canCompressAudio)
        await model.compressAudio(sessionID: originals[0].id)

        XCTAssertEqual(model.compressedAudioSessionIDs, [originals[0].id])
        XCTAssertEqual(model.recordingAudioFormats, [originals[0].id: .opus, originals[1].id: .wav])
        XCTAssertEqual(model.selectedSessionID, originals[0].id)
        XCTAssertEqual(model.segments, segments)
        XCTAssertEqual(model.selectedSnapshot?.audio.first?.relativePath.hasSuffix(".caf"), true)
        XCTAssertEqual(model.recordedDuration(for: originals[0].id), 2_000)
        XCTAssertEqual(model.playback.positionMS, 500)
        XCTAssertTrue(model.playback.canPlay)
        XCTAssertFalse(model.playback.isPlaying)
        XCTAssertFalse(model.hasCompressibleAudio)
        XCTAssertFalse(model.compressingAudio)
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.managementMessage?.contains("→") == true)

        await model.selectSession(originals[1])
        XCTAssertTrue(model.canCompressAudio)
        XCTAssertEqual(model.compressedAudioSessionIDs, [originals[0].id])
        await model.shutdown()
    }

    @MainActor func testAudioFormatsAppearAtStartupAndFollowMixedMergesAndTrash() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("compression-indicators-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let originals = try makeRecords(root: root, durationSeconds: 2)
        let compressed = originals[0].id
        do {
            let store = try RecorderStore(root: root)
            XCTAssertTrue(try store.compressAudio(sessionID: compressed).didCompress)
            try store.trashSessions([compressed])
        }
        let model = CaptureSessionController(root: root)
        await model.initialize()
        XCTAssertNil(model.selectedSessionID)
        XCTAssertEqual(model.compressedAudioSessionIDs, [compressed])
        XCTAssertEqual(model.recordingAudioFormats, [compressed: .opus, originals[1].id: .wav])
        XCTAssertEqual(model.trashedSessions.map(\.id), [compressed])

        await model.restoreRecords([compressed])
        XCTAssertEqual(model.compressedAudioSessionIDs, [compressed])
        await model.mergeRecords(originals.map(\.id), title: "CAF와 WAV 합치기")
        let merged = try XCTUnwrap(model.selectedSessionID)
        XCTAssertEqual(model.selectedSnapshot?.audio.map(\.isVerifiedCompressedAudio), [true, false])
        XCTAssertEqual(model.compressedAudioSessionIDs, [compressed, merged])
        XCTAssertEqual(model.recordingAudioFormats[merged], .mixed)

        await model.trashRecords([merged])
        XCTAssertNil(model.selectedSessionID)
        XCTAssertEqual(model.compressedAudioSessionIDs, [compressed, merged])
        XCTAssertEqual(model.recordingAudioFormats[merged], .mixed)
        XCTAssertEqual(model.trashedSessions.map(\.id), [merged])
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

    private func makeRecords(root: URL, durationSeconds: Int = 1) throws -> [Session] {
        let store = try RecorderStore(root: root)
        return try (0..<2).map { index in
            let session = try store.createSession(title: "가상 기록 \(index)")
            _ = try store.appendAudio(sessionID: session.id, captureRunID: UUID(), sampleStart: 0, sessionStartMS: 0,
                                      samples: [Int16](repeating: 0, count: 16_000 * durationSeconds))
            _ = try store.applyTranscript(TranscriptSegment(id: UUID(), sessionID: session.id, sourceRunID: UUID(), revision: 1,
                orderKey: 0, startMS: 0, endMS: 1_000, text: "가상 문장 \(index)", state: .final))
            try store.transition(session.id, to: .ended, atMS: Int64(durationSeconds) * 1_000)
            return try store.session(session.id)
        }
    }
}

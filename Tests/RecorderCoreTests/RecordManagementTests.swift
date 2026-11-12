import XCTest
@testable import RecorderCore

final class RecordManagementTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("record-management-\(UUID())")
    }
    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }
    private func make(_ store: RecorderStore, title: String = "가상 기록", company: String = "synthetic-company") throws -> Session {
        try store.createSession(title: title, companyID: company, projectID: "synthetic-project")
    }
    private func addSentence(_ store: RecorderStore, _ session: Session, order: Int64, end: Int64, text: String, speaker: String = "unknown") throws -> TranscriptSegment {
        let segment = TranscriptSegment(id: UUID(), sessionID: session.id, sourceRunID: UUID(), revision: 1,
                                        orderKey: order, startMS: max(0, end - 500), endMS: end, text: text, state: .final, speaker: speaker)
        XCTAssertTrue(try store.applyTranscript(segment))
        return segment
    }
    private func audio(_ store: RecorderStore, _ session: Session, start: Int64 = 0) throws -> AudioChunk {
        try store.appendAudio(sessionID: session.id, captureRunID: UUID(), sampleStart: 0, sessionStartMS: start,
                              samples: [Int16](repeating: 42, count: 16_000))
    }
    func testRenamePersistsAndPreservesContentWithAudit() throws {
        var store: RecorderStore? = try RecorderStore(root: root)
        let record = try make(store!)
        _ = try audio(store!, record)
        _ = try addSentence(store!, record, order: 0, end: 1_000, text: "보존할 전사")
        try store!.transition(record.id, to: .ended, atMS: 1_000)
        let before = try store!.snapshot(record.id)
        try store!.renameSession(record.id, title: "  변경한 이름\n")
        let renamed = try store!.snapshot(record.id)
        XCTAssertEqual(renamed.session.title, "변경한 이름")
        XCTAssertEqual(renamed.audio, before.audio)
        XCTAssertEqual(renamed.segments, before.segments)
        XCTAssertEqual(renamed.session.id, before.session.id)
        XCTAssertEqual(renamed.events.filter { $0.kind == "session.renamed" }.count, 1)
        try store!.renameSession(record.id, title: "변경한 이름")
        XCTAssertEqual(try store!.snapshot(record.id).cursor, renamed.cursor)
        store = nil
        store = try RecorderStore(root: root)
        XCTAssertEqual(try store!.session(record.id).title, "변경한 이름")
    }

    func testRenameRejectsInvalidActiveAndTrashedRecordsWithoutChanges() throws {
        let store = try RecorderStore(root: root)
        let record = try make(store)
        for state in [CaptureState.recording, .paused, .ended] {
            if state != .recording { try store.transition(record.id, to: state, atMS: 0) }
            let before = try store.snapshot(record.id)
            XCTAssertThrowsError(try store.renameSession(record.id, title: " \n"))
            if state != .ended { XCTAssertThrowsError(try store.renameSession(record.id, title: "변경")) }
            XCTAssertEqual(try store.snapshot(record.id).cursor, before.cursor)
        }
        try store.trashSessions([record.id])
        XCTAssertThrowsError(try store.renameSession(record.id, title: "변경"))
        XCTAssertThrowsError(try store.renameSession(UUID(), title: "변경"))
        XCTAssertEqual(try store.session(record.id).title, record.title)
        let interrupted = try make(store)
        try store.transition(interrupted.id, to: .interrupted, atMS: 0)
        try store.renameSession(interrupted.id, title: "복구된 기록")
        XCTAssertEqual(try store.session(interrupted.id).title, "복구된 기록")
    }

    func testLegacySessionPayloadAndTrashRestoreAcrossRestart() throws {
        var store: RecorderStore? = try RecorderStore(root: root)
        let session = try make(store!)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONCodec.encode(session)) as? [String: Any])
        object.removeValue(forKey: "trashedAt"); object.removeValue(forKey: "sourceSessionIDs")
        let legacy = try JSONCodec.decode(Session.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(legacy.trashedAt); XCTAssertNil(legacy.sourceSessionIDs); XCTAssertFalse(legacy.isTrashed)
        let chunk = try audio(store!, session)
        let sentence = try addSentence(store!, session, order: 0, end: 1_000, text: "보존할 원문")
        try store!.transition(session.id, to: .ended, atMS: 1_000)
        let before = try store!.snapshot(session.id)
        try store!.trashSessions([session.id])
        XCTAssertEqual(try store!.listSessions().count, 0)
        XCTAssertEqual(try store!.listSessions(includeTrashed: true).count, 1)
        XCTAssertTrue(try store!.session(session.id).isTrashed)
        XCTAssertThrowsError(try store!.reopenSession(session.id, atMS: 1_000))
        XCTAssertThrowsError(try store!.transition(session.id, to: .recording, atMS: 1_000))
        XCTAssertThrowsError(try store!.appendAudio(sessionID: session.id, captureRunID: UUID(), sampleStart: 0, sessionStartMS: 1_000, samples: [Int16](repeating: 0, count: 16_000)))
        XCTAssertThrowsError(try store!.applyTranscript(sentence))
        store = nil
        store = try RecorderStore(root: root)
        try store!.restoreSessions([session.id])
        let restored = try store!.snapshot(session.id)
        XCTAssertEqual(restored.session, before.session)
        XCTAssertEqual(restored.audio, before.audio); XCTAssertEqual(restored.segments, before.segments)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(chunk.relativePath)).count, chunk.byteCount)
        XCTAssertEqual(restored.events.filter { $0.kind == "session.trashed" }.count, 1)
        XCTAssertEqual(restored.events.filter { $0.kind == "session.restored" }.count, 1)
    }
    func testTrashBatchRejectsActiveAndMissingWithoutPartialChanges() throws {
        let store = try RecorderStore(root: root)
        let closed = try make(store); try store.transition(closed.id, to: .ended, atMS: 0)
        let active = try make(store)
        let original = try store.snapshot(closed.id)
        XCTAssertThrowsError(try store.trashSessions([closed.id, active.id]))
        try store.transition(active.id, to: .paused, atMS: 0)
        XCTAssertThrowsError(try store.trashSessions([closed.id, active.id]))
        XCTAssertThrowsError(try store.trashSessions([closed.id, UUID()]))
        XCTAssertThrowsError(try store.trashSessions([closed.id, closed.id]))
        XCTAssertEqual(try store.snapshot(closed.id).cursor, original.cursor)
        XCTAssertFalse(try store.session(closed.id).isTrashed)
    }
    func testMergeUsesExplicitOrderCopiesAudioClosesGapsAndPreservesSources() throws {
        let store = try RecorderStore(root: root)
        let first = try make(store, title: "첫 원본")
        let firstAudio = try audio(store, first)
        let firstText = try addSentence(store, first, order: 10, end: 2_000, text: "첫째", speaker: "화자 A")
        try store.transition(first.id, to: .interrupted, atMS: 1_500)
        let second = try make(store, title: "둘째 원본")
        let secondAudio = try audio(store, second, start: 500)
        let secondText = try addSentence(store, second, order: 9, end: 1_500, text: "둘째", speaker: "화자 B")
        try store.transition(second.id, to: .ended, atMS: 1_500)
        let beforeFirst = try store.snapshot(first.id), beforeSecond = try store.snapshot(second.id)
        let originalBytes = try [firstAudio, secondAudio].map { try Data(contentsOf: root.appendingPathComponent($0.relativePath)) }
        let merged = try store.mergeSessions([second.id, first.id], title: "합친 가상 기록")
        let result = try store.snapshot(merged.id)
        XCTAssertEqual(merged.captureState, .ended); XCTAssertEqual(merged.sourceSessionIDs, [second.id, first.id])
        XCTAssertEqual(result.segments.map(\.text), ["둘째", "첫째"])
        XCTAssertEqual(result.segments.map(\.speaker), ["화자 B", "화자 A"])
        XCTAssertEqual(result.segments.map(\.endMS), [1_500, 3_500])
        XCTAssertEqual(result.audio.map(\.sessionStartMS), [500, 1_500])
        XCTAssertEqual(result.recordedDurationMS, 2_000)
        XCTAssertTrue(Set(result.audio.map(\.id)).isDisjoint(with: [firstAudio.id, secondAudio.id]))
        XCTAssertTrue(Set(result.audio.map(\.captureRunID)).isDisjoint(with: [firstAudio.captureRunID, secondAudio.captureRunID]))
        XCTAssertTrue(Set(result.segments.map(\.id)).isDisjoint(with: [firstText.id, secondText.id]))
        XCTAssertTrue(result.gaps.allSatisfy { $0.endMS != nil })
        XCTAssertTrue(result.gaps.contains { $0.kind == "interruption" && $0.startMS == 3_000 && $0.endMS == 3_500 })
        let provenance = try XCTUnwrap(result.events.first { $0.kind == "session.merged" })
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(provenance.payloadJSON.utf8)) as? [String: Any])
        let sourcePayload = try XCTUnwrap(payload["sources"] as? [[String: Any]])
        XCTAssertEqual(sourcePayload.compactMap { $0["offsetMS"] as? Int }, [0, 1_500])
        XCTAssertEqual((sourcePayload[0]["chunkIDs"] as? [String: String])?[secondAudio.id.uuidString], result.audio[0].id.uuidString)
        for (index, old) in [firstAudio, secondAudio].enumerated() {
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(old.relativePath)), originalBytes[index])
            let copy = try XCTUnwrap(result.audio.first { $0.sha256 == old.sha256 })
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(copy.relativePath)), originalBytes[index])
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(copy.relativePath).deletingPathExtension().appendingPathExtension("chunk.json").path))
        }
        XCTAssertEqual(try store.snapshot(first.id).cursor, beforeFirst.cursor)
        XCTAssertEqual(try store.snapshot(second.id).cursor, beforeSecond.cursor)
        XCTAssertEqual(try store.session(first.id), beforeFirst.session)
        XCTAssertEqual(try store.session(second.id), beforeSecond.session)
        XCTAssertEqual(try store.recover().damagedChunks, 0)
        XCTAssertFalse(try store.snapshot(merged.id).gaps.contains { $0.reason == "unidentified_audio_preserved" })
    }
    func testTranscriptOnlyMergeAndInvalidInputsLeaveNoPhantomRecord() throws {
        let store = try RecorderStore(root: root)
        let first = try make(store)
        _ = try addSentence(store, first, order: 0, end: 4_000, text: "문자 전용")
        try store.transition(first.id, to: .ended, atMS: 0)
        let second = try make(store)
        _ = try addSentence(store, second, order: 0, end: 2_000, text: "다음 원문")
        try store.transition(second.id, to: .ended, atMS: 0)
        let merged = try store.mergeSessions([first.id, second.id], title: "문자 합치기")
        XCTAssertEqual(try store.snapshot(merged.id).segments.map(\.endMS), [4_000, 6_000])
        XCTAssertEqual(try store.snapshot(merged.id).audio.count, 0)
        XCTAssertThrowsError(try store.mergeSessions([first.id, first.id], title: "중복"))
        XCTAssertThrowsError(try store.mergeSessions([first.id], title: "단일"))
        let other = try make(store, company: "different-company"); try store.transition(other.id, to: .ended, atMS: 0)
        XCTAssertThrowsError(try store.mergeSessions([first.id, other.id], title: "다른 업체"))
        try store.trashSessions([second.id])
        XCTAssertThrowsError(try store.mergeSessions([first.id, second.id], title: "휴지통"))
        let active = try make(store)
        XCTAssertThrowsError(try store.mergeSessions([first.id, active.id], title: "녹음 중"))
        XCTAssertEqual(try store.listSessions(includeTrashed: true).count, 5)
    }
    func testMergedTranscriptOnlyRecordContinuesAfterTranscriptBoundary() throws {
        let store = try RecorderStore(root: root)
        let first = try make(store)
        _ = try addSentence(store, first, order: 0, end: 4_000, text: "첫 기록의 원문")
        try store.transition(first.id, to: .ended, atMS: 0)
        let second = try make(store)
        _ = try addSentence(store, second, order: 0, end: 2_000, text: "둘째 기록의 원문")
        try store.transition(second.id, to: .ended, atMS: 0)
        let merged = try store.mergeSessions([first.id, second.id], title: "이어 녹음할 문자 기록")
        let before = try store.snapshot(merged.id)
        XCTAssertEqual(before.lastCaptureBoundaryMS, 6_000)
        XCTAssertThrowsError(try store.reopenSession(merged.id, atMS: 0))
        XCTAssertEqual(try store.snapshot(merged.id).cursor, before.cursor)
        try store.reopenSession(merged.id, atMS: 6_000)
        let continuation = try audio(store, merged, start: 6_000)
        try store.transition(merged.id, to: .ended, atMS: 7_000)
        let after = try store.snapshot(merged.id)
        XCTAssertEqual(continuation.sessionStartMS, 6_000)
        XCTAssertEqual(after.lastCaptureBoundaryMS, 7_000)
        XCTAssertEqual(after.segments, before.segments)
        XCTAssertEqual(after.segments.map(\.endMS), [4_000, 6_000])
    }
    func testMergeDamagedAudioAndDatabaseFailureRollBackOwnedDirectory() throws {
        let store = try RecorderStore(root: root)
        let first = try make(store); let chunk = try audio(store, first)
        try store.transition(first.id, to: .ended, atMS: 1_000)
        let second = try make(store); try store.transition(second.id, to: .ended, atMS: 0)
        let url = root.appendingPathComponent(chunk.relativePath), original = try Data(contentsOf: url)
        try Data("damaged synthetic file".utf8).write(to: url)
        XCTAssertThrowsError(try store.mergeSessions([first.id, second.id], title: "손상"))
        XCTAssertEqual(try store.listSessions().count, 2)
        try original.write(to: url)
        // Reject the new record after files have been copied, exercising transactional rollback and directory ownership cleanup.
        let db = try Database(url: root.appendingPathComponent("recorder.sqlite"))
        try db.execute("CREATE TRIGGER fail_merge BEFORE INSERT ON sessions BEGIN SELECT RAISE(ABORT,'synthetic merge failure'); END")
        XCTAssertThrowsError(try store.mergeSessions([first.id, second.id], title: "저장 실패"))
        XCTAssertEqual(try store.listSessions().count, 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("sessions").path).count, 2)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }
    func testMergeRejectsSourceSymlinkEvenWhenBytesAndHashMatch() throws {
        let store = try RecorderStore(root: root)
        let first = try make(store); let chunk = try audio(store, first)
        try store.transition(first.id, to: .ended, atMS: 1_000)
        let second = try make(store); try store.transition(second.id, to: .ended, atMS: 0)
        let source = root.appendingPathComponent(chunk.relativePath)
        let external = FileManager.default.temporaryDirectory.appendingPathComponent("synthetic-source-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: external) }
        try FileManager.default.moveItem(at: source, to: external)
        try FileManager.default.createSymbolicLink(at: source, withDestinationURL: external)
        XCTAssertThrowsError(try store.mergeSessions([first.id, second.id], title: "외부 경로 거부"))
        XCTAssertEqual(try store.listSessions().count, 2)
        XCTAssertEqual(try Data(contentsOf: external).count, chunk.byteCount)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("sessions").path).count, 2)
    }
    func testMergeValidatesSourcePlacementAndKeepsTranscriptionFailure() throws {
        let store = try RecorderStore(root: root)
        let first = try make(store), run = UUID()
        _ = try store.appendAudio(sessionID: first.id, captureRunID: run, sampleStart: 0, sessionStartMS: 0,
                                  samples: [Int16](repeating: 1, count: 16_000))
        let later = try store.appendAudio(sessionID: first.id, captureRunID: run, sampleStart: 16_000, sessionStartMS: 1_000,
                                          samples: [Int16](repeating: 2, count: 16_000))
        try store.transition(first.id, to: .ended, atMS: 2_000)
        let second = try make(store); try store.transition(second.id, to: .ended, atMS: 0)
        let db = try Database(url: root.appendingPathComponent("recorder.sqlite"))
        let original = try JSONCodec.string(later)
        for mutation: [String: Any] in [["sessionStartMS": 500], ["sampleStart": 0], ["sampleRate": 0],
                                        ["sessionStartMS": Int64.max], ["relativePath": "../outside.wav"]] {
            var value = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(original.utf8)) as? [String: Any])
            for (key, replacement) in mutation { value[key] = replacement }
            let invalid = String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
            try db.execute("UPDATE chunks SET payload=? WHERE id=?", [invalid, later.id.uuidString])
            XCTAssertThrowsError(try store.mergeSessions([first.id, second.id], title: "잘못된 메타데이터"))
            XCTAssertEqual(try store.listSessions().count, 2)
        }
        try db.execute("UPDATE chunks SET payload=? WHERE id=?", [original, later.id.uuidString])
        let untouched = try store.mergeSessions([first.id, second.id], title: "아직 전사하지 않음")
        XCTAssertEqual(untouched.transcriptionState, "not_started")
        try store.setTranscriptionFailure(first.id)
        let failed = try store.mergeSessions([first.id, second.id], title: "실패 상태 보존")
        XCTAssertEqual(failed.transcriptionState, "failed")
    }
    func testMergeNeverPromotesUnfinishedSourceTranscription() throws {
        let store = try RecorderStore(root: root)
        let first = try make(store)
        _ = try addSentence(store, first, order: 0, end: 1_000, text: "확정 문장이 있어도 처리 중")
        try store.transition(first.id, to: .ended, atMS: 0)
        let second = try make(store)
        _ = try audio(store, second)
        try store.transition(second.id, to: .ended, atMS: 1_000)
        XCTAssertEqual(try store.session(first.id).transcriptionState, "partial")
        XCTAssertEqual(try store.mergeSessions([first.id, second.id], title: "미완료 보존").transcriptionState, "partial")
        try store.markTranscriptionProcessed(first.id)
        XCTAssertEqual(try store.mergeSessions([first.id, second.id], title: "완료와 미시작 혼합").transcriptionState, "partial")
        try store.markTranscriptionProcessed(second.id)
        XCTAssertEqual(try store.mergeSessions([first.id, second.id], title: "모두 처리 완료").transcriptionState, "processed")
    }

    func testTrashAndRestoreDatabaseFailureRollBackEntireBatchAndOutbox() throws {
        let store = try RecorderStore(root: root)
        let first = try make(store); try store.transition(first.id, to: .ended, atMS: 0)
        let second = try make(store); try store.transition(second.id, to: .ended, atMS: 0)
        let db = try Database(url: root.appendingPathComponent("recorder.sqlite"))
        for restoring in [false, true] {
            let beforeFirst = try store.snapshot(first.id), beforeSecond = try store.snapshot(second.id)
            let pending = try store.pendingEventCount()
            try db.execute("CREATE TRIGGER fail_second BEFORE UPDATE ON sessions WHEN NEW.id='\(second.id.uuidString)' BEGIN SELECT RAISE(ABORT,'synthetic batch failure'); END")
            if restoring { XCTAssertThrowsError(try store.restoreSessions([first.id, second.id])) }
            else { XCTAssertThrowsError(try store.trashSessions([first.id, second.id])) }
            XCTAssertEqual(try store.session(first.id), beforeFirst.session)
            XCTAssertEqual(try store.session(second.id), beforeSecond.session)
            XCTAssertEqual(try store.snapshot(first.id).cursor, beforeFirst.cursor)
            XCTAssertEqual(try store.snapshot(second.id).cursor, beforeSecond.cursor)
            XCTAssertEqual(try store.pendingEventCount(), pending)
            try db.execute("DROP TRIGGER fail_second")
            if restoring { try store.restoreSessions([first.id, second.id]) }
            else { try store.trashSessions([first.id, second.id]) }
        }
        XCTAssertFalse(try store.session(first.id).isTrashed)
        XCTAssertFalse(try store.session(second.id).isTrashed)
    }

    func testTrashAndRestoreRepeatedRequestsAreIdempotent() throws {
        let store = try RecorderStore(root: root)
        let record = try make(store); try store.transition(record.id, to: .ended, atMS: 0)
        for trashed in [true, false] {
            if trashed { try store.trashSessions([record.id]) }
            else { try store.restoreSessions([record.id]) }
            let before = try store.snapshot(record.id)
            let pending = try store.pendingEventCount()
            if trashed { try store.trashSessions([record.id]) }
            else { try store.restoreSessions([record.id]) }
            XCTAssertEqual(try store.snapshot(record.id).cursor, before.cursor)
            XCTAssertEqual(try store.session(record.id), before.session)
            XCTAssertEqual(try store.pendingEventCount(), pending)
        }
    }

}

import XCTest
@testable import RecorderCore

final class RecorderCoreTests: XCTestCase {
    struct Injected: Error {}
    var root: URL!
    override func setUpWithError() throws { root = FileManager.default.temporaryDirectory.appendingPathComponent("recorder-tests-\(UUID())") }
    override func tearDownWithError() throws { if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) } }
    func makeSession(_ store: RecorderStore) throws -> Session { try store.createSession(title: "가상 업체 시험") }
    let samples = [Int16](repeating: 1234, count: 32_000)
    func append(_ store: RecorderStore, _ session: Session, run: UUID = UUID(), sampleStart: Int64 = 0, startMS: Int64 = 0, fault: ((FaultPoint) throws -> Void)? = nil) throws -> AudioChunk {
        try store.appendAudio(sessionID: session.id, captureRunID: run, sampleStart: sampleStart, sessionStartMS: startMS, samples: samples, fault: fault)
    }
    func testAppendRejectsMalformedExistingMetadataBeforeWritingFiles() throws {
        let store = try RecorderStore(root: root)
        let session = try makeSession(store)
        let chunk = try append(store, session)
        let before = try store.snapshot(session.id)
        let db = try Database(url: root.appendingPathComponent("recorder.sqlite"))
        let directory = root.appendingPathComponent("sessions/\(session.id.uuidString)/audio")
        let originalFiles = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        for mutation: [String: Any] in [["sampleRate": 0], ["sampleCount": Int64.max], ["sessionStartMS": Int64.max]] {
            var value = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONCodec.encode(chunk)) as? [String: Any])
            for (key, replacement) in mutation { value[key] = replacement }
            let payload = String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
            try db.execute("UPDATE chunks SET payload=? WHERE id=?", [payload, chunk.id.uuidString])
            XCTAssertThrowsError(try append(store, session, startMS: 2_000))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(), originalFiles)
        }
        try db.execute("UPDATE chunks SET payload=? WHERE id=?", [try JSONCodec.string(chunk), chunk.id.uuidString])
        XCTAssertEqual(try store.snapshot(session.id).cursor, before.cursor)
        _ = try append(store, session, startMS: 2_000)
        XCTAssertEqual(try store.snapshot(session.id).recordedDurationMS, 4_000)
    }
    func testOnlyOneWriterAndActiveRecord() throws {
        let store = try RecorderStore(root: root)
        XCTAssertThrowsError(try RecorderStore(root: root))
        _ = try makeSession(store)
        XCTAssertThrowsError(try makeSession(store))
    }
    func testNewRecordsOmitNoticeAndLegacyTimestampStillRoundTrips() throws {
        let store = try RecorderStore(root: root)
        let session = try makeSession(store)
        XCTAssertNil(session.noticeAcknowledgedAt)
        let saved = try store.snapshot(session.id).session
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONCodec.encode(saved)) as? [String: Any])
        XCTAssertNil(payload["noticeAcknowledgedAt"])
        payload["noticeAcknowledgedAt"] = "2026-10-28T12:00:00Z"
        let legacy = try JSONCodec.decode(Session.self, from: JSONSerialization.data(withJSONObject: payload))
        XCTAssertEqual(legacy.noticeAcknowledgedAt, ISO8601DateFormatter().date(from: "2026-10-28T12:00:00Z"))
        XCTAssertEqual(try JSONCodec.decode(Session.self, from: JSONCodec.encode(legacy)), legacy)
        try store.transition(session.id, to: .ended, atMS: 0)
        try store.reopenSession(session.id, atMS: 0)
        XCTAssertNil(try store.session(session.id).noticeAcknowledgedAt)
    }
    func testWaveRoundTripAndMalformedHeaders() throws {
        let input: [Int16] = [.min,-1,0,1,.max,123]
        let data = try WaveFile.encode(samples: input, sampleRate: 48_000, channels: 2)
        let decoded = try WaveFile.decode(data)
        XCTAssertEqual(decoded.samples,input); XCTAssertEqual(decoded.channels,2)
        XCTAssertThrowsError(try WaveFile.decode(data.dropLast()))
        XCTAssertEqual(try WaveFile.decode(data.dropLast(),allowTruncated: true).samples.count,4)
        XCTAssertThrowsError(try WaveFile.encode(samples: input, sampleRate: 0,channels: 2))
        var bad = data; bad[20] = 3
        XCTAssertThrowsError(try WaveFile.decode(bad))
    }
    func testPauseResumeSampleTimelineAndIndependentStates() throws {
        let store = try RecorderStore(root: root); let s = try makeSession(store)
        _ = try append(store,s)
        try store.transition(s.id,to: .paused,atMS: 2_000)
        XCTAssertThrowsError(try append(store,s,startMS: 2_000))
        try store.transition(s.id,to: .recording,atMS: 5_000)
        try store.setTranscriptionFailure(s.id)
        _ = try append(store,s,startMS: 5_000)
        try store.transition(s.id,to: .ended,atMS: 7_000)
        let snapshot = try store.snapshot(s.id)
        XCTAssertEqual(snapshot.recordedDurationMS,4_000)
        XCTAssertEqual(snapshot.lastDurableEndMS,7_000)
        XCTAssertEqual(snapshot.gaps.first?.endMS,5_000)
        XCTAssertEqual(snapshot.gaps.first?.startMS,2_000)
        XCTAssertEqual(snapshot.session.transcriptionState,"failed")
        XCTAssertEqual(snapshot.session.centralState,"not_connected")
        XCTAssertThrowsError(try store.transition(s.id,to: .recording,atMS: 8_000))
    }
    func testCaptureTimeJumpAndUnsavedEndingAreExplicitGaps() throws {
        let store = try RecorderStore(root: root); let s = try makeSession(store)
        _ = try append(store,s)
        _ = try append(store,s,startMS: 4_000)
        try store.transition(s.id,to: .ended,atMS: 6_500)
        let snapshot = try store.snapshot(s.id)
        XCTAssertTrue(snapshot.gaps.contains { $0.startMS == 2_000 && $0.endMS == 4_000 && $0.kind == "audio_missing" })
        XCTAssertTrue(snapshot.gaps.contains { $0.startMS == 6_000 && $0.endMS == 6_500 && $0.kind == "audio_missing" })
    }
    func testEndedRecordCanReopenAfterStoreRestartWithoutReplacingHistory() throws {
        var store: RecorderStore? = try RecorderStore(root: root)
        let s = try store!.createSession(title: "이어갈 기록", companyID: "company", projectID: "project")
        let chunk = try append(store!, s)
        let segment = TranscriptSegment(id: UUID(), sessionID: s.id, sourceRunID: UUID(), revision: 1,
                                        orderKey: 0, startMS: 0, endMS: 2_000, text: "기존 전사", state: .final)
        _ = try store!.applyTranscript(segment)
        try store!.transition(s.id, to: .ended, atMS: 2_500)
        try store!.markTranscriptionProcessed(s.id)
        let before = try store!.snapshot(s.id)
        let audioURL = root.appendingPathComponent(chunk.relativePath)
        let originalBytes = try Data(contentsOf: audioURL)
        store = nil
        store = try RecorderStore(root: root)
        XCTAssertEqual(try store!.recover().interruptedSessions, 0)
        try store!.reopenSession(s.id, atMS: 86_400_000)
        let resumed = try store!.snapshot(s.id)
        XCTAssertEqual(try store!.listSessions().count, 1)
        var expected = before.session
        expected.captureState = .recording; expected.endedAt = nil
        XCTAssertEqual(resumed.session, expected)
        XCTAssertEqual(resumed.audio, before.audio)
        XCTAssertEqual(resumed.segments, before.segments)
        XCTAssertEqual(Array(resumed.events.prefix(before.events.count)), before.events)
        XCTAssertEqual(try Data(contentsOf: audioURL), originalBytes)
        XCTAssertTrue(resumed.gaps.contains { $0.startMS == 2_500 && $0.endMS == 86_400_000 && $0.reason == "user_resume_after_end" })
        let reopenEvent = try XCTUnwrap(resumed.events.first { $0.kind == "session.reopened" })
        XCTAssertEqual(try JSONCodec.decode(Session.self, from: Data(reopenEvent.payloadJSON.utf8)), before.session)
        _ = try append(store!, s, startMS: 86_400_000)
        try store!.transition(s.id, to: .ended, atMS: 86_402_000)
        let finished = try store!.snapshot(s.id)
        XCTAssertEqual(finished.recordedDurationMS, 4_000)
        XCTAssertEqual(finished.lastCaptureBoundaryMS, 86_402_000)
        XCTAssertNotNil(finished.session.endedAt)
        try store!.reopenSession(s.id, atMS: 90_000_000)
        XCTAssertEqual(try store!.snapshot(s.id).events.filter { $0.kind == "session.reopened" }.count, 2)
    }
    func testReopenRequiresValidTimeAndNoActiveRecord() throws {
        let store = try RecorderStore(root: root); let s = try makeSession(store)
        XCTAssertThrowsError(try store.reopenSession(s.id, atMS: 0))
        _ = try append(store, s)
        try store.transition(s.id, to: .paused, atMS: 2_000)
        try store.transition(s.id, to: .ended, atMS: 5_000)
        let before = try store.snapshot(s.id)
        XCTAssertThrowsError(try store.reopenSession(s.id, atMS: 4_000))
        let other = try makeSession(store)
        XCTAssertThrowsError(try store.reopenSession(s.id, atMS: 6_000))
        try store.transition(other.id, to: .paused, atMS: 0)
        XCTAssertThrowsError(try store.reopenSession(s.id, atMS: 6_000))
        XCTAssertEqual(try store.snapshot(s.id).cursor, before.cursor, "Rejected reopen must not write events or gaps")
        XCTAssertEqual(try store.session(s.id), before.session)
        try store.transition(other.id, to: .ended, atMS: 0)
        try store.reopenSession(s.id, atMS: 6_000)
        XCTAssertThrowsError(try store.reopenSession(s.id, atMS: 7_000))
    }
    func testRejectsOverlappingOrSkippedSamples() throws {
        let store = try RecorderStore(root: root); let s = try makeSession(store); let run = UUID()
        _ = try append(store,s,run: run)
        XCTAssertThrowsError(try append(store,s,run: run,sampleStart: 0,startMS: 2_000))
        XCTAssertThrowsError(try append(store,s,run: run,sampleStart: 64_000,startMS: 4_000))
        XCTAssertThrowsError(try append(store,s,startMS: 1_000))
        _ = try append(store,s,run: run,sampleStart: 32_000,startMS: 2_000)
    }
    func testFaultMatrixRecoveryAndIdempotence() throws {
        for point in FaultPoint.allCases {
            let path = root.appendingPathComponent(point.rawValue)
            var store: RecorderStore? = try RecorderStore(root: path)
            let s = try makeSession(store!); let run = UUID()
            _ = try append(store!,s,run: run)
            XCTAssertThrowsError(try append(store!,s,run: run,sampleStart: 32_000,startMS: 2_000, fault: { current in if current == point { throw Injected() } }))
            store = nil
            store = try RecorderStore(root: path)
            let report = try store!.recover()
            XCTAssertEqual(report.interruptedSessions,1)
            let snapshot = try store!.snapshot(s.id)
            XCTAssertEqual(snapshot.audio.count,point == .afterIntent ? 1 : 2,"\(point)")
            XCTAssertEqual(snapshot.session.captureState,.interrupted)
            XCTAssertTrue(snapshot.gaps.contains { $0.kind == "interruption" && $0.endMS == nil })
            let sequence = snapshot.cursor.sequence
            let again = try store!.recover()
            XCTAssertEqual(again.importedChunks + again.salvagedChunks + again.interruptedSessions,0)
            XCTAssertEqual(try store!.snapshot(s.id).cursor.sequence,sequence)
            store = nil
        }
    }
    func testTruncatedPartialSalvagePreservesSource() throws {
        var store: RecorderStore? = try RecorderStore(root: root); let s = try makeSession(store!)
        XCTAssertThrowsError(try append(store!,s,fault: { point in
            if point == .afterPartialWrite {
                let dir = self.root.appendingPathComponent("sessions/\(s.id)/audio")
                let partial = try FileManager.default.contentsOfDirectory(at: dir,includingPropertiesForKeys: nil).first { $0.pathExtension == "partial" }!
                let file = try FileHandle(forWritingTo: partial); try file.truncate(atOffset: 44 + 16_000 * 2 + 1); try file.close()
                throw Injected()
            }
        }))
        store = nil; store = try RecorderStore(root: root)
        XCTAssertEqual(try store!.recover().salvagedChunks,1)
        let snapshot = try store!.snapshot(s.id)
        XCTAssertEqual(snapshot.recordedDurationMS,1_000)
        XCTAssertTrue(snapshot.gaps.contains { $0.reason == "partial_file_truncated" && $0.startMS == 1_000 && $0.endMS == 2_000 })
        let files = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("sessions/\(s.id)/audio"),includingPropertiesForKeys: nil)
        XCTAssertEqual(files.filter { $0.pathExtension == "partial" }.count,1)
    }
    func testRecoveryCanRestartBetweenDescriptorAndRecoveredFile() throws {
        // Reconstruct the on-disk boundary after recovery metadata was saved, before WAV promotion.
        var store: RecorderStore? = try RecorderStore(root: root); let s = try makeSession(store!)
        XCTAssertThrowsError(try append(store!,s,fault: { if $0 == .afterPartialWrite { throw Injected() } }))
        store = nil
        let dir = root.appendingPathComponent("sessions/\(s.id)/audio")
        let intentURL = try FileManager.default.contentsOfDirectory(at: dir,includingPropertiesForKeys: nil).first { $0.lastPathComponent.hasSuffix(".chunk.json") }!
        let intentData = try Data(contentsOf: intentURL)
        let chunk = try JSONCodec.decode(AudioChunk.self,from: intentData)
        try intentData.write(to: dir.appendingPathComponent("\(chunk.id).recovered.json"))
        store = try RecorderStore(root: root)
        XCTAssertEqual(try store!.recover().salvagedChunks,1)
        XCTAssertEqual(try store!.snapshot(s.id).recordedDurationMS,2_000)
    }
    func testRecoveredDescriptorImportRestoresTruncationGap() throws {
        var store: RecorderStore? = try RecorderStore(root: root); let s = try makeSession(store!)
        XCTAssertThrowsError(try append(store!,s,fault: { if $0 == .afterPartialWrite { throw Injected() } }))
        store = nil
        let dir = root.appendingPathComponent("sessions/\(s.id)/audio")
        let intentURL = try FileManager.default.contentsOfDirectory(at: dir,includingPropertiesForKeys: nil).first { $0.lastPathComponent.hasSuffix(".chunk.json") }!
        let original = try JSONCodec.decode(AudioChunk.self,from: Data(contentsOf: intentURL))
        let data = try WaveFile.encode(samples: Array(samples.prefix(16_000)),sampleRate: 16_000,channels: 1)
        let recovered = AudioChunk(id: original.id,sessionID: s.id,captureRunID: original.captureRunID,trackID: original.trackID,sampleStart: 0,sampleCount: 16_000,sampleRate: 16_000,channels: 1,sessionStartMS: 0,relativePath: original.relativePath,sha256: WaveFile.sha256(data),byteCount: data.count,durableAt: Date(),integrity: "verified")
        try data.write(to: root.appendingPathComponent(recovered.relativePath))
        try JSONCodec.encode(recovered).write(to: dir.appendingPathComponent("\(original.id).recovered.json"))
        store = try RecorderStore(root: root)
        XCTAssertEqual(try store!.recover().importedChunks,1)
        XCTAssertTrue(try store!.snapshot(s.id).gaps.contains { $0.reason == "partial_file_truncated" })
    }
    func testMissingAndCorruptFilesAreNotCountedAsSafe() throws {
        var store: RecorderStore? = try RecorderStore(root: root); let s = try makeSession(store!)
        let a = try append(store!,s); let b = try append(store!,s,startMS: 2_000)
        try store!.transition(s.id,to: .ended,atMS: 4_000)
        store = nil
        try FileManager.default.removeItem(at: root.appendingPathComponent(a.relativePath))
        try Data("invalid".utf8).write(to: root.appendingPathComponent(b.relativePath))
        store = try RecorderStore(root: root)
        XCTAssertEqual(try store!.recover().damagedChunks,2)
        let snapshot = try store!.snapshot(s.id)
        XCTAssertEqual(snapshot.recordedDurationMS,0)
        XCTAssertEqual(snapshot.gaps.filter { $0.kind == "audio_damaged" }.count,2)
        XCTAssertEqual(try store!.recover().damagedChunks,0)
    }
    @MainActor func testStartupOnlyRecoversInterruptedCaptureAndDefersCompletedAudioChecks() async throws {
        let completed: Session
        let incomplete: Session
        let damaged: AudioChunk
        do {
            let store = try RecorderStore(root: root)
            completed = try store.createSession(title: "완료 기록")
            _ = try append(store, completed)
            damaged = try append(store, completed, startMS: 2_000)
            try store.transition(completed.id, to: .ended, atMS: 4_000)

            incomplete = try store.createSession(title: "저장 중 중단된 기록")
            let run = UUID()
            _ = try append(store, incomplete, run: run)
            XCTAssertThrowsError(try append(store, incomplete, run: run, sampleStart: 32_000, startMS: 2_000) {
                if $0 == .afterPartialWrite { throw Injected() }
            })
        }
        let audioURL = root.appendingPathComponent(damaged.relativePath)
        let replacement = try WaveFile.encode(samples: samples.map { $0 + 1 }, sampleRate: 16_000, channels: 1)
        XCTAssertEqual(replacement.count, damaged.byteCount)
        XCTAssertNotEqual(WaveFile.sha256(replacement), damaged.sha256)
        try replacement.write(to: audioURL)

        let store = try RecorderStore(root: root)
        let beforeStartup = try store.snapshot(completed.id)
        let startup = try store.recoverInterruptedSessions()
        XCTAssertEqual(startup.interruptedSessions, 1)
        XCTAssertEqual(startup.salvagedChunks, 1)
        XCTAssertEqual(startup.damagedChunks, 0)
        let recovered = try store.snapshot(incomplete.id)
        XCTAssertEqual(recovered.session.captureState, .interrupted)
        XCTAssertEqual(recovered.recordedDurationMS, 4_000)
        XCTAssertTrue(recovered.gaps.contains { $0.kind == "interruption" && $0.startMS == 4_000 && $0.endMS == nil })
        let beforeReview = try store.snapshot(completed.id)
        XCTAssertEqual(beforeReview.cursor, beforeStartup.cursor)
        XCTAssertEqual(beforeReview.audio.map(\.integrity), ["verified", "verified"])
        XCTAssertEqual(try store.recordedDurations()[completed.id], 4_000)

        let review = try await store.reviewClosedSession(completed.id) {}
        XCTAssertEqual(review.damagedChunks, 1)
        XCTAssertEqual(review.interruptedSessions, 0)
        let reviewed = try store.snapshot(completed.id)
        XCTAssertEqual(reviewed.audio.map(\.integrity), ["verified", "damaged"])
        XCTAssertEqual(reviewed.recordedDurationMS, 2_000)
        XCTAssertEqual(reviewed.lastDurableEndMS, 2_000)
        XCTAssertEqual(try store.recordedDurations()[completed.id], 2_000)
        XCTAssertTrue(reviewed.gaps.contains { $0.kind == "audio_damaged" && $0.startMS == 2_000 && $0.endMS == 4_000 })
        XCTAssertTrue(reviewed.events.contains { $0.kind == "audio.damaged" && $0.entityID == damaged.id.uuidString })
        XCTAssertEqual(try store.snapshot(incomplete.id).cursor, recovered.cursor)

        let duplicate = try await store.reviewClosedSession(completed.id) {}
        XCTAssertEqual(duplicate.damagedChunks, 0)
        XCTAssertEqual(try store.snapshot(completed.id).cursor, reviewed.cursor)
    }
    func testMergeIncludesPendingAudioBeforeIdleReview() throws {
        let store = try RecorderStore(root: root)
        let first = try makeSession(store)
        let run = UUID()
        _ = try append(store, first, run: run)
        XCTAssertThrowsError(try append(store, first, run: run, sampleStart: 32_000, startMS: 2_000) {
            if $0 == .afterRename { throw Injected() }
        })
        try store.transition(first.id, to: .interrupted, atMS: 2_000)
        let second = try makeSession(store)
        _ = try append(store, second)
        try store.transition(second.id, to: .ended, atMS: 2_000)

        XCTAssertEqual(try store.snapshot(first.id).recordedDurationMS, 2_000)
        let merged = try store.mergeSessions([first.id, second.id], title: "복구 후 합치기")
        XCTAssertEqual(try store.snapshot(first.id).recordedDurationMS, 4_000)
        XCTAssertEqual(try store.snapshot(merged.id).recordedDurationMS, 6_000)
    }
    func testRevisionsDeduplicateRejectConflictsAndPreserveHistory() throws {
        let store = try RecorderStore(root: root); let s = try makeSession(store); let id = UUID(); let run = UUID()
        func segment(_ revision: Int,_ text: String,_ state: TranscriptState = .partial) -> TranscriptSegment { TranscriptSegment(id: id,sessionID: s.id,sourceRunID: run,revision: revision,orderKey: 0,startMS: 0,endMS: 1_000,text: text,state: state) }
        XCTAssertTrue(try store.applyTranscript(segment(1,"처음")))
        let cursor = try store.snapshot(s.id).cursor
        XCTAssertTrue(try store.applyTranscript(segment(2,"수정")))
        XCTAssertTrue(try store.applyTranscript(segment(3,"확정",.final)))
        XCTAssertFalse(try store.applyTranscript(segment(3,"확정",.final)))
        XCTAssertFalse(try store.applyTranscript(segment(1,"처음")))
        XCTAssertThrowsError(try store.applyTranscript(segment(3,"다름",.final)))
        XCTAssertThrowsError(try store.applyTranscript(segment(4,"되돌림")))
        XCTAssertEqual(try store.snapshot(s.id).segments.count,1)
        XCTAssertEqual(try store.transcriptHistory(sessionID: s.id,segmentID: id).count,3)
        let changes = try store.changes(s.id,after: cursor)
        XCTAssertEqual(changes.events.filter { $0.kind == "transcript.upsert" }.map(\.revision),[2,3])
    }
    func testCursorScopePaginationAndReopen() throws {
        var store: RecorderStore? = try RecorderStore(root: root); let a = try makeSession(store!)
        _ = try append(store!,a)
        let cursor = try store!.changes(a.id,limit: 1).cursor
        try store!.transition(a.id,to: .ended,atMS: 2_000)
        let b = try makeSession(store!)
        XCTAssertThrowsError(try store!.changes(b.id,after: cursor))
        XCTAssertThrowsError(try store!.changes(a.id,after: ChangeCursor(sessionID: a.id,generation: UUID(),sequence: 0)))
        XCTAssertThrowsError(try store!.changes(a.id,after: ChangeCursor(sessionID: a.id,generation: a.generation,sequence: 999_999)))
        let count = try store!.pendingEventCount()
        store = nil; store = try RecorderStore(root: root)
        XCTAssertEqual(try store!.pendingEventCount(),count)
        XCTAssertTrue(try store!.changes(a.id,after: cursor,limit: 1).hasMore)
        XCTAssertEqual(try store!.changes(a.id,after: cursor).events.first?.kind,"audio.durable")
    }
    func testExportPinsGenerationAndHashesAllFiles() throws {
        let store = try RecorderStore(root: root); let s = try makeSession(store)
        _ = try append(store,s)
        let pointerURL = try store.exportSnapshot(s.id)
        let pointer = try JSONCodec.decode(SnapshotPointer.self,from: Data(contentsOf: pointerURL))
        let directory = pointerURL.deletingLastPathComponent().appendingPathComponent(pointer.directory)
        for (name,hash) in pointer.sha256 { XCTAssertEqual(WaveFile.sha256(try Data(contentsOf: directory.appendingPathComponent(name))),hash) }
        let original = try Data(contentsOf: directory.appendingPathComponent("transcript.json"))
        try store.transition(s.id,to: .ended,atMS: 2_000)
        _ = try store.exportSnapshot(s.id)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("transcript.json")),original)
        let latest = try JSONCodec.decode(SnapshotPointer.self,from: Data(contentsOf: pointerURL))
        XCTAssertGreaterThan(latest.cursor.sequence,pointer.cursor.sequence)
    }
}
